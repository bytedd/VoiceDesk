import AppKit
import ApplicationServices
import Foundation

/// Pure-text semantic snapshot of the user's active macOS desktop (captured in ~5–15ms via Accessibility,
/// with ZERO screenshots). Feeds both:
///   1) Apple on-device ASR dynamic `contextualStrings` biasing (so project/repo/tab/app names on screen
///      are recognized accurately upstream with zero hardcoded word lists), and
///   2) Compact (~150–250 token) grounding context for the local MLX Front-Door Brain and DSH Execution Plane.
public struct DesktopContextSnapshot: Sendable, Equatable {
    public let capturedAtUptime: TimeInterval
    public let captureDurationMs: Double
    public let frontmostAppName: String?
    public let frontmostBundleId: String?
    public let frontmostPid: pid_t?
    public let windowTitle: String?
    public let activeURL: String?
    public let visibleEntities: [String]
    public let workspaceProjects: [String]
    public let installedAppNames: [String]

    public init(
        capturedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        captureDurationMs: Double = 0,
        frontmostAppName: String? = nil,
        frontmostBundleId: String? = nil,
        frontmostPid: pid_t? = nil,
        windowTitle: String? = nil,
        activeURL: String? = nil,
        visibleEntities: [String] = [],
        workspaceProjects: [String] = [],
        installedAppNames: [String] = []
    ) {
        self.capturedAtUptime = capturedAtUptime
        self.captureDurationMs = captureDurationMs
        self.frontmostAppName = frontmostAppName
        self.frontmostBundleId = frontmostBundleId
        self.frontmostPid = frontmostPid
        self.windowTitle = windowTitle
        self.activeURL = activeURL
        self.visibleEntities = visibleEntities
        self.workspaceProjects = workspaceProjects
        self.installedAppNames = installedAppNames
    }

    /// Priority-ordered, deduplicated dynamic vocabulary for `SFSpeechAudioBufferRecognitionRequest.contextualStrings`.
    /// What is live on screen right now gets top priority, followed by URL/title identifiers, local workspace projects,
    /// and installed macOS application names — zero hardcoded repo or app dictionaries.
    public func asrContextualStrings(maxCount: Int = 96) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func add(_ raw: String?) {
            guard result.count < maxCount, let raw else { return }
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2, clean.count <= 40 else { return }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }

        // 1. Live visible entities on the active window (capped so noisy pages never crowd out web/app hints)
        let entityBudget = min(maxCount / 2, 24)
        for entity in visibleEntities {
            if result.count >= entityBudget { break }
            add(entity)
            for token in Self.extractIdentifierTokens(from: entity) {
                if result.count >= entityBudget { break }
                add(token)
            }
        }

        // 2. Identifiers from active window title and URL path segments (e.g. GitHub owner/repo, tab names)
        if let title = windowTitle {
            add(title)
            for token in Self.extractIdentifierTokens(from: title) {
                add(token)
            }
        }
        if let urlStr = activeURL {
            for token in Self.extractURLTokens(from: urlStr) {
                add(token)
            }
        }

        // 3. Frontmost app name
        add(frontmostAppName)

        // 4. Local workspace project directory names (e.g. ~/work/*/*), capped so canonical web destinations stay included
        let projectCeiling = min(maxCount, result.count + min(maxCount / 4, 16))
        for proj in workspaceProjects {
            if result.count >= projectCeiling { break }
            add(proj)
        }

        // 5. Canonical high-frequency web destinations ("GitHub", "Google", etc.) so on-device zh-CN ASR
        //    never gets biased solely toward installed local apps (e.g. "Gemini") over common websites.
        for webHint in WellKnownWebDestinations.asrContextualHints {
            add(webHint)
        }

        // 6. Installed macOS app names (localized + English bundle names)
        for appName in installedAppNames {
            add(appName)
        }

        return result
    }

    /// Compact (~120–240 token) pure-text screen grounding header for the LLM user turn.
    /// Kept out of the `system` message so MLX's static system-prompt KV-cache hits 100% of turns.
    public func compactPromptSummary(maxEntities: Int = 24, maxProjects: Int = 18) -> String {
        var lines: [String] = []
        var headerParts: [String] = []
        if let app = frontmostAppName, !app.isEmpty {
            headerParts.append("前台应用=\(app)")
        }
        if let title = windowTitle, !title.isEmpty {
            headerParts.append("窗口=\(String(title.prefix(80)))")
        }
        if let url = activeURL, !url.isEmpty {
            headerParts.append("URL=\(String(url.prefix(120)))")
        }
        if !headerParts.isEmpty {
            lines.append(headerParts.joined(separator: " | "))
        }
        if !visibleEntities.isEmpty {
            let slice = visibleEntities.prefix(maxEntities).joined(separator: ", ")
            lines.append("屏幕可见词: \(slice)")
        }
        if !workspaceProjects.isEmpty {
            let slice = workspaceProjects.prefix(maxProjects).joined(separator: ", ")
            lines.append("本地项目: \(slice)")
        }
        return lines.joined(separator: "\n")
    }

    public static func extractIdentifierTokens(from text: String) -> [String] {
        // Split on whitespace and common separators while preserving CamelCase / kebab-case / snake_case identifiers.
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "·|—–/:()[]{}<>\"'`,;!?，。！？、：；（）【】"))
        let parts = text.components(separatedBy: separators)
        var out: [String] = []
        for raw in parts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 32 else { continue }
            // Skip pure numbers or single-letter noise.
            if trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == "%" }) { continue }
            out.append(trimmed)
        }
        return out
    }

    public static func extractURLTokens(from urlString: String) -> [String] {
        guard let url = URL(string: urlString) else { return [] }
        var out: [String] = []
        if let host = url.host, !host.isEmpty {
            let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            out.append(cleanHost)
            if let root = cleanHost.split(separator: ".").first, root.count >= 2 {
                out.append(String(root))
            }
        }
        for comp in url.pathComponents where comp != "/" && comp.count >= 2 && comp.count <= 36 {
            if comp.allSatisfy({ $0.isNumber }) { continue }
            out.append(comp)
        }
        return out
    }
}

/// Discovered macOS `.app` bundle metadata indexed dynamically from standard application directories.
public struct DiscoveredMacApp: Sendable, Equatable {
    public let bundleURL: URL
    public let bundleIdentifier: String?
    public let englishName: String
    public let localizedName: String
    public let displayName: String
    public let searchKeys: [String]
}

/// Zero-hardcoding macOS application discovery & launching using LaunchServices, running applications,
/// and localized bundle metadata (`CFBundleDisplayName`, `CFBundleName`, `FileManager.displayName`).
public enum DynamicAppResolver {
    private final class IndexCache: @unchecked Sendable {
        let lock = NSLock()
        var apps: [DiscoveredMacApp] = []
        var lastRefreshedUptime: TimeInterval = 0
        var workspaceProjects: [String] = []
        var lastProjectsRefreshedUptime: TimeInterval = 0
    }

    private static let cache = IndexCache()

    /// Generic terms that denote "the user's system default web browser" (resolved via LaunchServices `https://`).
    private static let genericBrowserTerms: Set<String> = [
        "__default_browser__", "浏览器", "我的浏览器", "默认浏览器", "网页浏览器", "browser", "default browser", "web browser"
    ]

    /// Returns lazily cached installed macOS app metadata (refreshed at most once every 5 minutes).
    public static func installedApps(forceRefresh: Bool = false) -> [DiscoveredMacApp] {
        let now = ProcessInfo.processInfo.systemUptime
        cache.lock.lock()
        let cached = cache.apps
        let fresh = !forceRefresh && !cached.isEmpty && (now - cache.lastRefreshedUptime) < 300
        cache.lock.unlock()
        if fresh { return cached }

        let discovered = scanInstalledApps()
        cache.lock.lock()
        cache.apps = discovered
        cache.lastRefreshedUptime = now
        cache.lock.unlock()
        return discovered
    }

    /// Returns lazily cached local project directory names from common developer roots (refreshed every 3 minutes).
    public static func discoverWorkspaceProjects(forceRefresh: Bool = false, maxCount: Int = 40) -> [String] {
        let now = ProcessInfo.processInfo.systemUptime
        cache.lock.lock()
        let cached = cache.workspaceProjects
        let fresh = !forceRefresh && !cached.isEmpty && (now - cache.lastProjectsRefreshedUptime) < 180
        cache.lock.unlock()
        if fresh { return cached }

        let projects = scanWorkspaceProjects(maxCount: maxCount)
        cache.lock.lock()
        cache.workspaceProjects = projects
        cache.lastProjectsRefreshedUptime = now
        cache.lock.unlock()
        return projects
    }

    /// Dynamically resolves a user's app query (localized Chinese, English, bundle ID, or acronym like "vscode")
    /// to an already-running `NSRunningApplication` or installed `.app` bundle URL.
    public static func resolveApplication(matching query: String) -> (running: NSRunningApplication?, bundleURL: URL?, displayName: String?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil, nil) }
        let lower = trimmed.lowercased()
        let compact = compactNormalize(trimmed)
        let ws = NSWorkspace.shared

        // 1. Default browser resolution via macOS LaunchServices (honors user's actual default browser, e.g. Edge/Safari/Chrome).
        if genericBrowserTerms.contains(lower) || genericBrowserTerms.contains(trimmed) {
            if let httpsURL = URL(string: "https://example.com"),
               let defaultAppURL = ws.urlForApplication(toOpen: httpsURL) {
                let running = ws.runningApplications.first(where: { $0.bundleURL == defaultAppURL })
                let name = running?.localizedName ?? FileManager.default.displayName(atPath: defaultAppURL.path)
                return (running, defaultAppURL, name)
            }
        }

        // 2. Direct bundle identifier lookup via LaunchServices.
        if lower.contains("."), let byBundleId = ws.urlForApplication(withBundleIdentifier: trimmed) {
            let running = ws.runningApplications.first(where: { $0.bundleURL == byBundleId })
            let name = running?.localizedName ?? FileManager.default.displayName(atPath: byBundleId.path)
            return (running, byBundleId, name)
        }

        // 3. Score against running applications first (prefer exact match over prefix/contains/acronym).
        var bestRunning: (app: NSRunningApplication, score: Int)?
        for app in ws.runningApplications where app.activationPolicy != .prohibited {
            var keys: [String] = []
            if let loc = app.localizedName { keys.append(loc) }
            if let url = app.bundleURL {
                keys.append(url.deletingPathExtension().lastPathComponent)
                keys.append(FileManager.default.displayName(atPath: url.path))
            }
            var score = bestMatchScore(queryLower: lower, queryCompact: compact, candidates: keys)
            if let bid = app.bundleIdentifier, bid.lowercased() == lower {
                score = max(score, 100)
            }
            if score > 0, (bestRunning == nil || score > bestRunning!.score) {
                bestRunning = (app, score)
            }
        }
        if let best = bestRunning, best.score >= 80 {
            return (best.app, best.app.bundleURL, best.app.localizedName)
        }

        // 4. Score against dynamically indexed installed `.app` bundles (includes localized macOS display names!).
        let apps = installedApps()
        var bestInstalled: (app: DiscoveredMacApp, score: Int)?
        for item in apps {
            let score = bestMatchScore(queryLower: lower, queryCompact: compact, candidates: item.searchKeys)
            if score > 0, (bestInstalled == nil || score > bestInstalled!.score) {
                bestInstalled = (item, score)
            }
        }

        if let bestRun = bestRunning, let bestInst = bestInstalled {
            if bestRun.score >= bestInst.score {
                return (bestRun.app, bestRun.app.bundleURL, bestRun.app.localizedName)
            }
            let runningMatch = ws.runningApplications.first(where: { $0.bundleURL == bestInst.app.bundleURL })
            return (runningMatch, bestInst.app.bundleURL, bestInst.app.displayName)
        }
        if let bestRun = bestRunning {
            return (bestRun.app, bestRun.app.bundleURL, bestRun.app.localizedName)
        }
        if let bestInst = bestInstalled {
            let runningMatch = ws.runningApplications.first(where: { $0.bundleURL == bestInst.app.bundleURL })
            return (runningMatch, bestInst.app.bundleURL, bestInst.app.displayName)
        }

        return (nil, nil, nil)
    }

    /// Returns true if `query` matches a generic browser term or an installed/running macOS app.
    public static func hasLocalApplication(matching query: String) -> Bool {
        let resolved = resolveApplication(matching: query)
        return resolved.running != nil || resolved.bundleURL != nil
    }

    /// Opens an explicit URL, dynamically resolved macOS app, or canonical web destination, respecting `PrivacyGuard`.
    /// Returns `(ok, resolvedLabel)`.
    @discardableResult
    public static func openTarget(_ rawTarget: String) -> (opened: Bool, label: String?) {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, nil) }
        let lower = trimmed.lowercased()

        // Explicit URL or bare domain (e.g. "https://github.com" or "github.com/pony/WeSnap")
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed), NSWorkspace.shared.open(url) {
                return (true, url.host ?? trimmed)
            }
            return (false, trimmed)
        }
        if looksLikeDomain(trimmed) {
            if let url = URL(string: "https://" + trimmed), NSWorkspace.shared.open(url) {
                return (true, trimmed)
            }
            return (false, trimmed)
        }

        let resolved = resolveApplication(matching: trimmed)
        let label = resolved.displayName ?? trimmed
        if PrivacyGuard.isPrivacyBlockedApp(ownerName: label, windowTitle: nil) {
            return (false, label)
        }
        if let url = resolved.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
            if let running = resolved.running {
                _ = running.activate(options: [.activateAllWindows])
            }
            return (true, label)
        }
        if let running = resolved.running {
            _ = running.activate(options: [.activateAllWindows])
            return (true, label)
        }
        // Fallback to well-known web destinations (e.g. "GitHub" -> https://github.com)
        // so simple website opens never bounce unnecessarily to the slow coding agent.
        if let web = WellKnownWebDestinations.resolve(trimmed),
           let url = URL(string: web.url),
           NSWorkspace.shared.open(url) {
            return (true, web.displayName)
        }
        return (false, nil)
    }

    /// Synchronous launch/activate helper for MCP `app_control(open_app)` that returns PID and window alias.
    public static func launchOrActivateForMCP(matching query: String) -> (launched: Bool, resolvedName: String?, pid: pid_t?, windowAlias: String?) {
        let resolved = resolveApplication(matching: query)
        let label = resolved.displayName ?? query
        if PrivacyGuard.isPrivacyBlockedApp(ownerName: label, windowTitle: nil) {
            return (false, nil, nil, nil)
        }

        let ws = NSWorkspace.shared
        if let running = resolved.running {
            if let url = resolved.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                ws.openApplication(at: url, configuration: config, completionHandler: nil)
            }
            _ = running.activate(options: [.activateAllWindows])
            Thread.sleep(forTimeInterval: 0.15)
            let win = AXProbe.listStandardWindows(limit: 40).first(where: { $0.ownerPid == running.processIdentifier })
            return (true, running.localizedName ?? label, running.processIdentifier, win?.alias)
        }

        guard let targetURL = resolved.bundleURL else {
            return (false, nil, nil, nil)
        }

        let sem = DispatchSemaphore(value: 0)
        final class LaunchBox: @unchecked Sendable {
            var app: NSRunningApplication?
            var error: Error?
        }
        let box = LaunchBox()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        ws.openApplication(at: targetURL, configuration: config) { app, err in
            box.app = app
            box.error = err
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + .seconds(3))
        guard box.error == nil, let launchedApp = box.app else {
            return (false, nil, nil, nil)
        }
        let pid = launchedApp.processIdentifier
        let deadline = DispatchTime.now().uptimeNanoseconds &+ 900_000_000
        var alias: String?
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let win = AXProbe.listStandardWindows(limit: 40).first(where: { $0.ownerPid == pid }) {
                alias = win.alias
                break
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        return (true, launchedApp.localizedName ?? label, pid, alias)
    }

    // MARK: - Scoring & Scanning

    internal static func bestMatchScore(queryLower: String, queryCompact: String, candidates: [String]) -> Int {
        guard !queryLower.isEmpty else { return 0 }
        let isASCIIOnly = !queryCompact.isEmpty && queryCompact.allSatisfy(\.isASCII)
        var best = 0
        for raw in candidates where !raw.isEmpty {
            let candLower = raw.lowercased()
            let candCompact = compactNormalize(raw)
            if candLower == queryLower || (!queryCompact.isEmpty && candCompact == queryCompact) {
                return 100
            }
            // Guard short ASCII prefixes (e.g. "g", "ge") from falsely hijacking longer apps like "Gemini".
            let allowPrefix = isASCIIOnly ? (queryCompact.count >= 3) : (queryCompact.count >= 2)
            if allowPrefix && (candLower.hasPrefix(queryLower) || (!queryCompact.isEmpty && candCompact.hasPrefix(queryCompact))) {
                best = max(best, 85)
                continue
            }
            // Require >= 4 chars for ASCII substring matches (or >= 2 for CJK) so "gi"/"ge" never hit unrelated apps.
            let allowContains = isASCIIOnly ? (queryCompact.count >= 4) : (queryCompact.count >= 2)
            if allowContains && (candLower.contains(queryLower) || (!queryCompact.isEmpty && candCompact.contains(queryCompact))) {
                best = max(best, 72)
                continue
            }
            // Acronym/initials match (e.g. "vsc" matches "Visual Studio Code")
            let acronym = initials(of: raw)
            if acronym.count >= 2 && (acronym == queryCompact || (queryCompact.count >= 3 && acronym.hasPrefix(queryCompact))) {
                best = max(best, 78)
                continue
            }
            // Combined initials + last word (e.g. "vscode" -> "vs" + "code" from "Visual Studio Code")
            let hybrid = initialsPlusLastWord(of: raw)
            if !hybrid.isEmpty && (hybrid == queryCompact || (queryCompact.count >= 4 && hybrid.hasPrefix(queryCompact))) {
                best = max(best, 82)
            }
        }
        return best
    }

    private static func compactNormalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func initials(of s: String) -> String {
        let words = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard words.count >= 2 else { return "" }
        return words.compactMap { $0.first?.lowercased() }.joined()
    }

    private static func initialsPlusLastWord(of s: String) -> String {
        let words = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard words.count >= 3, let last = words.last else { return "" }
        let prefix = words.dropLast().compactMap { $0.first?.lowercased() }.joined()
        return prefix + last.lowercased()
    }

    private static func looksLikeDomain(_ s: String) -> Bool {
        guard !s.contains(" "), s.contains(".") else { return false }
        let hostPart = s.split(separator: "/").first.map(String.init) ?? s
        let labels = hostPart.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.count <= 10 else { return false }
        return tld.allSatisfy { $0.isASCII && $0.isLetter }
            && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }
    }

    private static func scanInstalledApps() -> [DiscoveredMacApp] {
        let fm = FileManager.default
        let roots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        ]
        var seenPaths = Set<String>()
        var results: [DiscoveredMacApp] = []

        for root in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items where item.hasSuffix(".app") {
                let fullPath = (root as NSString).appendingPathComponent(item)
                guard seenPaths.insert(fullPath).inserted else { continue }
                let url = URL(fileURLWithPath: fullPath)
                let englishName = url.deletingPathExtension().lastPathComponent
                let displayName = fm.displayName(atPath: fullPath)
                let bundle = Bundle(url: url)
                let bundleId = bundle?.bundleIdentifier
                let cfDisplay = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                let cfName = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                let localizedDisplay = bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String
                let localizedName = localizedDisplay
                    ?? (bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
                    ?? displayName

                var keys: [String] = []
                var keySeen = Set<String>()
                // Exclude reverse-DNS bundleId from fuzzy keys so "google" never substring-matches `com.google.*` apps.
                for raw in [englishName, displayName, localizedName, cfDisplay, cfName] {
                    if let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        if keySeen.insert(s.lowercased()).inserted {
                            keys.append(s)
                        }
                    }
                }
                results.append(
                    DiscoveredMacApp(
                        bundleURL: url,
                        bundleIdentifier: bundleId,
                        englishName: englishName,
                        localizedName: localizedName,
                        displayName: displayName,
                        searchKeys: keys
                    )
                )
            }
        }
        return results
    }

    private static func scanWorkspaceProjects(maxCount: Int) -> [String] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let roots = ["work", "Projects", "Developer", "Code", "repos"].map {
            (home as NSString).appendingPathComponent($0)
        }
        var discovered: [String] = []
        var seen = Set<String>()

        func addDir(_ name: String) {
            guard !name.hasPrefix("."), name.count >= 2, name.count <= 36 else { return }
            if seen.insert(name.lowercased()).inserted {
                discovered.append(name)
            }
        }

        for root in roots where discovered.count < maxCount {
            guard let level1 = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in level1 where !item.hasPrefix(".") {
                let p1 = (root as NSString).appendingPathComponent(item)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: p1, isDirectory: &isDir), isDir.boolValue else { continue }
                addDir(item)
                if discovered.count >= maxCount { break }

                if let level2 = try? fm.contentsOfDirectory(atPath: p1) {
                    for sub in level2 where !sub.hasPrefix(".") {
                        let p2 = (p1 as NSString).appendingPathComponent(sub)
                        var subIsDir: ObjCBool = false
                        if fm.fileExists(atPath: p2, isDirectory: &subIsDir), subIsDir.boolValue {
                            addDir(sub)
                            if discovered.count >= maxCount { break }
                        }
                    }
                }
            }
        }
        return discovered
    }
}

/// Fast (< 15ms) pure-text Accessibility desktop context reader.
/// Never takes screenshots; strictly time-budgeted so it never blocks speech recognition or UI rendering.
public enum DesktopContextReader {
    public static func capture(
        timeBudgetMs: Double = 15.0,
        maxEntities: Int = 28,
        maxVisitedNodes: Int = 160
    ) -> DesktopContextSnapshot {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs &+ UInt64(max(2.0, timeBudgetMs) * 1_000_000.0)
        let nowUptime = ProcessInfo.processInfo.systemUptime

        let ws = NSWorkspace.shared
        let frontApp = ws.frontmostApplication
        let appName = frontApp?.localizedName
        let bundleId = frontApp?.bundleIdentifier
        let pid = frontApp?.processIdentifier

        let projects = DynamicAppResolver.discoverWorkspaceProjects()
        let appNames = DynamicAppResolver.installedApps().flatMap { app -> [String] in
            if app.displayName.caseInsensitiveCompare(app.englishName) == .orderedSame {
                return [app.displayName]
            }
            return [app.displayName, app.englishName]
        }

        // Respect privacy blocklist (password managers, private browsing, etc.): skip AX inspection on blocked apps.
        if let appName, PrivacyGuard.isPrivacyBlockedApp(ownerName: appName, windowTitle: nil) {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
            return DesktopContextSnapshot(
                capturedAtUptime: nowUptime,
                captureDurationMs: elapsedMs,
                frontmostAppName: appName,
                frontmostBundleId: bundleId,
                frontmostPid: pid,
                windowTitle: nil,
                activeURL: nil,
                visibleEntities: [],
                workspaceProjects: projects,
                installedAppNames: appNames
            )
        }

        var windowTitle: String?
        var activeURL: String?
        var visibleEntities: [String] = []

        if let pid, pid > 0, AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)
            // Enable Chromium/Electron accessibility lazily (best effort, < 1ms).
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

            if let window = copyAXElement(appElement, kAXFocusedWindowAttribute as CFString)
                ?? copyAXElement(appElement, kAXMainWindowAttribute as CFString) {
                windowTitle = copyAXString(window, kAXTitleAttribute as CFString)
                if let title = windowTitle, let appName, PrivacyGuard.isPrivacyBlockedApp(ownerName: appName, windowTitle: title) {
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
                    return DesktopContextSnapshot(
                        capturedAtUptime: nowUptime,
                        captureDurationMs: elapsedMs,
                        frontmostAppName: appName,
                        frontmostBundleId: bundleId,
                        frontmostPid: pid,
                        windowTitle: nil,
                        activeURL: nil,
                        visibleEntities: [],
                        workspaceProjects: projects,
                        installedAppNames: appNames
                    )
                }

                if let doc = copyAXString(window, kAXDocumentAttribute as CFString), !doc.isEmpty {
                    activeURL = doc
                }

                // Shallow, strictly time-budgeted BFS across focused window to pick up active browser URL & visible labels.
                var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
                var head = 0
                var visited = 0
                var seenLabels = Set<String>()

                while head < queue.count,
                      visited < maxVisitedNodes,
                      visibleEntities.count < maxEntities,
                      DispatchTime.now().uptimeNanoseconds < deadlineNs {
                    let (el, depth) = queue[head]
                    head += 1
                    visited += 1

                    let role = copyAXString(el, kAXRoleAttribute as CFString) ?? ""

                    // Grab active web page URL from AXWebArea or browser address text field.
                    if activeURL == nil {
                        if role == "AXWebArea", let urlStr = copyAXURLString(el, "AXURL" as CFString) {
                            activeURL = urlStr
                        } else if role == (kAXTextFieldRole as String) || role == (kAXComboBoxRole as String) {
                            if let val = copyAXString(el, kAXValueAttribute as CFString),
                               (val.hasPrefix("http://") || val.hasPrefix("https://") || looksLikeAddressBarURL(val)) {
                                activeURL = val
                            }
                        }
                    }

                    // Collect concise, meaningful visible entity names (tabs, links, headings, buttons, static text).
                    if depth >= 1 && isSemanticRole(role) {
                        for candidate in [
                            copyAXString(el, kAXTitleAttribute as CFString),
                            copyAXString(el, kAXDescriptionAttribute as CFString),
                            role == (kAXStaticTextRole as String) ? copyAXString(el, kAXValueAttribute as CFString) : nil
                        ] {
                            guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  raw.count >= 2, raw.count <= 36 else { continue }
                            if raw.allSatisfy({ $0.isNumber || $0 == ":" || $0 == "." || $0 == "%" || $0 == "-" }) { continue }
                            if raw.hasPrefix("http://") || raw.hasPrefix("https://") { continue }
                            let key = raw.lowercased()
                            if seenLabels.insert(key).inserted {
                                visibleEntities.append(raw)
                                if visibleEntities.count >= maxEntities { break }
                            }
                        }
                    }

                    if depth < 6, let children = copyAXChildren(el) {
                        let cap = min(children.count, 24)
                        for idx in 0..<cap {
                            queue.append((children[idx], depth + 1))
                        }
                    }
                }
            }
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        return DesktopContextSnapshot(
            capturedAtUptime: nowUptime,
            captureDurationMs: elapsedMs,
            frontmostAppName: appName,
            frontmostBundleId: bundleId,
            frontmostPid: pid,
            windowTitle: windowTitle,
            activeURL: activeURL,
            visibleEntities: visibleEntities,
            workspaceProjects: projects,
            installedAppNames: appNames
        )
    }

    private static func isSemanticRole(_ role: String) -> Bool {
        switch role {
        case "AXLink", "AXHeading", "AXTabButton", "AXRadioButton", "AXButton",
             "AXStaticText", "AXMenuItem", "AXCell", "AXRow", "AXOutlineRow", "AXWebArea":
            return true
        default:
            return false
        }
    }

    private static func looksLikeAddressBarURL(_ s: String) -> Bool {
        guard !s.contains(" "), s.count >= 4, s.count <= 200, s.contains(".") else { return false }
        let host = s.split(separator: "/").first.map(String.init) ?? s
        let parts = host.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last, tld.count >= 2, tld.count <= 8 else { return false }
        return tld.allSatisfy { $0.isASCII && $0.isLetter }
    }

    private static func copyAXElement(_ element: AXUIElement, _ attr: CFString) -> AXUIElement? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &ref)
        guard err == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func copyAXString(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &ref)
        guard err == .success, let str = ref as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func copyAXURLString(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &ref)
        guard err == .success, let ref else { return nil }
        if let url = ref as? URL { return url.absoluteString }
        if let str = ref as? String, !str.isEmpty { return str }
        return nil
    }

    private static func copyAXChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref)
        guard err == .success, let arr = ref as? [AXUIElement] else { return nil }
        return arr
    }
}
