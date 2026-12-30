import Foundation

/// Canonical well-known web destinations resolved deterministically when no matching local `.app` is installed.
/// Prevents trivial commands like "打开 GitHub" from failing `DynamicAppResolver.openTarget` and bouncing to DSH.
public enum WellKnownWebDestinations {
    public struct Match: Sendable, Equatable {
        public let url: String
        public let displayName: String

        public init(url: String, displayName: String) {
            self.url = url
            self.displayName = displayName
        }
    }

    /// Canonical high-frequency web brand hints injected into Apple on-device ASR `contextualStrings`
    /// so English website names like "GitHub" are not drowned out by local apps or screen text (e.g. "Gemini").
    public static let asrContextualHints: [String] = [
        "GitHub", "Google", "YouTube", "Bilibili", "B站", "ChatGPT", "Claude", "DeepSeek",
        "Gemini", "Notion", "Linear", "Figma", "Vercel", "Cloudflare", "Stack Overflow",
        "Hacker News", "Reddit", "Gmail", "Hugging Face", "Wikipedia", "arXiv", "V2EX",
        "Twitter", "知乎", "小红书", "掘金", "豆瓣"
    ]

    private static let table: [(keys: [String], url: String, label: String)] = [
        (["github", "git hub"], "https://github.com", "GitHub"),
        (["google", "谷歌"], "https://www.google.com", "Google"),
        (["youtube", "you tube", "油管"], "https://www.youtube.com", "YouTube"),
        (["bilibili", "b站", "哔哩哔哩", "bili"], "https://www.bilibili.com", "Bilibili"),
        (["zhihu", "知乎"], "https://www.zhihu.com", "知乎"),
        (["baidu", "百度"], "https://www.baidu.com", "百度"),
        (["chatgpt", "chat gpt", "openai"], "https://chatgpt.com", "ChatGPT"),
        (["claude"], "https://claude.ai", "Claude"),
        (["deepseek", "deep seek", "深度求索"], "https://chat.deepseek.com", "DeepSeek"),
        (["gemini"], "https://gemini.google.com", "Gemini"),
        (["twitter", "x", "推特"], "https://x.com", "X"),
        (["gmail", "谷歌邮箱"], "https://mail.google.com", "Gmail"),
        (["notion"], "https://www.notion.so", "Notion"),
        (["linear"], "https://linear.app", "Linear"),
        (["figma"], "https://www.figma.com", "Figma"),
        (["vercel"], "https://vercel.com", "Vercel"),
        (["cloudflare"], "https://dash.cloudflare.com", "Cloudflare"),
        (["stackoverflow", "stack overflow"], "https://stackoverflow.com", "Stack Overflow"),
        (["hackernews", "hacker news", "hn"], "https://news.ycombinator.com", "Hacker News"),
        (["reddit"], "https://www.reddit.com", "Reddit"),
        (["huggingface", "hugging face", "抱抱脸"], "https://huggingface.co", "Hugging Face"),
        (["xiaohongshu", "小红书"], "https://www.xiaohongshu.com", "小红书"),
        (["weibo", "微博"], "https://weibo.com", "微博"),
        (["juejin", "掘金"], "https://juejin.cn", "掘金"),
        (["v2ex"], "https://www.v2ex.com", "V2EX"),
        (["douban", "豆瓣"], "https://www.douban.com", "豆瓣"),
        (["taobao", "淘宝"], "https://www.taobao.com", "淘宝"),
        (["jd", "京东"], "https://www.jd.com", "京东"),
        (["wikipedia", "维基百科", "维基"], "https://zh.wikipedia.org", "Wikipedia"),
        (["arxiv"], "https://arxiv.org", "arXiv")
    ]

    private static let phoneticCandidates: [PhoneticTargetMatcher.Candidate] = table.enumerated().map { idx, entry in
        PhoneticTargetMatcher.Candidate(
            id: String(idx),
            keys: entry.keys + [entry.label]
        )
    }

    public static func resolve(_ rawQuery: String) -> Match? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Direct explicit URL or domain with path (e.g. "github.com/pony/VoiceDesk")
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            let host = URL(string: trimmed)?.host ?? trimmed
            return Match(url: trimmed, displayName: host)
        }
        if looksLikeDomain(trimmed) {
            return Match(url: "https://" + trimmed, displayName: trimmed)
        }

        // Normalize spaces/punctuation and strip trailing "官网/网站/网页/页面/主页/首页".
        var normalized = lower
        for suffix in [
            "的官网", "的网站", "的网页", "的页面", "的主页", "的首页",
            "官网", "网站", "网页", "页面", "主页", "首页",
            "website", "site", "web", "homepage"
        ] {
            if normalized.hasSuffix(suffix), normalized.count > suffix.count {
                normalized = String(normalized.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let compact = normalized.filter { !$0.isWhitespace && !$0.isPunctuation }

        for entry in table {
            if entry.keys.contains(normalized) || entry.keys.contains(compact) {
                return Match(url: entry.url, displayName: entry.label)
            }
        }

        // General bilingual phonetic resolution (Mandarin Pinyin + English phoneme skeleton)
        // handles ASR transliteration drift across ALL destinations (GitHub, Claude, Figma, Vercel, Linear, etc.)
        // with strict uniqueness and margin guards so unrelated targets never collide.
        if let phonetic = PhoneticTargetMatcher.bestUniqueMatch(
            query: normalized,
            candidates: phoneticCandidates,
            minSimilarity: 0.78,
            minMargin: 0.12
        ), let idx = Int(phonetic.id), table.indices.contains(idx) {
            let entry = table[idx]
            return Match(url: entry.url, displayName: entry.label)
        }
        return nil
    }

    private static func looksLikeDomain(_ s: String) -> Bool {
        guard !s.contains(" "), s.contains(".") else { return false }
        let hostPart = s.split(separator: "/").first.map(String.init) ?? s
        let labels = hostPart.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.count <= 10 else { return false }
        return tld.allSatisfy { $0.isASCII && $0.isLetter }
            && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }
    }
}

/// Tier-0 deterministic local action routing result.
/// High-confidence single-step and System-1 OS commands execute locally in 10–40 ms with ZERO cloud calls,
/// and fail-fast escalate to DSH on ambiguity, missing targets, or high-risk labels.
public enum VoiceActionRoute: Sendable, Equatable {
    case openWeb(url: String, displayName: String)
    case openTarget(query: String)
    case clearAnnotation
    case pauseListening
    case local(LocalOSAction)
    case needsBrain
}

public enum VoiceActionRouter {
    private static let leadingFillers: [String] = [
        "请帮我", "你帮我", "帮我", "请给我", "你给我", "给我", "麻烦帮我", "麻烦", "能不能帮我", "能不能",
        "可以帮我", "可以", "我想", "我要", "请你", "请", "你", "现在", "马上", "赶紧", "快", "去",
        "先", "暂时",
        "please ", "can you ", "could you "
    ]

    private static let trailingFillers: [String] = [
        "一下", "下", "吧", "啊", "呀", "呢", "谢谢", "好了", "please"
    ]

    private static let openPrefixes: [String] = [
        "打开", "启动", "切到", "切换到", "回到", "跳转到", "跳到", "访问", "进入",
        "open ", "launch ", "switch to ", "go to "
    ]

    private static let clearAnnotationPhrases: Set<String> = [
        "清除标注", "取消标注", "去掉标注", "清除高亮", "取消高亮", "去掉高亮",
        "隐藏标注", "别标了", "关闭标注", "clear annotation", "clear highlight"
    ]

    private static let pauseListeningPhrases: Set<String> = [
        "暂停", "暂停监听", "停止监听", "关闭监听", "结束监听", "取消监听",
        "别监听", "别监听了", "不要监听", "不要监听了", "不用监听", "不用监听了", "别再监听", "别再监听了",
        "暂停聆听", "停止聆听", "关闭聆听", "结束聆听",
        "别听", "别听了", "不要听", "不要听了", "不用听", "不用听了", "别再听", "别再听了", "不要再听", "不要再听了",
        "暂停收音", "停止收音", "关闭收音", "别收音了", "不要收音了",
        "暂停录音", "停止录音", "关闭录音", "结束录音",
        "暂停语音", "停止语音", "关闭语音", "结束语音",
        "暂停语音监听", "停止语音监听", "关闭语音监听", "结束语音监听",
        "关闭麦克风", "关掉麦克风", "暂停麦克风", "停止麦克风", "停用麦克风", "静音麦克风", "麦克风静音",
        "关闭麦", "关掉麦", "关麦", "闭麦", "静音",
        "休眠", "进入休眠",
        "pause listening", "stop listening", "mute mic", "mute microphone", "pause mic", "stop mic"
    ]

    /// Any compound / multi-step / deep-inspection cue immediately disqualifies Tier-0 routing
    /// so complex instructions ("打开 GitHub 帮我查一下最近报错") always go to the brain/DSH.
    private static let compoundOrInspectionCues: [String] = [
        "然后", "并且", "顺便", "再", "并", "接着", "同时",
        "看看", "看下", "看一下", "查一下", "查下", "查看", "检查", "搜一下", "搜下", "搜索",
        "找一下", "找下", "寻找", "输入", "填", "写", "修改", "删除",
        "发送", "提交", "运行", "执行", "报错", "错误", "日志", "状态", "代码", "文件", "里面",
        "里的", "上的", "中的", "有没有", "怎么", "为什么", "什么", "多少", "哪个", "哪些",
        "actions", "issue", "issues", "pull request", "pr", "commit", "repo", "总结", "翻译", "解释",
        " and ", " then ", " check ", " search ", " find ", " look ", " show me "
    ]

    /// Routes an utterance to Tier 0 if and only if it is an unambiguous System-1 local OS command.
    /// Provide `canResolveLocalApp` to let installed macOS apps win (or validate unknown app names before hijacking).
    public static func route(
        utterance: String,
        canResolveLocalApp: (String) -> Bool
    ) -> VoiceActionRoute {
        let cleaned = stripOuterNoise(utterance)
        guard !cleaned.isEmpty, cleaned.count <= 48 else { return .needsBrain }

        let lower = cleaned.lowercased()
        if clearAnnotationPhrases.contains(lower) {
            return .clearAnnotation
        }
        if isPauseListeningCommand(lower) {
            return .pauseListening
        }

        // 1. Chained "打开网易云音乐之后播放音乐" / "打开 Spotify 放歌" (handled BEFORE compound filter!).
        if let openAndPlayTarget = matchOpenAndPlay(cleaned: cleaned, canResolveLocalApp: canResolveLocalApp) {
            return .local(.openAndPlay(target: openAndPlayTarget))
        }

        // 2. Direct Web Search ("Google 搜一下 Swift 6", "GitHub 搜 VoiceDesk", "百度搜 xxx").
        if let (engine, query) = matchDirectWebSearch(cleaned: cleaned) {
            return .local(.webSearch(engine: engine, query: query))
        }

        // 3. Visible-element annotate ("设置按钮在哪，指给我看", "指一下 Actions").
        if let annotateTarget = matchAnnotateElement(cleaned: cleaned) {
            return .local(.annotateVisibleElement(query: annotateTarget))
        }

        // 4. Deterministic zero-argument System-1 commands (Media / Volume / Brightness / Window Layout / Browser Nav / Scroll).
        if let directLocal = matchDirectSystem1Command(lower: lower) {
            return .local(directLocal)
        }

        // Never intercept compound or multi-step questions from remaining generic open/click rules,
        // while tolerating a single ASR breath comma immediately after an open verb (e.g. "打开，GitHub").
        if cleaned.contains("？") || cleaned.contains("?") {
            return .needsBrain
        }
        let normalizedForOpen = normalizeVerbPauseComma(cleaned)
        if normalizedForOpen.contains("，") || normalizedForOpen.contains(",") {
            return .needsBrain
        }
        let effectiveCleaned = normalizedForOpen
        let effectiveLower = effectiveCleaned.lowercased()

        // 5. Visible-element AX click ("点开 WeSnap 那个项目", "点一下 Actions", "点击设置", "点开 Issues").
        if let clickTarget = matchVisibleClickTarget(cleaned: effectiveCleaned) {
            return .local(.clickVisibleElement(query: clickTarget))
        }

        // 6. Local folder / workspace directory reveal ("打开下载目录", "打开 VoiceDesk 文件夹").
        if let folderQuery = matchOpenFolder(cleaned: effectiveCleaned) {
            return .local(.openFolder(query: folderQuery))
        }

        // 7. Screen-visible repo/project click via "打开 WeSnap 这个仓库/项目" (only when free of inspection/error cues!).
        if let projectClick = matchOpenVisibleProjectOrRepo(cleaned: effectiveCleaned) {
            return .local(.clickVisibleElement(query: projectClick))
        }

        for cue in compoundOrInspectionCues where effectiveLower.contains(cue) {
            return .needsBrain
        }

        guard let target = extractOpenTarget(from: effectiveCleaned) else {
            return .needsBrain
        }

        // Reject overly vague targets like "这个", "那个", "它", "页面", "窗口".
        let vagueTargets: Set<String> = [
            "它", "这个", "那个", "这里", "那里", "页面", "网页", "窗口", "应用", "软件", "文件", "东西", "it", "this", "that"
        ]
        if vagueTargets.contains(target.lowercased()) {
            return .needsBrain
        }

        // 8. Prefer installed / running local macOS app or generic default browser ("浏览器").
        if canResolveLocalApp(target) {
            return .openTarget(query: target)
        }

        // 9. Otherwise match canonical web destinations or explicit domains (e.g. "GitHub" -> https://github.com).
        if let web = WellKnownWebDestinations.resolve(target) {
            return .openWeb(url: web.url, displayName: web.displayName)
        }

        // Unknown target -> escalate to brain/DSH instead of guessing.
        return .needsBrain
    }

    // MARK: - System-1 Pattern Matchers

    private static func matchOpenAndPlay(cleaned: String, canResolveLocalApp: (String) -> Bool) -> String? {
        let lower = cleaned.lowercased()
        let playTails = [
            "之后播放音乐", "以后播放音乐", "然后播放音乐", "并播放音乐", "并且播放音乐", "再播放音乐", "播放音乐",
            "之后放音乐", "然后放音乐", "并放音乐", "放音乐",
            "之后放歌", "然后放歌", "并放歌", "放歌", "听歌",
            "之后开始播放", "然后开始播放", "开始播放",
            "之后播放", "以后播放", "然后播放", "并播放", "再播放", "播放"
        ]
        guard let matchedTail = playTails.first(where: { lower.hasSuffix($0) && cleaned.count > $0.count }) else {
            return nil
        }
        let prefixPart = String(cleaned.dropLast(matchedTail.count))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard let rawApp = extractOpenTarget(from: prefixPart) else { return nil }
        let appLower = rawApp.lowercased()
        let knownMusicHints = ["网易云", "音乐", "qq音乐", "qq 音乐", "酷狗", "酷我", "汽水音乐", "spotify", "music", "apple music", "podcast"]
        if canResolveLocalApp(rawApp) || knownMusicHints.contains(where: { appLower.contains($0) }) {
            return rawApp
        }
        return nil
    }

    private static func matchDirectWebSearch(cleaned: String) -> (WebSearchEngine, String)? {
        let patterns: [(prefixes: [String], engine: WebSearchEngine)] = [
            (["在google搜", "用google搜", "google搜", "在google 搜", "用google 搜", "google 搜", "谷歌搜", "谷歌 搜", "用谷歌搜", "在谷歌搜"], .google),
            (["在github搜", "用github搜", "github搜", "在github 搜", "用github 搜", "github 搜"], .github),
            (["在百度搜", "用百度搜", "百度搜", "百度 搜"], .baidu),
            (["在b站搜", "用b站搜", "b站搜", "b站 搜", "哔哩哔哩搜", "bilibili搜", "bilibili 搜"], .bilibili),
            (["在知乎搜", "用知乎搜", "知乎搜", "知乎 搜"], .zhihu),
            (["在youtube搜", "用youtube搜", "youtube搜", "youtube 搜", "油管搜", "油管 搜"], .youtube)
        ]
        let lower = cleaned.lowercased()
        for entry in patterns {
            for pre in entry.prefixes {
                if lower.hasPrefix(pre) && cleaned.count > pre.count {
                    var rest = String(cleaned.dropFirst(pre.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    for filler in ["索一下", "索下", "索", "一下", "下"] {
                        if rest.hasPrefix(filler) && rest.count > filler.count {
                            rest = String(rest.dropFirst(filler.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                            break
                        }
                    }
                    let restLower = rest.lowercased()
                    if restLower.contains("总结") || restLower.contains("然后") || restLower.contains("并且") {
                        return nil
                    }
                    if !rest.isEmpty && rest.count <= 36 {
                        return (entry.engine, rest)
                    }
                }
            }
        }
        return nil
    }

    private static func matchAnnotateElement(cleaned: String) -> String? {
        let lower = cleaned.lowercased()
        for pre in ["指一下", "指给我看", "标一下", "标出", "高亮一下", "高亮"] {
            if lower.hasPrefix(pre) && cleaned.count > pre.count {
                let target = String(cleaned.dropFirst(pre.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !target.isEmpty && target.count <= 24 { return target }
            }
        }
        for marker in ["在哪，指给我看", "在哪里，指给我看", "在哪指给我看", "在哪里指给我看", "在哪儿指给我看", "在哪儿，指给我看"] {
            if cleaned.hasSuffix(marker) && cleaned.count > marker.count {
                let target = String(cleaned.dropLast(marker.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !target.isEmpty && target.count <= 24 { return target }
            }
        }
        return nil
    }

    private static func matchDirectSystem1Command(lower: String) -> LocalOSAction? {
        // Media playback (note: standalone "暂停" / "静音" stay bound to `pauseListening` above!)
        let playPause: Set<String> = [
            "播放", "播放音乐", "开始播放", "继续播放", "放歌", "放音乐", "听歌",
            "暂停播放", "暂停音乐", "停止播放", "停歌", "别放歌了", "关掉音乐",
            "play", "play music", "pause music", "resume music"
        ]
        if playPause.contains(lower) { return .media(.playPause) }
        let nextTrack: Set<String> = ["下一首", "下一曲", "切歌", "换一首", "换首歌", "next track", "next song"]
        if nextTrack.contains(lower) { return .media(.nextTrack) }
        let prevTrack: Set<String> = ["上一首", "上一曲", "前一首", "previous track", "previous song"]
        if prevTrack.contains(lower) { return .media(.previousTrack) }

        // System hardware controls
        let volUp: Set<String> = ["调大音量", "调高音量", "音量调大", "音量调高", "音量大一点", "声音大一点", "大声一点", "大声点", "volume up"]
        if volUp.contains(lower) { return .system(.volumeUp) }
        let volDown: Set<String> = ["调小音量", "调低音量", "音量调小", "音量调低", "音量小一点", "声音小一点", "小声一点", "小声点", "volume down"]
        if volDown.contains(lower) { return .system(.volumeDown) }
        let muteToggle: Set<String> = ["系统静音", "电脑静音", "静音系统", "关闭声音", "取消静音", "取消系统静音", "mute system"]
        if muteToggle.contains(lower) { return .system(.muteToggle) }
        let brightUp: Set<String> = ["调亮屏幕", "屏幕亮一点", "亮度调高", "调高亮度", "亮一点", "brightness up"]
        if brightUp.contains(lower) { return .system(.brightnessUp) }
        let brightDown: Set<String> = ["调暗屏幕", "屏幕暗一点", "亮度调低", "调低亮度", "暗一点", "brightness down"]
        if brightDown.contains(lower) { return .system(.brightnessDown) }
        let screenshot: Set<String> = ["截屏", "截图", "截个图", "截个屏", "区域截图", "screenshot"]
        if screenshot.contains(lower) { return .system(.screenshotInteractive) }
        let lockScreen: Set<String> = ["锁屏", "锁定屏幕", "锁住电脑", "lock screen"]
        if lockScreen.contains(lower) { return .system(.lockScreen) }

        // Window layout
        let leftHalf: Set<String> = ["左半屏", "放左半屏", "窗口放左边", "放左边", "靠左", "left half"]
        if leftHalf.contains(lower) { return .windowLayout(.leftHalf) }
        let rightHalf: Set<String> = ["右半屏", "放右半屏", "窗口放右边", "放右边", "靠右", "right half"]
        if rightHalf.contains(lower) { return .windowLayout(.rightHalf) }
        let maximize: Set<String> = ["最大化", "窗口最大化", "铺满屏幕", "窗口铺满", "maximize"]
        if maximize.contains(lower) { return .windowLayout(.maximize) }
        let center: Set<String> = ["居中", "窗口居中", "放到中间", "center window"]
        if center.contains(lower) { return .windowLayout(.center) }
        let minimize: Set<String> = ["最小化", "最小化窗口", "最小化这个窗口", "minimize"]
        if minimize.contains(lower) { return .windowLayout(.minimize) }
        let hideApp: Set<String> = ["隐藏当前应用", "隐藏这个应用", "隐藏窗口", "hide app"]
        if hideApp.contains(lower) { return .windowLayout(.hideApp) }
        let prevApp: Set<String> = ["回到上一个应用", "切回上一个应用", "上一个应用", "切回刚才的应用", "previous app"]
        if prevApp.contains(lower) { return .windowLayout(.switchPreviousApp) }

        // Browser navigation
        let refresh: Set<String> = ["刷新", "刷新页面", "刷新当前页面", "重新加载", "refresh", "reload"]
        if refresh.contains(lower) { return .browserNav(.refresh) }
        let back: Set<String> = ["后退", "返回上一页", "上一页", "退回上一页", "go back"]
        if back.contains(lower) { return .browserNav(.back) }
        let forward: Set<String> = ["前进", "下一页", "go forward"]
        if forward.contains(lower) { return .browserNav(.forward) }
        let newTab: Set<String> = ["新建标签页", "开新标签", "开个新标签", "新标签页", "new tab"]
        if newTab.contains(lower) { return .browserNav(.newTab) }
        let closeTab: Set<String> = ["关闭标签页", "关掉标签页", "关掉这个标签页", "关掉当前标签页", "关闭当前标签页", "close tab"]
        if closeTab.contains(lower) { return .browserNav(.closeTab) }
        let zoomIn: Set<String> = ["放大页面", "页面放大", "字体大一点", "zoom in"]
        if zoomIn.contains(lower) { return .browserNav(.zoomIn) }
        let zoomOut: Set<String> = ["缩小页面", "页面缩小", "字体小一点", "zoom out"]
        if zoomOut.contains(lower) { return .browserNav(.zoomOut) }

        // Scrolling
        let scrollDown: Set<String> = ["往下滚", "向下滚", "往下滚动", "向下滚动", "往下翻", "向下翻", "往下拉", "滚下去", "往下滚一点", "向下滚一点", "scroll down"]
        if scrollDown.contains(lower) { return .scroll(.down) }
        let scrollUp: Set<String> = ["往上滚", "向上滚", "往上滚动", "向上滚动", "往上翻", "向上翻", "往上拉", "往上滚一点", "向上滚一点", "scroll up"]
        if scrollUp.contains(lower) { return .scroll(.up) }
        let scrollTop: Set<String> = ["回到顶部", "滚到顶部", "拉到顶部", "最上面", "scroll to top"]
        if scrollTop.contains(lower) { return .scroll(.top) }
        let scrollBottom: Set<String> = ["滚到底部", "拉到底部", "拉到底", "最下面", "scroll to bottom"]
        if scrollBottom.contains(lower) { return .scroll(.bottom) }

        return nil
    }

    private static func matchVisibleClickTarget(cleaned: String) -> String? {
        let lower = cleaned.lowercased()
        let blockingCues = ["然后", "并且", "顺便", "看看", "查一下", "查下", "总结", "报错", "日志", "修改", "写"]
        if blockingCues.contains(where: { lower.contains($0) }) { return nil }

        let clickPrefixes = ["点开", "点进", "点击", "点一下", "按下", "按一下", "点", "click ", "press "]
        for pre in clickPrefixes {
            if lower.hasPrefix(pre) && cleaned.count > pre.count {
                let target = String(cleaned.dropFirst(pre.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                guard !target.isEmpty, target.count <= 28 else { return nil }
                let vague: Set<String> = ["它", "这个", "那个", "这里", "那里", "这", "那", "it", "this", "that"]
                if vague.contains(target.lowercased()) { return nil }
                return target
            }
        }
        return nil
    }

    private static func matchOpenFolder(cleaned: String) -> String? {
        guard let target = extractOpenTarget(from: cleaned) else { return nil }
        let lower = target.lowercased()
        if ["下载", "downloads", "桌面", "desktop", "文稿", "文档", "documents", "主目录"].contains(lower) {
            return target
        }
        for suf in ["文件夹", "目录", "folder", "directory"] {
            if lower.hasSuffix(suf) && target.count > suf.count {
                let name = String(target.dropLast(suf.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !name.isEmpty { return name }
            }
        }
        return nil
    }

    /// Matches "打开 WeSnap 这个仓库" / "打开 VoiceDesk 那个项目" -> tries fast local AX click on visible screen first,
    /// and if not visible on screen, fail-fast escalates to DSH!
    private static func matchOpenVisibleProjectOrRepo(cleaned: String) -> String? {
        let lower = cleaned.lowercased()
        let blockingCues = ["然后", "并且", "顺便", "看看", "查一下", "查下", "总结", "报错", "日志", "修改", "写", "为什么"]
        if blockingCues.contains(where: { lower.contains($0) }) { return nil }
        guard let target = extractOpenTarget(from: cleaned) else { return nil }
        let suffixes = ["那个仓库", "这个仓库", "仓库", "那个项目", "这个项目", "项目", "那个标签页", "这个标签页", "标签页"]
        for suf in suffixes {
            if target.hasSuffix(suf) && target.count > suf.count {
                let name = String(target.dropLast(suf.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                let vague: Set<String> = ["它", "这", "那", "这个", "那个", "当前", "我的"]
                if !name.isEmpty && !vague.contains(name) {
                    return name
                }
            }
        }
        return nil
    }

    private static func stripOuterNoise(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        var changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            for prefix in leadingFillers {
                if lower.hasPrefix(prefix) && s.count > prefix.count {
                    s = String(s.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                    changed = true
                    break
                }
            }
        }
        changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            for suffix in trailingFillers {
                if lower.hasSuffix(suffix) && s.count > suffix.count {
                    s = String(s.dropLast(suffix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                    changed = true
                    break
                }
            }
        }
        return s
    }

    /// Collapses a single ASR breath comma right after an open verb ("打开，GitHub" / "打开一下，GitHub" -> "打开 GitHub"),
    /// while leaving commas after the target ("打开 GitHub，查一下状态") untouched so compound guards still reject them.
    private static func normalizeVerbPauseComma(_ cleaned: String) -> String {
        guard cleaned.contains("，") || cleaned.contains(",") else { return cleaned }
        let lower = cleaned.lowercased()
        for prefix in openPrefixes {
            guard lower.hasPrefix(prefix), cleaned.count > prefix.count else { continue }
            var rest = String(cleaned.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.hasPrefix("一下") {
                rest = String(rest.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if rest.hasPrefix("，") || rest.hasPrefix(",") {
                let tail = String(rest.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty, !tail.contains("，"), !tail.contains(",") {
                    return "\(String(cleaned.prefix(prefix.count))) \(tail)"
                }
            }
        }
        return cleaned
    }

    private static func extractOpenTarget(from cleaned: String) -> String? {
        let lower = cleaned.lowercased()
        for prefix in openPrefixes {
            if lower.hasPrefix(prefix) {
                var target = String(cleaned.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                // Strip internal polite filler right after verb ("打开一下 GitHub" / "打开一个 GitHub" -> "GitHub"),
                // without ever chopping real words starting with "下" like "下载目录".
                for mid in ["一下", "一个", "个", "我的", "默认", "the ", "my "] {
                    if target.lowercased().hasPrefix(mid) && target.count > mid.count {
                        let candidate = String(target.dropFirst(mid.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        // Keep "默认浏览器" / "我的浏览器" intact when target is generic browser.
                        if candidate == "浏览器" && (mid == "我的" || mid == "默认") {
                            break
                        }
                        target = candidate
                    }
                }
                return target.isEmpty ? nil : target
            }
        }
        // Support natural Chinese ba-construction: "把 GitHub 打开" / "将飞书打开".
        for ba in ["把", "将"] where cleaned.hasPrefix(ba) {
            let body = String(cleaned.dropFirst(ba.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            for tail in ["打开", "启动"] where body.hasSuffix(tail) && body.count > tail.count {
                let candidate = String(body.dropLast(tail.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !candidate.isEmpty {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func isPauseListeningCommand(_ lowerCleaned: String) -> Bool {
        if pauseListeningPhrases.contains(lowerCleaned) {
            return true
        }
        // Normalize brief internal fillers like "暂停一下监听" -> "暂停监听" or "关闭一下麦克风" -> "关闭麦克风".
        let normalized = lowerCleaned
            .replacingOccurrences(of: "一下", with: "")
            .replacingOccurrences(of: " ", with: "")
        if pauseListeningPhrases.contains(normalized) {
            return true
        }
        return false
    }
}

/// Enforces strict separation between the visual/execution surface and the spoken voice channel.
/// Coding agents write for eyes; VoiceDesk speaks concisely for ears.
public enum VoiceChannelKind: Sendable, Equatable {
    case tier0Action
    case fastBrain
    case dshResult
}

public enum VoiceBudgetPolicy {
    private static let verboseReadoutCues: [String] = [
        "详细说", "详细读", "详细讲", "展开说", "展开讲", "具体说说", "具体讲讲",
        "完整读", "全部读", "念出来", "读给我听", "念给我听", "多说点",
        "read it all", "read aloud", "in detail", "explain fully"
    ]

    public static func isVerboseReadoutRequested(in userText: String) -> Bool {
        let lower = userText.lowercased()
        return verboseReadoutCues.contains { lower.contains($0) }
    }

    public static func maxSpokenCharacters(for channel: VoiceChannelKind, userText: String) -> Int {
        let verbose = isVerboseReadoutRequested(in: userText)
        switch channel {
        case .tier0Action:
            return 0
        case .fastBrain:
            return verbose ? 180 : 72
        case .dshResult:
            return verbose ? 200 : 65
        }
    }
}

/// Distills verbose Markdown / DSH coding-agent output into a crisp 1–2 sentence voice conclusion
/// so background agent logs NEVER turn into multi-minute monologues on the speakers.
public enum VoiceResponseDistiller {
    public static let detailOnScreenCue = "，详情请看屏幕。"

    public static func distillForSpeech(
        _ rawMarkdown: String,
        maxChars: Int = 65
    ) -> String {
        guard maxChars > 0 else { return "" }
        let noCode = AssistantSubtitleFormatter.stripCodeBlocks(from: rawMarkdown, placeholder: "")
        // Drop markdown table divider/data lines and empty lines so tables never pollute voice output.
        let lines = noCode
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                guard !line.isEmpty else { return false }
                if line.hasPrefix("|") && line.hasSuffix("|") { return false }
                if line.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "|" || $0 == ":" || $0 == " " }) { return false }
                return true
            }

        var sentences: [String] = []
        for line in lines {
            let cleaned = AssistantSubtitleFormatter.cleanForSpeech(line)
            guard !cleaned.isEmpty else { continue }
            for part in splitSentences(cleaned) {
                let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !p.isEmpty {
                    sentences.append(p)
                }
            }
        }
        guard !sentences.isEmpty else { return "" }

        var chosen = ""
        var truncated = false

        for (idx, sentence) in sentences.enumerated() {
            if chosen.isEmpty {
                if sentence.count <= maxChars {
                    chosen = sentence
                } else {
                    chosen = clipCleanly(sentence, maxChars: maxChars)
                    truncated = true
                    break
                }
            } else {
                let candidate = chosen + sentence
                if candidate.count <= maxChars {
                    chosen = candidate
                } else {
                    truncated = true
                    break
                }
            }
            if idx + 1 < sentences.count && chosen.count >= max(24, maxChars - 14) {
                truncated = true
                break
            }
        }

        if truncated {
            let trimmedTail = chosen.trimmingCharacters(in: CharacterSet(charactersIn: "，。！？；:,.!? "))
            if !trimmedTail.isEmpty && !trimmedTail.hasSuffix("请看屏幕") {
                return trimmedTail + detailOnScreenCue
            }
        }
        return chosen
    }

    private static func splitSentences(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(text)
        for i in 0..<chars.count {
            let ch = chars[i]
            current.append(ch)
            let isBoundary: Bool
            switch ch {
            case "。", "！", "？", "；":
                isBoundary = true
            case ".", "!", "?", ";":
                isBoundary = (i + 1 >= chars.count) || chars[i + 1].isWhitespace
            default:
                isBoundary = false
            }
            if isBoundary {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            }
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { result.append(remainder) }
        return result
    }

    private static func clipCleanly(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let prefix = String(text.prefix(maxChars))
        // Prefer cutting at a natural Chinese/English pause punctuation if it preserves >= 55% of the budget.
        let minKeep = max(12, Int(Double(maxChars) * 0.55))
        let pauseChars: Set<Character> = ["，", "、", "：", ",", ";", " "]
        let chars = Array(prefix)
        for idx in stride(from: chars.count - 1, through: minKeep, by: -1) {
            if pauseChars.contains(chars[idx]) {
                return String(chars[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
