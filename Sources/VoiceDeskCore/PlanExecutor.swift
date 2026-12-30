import CoreGraphics
import Foundation
import os

/// Holds at most ONE currently active sleep wakeup closure per plan execution (bounded memory, immediate request-cancel wake).
private final class PlanCancelWakeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var currentWake: (() -> Void)?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func setCurrentWake(_ cb: (() -> Void)?) {
        let fireNow: Bool
        lock.lock()
        currentWake = cb
        fireNow = cancelled && cb != nil
        lock.unlock()
        if fireNow { cb?() }
    }

    func cancel() {
        let cb: (() -> Void)?
        lock.lock()
        cancelled = true
        cb = currentWake
        currentWake = nil
        lock.unlock()
        cb?()
    }
}

/// Executes a fully validated v0.5 `act` plan across Phase 1 / Phase 2 / Phase 3 with strict stage capability gating.
/// Never replays a timed-out action; aborts on cancellation generation change, lease loss, window move, or focus change.
public final class PlanExecutor: @unchecked Sendable {
    private let gate: CancellationGate
    private let scopeStore: ScopeStore
    private let backend: ExecutionBackend
    private let confirmationLedger: SideEffectConfirmationLedger?
    private let visualHandleStore: VisualHandleStore?
    private let overlayTracker: ExecutionOverlayTracker?
    private let stage: ExecutionStage
    private let planTimeoutNs: UInt64 = 15_000_000_000 // Appendix A3: total plan budget 15 s
    private let confirmationTimeoutMs: Int = 30_000 // Dedicated human confirmation budget (excluded from 15 s plan execution budget)

    public init(
        gate: CancellationGate,
        scopeStore: ScopeStore,
        backend: ExecutionBackend,
        confirmationLedger: SideEffectConfirmationLedger? = nil,
        visualHandleStore: VisualHandleStore? = nil,
        overlayTracker: ExecutionOverlayTracker? = nil,
        stage: ExecutionStage = .p1
    ) {
        self.gate = gate
        self.scopeStore = scopeStore
        self.backend = backend
        self.confirmationLedger = confirmationLedger
        self.visualHandleStore = visualHandleStore
        self.overlayTracker = overlayTracker
        self.stage = stage
    }

    private enum BoundTarget {
        case ax(AXTreeNode)
        case visual(VisualHandleRecord)
    }

    private struct RuntimeState {
        let entryGen: UInt64
        var completed = 0
        var currentRev: Int
        var dispatchedWrites = 0
        var unverifiedWrites = 0
        var lastDispatchedStep: Int?
        var lastActionHandle: String?
        var lastFillText: String?
        var lastFoundNodes: [AXTreeNode] = []
        var lastFoundVisual: VisualHandleRecord?
        var lastScanComplete = false
        var uniqueBound: BoundTarget?
        var planDeadlineNs: UInt64

        var effect: EffectState {
            if unverifiedWrites > 0 { return .unknown }
            if dispatchedWrites > 0 { return .verified }
            return .none
        }
    }

    public func execute(
        plan: ValidatedActPlan,
        planId: String,
        entryGen: UInt64,
        isRequestCancelled: @escaping @Sendable () -> Bool,
        onRegisterRequestCancel: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) -> PlanExecutionReport {
        guard let scopeRec = scopeStore.record(scopeId: plan.scope) else {
            return report(plan: plan, state: nil, status: .blocked, code: .staleScope, failedStep: 1, detail: "Unknown scope handle")
        }
        let cancelBox = PlanCancelWakeBox()
        defer { cancelBox.setCurrentWake(nil) }
        onRegisterRequestCancel { cancelBox.cancel() }

        let startNs = DispatchTime.now().uptimeNanoseconds
        var state = RuntimeState(entryGen: entryGen, currentRev: scopeRec.rev, planDeadlineNs: startNs &+ planTimeoutNs)

        // Entry snapshot rev check (Appendix A3).
        if plan.rev != scopeRec.rev {
            return report(
                plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: 1,
                detail: "Snapshot rev mismatch: plan rev \(plan.rev) vs current rev \(scopeRec.rev)"
            )
        }

        // Strict stage capability gating upfront (before dispatching any step).
        for (idx, step) in plan.steps.enumerated() {
            let stepNo = idx + 1
            switch step {
            case .findVisual:
                if stage < .p3 {
                    return report(
                        plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo,
                        detail: "find_visual requires Phase 3 (p3_vision); current stage is \(stage.capabilityName)"
                    )
                }
            case .doClick, .doScroll:
                if stage < .p2 {
                    return report(
                        plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo,
                        detail: "Phase 2 action requires stage >= p2_side_effect; current stage is \(stage.capabilityName)"
                    )
                }
            case .doSubmit(let intent) where intent != .search:
                if stage < .p2 {
                    return report(
                        plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo,
                        detail: "submit(intent='\(intent.rawValue)') requires stage >= p2_side_effect; current stage is \(stage.capabilityName)"
                    )
                }
            default:
                break
            }
        }

        for (idx, step) in plan.steps.enumerated() {
            let stepNo = idx + 1

            if let early = checkCancelled(plan: plan, state: state, stepNo: stepNo, isRequestCancelled: isRequestCancelled, label: "before step \(stepNo)") {
                publishInterrupted("已停止执行")
                return early
            }
            guard let recNow = scopeStore.record(scopeId: plan.scope) else {
                publishInterrupted("目标窗口已失效")
                return report(plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo, detail: "Scope handle expired")
            }
            if case .failure(let code) = gate.authorizeRead(windowId: recNow.windowId) {
                let status: PlanExecutionStatus = (gate.snapshot().lastStopReason != nil) ? .cancelled : .blocked
                publishInterrupted(status == .cancelled ? "已停止执行" : "窗口授权已过期")
                return report(plan: plan, state: state, status: status, code: status == .cancelled ? .cancelled : code, failedStep: stepNo, detail: "Task lease expired or window authorization revoked")
            }

            switch step {
            case .find(let selector):
                do {
                    let scan = try backend.scanScope(scope: plan.scope, withinHandle: selector.within)
                    let nodes = SelectorMatcher.filter(root: scan.root, selector: selector)
                    state.lastFoundNodes = nodes
                    state.lastFoundVisual = nil
                    state.lastScanComplete = scan.isComplete
                    state.uniqueBound = nil
                    state.completed = stepNo
                } catch {
                    publishInterrupted("目标窗口状态已失效")
                    return report(plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo, detail: "Scope or within handle no longer valid: \(error)")
                }

            case .findVisual(let vref):
                guard let vStore = visualHandleStore else {
                    return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Visual handle store not configured")
                }
                switch vStore.resolve(vref: vref, scope: plan.scope, currentRev: state.currentRev) {
                case .success(let vRec):
                    state.lastFoundVisual = vRec
                    state.lastFoundNodes = []
                    state.lastScanComplete = true
                    state.uniqueBound = nil
                    state.completed = stepNo
                case .failure(let code):
                    publishInterrupted(code == .staleScope ? "画面已变化，请重新识别" : "未找到视觉目标")
                    return report(plan: plan, state: state, status: .blocked, code: code, failedStep: stepNo, detail: "Visual handle '\(vref)' lookup failed: \(code.rawValue)")
                }

            case .assertUnique:
                if let visual = state.lastFoundVisual {
                    state.uniqueBound = .visual(visual)
                    state.completed = stepNo
                    continue
                }
                if !state.lastScanComplete {
                    return report(plan: plan, state: state, status: .blocked, code: .insufficientEvidence, failedStep: stepNo, detail: "AX scan was truncated or timed out; cannot infer global uniqueness")
                }
                if state.lastFoundNodes.isEmpty {
                    publishInterrupted("未找到匹配控件")
                    return report(plan: plan, state: state, status: .blocked, code: .notFound, failedStep: stepNo, detail: "No AX element matched the exact selector")
                }
                if state.lastFoundNodes.count > 1 {
                    publishInterrupted("找到 \(state.lastFoundNodes.count) 个同名项，请确认")
                    return report(
                        plan: plan, state: state, status: .blocked, code: .ambiguous, failedStep: stepNo,
                        detail: "Selector matched \(state.lastFoundNodes.count) elements; refusing to pick first",
                        candidates: state.lastFoundNodes,
                        totalMatches: state.lastFoundNodes.count
                    )
                }
                state.uniqueBound = .ax(state.lastFoundNodes[0])
                state.completed = stepNo

            case .doOpen:
                guard case .ax(let bound) = state.uniqueBound else {
                    return missingBindingReport(plan: plan, state: state, stepNo: stepNo)
                }
                if let pre = preDispatchFailure(plan: plan, state: state, stepNo: stepNo, scopeRec: recNow, requiresSearchLease: false) {
                    return pre
                }
                guard ["AXLink", "AXRadioButton"].contains(bound.snapshot.role) else {
                    return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "open is restricted to navigation roles (AXLink/AXRadioButton)")
                }
                let targetRect = backend.elementFrame(handle: bound.handle, scope: plan.scope).map { OverlayRect($0) }
                if let confErr = ensureSideEffectConfirmed(
                    plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                    forceHighRisk: false,
                    actionTypeLabel: "导航点击",
                    targetSummary: "\(bound.snapshot.role) (\(bound.snapshot.text ?? bound.handle))",
                    actionSummary: "open (AXPress)",
                    contentPreview: bound.snapshot.text ?? bound.handle,
                    consequence: "将在已授权窗口中点击导航控件，且仅执行一次。",
                    targetHandleForStability: bound.handle,
                    targetFrame: targetRect,
                    cancelBox: cancelBox,
                    isRequestCancelled: isRequestCancelled
                ) {
                    return confErr
                }
                publishExecuting("正在打开「\(bound.snapshot.text ?? "链接")」…", frame: targetRect)
                if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                    return slotErr
                }
                let ok = backend.press(handle: bound.handle, scope: plan.scope)
                gate.completeInFlightStep(stepNo)
                if ok {
                    markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                } else {
                    return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "AXPress for open returned an error; effect unconfirmed")
                }

            case .doClick(let clickType):
                guard let bound = state.uniqueBound else {
                    return missingBindingReport(plan: plan, state: state, stepNo: stepNo)
                }
                if let pre = preDispatchFailure(plan: plan, state: state, stepNo: stepNo, scopeRec: recNow, requiresSearchLease: false) {
                    return pre
                }
                switch bound {
                case .ax(let node):
                    if node.snapshot.isSensitive || node.snapshot.role == "AXSecureTextField" {
                        return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Refusing to click sensitive field")
                    }
                    let label = node.snapshot.text ?? node.snapshot.title ?? node.snapshot.placeholder
                    let isHighRisk = HighRiskActionClassifier.isHighRiskClick(role: node.snapshot.role, label: label)
                    let targetRect = backend.elementFrame(handle: node.handle, scope: plan.scope).map { OverlayRect($0) }
                    if let confErr = ensureSideEffectConfirmed(
                        plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                        forceHighRisk: isHighRisk,
                        actionTypeLabel: isHighRisk ? "高危点击" : (clickType == .double ? "双击控件" : (clickType == .right ? "右键控件" : "点击控件")),
                        targetSummary: "\(node.snapshot.role) (\(label ?? node.handle))",
                        actionSummary: clickType == .single ? "click (AXPress)" : "click (\(clickType.rawValue))",
                        contentPreview: label ?? node.handle,
                        consequence: isHighRisk ? "该按钮可能触发发送、提交、支付或删除等外部副作用，请确认后执行一次。" : "将在已授权窗口中点击该控件一次。",
                        targetHandleForStability: node.handle,
                        targetFrame: targetRect,
                        cancelBox: cancelBox,
                        isRequestCancelled: isRequestCancelled
                    ) {
                        return confErr
                    }
                    publishExecuting("正在点击「\(label ?? "控件")」…", frame: targetRect)
                    state.lastActionHandle = node.handle
                    if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                        return slotErr
                    }
                    let ok = backend.press(handle: node.handle, scope: plan.scope, clickType: clickType)
                    gate.completeInFlightStep(stepNo)
                    if ok {
                        markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                    } else {
                        return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "AXPress/click failed; effect unconfirmed")
                    }

                case .visual(let vRec):
                    guard let currentWinFrame = backend.windowFrame(scope: plan.scope) else {
                        return report(plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo, detail: "Unable to verify current window frame for visual click")
                    }
                    let mapped: (point: CGPoint, screenRect: CGRect)
                    switch VisionCoordinateMapper.mapToScreenPoint(handle: vRec, currentWindowFrame: currentWinFrame) {
                    case .success(let res): mapped = res
                    case .failure(let code):
                        publishInterrupted("窗口已移动或缩放，视觉坐标已失效")
                        return report(plan: plan, state: state, status: .blocked, code: code, failedStep: stepNo, detail: "Visual handle '\(vRec.vref)' invalidated: window moved or resized")
                    }
                    let isHighRisk = HighRiskActionClassifier.isHighRiskClick(role: nil, label: vRec.text)
                    let targetRect = OverlayRect(mapped.screenRect)
                    if let confErr = ensureSideEffectConfirmed(
                        plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                        forceHighRisk: isHighRisk,
                        actionTypeLabel: isHighRisk ? "视觉高危点击" : "视觉点击",
                        targetSummary: "视觉句柄 \(vRec.vref) (\(vRec.text))",
                        actionSummary: clickType == .single ? "click (vref \(vRec.vref))" : "click (\(clickType.rawValue), vref \(vRec.vref))",
                        contentPreview: vRec.text,
                        consequence: "将在已验证的视觉区域中心执行一次点击（若窗口移动立即作废）。",
                        targetHandleForStability: nil,
                        targetFrame: targetRect,
                        cancelBox: cancelBox,
                        isRequestCancelled: isRequestCancelled
                    ) {
                        return confErr
                    }
                    // Re-verify window frame stability right before dispatching CGEvent click.
                    if let winAfter = backend.windowFrame(scope: plan.scope),
                       case .failure(let code) = VisionCoordinateMapper.mapToScreenPoint(handle: vRec, currentWindowFrame: winAfter) {
                        return report(plan: plan, state: state, status: .blocked, code: code, failedStep: stepNo, detail: "Window moved right before visual click dispatch")
                    }
                    publishExecuting("正在点击「\(vRec.text)」…", frame: targetRect)
                    if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                        return slotErr
                    }
                    let ok = backend.clickAtScreenPoint(mapped.point, clickType: clickType)
                    gate.completeInFlightStep(stepNo)
                    if ok {
                        markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                    } else {
                        return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "Visual CGEvent click failed; effect unconfirmed")
                    }
                }

            case .doFill(let text, let replace):
                guard case .ax(let bound) = state.uniqueBound else {
                    return missingBindingReport(plan: plan, state: state, stepNo: stepNo)
                }
                if bound.snapshot.isSensitive || bound.snapshot.role == "AXSecureTextField" {
                    return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Refusing to fill sensitive secure text field")
                }
                guard bound.snapshot.editable == true else {
                    return report(plan: plan, state: state, status: .blocked, code: .insufficientEvidence, failedStep: stepNo, detail: "Field editability is not confirmed via settable AXValue")
                }
                if let pre = preDispatchFailure(plan: plan, state: state, stepNo: stepNo, scopeRec: recNow, requiresSearchLease: false) {
                    return pre
                }
                let liveSnap = backend.readSnapshot(forHandle: bound.handle, scope: plan.scope)
                if !replace, let existing = liveSnap?.value, !existing.isEmpty, existing != text {
                    return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Field already contains a different non-empty draft; refusing to overwrite (pass replace:true to overwrite)")
                }

                state.lastActionHandle = bound.handle
                state.lastFillText = text

                if liveSnap?.value == text {
                    state.completed = stepNo
                    continue
                }

                let targetRect = backend.elementFrame(handle: bound.handle, scope: plan.scope).map { OverlayRect($0) }
                if let confErr = ensureSideEffectConfirmed(
                    plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                    forceHighRisk: false,
                    actionTypeLabel: replace ? "覆盖文本" : "写入文本",
                    targetSummary: "\(bound.snapshot.role) (\(bound.snapshot.placeholder ?? bound.handle))",
                    actionSummary: replace ? "fill (覆盖文本)" : "fill (写入文本)",
                    contentPreview: text,
                    consequence: replace ? "将覆盖已授权窗口中该输入框的已有文本，且仅执行一次。" : "将向已授权窗口的空白输入框写入文本，且仅执行一次。",
                    targetHandleForStability: bound.handle,
                    targetFrame: targetRect,
                    cancelBox: cancelBox,
                    isRequestCancelled: isRequestCancelled
                ) {
                    return confErr
                }

                publishExecuting("正在填写草稿…", frame: targetRect)
                if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                    return slotErr
                }
                let ok = backend.setValue(handle: bound.handle, scope: plan.scope, text: text, replaceExisting: replace)
                gate.completeInFlightStep(stepNo)
                if ok {
                    markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                } else {
                    return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "AXValue set failed; write effect unconfirmed")
                }

            case .doScroll(let direction, let amount):
                if let pre = preDispatchFailure(plan: plan, state: state, stepNo: stepNo, scopeRec: recNow, requiresSearchLease: false) {
                    return pre
                }
                let containerHandle: String?
                if case .ax(let node) = state.uniqueBound {
                    containerHandle = node.handle
                } else {
                    containerHandle = nil
                }
                let targetRect = (containerHandle.flatMap { backend.elementFrame(handle: $0, scope: plan.scope) } ?? backend.windowFrame(scope: plan.scope)).map { OverlayRect($0) }
                publishExecuting("正在向\(directionLabel(direction))滚动…", frame: targetRect)
                if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                    return slotErr
                }
                let ok = backend.scroll(scope: plan.scope, direction: direction, amount: amount, targetHandle: containerHandle)
                gate.completeInFlightStep(stepNo)
                if ok {
                    markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                } else {
                    return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "Scroll dispatch failed; effect unconfirmed")
                }

            case .doSubmit(let intent):
                guard let bound = state.uniqueBound else {
                    return missingBindingReport(plan: plan, state: state, stepNo: stepNo)
                }
                if intent == .search {
                    guard case .ax(let node) = bound else {
                        return missingBindingReport(plan: plan, state: state, stepNo: stepNo)
                    }
                    if let pre = preDispatchFailure(plan: plan, state: state, stepNo: stepNo, scopeRec: recNow, requiresSearchLease: true) {
                        return pre
                    }
                    guard let priorQuery = state.lastFillText else {
                        return report(plan: plan, state: state, status: .blocked, code: .invalidPlan, failedStep: stepNo, detail: "submit requires prior verified fill")
                    }
                    if resultConditionAlreadyMet(plan: plan, afterIndex: idx, query: priorQuery, scope: plan.scope) {
                        state.lastActionHandle = node.handle
                        state.completed = stepNo
                        continue
                    }
                    let resolution = backend.resolveSearchSubmitButton(searchFieldHandle: node.handle, scope: plan.scope)
                    let buttonHandle: String
                    switch resolution {
                    case .button(let h): buttonHandle = h
                    case .insufficientEvidence(let reason):
                        return report(plan: plan, state: state, status: .blocked, code: .insufficientEvidence, failedStep: stepNo, detail: reason)
                    }
                    let targetRect = backend.elementFrame(handle: buttonHandle, scope: plan.scope).map { OverlayRect($0) }
                    if let confErr = ensureSideEffectConfirmed(
                        plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                        forceHighRisk: false,
                        actionTypeLabel: "搜索提交",
                        targetSummary: "\(node.snapshot.role) 搜索按钮 (\(buttonHandle))",
                        actionSummary: "submit (搜索提交)",
                        contentPreview: priorQuery,
                        consequence: "将点击关联搜索按钮提交查询，且仅执行一次（绝不重试）。",
                        targetHandleForStability: buttonHandle,
                        targetFrame: targetRect,
                        cancelBox: cancelBox,
                        isRequestCancelled: isRequestCancelled
                    ) {
                        return confErr
                    }
                    publishExecuting("正在提交搜索…", frame: targetRect)
                    state.lastActionHandle = node.handle
                    let fieldSelector = selectorKeyForField(node.snapshot)
                    if let slotErr = acquireSlot(
                        plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId,
                        requiresWrite: true, searchKey: "\(plan.scope)|\(fieldSelector)", planId: planId
                    ) {
                        return slotErr
                    }
                    let ok = backend.press(handle: buttonHandle, scope: plan.scope)
                    gate.completeInFlightStep(stepNo)
                    if ok {
                        markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                    } else {
                        return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "Associated search button AXPress failed; submit effect unconfirmed")
                    }
                } else {
                    // Phase 2 high-risk intents: send / form_submit / delete / confirm — MANDATORY independent confirmation!
                    if let pre = preDispatchFailure(plan: plan, state: state, stepNo: stepNo, scopeRec: recNow, requiresSearchLease: false) {
                        return pre
                    }
                    switch bound {
                    case .ax(let node):
                        let label = node.snapshot.text ?? node.snapshot.title ?? node.handle
                        let preview = state.lastFillText ?? label
                        let targetRect = backend.elementFrame(handle: node.handle, scope: plan.scope).map { OverlayRect($0) }
                        if let confErr = ensureSideEffectConfirmed(
                            plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                            forceHighRisk: true,
                            actionTypeLabel: intent.displayLabel,
                            targetSummary: "\(node.snapshot.role) (\(label))",
                            actionSummary: "submit (\(intent.rawValue))",
                            contentPreview: preview,
                            consequence: "该动作将产生真实外部副作用（\(intent.displayLabel)），需您亲手确认后仅执行一次。",
                            targetHandleForStability: node.handle,
                            targetFrame: targetRect,
                            cancelBox: cancelBox,
                            isRequestCancelled: isRequestCancelled
                        ) {
                            return confErr
                        }
                        publishExecuting("正在执行\(intent.displayLabel)…", frame: targetRect)
                        state.lastActionHandle = node.handle
                        if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                            return slotErr
                        }
                        let ok = backend.press(handle: node.handle, scope: plan.scope)
                        gate.completeInFlightStep(stepNo)
                        if ok {
                            markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                        } else {
                            return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "High-risk submit AXPress failed; effect unconfirmed")
                        }

                    case .visual(let vRec):
                        guard let currentWinFrame = backend.windowFrame(scope: plan.scope) else {
                            return report(plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo, detail: "Unable to verify window frame for visual submit")
                        }
                        let mapped: (point: CGPoint, screenRect: CGRect)
                        switch VisionCoordinateMapper.mapToScreenPoint(handle: vRec, currentWindowFrame: currentWinFrame) {
                        case .success(let res): mapped = res
                        case .failure(let code):
                            return report(plan: plan, state: state, status: .blocked, code: code, failedStep: stepNo, detail: "Visual handle '\(vRec.vref)' invalidated before submit")
                        }
                        let targetRect = OverlayRect(mapped.screenRect)
                        if let confErr = ensureSideEffectConfirmed(
                            plan: plan, state: &state, stepNo: stepNo, scopeRec: recNow,
                            forceHighRisk: true,
                            actionTypeLabel: intent.displayLabel,
                            targetSummary: "视觉句柄 \(vRec.vref) (\(vRec.text))",
                            actionSummary: "submit (\(intent.rawValue))",
                            contentPreview: state.lastFillText ?? vRec.text,
                            consequence: "将对视觉区域执行高危操作（\(intent.displayLabel)），需您亲手确认后仅执行一次。",
                            targetHandleForStability: nil,
                            targetFrame: targetRect,
                            cancelBox: cancelBox,
                            isRequestCancelled: isRequestCancelled
                        ) {
                            return confErr
                        }
                        publishExecuting("正在执行\(intent.displayLabel)…", frame: targetRect)
                        if let slotErr = acquireSlot(plan: plan, state: state, stepNo: stepNo, windowId: recNow.windowId, requiresWrite: true, searchKey: nil, planId: planId) {
                            return slotErr
                        }
                        let ok = backend.clickAtScreenPoint(mapped.point)
                        gate.completeInFlightStep(stepNo)
                        if ok {
                            markDispatched(&state, stepNo: stepNo, planScope: plan.scope)
                        } else {
                            return unconfirmedDispatchFailure(plan: plan, state: &state, stepNo: stepNo, detail: "Visual high-risk submit click failed; effect unconfirmed")
                        }
                    }
                }

            case .awaitCondition(let target, let check, let timeoutMs),
                 .verifyCondition(let target, let check, let timeoutMs):
                let isVerify: Bool
                if case .verifyCondition = step { isVerify = true } else { isVerify = false }
                let stepName = isVerify ? "verify" : "await"
                if case .valueEqualsInput = check, state.lastFillText == nil {
                    return report(plan: plan, state: state, status: .blocked, code: .invalidPlan, failedStep: stepNo, detail: "equals_input without fill")
                }
                if case .verifyCondition = step, case .lastAction = target {
                    if state.lastActionHandle == nil {
                        return report(plan: plan, state: state, status: .blocked, code: .insufficientEvidence, failedStep: stepNo, detail: "last_action reference unavailable")
                    }
                }

                let remainingPlanMs = max(0, Int((state.planDeadlineNs > DispatchTime.now().uptimeNanoseconds ? (state.planDeadlineNs - DispatchTime.now().uptimeNanoseconds) : 0) / 1_000_000))
                let budgetMs = min(timeoutMs, remainingPlanMs)
                let stepStart = DispatchTime.now().uptimeNanoseconds
                var backoffMs = 25

                while true {
                    if let early = checkCancelled(plan: plan, state: state, stepNo: stepNo, isRequestCancelled: isRequestCancelled, label: "during \(stepName) at step \(stepNo)") {
                        publishInterrupted("已停止执行")
                        return early
                    }

                    let outcome: ConditionOutcome
                    switch target {
                    case .lastAction:
                        if let handle = state.lastActionHandle {
                            if let snap = backend.readSnapshot(forHandle: handle, scope: plan.scope) {
                                outcome = ConditionEvaluator.evaluate(matches: [snap], scanComplete: true, check: check, lastFillText: state.lastFillText)
                            } else {
                                outcome = ConditionEvaluator.evaluate(matches: [], scanComplete: false, check: check, lastFillText: state.lastFillText)
                            }
                        } else {
                            outcome = .inconclusive(code: .insufficientEvidence, reason: "last_action reference missing")
                        }

                    case .selector(let sel):
                        do {
                            let scan = try backend.scanScope(scope: plan.scope, withinHandle: sel.within)
                            let matched = SelectorMatcher.filter(root: scan.root, selector: sel).map(\.snapshot)
                            outcome = ConditionEvaluator.evaluate(matches: matched, scanComplete: scan.isComplete, check: check, lastFillText: state.lastFillText)
                        } catch {
                            publishInterrupted("目标窗口状态已失效")
                            return report(plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo, detail: "Scope invalidated during \(stepName): \(error)")
                        }
                    }

                    switch outcome {
                    case .met:
                        state.unverifiedWrites = 0
                        state.completed = stepNo
                    case .inconclusive(let code, let reason):
                        let status: PlanExecutionStatus = (state.unverifiedWrites > 0) ? .unknown : .blocked
                        publishInterrupted("验真证据不足")
                        return report(plan: plan, state: state, status: status, code: code, failedStep: stepNo, detail: reason)
                    case .unmet:
                        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- stepStart) / 1_000_000.0
                        if elapsedMs >= Double(budgetMs) || DispatchTime.now().uptimeNanoseconds >= state.planDeadlineNs {
                            publishInterrupted("等待状态变化超时")
                            if state.unverifiedWrites > 0 {
                                return report(plan: plan, state: state, status: .unknown, code: .unverifiedEffect, failedStep: stepNo, detail: "\(stepName) timed out after \(Int(elapsedMs)) ms after an unverified write; action not replayed")
                            }
                            return report(plan: plan, state: state, status: .blocked, code: .timeout, failedStep: stepNo, detail: "\(stepName) timed out after \(Int(elapsedMs)) ms; no condition met")
                        }

                        let waitNs = UInt64(backoffMs) * 1_000_000
                        let remainingNs = state.planDeadlineNs > DispatchTime.now().uptimeNanoseconds ? (state.planDeadlineNs - DispatchTime.now().uptimeNanoseconds) : 0
                        let cappedNs = min(waitNs, remainingNs)
                        interruptibleSleep(
                            ns: cappedNs,
                            scope: plan.scope,
                            entryGen: entryGen,
                            cancelBox: cancelBox
                        )
                        backoffMs = min(backoffMs * 2, 100)
                        continue
                    }
                    break
                }
            }
        }

        if state.unverifiedWrites > 0 {
            publishInterrupted("执行结果未确认")
            return report(plan: plan, state: state, status: .unknown, code: .unverifiedEffect, failedStep: nil, detail: "Plan ended with unverified dispatched effects")
        }
        overlayTracker?.update(ExecutionOverlayState(
            phase: .completed,
            summary: state.dispatchedWrites > 0 ? "已执行并验真" : "已完成检查",
            targetFrame: nil,
            isAmber: false
        ))
        return report(plan: plan, state: state, status: .completed, code: nil, failedStep: nil, detail: nil)
    }

    // MARK: - Helpers

    private func publishExecuting(_ summary: String, frame: OverlayRect?) {
        overlayTracker?.update(ExecutionOverlayState(
            phase: .executing,
            summary: summary,
            targetFrame: frame,
            isAmber: false
        ))
    }

    private func publishInterrupted(_ summary: String) {
        overlayTracker?.update(ExecutionOverlayState(
            phase: .interrupted,
            summary: summary,
            targetFrame: nil,
            isAmber: false
        ))
    }

    private func directionLabel(_ dir: ScrollDirection) -> String {
        switch dir {
        case .up: return "上"
        case .down: return "下"
        case .left: return "左"
        case .right: return "右"
        }
    }

    private func checkCancelled(
        plan: ValidatedActPlan,
        state: RuntimeState,
        stepNo: Int,
        isRequestCancelled: @escaping @Sendable () -> Bool,
        label: String
    ) -> PlanExecutionReport? {
        if isRequestCancelled() || gate.currentGeneration() != state.entryGen || !gate.snapshot().isDispatchOpen {
            return report(plan: plan, state: state, status: .cancelled, code: .cancelled, failedStep: stepNo, detail: "Cancelled \(label); no further steps dispatched")
        }
        return nil
    }

    private func missingBindingReport(plan: ValidatedActPlan, state: RuntimeState, stepNo: Int) -> PlanExecutionReport {
        report(plan: plan, state: state, status: .blocked, code: .insufficientEvidence, failedStep: stepNo, detail: "Action missing consumed find -> assert_unique binding")
    }

    private func preDispatchFailure(
        plan: ValidatedActPlan,
        state: RuntimeState,
        stepNo: Int,
        scopeRec: ScopeRecord,
        requiresSearchLease: Bool
    ) -> PlanExecutionReport? {
        // Phase 2 dual-window read/write isolation: read-only scope NEVER accepts write actions.
        if scopeRec.access == .read {
            return report(
                plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo,
                detail: "Scope '\(plan.scope)' was selected with access='read'; refusing mutating action"
            )
        }
        let snap = gate.snapshot()
        guard snap.isDispatchOpen else {
            return report(plan: plan, state: state, status: .cancelled, code: .cancelled, failedStep: stepNo, detail: "Dispatch gate closed before action")
        }
        switch gate.authorizeRead(windowId: scopeRec.windowId) {
        case .failure(let code):
            return report(plan: plan, state: state, status: .blocked, code: code, failedStep: stepNo, detail: "Window not authorized by active lease")
        case .success(let lease):
            if !lease.allowIsolatedWrite {
                return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Lease does not allow isolated writes")
            }
            if requiresSearchLease && !lease.allowIsolatedSearchSubmit {
                return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Lease does not allow search submit")
            }
        }
        guard backend.isWindowFocused(scope: plan.scope) else {
            return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Target window is not focused; refusing to steal focus")
        }
        if backend.hasModalDialog(scope: plan.scope) {
            return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Modal dialog or sheet present on target window")
        }
        return nil
    }

    private func acquireSlot(
        plan: ValidatedActPlan,
        state: RuntimeState,
        stepNo: Int,
        windowId: Int,
        requiresWrite: Bool,
        searchKey: String?,
        planId: String
    ) -> PlanExecutionReport? {
        let res = gate.acquireDispatchSlot(
            expectedGeneration: state.entryGen,
            windowId: windowId,
            stepNumber: stepNo,
            requiresWrite: requiresWrite,
            searchIdempotencyKey: searchKey,
            planId: planId
        )
        switch res {
        case .success:
            return nil
        case .failure(let code):
            let status: PlanExecutionStatus = (code == .cancelled) ? .cancelled : .blocked
            return report(plan: plan, state: state, status: status, code: code, failedStep: stepNo, detail: "Dispatch slot denied: \(code.rawValue)")
        }
    }

    private func markDispatched(_ state: inout RuntimeState, stepNo: Int, planScope: String) {
        state.dispatchedWrites += 1
        state.unverifiedWrites += 1
        state.lastDispatchedStep = stepNo
        let nextRev = scopeStore.bumpRev(scopeId: planScope)
        state.currentRev = nextRev > 0 ? nextRev : (state.currentRev + 1)
        visualHandleStore?.invalidate(scope: planScope)
        state.completed = stepNo
    }

    private func unconfirmedDispatchFailure(plan: ValidatedActPlan, state: inout RuntimeState, stepNo: Int, detail: String) -> PlanExecutionReport {
        state.dispatchedWrites += 1
        state.unverifiedWrites += 1
        state.lastDispatchedStep = stepNo
        publishInterrupted("动作执行结果未确认")
        return report(plan: plan, state: state, status: .unknown, code: .unverifiedEffect, failedStep: stepNo, detail: detail)
    }

    private func selectorKeyForField(_ snap: AXNodeSnapshot) -> String {
        [snap.role, snap.subrole ?? "", snap.placeholder ?? ""].joined(separator: "|")
    }

    private func resultConditionAlreadyMet(plan: ValidatedActPlan, afterIndex: Int, query: String, scope: String) -> Bool {
        guard afterIndex + 1 < plan.steps.count else { return false }
        for later in plan.steps[(afterIndex + 1)...] {
            let target: CheckTarget
            let check: AttributeCheck
            switch later {
            case .awaitCondition(let t, let c, _), .verifyCondition(let t, let c, _):
                target = t
                check = c
            default:
                continue
            }
            guard case .selector(let sel) = target else { continue }
            let correlates: Bool = {
                if let text = sel.text, text.contains(query) { return true }
                if let ph = sel.placeholder, ph.contains(query) { return true }
                if case .stringAttr(_, let eqVal) = check, eqVal.contains(query) { return true }
                return false
            }()
            guard correlates else { continue }

            if let scan = try? backend.scanScope(scope: scope, withinHandle: sel.within) {
                let matched = SelectorMatcher.filter(root: scan.root, selector: sel).map(\.snapshot)
                if ConditionEvaluator.evaluate(matches: matched, scanComplete: scan.isComplete, check: check, lastFillText: query) == .met {
                    return true
                }
            }
        }
        return false
    }

    private func interruptibleSleep(
        ns: UInt64,
        scope: String,
        entryGen: UInt64,
        cancelBox: PlanCancelWakeBox
    ) {
        if cancelBox.isCancelled { return }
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
        cancelBox.setCurrentWake(wake)
        let token = gate.registerWaiter(expectedGeneration: entryGen, onCancel: wake)
        let unregisterAX = backend.registerScopeEventWakeup(scope: scope, onEvent: wake)
        _ = sem.wait(timeout: .now() + .nanoseconds(Int(ns)))
        unregisterAX?()
        cancelBox.setCurrentWake(nil)
        if let token {
            gate.unregisterWaiter(token)
        }
    }

    private func ensureSideEffectConfirmed(
        plan: ValidatedActPlan,
        state: inout RuntimeState,
        stepNo: Int,
        scopeRec: ScopeRecord,
        forceHighRisk: Bool,
        actionTypeLabel: String,
        targetSummary: String,
        actionSummary: String,
        contentPreview: String,
        consequence: String,
        targetHandleForStability: String?,
        targetFrame: OverlayRect?,
        cancelBox: PlanCancelWakeBox,
        isRequestCancelled: @escaping @Sendable () -> Bool
    ) -> PlanExecutionReport? {
        guard case .success(let lease) = gate.authorizeRead(windowId: scopeRec.windowId) else {
            return report(plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo, detail: "Window not authorized for confirmation")
        }
        let needsConfirmation = forceHighRisk || lease.requireSideEffectConfirmation
        guard needsConfirmation else {
            return nil
        }
        guard let ledger = confirmationLedger else {
            return report(
                plan: plan, state: state, status: .blocked, code: .denied, failedStep: stepNo,
                detail: "High-risk / side-effect confirmation required, but no independent confirmation ledger is attached"
            )
        }

        let preConfirmWindowFrame = backend.windowFrame(scope: plan.scope)
        let preConfirmTargetSnap = targetHandleForStability.flatMap { backend.readSnapshot(forHandle: $0, scope: plan.scope) }
        let appName = backend.windowOwnerName(scope: plan.scope)
        let winTitle = backend.windowTitle(scope: plan.scope)

        let planHash = SideEffectConfirmationLedger.computePlanHash(
            scope: plan.scope,
            rev: state.currentRev,
            stepNumber: stepNo,
            targetSummary: targetSummary,
            actionSummary: actionSummary,
            content: contentPreview
        )
        if ledger.consumeOnce(taskId: lease.taskId, planHash: planHash) {
            return verifyPostConfirmationStability(
                plan: plan, state: state, stepNo: stepNo,
                preWindowFrame: preConfirmWindowFrame,
                targetHandle: targetHandleForStability,
                preTargetSnap: preConfirmTargetSnap
            )
        }

        // Amber highlight & awaitingConfirmation state while waiting for user's hand-clicked confirmation.
        overlayTracker?.update(ExecutionOverlayState(
            phase: .awaitingConfirmation,
            summary: "等待确认：\(actionTypeLabel)",
            targetFrame: targetFrame,
            isAmber: true
        ))

        let waitStartNs = DispatchTime.now().uptimeNanoseconds
        let confirmTimeoutMs = confirmationTimeoutMs
        let req = ledger.requestConfirmation(
            taskId: lease.taskId,
            planHash: planHash,
            targetSummary: targetSummary,
            actionSummary: actionSummary,
            contentPreview: contentPreview,
            consequence: consequence,
            appName: appName,
            windowTitle: winTitle,
            actionTypeLabel: actionTypeLabel,
            targetFrame: targetFrame,
            targetOwnerPid: scopeRec.ownerPid,
            targetWindowId: scopeRec.windowId,
            ttlMs: UInt64(confirmTimeoutMs)
        )
        defer { cancelBox.setCurrentWake(nil) }
        let decision = ledger.waitForDecision(
            confirmationId: req.confirmationId,
            timeoutMs: confirmTimeoutMs,
            gate: gate,
            entryGen: state.entryGen,
            isRequestCancelled: isRequestCancelled,
            onRegisterCancel: { wake in cancelBox.setCurrentWake(wake) }
        )
        switch decision {
        case .approved:
            // Exclude human confirmation wait time from the 15 s plan execution budget so post-confirm await/verify has full budget.
            let waitedNs = DispatchTime.now().uptimeNanoseconds &- waitStartNs
            state.planDeadlineNs = state.planDeadlineNs &+ waitedNs
            guard ledger.consumeOnce(taskId: lease.taskId, planHash: planHash) else {
                publishInterrupted("确认已失效，请重新发起")
                return report(
                    plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo,
                    detail: "One-time confirmation was already consumed or invalidated by a plan change"
                )
            }
            return verifyPostConfirmationStability(
                plan: plan, state: state, stepNo: stepNo,
                preWindowFrame: preConfirmWindowFrame,
                targetHandle: targetHandleForStability,
                preTargetSnap: preConfirmTargetSnap
            )
        case .cancelled:
            publishInterrupted("确认已取消")
            return report(
                plan: plan, state: state, status: .cancelled, code: .cancelled, failedStep: stepNo,
                detail: "Side-effect confirmation cancelled"
            )
        case .rejected:
            publishInterrupted("用户已拒绝本次高危操作")
            return report(
                plan: plan, state: state, status: .blocked, code: .confirmationRejected, failedStep: stepNo,
                detail: "User rejected side-effect action in independent confirmation UI"
            )
        case .expired, .pending, .consumed:
            publishInterrupted("高危确认已超时失效")
            return report(
                plan: plan, state: state, status: .blocked, code: .confirmationRejected, failedStep: stepNo,
                detail: "Timed out waiting for independent user confirmation"
            )
        }
    }

    /// Post-confirmation stability guard (Phase 2): if target window lost focus, moved/resized, or target changed
    /// while the confirmation card was open, invalidate immediately and return `STALE_SCOPE`.
    private func verifyPostConfirmationStability(
        plan: ValidatedActPlan,
        state: RuntimeState,
        stepNo: Int,
        preWindowFrame: CGRect?,
        targetHandle: String?,
        preTargetSnap: AXNodeSnapshot?
    ) -> PlanExecutionReport? {
        guard backend.isWindowFocused(scope: plan.scope) else {
            publishInterrupted("目标窗口已切换，确认已失效")
            return report(
                plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo,
                detail: "Target window lost focus during confirmation; confirmation invalidated"
            )
        }
        if let preFrame = preWindowFrame, let postFrame = backend.windowFrame(scope: plan.scope) {
            if abs(preFrame.origin.x - postFrame.origin.x) > 2.0 ||
                abs(preFrame.origin.y - postFrame.origin.y) > 2.0 ||
                abs(preFrame.size.width - postFrame.size.width) > 2.0 ||
                abs(preFrame.size.height - postFrame.size.height) > 2.0 {
                publishInterrupted("目标窗口位置已变化，确认已失效")
                return report(
                    plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo,
                    detail: "Target window moved or resized during confirmation; confirmation invalidated"
                )
            }
        }
        if let handle = targetHandle, let preSnap = preTargetSnap {
            guard let postSnap = backend.readSnapshot(forHandle: handle, scope: plan.scope),
                  postSnap.role == preSnap.role,
                  postSnap.text == preSnap.text else {
                publishInterrupted("目标控件内容已变化，确认已失效")
                return report(
                    plan: plan, state: state, status: .blocked, code: .staleScope, failedStep: stepNo,
                    detail: "Target control identity/content mutated during confirmation; confirmation invalidated"
                )
            }
        }
        return nil
    }

    private func report(
        plan: ValidatedActPlan,
        state: RuntimeState?,
        status: PlanExecutionStatus,
        code: ExecutionErrorCode?,
        failedStep: Int?,
        detail: String?,
        candidates: [AXTreeNode]? = nil,
        totalMatches: Int? = nil
    ) -> PlanExecutionReport {
        let summaries = candidates.map { nodes in
            nodes.prefix(3).map { node in
                CandidateSummary(ref: node.handle, role: node.snapshot.role, subrole: node.snapshot.subrole, text: node.snapshot.text, placeholder: node.snapshot.placeholder)
            }
        }
        return PlanExecutionReport(
            status: status,
            rev: state?.currentRev ?? plan.rev,
            completed: state?.completed ?? 0,
            failedStep: failedStep,
            code: code,
            effect: state?.effect ?? .none,
            lastDispatchedStep: state?.lastDispatchedStep,
            inFlightStep: nil,
            detail: detail,
            candidates: summaries,
            totalMatches: totalMatches
        )
    }
}
