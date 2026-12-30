import Foundation

public struct FastBrainHealth: Sendable, Codable, Equatable {
    public let ok: Bool
    public let llmReady: Bool
    public let visionReady: Bool?
    public let ttsReady: Bool
    public let streamingTTS: Bool?
    public let ttsSampleRate: Int?
    public let kvCacheTokens: Int?
    public let llmBackend: String?
    public let llmModel: String?
    public let ttsModel: String?
    public let modelsDir: String?
    public let loadingStatus: String?
    public let llmError: String?
    public let ttsError: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case llmReady = "llm_ready"
        case visionReady = "vision_ready"
        case ttsReady = "tts_ready"
        case streamingTTS = "streaming_tts"
        case ttsSampleRate = "tts_sample_rate"
        case kvCacheTokens = "kv_cache_tokens"
        case llmBackend = "llm_backend"
        case llmModel = "llm_model"
        case ttsModel = "tts_model"
        case modelsDir = "models_dir"
        case loadingStatus = "loading_status"
        case llmError = "llm_error"
        case ttsError = "tts_error"
    }
}

public struct FastBrainChatMessage: Sendable, Codable, Equatable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Clean Speech-Plane action taxonomy.
/// The local MLX Front-Door NEVER maintains brittle app/site alias tables or swallows multi-step tasks:
///   - `.none`: direct conversation or answering from the 10ms live `<screen_context>`
///   - `.openTarget`: single-step OS-native launch of an explicit URL or dynamically discovered macOS app
///   - `.dispatchDSH`: async hand-off to DSH for ANY multi-step, repo/web/code/UI/inspection task
///   - `.cancelDSH` / `.clearAnnotation`: immediate local control primitives
public enum FastBrainAction: Sendable, Equatable {
    case none
    case openTarget(target: String)
    case localAction(LocalOSAction)
    case inspectScreen(question: String)
    case dispatchDSH(goal: String, mode: String)
    case cancelDSH
    case clearAnnotation
    case pauseListening

    /// True for single-step stateless OS primitives whose feedback should come strictly from
    /// deterministic execution results (earcon + HUD), never from speculative pre-execution TTS
    /// or multi-turn chat history.
    public var isStatelessLocalAction: Bool {
        switch self {
        case .openTarget, .localAction, .clearAnnotation, .cancelDSH, .pauseListening:
            return true
        case .none, .inspectScreen, .dispatchDSH:
            return false
        }
    }

    public var traceSummary: String {
        switch self {
        case .none: return "none"
        case .openTarget(let target): return "open_target(\(target))"
        case .localAction(let action): return "local(\(action))"
        case .inspectScreen(let q): return "inspect_screen(\(q))"
        case .dispatchDSH(let goal, let mode): return "dispatch_dsh[\(mode)](\(String(goal.prefix(64))))"
        case .cancelDSH: return "cancel_dsh"
        case .clearAnnotation: return "clear_annotation"
        case .pauseListening: return "pause_listening"
        }
    }
}

public struct FastBrainDecision: Sendable, Equatable {
    public let spokenReply: String
    public let action: FastBrainAction
    public let rawOutput: String

    public init(spokenReply: String, action: FastBrainAction, rawOutput: String) {
        self.spokenReply = spokenReply
        self.action = action
        self.rawOutput = rawOutput
    }
}

/// Decides how much `<screen_context>` to inject into a 4B FastBrain turn (Principle of Least Context).
/// Global launch/navigation commands with no screen reference receive `.minimalGlobal` so 24 unrelated
/// UI buttons from the current window never hijack 4B attention.
public enum ScreenContextMode: String, Sendable, Equatable {
    case minimalGlobal = "minimal_global"
    case fullScreen = "full_screen"
}

public enum ScreenContextRelevancePolicy {
    private static let globalLaunchPrefixes: [String] = [
        "打开", "启动", "切到", "切换到", "访问", "进入",
        "帮我打开", "请打开", "给我打开", "去打开", "把",
        "open ", "launch ", "switch to ", "go to "
    ]

    private static let screenReferenceCues: [String] = [
        "这", "那", "当前", "这里", "那里", "屏幕", "画面", "页面", "网页", "窗口",
        "按钮", "链接", "图标", "弹窗", "报错", "错误", "日志", "代码", "文件", "设置",
        "项目", "仓库", "标签", "上面", "下面", "左边", "右边", "里面", "里的", "上的",
        "点", "点击", "点开", "指", "标", "看看", "看下", "看一下", "查一下", "查下",
        "总结", "翻译", "解释", "什么", "怎么", "为什么", "哪个", "哪些", "有没有",
        "this", "that", "here", "screen", "window", "button", "link", "error", "click"
    ]

    public static func mode(for userText: String) -> ScreenContextMode {
        let trimmed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 36 else { return .fullScreen }
        let lower = trimmed.lowercased()

        // Any explicit screen/deictic/inspection cue needs full screen grounding.
        if screenReferenceCues.contains(where: { lower.contains($0) }) {
            return .fullScreen
        }

        // Pure global launch utterances ("打开 GitHub", "把 Notion 打开", "切到 Chrome") do not need
        // the current window's 24 visible UI buttons injected into the 4B model.
        if lower.hasPrefix("把") && (lower.contains("打开") || lower.contains("启动")) {
            return .minimalGlobal
        }
        if globalLaunchPrefixes.contains(where: { $0 != "把" && lower.hasPrefix($0) }) {
            return .minimalGlobal
        }
        return .fullScreen
    }
}

public enum FastBrainGuardResult: Sendable, Equatable {
    case allow
    case rejectScreenHijack(reason: String)
}

/// Deterministic post-inference grounding check preventing a small local model from hijacking an explicit
/// global target into an unrelated title or button pulled from `<screen_context>`.
public enum FastBrainActionGrounder {
    private static let cjkDeicticCues: [String] = [
        "这", "那", "当前", "这里", "那里", "屏幕", "页面", "网页", "窗口", "按钮", "链接",
        "上面", "下面", "左边", "右边", "它"
    ]

    private static let asciiDeicticWords: Set<String> = [
        "this", "that", "here", "it"
    ]

    private static let genericBrowserTargets: Set<String> = [
        "浏览器", "默认浏览器", "我的浏览器", "browser", "default browser", "__default_browser__"
    ]

    public static func validate(
        action: FastBrainAction,
        userText: String,
        snapshot: DesktopContextSnapshot
    ) -> FastBrainGuardResult {
        let targetRaw: String
        switch action {
        case .openTarget(let target):
            targetRaw = target
        case .localAction(.clickVisibleElement(let query)),
             .localAction(.annotateVisibleElement(let query)):
            targetRaw = query
        default:
            return .allow
        }

        let lowerUser = userText.lowercased()
        // If user explicitly used a deictic/screen reference ("点这个", "open this"), allow screen grounding.
        // Match ASCII deictic words strictly on word boundaries so "it" never matches inside "github".
        if cjkDeicticCues.contains(where: { lowerUser.contains($0) }) {
            return .allow
        }
        let asciiWords = lowerUser.split(whereSeparator: { !$0.isASCII || !$0.isLetter }).map(String.init)
        if asciiWords.contains(where: { asciiDeicticWords.contains($0) }) {
            return .allow
        }

        let targetTokens = extractComparableTokens(from: targetRaw)
        guard !targetTokens.isEmpty else { return .allow }

        // Generic browser request ("打开浏览器" -> Safari/Edge) is always grounded.
        if genericBrowserTargets.contains(where: { lowerUser.contains($0) }) {
            return .allow
        }

        // If any token of the action target lexically or phonetically matches what the user actually said, allow it.
        for tok in targetTokens {
            if PhoneticTargetMatcher.hasOverlap(needle: tok, in: userText) {
                return .allow
            }
        }

        // Otherwise, check whether the ungrounded target was copied from the active screen context.
        var screenCorpusParts: [String] = []
        if let app = snapshot.frontmostAppName { screenCorpusParts.append(app) }
        if let title = snapshot.windowTitle { screenCorpusParts.append(title) }
        if let url = snapshot.activeURL { screenCorpusParts.append(url) }
        screenCorpusParts.append(contentsOf: snapshot.visibleEntities)
        let screenCorpus = screenCorpusParts.joined(separator: " ")

        guard !screenCorpus.isEmpty else { return .allow }

        let copiedFromScreen = targetTokens.contains { tok in
            let compactTok = tok.lowercased().filter { $0.isLetter || $0.isNumber }
            guard compactTok.count >= 2 else { return false }
            return screenCorpus.lowercased().contains(compactTok)
        }
        if copiedFromScreen {
            return .rejectScreenHijack(
                reason: "动作目标「\(targetRaw)」与用户语音「\(userText)」无关联，疑似受当前屏幕上下文干扰"
            )
        }
        return .allow
    }

    private static func extractComparableTokens(from rawTarget: String) -> [String] {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var tokens: [String] = []
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = url.host, !host.isEmpty {
            let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let parts = cleanHost.split(separator: ".").map(String.init)
            if let primary = parts.first, primary.count >= 2 {
                tokens.append(primary)
            }
            for comp in url.pathComponents where comp != "/" && comp.count >= 2 {
                tokens.append(comp)
            }
        } else {
            tokens.append(trimmed)
            let seps = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/·|—–-_:()[]"))
            for part in trimmed.components(separatedBy: seps) where part.count >= 2 {
                tokens.append(part)
            }
        }
        return tokens
    }
}

/// Parses streaming and final output from the local MLX Front-Door Brain.
/// Action-First Protocol:
///   - Action turns emit `<<<ACTION:{...}>>>` FIRST so speculative spoken text is NEVER streamed to TTS
///     before the action is parsed and grounded.
///   - Pure Q&A turns start directly with spoken text and stream immediately from the first clause.
/// Backward compatible with legacy `<spoken>\n<<<ACTION:{...}>>>` outputs.
public enum FastBrainProtocolParser {
    public static let actionPrefix = "<<<ACTION:"
    public static let actionSuffix = ">>>"

    public static func visibleSpokenPrefix(from rawAccumulated: String) -> String {
        let cleaned = stripThinkingBlocks(rawAccumulated)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Action-first turns begin with `<` (`<`, `<<`, `<<<ACTION:...`): hold all TTS/subtitle output
        // until the full action JSON finishes and passes deterministic grounding validation.
        if cleaned.hasPrefix("<") {
            return ""
        }
        var text = cleaned
        if let markerRange = text.range(of: "<<<") {
            text = String(text[..<markerRange.lowerBound])
        } else if text.hasSuffix("<<") {
            text = String(text.dropLast(2))
        } else if text.hasSuffix("<") {
            text = String(text.dropLast(1))
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseFinal(_ rawOutput: String) -> FastBrainDecision {
        let withoutThink = stripThinkingBlocks(rawOutput)
        let spoken: String
        let action: FastBrainAction

        if let start = withoutThink.range(of: actionPrefix) {
            let leadingText = String(withoutThink[..<start.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let afterPrefix = withoutThink[start.upperBound...]
            let jsonSlice: Substring
            let trailingText: String
            if let end = afterPrefix.range(of: actionSuffix) {
                jsonSlice = afterPrefix[..<end.lowerBound]
                trailingText = String(afterPrefix[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                jsonSlice = afterPrefix
                trailingText = ""
            }
            action = parseActionJSON(String(jsonSlice).trimmingCharacters(in: .whitespacesAndNewlines))
            spoken = [leadingText, trailingText]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        } else {
            spoken = withoutThink.trimmingCharacters(in: .whitespacesAndNewlines)
            action = .none
        }

        return FastBrainDecision(spokenReply: spoken, action: action, rawOutput: rawOutput)
    }

    private static func stripThinkingBlocks(_ input: String) -> String {
        var s = input
        while let open = s.range(of: "<think>") {
            if let close = s.range(of: "</think>", range: open.upperBound..<s.endIndex) {
                s.removeSubrange(open.lowerBound..<close.upperBound)
            } else {
                s.removeSubrange(open.lowerBound..<s.endIndex)
                break
            }
        }
        return s
    }

    private static func parseActionJSON(_ raw: String) -> FastBrainAction {
        guard !raw.isEmpty,
              let parsed = try? JSONValue.parse(raw),
              let obj = parsed.objectValue,
              let type = obj["type"]?.stringValue?.lowercased() else {
            return .none
        }
        switch type {
        case "open_target":
            guard let target = obj["target"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !target.isEmpty else { return .none }
            return .openTarget(target: target)
        case "open_url":
            guard let url = obj["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty else { return .none }
            return .openTarget(target: normalizeURL(url))
        case "open_app", "focus_app":
            guard let app = obj["app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !app.isEmpty else { return .none }
            return .openTarget(target: app)
        case "open_and_play":
            guard let target = (obj["target"]?.stringValue ?? obj["app"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !target.isEmpty else { return .none }
            return .localAction(.openAndPlay(target: target))
        case "media_control":
            guard let rawCmd = obj["command"]?.stringValue?.lowercased(),
                  let cmd = MediaCommand(rawValue: rawCmd) else { return .none }
            return .localAction(.media(cmd))
        case "system_control":
            guard let rawCmd = obj["command"]?.stringValue?.lowercased(),
                  let cmd = SystemHardwareCommand(rawValue: rawCmd) else { return .none }
            return .localAction(.system(cmd))
        case "window_layout":
            guard let rawLayout = (obj["layout"]?.stringValue ?? obj["command"]?.stringValue)?.lowercased(),
                  let layout = WindowLayoutCommand(rawValue: rawLayout) else { return .none }
            return .localAction(.windowLayout(layout))
        case "browser_nav":
            guard let rawCmd = obj["command"]?.stringValue?.lowercased(),
                  let nav = BrowserNavCommand(rawValue: rawCmd) else { return .none }
            return .localAction(.browserNav(nav))
        case "scroll":
            guard let rawDir = (obj["direction"]?.stringValue ?? obj["command"]?.stringValue)?.lowercased(),
                  let dir = LocalScrollDirection(rawValue: rawDir) else { return .none }
            return .localAction(.scroll(dir))
        case "web_search":
            guard let q = obj["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !q.isEmpty else { return .none }
            let eng = WebSearchEngine(rawValue: (obj["engine"]?.stringValue ?? "google").lowercased()) ?? .google
            return .localAction(.webSearch(engine: eng, query: q))
        case "click_element":
            guard let q = (obj["query"]?.stringValue ?? obj["target"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !q.isEmpty else { return .none }
            return .localAction(.clickVisibleElement(query: q))
        case "annotate_element":
            guard let q = (obj["query"]?.stringValue ?? obj["target"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !q.isEmpty else { return .none }
            return .localAction(.annotateVisibleElement(query: q))
        case "open_folder":
            guard let q = (obj["query"]?.stringValue ?? obj["target"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !q.isEmpty else { return .none }
            return .localAction(.openFolder(query: q))
        case "inspect_screen", "look_at_screen", "see_screen":
            let q = (obj["question"]?.stringValue ?? obj["goal"]?.stringValue ?? obj["query"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .inspectScreen(question: q)
        case "dispatch_dsh":
            guard let goal = obj["goal"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !goal.isEmpty,
                  goal != "用户的完整具体任务",
                  goal != "具体需求" else { return .none }
            let mode = obj["mode"]?.stringValue == "steer" ? "steer" : "queue"
            return .dispatchDSH(goal: goal, mode: mode)
        case "cancel_dsh":
            return .cancelDSH
        case "clear_annotation":
            return .clearAnnotation
        case "pause_listening", "stop_listening", "mute_mic":
            return .pauseListening
        default:
            return .none
        }
    }

    private static func normalizeURL(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return raw
        }
        return "https://" + raw
    }
}

/// Manages compact Front-Door Brain conversation state with a 100% STATIC system prompt
/// so Apple Silicon MLX reuses its precomputed system-prompt KV-cache on every single turn.
/// Live 10ms screen semantics (`<screen_context>`) are attached cleanly to the active user turn.
public struct FastBrainOrchestrator: Sendable {
    public struct RuntimeContext: Sendable, Equatable {
        public let desktopSummary: String
        public let dshBusy: Bool
        public let dshNeedsInput: Bool
        public let hasPendingConfirmation: Bool

        public init(
            desktopSummary: String = "",
            dshBusy: Bool = false,
            dshNeedsInput: Bool = false,
            hasPendingConfirmation: Bool = false
        ) {
            self.desktopSummary = desktopSummary
            self.dshBusy = dshBusy
            self.dshNeedsInput = dshNeedsInput
            self.hasPendingConfirmation = hasPendingConfirmation
        }
    }

    /// 100% invariant static system prompt — guarantees MLX KV-cache hit on every turn.
    /// Uses Action-First formatting for tool turns so unverified confirmations are never streamed to TTS.
    public static let staticSystemPrompt: String = """
    你是运行在用户 Mac 上的 VoiceDesk 实时语音前端大脑（System 1 本地优先）。不输出思考过程，不使用 Markdown。

    输出格式协议（严格遵守）：
    - 需要执行动作时，第一行必须直接输出 <<<ACTION:{...}>>>。单步本地动作无需附加口语；仅 inspect_screen / dispatch_dsh 可在第二行附极短过渡语（≤8字）。
    - 仅纯闲聊、常识问答或无需动作的简短回答时，直接输出 1 句自然口语（≤28字），不输出 <<<ACTION:>>>。

    每轮你会收到 <screen_context>（后台状态，及按需附带的当前桌面信息）。

    路由原则（Local-First 本地优先）：
    1. 严格以用户语音意图为准；仅当用户明确指代当前屏幕元素或读音与屏幕词高度相近时，才引用屏幕可见词。绝不用当前窗口标题或按钮覆盖用户明确指定的外部网站或应用。
    2. 单步本地 macOS 动作（优先本地执行，不惊动后台 DSH）：
       - 打开应用或网址：<<<ACTION:{"type":"open_target","target":"应用名或完整https网址"}>>>
       - 打开音乐应用并播放：<<<ACTION:{"type":"open_and_play","target":"音乐应用名"}>>>
       - 媒体控制（play_pause/next_track/previous_track）：<<<ACTION:{"type":"media_control","command":"play_pause"}>>>
       - 点击当前屏幕可见控件（仅当用户明确要点屏幕元素，非高危）：<<<ACTION:{"type":"click_element","query":"控件名"}>>>
       - 指向标注屏幕控件：<<<ACTION:{"type":"annotate_element","query":"控件名"}>>>
       - 窗口布局（left_half/right_half/maximize/center/minimize/hide_app/previous_app）：<<<ACTION:{"type":"window_layout","layout":"left_half"}>>>
       - 浏览器导航（refresh/back/forward/new_tab/close_tab/zoom_in/zoom_out）：<<<ACTION:{"type":"browser_nav","command":"refresh"}>>>
       - 页面滚动（down/up/top/bottom）：<<<ACTION:{"type":"scroll","direction":"down"}>>>
       - 系统硬件（volume_up/volume_down/mute_toggle/brightness_up/brightness_down/screenshot/lock_screen）：<<<ACTION:{"type":"system_control","command":"volume_down"}>>>
       - 网页搜索（google/github/baidu/bilibili/zhihu/youtube）：<<<ACTION:{"type":"web_search","engine":"google","query":"关键词"}>>>
       - 打开本机目录/项目文件夹：<<<ACTION:{"type":"open_folder","query":"目录名"}>>>
       - 看当前屏幕画面/图片/图标/报错弹窗（本地视觉）：<<<ACTION:{"type":"inspect_screen","question":"具体查看问题"}>>>
    3. 多步推理、读代码/长文/日志、改文件、或高危操作（发送/删除/提交/支付）→ 输出：
       <<<ACTION:{"type":"dispatch_dsh","goal":"完整具体任务目标","mode":"queue"}>>>
       （若 DSH 正在执行且用户在补充，mode 填 "steer"）
    4. 停止/取消后台任务 → <<<ACTION:{"type":"cancel_dsh"}>>>；清除标注 → <<<ACTION:{"type":"clear_annotation"}>>>；暂停/停止监听或闭麦 → <<<ACTION:{"type":"pause_listening"}>>>
    """

    public private(set) var history: [FastBrainChatMessage] = []
    public let maxHistoryMessages: Int

    public init(maxHistoryMessages: Int = 8) {
        self.maxHistoryMessages = max(2, maxHistoryMessages)
    }

    public mutating func reset() {
        history.removeAll(keepingCapacity: true)
    }

    public mutating func recordExchange(user: String, assistant: String) {
        let u = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        // Avoid stacking identical repeated turns (prevents 4B in-context repetition lock-in).
        if !u.isEmpty && !a.isEmpty && history.count >= 2 {
            let lastUser = history[history.count - 2]
            let lastAssistant = history[history.count - 1]
            if lastUser.role == "user" && lastAssistant.role == "assistant"
                && Self.normalizeUtteranceKey(lastUser.content) == Self.normalizeUtteranceKey(u)
                && Self.normalizeUtteranceKey(lastAssistant.content) == Self.normalizeUtteranceKey(a) {
                return
            }
        }
        if !u.isEmpty {
            history.append(FastBrainChatMessage(role: "user", content: String(u.prefix(240))))
        }
        if !a.isEmpty {
            history.append(FastBrainChatMessage(role: "assistant", content: String(a.prefix(240))))
        }
        if history.count > maxHistoryMessages {
            history.removeFirst(history.count - maxHistoryMessages)
        }
    }

    /// Concise system prompt for Tier-1.5 on-device MLX VLM visual inspection turns.
    public static let localVisionSystemPrompt: String = """
    你是运行在用户 Mac 上的 VoiceDesk 本地视觉助手（Qwen3.5-4B，纯本地看图，不上传云端）。你的回答会被直接朗读，请遵守：
    1. 结合截图直接回答用户问题，控制在 1–2 句自然口语（≤48字），不带 Markdown、不输出思考过程。
    2. 只描述截图中真实可见的内容，看不清就如实说看不清，绝不编造。
    3. 仅当用户明确要求继续执行多步操作/改代码/点击复杂界面且单靠看图回答不够时，先简短说出看到的重点，再另起一行输出：
       <<<ACTION:{"type":"dispatch_dsh","goal":"结合屏幕视觉信息后的完整具体任务目标","mode":"queue"}>>>
    """

    public static func buildVisionUserPrompt(
        userText: String,
        question: String,
        appName: String,
        windowTitle: String?,
        desktopSummary: String
    ) -> String {
        var lines: [String] = []
        if let title = windowTitle, !title.isEmpty {
            lines.append("当前窗口：\(appName) · \(title)")
        } else {
            lines.append("当前应用：\(appName)")
        }
        if !desktopSummary.isEmpty {
            lines.append("辅助摘要：\(String(desktopSummary.prefix(220)))")
        }
        let focus = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !focus.isEmpty && focus != userText {
            lines.append("重点查看：\(focus)")
        }
        lines.append("用户原话：\(userText)")
        return lines.joined(separator: "\n")
    }

    public func buildTurnMessages(
        userText: String,
        context: RuntimeContext,
        contextMode: ScreenContextMode? = nil
    ) -> [FastBrainChatMessage] {
        var messages: [FastBrainChatMessage] = [
            FastBrainChatMessage(role: "system", content: Self.staticSystemPrompt)
        ]
        let effectiveMode = contextMode ?? ScreenContextRelevancePolicy.mode(for: userText)

        // Stateless global launch turns run without noisy multi-turn chat history or screen buttons
        // so unrelated prior replies or current window titles can never hijack the target.
        if effectiveMode == .fullScreen {
            let currentKey = Self.normalizeUtteranceKey(userText)
            var effectiveHistory = history
            while !currentKey.isEmpty && effectiveHistory.count >= 2 {
                let tailUser = effectiveHistory[effectiveHistory.count - 2]
                let tailAssistant = effectiveHistory[effectiveHistory.count - 1]
                if tailUser.role == "user" && tailAssistant.role == "assistant"
                    && Self.normalizeUtteranceKey(tailUser.content) == currentKey {
                    effectiveHistory.removeLast(2)
                } else {
                    break
                }
            }
            messages.append(contentsOf: effectiveHistory)
        }

        let dshStatus = context.dshNeedsInput
            ? "等待用户在DSH窗口确认"
            : (context.dshBusy ? "后台执行中" : "空闲")
        var ctxLines: [String] = []
        if effectiveMode == .fullScreen, !context.desktopSummary.isEmpty {
            ctxLines.append(context.desktopSummary)
        }
        ctxLines.append("后台DSH状态: \(dshStatus)")
        if context.hasPendingConfirmation {
            ctxLines.append("有待确认的高风险操作卡片")
        }
        let userContent = """
        <screen_context>
        \(ctxLines.joined(separator: "\n"))
        </screen_context>
        用户语音：\(userText)
        """
        messages.append(FastBrainChatMessage(role: "user", content: userContent))
        return messages
    }

    private static func normalizeUtteranceKey(_ raw: String) -> String {
        raw.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }
}

public enum FastBrainError: LocalizedError, Sendable {
    case invalidEndpoint
    case httpStatus(Int, String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "本地快脑地址无效"
        case .httpStatus(let code, let detail): return "本地快脑返回 HTTP \(code)：\(detail)"
        case .emptyResponse: return "本地快脑未返回有效内容"
        }
    }
}

/// Pure Foundation async client talking to the local MLX Voice Brain service (`127.0.0.1:11435`).
/// Supports SSE token streaming (with KV-cache reuse) and raw 24kHz s16le PCM streaming TTS with instant cancel.
public final class FastBrainClient: Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL = URL(string: "http://127.0.0.1:11435")!) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    public func checkHealth() async -> FastBrainHealth? {
        let url = baseURL.appendingPathComponent("health")
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(FastBrainHealth.self, from: data)
        } catch {
            return nil
        }
    }

    public func streamChat(
        messages: [FastBrainChatMessage],
        maxTokens: Int = 140,
        temperature: Double = 0.2,
        onSpokenTextUpdated: @escaping @Sendable (String) -> Void
    ) async throws -> FastBrainDecision {
        let url = baseURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 20

        struct Payload: Encodable {
            let messages: [FastBrainChatMessage]
            let max_tokens: Int
            let temperature: Double
            let stream: Bool
        }
        req.httpBody = try JSONEncoder().encode(
            Payload(messages: messages, max_tokens: maxTokens, temperature: temperature, stream: true)
        )
        return try await executeStreamChatRequest(req, onSpokenTextUpdated: onSpokenTextUpdated)
    }

    /// Streams a Tier-1.5 multimodal visual inspection turn to the local MLX VLM (`Qwen3.5-4B`) with a base64 PNG data URI.
    public func streamVisionChat(
        systemPrompt: String = FastBrainOrchestrator.localVisionSystemPrompt,
        userText: String,
        imageDataURI: String,
        maxTokens: Int = 140,
        temperature: Double = 0.15,
        onSpokenTextUpdated: @escaping @Sendable (String) -> Void
    ) async throws -> FastBrainDecision {
        let url = baseURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 30

        let payload: JSONValue = .object([
            "messages": .array([
                .object([
                    "role": .string("system"),
                    "content": .string(systemPrompt)
                ]),
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object([
                            "type": .string("image_url"),
                            "image_url": .object(["url": .string(imageDataURI)])
                        ]),
                        .object([
                            "type": .string("text"),
                            "text": .string(userText)
                        ])
                    ])
                ])
            ]),
            "max_tokens": .int(maxTokens),
            "temperature": .double(temperature),
            "stream": .bool(true)
        ])
        req.httpBody = try payload.encodeString().data(using: .utf8)
        return try await executeStreamChatRequest(req, onSpokenTextUpdated: onSpokenTextUpdated)
    }

    private func executeStreamChatRequest(
        _ req: URLRequest,
        onSpokenTextUpdated: @escaping @Sendable (String) -> Void
    ) async throws -> FastBrainDecision {
        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var body = ""
            for try await line in bytes.lines { body += line }
            throw FastBrainError.httpStatus(http.statusCode, String(body.prefix(160)))
        }

        var rawAccumulated = ""
        var lastVisibleSpoken = ""

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let parsed = try? JSONValue.parse(payload),
                  let obj = parsed.objectValue,
                  let choices = obj["choices"]?.arrayValue,
                  let first = choices.first?.objectValue,
                  let delta = first["delta"]?.objectValue,
                  let piece = delta["content"]?.stringValue,
                  !piece.isEmpty else {
                continue
            }
            rawAccumulated += piece
            let visible = FastBrainProtocolParser.visibleSpokenPrefix(from: rawAccumulated)
            if visible != lastVisibleSpoken {
                lastVisibleSpoken = visible
                onSpokenTextUpdated(visible)
            }
        }

        guard !rawAccumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FastBrainError.emptyResponse
        }
        return FastBrainProtocolParser.parseFinal(rawAccumulated)
    }

    /// Streams raw 24kHz mono 16-bit little-endian PCM chunks from `POST /v1/audio/speech/stream`.
    /// Cancelling the consuming Swift `Task` immediately closes the TCP socket, aborting server GPU synthesis.
    public func streamSpeechPCM(
        text: String,
        voice: String = "Vivian",
        speed: Double = 1.05,
        streamingInterval: Double = 0.45
    ) -> AsyncThrowingStream<Data, Error> {
        let url = baseURL.appendingPathComponent("v1/audio/speech/stream")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 20

        struct StreamTTSPayload: Encodable {
            let input: String
            let voice: String
            let speed: Double
            let streaming_interval: Double
        }
        let bodyData = try? JSONEncoder().encode(
            StreamTTSPayload(input: text, voice: voice, speed: speed, streaming_interval: streamingInterval)
        )
        req.httpBody = bodyData

        return AsyncThrowingStream { continuation in
            let delegate = PCMStreamDelegate(continuation: continuation)
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 18
            config.timeoutIntervalForResource = 35
            config.waitsForConnectivity = false
            let streamSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = streamSession.dataTask(with: req)
            continuation.onTermination = { _ in
                task.cancel()
                streamSession.invalidateAndCancel()
            }
            task.resume()
            streamSession.finishTasksAndInvalidate()
        }
    }

    /// Immediately preempts any in-flight Metal GPU TTS synthesis on the local MLX server during barge-in.
    public func cancelActiveSpeech() {
        let url = baseURL.appendingPathComponent("v1/audio/speech/cancel")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.0
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    public func synthesizeSpeech(
        text: String,
        voice: String = "Vivian",
        speed: Double = 1.05
    ) async throws -> Data {
        let url = baseURL.appendingPathComponent("v1/audio/speech")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 18

        struct TTSPayload: Encodable {
            let input: String
            let voice: String
            let speed: Double
            let response_format: String
        }
        req.httpBody = try JSONEncoder().encode(
            TTSPayload(input: text, voice: voice, speed: speed, response_format: "wav")
        )
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw FastBrainError.httpStatus(http.statusCode, String(detail.prefix(160)))
        }
        guard data.count > 44 else {
            throw FastBrainError.emptyResponse
        }
        return data
    }
}

private final class PCMStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var statusCode: Int = 200
    private var errorBody = Data()

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            statusCode = http.statusCode
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let code = statusCode
        let cont = continuation
        if !(200...299).contains(code) {
            errorBody.append(data)
            lock.unlock()
            return
        }
        lock.unlock()
        if !data.isEmpty {
            cont?.yield(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let code = statusCode
        let errBytes = errorBody
        lock.unlock()

        guard let cont else { return }
        if let error {
            cont.finish(throwing: error)
        } else if !(200...299).contains(code) {
            let detail = String(data: errBytes, encoding: .utf8) ?? ""
            cont.finish(throwing: FastBrainError.httpStatus(code, String(detail.prefix(160))))
        } else {
            cont.finish()
        }
    }
}
