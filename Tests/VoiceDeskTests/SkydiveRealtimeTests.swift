import CoreGraphics
import Foundation
import Testing
@testable import VoiceDeskCore

private final class AnnotateTestBackend: ExecutionBackend, @unchecked Sendable {
    let root: AXTreeNode
    let framesByHandle: [String: CGRect]
    let windowRect: CGRect
    var focusedWindows: [(Int, pid_t)] = []
    var clickCalls: [(String, ClickType)] = []
    var fillValues: [String: String] = [:]

    init(root: AXTreeNode, framesByHandle: [String: CGRect], windowRect: CGRect) {
        self.root = root
        self.framesByHandle = framesByHandle
        self.windowRect = windowRect
    }

    func scanScope(scope: String, withinHandle: String?) throws -> AXScanTree {
        AXScanTree(root: root, isComplete: true)
    }

    func readSnapshot(forHandle handle: String, scope: String) -> AXNodeSnapshot? {
        guard let base = root.flatten().first(where: { $0.handle == handle })?.snapshot else { return nil }
        if let updated = fillValues[handle] {
            return AXNodeSnapshot(
                role: base.role,
                subrole: base.subrole,
                title: base.title,
                value: updated,
                text: base.text,
                placeholder: base.placeholder,
                enabled: base.enabled,
                editable: base.editable,
                focused: base.focused,
                selected: base.selected,
                busy: base.busy,
                isSensitive: base.isSensitive
            )
        }
        return base
    }

    func isWindowFocused(scope: String) -> Bool { true }
    func hasModalDialog(scope: String) -> Bool { false }
    func setValue(handle: String, scope: String, text: String) -> Bool {
        fillValues[handle] = text
        return true
    }
    func setValue(handle: String, scope: String, text: String, replaceExisting: Bool) -> Bool {
        fillValues[handle] = text
        return true
    }
    func press(handle: String, scope: String) -> Bool {
        press(handle: handle, scope: scope, clickType: .single)
    }
    func press(handle: String, scope: String, clickType: ClickType) -> Bool {
        clickCalls.append((handle, clickType))
        return true
    }
    func focusWindow(windowId: Int, pid: pid_t) -> Bool {
        focusedWindows.append((windowId, pid))
        return true
    }
    func resolveSearchSubmitButton(searchFieldHandle: String, scope: String) -> SearchButtonResolution {
        .insufficientEvidence("unused")
    }

    func elementFrame(handle: String, scope: String) -> CGRect? {
        framesByHandle[handle]
    }

    func windowFrame(scope: String) -> CGRect? {
        windowRect
    }
}

private final class SyncReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var line: String?

    func store(_ value: String) {
        lock.lock()
        line = value
        lock.unlock()
        sem.signal()
    }

    func wait() -> String? {
        guard sem.wait(timeout: .now() + .seconds(3)) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return line
    }
}

@Suite("Skydive 实时双向语音分句、防回声与屏幕标注测试")
struct SkydiveRealtimeTests {
    @Test("流式分句器：低延迟切句、跳过代码块、清洗路径与链接，并在新回合自动重置")
    func speechSegmenterStreamingAndCleaning() {
        var segmenter = AssistantSpeechSegmenter(softSplitMinLength: 16, maxSpokenCharactersPerTurn: 300)

        // Chunk 1: partial sentence (not yet terminated)
        let s1 = segmenter.ingest(seq: 1, fullText: "我已经帮你定位到", isFinal: false)
        #expect(s1.isEmpty)

        // Chunk 2: completes first sentence + starts code block
        let full2 = "我已经帮你定位到 `/Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskUI.swift` 了。\n```swift\nlet secret = 42\nprint(secret)\n```\n接下来点击[设置按钮](https://example.com)即可！"
        let s2 = segmenter.ingest(seq: 1, fullText: full2, isFinal: true)
        #expect(s2.count == 2)
        #expect(s2[0].contains("VoiceDeskUI.swift"))
        #expect(!s2[0].contains("/Users/pony"))
        #expect(!s2.joined().contains("let secret"))
        #expect(s2[1] == "接下来点击设置按钮即可！")

        // Next turn (seq = 2) resets cleanly
        let nextTurn = segmenter.ingest(seq: 2, fullText: "收到新指令，马上切换。", isFinal: true)
        #expect(nextTurn == ["收到新指令，马上切换。"])
    }

    @Test("胶囊滚动字幕格式化：折叠代码块并保留最新尾部文字")
    func subtitleFormatterRollingPreview() {
        let md = "第一句开场说明。\n```json\n{\"a\":1}\n```\n这是正在流式输出的最新回复内容，确保在紧凑胶囊里始终看得见最后一句。"
        let preview = AssistantSubtitleFormatter.formatCapsulePreview(md, maxChars: 28)
        #expect(!preview.contains("{\"a\":1}"))
        #expect(preview.hasPrefix("…"))
        #expect(preview.hasSuffix("最后一句。"))
    }

    @Test("防自激回声过滤：拦截扬声器回声与同音漂移，但绝不吞掉「停」口令或真实插话")
    func echoFilterSuppressesSpeakerBleedWithoutBlockingUser() {
        let spoken = "我已经用蓝色箭头帮你标出右上角的执行模型菜单了，直接点击就能切换。"

        #expect(AssistantEchoFilter.isLikelySelfEcho(recognized: "右上角的执行模型菜单", recentSpokenText: spoken))
        #expect(AssistantEchoFilter.isLikelySelfEcho(recognized: "直接点击就能切换", recentSpokenText: spoken))
        // Slight homophone drift on speaker bleed (>= 72% bigram overlap)
        #expect(AssistantEchoFilter.isLikelySelfEcho(recognized: "我已经用蓝色箭头帮你标出右上角的执行模型菜单啦", recentSpokenText: spoken))

        // Genuine user barge-in & stop commands must NEVER be suppressed
        #expect(!AssistantEchoFilter.isLikelySelfEcho(recognized: "停", recentSpokenText: spoken))
        #expect(!AssistantEchoFilter.isLikelySelfEcho(recognized: "停止", recentSpokenText: spoken))
        #expect(!AssistantEchoFilter.isLikelySelfEcho(recognized: "不对，点左边那个离线引擎", recentSpokenText: spoken))

        // Mixed speaker bleed + user barge-in: strips the echoed TTS prefix and extracts only the user's question!
        let mixed = "我已经用蓝色箭头帮你你谁啊你在说话"
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: mixed, recentSpokenText: spoken) == "你谁啊你在说话")
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "直接点击就能切换", recentSpokenText: spoken) == nil)
    }

    @Test("HostBridge 流式事件与会话状态 assistantReply 解码")
    func bridgeStreamAndReplyDecoding() throws {
        let deltaLine = #"{"ok":true,"type":"assistant_delta","sessionId":"s-live","seq":3,"delta":"你好","text":"你好","streaming":true}"#
        let doneLine = #"{"ok":true,"type":"assistant_done","sessionId":"s-live","seq":3,"text":"你好，请看右上角。","streaming":false}"#
        let switchLine = #"{"ok":true,"type":"session_switched","sessionId":"s-next"}"#

        #expect(HostBridgeClient.decodeStreamEvent(deltaLine) == .assistantDelta(sessionId: "s-live", seq: 3, delta: "你好", text: "你好"))
        #expect(HostBridgeClient.decodeStreamEvent(doneLine) == .assistantDone(sessionId: "s-live", seq: 3, text: "你好，请看右上角。"))
        #expect(HostBridgeClient.decodeStreamEvent(switchLine) == .sessionSwitched(sessionId: "s-next"))

        let rawState = try JSONValue.parse(#"""
        {"ok":true,"sessionId":"s-live","cursor":12,"active":true,"running":true,"queueCount":0,"pendingInput":[],"assistantReply":{"seq":3,"text":"正在为你指路","streaming":true,"updatedAt":1700000000}}
        """#).objectValue!
        let state = try HostBridgeClient.decodeSessionState(rawState)
        #expect(state.assistantReply == BridgeAssistantReply(seq: 3, text: "正在为你指路", streaming: true, updatedAt: 1700000000))
    }

    @Test("MCP annotate 工具：支持只读作用域 selector/ref 屏幕指路标注、歧义报错与 clear 清除")
    func mcpAnnotateShowAndClear() throws {
        let btn1 = AXTreeNode(
            handle: "e_1",
            snapshot: AXNodeSnapshot(role: "AXButton", text: "设置", enabled: true),
            children: []
        )
        let btn2 = AXTreeNode(
            handle: "e_2",
            snapshot: AXNodeSnapshot(role: "AXButton", text: "确定", enabled: true),
            children: []
        )
        let dupA = AXTreeNode(
            handle: "e_3",
            snapshot: AXNodeSnapshot(role: "AXButton", text: "更多", enabled: true),
            children: []
        )
        let dupB = AXTreeNode(
            handle: "e_4",
            snapshot: AXNodeSnapshot(role: "AXButton", text: "更多", enabled: true),
            children: []
        )
        let root = AXTreeNode(
            handle: "e_root",
            snapshot: AXNodeSnapshot(role: "AXWindow", text: "Demo"),
            children: [btn1, btn2, dupA, dupB]
        )
        let backend = AnnotateTestBackend(
            root: root,
            framesByHandle: [
                "e_1": CGRect(x: 320, y: 140, width: 88, height: 32),
                "e_2": CGRect(x: 420, y: 140, width: 88, height: 32),
                "e_3": CGRect(x: 520, y: 140, width: 60, height: 28),
                "e_4": CGRect(x: 600, y: 140, width: 60, height: 28)
            ],
            windowRect: CGRect(x: 100, y: 80, width: 800, height: 600)
        )

        let gate = CancellationGate()
        let store = ScopeStore()
        let tracker = ExecutionOverlayTracker()
        // Intentionally create a READ-ONLY scope: annotate must work without write permission!
        let rec = store.createScope(windowId: 777, ownerPid: 99, axWindow: nil, access: .read)
        _ = gate.grantLease(TaskLease(
            taskId: "task-ann",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [777],
            allowIsolatedWrite: false,
            allowIsolatedSearchSubmit: false,
            ttlMs: 15_000
        ))

        let server = MCPStdioServer(
            gate: gate,
            options: MCPServerOptions(stage: .p1, ptcCompatibleSchema: true),
            scopeStore: store,
            overlayTracker: tracker,
            backend: backend
        )

        func invoke(_ args: JSONValue) throws -> (isError: Bool, body: [String: JSONValue]) {
            let req = try JSONValue.object([
                "jsonrpc": .string("2.0"),
                "id": .int(1),
                "method": .string("tools/call"),
                "params": .object([
                    "name": .string("annotate"),
                    "arguments": args
                ])
            ]).encodeString()
            let box = SyncReplyBox()
            server.handleRawLine(req) { box.store($0) }
            let raw = try #require(box.wait())
            let frame = try JSONValue.parse(raw).objectValue!
            let res = frame["result"]!.objectValue!
            let text = res["content"]!.arrayValue![0].objectValue!["text"]!.stringValue!
            let parsed = try JSONValue.parse(text).objectValue!
            return (res["isError"]?.boolValue ?? false, parsed)
        }

        // 1. Annotate by `where` selector on read-only scope
        let showRes = try invoke(.object([
            "op": .string("show"),
            "scope": .string(rec.scopeId),
            "where": .object([
                "role": .string("AXButton"),
                "text": .string("设置")
            ]),
            "label": .string("点这里打开设置"),
            "style": .string("arrow"),
            "color": .string("amber"),
            "duration_ms": .int(5000)
        ]))
        #expect(!showRes.isError)
        #expect(showRes.body["status"]?.stringValue == "annotated")
        let tracked = try #require(tracker.annotationSnapshot())
        #expect(tracked.label == "点这里打开设置")
        #expect(tracked.style == .arrow)
        #expect(tracked.color == .amber)
        #expect(tracked.targetFrame == OverlayRect(x: 320, y: 140, width: 88, height: 32))
        #expect(tracked.targetWindowId == 777)
        #expect(tracked.targetWindowFrame == OverlayRect(x: 100, y: 80, width: 800, height: 600))

        // 2. Ambiguous selector returns AMBIGUOUS with candidates
        let ambigRes = try invoke(.object([
            "op": .string("show"),
            "scope": .string(rec.scopeId),
            "where": .object([
                "role": .string("AXButton"),
                "text": .string("更多")
            ])
        ]))
        #expect(ambigRes.isError)
        #expect(ambigRes.body["code"]?.stringValue == ExecutionErrorCode.ambiguous.rawValue)

        // 3. Clear removes active annotation immediately
        let clearRes = try invoke(.object([
            "op": .string("clear")
        ]))
        #expect(!clearRes.isError)
        #expect(tracker.annotationSnapshot() == nil)
    }

    @Test("播报字数截断提示 + 播完尾窗保护短确认词")
    func segmenterTruncationCueAndPostSpeechTailAck() {
        var seg = AssistantSpeechSegmenter(softSplitMinLength: 10, maxSpokenCharactersPerTurn: 18)
        let out = seg.ingest(seq: 1, fullText: "这是第一句非常完整的话。这是第二句被截断的长内容说明。", isFinal: true)
        #expect(out.last == AssistantSpeechSegmenter.truncationCue)

        let spoken = "好的，我已经帮你检查完成，你可以继续下一步操作。"
        // During active speaker playback, "好的" appearing in spoken text is treated as echo.
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "好的", recentSpokenText: spoken, isPostSpeechTail: false) == nil)
        // Right after TTS ends (reverb tail), short user acknowledgments MUST NOT be dropped!
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "好的", recentSpokenText: spoken, isPostSpeechTail: true) == "好的")
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "继续", recentSpokenText: spoken, isPostSpeechTail: true) == "继续")

        // Real-world regression: active speaker playback misheard 2-char homophone ("到我" for "好，我") must NEVER self-barge-in,
        // while explicit "停" still stops immediately!
        let liveSpoken = "好，我把已经打开的 GitHub 个人主页切到前台。"
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "到我", recentSpokenText: liveSpoken, isPostSpeechTail: false, isSpeakerActivelyPlaying: true) == nil)
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "到我把已经打", recentSpokenText: liveSpoken, isPostSpeechTail: true, isSpeakerActivelyPlaying: false) == nil)
        #expect(AssistantEchoFilter.extractUserSpeech(recognized: "停", recentSpokenText: liveSpoken, isPostSpeechTail: false, isSpeakerActivelyPlaying: true) == "停")

        // DSH voice model preference: prioritizes DSH auxiliary model when configured,
        // and falls back cleanly to DSH default primary model when auxiliary model is unset.
        let primary = BridgeModelSelection(provider: "deepseek-account", model: "deepseek-chat", reasoningEffort: "high")
        let auxiliary = BridgeModelSelection(provider: "kimi-coding", model: "kimi-k3.2-flash", reasoningEffort: "high")
        let providers = [
            BridgeModelProvider(id: "deepseek-account", name: "DeepSeek", models: [
                BridgeModelItem(provider: "deepseek-account", model: "deepseek-chat", name: "DeepSeek Chat")
            ]),
            BridgeModelProvider(id: "kimi-coding", name: "kimi-coding", models: [
                BridgeModelItem(provider: "kimi-coding", model: "kimi-k3.2-flash", name: "kimi-k3.2-flash")
            ])
        ]

        let withAux = HostBridgeModelState(
            sessionId: "s-voice",
            current: primary,
            defaultSelection: primary,
            auxiliarySelection: auxiliary,
            providers: providers,
            failures: []
        )
        #expect(withAux.preferredVoiceModel == auxiliary)
        #expect(withAux.recommendedFastVoiceModel() == auxiliary)

        let alreadyOnAux = HostBridgeModelState(
            sessionId: "s-voice",
            current: auxiliary,
            defaultSelection: primary,
            auxiliarySelection: auxiliary,
            providers: providers,
            failures: []
        )
        #expect(alreadyOnAux.recommendedFastVoiceModel() == nil)
        // Rate-limit failover from auxiliary provider prefers falling back to DSH's default primary model first.
        #expect(alreadyOnAux.nextFallbackModel(avoidingProviders: []) == primary)

        let withoutAux = HostBridgeModelState(
            sessionId: "s-voice",
            current: primary,
            defaultSelection: primary,
            auxiliarySelection: nil,
            providers: providers,
            failures: []
        )
        #expect(withoutAux.preferredVoiceModel == primary)
        #expect(withoutAux.recommendedFastVoiceModel() == nil)

        // If a reused session was previously on an old auxiliary model and auxiliary is later unset, degrade back to default primary.
        let degradedToPrimary = HostBridgeModelState(
            sessionId: "s-voice",
            current: auxiliary,
            defaultSelection: primary,
            auxiliarySelection: nil,
            providers: providers,
            failures: []
        )
        #expect(degradedToPrimary.recommendedFastVoiceModel() == primary)
    }

    @Test("追问 steer 策略与防双重取消")
    func interruptionPolicySteersFollowUpsAndPreventsDoubleCancel() {
        // Natural follow-up while agent is busy/executing -> steer (do not kill active tool chain)
        #expect(VoiceTurnInterruptionPolicy.classify(
            text: "切到网络页面",
            isTargetSessionBusy: true,
            isAssistantSpeaking: false,
            isToolExecuting: true,
            didAlreadyCancelForCurrentUtterance: false
        ) == .steer)

        // Explicit redirect -> interruptAndSend
        #expect(VoiceTurnInterruptionPolicy.classify(
            text: "算了换一个浏览器打开",
            isTargetSessionBusy: true,
            isAssistantSpeaking: false,
            isToolExecuting: true,
            didAlreadyCancelForCurrentUtterance: false
        ) == .interruptAndSend)

        // Barge-in during TTS playback -> interruptAndSend
        #expect(VoiceTurnInterruptionPolicy.classify(
            text: "那第二个选项呢",
            isTargetSessionBusy: true,
            isAssistantSpeaking: true,
            isToolExecuting: false,
            didAlreadyCancelForCurrentUtterance: false
        ) == .interruptAndSend)

        // Already cancelled during barge-in -> queue (never double-cancel!)
        #expect(VoiceTurnInterruptionPolicy.classify(
            text: "算了不用了",
            isTargetSessionBusy: true,
            isAssistantSpeaking: true,
            isToolExecuting: false,
            didAlreadyCancelForCurrentUtterance: true
        ) == .queue)
    }

    @Test("动态全局窗口租约：支持新打开标准窗口，同时保留严格白名单模式隔离")
    func dynamicStandardWindowLeaseAuthorization() {
        let gate = CancellationGate(dynamicWindowAuthorizer: { wid in wid == 999 })

        // 1. Strict whitelist mode rejects newly opened window 999
        _ = gate.grantLease(TaskLease(
            taskId: "t-strict",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [100],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: true,
            allowDynamicStandardWindows: false,
            ttlMs: 15_000
        ))
        if case .success = gate.authorizeRead(windowId: 999) {
            Issue.record("Strict whitelist lease must not allow unlisted window 999")
        }

        // 2. Dynamic global lease authorizes new non-sensitive window 999, still blocks unauthorized 888
        _ = gate.grantLease(TaskLease(
            taskId: "t-dyn",
            sessionId: "*",
            taskGeneration: 2,
            allowedWindowIds: [100],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: true,
            allowDynamicStandardWindows: true,
            ttlMs: 15_000
        ))
        switch gate.authorizeRead(windowId: 999) {
        case .success: break
        case .failure(let err): Issue.record("Expected dynamic window 999 to be authorized, got \(err)")
        }
        if case .success = gate.authorizeRead(windowId: 888) {
            Issue.record("Dynamic authorizer rejected 888, should remain denied")
        }
    }

    @Test("MCP app_control(focus/open_app) 与 do(click double/right) 及 do(fill replace)")
    func mcpFocusOpenAppAndEnhancedActPrimitives() throws {
        let field = AXTreeNode(
            handle: "e_input",
            snapshot: AXNodeSnapshot(role: "AXTextField", value: "old-draft", text: "地址栏", enabled: true, editable: true),
            children: []
        )
        let btn = AXTreeNode(
            handle: "e_btn",
            snapshot: AXNodeSnapshot(role: "AXButton", text: "刷新", enabled: true),
            children: []
        )
        let root = AXTreeNode(
            handle: "e_root",
            snapshot: AXNodeSnapshot(role: "AXWindow", text: "Browser"),
            children: [field, btn]
        )
        let backend = AnnotateTestBackend(
            root: root,
            framesByHandle: [
                "e_input": CGRect(x: 120, y: 120, width: 240, height: 28),
                "e_btn": CGRect(x: 400, y: 120, width: 64, height: 28)
            ],
            windowRect: CGRect(x: 100, y: 80, width: 800, height: 600)
        )
        let gate = CancellationGate()
        let store = ScopeStore()
        let rec = store.createScope(windowId: 501, ownerPid: 4242, axWindow: nil, access: .write)
        _ = gate.grantLease(TaskLease(
            taskId: "task-enh",
            sessionId: "*",
            taskGeneration: 1,
            allowedWindowIds: [501],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: true,
            ttlMs: 15_000
        ))

        let server = MCPStdioServer(
            gate: gate,
            options: MCPServerOptions(stage: .p3, ptcCompatibleSchema: true),
            scopeStore: store,
            backend: backend,
            appLauncher: { query in
                (true, "Mock\(query)", 7070, "win_707")
            }
        )

        var nextReqId = 1
        func callTool(_ name: String, _ args: JSONValue) throws -> (isError: Bool, body: [String: JSONValue]) {
            let currentId = nextReqId
            nextReqId += 1
            let req = try JSONValue.object([
                "jsonrpc": .string("2.0"),
                "id": .int(currentId),
                "method": .string("tools/call"),
                "params": .object(["name": .string(name), "arguments": args])
            ]).encodeString()
            let box = SyncReplyBox()
            server.handleRawLine(req) { box.store($0) }
            let raw = try #require(box.wait())
            let frame = try JSONValue.parse(raw).objectValue!
            let res = frame["result"]!.objectValue!
            let text = res["content"]!.arrayValue![0].objectValue!["text"]!.stringValue!
            return (res["isError"]?.boolValue ?? false, try JSONValue.parse(text).objectValue!)
        }

        // 1. app_control(focus) focuses the authorized scope window
        let focusRes = try callTool("app_control", .object(["op": .string("focus"), "scope": .string(rec.scopeId)]))
        #expect(!focusRes.isError)
        #expect(focusRes.body["focused"]?.boolValue == true)
        #expect(backend.focusedWindows.first?.0 == 501)

        // 2. app_control(open_app) launches normal app, blocks 1Password
        let openRes = try callTool("app_control", .object(["op": .string("open_app"), "app": .string("Safari")]))
        #expect(!openRes.isError)
        #expect(openRes.body["window"]?.stringValue == "win_707")

        let blockedOpen = try callTool("app_control", .object(["op": .string("open_app"), "app": .string("1Password")]))
        #expect(blockedOpen.isError)
        #expect(blockedOpen.body["code"]?.stringValue == ExecutionErrorCode.denied.rawValue)

        // 3. act do(click, click_type: "double")
        let doubleClickRes = try callTool("act", .object([
            "scope": .string(rec.scopeId),
            "rev": .int(rec.rev),
            "steps": .array([
                .object(["op": .string("find"), "where": .object(["role": .string("AXButton"), "text": .string("刷新")])]),
                .object(["op": .string("assert_unique")]),
                .object(["op": .string("do"), "action": .string("click"), "click_type": .string("double")]),
                .object(["op": .string("verify"), "target": .string("last_action"), "check": .object(["attr": .string("enabled"), "eq": .bool(true)])])
            ])
        ]))
        #expect(!doubleClickRes.isError)
        #expect(backend.clickCalls.last?.1 == .double)

        // 4. act do(fill, replace: true) overwrites non-empty draft cleanly
        let latestRev = store.record(scopeId: rec.scopeId)!.rev
        let replaceFillRes = try callTool("act", .object([
            "scope": .string(rec.scopeId),
            "rev": .int(latestRev),
            "steps": .array([
                .object(["op": .string("find"), "where": .object(["role": .string("AXTextField"), "text": .string("地址栏")])]),
                .object(["op": .string("assert_unique")]),
                .object(["op": .string("do"), "action": .string("fill"), "text": .string("new-url"), "replace": .bool(true)]),
                .object(["op": .string("verify"), "target": .string("last_action"), "check": .object(["attr": .string("value"), "equals_input": .bool(true)])])
            ])
        ]))
        #expect(!replaceFillRes.isError)
        #expect(backend.fillValues["e_input"] == "new-url")
    }

    @Test("诊断环形缓冲区：容量截断与文本导出")
    func diagnosticsRingBufferCapacityAndExport() {
        let ring = VoiceDiagnosticsRingBuffer(capacity: 8)
        for i in 1...12 {
            ring.record(.asrFinal, summary: "utterance-\(i)", detail: "len=\(i)")
        }
        let snap = ring.snapshot()
        #expect(snap.count == 8)
        #expect(snap.first?.summary == "utterance-5")
        #expect(snap.last?.summary == "utterance-12")
        let exported = ring.exportText()
        #expect(exported.contains("utterance-12"))
        #expect(!exported.contains("utterance-1 "))
    }

    @Test("独立语音助手滚动复用策略：严格隔离编程会话，按 30 分钟闲置/跨天/20 轮自动轮换")
    func rollingDedicatedVoiceSessionIsolationAndRotation() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

        let policy = DedicatedVoiceSessionPolicy(
            maxIdleSeconds: 30 * 60,
            maxTurnsPerSession: 20,
            rotateAcrossCalendarDay: true
        )

        let baseDate = utc.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 19, minute: 20))!
        let baseMs = UInt64(baseDate.timeIntervalSince1970 * 1000)

        // 1. Title recognition & rolling title format
        let rollingTitle = policy.makeRollingTitle(at: baseDate, calendar: utc)
        #expect(rollingTitle == "[VoiceDesk] 语音助手 · 12-30 19:20")
        #expect(DedicatedVoiceSessionPolicy.isDedicatedTitle(rollingTitle))
        #expect(DedicatedVoiceSessionPolicy.isDedicatedTitle(DedicatedVoiceSessionPolicy.legacyTitle))
        #expect(!DedicatedVoiceSessionPolicy.isDedicatedTitle("实现 GLOBAL_SEARCH_AND_SYNC"))
        #expect(!DedicatedVoiceSessionPolicy.isDedicatedTitle(nil))

        // 2. Never picks an active coding session even when newer & running
        let codingOnly = [
            BridgeSessionItem(sessionId: "s-code", title: "stock-mind refactor", running: true, updatedAt: baseMs)
        ]
        #expect(policy.pickReusableSession(from: codingOnly, now: baseDate, calendar: utc) == nil)

        // 3. Reuses freshest dedicated voice session within 30 min on same day
        let recentVoiceMs = baseMs - 10 * 60 * 1000 // 10 min ago
        let staleVoiceMs = baseMs - 45 * 60 * 1000  // 45 min ago
        let mixedSessions = [
            BridgeSessionItem(sessionId: "s-code", title: "stock-mind refactor", running: true, updatedAt: baseMs),
            BridgeSessionItem(sessionId: "s-voice-old", title: "[VoiceDesk] 语音助手 · 12-30 18:35", running: false, updatedAt: staleVoiceMs),
            BridgeSessionItem(sessionId: "s-voice-recent", title: "[VoiceDesk] 语音助手 · 12-30 19:10", running: false, updatedAt: recentVoiceMs)
        ]
        #expect(policy.pickReusableSession(from: mixedSessions, now: baseDate, calendar: utc)?.sessionId == "s-voice-recent")

        // 4. Rejects idle (>= 30 min) dedicated voice session so a fresh one is created
        let staleOnly = [
            BridgeSessionItem(sessionId: "s-voice-old", title: "[VoiceDesk] 语音助手 · 12-30 18:35", running: false, updatedAt: staleVoiceMs)
        ]
        #expect(policy.pickReusableSession(from: staleOnly, now: baseDate, calendar: utc) == nil)

        // 5. Rejects yesterday's dedicated voice session across midnight even if < 30 min ago
        let afterMidnight = utc.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 0, minute: 5))!
        let beforeMidnight = utc.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 23, minute: 55))!
        let yesterdaySession = [
            BridgeSessionItem(
                sessionId: "s-voice-yday",
                title: "[VoiceDesk] 语音助手 · 12-30 23:55",
                running: false,
                updatedAt: UInt64(beforeMidnight.timeIntervalSince1970 * 1000)
            )
        ]
        #expect(policy.pickReusableSession(from: yesterdaySession, now: afterMidnight, calendar: utc) == nil)

        // 6. Tracker: cold start does NOT force-new, active turns reuse, 20th turn & 30m idle & cross-day force rotation
        var tracker = DedicatedVoiceSessionTracker()
        #expect(!tracker.needsForcedRotation(now: baseDate, policy: policy, calendar: utc))
        #expect(tracker.shouldRotate(now: baseDate, policy: policy, calendar: utc))

        tracker.bind(sessionId: "s-voice-1", now: baseDate, resetTurns: true)
        #expect(!tracker.needsForcedRotation(now: baseDate.addingTimeInterval(60), policy: policy, calendar: utc))

        for i in 1...19 {
            tracker.recordTurn(sessionId: "s-voice-1", now: baseDate.addingTimeInterval(Double(i) * 10))
            #expect(!tracker.needsForcedRotation(now: baseDate.addingTimeInterval(Double(i) * 10 + 5), policy: policy, calendar: utc))
        }
        // 20th turn hits maxTurnsPerSession -> next idle turn must force rotation
        tracker.recordTurn(sessionId: "s-voice-1", now: baseDate.addingTimeInterval(200))
        #expect(tracker.turnCount == 20)
        #expect(tracker.needsForcedRotation(now: baseDate.addingTimeInterval(205), policy: policy, calendar: utc))

        // Reset via bind -> fresh again, then idle >= 30 min triggers forced rotation
        tracker.bind(sessionId: "s-voice-2", now: baseDate, resetTurns: true)
        #expect(tracker.turnCount == 0)
        #expect(!tracker.needsForcedRotation(now: baseDate.addingTimeInterval(29 * 60), policy: policy, calendar: utc))
        #expect(tracker.needsForcedRotation(now: baseDate.addingTimeInterval(30 * 60), policy: policy, calendar: utc))

        // Cross-day triggers forced rotation even if idle < 30 min
        tracker.bind(sessionId: "s-voice-3", now: beforeMidnight, resetTurns: true)
        #expect(tracker.needsForcedRotation(now: afterMidnight, policy: policy, calendar: utc))
    }

    @Test("双平面协议、10ms桌面语义总线、动态OS应用发现与静态KV-Cache系统提示词")
    func fastBrainProtocolParsingAndOrchestration() {
        let streaming1 = "<think>internal thought</think>好的，马上帮你打开 GitHub。<<<AC"
        #expect(FastBrainProtocolParser.visibleSpokenPrefix(from: streaming1) == "好的，马上帮你打开 GitHub。")

        let finalTarget = FastBrainProtocolParser.parseFinal("好，打开 GitHub。\n<<<ACTION:{\"type\":\"open_target\",\"target\":\"https://github.com\"}>>>")
        #expect(finalTarget.spokenReply == "好，打开 GitHub。")
        #expect(finalTarget.action == .openTarget(target: "https://github.com"))

        // Backward-compatible parsing of open_url / open_app into unified openTarget
        let legacyURL = FastBrainProtocolParser.parseFinal("好。\n<<<ACTION:{\"type\":\"open_url\",\"url\":\"github.com\"}>>>")
        #expect(legacyURL.action == .openTarget(target: "https://github.com"))

        let finalDSH = FastBrainProtocolParser.parseFinal("好，我让后台查一下最近的 Actions。\n<<<ACTION:{\"type\":\"dispatch_dsh\",\"goal\":\"检查 WeSnap 最近的 GitHub Actions\",\"mode\":\"steer\"}>>>")
        #expect(finalDSH.action == .dispatchDSH(goal: "检查 WeSnap 最近的 GitHub Actions", mode: "steer"))

        // Static system prompt invariant across changing screen contexts (guarantees 100% MLX KV-cache prefix reuse!)
        var orch = FastBrainOrchestrator(maxHistoryMessages: 4)
        for i in 1...4 {
            orch.recordExchange(user: "u\(i)", assistant: "a\(i)")
        }
        #expect(orch.history.count == 4)
        #expect(orch.history.first?.content == "u3")
        let turn1 = orch.buildTurnMessages(
            userText: "打开设置",
            context: .init(desktopSummary: "前台应用=Microsoft Edge | URL=https://github.com/pony/WeSnap", dshBusy: false)
        )
        let turn2 = orch.buildTurnMessages(
            userText: "看看报错",
            context: .init(desktopSummary: "前台应用=Visual Studio Code | 窗口=VoiceDesk", dshBusy: true)
        )
        #expect(turn1.first?.role == "system")
        #expect(turn1.first?.content == FastBrainOrchestrator.staticSystemPrompt)
        #expect(turn1.first?.content == turn2.first?.content)
        #expect(turn1.last?.content.contains("WeSnap") == true)
        #expect(turn2.last?.content.contains("后台执行中") == true)

        // Live DesktopContextSnapshot generates priority-ordered dynamic ASR vocabulary with zero hardcoded word lists
        let snap = DesktopContextSnapshot(
            frontmostAppName: "Microsoft Edge",
            windowTitle: "pony/MyNewProject · GitHub",
            activeURL: "https://github.com/pony/MyNewProject/actions",
            visibleEntities: ["MyNewProject", "Actions", "Deploy Pipeline"],
            workspaceProjects: ["VoiceDesk", "AlphaEngine"],
            installedAppNames: ["Microsoft Edge", "飞书", "Visual Studio Code"]
        )
        let hints = snap.asrContextualStrings(maxCount: 32)
        #expect(hints.first == "MyNewProject")
        #expect(hints.contains("Deploy Pipeline"))
        #expect(hints.contains("AlphaEngine"))
        #expect(hints.contains("github.com"))
        let summary = snap.compactPromptSummary()
        #expect(summary.contains("Microsoft Edge"))
        #expect(summary.contains("MyNewProject"))
        #expect(summary.contains("AlphaEngine"))

        // DynamicAppResolver matches exact, localized, substring, and acronym queries without hardcoded alias maps
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "vscode", queryCompact: "vscode", candidates: ["Visual Studio Code"]) >= 80)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "edge", queryCompact: "edge", candidates: ["Microsoft Edge"]) >= 70)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "飞书", queryCompact: "飞书", candidates: ["飞书", "Lark"]) == 100)

        // HostBridge turn_error event decodes DSH 429 rate-limit errors cleanly
        let errLine = #"{"ok":true,"type":"turn_error","sessionId":"s-live","code":"RATE_LIMIT","message":"429 limit"}"#
        #expect(HostBridgeClient.decodeStreamEvent(errLine) == .turnError(sessionId: "s-live", code: "RATE_LIMIT", message: "429 limit"))

        // Client-side empty-turn watchdog catches both instant (<500ms) 429 crashes and running->idle silent errors
        var wd = DSHTurnOutcomeWatchdog(fastFailGraceSeconds: 2.5, stallNoticeSeconds: 18.0)
        wd.markDispatched(sessionId: "s1", promptText: "打开浏览器", nowUptime: 100.0)
        #expect(wd.evaluate(sessionId: "s1", isBusy: false, needsInput: false, isToolExecuting: false, nowUptime: 101.0) == nil)
        #expect(wd.evaluate(sessionId: "s1", isBusy: false, needsInput: false, isToolExecuting: false, nowUptime: 103.0) == .emptyTurnEnded(promptText: "打开浏览器"))

        wd.markDispatched(sessionId: "s1", promptText: "查报错", nowUptime: 200.0)
        #expect(wd.evaluate(sessionId: "s1", isBusy: true, needsInput: false, isToolExecuting: false, nowUptime: 200.5) == nil)
        #expect(wd.evaluate(sessionId: "s1", isBusy: false, needsInput: false, isToolExecuting: false, nowUptime: 201.0) == .emptyTurnEnded(promptText: "查报错"))

        wd.markDispatched(sessionId: "s1", promptText: "你好", nowUptime: 300.0)
        wd.markAssistantOutput(for: "s1")
        #expect(wd.evaluate(sessionId: "s1", isBusy: false, needsInput: false, isToolExecuting: false, nowUptime: 310.0) == nil)
    }
}
