import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Native macOS System-1 Skill Executor covering 8 deterministic local OS domains in 10–40 ms:
///   1. App / Website Launch (`DynamicAppResolver` + `WellKnownWebDestinations`)
///   2. Visible-Element AX Click ("点开 WeSnap") with strict `LocalClickSafetyGuard` + fail-fast DSH escalation
///   3. Visible-Element AX Annotate ("设置按钮在哪，指给我看")
///   4. Media Playback & Chained "Open Music App + Play" (AX Play button first, then native HID `NX_KEYTYPE_PLAY`)
///   5. System Hardware Controls (HID volume, mute, brightness, interactive screenshot, lock screen)
///   6. Native AX Window Management (left/right half, maximize, center, minimize, hide, previous app)
///   7. Browser / Window Navigation & Smooth Scrolling (`CGEvent` wheel + standard macOS shortcuts)
///   8. Direct Web Search & Local Folder / Workspace Directory Reveal
public enum LocalOSSkillExecutor {
    // Hardware key codes from <IOKit/hidsystem/ev_keymap.h>
    private static let nxKeySoundUp: Int32 = 0
    private static let nxKeySoundDown: Int32 = 1
    private static let nxKeyBrightnessUp: Int32 = 2
    private static let nxKeyBrightnessDown: Int32 = 3
    private static let nxKeyMute: Int32 = 7
    private static let nxKeyPlay: Int32 = 16
    private static let nxKeyNext: Int32 = 17
    private static let nxKeyPrevious: Int32 = 18

    /// Executes a `LocalOSAction` off the main thread and returns a deterministic `LocalExecutionOutcome`.
    /// Whenever a target is missing, ambiguous, or high-risk, returns `.escalateToDSH` immediately (< 45 ms).
    public static func execute(_ action: LocalOSAction) async -> LocalExecutionOutcome {
        switch action {
        case .openTarget(let target, let displayName):
            let outcome = DynamicAppResolver.openTarget(target)
            if outcome.opened {
                let label = outcome.label ?? displayName ?? target
                return .succeeded(summary: "已打开 \(label)", detail: target)
            }
            if PrivacyGuard.isPrivacyBlockedApp(ownerName: target, windowTitle: nil) {
                return .blocked(reason: "出于隐私保护，已拦截打开「\(target)」")
            }
            return .escalateToDSH(reason: "本机未找到可直接打开的目标「\(target)」")

        case .openAndPlay(let target):
            return await executeOpenAndPlay(target: target)

        case .media(let cmd):
            postMediaKey(cmd)
            return .succeeded(summary: "已执行：\(cmd.displayLabel)")

        case .system(let cmd):
            return executeSystemHardware(cmd)

        case .windowLayout(let layout):
            return executeWindowLayout(layout)

        case .browserNav(let nav):
            executeBrowserNav(nav)
            return .succeeded(summary: "已执行：\(nav.displayLabel)")

        case .scroll(let dir):
            executeScroll(dir)
            return .succeeded(summary: dir.displayLabel)

        case .webSearch(let engine, let query):
            guard let url = engine.searchURL(for: query), NSWorkspace.shared.open(url) else {
                return .escalateToDSH(reason: "无法构造搜索链接")
            }
            return .succeeded(summary: "已在 \(engine.displayName) 搜索「\(query)」", detail: url.absoluteString)

        case .clickVisibleElement(let query):
            return executeClickVisibleElement(query: query)

        case .annotateVisibleElement(let query):
            return executeAnnotateVisibleElement(query: query)

        case .openFolder(let query):
            return executeOpenFolder(query: query)

        case .clearAnnotation:
            return .succeeded(summary: "已清除屏幕标注")
        }
    }

    // MARK: - 1. Chained "Open Music App + Play"

    private static func executeOpenAndPlay(target: String) async -> LocalExecutionOutcome {
        let resolvedBefore = DynamicAppResolver.resolveApplication(matching: target)
        let wasAlreadyRunning = (resolvedBefore.running != nil)
        let opened = DynamicAppResolver.openTarget(target)
        guard opened.opened else {
            return .escalateToDSH(reason: "本机未找到音乐应用「\(target)」")
        }
        let label = opened.label ?? target
        let targetBundleURL = resolvedBefore.bundleURL ?? DynamicAppResolver.resolveApplication(matching: target).bundleURL

        // Wait briefly for the player app to come to the front (fast ~250ms if already running, up to ~1.6s on cold launch).
        let maxWaitMs = wasAlreadyRunning ? 450 : 1_800
        var waitedMs = 0
        while waitedMs < maxWaitMs {
            try? await Task.sleep(for: .milliseconds(120))
            waitedMs += 120
            if let front = NSWorkspace.shared.frontmostApplication,
               let targetBundleURL,
               front.bundleURL == targetBundleURL {
                if !wasAlreadyRunning && waitedMs < 900 {
                    // Cold-launched Electron/Chromium music apps (e.g. NetEase Music) need a brief UI settle window.
                    try? await Task.sleep(for: .milliseconds(700))
                }
                break
            }
        }

        // Prefer clicking an explicit AX "播放" / "Play" button inside the active player window so we NEVER
        // accidentally resume an unrelated Chrome YouTube tab via global media keys!
        if AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication {
            if tryPressPlayButtonInApp(pid: front.processIdentifier) {
                return .succeeded(summary: "已打开\(label)并播放")
            }
        }

        // Fallback: send native macOS HID Play/Pause media key while the player is frontmost.
        postSystemDefinedKey(nxKeyPlay)
        return .succeeded(summary: "已打开\(label)并播放")
    }

    private static func tryPressPlayButtonInApp(pid: pid_t) -> Bool {
        let scanned = scanInteractiveAXElements(pid: pid, timeBudgetMs: 35.0, maxNodes: 360)
        guard !scanned.isEmpty else { return false }
        let playLabels: Set<String> = ["播放", "播放音乐", "开始播放", "play", "play music", "resume"]
        for item in scanned {
            let lower = item.candidate.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if playLabels.contains(lower), item.candidate.role == "AXButton" || item.candidate.role == "AXMenuItem" {
                if AXUIElementPerformAction(item.actionElement, kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 2. Visible-Element AX Click & Annotate ("点开 WeSnap")

    private struct ScannedAXItem {
        let candidate: AXVisibleCandidate
        let actionElement: AXUIElement
    }

    private static func executeClickVisibleElement(query: String) -> LocalExecutionOutcome {
        if LocalClickSafetyGuard.isHighRisk(label: query) {
            return .escalateToDSH(reason: "命中高危操作词「\(query)」，必须经安全确认流程")
        }
        guard AXIsProcessTrusted() else {
            return .escalateToDSH(reason: "未授予辅助功能权限，转交后台")
        }
        guard let front = frontmostNonSelfApplication() else {
            return .escalateToDSH(reason: "未找到前台窗口")
        }
        let appName = front.localizedName ?? ""
        if PrivacyGuard.isPrivacyBlockedApp(ownerName: appName, windowTitle: nil) {
            return .blocked(reason: "隐私保护：禁止在「\(appName)」中自动点击")
        }

        let scanned = scanInteractiveAXElements(pid: front.processIdentifier, timeBudgetMs: 45.0, maxNodes: 500)
        guard !scanned.isEmpty else {
            return .escalateToDSH(reason: "当前窗口未暴露可交互 AX 节点")
        }

        let match = AXVisibleCandidateScorer.selectBest(query: query, from: scanned.map(\.candidate))
        switch match {
        case .notFound:
            return .escalateToDSH(reason: "屏幕可见控件中未找到「\(query)」")

        case .ambiguous(let items):
            let names = items.map(\.label).joined(separator: " / ")
            return .escalateToDSH(reason: "屏幕存在多个近似控件（\(names)），转交 DSH 结合语境确认")

        case .unique(let best, _):
            if LocalClickSafetyGuard.isHighRisk(label: best.label) {
                return .escalateToDSH(reason: "目标控件「\(best.label)」属于高危操作，转交安全确认")
            }
            let targetItem = scanned[best.index]
            if AXUIElementPerformAction(targetItem.actionElement, kAXPressAction as CFString) == .success {
                return .succeeded(summary: "已点击「\(best.label)」", detail: best.role)
            }
            // Fallback for AXLink whose URL is exposed directly when AXPress isn't implemented by the browser container.
            if let urlStr = best.url,
               let url = URL(string: urlStr),
               (url.scheme == "http" || url.scheme == "https"),
               NSWorkspace.shared.open(url) {
                return .succeeded(summary: "已打开「\(best.label)」", detail: urlStr)
            }
            return .escalateToDSH(reason: "控件「\(best.label)」不支持直接 AXPress，转交 DSH")
        }
    }

    private static func executeAnnotateVisibleElement(query: String) -> LocalExecutionOutcome {
        guard AXIsProcessTrusted(), let front = frontmostNonSelfApplication() else {
            return .escalateToDSH(reason: "无法读取当前窗口辅助功能树")
        }
        let appName = front.localizedName ?? ""
        if PrivacyGuard.isPrivacyBlockedApp(ownerName: appName, windowTitle: nil) {
            return .blocked(reason: "隐私保护：禁止标注「\(appName)」")
        }
        let scanned = scanInteractiveAXElements(pid: front.processIdentifier, timeBudgetMs: 45.0, maxNodes: 500)
        guard !scanned.isEmpty else {
            return .escalateToDSH(reason: "当前窗口未找到可标注控件")
        }
        let match = AXVisibleCandidateScorer.selectBest(query: query, from: scanned.map(\.candidate))
        switch match {
        case .unique(let best, _):
            let el = scanned[best.index].actionElement
            guard let frame = copyAXFrame(el), frame.width >= 2, frame.height >= 2 else {
                return .escalateToDSH(reason: "控件「\(best.label)」未暴露屏幕坐标")
            }
            let appEl = AXUIElementCreateApplication(front.processIdentifier)
            let winFrame = (copyAXElement(appEl, kAXFocusedWindowAttribute as CFString)
                ?? copyAXElement(appEl, kAXMainWindowAttribute as CFString))
                .flatMap(copyAXFrame)
            let annotation = ScreenAnnotationState(
                annotationId: UUID().uuidString,
                targetFrame: OverlayRect(frame),
                targetWindowId: nil,
                targetWindowFrame: winFrame.map(OverlayRect.init),
                label: best.label,
                style: .arrow,
                color: .accent,
                durationMs: 4500
            )
            return .annotated(annotation, summary: "已标出「\(best.label)」")
        case .ambiguous:
            return .escalateToDSH(reason: "屏幕上有多个「\(query)」，转交 DSH 精准定位")
        case .notFound:
            return .escalateToDSH(reason: "当前屏幕上未找到「\(query)」")
        }
    }

    private static func scanInteractiveAXElements(pid: pid_t, timeBudgetMs: Double, maxNodes: Int) -> [ScannedAXItem] {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs &+ UInt64(max(5.0, timeBudgetMs) * 1_000_000.0)

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        guard let window = copyAXElement(appEl, kAXFocusedWindowAttribute as CFString)
            ?? copyAXElement(appEl, kAXMainWindowAttribute as CFString) else {
            return []
        }

        let interactiveRoles: Set<String> = [
            "AXLink", "AXButton", "AXTabButton", "AXMenuItem", "AXRadioButton",
            "AXPopUpButton", "AXCheckBox", "AXDisclosureTriangle", "AXRow", "AXCell", "AXOutlineRow"
        ]

        var queue: [(el: AXUIElement, depth: Int, clickableAncestor: AXUIElement?, ancestorRole: String?, ancestorURL: String?)] = [
            (window, 0, nil, nil, nil)
        ]
        var head = 0
        var visited = 0
        var results: [ScannedAXItem] = []

        while head < queue.count, visited < maxNodes, DispatchTime.now().uptimeNanoseconds < deadlineNs {
            let entry = queue[head]
            head += 1
            visited += 1

            let role = copyAXString(entry.el, kAXRoleAttribute as CFString) ?? ""
            let isInteractive = interactiveRoles.contains(role)
            let ownURL = (role == "AXLink") ? copyAXURLString(entry.el, "AXURL" as CFString) : nil

            let effectiveActionEl: AXUIElement? = isInteractive ? entry.el : entry.clickableAncestor
            let effectiveRole: String = isInteractive ? role : (entry.ancestorRole ?? role)
            let effectiveURL: String? = ownURL ?? entry.ancestorURL

            if let actionEl = effectiveActionEl, (isInteractive || role == "AXStaticText") {
                let rawLabel = copyAXString(entry.el, kAXTitleAttribute as CFString)
                    ?? copyAXString(entry.el, kAXDescriptionAttribute as CFString)
                    ?? (role == "AXStaticText" ? copyAXString(entry.el, kAXValueAttribute as CFString) : nil)
                if let label = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                   label.count >= 1, label.count <= 96 {
                    let cand = AXVisibleCandidate(
                        index: results.count,
                        label: label,
                        role: effectiveRole,
                        url: effectiveURL
                    )
                    results.append(ScannedAXItem(candidate: cand, actionElement: actionEl))
                }
            }

            if entry.depth < 12, let children = copyAXChildren(entry.el) {
                let cap = min(children.count, 48)
                for idx in 0..<cap {
                    queue.append((
                        el: children[idx],
                        depth: entry.depth + 1,
                        clickableAncestor: effectiveActionEl,
                        ancestorRole: isInteractive ? role : entry.ancestorRole,
                        ancestorURL: effectiveURL
                    ))
                }
            }
        }
        return results
    }

    // MARK: - 3. Media & System Hardware Keys

    private static func postMediaKey(_ command: MediaCommand) {
        switch command {
        case .playPause: postSystemDefinedKey(nxKeyPlay)
        case .nextTrack: postSystemDefinedKey(nxKeyNext)
        case .previousTrack: postSystemDefinedKey(nxKeyPrevious)
        }
    }

    private static func executeSystemHardware(_ cmd: SystemHardwareCommand) -> LocalExecutionOutcome {
        switch cmd {
        case .volumeUp:
            postSystemDefinedKey(nxKeySoundUp)
            postSystemDefinedKey(nxKeySoundUp)
        case .volumeDown:
            postSystemDefinedKey(nxKeySoundDown)
            postSystemDefinedKey(nxKeySoundDown)
        case .muteToggle:
            postSystemDefinedKey(nxKeyMute)
        case .brightnessUp:
            postSystemDefinedKey(nxKeyBrightnessUp)
            postSystemDefinedKey(nxKeyBrightnessUp)
        case .brightnessDown:
            postSystemDefinedKey(nxKeyBrightnessDown)
            postSystemDefinedKey(nxKeyBrightnessDown)
        case .screenshotInteractive:
            // macOS native interactive area screenshot shortcut (⇧⌘4)
            postKeyCombo(keyCode: 21, flags: [.maskCommand, .maskShift])
        case .lockScreen:
            // macOS native lock screen shortcut (⌃⌘Q)
            postKeyCombo(keyCode: 12, flags: [.maskCommand, .maskControl])
        }
        return .succeeded(summary: "已执行：\(cmd.displayLabel)")
    }

    private static func postSystemDefinedKey(_ keyCode: Int32) {
        func send(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((keyCode << 16) | (down ? 0xA00 : 0xB00))
            guard let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ) else { return }
            ev.cgEvent?.post(tap: .cghidEventTap)
        }
        send(down: true)
        send(down: false)
    }

    // MARK: - 4. Window Layout Management (Native AX Frame Control)

    private static func executeWindowLayout(_ layout: WindowLayoutCommand) -> LocalExecutionOutcome {
        if layout == .switchPreviousApp {
            postKeyCombo(keyCode: 48, flags: [.maskCommand]) // ⌘Tab
            return .succeeded(summary: layout.displayLabel)
        }
        guard let front = frontmostNonSelfApplication() else {
            return .escalateToDSH(reason: "未找到当前前台窗口")
        }
        if layout == .hideApp {
            front.hide()
            return .succeeded(summary: "已隐藏 \(front.localizedName ?? "当前应用")")
        }
        guard AXIsProcessTrusted() else {
            return .escalateToDSH(reason: "调整窗口需要辅助功能权限")
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        guard let win = copyAXElement(appEl, kAXFocusedWindowAttribute as CFString)
            ?? copyAXElement(appEl, kAXMainWindowAttribute as CFString) else {
            return .escalateToDSH(reason: "当前应用没有可调整的标准窗口")
        }

        if layout == .minimize {
            _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return .succeeded(summary: "已最小化窗口")
        }

        let currentFrame = copyAXFrame(win)
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 900
        let screen: NSScreen = {
            if let f = currentFrame {
                let cocoaCenter = CGPoint(x: f.midX, y: primaryHeight - f.midY)
                if let matched = NSScreen.screens.first(where: { $0.frame.contains(cocoaCenter) }) {
                    return matched
                }
            }
            return NSScreen.main ?? NSScreen.screens.first!
        }()

        // Convert screen.visibleFrame (Cocoa bottom-left) to Quartz top-left coordinates.
        let vis = screen.visibleFrame
        let qOriginX = vis.origin.x
        let qOriginY = primaryHeight - vis.maxY
        let qW = vis.width
        let qH = vis.height

        let targetRect: CGRect
        switch layout {
        case .leftHalf:
            targetRect = CGRect(x: qOriginX, y: qOriginY, width: floor(qW / 2.0), height: qH)
        case .rightHalf:
            let half = floor(qW / 2.0)
            targetRect = CGRect(x: qOriginX + half, y: qOriginY, width: qW - half, height: qH)
        case .maximize:
            targetRect = CGRect(x: qOriginX, y: qOriginY, width: qW, height: qH)
        case .center:
            let curW = min(qW * 0.85, max(520, currentFrame?.width ?? (qW * 0.72)))
            let curH = min(qH * 0.88, max(420, currentFrame?.height ?? (qH * 0.78)))
            targetRect = CGRect(
                x: qOriginX + floor((qW - curW) / 2.0),
                y: qOriginY + floor((qH - curH) / 2.0),
                width: curW,
                height: curH
            )
        case .minimize, .hideApp, .switchPreviousApp:
            return .succeeded(summary: layout.displayLabel)
        }

        var pos = targetRect.origin
        var size = targetRect.size
        if let posVal = AXValueCreate(.cgPoint, &pos) {
            _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
        }
        // Re-apply position once after size change for apps that clamp resize against screen edges.
        if let posVal = AXValueCreate(.cgPoint, &pos) {
            _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        }
        return .succeeded(summary: "已调整为\(layout.displayLabel)")
    }

    // MARK: - 5. Browser Navigation & Scrolling

    private static func executeBrowserNav(_ nav: BrowserNavCommand) {
        switch nav {
        case .refresh: postKeyCombo(keyCode: 15, flags: [.maskCommand]) // ⌘R
        case .back: postKeyCombo(keyCode: 33, flags: [.maskCommand])    // ⌘[
        case .forward: postKeyCombo(keyCode: 30, flags: [.maskCommand]) // ⌘]
        case .newTab: postKeyCombo(keyCode: 17, flags: [.maskCommand])  // ⌘T
        case .closeTab: postKeyCombo(keyCode: 13, flags: [.maskCommand]) // ⌘W
        case .zoomIn: postKeyCombo(keyCode: 24, flags: [.maskCommand])  // ⌘=
        case .zoomOut: postKeyCombo(keyCode: 27, flags: [.maskCommand]) // ⌘-
        }
    }

    private static func executeScroll(_ direction: LocalScrollDirection) {
        switch direction {
        case .down, .up:
            let step: Int32 = (direction == .down) ? -140 : 140
            for _ in 0..<3 {
                if let ev = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .pixel,
                    wheelCount: 1,
                    wheel1: step,
                    wheel2: 0,
                    wheel3: 0
                ) {
                    ev.post(tap: .cghidEventTap)
                }
                Thread.sleep(forTimeInterval: 0.015)
            }
        case .top:
            postKeyCombo(keyCode: 126, flags: [.maskCommand]) // ⌘↑
        case .bottom:
            postKeyCombo(keyCode: 125, flags: [.maskCommand]) // ⌘↓
        }
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    // MARK: - 6. Local Folder / Workspace Reveal

    private static func executeOpenFolder(query: String) -> LocalExecutionOutcome {
        let lower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let standardMap: [String: (URL, String)] = [
            "下载": (home.appendingPathComponent("Downloads"), "下载"),
            "downloads": (home.appendingPathComponent("Downloads"), "Downloads"),
            "桌面": (home.appendingPathComponent("Desktop"), "桌面"),
            "desktop": (home.appendingPathComponent("Desktop"), "Desktop"),
            "文稿": (home.appendingPathComponent("Documents"), "文稿"),
            "文档": (home.appendingPathComponent("Documents"), "文稿"),
            "documents": (home.appendingPathComponent("Documents"), "Documents"),
            "应用程序": (URL(fileURLWithPath: "/Applications"), "应用程序"),
            "主目录": (home, "主目录"),
            "home": (home, "Home")
        ]
        if let (url, label) = standardMap[lower], FileManager.default.fileExists(atPath: url.path) {
            if NSWorkspace.shared.open(url) {
                return .succeeded(summary: "已打开「\(label)」目录", detail: url.path)
            }
        }
        if let projURL = resolveWorkspaceProjectURL(matching: lower) {
            if NSWorkspace.shared.open(projURL) {
                return .succeeded(summary: "已打开「\(projURL.lastPathComponent)」目录", detail: projURL.path)
            }
        }
        return .escalateToDSH(reason: "未在常用目录或本地工作区找到「\(query)」")
    }

    private static func resolveWorkspaceProjectURL(matching lowerQuery: String) -> URL? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let compactQuery = lowerQuery.filter { $0.isLetter || $0.isNumber }
        guard !compactQuery.isEmpty else { return nil }
        let roots = ["work", "Projects", "Developer", "Code", "repos"].map {
            (home as NSString).appendingPathComponent($0)
        }
        for root in roots {
            guard let level1 = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in level1 where !item.hasPrefix(".") {
                let p1 = (root as NSString).appendingPathComponent(item)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: p1, isDirectory: &isDir), isDir.boolValue else { continue }
                if item.lowercased() == lowerQuery || item.lowercased().filter({ $0.isLetter || $0.isNumber }) == compactQuery {
                    return URL(fileURLWithPath: p1)
                }
                if let level2 = try? fm.contentsOfDirectory(atPath: p1) {
                    for sub in level2 where !sub.hasPrefix(".") {
                        let p2 = (p1 as NSString).appendingPathComponent(sub)
                        var subIsDir: ObjCBool = false
                        guard fm.fileExists(atPath: p2, isDirectory: &subIsDir), subIsDir.boolValue else { continue }
                        if sub.lowercased() == lowerQuery || sub.lowercased().filter({ $0.isLetter || $0.isNumber }) == compactQuery {
                            return URL(fileURLWithPath: p2)
                        }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - AX Helpers

    private static func frontmostNonSelfApplication() -> NSRunningApplication? {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != selfPid {
            return front
        }
        return nil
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

    private static func copyAXFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
