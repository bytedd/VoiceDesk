import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import VoiceDeskCore

/// Event-driven fake backend for testing AXObserver wakeup, Phase 2 scroll/click/high-risk confirmation,
/// and Phase 3 Vision OCR / SoM grid / Retina coordinate mapping / privacy blocking.
private final class EventAndVisionFakeBackend: ExecutionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var root: AXTreeNode
    private var wakeupCallback: (@Sendable () -> Void)?
    private var syntheticImage: CGImage?
    private var currentWindowFrame: CGRect
    private var ownerName: String?
    private var winTitle: String?
    private var scanComplete: Bool = true
    private(set) var registerWakeupCount = 0
    private(set) var setValueCount = 0
    private(set) var pressCount = 0
    private(set) var scrollCount = 0
    private(set) var lastScrollDirection: ScrollDirection?
    private(set) var clickPoints: [CGPoint] = []
    private(set) var captureCount = 0

    init(
        root: AXTreeNode,
        syntheticImage: CGImage? = nil,
        windowFrame: CGRect = CGRect(x: 100, y: 200, width: 800, height: 600),
        ownerName: String? = "Notes",
        winTitle: String? = "Meeting Draft"
    ) {
        self.root = root
        self.syntheticImage = syntheticImage
        self.currentWindowFrame = windowFrame
        self.ownerName = ownerName
        self.winTitle = winTitle
    }

    func updateRoot(_ newRoot: AXTreeNode, fireAXEvent: Bool) {
        let cb: (@Sendable () -> Void)?
        lock.lock()
        root = newRoot
        cb = fireAXEvent ? wakeupCallback : nil
        lock.unlock()
        cb?()
    }

    func moveWindow(to newFrame: CGRect) {
        lock.lock()
        currentWindowFrame = newFrame
        lock.unlock()
    }

    func setOwner(_ owner: String?, title: String? = nil) {
        lock.lock()
        ownerName = owner
        winTitle = title
        lock.unlock()
    }

    func setScanComplete(_ complete: Bool) {
        lock.lock()
        scanComplete = complete
        lock.unlock()
    }

    func scanScope(scope: String, withinHandle: String?) throws -> AXScanTree {
        lock.lock()
        defer { lock.unlock() }
        return AXScanTree(root: root, isComplete: scanComplete)
    }

    func readSnapshot(forHandle handle: String, scope: String) -> AXNodeSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return root.flatten().first { $0.handle == handle }?.snapshot
    }

    func isWindowFocused(scope: String) -> Bool { true }
    func hasModalDialog(scope: String) -> Bool { false }

    func setValue(handle: String, scope: String, text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        setValueCount += 1
        root = replaceValue(in: root, handle: handle, value: text)
        return true
    }

    func press(handle: String, scope: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pressCount += 1
        return true
    }

    func scroll(scope: String, direction: ScrollDirection, amount: ScrollAmount, targetHandle: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        scrollCount += 1
        lastScrollDirection = direction
        return true
    }

    func clickAtScreenPoint(_ point: CGPoint) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        clickPoints.append(point)
        return true
    }

    func windowFrame(scope: String) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return currentWindowFrame
    }

    func windowOwnerName(scope: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return ownerName
    }

    func windowTitle(scope: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return winTitle
    }

    func resolveSearchSubmitButton(searchFieldHandle: String, scope: String) -> SearchButtonResolution {
        .insufficientEvidence("unused")
    }

    func registerScopeEventWakeup(scope: String, onEvent: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        lock.lock()
        registerWakeupCount += 1
        wakeupCallback = onEvent
        lock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.wakeupCallback = nil
            self.lock.unlock()
        }
    }

    func captureRegionImage(scope: String, ref: String?) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        captureCount += 1
        return syntheticImage
    }

    private func replaceValue(in node: AXTreeNode, handle: String, value: String) -> AXTreeNode {
        if node.handle == handle {
            let s = node.snapshot
            let updated = AXNodeSnapshot(
                role: s.role, subrole: s.subrole, title: s.title, value: value,
                text: AXNodeSnapshot.computeText(role: s.role, title: s.title, value: value),
                placeholder: s.placeholder, enabled: s.enabled, editable: s.editable,
                focused: s.focused, selected: s.selected, busy: s.busy, isSensitive: s.isSensitive
            )
            return AXTreeNode(handle: node.handle, snapshot: updated, children: node.children)
        }
        return AXTreeNode(handle: node.handle, snapshot: node.snapshot, children: node.children.map {
            replaceValue(in: $0, handle: handle, value: value)
        })
    }
}

private func makeSyntheticTextImage(text: String, width: Int = 640, height: Int = 160) -> CGImage? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 44, weight: .bold),
        .foregroundColor: NSColor.black
    ]
    (text as NSString).draw(at: NSPoint(x: 32, y: 52), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
}

@Suite("Skydive Lite V2.2 全阶段测试（Phase 1–3 能力门控、读写隔离、高危确认、视觉兜底与隐私拦截）")
struct CompleteSpecTests {
    @Test("AXObserver 事件唤醒优先于轮询退避")
    func axObserverWakeupAcceleratesAwait() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let rec = store.createScope(windowId: 777, ownerPid: 100, axWindow: nil)
        let entryGen = gate.grantLease(TaskLease(
            taskId: "t-ax-wake",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [777],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            ttlMs: 10_000
        ))

        let initialRoot = AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [])
        let fake = EventAndVisionFakeBackend(root: initialRoot)
        let executor = PlanExecutor(gate: gate, scopeStore: store, backend: fake)

        let args = try JSONValue.parse("""
        {
          "scope": "\(rec.scopeId)",
          "rev": 1,
          "steps": [
            {"op":"await","target":{"role":"AXStaticText","text":"事件已到达"},"check":{"attr":"exists","eq":true},"timeout_ms":2000}
          ]
        }
        """)
        let plan = try PlanValidator.validateActArguments(args).get()

        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(15)) {
            let arrivedNode = AXTreeNode(
                handle: "lbl_1",
                snapshot: AXNodeSnapshot(role: "AXStaticText", title: "事件已到达", text: "事件已到达"),
                children: []
            )
            fake.updateRoot(
                AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [arrivedNode]),
                fireAXEvent: true
            )
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let report = executor.execute(
            plan: plan,
            planId: "p-ax-wake",
            entryGen: entryGen,
            isRequestCancelled: { false },
            onRegisterRequestCancel: { _ in }
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        #expect(report.status == .completed)
        #expect(fake.registerWakeupCount >= 1)
        #expect(elapsedMs < 500.0)
    }

    @Test("阶段能力门控：P1 拒绝 scroll/click/submit(send)/find_visual；P2 允许 scroll/click 但拒绝 find_visual；P3 开放全部")
    func stageCapabilityGating() throws {
        let p1Tools = try ProtocolSchema.toolsList(stage: .p1, ptcCompatible: true)
        let p2Tools = try ProtocolSchema.toolsList(stage: .p2, ptcCompatible: true)
        let p3Tools = try ProtocolSchema.toolsList(stage: .p3, ptcCompatible: true)
        #expect(p1Tools.compactMap { $0.objectValue?["name"]?.stringValue } == ["app_control", "observe", "act", "annotate"])
        #expect(p2Tools.compactMap { $0.objectValue?["name"]?.stringValue } == ["app_control", "observe", "act", "annotate"])
        #expect(p3Tools.compactMap { $0.objectValue?["name"]?.stringValue } == ["app_control", "observe", "act", "annotate", "inspect_region"])

        let gate = CancellationGate()
        let store = ScopeStore()
        let rec = store.createScope(windowId: 501, ownerPid: 100, axWindow: nil)
        let entryGen = gate.grantLease(TaskLease(
            taskId: "t-gate",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [501],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: true,
            ttlMs: 10_000
        ))
        let fake = EventAndVisionFakeBackend(
            root: AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [
                AXTreeNode(handle: "txt_1", snapshot: AXNodeSnapshot(role: "AXStaticText", title: "底部", text: "底部"), children: [])
            ])
        )

        // Scroll plan
        let scrollArgs = try JSONValue.parse("""
        {
          "scope": "\(rec.scopeId)",
          "rev": 1,
          "steps": [
            {"op":"do","action":"scroll","direction":"down","amount":"half"},
            {"op":"verify","target":{"role":"AXStaticText","text":"底部"},"check":{"attr":"exists","eq":true}}
          ]
        }
        """)
        let scrollPlan = try PlanValidator.validateActArguments(scrollArgs).get()

        // P1 executor must reject scroll with DENIED
        let p1Exec = PlanExecutor(gate: gate, scopeStore: store, backend: fake, stage: .p1)
        let p1Res = p1Exec.execute(plan: scrollPlan, planId: "p1-scroll", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(p1Res.status == .blocked)
        #expect(p1Res.code == .denied)
        #expect(fake.scrollCount == 0)

        // P2 executor allows scroll and bumps rev
        let p2Exec = PlanExecutor(gate: gate, scopeStore: store, backend: fake, stage: .p2)
        let p2Res = p2Exec.execute(plan: scrollPlan, planId: "p2-scroll", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(p2Res.status == .completed)
        #expect(p2Res.rev == 2)
        #expect(fake.scrollCount == 1)

        // P2 executor rejects find_visual with DENIED
        let visArgs = try JSONValue.parse("""
        {
          "scope": "\(rec.scopeId)",
          "rev": 2,
          "steps": [
            {"op":"find_visual","vref":"v1"},
            {"op":"assert_unique"},
            {"op":"do","action":"click"},
            {"op":"verify","target":{"role":"AXStaticText","text":"底部"},"check":{"attr":"exists","eq":true}}
          ]
        }
        """)
        let visPlan = try PlanValidator.validateActArguments(visArgs).get()
        let p2VisRes = p2Exec.execute(plan: visPlan, planId: "p2-vis", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(p2VisRes.status == .blocked)
        #expect(p2VisRes.code == .denied)
    }

    @Test("Phase 2 跨应用双窗口读写隔离：access='read' 窗口严禁写入动作")
    func dualWindowReadWriteIsolation() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let readScope = store.createScope(windowId: 601, ownerPid: 100, axWindow: nil, access: .read)
        let entryGen = gate.grantLease(TaskLease(
            taskId: "t-rw",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [601],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            ttlMs: 10_000
        ))

        let field = AXTreeNode(handle: "ta_1", snapshot: AXNodeSnapshot(role: "AXTextArea", value: "", enabled: true, editable: true), children: [])
        let fake = EventAndVisionFakeBackend(root: AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [field]))
        let exec = PlanExecutor(gate: gate, scopeStore: store, backend: fake, stage: .p2)

        let args = try JSONValue.parse("""
        {
          "scope": "\(readScope.scopeId)",
          "rev": 1,
          "steps": [
            {"op":"find","where":{"role":"AXTextArea","editable":true}},
            {"op":"assert_unique"},
            {"op":"do","action":"fill","text":"禁止写入只读来源窗口"},
            {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
          ]
        }
        """)
        let plan = try PlanValidator.validateActArguments(args).get()
        let report = exec.execute(plan: plan, planId: "p-ro", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(report.status == .blocked)
        #expect(report.code == .denied)
        #expect(fake.setValueCount == 0)
    }

    @Test("Phase 2 高危确认自动拦截：submit(send) 拒绝返回 CONFIRMATION_REJECTED；确认期间窗口移动返回 STALE_SCOPE")
    func phase2HighRiskConfirmationAndStaleInvalidation() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let ledger = SideEffectConfirmationLedger()
        let overlay = ExecutionOverlayTracker()
        let rec = store.createScope(windowId: 909, ownerPid: 555, axWindow: nil, access: .write)
        // Note: requireSideEffectConfirmation is FALSE, yet submit(send) MUST STILL trigger confirmation automatically!
        let entryGen = gate.grantLease(TaskLease(
            taskId: "t-highrisk",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [909],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            requireSideEffectConfirmation: false,
            ttlMs: 10_000
        ))

        let sendBtn = AXTreeNode(handle: "btn_send", snapshot: AXNodeSnapshot(role: "AXButton", title: "发送", text: "发送", enabled: true), children: [])
        let doneLbl = AXTreeNode(handle: "lbl_sent", snapshot: AXNodeSnapshot(role: "AXStaticText", title: "已发送", text: "已发送"), children: [])
        let fake = EventAndVisionFakeBackend(
            root: AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [sendBtn, doneLbl])
        )
        let executor = PlanExecutor(
            gate: gate, scopeStore: store, backend: fake,
            confirmationLedger: ledger, overlayTracker: overlay, stage: .p2
        )

        let args = try JSONValue.parse("""
        {
          "scope": "\(rec.scopeId)",
          "rev": 1,
          "steps": [
            {"op":"find","where":{"role":"AXButton","text":"发送"}},
            {"op":"assert_unique"},
            {"op":"do","action":"submit","intent":"send"},
            {"op":"verify","target":{"role":"AXStaticText","text":"已发送"},"check":{"attr":"exists","eq":true}}
          ]
        }
        """)
        let plan = try PlanValidator.validateActArguments(args).get()

        // 1. User rejects -> CONFIRMATION_REJECTED & 0 presses
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
            if let pending = ledger.pendingRequest() {
                _ = ledger.reject(confirmationId: pending.confirmationId)
            }
        }
        let rejReport = executor.execute(plan: plan, planId: "p-send-rej", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(rejReport.status == .blocked)
        #expect(rejReport.code == .confirmationRejected)
        #expect(fake.pressCount == 0)

        // 2. Window moves while confirmation is open -> even if approved, STALE_SCOPE & 0 presses!
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
            fake.moveWindow(to: CGRect(x: 420, y: 320, width: 800, height: 600))
            if let pending = ledger.pendingRequest() {
                _ = ledger.approve(confirmationId: pending.confirmationId, planHash: pending.planHash)
            }
        }
        let movedReport = executor.execute(plan: plan, planId: "p-send-moved", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(movedReport.status == .blocked)
        #expect(movedReport.code == .staleScope)
        #expect(fake.pressCount == 0)

        // 3. Stable window + approved -> executes once and verifies!
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
            if let pending = ledger.pendingRequest() {
                _ = ledger.approve(confirmationId: pending.confirmationId, planHash: pending.planHash)
            }
        }
        let okReport = executor.execute(plan: plan, planId: "p-send-ok", entryGen: entryGen, isRequestCancelled: { false }, onRegisterRequestCancel: { _ in })
        #expect(okReport.status == .completed)
        #expect(okReport.effect == .verified)
        #expect(fake.pressCount == 1)
    }

    @Test("Phase 3 视觉兜底：Level 1 本地 OCR vref、Level 2 SoM 网格与 max_edge、Retina 坐标映射、窗口移动失效与敏感区 100% 拦截")
    func phase3VisionFallbackSoMRetinaAndPrivacyGuard() throws {
        let image = try #require(makeSyntheticTextImage(text: "VOICE DESK 2026", width: 1600, height: 900))
        let normalWindow = AXTreeNode(
            handle: "win_root",
            snapshot: AXNodeSnapshot(role: "AXWindow"),
            children: [
                AXTreeNode(handle: "canvas_1", snapshot: AXNodeSnapshot(role: "AXGroup"), children: []),
                AXTreeNode(handle: "ok_lbl", snapshot: AXNodeSnapshot(role: "AXStaticText", title: "点击完成", text: "点击完成"), children: [])
            ]
        )
        let gate = CancellationGate()
        let store = ScopeStore()
        let vStore = VisualHandleStore()
        let fake = EventAndVisionFakeBackend(
            root: normalWindow,
            syntheticImage: image,
            windowFrame: CGRect(x: 100, y: 200, width: 800, height: 600),
            ownerName: "Figma",
            winTitle: "Canvas Board"
        )
        // Deterministic local OCR stub so test runs cleanly both in sandbox and real terminal
        let stubOCR: @Sendable (CGImage) throws -> [OCRTextLine] = { _ in
            [OCRTextLine(text: "导出按钮", confidence: 0.98, box: [0.25, 0.25, 0.25, 0.25])]
        }
        let server = MCPStdioServer(
            gate: gate,
            options: MCPServerOptions(stage: .p3, ptcCompatibleSchema: true, includeVisualInspect: true, enableSimulationScope: false),
            scopeStore: store,
            visualHandleStore: vStore,
            backend: fake,
            ocrProvider: stubOCR,
            windowLookup: { winId in winId == 808 ? (pid: 4321, box: nil) : nil }
        )

        _ = gate.grantLease(TaskLease(
            taskId: "t-p3-1",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [808],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            allowVisualCrop: false,
            ttlMs: 10_000
        ))
        let rec = store.createScope(windowId: 808, ownerPid: 4321, axWindow: nil, access: .write)

        func invoke(_ name: String, _ args: JSONValue, id: Int) throws -> (isError: Bool, payload: JSONValue) {
            let sem = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var raw: String? }
            let box = Box()
            let req = try JSONValue.object([
                "jsonrpc": .string("2.0"),
                "id": .int(id),
                "method": .string("tools/call"),
                "params": .object(["name": .string(name), "arguments": args])
            ]).encodeString()
            server.handleRawLine(req) { line in
                box.raw = line
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + .seconds(5))
            let frame = try JSONValue.parse(try #require(box.raw))
            let res = try #require(frame.objectValue?["result"]?.objectValue)
            let isErr = res["isError"]?.boolValue ?? false
            let txt = try #require(res["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
            return (isErr, try JSONValue.parse(txt))
        }

        // 1. Level 1 OCR returns v1 handle with zero image upload
        let ocrRes = try invoke("inspect_region", .object([
            "scope": .string(rec.scopeId), "rev": .int(1), "ref": .string("window")
        ]), id: 1)
        #expect(!ocrRes.isError)
        #expect(ocrRes.payload.objectValue?["local_only"]?.boolValue == true)
        let firstLine = try #require(ocrRes.payload.objectValue?["lines"]?.arrayValue?.first?.objectValue)
        let vref = try #require(firstLine["vref"]?.stringValue)
        #expect(vref == "v1")

        // 2. Verify Retina/multi-display Vision bottom-left -> Quartz top-left coordinate mapping:
        // box = [0.25, 0.25, 0.25, 0.25] in windowFrame(100, 200, 800, 600)
        // screenX = 100 + 0.25*800 = 300, screenW = 200 -> midX = 400
        // screenY = 200 + (1 - 0.25 - 0.25)*600 = 500, screenH = 150 -> midY = 575
        let actVisualRes = try invoke("act", .object([
            "scope": .string(rec.scopeId),
            "rev": .int(1),
            "steps": .array([
                .object(["op": .string("find_visual"), "vref": .string(vref)]),
                .object(["op": .string("assert_unique")]),
                .object(["op": .string("do"), "action": .string("click")]),
                .object([
                    "op": .string("verify"),
                    "target": .object(["role": .string("AXStaticText"), "text": .string("点击完成")]),
                    "check": .object(["attr": .string("exists"), "eq": .bool(true)])
                ])
            ])
        ]), id: 2)
        #expect(!actVisualRes.isError)
        #expect(fake.clickPoints.count == 1)
        #expect(abs(fake.clickPoints[0].x - 400.0) < 0.5)
        #expect(abs(fake.clickPoints[0].y - 575.0) < 0.5)

        // 3. Level 2 SoM grid crop requires allowVisualCrop; when granted, enforces max_edge <= 512 and returns g1..g16
        let cropDenied = try invoke("inspect_region", .object([
            "scope": .string(rec.scopeId), "rev": .int(2), "ref": .string("window"), "mode": .string("crop")
        ]), id: 3)
        #expect(cropDenied.isError)
        #expect(cropDenied.payload.objectValue?["code"]?.stringValue == "DENIED")

        _ = gate.grantLease(TaskLease(
            taskId: "t-p3-2",
            sessionId: "*",
            taskGeneration: 2,
            allowedWindowIds: [808],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            allowVisualCrop: true,
            ttlMs: 10_000
        ))
        let cropOk = try invoke("inspect_region", .object([
            "scope": .string(rec.scopeId), "rev": .int(2), "ref": .string("window"),
            "mode": .string("crop"), "grid_overlay": .bool(true), "max_edge": .int(512)
        ]), id: 4)
        #expect(!cropOk.isError)
        #expect((cropOk.payload.objectValue?["width"]?.intValue ?? 9999) <= 512)
        #expect((cropOk.payload.objectValue?["som_refs"]?.arrayValue?.count ?? 0) == 16)

        // 4. 100% Privacy App Blacklist interception BEFORE pixel capture
        let capturesBefore = fake.captureCount
        fake.setOwner("1Password", title: "Vault")
        let privacyBlocked = try invoke("inspect_region", .object([
            "scope": .string(rec.scopeId), "rev": .int(2), "ref": .string("window"), "mode": .string("ocr")
        ]), id: 5)
        #expect(privacyBlocked.isError)
        #expect(privacyBlocked.payload.objectValue?["code"]?.stringValue == "DENIED")
        #expect(fake.captureCount == capturesBefore, "Must block BEFORE capturing any pixels")

        // 5. 100% AXSecureTextField region interception BEFORE pixel capture
        fake.setOwner("Safari", title: "Login")
        fake.updateRoot(
            AXTreeNode(handle: "win_root", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [
                AXTreeNode(handle: "pw_1", snapshot: AXNodeSnapshot(role: "AXSecureTextField", enabled: true, editable: true, isSensitive: true), children: [])
            ]),
            fireAXEvent: false
        )
        let pwBlocked = try invoke("inspect_region", .object([
            "scope": .string(rec.scopeId), "rev": .int(2), "ref": .string("window"), "mode": .string("ocr")
        ]), id: 6)
        #expect(pwBlocked.isError)
        #expect(pwBlocked.payload.objectValue?["code"]?.stringValue == "DENIED")
        #expect(fake.captureCount == capturesBefore, "Must block AXSecureTextField BEFORE capturing any pixels")
    }

    @Test("sherpa-onnx 探测、缺失模型显式降级与 WAV 封装验证")
    func sherpaBridgeDegradationAndWavExport() throws {
        let missingCap = SherpaASRBridge.probe(
            runtimeSearchPaths: ["/nonexistent/sherpa-runtime"],
            modelSearchPaths: ["/nonexistent/sherpa-model"]
        )
        #expect(!missingCap.isReady)
        #expect(!missingCap.runtimeFound)
        #expect(!missingCap.modelFound)

        let samples: [Float] = [0.0, 0.25, -0.25, 0.5, -0.5]
        let wavUrl = try #require(SherpaASRBridge.writeMono16kWav(samples: samples))
        defer { try? FileManager.default.removeItem(at: wavUrl) }
        let data = try Data(contentsOf: wavUrl)
        #expect(data.count == 44 + samples.count * 2)
        #expect(String(data: data.prefix(4), encoding: .ascii) == "RIFF")
    }

    @Test("性能优化验证：1200 节点零拷贝遍历匹配与状态推送观察者实时触发")
    func performanceOptimizationRegressionChecks() throws {
        // 1. Build a 1,200-node nested tree (20 groups x 60 children)
        var groups: [AXTreeNode] = []
        groups.reserveCapacity(20)
        for g in 0..<20 {
            var leaves: [AXTreeNode] = []
            leaves.reserveCapacity(59)
            for i in 0..<59 {
                let isTarget = (g == 17 && i == 42)
                leaves.append(AXTreeNode(
                    handle: "e_\(g)_\(i)",
                    snapshot: AXNodeSnapshot(
                        role: isTarget ? "AXTextField" : "AXStaticText",
                        title: isTarget ? "目标输入框" : "文本 \(i)",
                        enabled: true,
                        editable: isTarget ? true : nil
                    )
                ))
            }
            groups.append(AXTreeNode(
                handle: "g_\(g)",
                snapshot: AXNodeSnapshot(role: "AXGroup"),
                children: leaves
            ))
        }
        let root = AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: groups)

        let flat = root.flatten()
        #expect(flat.count == 1 + 20 * 60)

        let selector = AXSelector(role: "AXTextField", text: "目标输入框", editable: true)
        let matches = SelectorMatcher.filter(root: root, selector: selector)
        #expect(matches.count == 1)
        #expect(matches[0].handle == "e_17_42")

        // 2. Verify ExecutionOverlayTracker & SideEffectConfirmationLedger push observer hooks fire immediately
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.lock(); n += 1; lock.unlock() }
            func value() -> Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let overlayCounter = Counter()
        let overlay = ExecutionOverlayTracker()
        let tok1 = overlay.addObserver { overlayCounter.inc() }
        overlay.update(ExecutionOverlayState(phase: .executing, summary: "测试推送"))
        overlay.clear()
        overlay.removeObserver(tok1)
        overlay.update(ExecutionOverlayState(phase: .completed, summary: "已移除观察者"))
        #expect(overlayCounter.value() == 2)

        let confirmCounter = Counter()
        let ledger = SideEffectConfirmationLedger()
        let tok2 = ledger.addObserver { confirmCounter.inc() }
        let req = ledger.requestConfirmation(
            taskId: "t-push",
            planHash: "abc123",
            targetSummary: "按钮",
            actionSummary: "发送",
            contentPreview: "hi",
            consequence: "发送消息"
        )
        _ = ledger.approve(confirmationId: req.confirmationId, planHash: "abc123")
        ledger.removeObserver(tok2)
        #expect(confirmCounter.value() == 2)
    }

    @Test("边界条件回归：语音自纠防误伤、高危词覆盖、隐私扫描 fail-closed、语义 diff 与确认即时取消")
    func edgeCaseAuditRegressionChecks() throws {
        // 1. SpeechEngine.resolveSelfCorrection preserves normal clauses containing 不对
        #expect(SpeechEngine.resolveSelfCorrection("帮我查一下为什么不对") == "帮我查一下为什么不对")
        #expect(SpeechEngine.resolveSelfCorrection("发给张三……不对，张珊") == "张珊")
        #expect(SpeechEngine.resolveSelfCorrection("张三，不对，张珊") == "张珊")
        #expect(SpeechEngine.resolveSelfCorrection("打开 Safari 说错了，打开 Notes") == "打开 Notes")

        // 2. HighRiskActionClassifier expanded coverage
        #expect(HighRiskActionClassifier.isHighRiskClick(role: "AXButton", label: "确定"))
        #expect(HighRiskActionClassifier.isHighRiskClick(role: "AXButton", label: "保存"))
        #expect(HighRiskActionClassifier.isHighRiskClick(role: "AXButton", label: "OK"))
        #expect(HighRiskActionClassifier.isHighRiskClick(role: "AXButton", label: "Yes"))
        #expect(HighRiskActionClassifier.isHighRiskClick(role: "AXButton", label: nil))
        #expect(!HighRiskActionClassifier.isHighRiskClick(role: "AXButton", label: "展开详情"))

        // 3. CancellationGate generation sync & authorizeRead respects closed gate
        let gate = CancellationGate()
        let gen1 = gate.grantLease(TaskLease(
            taskId: "t-edge", sessionId: "*", taskGeneration: 99,
            allowedWindowIds: [301], allowIsolatedWrite: true, allowIsolatedSearchSubmit: true, ttlMs: 10_000
        ))
        if case .success(let lease) = gate.authorizeRead(windowId: 301) {
            #expect(lease.taskGeneration == gen1)
        } else {
            Issue.record("Expected authorizeRead to succeed before gate trip")
        }
        _ = gate.trip(reason: .dualEsc)
        if case .failure(let code) = gate.authorizeRead(windowId: 301) {
            #expect(code == .denied || code == .cancelled)
        } else {
            Issue.record("Expected authorizeRead to fail when gate is tripped")
        }

        // 4. MCP inspect_region fail-closed when AX privacy scan is truncated (isComplete == false)
        let img = try #require(makeSyntheticTextImage(text: "TEST", width: 320, height: 120))
        let store = ScopeStore()
        let vStore = VisualHandleStore()
        let fake = EventAndVisionFakeBackend(
            root: AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [
                AXTreeNode(handle: "b1", snapshot: AXNodeSnapshot(role: "AXButton", title: "保存", text: "保存"), children: [])
            ]),
            syntheticImage: img,
            ownerName: "Notes",
            winTitle: "Draft"
        )
        let server = MCPStdioServer(
            gate: gate,
            options: MCPServerOptions(stage: .p3, ptcCompatibleSchema: true, includeVisualInspect: true, enableSimulationScope: false),
            scopeStore: store,
            visualHandleStore: vStore,
            backend: fake
        )
        _ = gate.grantLease(TaskLease(
            taskId: "t-edge-2", sessionId: "*", taskGeneration: 1,
            allowedWindowIds: [302], allowIsolatedWrite: true, allowIsolatedSearchSubmit: true, ttlMs: 10_000
        ))
        let rec = store.createScope(windowId: 302, ownerPid: 100, axWindow: nil, access: .write)

        func callMCP(_ name: String, _ args: JSONValue, id: Int) throws -> (isError: Bool, payload: JSONValue) {
            let sem = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var raw: String? }
            let box = Box()
            let req = try JSONValue.object([
                "jsonrpc": .string("2.0"),
                "id": .int(id),
                "method": .string("tools/call"),
                "params": .object(["name": .string(name), "arguments": args])
            ]).encodeString()
            server.handleRawLine(req) { line in box.raw = line; sem.signal() }
            _ = sem.wait(timeout: .now() + .seconds(5))
            let frame = try JSONValue.parse(try #require(box.raw))
            let res = try #require(frame.objectValue?["result"]?.objectValue)
            let txt = try #require(res["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
            return (res["isError"]?.boolValue ?? false, try JSONValue.parse(txt))
        }

        fake.setScanComplete(false)
        let capBefore = fake.captureCount
        let truncRes = try callMCP("inspect_region", .object([
            "scope": .string(rec.scopeId), "rev": .int(1), "ref": .string("window")
        ]), id: 101)
        #expect(truncRes.isError)
        #expect(truncRes.payload.objectValue?["code"]?.stringValue == "DENIED")
        #expect(fake.captureCount == capBefore)
        fake.setScanComplete(true)

        // 5. observe(since:) semantic diff ignores ephemeral handle renumbering when content is identical
        let obs1 = try callMCP("observe", .object(["scope": .string(rec.scopeId), "query": .string("interactive")]), id: 102)
        #expect(!obs1.isError)
        let rev1 = try #require(obs1.payload.objectValue?["rev"]?.intValue)
        // Renumber handle b1 -> b999 with identical semantic properties
        fake.updateRoot(
            AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [
                AXTreeNode(handle: "b999", snapshot: AXNodeSnapshot(role: "AXButton", title: "保存", text: "保存"), children: [])
            ]),
            fireAXEvent: false
        )
        let obs2 = try callMCP("observe", .object(["scope": .string(rec.scopeId), "query": .string("interactive"), "since": .int(rev1)]), id: 103)
        #expect(!obs2.isError)
        let diffObj = try #require(obs2.payload.objectValue?["diff"]?.objectValue)
        #expect(diffObj["added"]?.arrayValue?.isEmpty == true)
        #expect(diffObj["removed_refs"]?.arrayValue?.isEmpty == true)

        // 6. PlanExecutor confirmation wait wakes immediately when request is cancelled
        let ledger = SideEffectConfirmationLedger()
        let exec = PlanExecutor(gate: gate, scopeStore: store, backend: fake, confirmationLedger: ledger, stage: .p2)
        let sendBtn = AXTreeNode(handle: "btn_s", snapshot: AXNodeSnapshot(role: "AXButton", title: "发送", text: "发送", enabled: true), children: [])
        fake.updateRoot(AXTreeNode(handle: "win", snapshot: AXNodeSnapshot(role: "AXWindow"), children: [sendBtn]), fireAXEvent: false)
        let cancelPlanArgs = try JSONValue.parse("""
        {
          "scope": "\(rec.scopeId)",
          "rev": \(rev1),
          "steps": [
            {"op":"find","where":{"role":"AXButton","text":"发送"}},
            {"op":"assert_unique"},
            {"op":"do","action":"submit","intent":"send"},
            {"op":"verify","target":{"role":"AXStaticText","text":"已发送"},"check":{"attr":"exists","eq":true}}
          ]
        }
        """)
        let cancelPlan = try PlanValidator.validateActArguments(cancelPlanArgs).get()
        final class ReqCancelFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false
            private var wake: (@Sendable () -> Void)?
            func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return flag }
            func setWake(_ cb: @escaping @Sendable () -> Void) { lock.lock(); wake = cb; lock.unlock() }
            func cancel() { lock.lock(); flag = true; let cb = wake; lock.unlock(); cb?() }
        }
        let reqCancel = ReqCancelFlag()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
            reqCancel.cancel()
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let cancelReport = exec.execute(
            plan: cancelPlan,
            planId: "p-cancel-confirm",
            entryGen: gate.currentGeneration(),
            isRequestCancelled: { reqCancel.isCancelled() },
            onRegisterRequestCancel: { cb in reqCancel.setWake(cb) }
        )
        let cancelElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        #expect(cancelReport.status == .cancelled)
        #expect(cancelElapsedMs < 1000.0)

        // 7. VisualHandleStore enforces 64-scope FIFO eviction across SoM/OCR and cleans up on invalidate
        let fifoStore = VisualHandleStore()
        let wf = CGRect(x: 0, y: 0, width: 400, height: 300)
        for i in 1...70 {
            _ = fifoStore.registerSoMGridHandles(
                scope: "som_scope_\(i)",
                rev: 1,
                cells: [(label: "g1", normalizedBox: [0.0, 0.0, 0.5, 0.5])],
                windowFrame: wf
            )
        }
        if case .failure(let code) = fifoStore.resolve(vref: "g1", scope: "som_scope_1", currentRev: 1) {
            #expect(code == .notFound)
        } else {
            Issue.record("Expected oldest SoM scope to be FIFO-evicted beyond 64 scopes")
        }
        if case .success = fifoStore.resolve(vref: "g1", scope: "som_scope_70", currentRev: 1) {
            fifoStore.invalidate(scope: "som_scope_70")
            if case .failure(let code) = fifoStore.resolve(vref: "g1", scope: "som_scope_70", currentRev: 1) {
                #expect(code == .notFound)
            } else {
                Issue.record("Expected invalidated SoM scope to be removed")
            }
        } else {
            Issue.record("Expected newest SoM scope to remain resolvable")
        }
    }
}
