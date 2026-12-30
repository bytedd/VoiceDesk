import Foundation
import os

public enum StopReason: String, Sendable, Codable {
    case userStopButton = "user_stop_button"
    case pushToTalkInterrupt = "push_to_talk_interrupt"
    case voiceStopKeyword = "voice_stop_keyword"
    case dualEsc = "dual_esc"
    case humanInputTakeover = "human_input_takeover"
    case controlChannelDisconnected = "control_channel_disconnected"
    case leaseExpired = "lease_expired"
    case mcpRequestCancelled = "mcp_request_cancelled"
}

/// Short-lived task lease issued by the trusted host/control channel (Appendix A1.2).
public struct TaskLease: Sendable, Codable, Equatable {
    public let taskId: String
    public let sessionId: String
    public let taskGeneration: UInt64
    public let allowedWindowIds: Set<Int>
    public let allowIsolatedWrite: Bool
    public let allowIsolatedSearchSubmit: Bool
    public let allowVisualCrop: Bool
    public let requireSideEffectConfirmation: Bool
    public let allowDynamicStandardWindows: Bool
    public let expiresAtUptimeNs: UInt64

    public init(
        taskId: String,
        sessionId: String,
        taskGeneration: UInt64,
        allowedWindowIds: Set<Int>,
        allowIsolatedWrite: Bool,
        allowIsolatedSearchSubmit: Bool,
        allowVisualCrop: Bool = false,
        requireSideEffectConfirmation: Bool = false,
        allowDynamicStandardWindows: Bool = false,
        ttlMs: UInt64,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.taskId = taskId
        self.sessionId = sessionId
        self.taskGeneration = taskGeneration
        self.allowedWindowIds = allowedWindowIds
        self.allowIsolatedWrite = allowIsolatedWrite
        self.allowIsolatedSearchSubmit = allowIsolatedSearchSubmit
        self.allowVisualCrop = allowVisualCrop
        self.requireSideEffectConfirmation = requireSideEffectConfirmation
        self.allowDynamicStandardWindows = allowDynamicStandardWindows
        self.expiresAtUptimeNs = nowUptimeNs &+ (ttlMs &* 1_000_000)
    }

    public func isExpired(at uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        uptimeNs >= expiresAtUptimeNs
    }
}

public struct GateSnapshot: Sendable, Codable, Equatable {
    public let generation: UInt64
    public let isDispatchOpen: Bool
    public let lastStopReason: StopReason?
    public let lastCloseLatencyMs: Double?
    public let lastDispatchedStep: Int?
    public let inFlightStep: Int?
    public let activeLeaseTaskId: String?
    public let activeLeaseSessionId: String?
}

/// Lock-protected local cancellation gate shared by push-to-talk, Dual-Esc, takeover monitor,
/// local control socket, and the step dispatcher. Never waits for the LLM or an in-flight MCP turn.
public final class CancellationGate: Sendable {
    private struct State: Sendable {
        var generation: UInt64 = 1
        var isDispatchOpen: Bool = false
        var lastStopReason: StopReason?
        var lastCloseLatencyNs: UInt64?
        var activeLease: TaskLease?
        var lastDispatchedStep: Int?
        var inFlightStep: Int?
        var dispatchedSearchLedger: Set<String> = []
        var dispatchedStepLedger: Set<String> = []
        var waiters: [UUID: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let dynamicWindowAuthorizer: @Sendable (Int) -> Bool

    public init(dynamicWindowAuthorizer: (@Sendable (Int) -> Bool)? = nil) {
        self.dynamicWindowAuthorizer = dynamicWindowAuthorizer ?? { windowId in
            AXProbe.isDynamicStandardWindowAuthorized(windowId: windowId)
        }
    }

    private func isWindowAllowed(_ windowId: Int, under lease: TaskLease) -> Bool {
        if lease.allowedWindowIds.contains(windowId) {
            return true
        }
        guard lease.allowDynamicStandardWindows else { return false }
        return dynamicWindowAuthorizer(windowId)
    }

    /// Install a short-lived task lease and open the dispatch gate for that generation.
    @discardableResult
    public func grantLease(_ lease: TaskLease) -> UInt64 {
        let (newGen, callbacks) = lock.withLock { state -> (UInt64, [@Sendable () -> Void]) in
            // A new lease invalidates any previously active dispatch generation so stale in-flight plans stop.
            state.generation &+= 1
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let remainingNs = lease.expiresAtUptimeNs > nowNs ? (lease.expiresAtUptimeNs - nowNs) : 0
            let syncedLease = TaskLease(
                taskId: lease.taskId,
                sessionId: lease.sessionId,
                taskGeneration: state.generation,
                allowedWindowIds: lease.allowedWindowIds,
                allowIsolatedWrite: lease.allowIsolatedWrite,
                allowIsolatedSearchSubmit: lease.allowIsolatedSearchSubmit,
                allowVisualCrop: lease.allowVisualCrop,
                requireSideEffectConfirmation: lease.requireSideEffectConfirmation,
                allowDynamicStandardWindows: lease.allowDynamicStandardWindows,
                ttlMs: remainingNs / 1_000_000,
                nowUptimeNs: nowNs
            )
            state.activeLease = syncedLease
            state.isDispatchOpen = !syncedLease.isExpired(at: nowNs)
            state.lastStopReason = nil
            state.lastDispatchedStep = nil
            state.inFlightStep = nil
            if state.dispatchedStepLedger.count > 512 {
                let prefix = "\(lease.taskId)|"
                state.dispatchedStepLedger = state.dispatchedStepLedger.filter { $0.hasPrefix(prefix) }
            }
            if state.dispatchedSearchLedger.count > 512 {
                let prefix = "\(lease.taskId)|"
                state.dispatchedSearchLedger = state.dispatchedSearchLedger.filter { $0.hasPrefix(prefix) }
            }
            let cbs = Array(state.waiters.values)
            state.waiters.removeAll()
            return (state.generation, cbs)
        }
        for cb in callbacks {
            cb()
        }
        return newGen
    }

    /// Refresh TTL of the active lease without ever reopening a stopped dispatch gate.
    @discardableResult
    public func renewLease(
        taskId: String,
        sessionId: String,
        ttlMs: UInt64,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        lock.withLock { state in
            guard state.isDispatchOpen,
                  let lease = state.activeLease,
                  lease.taskId == taskId,
                  lease.sessionId == sessionId,
                  !lease.isExpired(at: nowUptimeNs) else {
                return false
            }
            state.activeLease = TaskLease(
                taskId: lease.taskId,
                sessionId: lease.sessionId,
                taskGeneration: lease.taskGeneration,
                allowedWindowIds: lease.allowedWindowIds,
                allowIsolatedWrite: lease.allowIsolatedWrite,
                allowIsolatedSearchSubmit: lease.allowIsolatedSearchSubmit,
                allowVisualCrop: lease.allowVisualCrop,
                requireSideEffectConfirmation: lease.requireSideEffectConfirmation,
                allowDynamicStandardWindows: lease.allowDynamicStandardWindows,
                ttlMs: ttlMs,
                nowUptimeNs: nowUptimeNs
            )
            return true
        }
    }

    /// Authorize a read-only window query against the real active lease whitelist (never synthesizes scope).
    public func authorizeRead(
        windowId: Int,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Result<TaskLease, ExecutionErrorCode> {
        lock.withLock { state in
            guard state.isDispatchOpen, let lease = state.activeLease else {
                return .failure(.denied)
            }
            if lease.isExpired(at: nowUptimeNs) {
                state.isDispatchOpen = false
                state.lastStopReason = .leaseExpired
                state.activeLease = nil
                return .failure(.denied)
            }
            guard isWindowAllowed(windowId, under: lease) else {
                return .failure(.denied)
            }
            return .success(lease)
        }
    }

    /// Close the dispatch gate immediately, bump cancellation generation, revoke write permission,
    /// and wake all waiting `await`/backoff polls in microseconds.
    @discardableResult
    public func trip(
        reason: StopReason,
        triggerUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> (newGeneration: UInt64, closeLatencyNs: UInt64, lastDispatched: Int?, inFlight: Int?) {
        let (result, callbacks) = lock.withLock { state -> ((UInt64, UInt64, Int?, Int?), [@Sendable () -> Void]) in
            state.generation &+= 1
            state.isDispatchOpen = false
            state.lastStopReason = reason
            state.activeLease = nil
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let latencyNs = nowNs >= triggerUptimeNs ? (nowNs - triggerUptimeNs) : 0
            state.lastCloseLatencyNs = latencyNs
            let cbs = Array(state.waiters.values)
            state.waiters.removeAll()
            return ((state.generation, latencyNs, state.lastDispatchedStep, state.inFlightStep), cbs)
        }
        for cb in callbacks {
            cb()
        }
        return result
    }

    /// Atomically verify generation, lease validity, window scope, and step/search deduplication
    /// in one critical section before dispatching an action (Appendix A3 & A4).
    public func acquireDispatchSlot(
        expectedGeneration: UInt64,
        windowId: Int?,
        stepNumber: Int,
        requiresWrite: Bool,
        searchIdempotencyKey: String? = nil,
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        planId: String = "default"
    ) -> Result<TaskLease, ExecutionErrorCode> {
        lock.withLock { state in
            guard state.generation == expectedGeneration, state.isDispatchOpen else {
                return .failure(.cancelled)
            }
            guard let lease = state.activeLease else {
                return .failure(.denied)
            }
            if lease.isExpired(at: nowUptimeNs) {
                state.isDispatchOpen = false
                state.lastStopReason = .leaseExpired
                state.activeLease = nil
                return .failure(.denied)
            }
            if state.inFlightStep != nil {
                return .failure(.busy)
            }
            if let wid = windowId, !isWindowAllowed(wid, under: lease) {
                return .failure(.denied)
            }
            if requiresWrite && !lease.allowIsolatedWrite {
                return .failure(.denied)
            }
            // A3: deduplicate by (host task ID, plan version/request ID, step number).
            // Different batches under the same lease carry distinct planIds and do not collide on step 1.
            let stepKey = "\(lease.taskId)|\(planId)|\(stepNumber)"
            if state.dispatchedStepLedger.contains(stepKey) {
                return .failure(.denied)
            }
            if let searchKey = searchIdempotencyKey {
                guard lease.allowIsolatedSearchSubmit else {
                    return .failure(.denied)
                }
                let fullSearchKey = "\(lease.taskId)|\(lease.taskGeneration)|\(searchKey)"
                if state.dispatchedSearchLedger.contains(fullSearchKey) {
                    return .failure(.denied)
                }
                state.dispatchedSearchLedger.insert(fullSearchKey)
            }
            state.dispatchedStepLedger.insert(stepKey)
            state.inFlightStep = stepNumber
            state.lastDispatchedStep = stepNumber
            return .success(lease)
        }
    }

    public func completeInFlightStep(_ stepNumber: Int) {
        lock.withLock { state in
            if state.inFlightStep == stepNumber {
                state.inFlightStep = nil
            }
        }
    }

    public func currentGeneration() -> UInt64 {
        lock.withLock { $0.generation }
    }

    public func snapshot() -> GateSnapshot {
        lock.withLock { state in
            GateSnapshot(
                generation: state.generation,
                isDispatchOpen: state.isDispatchOpen,
                lastStopReason: state.lastStopReason,
                lastCloseLatencyMs: state.lastCloseLatencyNs.map { Double($0) / 1_000_000.0 },
                lastDispatchedStep: state.lastDispatchedStep,
                inFlightStep: state.inFlightStep,
                activeLeaseTaskId: state.activeLease?.taskId,
                activeLeaseSessionId: state.activeLease?.sessionId
            )
        }
    }

    /// Registers a cancellation wakeup listener for bounded `await`/backoff waits.
    /// If `expectedGeneration` is already stale or the gate is closed, invokes `onCancel` immediately and returns nil.
    public func registerWaiter(
        expectedGeneration: UInt64,
        onCancel: @escaping @Sendable () -> Void
    ) -> UUID? {
        let (token, fireNow) = lock.withLock { state -> (UUID?, Bool) in
            guard state.generation == expectedGeneration, state.isDispatchOpen else {
                return (nil, true)
            }
            let id = UUID()
            state.waiters[id] = onCancel
            return (id, false)
        }
        if fireNow {
            onCancel()
        }
        return token
    }

    public func unregisterWaiter(_ id: UUID) {
        _ = lock.withLock { state in
            state.waiters.removeValue(forKey: id)
        }
    }
}

/// Detects double-Esc presses within a bounded window (default 400 ms) and immediately trips `CancellationGate`.
public final class DualEscDetector: Sendable {
    private let windowNs: UInt64
    private let gate: CancellationGate
    private let lastEscNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)

    public init(gate: CancellationGate, maxIntervalMs: UInt64 = 400) {
        self.gate = gate
        self.windowNs = maxIntervalMs * 1_000_000
    }

    /// Feed an Esc keyDown timestamp (`DispatchTime.now().uptimeNanoseconds`).
    /// Returns `(triggered: true, closeLatencyNs)` on the second Esc within `maxIntervalMs`.
    public func recordEscPress(at uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> (triggered: Bool, closeLatencyNs: UInt64?) {
        let shouldTrip = lastEscNs.withLock { prev -> Bool in
            if let p = prev, uptimeNs >= p, (uptimeNs - p) <= windowNs {
                prev = nil
                return true
            }
            prev = uptimeNs
            return false
        }
        if shouldTrip {
            let res = gate.trip(reason: .dualEsc, triggerUptimeNs: uptimeNs)
            return (true, res.closeLatencyNs)
        }
        return (false, nil)
    }
}

/// Strict task-period local voice stop phrase classifier (Appendix B2: 0 missed stop commands, <= 1% false stops on non-command '停').
public enum LocalStopPhraseMatcher {
    private static let exactCommands: Set<String> = [
        "停", "停止", "停下", "停一下", "马上停", "立刻停", "别动", "取消", "停停", "停停停", "打断", "打断一下"
    ]

    /// Non-stop compounds containing '停' that must NOT falsely trip the gate when spoken inside task dictation.
    private static let negativeCompounds: [String] = [
        "停车场", "停车", "停顿", "停电", "停靠", "停机", "停火", "停留", "停泊", "停牌", "停课", "停业", "停滞", "不停"
    ]

    public static func isStopCommand(_ transcript: String) -> Bool {
        let trimmed = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。，！？,.!?、 "))
        if trimmed.isEmpty { return false }
        if exactCommands.contains(trimmed) { return true }
        for neg in negativeCompounds where trimmed.contains(neg) {
            return false
        }
        if trimmed.hasPrefix("停止执行") || trimmed.hasPrefix("立刻停止") || trimmed.hasPrefix("马上停止") {
            return true
        }
        return false
    }
}
