import CoreGraphics
import CryptoKit
import Foundation
import os

/// Screen-space rectangle (Quartz global top-left coordinates) for the click-through highlight overlay.
public struct OverlayRect: Sendable, Codable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public enum AnnotationStyle: String, Sendable, Codable, CaseIterable, Equatable {
    case arrow
    case ring
    case box
}

public enum AnnotationColor: String, Sendable, Codable, CaseIterable, Equatable {
    case accent
    case amber
    case green
}

/// Active Tutor screen annotation broadcast over `LocalControlChannel` (`mcp__skydive__annotate`).
public struct ScreenAnnotationState: Sendable, Codable, Equatable {
    public let annotationId: String
    public let targetFrame: OverlayRect
    public let targetWindowId: Int?
    public let targetWindowFrame: OverlayRect?
    public let label: String?
    public let style: AnnotationStyle
    public let color: AnnotationColor
    public let durationMs: Int
    public let updatedAtUptimeNs: UInt64

    public init(
        annotationId: String,
        targetFrame: OverlayRect,
        targetWindowId: Int? = nil,
        targetWindowFrame: OverlayRect? = nil,
        label: String? = nil,
        style: AnnotationStyle = .arrow,
        color: AnnotationColor = .accent,
        durationMs: Int = 6000,
        updatedAtUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.annotationId = annotationId
        self.targetFrame = targetFrame
        self.targetWindowId = targetWindowId
        self.targetWindowFrame = targetWindowFrame
        self.label = label
        self.style = style
        self.color = color
        self.durationMs = durationMs
        self.updatedAtUptimeNs = updatedAtUptimeNs
    }
}

/// Real-time execution & highlight state broadcast over `LocalControlChannel` to drive the top-center Capsule HUD
/// and full-screen click-through target highlight overlay.
public struct ExecutionOverlayState: Sendable, Codable, Equatable {
    public enum Phase: String, Sendable, Codable, Equatable {
        case idle
        case executing
        case awaitingConfirmation = "awaiting_confirmation"
        case completed
        case interrupted
    }

    public let phase: Phase
    public let summary: String?
    public let targetFrame: OverlayRect?
    public let isAmber: Bool
    public let updatedAtUptimeNs: UInt64

    public init(
        phase: Phase,
        summary: String? = nil,
        targetFrame: OverlayRect? = nil,
        isAmber: Bool = false,
        updatedAtUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.phase = phase
        self.summary = summary
        self.targetFrame = targetFrame
        self.isAmber = isAmber
        self.updatedAtUptimeNs = updatedAtUptimeNs
    }
}

/// Thread-safe holder of the current execution overlay and Tutor annotation state with push-change notification hooks.
public final class ExecutionOverlayTracker: Sendable {
    private struct Storage: Sendable {
        var state = ExecutionOverlayState(phase: .idle)
        var annotation: ScreenAnnotationState?
        var observers: [UUID: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    public init() {}

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { $0.observers[id] = observer }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { _ = $0.observers.removeValue(forKey: id) }
    }

    public func update(_ state: ExecutionOverlayState) {
        let cbs = lock.withLock { storage -> [@Sendable () -> Void] in
            storage.state = state
            return Array(storage.observers.values)
        }
        for cb in cbs { cb() }
    }

    public func updateAnnotation(_ annotation: ScreenAnnotationState?) {
        let cbs = lock.withLock { storage -> [@Sendable () -> Void] in
            storage.annotation = annotation
            return Array(storage.observers.values)
        }
        for cb in cbs { cb() }
    }

    public func clear() {
        let cbs = lock.withLock { storage -> [@Sendable () -> Void] in
            storage.state = ExecutionOverlayState(phase: .idle)
            storage.annotation = nil
            return Array(storage.observers.values)
        }
        for cb in cbs { cb() }
    }

    public func snapshot() -> ExecutionOverlayState {
        lock.withLock { $0.state }
    }

    public func annotationSnapshot() -> ScreenAnnotationState? {
        lock.withLock { $0.annotation }
    }
}

/// Classifies whether an action triggers mandatory Phase 2 high-risk confirmation (independent of user toggle).
public enum HighRiskActionClassifier {
    private static let highRiskKeywords: [String] = [
        "发送", "提交", "删除", "移除", "清空", "支付", "付款", "购买", "下单", "转账",
        "授权", "批准", "同意", "发布", "推送", "运行", "执行", "覆盖", "注销", "卸载", "确认",
        "确定", "保存", "继续", "退出", "关闭",
        "send", "submit", "delete", "remove", "erase", "pay", "checkout", "purchase", "order",
        "transfer", "authorize", "approve", "publish", "push", "execute", "overwrite", "uninstall", "confirm",
        "save", "continue", "quit", "close"
    ]

    private static let exactHighRiskTokens: Set<String> = ["ok", "yes", "好", "是"]
    private static let unlabeledHighRiskRoles: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXGroup"]

    public static func isHighRiskSubmit(_ intent: SubmitIntent) -> Bool {
        intent.isHighRiskSideEffect
    }

    /// Returns `true` if clicking an element with the given role/label carries external side-effect risk.
    public static func isHighRiskClick(role: String?, label: String?) -> Bool {
        let lower = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lower.isEmpty {
            if exactHighRiskTokens.contains(lower) {
                return true
            }
            for kw in highRiskKeywords {
                if lower.contains(kw) {
                    return true
                }
            }
        }
        // Unknown-consequence unlabeled interactive control or icon-only target is treated as high-risk.
        if lower.isEmpty, let role, unlabeledHighRiskRoles.contains(role) {
            return true
        }
        return false
    }
}

/// Independent user confirmation request for a side-effecting action (SPEC Section 1, 2 & Phase 2).
/// Bound to a specific `(taskId, planHash)` and valid strictly once; any target/content/window change invalidates it.
public struct SideEffectConfirmationRequest: Sendable, Codable, Equatable {
    public let confirmationId: String
    public let taskId: String
    public let planHash: String
    public let appName: String?
    public let windowTitle: String?
    public let actionTypeLabel: String?
    public let targetSummary: String
    public let actionSummary: String
    public let contentPreview: String
    public let consequence: String
    public let targetFrame: OverlayRect?
    public let targetOwnerPid: Int32?
    public let targetWindowId: Int?
    public let createdAtUptimeNs: UInt64
    public let expiresAtUptimeNs: UInt64

    public init(
        confirmationId: String,
        taskId: String,
        planHash: String,
        targetSummary: String,
        actionSummary: String,
        contentPreview: String,
        consequence: String,
        appName: String? = nil,
        windowTitle: String? = nil,
        actionTypeLabel: String? = nil,
        targetFrame: OverlayRect? = nil,
        targetOwnerPid: Int32? = nil,
        targetWindowId: Int? = nil,
        createdAtUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        ttlMs: UInt64 = 30_000
    ) {
        self.confirmationId = confirmationId
        self.taskId = taskId
        self.planHash = planHash
        self.appName = appName
        self.windowTitle = windowTitle
        self.actionTypeLabel = actionTypeLabel
        self.targetSummary = targetSummary
        self.actionSummary = actionSummary
        self.contentPreview = String(contentPreview.prefix(240))
        self.consequence = consequence
        self.targetFrame = targetFrame
        self.targetOwnerPid = targetOwnerPid
        self.targetWindowId = targetWindowId
        self.createdAtUptimeNs = createdAtUptimeNs
        self.expiresAtUptimeNs = createdAtUptimeNs &+ (ttlMs &* 1_000_000)
    }

    public func isExpired(at uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        uptimeNs >= expiresAtUptimeNs
    }
}

public enum ConfirmationDecision: String, Sendable, Codable, Equatable {
    case pending
    case approved
    case rejected
    case expired
    case consumed
    case cancelled
}

/// Thread-safe one-time confirmation ledger bound to `(taskId, planHash)`.
/// Guarantees:
/// 1. Approval is valid only for the exact `(taskId, planHash)` (any target/content/rev mutation produces a different hash).
/// 2. Approval is consumed atomically once (`consumeOnce`), preventing replay or automatic retry.
/// 3. Waiting callers wake immediately on approval, rejection, cancellation, or timeout.
public final class SideEffectConfirmationLedger: Sendable {
    private struct Entry: Sendable {
        let request: SideEffectConfirmationRequest
        var decision: ConfirmationDecision
        var waiters: [UUID: @Sendable () -> Void]
    }

    private struct State: Sendable {
        var entries: [String: Entry] = [:]
        var activeConfirmationId: String?
        var observers: [UUID: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { $0.observers[id] = observer }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { _ = $0.observers.removeValue(forKey: id) }
    }

    /// Computes a deterministic SHA-256 hex digest binding scope, rev, step, target, action, and content.
    public static func computePlanHash(
        scope: String,
        rev: Int,
        stepNumber: Int,
        targetSummary: String,
        actionSummary: String,
        content: String
    ) -> String {
        let canonical = "\(scope)|rev=\(rev)|step=\(stepNumber)|target=\(targetSummary)|action=\(actionSummary)|content=\(content)"
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Creates and registers a new pending confirmation request for UI display.
    @discardableResult
    public func requestConfirmation(
        taskId: String,
        planHash: String,
        targetSummary: String,
        actionSummary: String,
        contentPreview: String,
        consequence: String,
        appName: String? = nil,
        windowTitle: String? = nil,
        actionTypeLabel: String? = nil,
        targetFrame: OverlayRect? = nil,
        targetOwnerPid: Int32? = nil,
        targetWindowId: Int? = nil,
        ttlMs: UInt64 = 30_000,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> SideEffectConfirmationRequest {
        let confId = "cfm_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let req = SideEffectConfirmationRequest(
            confirmationId: confId,
            taskId: taskId,
            planHash: planHash,
            targetSummary: targetSummary,
            actionSummary: actionSummary,
            contentPreview: contentPreview,
            consequence: consequence,
            appName: appName,
            windowTitle: windowTitle,
            actionTypeLabel: actionTypeLabel,
            targetFrame: targetFrame,
            targetOwnerPid: targetOwnerPid,
            targetWindowId: targetWindowId,
            createdAtUptimeNs: nowUptimeNs,
            ttlMs: ttlMs
        )
        let observers = lock.withLock { state -> [@Sendable () -> Void] in
            state.entries[confId] = Entry(request: req, decision: .pending, waiters: [:])
            state.activeConfirmationId = confId
            if state.entries.count > 64 {
                let oldest = state.entries
                    .filter { $0.key != confId && $0.value.decision != .pending }
                    .sorted { $0.value.request.createdAtUptimeNs < $1.value.request.createdAtUptimeNs }
                for (k, _) in oldest.prefix(state.entries.count - 32) {
                    state.entries.removeValue(forKey: k)
                }
            }
            return Array(state.observers.values)
        }
        for obs in observers { obs() }
        return req
    }

    /// Returns the currently pending unexpired confirmation request (if any) for the independent HUD card.
    public func pendingRequest(nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> SideEffectConfirmationRequest? {
        lock.withLock { state in
            guard let activeId = state.activeConfirmationId,
                  var entry = state.entries[activeId],
                  entry.decision == .pending else {
                return nil
            }
            if entry.request.isExpired(at: nowUptimeNs) {
                entry.decision = .expired
                state.entries[activeId] = entry
                state.activeConfirmationId = nil
                return nil
            }
            return entry.request
        }
    }

    /// Approves a pending confirmation ONLY if both `confirmationId` and `planHash` match and it has not expired.
    @discardableResult
    public func approve(
        confirmationId: String,
        planHash: String,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        let (ok, callbacks, observers) = lock.withLock { state -> (Bool, [@Sendable () -> Void], [@Sendable () -> Void]) in
            guard var entry = state.entries[confirmationId],
                  entry.decision == .pending,
                  entry.request.planHash == planHash else {
                return (false, [], [])
            }
            if entry.request.isExpired(at: nowUptimeNs) {
                entry.decision = .expired
                state.entries[confirmationId] = entry
                if state.activeConfirmationId == confirmationId { state.activeConfirmationId = nil }
                let cbs = Array(entry.waiters.values)
                entry.waiters.removeAll()
                state.entries[confirmationId] = entry
                return (false, cbs, Array(state.observers.values))
            }
            entry.decision = .approved
            let cbs = Array(entry.waiters.values)
            entry.waiters.removeAll()
            state.entries[confirmationId] = entry
            if state.activeConfirmationId == confirmationId { state.activeConfirmationId = nil }
            return (true, cbs, Array(state.observers.values))
        }
        for cb in callbacks { cb() }
        for obs in observers { obs() }
        return ok
    }

    /// Rejects a pending confirmation and wakes waiting executors immediately.
    @discardableResult
    public func reject(confirmationId: String) -> Bool {
        let (ok, callbacks, observers) = lock.withLock { state -> (Bool, [@Sendable () -> Void], [@Sendable () -> Void]) in
            guard var entry = state.entries[confirmationId],
                  entry.decision == .pending else {
                return (false, [], [])
            }
            entry.decision = .rejected
            let cbs = Array(entry.waiters.values)
            entry.waiters.removeAll()
            state.entries[confirmationId] = entry
            if state.activeConfirmationId == confirmationId { state.activeConfirmationId = nil }
            return (true, cbs, Array(state.observers.values))
        }
        for cb in callbacks { cb() }
        for obs in observers { obs() }
        return ok
    }

    /// Atomically consumes a previously approved confirmation for `(taskId, planHash)` strictly ONCE.
    /// Returns `false` if already consumed, expired, rejected, or if `planHash`/`taskId` changed.
    public func consumeOnce(
        taskId: String,
        planHash: String,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        lock.withLock { state in
            for (id, var entry) in state.entries {
                guard entry.decision == .approved,
                      entry.request.taskId == taskId,
                      entry.request.planHash == planHash else {
                    continue
                }
                if entry.request.isExpired(at: nowUptimeNs) {
                    entry.decision = .expired
                    state.entries[id] = entry
                    return false
                }
                entry.decision = .consumed
                state.entries[id] = entry
                return true
            }
            return false
        }
    }

    /// Invalidates all pending/approved confirmations (e.g., on Dual-Esc, takeover, or lease revocation).
    public func invalidateAll() {
        let (callbacks, observers) = lock.withLock { state -> ([@Sendable () -> Void], [@Sendable () -> Void]) in
            var allCbs: [@Sendable () -> Void] = []
            var changed = false
            for (id, var entry) in state.entries where entry.decision == .pending || entry.decision == .approved {
                changed = true
                entry.decision = .cancelled
                allCbs.append(contentsOf: entry.waiters.values)
                entry.waiters.removeAll()
                state.entries[id] = entry
            }
            if state.activeConfirmationId != nil { changed = true }
            state.activeConfirmationId = nil
            return (allCbs, changed ? Array(state.observers.values) : [])
        }
        for cb in callbacks { cb() }
        for obs in observers { obs() }
    }

    /// Waits interruptibly for user confirmation or rejection, waking immediately on gate/request cancellation.
    public func waitForDecision(
        confirmationId: String,
        timeoutMs: Int,
        gate: CancellationGate,
        entryGen: UInt64,
        isRequestCancelled: @escaping @Sendable () -> Bool,
        onRegisterCancel: ((@escaping @Sendable () -> Void) -> Void)? = nil
    ) -> ConfirmationDecision {
        let sem = DispatchSemaphore(value: 0)
        let wokeOnce = OSAllocatedUnfairLock(initialState: false)
        let wake: @Sendable () -> Void = {
            let shouldSignal = wokeOnce.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldSignal { sem.signal() }
        }

        let waiterId = UUID()
        let immediateDecision: ConfirmationDecision? = lock.withLock { state in
            guard var entry = state.entries[confirmationId] else { return .cancelled }
            if entry.decision != .pending {
                return entry.decision
            }
            entry.waiters[waiterId] = wake
            state.entries[confirmationId] = entry
            return nil
        }
        if let immediateDecision {
            return immediateDecision
        }

        onRegisterCancel?(wake)
        let gateToken = gate.registerWaiter(expectedGeneration: entryGen, onCancel: wake)
        if isRequestCancelled() {
            wake()
        }
        _ = sem.wait(timeout: .now() + .milliseconds(max(1, timeoutMs)))
        if let gateToken {
            gate.unregisterWaiter(gateToken)
        }

        let (finalDecision, observers) = lock.withLock { state -> (ConfirmationDecision, [@Sendable () -> Void]) in
            guard var entry = state.entries[confirmationId] else { return (.cancelled, []) }
            entry.waiters.removeValue(forKey: waiterId)
            var changed = false
            if isRequestCancelled() || gate.currentGeneration() != entryGen || !gate.snapshot().isDispatchOpen {
                if entry.decision == .pending {
                    entry.decision = .cancelled
                    if state.activeConfirmationId == confirmationId { state.activeConfirmationId = nil }
                    changed = true
                }
                state.entries[confirmationId] = entry
                return (.cancelled, changed ? Array(state.observers.values) : [])
            }
            if entry.decision == .pending {
                entry.decision = .expired
                if state.activeConfirmationId == confirmationId { state.activeConfirmationId = nil }
                changed = true
            }
            state.entries[confirmationId] = entry
            return (entry.decision, changed ? Array(state.observers.values) : [])
        }
        for obs in observers { obs() }
        return finalDecision
    }
}
