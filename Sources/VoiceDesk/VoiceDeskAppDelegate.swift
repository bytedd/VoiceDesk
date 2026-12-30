import AppKit
import SwiftUI
import VoiceDeskCore

@MainActor
private final class MenuBarController: NSObject, NSPopoverDelegate {
    private let model: VoiceDeskViewModel
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var pulseTimer: Timer?
    private var permissionTimer: Timer?
    private var pulseLow = false
    private var outsideClickMonitor: Any?

    init(model: VoiceDeskViewModel) {
        self.model = model
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let hosting = NSHostingController(rootView: MenuBarPopoverView(
            model: model,
            onClose: { [weak self] in self?.closePopover() },
            onQuit: { [weak self] in self?.onQuit() }
        ))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting

        if let btn = statusItem.button {
            btn.target = self
            btn.action = #selector(togglePopover(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        updateIcon()
        model.onStateChanged = { [weak self] in
            self?.updateIcon()
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover()
            return
        }
        guard let btn = statusItem.button else { return }
        model.refreshPermissionsAsync()
        Task {
            await model.probeConnections()
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installOutsideClickMonitor()
        startPermissionMonitoring()
    }

    private func closePopover() {
        model.cancelHotkeyRecording()
        stopPermissionMonitoring()
        removeOutsideClickMonitor()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        model.cancelHotkeyRecording()
        stopPermissionMonitoring()
        removeOutsideClickMonitor()
    }

    private func startPermissionMonitoring() {
        stopPermissionMonitoring()
        // Only poll every 1.5s while a permission is still missing; avoid 1Hz SFSpeechRecognizer XPC churn when ready.
        guard model.needsAuthorization else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.refreshPermissionsAsync()
                if !self.model.needsAuthorization {
                    self.stopPermissionMonitoring()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    private func stopPermissionMonitoring() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closePopover()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
    }

    func updateIcon() {
        guard let btn = statusItem.button else { return }
        if !model.isServiceEnabled {
            stopPulse()
            let img = NSImage(systemSymbolName: "waveform.slash", accessibilityDescription: "VoiceDesk 已暂停")
            img?.isTemplate = true
            btn.image = img
            btn.alphaValue = 0.45
            return
        }

        if model.capsuleState.isActiveWork {
            let img = NSImage(systemSymbolName: "waveform.badge.mic", accessibilityDescription: "VoiceDesk 工作中")
            img?.isTemplate = true
            btn.image = img
            startPulse()
        } else {
            stopPulse()
            let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "VoiceDesk 已启用")
            img?.isTemplate = true
            btn.image = img
            btn.alphaValue = 1.0
        }
    }

    private func startPulse() {
        guard pulseTimer == nil else { return }
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let btn = self.statusItem.button else { return }
                self.pulseLow.toggle()
                btn.alphaValue = self.pulseLow ? 0.55 : 1.0
            }
        }
    }

    func invalidate() {
        closePopover()
        stopPermissionMonitoring()
        stopPulse()
    }

    private func stopPulse() {
        pulseTimer?.invalidate()
        pulseTimer = nil
        pulseLow = false
    }

    private func onQuit() {
        closePopover()
        model.shutdown()
        NSApp.terminate(nil)
    }
}

// MARK: - AppKit Entry (Zero Dock Icon `.accessory` Menu Bar App)

@MainActor
private enum MenuBarSnapshotWriter {
    static func writeIfRequested() throws -> Bool {
        guard let outputDirectory = ProcessInfo.processInfo.environment["VOICEDESK_MENU_SNAPSHOT_DIR"],
              !outputDirectory.isEmpty else { return false }
        let model = VoiceDeskViewModel()
        let defaultSelection = BridgeModelSelection(
            provider: "deepseek-account",
            model: "k3.1-pro",
            reasoningEffort: "high"
        )
        model.bridgeConnected = true
        model.dshModelState = HostBridgeModelState(
            sessionId: "snapshot-session",
            current: BridgeModelSelection(provider: "deepseek-account", model: "k3.1-mini"),
            defaultSelection: defaultSelection,
            providers: [BridgeModelProvider(
                id: "deepseek-account",
                name: "DeepSeek Account",
                models: [
                    BridgeModelItem(provider: "deepseek-account", model: "k3.1-pro", name: "K3.1 Pro"),
                    BridgeModelItem(provider: "deepseek-account", model: "k3.1-mini", name: "K3.1 Mini")
                ]
            )],
            failures: []
        )
        let directory = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, colorScheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            model.isServiceEnabled = true
            model.capsuleState = .idle
            model.isContinuousSessionActive = false
            model.isTargetSessionBusy = false
            model.partialPreviewText = ""
            model.continuousTransientStatus = nil
            try render(
                MenuBarPopoverView(model: model, onClose: {}, onQuit: {}),
                to: directory.appendingPathComponent("voicedesk-menu-\(name).png"),
                colorScheme: colorScheme
            )

            model.isServiceEnabled = false
            try render(
                MenuBarPopoverView(model: model, onClose: {}, onQuit: {}),
                to: directory.appendingPathComponent("voicedesk-menu-paused-\(name).png"),
                colorScheme: colorScheme
            )
            model.isServiceEnabled = true

            model.customHotkey = HotkeyShortcut(keyCode: 9, modifierFlags: [.control, .option]) // ⌃⌥V
            model.isCustomHotkeySelected = true
            try render(
                MenuBarPopoverView(model: model, onClose: {}, onQuit: {}),
                to: directory.appendingPathComponent("voicedesk-menu-custom-hotkey-\(name).png"),
                colorScheme: colorScheme
            )

            model.isRecordingHotkey = true
            try render(
                MenuBarPopoverView(model: model, onClose: {}, onQuit: {}),
                to: directory.appendingPathComponent("voicedesk-menu-hotkey-recording-\(name).png"),
                colorScheme: colorScheme
            )
            model.isRecordingHotkey = false
            model.isCustomHotkeySelected = false
            model.customHotkey = nil

            model.capsuleState = .listening(handsFree: true)
            model.isContinuousSessionActive = true
            model.isContinuousComposerExpanded = false
            model.isAssistantSpeaking = false
            model.isTargetSessionBusy = false
            model.partialPreviewText = ""
            model.assistantReplyPreview = ""
            model.continuousTransientStatus = nil
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-listening-\(name).png"),
                colorScheme: colorScheme
            )

            model.isTargetSessionBusy = true
            model.partialPreviewText = "把右上角那个设置按钮指给我看"
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-speaking-\(name).png"),
                colorScheme: colorScheme
            )

            model.partialPreviewText = ""
            model.isTargetSessionBusy = false
            model.isAssistantSpeaking = false
            model.activeVoiceRoute = .tier0Direct
            model.continuousTransientStatus = "已打开 GitHub"
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-route-direct-\(name).png"),
                colorScheme: colorScheme
            )

            model.continuousTransientStatus = nil
            model.isAssistantSpeaking = true
            model.activeVoiceRoute = .localFastBrain
            model.assistantReplyFullText = "没有绝对标准，看具体场景需求。"
            model.assistantReplyPreview = "没有绝对标准，看具体场景需求。"
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-route-fastbrain-\(name).png"),
                colorScheme: colorScheme
            )

            model.activeVoiceRoute = .dshAgent(modelHint: "deepseek-flash")
            model.assistantReplyFullText = "我已经用蓝色箭头帮你标出右上角的执行模型菜单了，直接点击就能切换。"
            model.assistantReplyPreview = AssistantSubtitleFormatter.formatCapsulePreview(model.assistantReplyFullText)
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-replying-\(name).png"),
                colorScheme: colorScheme
            )

            model.isAssistantSpeaking = false
            model.isTargetSessionBusy = false
            model.activeVoiceRoute = nil
            model.assistantReplyPreview = ""
            model.assistantReplyFullText = ""
            model.isContinuousComposerExpanded = true
            model.continuousComposerText = "顺便帮我检查一下当前网络代理配置"
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-typing-\(name).png"),
                colorScheme: colorScheme
            )
            model.isContinuousComposerExpanded = false
            model.continuousComposerText = ""

            let annView = AnnotationOverlayController.makeSnapshotPreviewView()
            try renderNSView(
                annView,
                to: directory.appendingPathComponent("voicedesk-annotation-arrow-\(name).png"),
                colorScheme: colorScheme
            )
        }
        return true
    }

    private static func render<V: View>(
        _ view: V,
        to url: URL,
        colorScheme: ColorScheme
    ) throws {
        let content = view.environment(\.colorScheme, colorScheme)
            let hosting = NSHostingView(rootView: content)
            hosting.wantsLayer = true
            let fittingSize = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: fittingSize)
            let window = NSWindow(
                contentRect: hosting.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let appearance = NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua)
            window.appearance = appearance
            appearance?.performAsCurrentDrawingAppearance {
                hosting.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            window.backgroundColor = .windowBackgroundColor
            window.contentView = hosting
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                throw CocoaError(.coderInvalidValue)
            }
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw CocoaError(.coderInvalidValue)
            }
            try png.write(to: url)
            window.close()
    }

    private static func renderNSView(
        _ view: NSView,
        to url: URL,
        colorScheme: ColorScheme
    ) throws {
        view.wantsLayer = true
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let appearance = NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua)
        window.appearance = appearance
        let container = NSView(frame: view.frame)
        container.wantsLayer = true
        appearance?.performAsCurrentDrawingAppearance {
            container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
        container.addSubview(view)
        window.contentView = container
        window.layoutIfNeeded()
        guard let bitmap = container.bitmapImageRepForCachingDisplay(in: container.bounds) else {
            throw CocoaError(.coderInvalidValue)
        }
        container.cacheDisplay(in: container.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.coderInvalidValue)
        }
        try png.write(to: url)
        window.close()
    }
}

@MainActor
private final class VoiceDeskAppDelegate: NSObject, NSApplicationDelegate {
    private static let reactivateNotification = Notification.Name("com.voicedesk.skydive-lite.reactivateExisting")
    private let model = VoiceDeskViewModel()
    private var menuBarController: MenuBarController?
    private var reactivateObserver: NSObjectProtocol?
    private var singleInstanceLockFd: Int32 = -1

    private func acquireSingleGUIInstanceLock() -> Bool {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent(".voicedesk")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = (dir as NSString).appendingPathComponent("gui.lock")
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true } // fail open only if home dir is unreadable
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        let pidLine = "\(ProcessInfo.processInfo.processIdentifier)\n"
        ftruncate(fd, 0)
        _ = pidLine.withCString { write(fd, $0, strlen($0)) }
        singleInstanceLockFd = fd
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Pure menu bar agent: no Dock icon, no persistent main window (Spec Section 1 & 2).
        NSApp.setActivationPolicy(.accessory)
        do {
            if try MenuBarSnapshotWriter.writeIfRequested() {
                NSApp.terminate(nil)
                return
            }
        } catch {
            FileHandle.standardError.write(Data("Menu snapshot failed: \(error)\n".utf8))
            exit(1)
        }

        // Single-instance GUI guard via atomic flock (never collides with `--mcp-stdio` subprocesses).
        if !acquireSingleGUIInstanceLock() {
            DistributedNotificationCenter.default().post(name: Self.reactivateNotification, object: nil)
            NSApp.terminate(nil)
            return
        }

        reactivateObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.reactivateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.model.continuousVoiceEnabled && !self.model.isContinuousSessionActive {
                    await self.model.startContinuousSession()
                } else {
                    self.model.resetCapsulePosition()
                }
            }
        }

        menuBarController = MenuBarController(model: model)
        model.startService()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshPermissionsAsync()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = reactivateObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            reactivateObserver = nil
        }
        menuBarController?.invalidate()
        model.shutdown()
        if singleInstanceLockFd >= 0 {
            flock(singleInstanceLockFd, LOCK_UN)
            close(singleInstanceLockFd)
            singleInstanceLockFd = -1
        }
    }
}

/// Launches the pure AppKit menu-bar + top-center Capsule HUD + Click-Through Highlight Overlay app.
enum VoiceDeskGUIApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = VoiceDeskAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
