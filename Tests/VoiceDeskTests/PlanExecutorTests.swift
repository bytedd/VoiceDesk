import Foundation
import Testing
@testable import VoiceDeskCore

/// Thread-safe pure in-memory `ExecutionBackend` test double. Never touches real AX or GUI.
final class FakeAXBackend: ExecutionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _root: AXTreeNode
    private var _windowFocused: Bool = true
    private var _modalPresent: Bool = false
    private var _scanCompleteOverride: Bool = true
    private var _failNextSetValue: Bool = false
    private var _corruptValueOnFill: Bool = false
    private var _searchButtonHandle: String?
    private var _pressInsertsStaticText: [String: String] = [:]
    private var _actions: [String] = []
    private var _setValueCallCount: Int = 0
    private var _pressCountByHandle: [String: Int] = [:]
    private var _insertCounter: Int = 0

    init(root: AXTreeNode, searchButtonHandle: String? = nil) {
        self._root = root
        self._searchButtonHandle = searchButtonHandle
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var root: AXTreeNode {
        get { withLock { _root } }
        set { withLock { _root = newValue } }
    }

    var windowFocused: Bool {
        get { withLock { _windowFocused } }
        set { withLock { _windowFocused = newValue } }
    }

    var modalPresent: Bool {
        get { withLock { _modalPresent } }
        set { withLock { _modalPresent = newValue } }
    }

    var scanCompleteOverride: Bool {
        get { withLock { _scanCompleteOverride } }
        set { withLock { _scanCompleteOverride = newValue } }
    }

    var failNextSetValue: Bool {
        get { withLock { _failNextSetValue } }
        set { withLock { _failNextSetValue = newValue } }
    }

    var corruptValueOnFill: Bool {
        get { withLock { _corruptValueOnFill } }
        set { withLock { _corruptValueOnFill = newValue } }
    }

    var searchButtonHandle: String? {
        get { withLock { _searchButtonHandle } }
        set { withLock { _searchButtonHandle = newValue } }
    }

    /// Maps a button handle to static-text value inserted into the root children when pressed.
    var pressInsertsStaticText: [String: String] {
        get { withLock { _pressInsertsStaticText } }
        set { withLock { _pressInsertsStaticText = newValue } }
    }

    var actions: [String] {
        withLock { _actions }
    }

    var setValueCallCount: Int {
        withLock { _setValueCallCount }
    }

    var totalPressCount: Int {
        withLock { _pressCountByHandle.values.reduce(0, +) }
    }

    func pressCount(for handle: String) -> Int {
        withLock { _pressCountByHandle[handle] ?? 0 }
    }

    func scanScope(scope: String, withinHandle: String?) throws -> AXScanTree {
        return try withLock {
            if let withinHandle {
                guard let subtree = _root.findNode(handle: withinHandle) else {
                    throw AXBackendError.scopeStale("missing within")
                }
                return AXScanTree(root: subtree, isComplete: _scanCompleteOverride)
            }
            return AXScanTree(root: _root, isComplete: _scanCompleteOverride)
        }
    }

    func readSnapshot(forHandle handle: String, scope: String) -> AXNodeSnapshot? {
        withLock { _root.findNode(handle: handle)?.snapshot }
    }

    func isWindowFocused(scope: String) -> Bool {
        withLock { _windowFocused }
    }

    func hasModalDialog(scope: String) -> Bool {
        withLock { _modalPresent }
    }

    func setValue(handle: String, scope: String, text: String) -> Bool {
        withLock {
            _setValueCallCount += 1
            if _failNextSetValue {
                _failNextSetValue = false
                return false
            }
            guard _root.findNode(handle: handle) != nil else { return false }
            let storedValue = _corruptValueOnFill ? (text + "__corrupted") : text
            _root = Self.updatingNode(in: _root, handle: handle) { snap in
                AXNodeSnapshot(
                    role: snap.role,
                    subrole: snap.subrole,
                    title: snap.title,
                    value: storedValue,
                    text: nil,
                    placeholder: snap.placeholder,
                    enabled: snap.enabled,
                    editable: snap.editable,
                    focused: snap.focused,
                    selected: snap.selected,
                    busy: snap.busy,
                    isSensitive: snap.isSensitive
                )
            }
            _actions.append("setValue:\(handle):\(text)")
            return true
        }
    }

    func press(handle: String, scope: String) -> Bool {
        withLock {
            _pressCountByHandle[handle, default: 0] += 1
            _actions.append("press:\(handle)")
            if let resultText = _pressInsertsStaticText[handle] {
                _insertCounter += 1
                let resultNode = AXTreeNode(
                    handle: "e_result_\(_insertCounter)",
                    snapshot: AXNodeSnapshot(role: "AXStaticText", value: resultText, enabled: true),
                    children: []
                )
                _root = AXTreeNode(
                    handle: _root.handle,
                    snapshot: _root.snapshot,
                    children: _root.children + [resultNode]
                )
            }
            return true
        }
    }

    func resolveSearchSubmitButton(searchFieldHandle: String, scope: String) -> SearchButtonResolution {
        withLock {
            if let buttonHandle = _searchButtonHandle {
                return .button(handle: buttonHandle)
            }
            return .insufficientEvidence("no button")
        }
    }

    private static func updatingNode(
        in node: AXTreeNode,
        handle: String,
        transform: (AXNodeSnapshot) -> AXNodeSnapshot
    ) -> AXTreeNode {
        if node.handle == handle {
            return AXTreeNode(handle: node.handle, snapshot: transform(node.snapshot), children: node.children)
        }
        return AXTreeNode(
            handle: node.handle,
            snapshot: node.snapshot,
            children: node.children.map { updatingNode(in: $0, handle: handle, transform: transform) }
        )
    }
}

enum PlanTestSupport {
    static let notCancelled: @Sendable () -> Bool = { false }
    static let registerCancel: @Sendable (@escaping @Sendable () -> Void) -> Void = { _ in }

    static func makePlan(scope: String, rev: Int, stepsJSON: String) throws -> ValidatedActPlan {
        let raw = "{\"scope\":\"\(scope)\",\"rev\":\(rev),\"steps\":\(stepsJSON)}"
        let json = try JSONValue.parse(raw)
        switch PlanValidator.validateActArguments(json) {
        case .success(let plan):
            return plan
        case .failure(let err):
            Issue.record("Expected plan to pass validation, got \(err.code.rawValue) at step \(String(describing: err.stepIndex)): \(err.reason)")
            throw err
        }
    }

    @discardableResult
    static func grantLease(
        gate: CancellationGate,
        windowIds: Set<Int>,
        allowWrite: Bool = true,
        allowSearchSubmit: Bool = false,
        ttlMs: UInt64 = 15_000,
        taskId: String = "task-unit",
        sessionId: String = "sess-unit"
    ) -> UInt64 {
        let lease = TaskLease(
            taskId: taskId,
            sessionId: sessionId,
            taskGeneration: gate.currentGeneration(),
            allowedWindowIds: windowIds,
            allowIsolatedWrite: allowWrite,
            allowIsolatedSearchSubmit: allowSearchSubmit,
            ttlMs: ttlMs
        )
        _ = gate.grantLease(lease)
        // grantLease bumps generation; callers must read currentGeneration afterwards.
        return gate.currentGeneration()
    }

    static func windowRoot(children: [AXTreeNode]) -> AXTreeNode {
        AXTreeNode(handle: "win_root", snapshot: AXNodeSnapshot(role: "AXWindow", title: "Fixture"), children: children)
    }

    static func textFieldNode(
        handle: String = "field1",
        role: String = "AXTextArea",
        subrole: String? = nil,
        value: String? = nil,
        isSensitive: Bool = false,
        editable: Bool? = true
    ) -> AXTreeNode {
        AXTreeNode(
            handle: handle,
            snapshot: AXNodeSnapshot(
                role: role,
                subrole: subrole,
                value: value,
                placeholder: "输入",
                enabled: true,
                editable: editable,
                isSensitive: isSensitive
            )
        )
    }

    static func runExecutor(
        gate: CancellationGate,
        store: ScopeStore,
        fake: FakeAXBackend,
        plan: ValidatedActPlan,
        entryGen: UInt64,
        planId: String = "plan-1"
    ) -> PlanExecutionReport {
        let executor = PlanExecutor(gate: gate, scopeStore: store, backend: fake)
        return executor.execute(
            plan: plan,
            planId: planId,
            entryGen: entryGen,
            isRequestCancelled: notCancelled,
            onRegisterRequestCancel: registerCancel
        )
    }
}

@Suite("PlanExecutor 纯内存行为与安全边界测试")
struct PlanExecutorTests {
    private static let blankFillSteps = #"""
    [
      {"op":"find","where":{"role":"AXTextArea","editable":true}},
      {"op":"assert_unique"},
      {"op":"do","action":"fill","text":"三点开会"},
      {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
    ]
    """#

    @Test("空白字段 fill -> verify equals_input 完成闭环")
    func blankFieldFillVerifyCompletes() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [PlanTestSupport.textFieldNode()]))
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.blankFillSteps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501], allowWrite: true, allowSearchSubmit: false)

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .completed)
        #expect(report.completed == 4)
        #expect(report.code == nil)
        #expect(report.effect == .verified)
        #expect(report.failedStep == nil)
        #expect(fake.setValueCallCount == 1)
        #expect(fake.actions == ["setValue:field1:三点开会"])
        #expect(store.record(scopeId: rec.scopeId)?.rev == 2)
        #expect(report.rev == 2)
        #expect(fake.readSnapshot(forHandle: "field1", scope: rec.scopeId)?.value == "三点开会")
    }

    @Test("已有不同非空草稿拒绝覆盖（DENIED, effect=none, 0 次写入）")
    func nonEmptyDraftRefusesOverwrite() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let field = PlanTestSupport.textFieldNode(value: "旧草稿")
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [field]))
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let steps = #"""
        [
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"新内容"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
        ]
        """#
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: steps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .blocked)
        #expect(report.code == .denied)
        #expect(report.effect == .none)
        #expect(fake.actions.isEmpty)
        #expect(fake.setValueCallCount == 0)
        // find 与 assert_unique 两步已完成，失败在第 3 步 doFill。
        #expect(report.completed == 2)
        #expect(report.failedStep == 3)
        #expect(store.record(scopeId: rec.scopeId)?.rev == 1)
    }

    @Test("敏感密码框拒绝写入（DENIED）")
    func sensitiveFieldRefusesWrite() throws {
        let cases: [(role: String, isSensitive: Bool)] = [
            ("AXTextField", true),
            ("AXSecureTextField", true)
        ]
        for (idx, item) in cases.enumerated() {
            let gate = CancellationGate()
            let store = ScopeStore()
            let field = PlanTestSupport.textFieldNode(role: item.role, isSensitive: item.isSensitive)
            let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [field]))
            let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
            let steps = """
            [
              {"op":"find","where":{"role":"\(item.role)","editable":true}},
              {"op":"assert_unique"},
              {"op":"do","action":"fill","text":"secret-value"},
              {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
            ]
            """
            let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: steps)
            let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

            let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen, planId: "sens-\(idx)")

            #expect(report.status == .blocked)
            #expect(report.code == .denied)
            #expect(report.effect == .none)
            #expect(report.failedStep == 3)
            #expect(fake.setValueCallCount == 0)
            #expect(fake.actions.isEmpty)
            #expect(fake.readSnapshot(forHandle: "field1", scope: rec.scopeId)?.value == nil)
        }
    }

    @Test("窗口未聚焦拒绝派发")
    func unfocusedWindowRefusesDispatch() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [PlanTestSupport.textFieldNode()]))
        fake.windowFocused = false
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.blankFillSteps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .blocked)
        #expect(report.code == .denied)
        #expect(report.effect == .none)
        #expect(report.failedStep == 3)
        #expect(fake.setValueCallCount == 0)
        #expect(fake.actions.isEmpty)
    }

    @Test("存在多个同名控件时 assert_unique 报 AMBIGUOUS 且带不超过 3 条候选")
    func assertUniqueAmbiguousReportsCandidates() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let nodes = (1...3).map { i in
            AXTreeNode(
                handle: "dup_\(i)",
                snapshot: AXNodeSnapshot(role: "AXStaticText", value: "同名选项", enabled: true)
            )
        }
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: nodes))
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let steps = #"""
        [
          {"op":"find","where":{"role":"AXStaticText","text":"同名选项"}},
          {"op":"assert_unique"}
        ]
        """#
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: steps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .blocked)
        #expect(report.code == .ambiguous)
        #expect(report.totalMatches == 3)
        #expect(report.candidates?.count == 3)
        #expect((report.candidates?.count ?? 0) <= 3)
        #expect(report.candidates?.compactMap(\.ref).sorted() == ["dup_1", "dup_2", "dup_3"])
        #expect(report.effect == .none)
        #expect(report.failedStep == 2)
        #expect(fake.actions.isEmpty)
    }

    @Test("扫描被截断时不能推断全局唯一（INSUFFICIENT_EVIDENCE）")
    func truncatedScanBlocksAssertUnique() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [PlanTestSupport.textFieldNode()]))
        fake.scanCompleteOverride = false
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let steps = #"""
        [
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"assert_unique"}
        ]
        """#
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: steps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .blocked)
        #expect(report.code == .insufficientEvidence)
        #expect(report.failedStep == 2)
        #expect(report.effect == .none)
    }

    @Test("声称不存在 exists eq:false 在扫描不完整时绝不判成功")
    func nonExistenceRequiresCompleteScan() throws {
        let steps = #"""
        [
          {"op":"verify","target":{"role":"AXStaticText","text":"绝不存在的结果"},"check":{"attr":"exists","eq":false},"timeout_ms":100}
        ]
        """#

        let gateIncomplete = CancellationGate()
        let storeIncomplete = ScopeStore()
        let fakeIncomplete = FakeAXBackend(root: PlanTestSupport.windowRoot(children: []))
        fakeIncomplete.scanCompleteOverride = false
        let rec1 = storeIncomplete.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan1 = try PlanTestSupport.makePlan(scope: rec1.scopeId, rev: 1, stepsJSON: steps)
        let gen1 = PlanTestSupport.grantLease(gate: gateIncomplete, windowIds: [501])

        let reportIncomplete = PlanTestSupport.runExecutor(
            gate: gateIncomplete, store: storeIncomplete, fake: fakeIncomplete, plan: plan1, entryGen: gen1
        )
        #expect(reportIncomplete.status != .completed)
        #expect(reportIncomplete.status == .blocked)
        #expect(reportIncomplete.code == .timeout)

        let gateComplete = CancellationGate()
        let storeComplete = ScopeStore()
        let fakeComplete = FakeAXBackend(root: PlanTestSupport.windowRoot(children: []))
        fakeComplete.scanCompleteOverride = true
        let rec2 = storeComplete.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan2 = try PlanTestSupport.makePlan(scope: rec2.scopeId, rev: 1, stepsJSON: steps)
        let gen2 = PlanTestSupport.grantLease(gate: gateComplete, windowIds: [501])

        let reportComplete = PlanTestSupport.runExecutor(
            gate: gateComplete, store: storeComplete, fake: fakeComplete, plan: plan2, entryGen: gen2
        )
        #expect(reportComplete.status == .completed)
        #expect(reportComplete.completed == 1)
    }

    private static func searchSteps(query: String) -> String {
        """
        [
          {"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"\(query)"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},
          {"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"submit","intent":"search"},
          {"op":"await","target":{"role":"AXStaticText","text":"记录 \(query)"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}
        ]
        """
    }

    private func makeSearchTree(resultAlreadyVisible: Bool) -> AXTreeNode {
        let field = PlanTestSupport.textFieldNode(
            handle: "search_field",
            role: "AXTextField",
            subrole: "AXSearchField"
        )
        let button = AXTreeNode(
            handle: "btn_search",
            snapshot: AXNodeSnapshot(role: "AXButton", title: "搜索", enabled: true)
        )
        var children: [AXTreeNode] = [field, button]
        if resultAlreadyVisible {
            children.append(AXTreeNode(
                handle: "existing_result",
                snapshot: AXNodeSnapshot(role: "AXStaticText", value: "记录 Q-734")
            ))
        }
        return PlanTestSupport.windowRoot(children: children)
    }

    @Test("A4 搜索提交按钮路径完整成功")
    func a4SearchSubmitButtonSucceeds() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: makeSearchTree(resultAlreadyVisible: false), searchButtonHandle: "btn_search")
        fake.pressInsertsStaticText = ["btn_search": "记录 Q-842"]
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.searchSteps(query: "Q-842"))
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501], allowWrite: true, allowSearchSubmit: true)

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .completed)
        #expect(report.completed == 8)
        #expect(report.effect == .verified)
        #expect(fake.pressCount(for: "btn_search") == 1)
        #expect(fake.totalPressCount == 1)
        #expect(fake.setValueCallCount == 1)
        // 只允许 setValue 与对目标按钮的 AXPress，无任何键盘或额外动作。
        #expect(fake.actions.filter { $0.hasPrefix("press:") } == ["press:btn_search"])
        #expect(fake.actions.allSatisfy { $0.hasPrefix("setValue:") || $0.hasPrefix("press:") })
    }

    @Test("A4 输入即搜索已出现结果时 submit 不重复触发")
    func a4SearchResultAlreadyVisibleSkipsPress() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: makeSearchTree(resultAlreadyVisible: true), searchButtonHandle: "btn_search")
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.searchSteps(query: "Q-734"))
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501], allowWrite: true, allowSearchSubmit: true)

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .completed)
        #expect(report.effect == .verified)
        #expect(fake.pressCount(for: "btn_search") == 0)
        #expect(fake.totalPressCount == 0)
        #expect(!fake.actions.contains("press:btn_search"))
        #expect(fake.setValueCallCount == 1)
    }

    @Test("A4 租约未允许搜索提交时拒绝")
    func a4LeaseWithoutSearchSubmitDenied() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: makeSearchTree(resultAlreadyVisible: false), searchButtonHandle: "btn_search")
        fake.pressInsertsStaticText = ["btn_search": "记录 Q-842"]
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.searchSteps(query: "Q-842"))
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501], allowWrite: true, allowSearchSubmit: false)

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .blocked)
        #expect(report.code == .denied)
        #expect(fake.pressCount(for: "btn_search") == 0)
        #expect(fake.totalPressCount == 0)
        // fill 已验证，后续 find(5) 与 assert_unique(6) 也已完成，失败在 submit(7)。
        #expect(report.effect == .verified)
        #expect(report.completed == 6)
        #expect(report.failedStep == 7)
    }

    @Test("A4 无可靠关联按钮时报 INSUFFICIENT_EVIDENCE 且不按键")
    func a4MissingAssociatedButtonInsufficientEvidence() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: makeSearchTree(resultAlreadyVisible: false), searchButtonHandle: nil)
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.searchSteps(query: "Q-842"))
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501], allowWrite: true, allowSearchSubmit: true)

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .blocked)
        #expect(report.code == .insufficientEvidence)
        #expect(report.failedStep == 7)
        #expect(fake.totalPressCount == 0)
        #expect(fake.pressCount(for: "btn_search") == 0)
        #expect(!fake.actions.contains { $0.hasPrefix("press:") })
        #expect(report.effect == .verified)
    }

    @Test("执行中取消（out-of-band gate.trip）能立即唤醒阻塞中的 await")
    func outOfBandTripWakesBlockedAwait() async throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [PlanTestSupport.textFieldNode()]))
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let steps = #"""
        [
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"三点开会"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},
          {"op":"await","target":{"role":"AXStaticText","text":"永远不会出现的记录"},"check":{"attr":"exists","eq":true},"timeout_ms":5000}
        ]
        """#
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: steps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let executor = PlanExecutor(gate: gate, scopeStore: store, backend: fake)
        let task = Task.detached { () -> PlanExecutionReport in
            executor.execute(
                plan: plan,
                planId: "cancel-await-plan",
                entryGen: entryGen,
                isRequestCancelled: PlanTestSupport.notCancelled,
                onRegisterRequestCancel: PlanTestSupport.registerCancel
            )
        }

        try await Task.sleep(for: .milliseconds(60))
        let tripStart = DispatchTime.now().uptimeNanoseconds
        _ = gate.trip(reason: .dualEsc)
        let report = await task.value
        let wakeMs = Double(DispatchTime.now().uptimeNanoseconds - tripStart) / 1_000_000.0
        print("out-of-band trip -> execute returned latency: \(String(format: "%.3f", wakeMs)) ms")

        #expect(wakeMs < 500.0)
        #expect(report.status == .cancelled)
        #expect(report.code == .cancelled)
        #expect(report.failedStep == 5)
        #expect(report.completed == 4)
        #expect(report.effect == .verified)
    }

    @Test("超时绝不重放动作且 effect=unknown（UNVERIFIED_EFFECT）")
    func verifyTimeoutNeverReplaysAction() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [PlanTestSupport.textFieldNode()]))
        fake.corruptValueOnFill = true
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let steps = #"""
        [
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"三点开会"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true},"timeout_ms":120}
        ]
        """#
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: steps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .unknown)
        #expect(report.code == .unverifiedEffect)
        #expect(report.effect == .unknown)
        #expect(report.completed == 3)
        #expect(report.failedStep == 4)
        #expect(fake.setValueCallCount == 1)
        #expect(fake.actions.filter { $0.hasPrefix("setValue:") }.count == 1)
    }

    @Test("setValue 返回失败时报告 UNVERIFIED_EFFECT 且不重试")
    func setValueFailureReturnsUnverifiedEffect() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [PlanTestSupport.textFieldNode()]))
        fake.failNextSetValue = true
        let rec = store.createScope(windowId: 501, ownerPid: 1234, axWindow: nil)
        let plan = try PlanTestSupport.makePlan(scope: rec.scopeId, rev: 1, stepsJSON: Self.blankFillSteps)
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [501])

        let report = PlanTestSupport.runExecutor(gate: gate, store: store, fake: fake, plan: plan, entryGen: entryGen)

        #expect(report.status == .unknown)
        #expect(report.code == .unverifiedEffect)
        #expect(report.effect == .unknown)
        #expect(report.failedStep == 3)
        #expect(fake.setValueCallCount == 1)
        #expect(!fake.failNextSetValue)
    }

    @Test("多批次同一租约下不同 planId 的 step 1 不被去重误杀，同 planId 重复步骤被拒绝")
    func multiBatchDispatchSlotDeduplication() throws {
        let gate = CancellationGate()
        let entryGen = PlanTestSupport.grantLease(gate: gate, windowIds: [101], allowWrite: true)

        let first = gate.acquireDispatchSlot(
            expectedGeneration: entryGen, windowId: 101, stepNumber: 1,
            requiresWrite: true, planId: "req-1"
        )
        guard case .success = first else {
            Issue.record("Expected first batch req-1 step 1 to succeed, got \(first)")
            return
        }
        gate.completeInFlightStep(1)

        let second = gate.acquireDispatchSlot(
            expectedGeneration: entryGen, windowId: 101, stepNumber: 1,
            requiresWrite: true, planId: "req-2"
        )
        guard case .success = second else {
            Issue.record("Expected second batch req-2 step 1 to succeed, got \(second)")
            return
        }
        gate.completeInFlightStep(1)

        let duplicate = gate.acquireDispatchSlot(
            expectedGeneration: entryGen, windowId: 101, stepNumber: 1,
            requiresWrite: true, planId: "req-1"
        )
        #expect(duplicate == .failure(.denied))
    }

    @Test("租约 TTL 过期、窗口白名单与 trip 后 renewLease 不可重开闸门")
    func leaseExpiryWhitelistAndRenewRules() {
        let gate = CancellationGate()
        let windowLease = TaskLease(
            taskId: "ttl-task",
            sessionId: "ttl-sess",
            taskGeneration: 1,
            allowedWindowIds: [501],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            ttlMs: 50,
            nowUptimeNs: DispatchTime.now().uptimeNanoseconds
        )
        _ = gate.grantLease(windowLease)
        #expect(gate.snapshot().isDispatchOpen)

        if case .failure(let code) = gate.authorizeRead(windowId: 999) {
            #expect(code == .denied)
        } else {
            Issue.record("authorizeRead must deny window outside whitelist")
        }
        if case .success = gate.authorizeRead(windowId: 501) {
            // expected
        } else {
            Issue.record("authorizeRead must allow whitelisted window")
        }

        // Explicit nowUptimeNs injection verifies deterministic TTL expiry without flaky sleeps.
        let baseNs = windowLease.expiresAtUptimeNs - 50_000_000
        if case .failure(let code) = gate.authorizeRead(windowId: 501, nowUptimeNs: baseNs + 60_000_000) {
            #expect(code == .denied)
        } else {
            Issue.record("authorizeRead must deny expired lease")
        }
        #expect(!gate.snapshot().isDispatchOpen)
        #expect(gate.snapshot().lastStopReason == .leaseExpired)
        #expect(!gate.renewLease(taskId: "ttl-task", sessionId: "ttl-sess", ttlMs: 5_000))

        // Renew works while open and unexpired, but never reopens a tripped gate.
        let openGate = CancellationGate()
        _ = PlanTestSupport.grantLease(gate: openGate, windowIds: [501], ttlMs: 5_000, taskId: "renew-task", sessionId: "renew-sess")
        #expect(openGate.renewLease(taskId: "renew-task", sessionId: "renew-sess", ttlMs: 10_000))
        _ = openGate.trip(reason: .dualEsc)
        #expect(!openGate.snapshot().isDispatchOpen)
        #expect(!openGate.renewLease(taskId: "renew-task", sessionId: "renew-sess", ttlMs: 10_000))
        #expect(!openGate.snapshot().isDispatchOpen)
    }
}
