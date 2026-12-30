import Foundation

/// Unified macOS System-1 local action primitives executable in 10–40 ms with ZERO cloud calls.
/// Callable by both Tier-0 deterministic routing and Tier-1 local MLX 4B FastBrain,
/// with automatic fail-fast escalation to Tier-2 DSH on ambiguity, missing targets, or high-risk labels.
public enum MediaCommand: String, Sendable, Codable, Equatable {
    case playPause = "play_pause"
    case nextTrack = "next_track"
    case previousTrack = "previous_track"

    public var displayLabel: String {
        switch self {
        case .playPause: return "播放 / 暂停"
        case .nextTrack: return "下一首"
        case .previousTrack: return "上一首"
        }
    }
}

public enum SystemHardwareCommand: String, Sendable, Codable, Equatable {
    case volumeUp = "volume_up"
    case volumeDown = "volume_down"
    case muteToggle = "mute_toggle"
    case brightnessUp = "brightness_up"
    case brightnessDown = "brightness_down"
    case screenshotInteractive = "screenshot"
    case lockScreen = "lock_screen"

    public var displayLabel: String {
        switch self {
        case .volumeUp: return "调高音量"
        case .volumeDown: return "调低音量"
        case .muteToggle: return "切换静音"
        case .brightnessUp: return "调高亮度"
        case .brightnessDown: return "调低亮度"
        case .screenshotInteractive: return "区域截图"
        case .lockScreen: return "锁定屏幕"
        }
    }
}

public enum WindowLayoutCommand: String, Sendable, Codable, Equatable {
    case leftHalf = "left_half"
    case rightHalf = "right_half"
    case maximize = "maximize"
    case center = "center"
    case minimize = "minimize"
    case hideApp = "hide_app"
    case switchPreviousApp = "previous_app"

    public var displayLabel: String {
        switch self {
        case .leftHalf: return "左半屏"
        case .rightHalf: return "右半屏"
        case .maximize: return "窗口最大化"
        case .center: return "窗口居中"
        case .minimize: return "最小化窗口"
        case .hideApp: return "隐藏当前应用"
        case .switchPreviousApp: return "切回上一个应用"
        }
    }
}

public enum BrowserNavCommand: String, Sendable, Codable, Equatable {
    case refresh = "refresh"
    case back = "back"
    case forward = "forward"
    case newTab = "new_tab"
    case closeTab = "close_tab"
    case zoomIn = "zoom_in"
    case zoomOut = "zoom_out"

    public var displayLabel: String {
        switch self {
        case .refresh: return "刷新页面"
        case .back: return "后退"
        case .forward: return "前进"
        case .newTab: return "新建标签页"
        case .closeTab: return "关闭标签页"
        case .zoomIn: return "放大页面"
        case .zoomOut: return "缩小页面"
        }
    }
}

public enum LocalScrollDirection: String, Sendable, Codable, Equatable {
    case down
    case up
    case top
    case bottom

    public var displayLabel: String {
        switch self {
        case .down: return "向下滚动"
        case .up: return "向上滚动"
        case .top: return "回到顶部"
        case .bottom: return "滚到底部"
        }
    }
}

public enum WebSearchEngine: String, Sendable, Codable, Equatable {
    case google
    case github
    case baidu
    case bilibili
    case zhihu
    case youtube

    public var displayName: String {
        switch self {
        case .google: return "Google"
        case .github: return "GitHub"
        case .baidu: return "百度"
        case .bilibili: return "B站"
        case .zhihu: return "知乎"
        case .youtube: return "YouTube"
        }
    }

    public func searchURL(for query: String) -> URL? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let raw: String
        switch self {
        case .google: raw = "https://www.google.com/search?q=\(encoded)"
        case .github: raw = "https://github.com/search?q=\(encoded)"
        case .baidu: raw = "https://www.baidu.com/s?wd=\(encoded)"
        case .bilibili: raw = "https://search.bilibili.com/all?keyword=\(encoded)"
        case .zhihu: raw = "https://www.zhihu.com/search?q=\(encoded)"
        case .youtube: raw = "https://www.youtube.com/results?search_query=\(encoded)"
        }
        return URL(string: raw)
    }
}

public enum LocalOSAction: Sendable, Equatable {
    case openTarget(target: String, displayName: String?)
    case openAndPlay(target: String)
    case media(MediaCommand)
    case system(SystemHardwareCommand)
    case windowLayout(WindowLayoutCommand)
    case browserNav(BrowserNavCommand)
    case scroll(LocalScrollDirection)
    case webSearch(engine: WebSearchEngine, query: String)
    case clickVisibleElement(query: String)
    case annotateVisibleElement(query: String)
    case openFolder(query: String)
    case clearAnnotation
}

public enum LocalExecutionOutcome: Sendable, Equatable {
    case succeeded(summary: String, detail: String? = nil)
    case annotated(ScreenAnnotationState, summary: String)
    case escalateToDSH(reason: String)
    case blocked(reason: String)
}

/// Strict safety boundary: local System-1 AX clicking MUST NEVER trigger destructive, send, submit,
/// payment, or authentication-changing UI elements. Those always escalate to DSH + confirmation gates.
public enum LocalClickSafetyGuard {
    private static let highRiskTokens: [String] = [
        "删除", "清空", "移除", "销毁", "彻底删", "注销", "退出登录",
        "发送", "发出", "群发", "提交", "发布", "确认发布", "合并",
        "支付", "付款", "结账", "下单", "购买", "立即购买", "转账", "确认付款",
        "格式化", "重置所有", "卸载",
        "delete", "remove permanently", "destroy", "empty trash",
        "send", "submit", "publish", "merge pull request", "force push",
        "pay now", "checkout", "purchase", "buy now", "transfer", "sign out", "log out"
    ]

    public static func isHighRisk(label: String) -> Bool {
        let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return highRiskTokens.contains { lower.contains($0) }
    }
}

/// Pure, unit-testable candidate scorer for visible AX element matching ("点开 WeSnap 那个项目").
public struct AXVisibleCandidate: Sendable, Equatable {
    public let index: Int
    public let label: String
    public let role: String
    public let url: String?

    public init(index: Int, label: String, role: String, url: String? = nil) {
        self.index = index
        self.label = label
        self.role = role
        self.url = url
    }
}

public enum AXCandidateMatchResult: Sendable, Equatable {
    case unique(AXVisibleCandidate, score: Int)
    case ambiguous([AXVisibleCandidate])
    case notFound
}

public enum AXVisibleCandidateScorer {
    public static func selectBest(query rawQuery: String, from candidates: [AXVisibleCandidate]) -> AXCandidateMatchResult {
        let cleanedQuery = normalizeQuery(rawQuery)
        guard !cleanedQuery.isEmpty else { return .notFound }
        let queryLower = cleanedQuery.lowercased()
        let queryCompact = compact(cleanedQuery)
        guard queryCompact.count >= 2 || (queryCompact.count == 1 && isCJK(queryCompact)) else {
            return .notFound
        }

        var scored: [(candidate: AXVisibleCandidate, score: Int)] = []
        scored.reserveCapacity(candidates.count)

        for cand in candidates {
            let score = matchScore(queryLower: queryLower, queryCompact: queryCompact, candidate: cand)
            if score >= 74 {
                scored.append((cand, score))
            }
        }
        guard !scored.isEmpty else { return .notFound }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            // Prefer explicit links/buttons/tabs over generic static text / rows on ties.
            let lp = rolePriority(lhs.candidate.role)
            let rp = rolePriority(rhs.candidate.role)
            if lp != rp { return lp > rp }
            return lhs.candidate.label.count < rhs.candidate.label.count
        }

        let top = scored[0]
        if scored.count == 1 {
            return .unique(top.candidate, score: top.score)
        }

        // Deduplicate ties ONLY when both candidates point to the exact same non-empty URL
        // (e.g. an AXLink and its inner AXStaticText child on a GitHub repo card).
        // Two distinct buttons with identical labels ("更多") MUST remain ambiguous so we never blind-click!
        let contenders = scored.dropFirst().filter { item in
            guard top.score - item.score < 8 else { return false }
            if let u1 = top.candidate.url, let u2 = item.candidate.url, !u1.isEmpty, u1 == u2 {
                return false
            }
            return true
        }

        if contenders.isEmpty {
            return .unique(top.candidate, score: top.score)
        }
        return .ambiguous([top.candidate] + contenders.prefix(2).map(\.candidate))
    }

    public static func matchScore(queryLower: String, queryCompact: String, candidate: AXVisibleCandidate) -> Int {
        let label = candidate.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return 0 }
        let labelLower = label.lowercased()
        let labelCompact = compact(label)

        var best = 0
        if labelLower == queryLower || (!queryCompact.isEmpty && labelCompact == queryCompact) {
            best = max(best, 100)
        }
        // Token / path segment exact match (e.g. "WeSnap" inside "pony/WeSnap" or "WeSnap Public").
        let tokens = splitTokens(labelLower)
        if tokens.contains(queryLower) || tokens.contains(queryCompact) {
            best = max(best, 92)
        }
        // URL path segment match (e.g. https://github.com/pony/WeSnap matches "wesnap").
        if let urlStr = candidate.url, let url = URL(string: urlStr) {
            let comps = url.pathComponents.map { $0.lowercased() }
            if let last = comps.last, last == queryLower || compact(last) == queryCompact {
                best = max(best, 90)
            } else if comps.contains(where: { $0 == queryLower || compact($0) == queryCompact }) {
                best = max(best, 84)
            }
        }
        if labelLower.hasPrefix(queryLower) || (!queryCompact.isEmpty && labelCompact.hasPrefix(queryCompact)) {
            best = max(best, 85)
        }
        if queryCompact.count >= 2 && (labelLower.contains(queryLower) || labelCompact.contains(queryCompact)) {
            best = max(best, 78)
        }
        // Mild fuzzy match for common ASR 1-char drift on longer English/identifier tokens (e.g. "wesnap" vs "wechat" -> NOT close; "wesnap" vs "wesnab" -> close).
        if best == 0 && queryCompact.count >= 5 && queryCompact.allSatisfy(\.isASCII) {
            for tok in tokens where tok.count >= 5 && tok.allSatisfy(\.isASCII) {
                if editDistanceAtMostOne(queryCompact, compact(tok)) {
                    best = max(best, 76)
                }
            }
        }
        return best
    }

    private static func normalizeQuery(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let stripSuffixes = [
            "那个项目", "这个项目", "项目", "那个仓库", "这个仓库", "仓库",
            "那个链接", "这个链接", "链接", "那个按钮", "这个按钮", "按钮",
            "那个标签页", "这个标签页", "标签页", "页面", "选项", "菜单", "图标"
        ]
        for suf in stripSuffixes {
            if s.hasSuffix(suf) && s.count > suf.count {
                s = String(s.dropLast(suf.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let stripPrefixes = ["右上角", "左上角", "右下角", "左下角", "顶部", "底部", "左边", "右边", "那个", "这个", "一下"]
        for pre in stripPrefixes {
            if s.hasPrefix(pre) && s.count > pre.count {
                let rest = String(s.dropFirst(pre.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                let cleaned = rest.hasPrefix("的") ? String(rest.dropFirst()) : rest
                if !cleaned.isEmpty { s = cleaned }
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func compact(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func isCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func splitTokens(_ s: String) -> [String] {
        let seps = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "/·|—–:()[]{}<>\"'`,;!?，。！？、：；（）【】"))
        return s.components(separatedBy: seps).filter { !$0.isEmpty }
    }

    private static func rolePriority(_ role: String) -> Int {
        switch role {
        case "AXLink": return 5
        case "AXButton", "AXTabButton": return 4
        case "AXMenuItem", "AXRadioButton": return 3
        case "AXRow", "AXCell", "AXOutlineRow": return 2
        default: return 1
        }
    }

    private static func editDistanceAtMostOne(_ a: String, _ b: String) -> Bool {
        let ac = Array(a)
        let bc = Array(b)
        if abs(ac.count - bc.count) > 1 { return false }
        var i = 0
        var j = 0
        var edits = 0
        while i < ac.count && j < bc.count {
            if ac[i] == bc[j] {
                i += 1
                j += 1
            } else {
                edits += 1
                if edits > 1 { return false }
                if ac.count > bc.count {
                    i += 1
                } else if bc.count > ac.count {
                    j += 1
                } else {
                    i += 1
                    j += 1
                }
            }
        }
        if i < ac.count || j < bc.count { edits += 1 }
        return edits <= 1
    }
}
