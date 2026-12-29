import CoreGraphics
import Foundation
import Testing
@testable import VoiceDeskCore

private final class AnnotateTestBackend: ExecutionBackend, @unchecked Sendable {
    let root: AXTreeNode
    let framesByHandle: [String: CGRect]
    let windowRect: CGRect

    init(root: AXTreeNode, framesByHandle: [String: CGRect], windowRect: CGRect) {
        self.root = root
        self.framesByHandle = framesByHandle
        self.windowRect = windowRect
    }

    func scanScope(scope: String, withinHandle: String?) throws -> AXScanTree {
        AXScanTree(root: root, isComplete: true)
    }

    func readSnapshot(forHandle handle: String, scope: String) -> AXNodeSnapshot? {
        root.flatten().first(where: { $0.handle == handle })?.snapshot
    }

    func isWindowFocused(scope: String) -> Bool { true }
    func hasModalDialog(scope: String) -> Bool { false }
    func setValue(handle: String, scope: String, text: String) -> Bool { false }
    func press(handle: String, scope: String) -> Bool { false }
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
}
