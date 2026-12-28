import AVFoundation
import AppKit
import Observation
import Speech
import SwiftUI
import VoiceDeskCore

/// Thread-safe coordinator owning the persistent lease-holding connection to the MCP `LocalControlServer`.
/// Holding a persistent socket provides `断连即停`: if VoiceDesk crashes or exits, the MCP gate trips immediately.
final class ControlChannelCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var client: LocalControlClient?
    private var currentPath: String = ""

    func send(
        _ command: ControlCommand,
        socketPath: String
    ) throws -> ControlReply {
        lock.lock()
        defer { lock.unlock() }

        if client == nil || currentPath != socketPath {
            try reconnectLocked(socketPath: socketPath)
        }
        do {
            return try client!.send(command)
        } catch {
            try reconnectLocked(socketPath: socketPath)
            return try client!.send(command)
        }
    }

    private func reconnectLocked(socketPath: String) throws {
        client?.disconnect()
        let c = LocalControlClient()
        try c.connectSocket(at: socketPath)
        client = c
        currentPath = socketPath
    }

    func disconnect() {
        lock.lock()
        defer { lock.unlock() }
        client?.disconnect()
        client = nil
    }
}

/// Thread-safe PCM accumulator for local `sherpa-onnx` recording (resampled to 16kHz mono float).
private final class SherpaPCMRecorderBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples16k: [Float] = []

    func append(buffer: AVAudioPCMBuffer, inputSampleRate: Double) -> Double {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }

        var sum: Float = 0
        for i in 0..<frameLength {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameLength))
        let level = min(1.0, max(0.0, Double(rms) * 8.0))

        let ratio = max(1.0, inputSampleRate / 16_000.0)
        var resampled: [Float] = []
        resampled.reserveCapacity(Int(Double(frameLength) / ratio) + 1)
        var pos = 0.0
        while Int(pos) < frameLength {
            resampled.append(channelData[Int(pos)])
            pos += ratio
        }

        lock.lock()
        if samples16k.count < 16_000 * 60 {
            samples16k.append(contentsOf: resampled)
        }
        lock.unlock()
        return level
    }

    func drainSamples() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let copy = samples16k
        samples16k.removeAll(keepingCapacity: false)
        return copy
    }
}

/// Configurable global push-to-talk hotkey preset (saved in UserDefaults).
enum HotkeyPreset: String, CaseIterable, Identifiable {
    case optionSpace
    case controlSpace
    case optionCommandSpace
    case controlOptionSpace

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .optionSpace: return "⌥ + Space"
        case .controlSpace: return "⌃ + Space"
        case .optionCommandSpace: return "⌥ + ⌘ + Space"
        case .controlOptionSpace: return "⌃ + ⌥ + Space"
        }
    }

    var keyCode: UInt16 { 49 } // Space

    var requiredModifiers: NSEvent.ModifierFlags {
        switch self {
        case .optionSpace: return [.option]
        case .controlSpace: return [.control]
        case .optionCommandSpace: return [.option, .command]
        case .controlOptionSpace: return [.control, .option]
        }
    }

    func matches(event: NSEvent) -> Bool {
        guard event.keyCode == keyCode else { return false }
        let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
        return relevant == requiredModifiers
    }
}

/// 7-state Top-Center Capsule HUD state machine (per Product Interaction Design Spec Section 4).
enum CapsuleState: Equatable {
    case idle
    case listening(handsFree: Bool)
    case thinking
    case executing(summary: String)
    case awaitingConfirmation
    case completed(summary: String)
    case interrupted(reason: String, isWarning: Bool)
    case fallbackInput(reason: String)

    var isActiveWork: Bool {
        switch self {
        case .listening, .thinking, .executing, .awaitingConfirmation:
            return true
        case .idle, .completed, .interrupted, .fallbackInput:
            return false
        }
    }
}

@MainActor
@Observable
final class VoiceDeskViewModel {
    // Service & Hotkey
    var isServiceEnabled: Bool = true
    var hotkeyPreset: HotkeyPreset = {
        if let raw = UserDefaults.standard.string(forKey: "VoiceDesk.hotkeyPreset"),
           let preset = HotkeyPreset(rawValue: raw) {
            return preset
        }
        return .optionSpace
    }()

    // Capsule HUD State Machine
    var capsuleState: CapsuleState = .idle
    var isHoveringCancelZone: Bool = false

    // Engine & Permissions
    var selectedEngine: ASREngineKind = .appleSpeech
    var capabilities: SpeechCapabilityReport = SpeechEngine.probeCapabilities(localeId: "zh-CN")
    var sherpaCapabilities: SherpaCapabilityReport = SherpaASRBridge.probe()
    var axTrusted: Bool = AXProbe.isAccessibilityTrusted()
    var bridgeConnected: Bool = false
    var controlConnected: Bool = false

    // Live Speech (memory-only, cleared immediately on hide)
    var isHoldingToTalk: Bool = false
    var audioLevel: Double = 0.0
    var partialPreviewText: String = ""
    var fallbackDraftText: String = ""

    // Phase 2 Independent Confirmation & Security Policies
    var pendingConfirmation: SideEffectConfirmationRequest?
    var requireSideEffectConfirmation: Bool = false
    var allowVisualCrop: Bool = false
    var allowIsolatedWrite: Bool = true
    var allowIsolatedSearchSubmit: Bool = true

    // Lease State (ZERO session binding — always global `sessionId: "*"`)
    var windowItems: [VisibleWindowSummary] = []
    var leaseActive: Bool = false
    var activeTaskId: String = ""
    var isDelivering: Bool = false

    var controlSocketPath: String = VoiceDeskPaths.controlSocket
    var bridgeSocketPath: String = VoiceDeskPaths.bridgeSocket

    var isSpeechReady: Bool {
        switch selectedEngine {
        case .appleSpeech:
            return capabilities.supportsOnDeviceRecognition
                && capabilities.isAvailable
                && capabilities.authorizationStatus == "authorized"
                && capabilities.microphoneAuthorizationStatus == "authorized"
        case .sherpaOnnx:
            return sherpaCapabilities.isReady
                && capabilities.microphoneAuthorizationStatus == "authorized"
        }
    }

    var micPermissionOK: Bool { capabilities.microphoneAuthorizationStatus == "authorized" }
    var speechPermissionOK: Bool {
        selectedEngine == .sherpaOnnx
            ? sherpaCapabilities.isReady
            : (capabilities.authorizationStatus == "authorized" && capabilities.supportsOnDeviceRecognition && capabilities.isAvailable)
    }

    var onStateChanged: (() -> Void)?

    @ObservationIgnored let gate = CancellationGate()
    @ObservationIgnored private let dualEsc: DualEscDetector
    @ObservationIgnored private let controlCoordinator = ControlChannelCoordinator()
    @ObservationIgnored private var sharedBridgeClient: HostBridgeClient?
    @ObservationIgnored private var sharedBridgePath: String = ""
    @ObservationIgnored private var controlSubscriber: LocalControlEventSubscriber?
    @ObservationIgnored let capsuleController = CapsuleHUDController()
    @ObservationIgnored let highlightOverlay = HighlightOverlayController()

    @ObservationIgnored private var cachedSpeechRecognizer: SFSpeechRecognizer?
    @ObservationIgnored private var leaseAllowedWindowIds: Set<Int> = []
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var sherpaBuffer: SherpaPCMRecorderBuffer?
    @ObservationIgnored private var finishTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var autoHideTimer: Timer?
    @ObservationIgnored private var toastGeneration: UInt64 = 0
    @ObservationIgnored private var isRequestingPermissions: Bool = false
    @ObservationIgnored private var thinkingFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var lastOverlayTimestamp: UInt64 = 0
    @ObservationIgnored private var lastMouseLocation: NSPoint?

    // Event monitors (torn down cleanly when paused or exiting)
    @ObservationIgnored private var localKeyDownMonitor: Any?
    @ObservationIgnored private var localKeyUpMonitor: Any?
    @ObservationIgnored private var localFlagsMonitor: Any?
    @ObservationIgnored private var globalKeyDownMonitor: Any?
    @ObservationIgnored private var globalKeyUpMonitor: Any?
    @ObservationIgnored private var globalFlagsMonitor: Any?
    @ObservationIgnored private var globalMouseMonitor: Any?
    @ObservationIgnored private var hotkeyCurrentlyHeld: Bool = false
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?

    init() {
        self.dualEsc = DualEscDetector(gate: gate, maxIntervalMs: 300)
    }

    private func activeBridgeClient() -> HostBridgeClient {
        if let existing = sharedBridgeClient, sharedBridgePath == bridgeSocketPath {
            return existing
        }
        sharedBridgeClient?.disconnect()
        let client = HostBridgeClient(socketPath: bridgeSocketPath)
        sharedBridgeClient = client
        sharedBridgePath = bridgeSocketPath
        return client
    }

    private func installSystemObservers() {
        removeSystemObservers()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isServiceEnabled else { return }
                self.refreshPermissionsAsync()
                await self.probeConnections()
                _ = await self.ensureDefaultGlobalLease()
            }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.highlightOverlay.hide()
                if self.capsuleState != .idle {
                    self.syncCapsuleUI()
                }
            }
        }
    }

    private func removeSystemObservers() {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
    }

    // MARK: - Service Lifecycle (Enable / Pause / Shutdown)

    func startService() {
        isServiceEnabled = true
        refreshPermissionsAsync()
        refreshWindows()
        if selectedEngine == .appleSpeech, cachedSpeechRecognizer == nil {
            cachedSpeechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        }
        installMonitors()
        installSystemObservers()
        startEventPushAndReconcile()
        Task {
            await probeConnections()
            _ = await ensureDefaultGlobalLease()
            onStateChanged?()
        }
        onStateChanged?()
    }

    func pauseService() {
        isServiceEnabled = false
        cancelAutoHide()
        thinkingFallbackTask?.cancel()
        thinkingFallbackTask = nil
        cancelRecordingIfActive()
        triggerImmediateStop(reason: .userStopButton, showHUD: false)
        removeMonitors()
        removeSystemObservers()
        controlSubscriber?.stop()
        controlSubscriber = nil
        cachedSpeechRecognizer = nil
        sharedBridgeClient?.disconnect()
        sharedBridgeClient = nil
        pollTask?.cancel()
        pollTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        leaseAllowedWindowIds.removeAll()
        transitionToIdle()
        onStateChanged?()
    }

    func toggleService() {
        if isServiceEnabled {
            pauseService()
        } else {
            startService()
        }
    }

    func setHotkeyPreset(_ preset: HotkeyPreset) {
        hotkeyPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "VoiceDesk.hotkeyPreset")
        onStateChanged?()
    }

    func shutdown() {
        cancelAutoHide()
        thinkingFallbackTask?.cancel()
        heartbeatTask?.cancel()
        pollTask?.cancel()
        finishTimeoutTask?.cancel()
        removeSystemObservers()
        controlSubscriber?.stop()
        controlSubscriber = nil
        cachedSpeechRecognizer = nil
        sharedBridgeClient?.disconnect()
        sharedBridgeClient = nil
        cancelRecordingIfActive()
        removeMonitors()
        highlightOverlay.hide()
        capsuleController.hide()
        let coord = controlCoordinator
        let cPath = controlSocketPath
        Task.detached {
            _ = try? coord.send(ControlCommand(op: "cancel", reason: .userStopButton), socketPath: cPath)
            coord.disconnect()
        }
    }

    // MARK: - Capsule Presentation & State Transitions

    func syncCapsuleUI() {
        switch capsuleState {
        case .idle:
            partialPreviewText = ""
            isHoveringCancelZone = false
            highlightOverlay.hide()
            capsuleController.hide()

        case .listening:
            highlightOverlay.hide()
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: 400, height: 68),
                allowKeyForInput: false
            )

        case .thinking:
            highlightOverlay.hide()
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: 280, height: 48),
                allowKeyForInput: false
            )

        case .executing:
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: 340, height: 50),
                allowKeyForInput: false
            )

        case .awaitingConfirmation:
            // Expand smoothly into independent confirmation card (allows click focus so user can hand-click Confirm).
            if let frame = pendingConfirmation?.targetFrame {
                highlightOverlay.show(targetFrameQuartz: frame.cgRect, isAmber: true)
            }
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: 430, height: 224),
                allowKeyForInput: true
            )

        case .completed:
            highlightOverlay.hide()
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: 328, height: 48),
                allowKeyForInput: false
            )
            scheduleAutoHide(afterSeconds: 2.0)

        case .interrupted(let reason, _):
            highlightOverlay.hide()
            let width: CGFloat = reason.contains("权限") ? 420 : 368
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: width, height: 50),
                allowKeyForInput: false
            )
            scheduleAutoHide(afterSeconds: 2.5)

        case .fallbackInput:
            cancelAutoHide()
            highlightOverlay.hide()
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: CGSize(width: 430, height: 126),
                allowKeyForInput: true
            )
        }
        onStateChanged?()
    }

    func transitionToIdle() {
        cancelAutoHide()
        thinkingFallbackTask?.cancel()
        capsuleState = .idle
        syncCapsuleUI()
    }

    private func cancelAutoHide() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        toastGeneration &+= 1
    }

    private func scheduleAutoHide(afterSeconds seconds: Double) {
        cancelAutoHide()
        let gen = toastGeneration
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.toastGeneration == gen else { return }
                switch self.capsuleState {
                case .completed, .interrupted:
                    self.transitionToIdle()
                default:
                    break
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoHideTimer = timer
    }

    // MARK: - Permissions & Connections

    func refreshPermissions() {
        capabilities = SpeechEngine.probeCapabilities(localeId: "zh-CN")
        sherpaCapabilities = SherpaASRBridge.probe()
        axTrusted = AXProbe.isAccessibilityTrusted()
        onStateChanged?()
    }

    func refreshPermissionsAsync() {
        Task.detached(priority: .utility) { [weak self] in
            let cap = SpeechEngine.probeCapabilities(localeId: "zh-CN")
            let sherpa = SherpaASRBridge.probe()
            let ax = AXProbe.isAccessibilityTrusted()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.capabilities = cap
                self.sherpaCapabilities = sherpa
                self.axTrusted = ax
                self.onStateChanged?()
            }
        }
    }

    func refreshWindows() {
        let ownPid = getpid()
        windowItems = AXProbe.listStandardWindows(limit: 60).filter { $0.ownerPid != ownPid }
    }

    func probeConnections() async {
        let client = activeBridgeClient()
        let cPath = controlSocketPath
        let coord = controlCoordinator
        async let bridgeStatus: Bool = {
            do {
                let s = try await Task.detached { try client.status() }.value
                return s.bridgeReachable
            } catch { return false }
        }()
        let ctrlReply: ControlReply? = try? await Task.detached {
            try coord.send(ControlCommand(op: "status"), socketPath: cPath)
        }.value
        bridgeConnected = await bridgeStatus
        controlConnected = ctrlReply?.ok ?? false
        if let ctrlReply {
            applyControlReply(ctrlReply)
        }
        onStateChanged?()
    }

    /// Instant event push over Unix socket (< 2ms UI/overlay latency) paired with a 2s low-frequency reconciliation heartbeat.
    private func startEventPushAndReconcile() {
        controlSubscriber?.stop()
        let sub = LocalControlEventSubscriber(socketPath: controlSocketPath) { [weak self] reply in
            Task { @MainActor [weak self] in
                guard let self, self.isServiceEnabled else { return }
                self.controlConnected = true
                self.applyControlReply(reply)
            }
        }
        controlSubscriber = sub
        sub.start()

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2000))
                if Task.isCancelled { break }
                guard let self, self.isServiceEnabled else { continue }
                let cPath = self.controlSocketPath
                let coord = self.controlCoordinator
                if let reply = try? await Task.detached(operation: {
                    try coord.send(ControlCommand(op: "status"), socketPath: cPath)
                }).value {
                    self.controlConnected = true
                    self.applyControlReply(reply)
                }
            }
        }
    }

    private func applyControlReply(_ reply: ControlReply) {
        if let req = reply.pendingConfirmation {
            pendingConfirmation = req
            thinkingFallbackTask?.cancel()
            if capsuleState != .awaitingConfirmation {
                cancelAutoHide()
                capsuleState = .awaitingConfirmation
                syncCapsuleUI()
            } else if let frame = req.targetFrame {
                highlightOverlay.show(targetFrameQuartz: frame.cgRect, isAmber: true)
            }
            return
        }

        // Clear stale confirmation if server cleared it.
        if pendingConfirmation != nil {
            pendingConfirmation = nil
        }

        guard let overlay = reply.overlayState, overlay.updatedAtUptimeNs != lastOverlayTimestamp else {
            return
        }
        lastOverlayTimestamp = overlay.updatedAtUptimeNs

        // Do not clobber active voice recording or fallback text entry.
        if case .listening = capsuleState { return }
        if case .fallbackInput = capsuleState { return }

        switch overlay.phase {
        case .idle:
            break
        case .executing:
            cancelAutoHide()
            thinkingFallbackTask?.cancel()
            capsuleState = .executing(summary: overlay.summary ?? "正在执行…")
            if let rect = overlay.targetFrame {
                highlightOverlay.show(targetFrameQuartz: rect.cgRect, isAmber: overlay.isAmber)
            } else {
                highlightOverlay.hide()
            }
            syncCapsuleUI()
        case .awaitingConfirmation:
            break
        case .completed:
            thinkingFallbackTask?.cancel()
            highlightOverlay.hide()
            capsuleState = .completed(summary: overlay.summary ?? "已执行并验真")
            syncCapsuleUI()
        case .interrupted:
            thinkingFallbackTask?.cancel()
            highlightOverlay.hide()
            capsuleState = .interrupted(reason: overlay.summary ?? "已中断执行", isWarning: true)
            syncCapsuleUI()
        }
    }

    func requestPermissions() async {
        guard !isRequestingPermissions else { return }
        isRequestingPermissions = true
        defer { isRequestingPermissions = false }
        // Bring this .accessory app forward briefly so macOS does not bury the TCC dialog behind other windows.
        NSApp.activate(ignoringOtherApps: true)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = await SpeechEngine.requestSpeechAuthorization()
        refreshPermissions()
        if micPermissionOK && speechPermissionOK,
           case .interrupted(let reason, _) = capsuleState,
           reason.contains("权限") {
            transitionToIdle()
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openDictationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.keyboard?Dictation") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Global Hotkey, Esc Cancel, Dual-Esc & Human Takeover Monitors

    func installMonitors() {
        removeMonitors()

        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let ts = DispatchTime.now().uptimeNanoseconds
            let keyCode = event.keyCode
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isServiceEnabled else { return false }
                if keyCode == 53 {
                    return self.handleEscPress(at: ts)
                }
                if !isRepeat && self.hotkeyPreset.matches(event: event) && !self.hotkeyCurrentlyHeld {
                    self.hotkeyCurrentlyHeld = true
                    self.beginPushToTalk(handsFree: false)
                    return true
                }
                return false
            }
            return consumed ? nil : event
        }

        localKeyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld, keyCode == self.hotkeyPreset.keyCode else { return }
                self.hotkeyCurrentlyHeld = false
                self.handlePushToTalkRelease()
            }
            return event
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld else { return }
                let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
                if !relevant.contains(self.hotkeyPreset.requiredModifiers) {
                    self.hotkeyCurrentlyHeld = false
                    self.handlePushToTalkRelease()
                }
            }
            return event
        }

        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let ts = DispatchTime.now().uptimeNanoseconds
            let keyCode = event.keyCode
            let isRepeat = event.isARepeat
            MainActor.assumeIsolated {
                guard let self, self.isServiceEnabled else { return }
                if keyCode == 53 {
                    _ = self.handleEscPress(at: ts)
                    return
                }
                if !isRepeat && self.hotkeyPreset.matches(event: event) && !self.hotkeyCurrentlyHeld {
                    self.hotkeyCurrentlyHeld = true
                    self.beginPushToTalk(handsFree: false)
                    return
                }
                // Human keyboard takeover during active execution (not during confirmation or listening).
                if case .executing = self.capsuleState {
                    self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                }
            }
        }

        globalKeyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld, keyCode == self.hotkeyPreset.keyCode else { return }
                self.hotkeyCurrentlyHeld = false
                self.handlePushToTalkRelease()
            }
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld else { return }
                let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
                if !relevant.contains(self.hotkeyPreset.requiredModifiers) {
                    self.hotkeyCurrentlyHeld = false
                    self.handlePushToTalkRelease()
                }
            }
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .mouseMoved]) { [weak self] event in
            let evType = event.type
            let isSynthetic = (event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.userDataMagic)
            MainActor.assumeIsolated {
                guard let self, self.isServiceEnabled else { return }
                if isSynthetic {
                    // Ignore VoiceDesk's own synthetic CGEvent clicks/scrolls so Phase 2/3 actions don't self-interrupt.
                    self.lastMouseLocation = NSEvent.mouseLocation
                    return
                }
                if case .listening = self.capsuleState {
                    self.isHoveringCancelZone = self.capsuleController.isMouseInCancelZone()
                    return
                }
                let loc = NSEvent.mouseLocation
                // Dismiss transient toast capsules immediately when the user clicks anywhere outside them.
                if evType == .leftMouseDown || evType == .rightMouseDown {
                    switch self.capsuleState {
                    case .interrupted, .completed:
                        if let frame = self.capsuleController.currentFrame, !frame.contains(loc) {
                            self.transitionToIdle()
                        }
                        return
                    default:
                        break
                    }
                }
                // Human mouse takeover during active execution: click anywhere outside the capsule, or large mouse movement (> 45pt).
                guard case .executing = self.capsuleState else {
                    self.lastMouseLocation = loc
                    return
                }
                if let frame = self.capsuleController.currentFrame, frame.contains(loc) {
                    return // Clicking Stop inside capsule is handled by the button itself.
                }
                if evType == .leftMouseDown || evType == .rightMouseDown {
                    self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                    return
                }
                if evType == .mouseMoved {
                    if let prev = self.lastMouseLocation {
                        let dist = hypot(loc.x - prev.x, loc.y - prev.y)
                        if dist > 45.0 {
                            self.lastMouseLocation = loc
                            self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                        }
                    } else {
                        self.lastMouseLocation = loc
                    }
                }
            }
        }
    }

    func removeMonitors() {
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }
        if let m = localKeyUpMonitor { NSEvent.removeMonitor(m); localKeyUpMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = globalKeyUpMonitor { NSEvent.removeMonitor(m); globalKeyUpMonitor = nil }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        hotkeyCurrentlyHeld = false
    }

    @discardableResult
    func handleEscPress(at uptimeNs: UInt64) -> Bool {
        // Single Esc while listening immediately discards audio and hides capsule (Spec Section 3).
        if case .listening = capsuleState {
            hotkeyCurrentlyHeld = false
            cancelRecordingIfActive()
            transitionToIdle()
            return true
        }
        if case .fallbackInput = capsuleState {
            fallbackDraftText = ""
            transitionToIdle()
            return true
        }
        if case .interrupted = capsuleState {
            transitionToIdle()
            return true
        }
        if case .completed = capsuleState {
            transitionToIdle()
            return true
        }
        // Double Esc within 300ms during thinking/executing/awaitingConfirmation immediately trips gate (Spec Section 5).
        let res = dualEsc.recordEscPress(at: uptimeNs)
        if res.triggered {
            triggerImmediateStop(reason: .dualEsc, showHUD: true)
            return true
        }
        return false
    }

    func triggerImmediateStop(reason: StopReason = .userStopButton, showHUD: Bool = true) {
        _ = gate.trip(reason: reason)
        cancelRecordingIfActive()
        leaseActive = false
        pendingConfirmation = nil
        heartbeatTask?.cancel()
        highlightOverlay.hide()
        sendRemoteStop(reason: reason, cancelBridgeSession: true)

        if showHUD {
            let text: String
            switch reason {
            case .humanInputTakeover: text = "已由用户接管暂停"
            case .dualEsc: text = "已双 Esc 中断执行"
            case .voiceStopKeyword: text = "已语音「停」中断"
            default: text = "已停止执行"
            }
            capsuleState = .interrupted(reason: text, isWarning: false)
            syncCapsuleUI()
        }
    }

    private func sendRemoteStop(reason: StopReason, cancelBridgeSession: Bool) {
        let cPath = controlSocketPath
        let client = activeBridgeClient()
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(ControlCommand(op: "cancel", reason: reason), socketPath: cPath)
            if cancelBridgeSession {
                _ = try? client.cancelSession(sessionId: nil)
            }
        }
    }

    // MARK: - Phase 2 Confirmation Actions

    func approvePendingConfirmation() async {
        guard let req = pendingConfirmation else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        let cPath = controlSocketPath
        let coord = controlCoordinator
        do {
            let reply = try await Task.detached {
                try coord.send(ControlCommand(
                    op: "approve_confirmation",
                    confirmationId: req.confirmationId,
                    planHash: req.planHash
                ), socketPath: cPath)
            }.value
            pendingConfirmation = reply.pendingConfirmation
            if reply.ok {
                capsuleState = .executing(summary: "正在执行已确认动作…")
                syncCapsuleUI()
            } else {
                capsuleState = .interrupted(reason: "目标窗口已变化，确认已失效，请重来", isWarning: true)
                syncCapsuleUI()
            }
        } catch {
            pendingConfirmation = nil
            capsuleState = .interrupted(reason: "MCP 连接已断开", isWarning: true)
            syncCapsuleUI()
        }
    }

    func rejectPendingConfirmation() async {
        guard let req = pendingConfirmation else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        let cPath = controlSocketPath
        let coord = controlCoordinator
        do {
            let reply = try await Task.detached {
                try coord.send(ControlCommand(
                    op: "reject_confirmation",
                    confirmationId: req.confirmationId
                ), socketPath: cPath)
            }.value
            pendingConfirmation = reply.pendingConfirmation
        } catch {
            pendingConfirmation = nil
        }
        capsuleState = .interrupted(reason: "已取消该高危操作", isWarning: false)
        syncCapsuleUI()
    }

    // MARK: - Global Lease & DSH Delivery (Zero Session Binding)

    @discardableResult
    func ensureDefaultGlobalLease() async -> Bool {
        refreshWindows()
        let ids = windowItems.map(\.windowId)
        guard !ids.isEmpty else { return false }

        let taskId = "task-" + UUID().uuidString.prefix(8).lowercased()
        let cPath = controlSocketPath
        let coord = controlCoordinator
        let allowWrite = allowIsolatedWrite
        let allowSearch = allowIsolatedSearchSubmit
        let allowCrop = allowVisualCrop
        let requireConfirm = requireSideEffectConfirmation
        do {
            let reply = try await Task.detached {
                try coord.send(ControlCommand(
                    op: "grant_lease",
                    taskId: taskId,
                    sessionId: "*",
                    allowedWindowIds: ids,
                    allowIsolatedWrite: allowWrite,
                    allowIsolatedSearchSubmit: allowSearch,
                    allowVisualCrop: allowCrop,
                    requireSideEffectConfirmation: requireConfirm,
                    ttlMs: 15_000
                ), socketPath: cPath)
            }.value
            if reply.ok && reply.gate.isDispatchOpen {
                activeTaskId = taskId
                leaseActive = true
                leaseAllowedWindowIds = Set(ids)
                controlConnected = true
                startHeartbeat()
                return true
            }
            leaseActive = false
            leaseAllowedWindowIds.removeAll()
            return false
        } catch {
            leaseActive = false
            leaseAllowedWindowIds.removeAll()
            controlConnected = false
            return false
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(4000))
                if Task.isCancelled { break }
                guard let self, self.leaseActive, !self.activeTaskId.isEmpty else { return }
                let taskId = self.activeTaskId
                let cPath = self.controlSocketPath
                let coord = self.controlCoordinator
                if let reply = try? await Task.detached(operation: {
                    try coord.send(ControlCommand(op: "renew_lease", taskId: taskId, sessionId: "*", ttlMs: 15_000), socketPath: cPath)
                }).value {
                    if !reply.ok || !reply.gate.isDispatchOpen {
                        self.leaseActive = false
                        self.leaseAllowedWindowIds.removeAll()
                    }
                } else {
                    self.leaseActive = false
                    self.leaseAllowedWindowIds.removeAll()
                    self.controlConnected = false
                }
            }
        }
    }

    private func frontmostNonSelfWindowId() -> Int? {
        let ownPid = getpid()
        return AXProbe.listStandardWindows(limit: 8).first(where: { $0.ownerPid != ownPid })?.windowId
    }

    func deliverTextToDSH(_ rawText: String) async {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isDelivering else {
            transitionToIdle()
            return
        }
        isDelivering = true
        defer { isDelivering = false }

        cancelAutoHide()
        capsuleState = .thinking
        syncCapsuleUI()

        // Reuse the active lease only if it is open and already covers the current frontmost window.
        let frontWin = frontmostNonSelfWindowId()
        let canReuseLease = leaseActive && !activeTaskId.isEmpty && (frontWin == nil || leaseAllowedWindowIds.contains(frontWin!))
        if !canReuseLease {
            _ = await ensureDefaultGlobalLease()
        }

        let taskId = activeTaskId.isEmpty ? nil : activeTaskId
        let client = activeBridgeClient()
        let requestId = UUID().uuidString
        do {
            _ = try await Task.detached {
                try client.bindAndPrompt(
                    sessionId: nil, // Always targets DSH current active session
                    requestId: requestId,
                    text: text,
                    taskId: taskId,
                    delivery: "queue",
                    ttlMs: 120_000
                )
            }.value
            bridgeConnected = true
            fallbackDraftText = ""
            // Stay in `.thinking` while DSH plans; if no MCP execution event arrives within 6 s (e.g. pure text reply), settle cleanly.
            thinkingFallbackTask?.cancel()
            thinkingFallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(6000))
                guard let self, !Task.isCancelled else { return }
                if case .thinking = self.capsuleState {
                    self.capsuleState = .completed(summary: "已投递给 DSH 当前会话")
                    self.syncCapsuleUI()
                }
            }
        } catch {
            bridgeConnected = false
            fallbackDraftText = text
            capsuleState = .fallbackInput(reason: "未连接到 DSH Bridge，可编辑后手动重试（绝不模拟回车或写剪贴板）")
            syncCapsuleUI()
        }
    }

    // MARK: - Push-to-Talk Local Speech (zh-CN, Strictly On-Device)

    func triggerSpeakFromMenuBar() {
        guard isServiceEnabled else { return }
        if isHoldingToTalk {
            finishPushToTalk()
        } else {
            beginPushToTalk(handsFree: true)
        }
    }

    func beginPushToTalk(handsFree: Bool = false) {
        guard isServiceEnabled, !isHoldingToTalk else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        cancelAutoHide()

        // Pressing talk key immediately pauses any in-flight MCP dispatch (Spec Section 5).
        _ = gate.trip(reason: .pushToTalkInterrupt)
        leaseActive = false
        leaseAllowedWindowIds.removeAll()
        heartbeatTask?.cancel()
        let cPath = controlSocketPath
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(ControlCommand(op: "pause_ptt", reason: .pushToTalkInterrupt), socketPath: cPath)
        }

        // Avoid blocking main thread on hotkey press when permissions are already cached as ready.
        if !isSpeechReady {
            refreshPermissions()
        } else {
            refreshPermissionsAsync()
        }

        if selectedEngine == .sherpaOnnx {
            beginSherpaRecording(handsFree: handsFree)
            return
        }

        if capabilities.authorizationStatus == "notDetermined"
            || capabilities.microphoneAuthorizationStatus == "notDetermined" {
            Task { await requestPermissions() }
            capsuleState = .interrupted(reason: "请先授予麦克风与语音识别权限", isWarning: true)
            syncCapsuleUI()
            return
        }

        guard capabilities.authorizationStatus == "authorized",
              capabilities.microphoneAuthorizationStatus == "authorized" else {
            capsuleState = .fallbackInput(reason: "缺少麦克风或语音权限，已切文字降级（绝不切云端）")
            syncCapsuleUI()
            return
        }

        let recognizer = cachedSpeechRecognizer ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        cachedSpeechRecognizer = recognizer
        guard capabilities.isAvailable, capabilities.supportsOnDeviceRecognition,
              let recognizer,
              recognizer.supportsOnDeviceRecognition else {
            capsuleState = .fallbackInput(reason: "本机离线中文听写不可用，已切文字降级（绝不切云端）")
            syncCapsuleUI()
            return
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true

        final class AudioBufferTapForwarder: @unchecked Sendable {
            let request: SFSpeechAudioBufferRecognitionRequest
            let onLevel: @Sendable (Double) -> Void
            init(_ request: SFSpeechAudioBufferRecognitionRequest, onLevel: @escaping @Sendable (Double) -> Void) {
                self.request = request
                self.onLevel = onLevel
            }
            func append(_ buffer: AVAudioPCMBuffer) {
                request.append(buffer)
                guard let channelData = buffer.floatChannelData?[0] else { return }
                let frameLength = Int(buffer.frameLength)
                guard frameLength > 0 else { return }
                var sum: Float = 0
                for i in 0..<frameLength {
                    let s = channelData[i]
                    sum += s * s
                }
                let rms = sqrt(sum / Float(frameLength))
                onLevel(min(1.0, max(0.0, Double(rms) * 8.0)))
            }
        }
        let tapForwarder = AudioBufferTapForwarder(request) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.isHoldingToTalk else { return }
                self.audioLevel = self.audioLevel * 0.5 + level * 0.5
            }
        }
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            tapForwarder.append(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            capsuleState = .fallbackInput(reason: "麦克风启动失败，已切文字降级")
            syncCapsuleUI()
            return
        }

        self.audioEngine = engine
        self.recognitionRequest = request
        self.partialPreviewText = ""
        self.audioLevel = 0.1
        self.isHoldingToTalk = true
        self.isHoveringCancelZone = false
        self.capsuleState = .listening(handsFree: handsFree)
        self.syncCapsuleUI()

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errDesc = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let text, !text.isEmpty {
                    if LocalStopPhraseMatcher.isStopCommand(text) {
                        self.triggerImmediateStop(reason: .voiceStopKeyword, showHUD: true)
                        return
                    }
                    let resolved = SpeechEngine.resolveSelfCorrection(text)
                    self.partialPreviewText = resolved
                    if isFinal {
                        self.finishTimeoutTask?.cancel()
                        self.teardownAudio(cancelTask: false)
                        Task { await self.deliverTextToDSH(resolved) }
                    }
                }
                if let errDesc, !isFinal {
                    self.finishTimeoutTask?.cancel()
                    self.teardownAudio(cancelTask: true)
                    self.capsuleState = .fallbackInput(reason: "离线识别中断（\(errDesc)），可改用文字提交")
                    self.syncCapsuleUI()
                }
            }
        }
    }

    private func beginSherpaRecording(handsFree: Bool) {
        guard capabilities.microphoneAuthorizationStatus == "authorized" else {
            capsuleState = .fallbackInput(reason: "缺少麦克风权限，已切文字降级")
            syncCapsuleUI()
            return
        }
        guard sherpaCapabilities.isReady else {
            capsuleState = .fallbackInput(reason: "sherpa-onnx 离线引擎未就绪，已切文字降级")
            syncCapsuleUI()
            return
        }

        let engine = AVAudioEngine()
        let pcmBuf = SherpaPCMRecorderBuffer()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        let sampleRate = format.sampleRate

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            let level = pcmBuf.append(buffer: buffer, inputSampleRate: sampleRate)
            Task { @MainActor [weak self] in
                guard let self, self.isHoldingToTalk else { return }
                self.audioLevel = self.audioLevel * 0.5 + level * 0.5
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            capsuleState = .fallbackInput(reason: "麦克风启动失败，已切文字降级")
            syncCapsuleUI()
            return
        }

        self.audioEngine = engine
        self.sherpaBuffer = pcmBuf
        self.partialPreviewText = "正在本地录音（sherpa-onnx）…"
        self.audioLevel = 0.1
        self.isHoldingToTalk = true
        self.isHoveringCancelZone = false
        self.capsuleState = .listening(handsFree: handsFree)
        self.syncCapsuleUI()
    }

    func handlePushToTalkRelease() {
        guard isHoldingToTalk else { return }
        if capsuleController.isMouseInCancelZone() || isHoveringCancelZone {
            cancelRecordingIfActive()
            transitionToIdle()
            return
        }
        finishPushToTalk()
    }

    func finishPushToTalk() {
        guard isHoldingToTalk else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        isHoldingToTalk = false
        audioLevel = 0.0
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil

        if selectedEngine == .sherpaOnnx {
            let samples = sherpaBuffer?.drainSamples() ?? []
            sherpaBuffer = nil
            capsuleState = .thinking
            syncCapsuleUI()
            Task {
                let res: Result<String, ExecutionErrorCode> = await Task.detached {
                    guard let wavUrl = SherpaASRBridge.writeMono16kWav(samples: samples) else {
                        return .failure(.asrUnavailable)
                    }
                    defer { try? FileManager.default.removeItem(at: wavUrl) }
                    return SherpaASRBridge.transcribeWav(wavPath: wavUrl.path)
                }.value
                switch res {
                case .success(let text):
                    if LocalStopPhraseMatcher.isStopCommand(text) {
                        triggerImmediateStop(reason: .voiceStopKeyword, showHUD: true)
                        return
                    }
                    await deliverTextToDSH(text)
                case .failure:
                    capsuleState = .fallbackInput(reason: "sherpa-onnx 转写失败，已切文字降级")
                    syncCapsuleUI()
                }
            }
            return
        }

        recognitionRequest?.endAudio()
        let latestPartial = partialPreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        capsuleState = .thinking
        syncCapsuleUI()

        finishTimeoutTask?.cancel()
        finishTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, !Task.isCancelled else { return }
            if self.recognitionTask != nil {
                self.teardownAudio(cancelTask: true)
                if !latestPartial.isEmpty {
                    await self.deliverTextToDSH(latestPartial)
                } else {
                    self.transitionToIdle()
                }
            }
        }
    }

    func cancelRecordingIfActive() {
        guard isHoldingToTalk || recognitionTask != nil || audioEngine != nil || sherpaBuffer != nil else { return }
        partialPreviewText = ""
        sherpaBuffer = nil
        finishTimeoutTask?.cancel()
        teardownAudio(cancelTask: true)
    }

    private func teardownAudio(cancelTask: Bool) {
        isHoldingToTalk = false
        audioLevel = 0.0
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if cancelTask {
            recognitionTask?.cancel()
        }
        recognitionTask = nil
    }
}

// MARK: - Top-Center Capsule HUD SwiftUI View (7-State Machine)

private struct CapsuleHUDView: View {
    @Bindable var model: VoiceDeskViewModel

    var body: some View {
        Group {
            switch model.capsuleState {
            case .idle:
                EmptyView()
            case .listening(let handsFree):
                listeningView(handsFree: handsFree)
            case .thinking:
                thinkingView
            case .executing(let summary):
                executingView(summary: summary)
            case .awaitingConfirmation:
                confirmationCardView
            case .completed(let summary):
                completedView(summary: summary)
            case .interrupted(let reason, let isWarning):
                interruptedView(reason: reason, isWarning: isWarning)
            case .fallbackInput(let reason):
                fallbackInputView(reason: reason)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: isExpandedCard ? 18 : 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: isExpandedCard ? 18 : 24, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isExpandedCard ? 1.4 : 1.0)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: isExpandedCard ? 18 : 24, style: .continuous))
        .padding(4)
    }

    private var isExpandedCard: Bool {
        switch model.capsuleState {
        case .awaitingConfirmation, .fallbackInput: return true
        default: return false
        }
    }

    private var borderColor: Color {
        switch model.capsuleState {
        case .listening: return Color.accentColor.opacity(0.45)
        case .awaitingConfirmation: return Color.orange.opacity(0.70)
        case .completed: return Color.green.opacity(0.45)
        case .interrupted(_, let warn): return warn ? Color.orange.opacity(0.45) : Color.primary.opacity(0.14)
        default: return Color.primary.opacity(0.14)
        }
    }

    // 1. Listening Capsule
    private func listeningView(handsFree: Bool) -> some View {
        HStack(spacing: 12) {
            waveformBars
                .frame(width: 28, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.partialPreviewText.isEmpty ? "正在聆听（松手发送 · Esc 取消）…" : model.partialPreviewText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.partialPreviewText.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if handsFree {
                Button {
                    model.finishPushToTalk()
                } label: {
                    Text("发送")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            }

            Button {
                model.cancelRecordingIfActive()
                model.transitionToIdle()
            } label: {
                Text("取消")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(model.isHoveringCancelZone ? Color.white : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(model.isHoveringCancelZone ? Color.red : Color.primary.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 392, height: 60)
    }

    private var waveformBars: some View {
        let lvl = max(0.15, model.audioLevel)
        let heights: [CGFloat] = [
            CGFloat(6 + lvl * 12),
            CGFloat(10 + lvl * 14),
            CGFloat(14 + lvl * 10),
            CGFloat(8 + lvl * 13)
        ]
        return HStack(spacing: 3) {
            ForEach(0..<4, id: \.self) { i in
                Capsule()
                    .fill(Color.red.gradient)
                    .frame(width: 3.5, height: min(22, heights[i]))
                    .animation(.easeOut(duration: 0.08), value: model.audioLevel)
            }
        }
    }

    // 2. Thinking Capsule
    private var thinkingView: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("正在规划…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
            Spacer()
            stopPillButton
        }
        .padding(.horizontal, 16)
        .frame(width: 272, height: 40)
    }

    // 3. Executing Capsule
    private func executingView(summary: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.pulse)
            Text(summary)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            stopPillButton
        }
        .padding(.horizontal, 16)
        .frame(width: 332, height: 42)
    }

    private var stopPillButton: some View {
        Button {
            model.triggerImmediateStop(reason: .userStopButton, showHUD: true)
        } label: {
            Text("停止")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.red))
        }
        .buttonStyle(.plain)
    }

    // 4. Phase 2 Independent Confirmation Card (Expanded downward from capsule)
    private var confirmationCardView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text("高危操作需独立确认")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let hash = model.pendingConfirmation?.planHash {
                    Text("#\(hash.prefix(8))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                }
            }

            if let req = model.pendingConfirmation {
                VStack(alignment: .leading, spacing: 5) {
                    let appWindow = [req.appName, req.windowTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    confirmRow("目标窗口", appWindow.isEmpty ? req.targetSummary : appWindow)
                    confirmRow("动作类型", req.actionTypeLabel ?? req.actionSummary)
                    confirmRow("操作内容", req.contentPreview)
                    confirmRow("执行后果", req.consequence)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await model.approvePendingConfirmation() }
                } label: {
                    Text("确认执行")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await model.rejectPendingConfirmation() }
                } label: {
                    Text("取消")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.primary.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 422)
    }

    private func confirmRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: 52, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(Color.primary)
                .lineLimit(2)
        }
    }

    // 5. Completed Capsule
    private func completedView(summary: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.green)
            Text(summary)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                model.transitionToIdle()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(width: 320, height: 40)
        .contentShape(Rectangle())
        .onTapGesture {
            model.transitionToIdle()
        }
    }

    // 6. Interrupted / Error Capsule
    private func interruptedView(reason: String, isWarning: Bool) -> some View {
        let isPermissionPrompt = reason.contains("权限")
        return HStack(spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.circle.fill" : "pause.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isWarning ? Color.orange : Color.secondary)
            Text(reason)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if isPermissionPrompt {
                Button {
                    model.openMicrophoneSettings()
                    model.transitionToIdle()
                } label: {
                    Text("去设置")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(.plain)
            }
            Button {
                model.transitionToIdle()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(width: isPermissionPrompt ? 412 : 360, height: 42)
        .contentShape(Rectangle())
        .onTapGesture {
            model.transitionToIdle()
        }
    }

    // 7. Fallback Manual Text Input Capsule (only when offline ASR or DSH Bridge is unavailable)
    private func fallbackInputView(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "keyboard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    model.fallbackDraftText = ""
                    model.transitionToIdle()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                TextField("输入指令并手动提交给 DSH 当前会话…", text: $model.fallbackDraftText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .onSubmit {
                        let txt = model.fallbackDraftText
                        Task { await model.deliverTextToDSH(txt) }
                    }

                Button("提交") {
                    let txt = model.fallbackDraftText
                    Task { await model.deliverTextToDSH(txt) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.fallbackDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 422)
    }
}

// MARK: - Control Layer: Modern Control Center Popover (Zero Dock Icon, Zero Persistent Window, Zero Session Binding)

private struct MenuBarPopoverView: View {
    @Bindable var model: VoiceDeskViewModel
    let onClose: () -> Void
    let onQuit: () -> Void

    @State private var isHoveringSpeak = false
    @State private var isHoveringQuit = false
    @State private var isRefreshing = false

    private let hotkeyColumns = [
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7)
    ]

    var body: some View {
        VStack(spacing: 12) {
            headerSection
            speakHeroButton
            permissionsSection
            hotkeySection
            settingsCard
            footerBar
        }
        .padding(14)
        .frame(width: 316)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: model.isServiceEnabled)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: model.isHoldingToTalk)
        .animation(.easeOut(duration: 0.16), value: model.hotkeyPreset)
    }

    // 1. Header: App Badge + Live Status + Native Switch
    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        model.isServiceEnabled
                            ? LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.75)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            : LinearGradient(
                                colors: [Color.primary.opacity(0.14), Color.primary.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                    )
                    .frame(width: 34, height: 34)

                Image(systemName: model.isServiceEnabled ? "waveform" : "waveform.slash")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("VoiceDesk")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)

                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isServiceEnabled ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6.5, height: 6.5)
                    Text(model.isServiceEnabled ? "全局运行中" : "已暂停")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                }
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { model.isServiceEnabled },
                set: { enabled in
                    if enabled != model.isServiceEnabled {
                        model.toggleService()
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    // 2. Hero Speak Action Button
    private var speakHeroButton: some View {
        Button {
            onClose()
            model.triggerSpeakFromMenuBar()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(model.isServiceEnabled ? 0.22 : 0.08))
                        .frame(width: 28, height: 28)
                    Image(systemName: model.isHoldingToTalk ? "stop.fill" : "mic.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.isHoldingToTalk ? "结束说话并发送" : "立即说话")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
                    Text(model.isHoldingToTalk ? "点击完成本次语音指令" : "按住快捷键或点击免手触发")
                        .font(.system(size: 10.5))
                        .foregroundStyle(model.isServiceEnabled ? Color.white.opacity(0.82) : Color.secondary.opacity(0.7))
                }

                Spacer()

                Text(shortHotkeyLabel(model.hotkeyPreset))
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(model.isServiceEnabled ? 0.20 : 0.07))
                    )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(heroBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(model.isServiceEnabled ? 0.16 : 0.06), lineWidth: 0.8)
            )
            .scaleEffect(isHoveringSpeak && model.isServiceEnabled ? 1.008 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(!model.isServiceEnabled)
        .onHover { isHoveringSpeak = $0 }
    }

    private var heroBackground: AnyShapeStyle {
        if !model.isServiceEnabled {
            return AnyShapeStyle(Color.primary.opacity(0.06))
        }
        if model.isHoldingToTalk {
            return AnyShapeStyle(LinearGradient(
                colors: [Color.red, Color.red.opacity(0.82)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        }
        return AnyShapeStyle(LinearGradient(
            colors: [
                Color.accentColor.opacity(isHoveringSpeak ? 1.0 : 0.92),
                Color.accentColor.opacity(isHoveringSpeak ? 0.86 : 0.76)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        ))
    }

    // 3. Permissions 3-Card Grid
    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("系统权限")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if !model.micPermissionOK || !model.speechPermissionOK {
                    Button {
                        onClose()
                        Task { await model.requestPermissions() }
                    } label: {
                        Text("一键授权")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.orange)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 7) {
                PermissionTile(
                    icon: model.micPermissionOK ? "mic.fill" : "mic.slash.fill",
                    title: "麦克风",
                    granted: model.micPermissionOK
                ) {
                    onClose()
                    if model.capabilities.microphoneAuthorizationStatus == "notDetermined" {
                        Task { await model.requestPermissions() }
                    } else {
                        model.openMicrophoneSettings()
                    }
                }

                PermissionTile(
                    icon: "waveform.and.mic",
                    title: "离线语音",
                    granted: model.speechPermissionOK
                ) {
                    onClose()
                    if model.capabilities.authorizationStatus == "notDetermined" {
                        Task { await model.requestPermissions() }
                    } else {
                        model.openDictationSettings()
                    }
                }

                PermissionTile(
                    icon: "hand.raised.fill",
                    title: "辅助功能",
                    granted: model.axTrusted
                ) {
                    onClose()
                    model.openAccessibilitySettings()
                }
            }
        }
    }

    // 4. Visual Keycap Hotkey Picker
    private var hotkeySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("按住说话快捷键")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.secondary)

            LazyVGrid(columns: hotkeyColumns, spacing: 7) {
                ForEach(HotkeyPreset.allCases) { preset in
                    let selected = (preset == model.hotkeyPreset)
                    Button {
                        model.setHotkeyPreset(preset)
                    } label: {
                        HStack(spacing: 5) {
                            Text(shortHotkeyLabel(preset))
                                .font(.system(size: 11.5, weight: selected ? .semibold : .medium, design: .rounded))
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                            Spacer(minLength: 0)
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    selected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                    lineWidth: selected ? 1.1 : 0.7
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // 5. Grouped Engine, Phase 3 Crop & Connection Health Card
    private var settingsCard: some View {
        VStack(spacing: 0) {
            // Engine segmented pill
            HStack(spacing: 8) {
                Text("离线引擎")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary)
                Spacer()
                HStack(spacing: 2) {
                    engineSegment(title: "Apple", kind: .appleSpeech)
                    engineSegment(title: "sherpa", kind: .sherpaOnnx)
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 10)

            // Phase 3 Visual Crop toggle
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("视觉裁剪兜底 (Phase 3)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.allowVisualCrop },
                    set: { newVal in
                        model.allowVisualCrop = newVal
                        Task { _ = await model.ensureDefaultGlobalLease() }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 10)

            // Connection Status Strip + Refresh
            HStack(spacing: 10) {
                connectionPill(label: "MCP", connected: model.controlConnected)
                connectionPill(label: "DSH", connected: model.bridgeConnected)
                Spacer()
                Button {
                    isRefreshing = true
                    model.refreshPermissions()
                    Task {
                        await model.probeConnections()
                        _ = await model.ensureDefaultGlobalLease()
                        try? await Task.sleep(for: .milliseconds(350))
                        isRefreshing = false
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                        .animation(isRefreshing ? .linear(duration: 0.6).repeatForever(autoreverses: false) : .default, value: isRefreshing)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help("刷新权限与连接状态")
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
    }

    private func engineSegment(title: String, kind: ASREngineKind) -> some View {
        let active = (model.selectedEngine == kind)
        return Button {
            model.selectedEngine = kind
            model.refreshPermissions()
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(active ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        .shadow(color: active ? Color.black.opacity(0.08) : .clear, radius: 1.5, y: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    private func connectionPill(label: String, connected: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(connected ? Color.green : Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(connected ? Color.primary : Color.secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Capsule().fill(connected ? Color.green.opacity(0.11) : Color.primary.opacity(0.05))
        )
    }

    // 6. Footer Bar
    private var footerBar: some View {
        HStack {
            HStack(spacing: 4) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary.opacity(0.8))
                Text("纯本地离线 · 零云端")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.secondary)
            }

            Spacer()

            Button {
                onQuit()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "power")
                        .font(.system(size: 10, weight: .semibold))
                    Text("退出")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(isHoveringQuit ? Color.red : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHoveringQuit ? Color.red.opacity(0.10) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
            .onHover { isHoveringQuit = $0 }
        }
        .padding(.top, 2)
    }

    private func shortHotkeyLabel(_ preset: HotkeyPreset) -> String {
        switch preset {
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
        case .optionCommandSpace: return "⌥ ⌘ Space"
        case .controlOptionSpace: return "⌃ ⌥ Space"
        }
    }
}

private struct PermissionTile: View {
    let icon: String
    let title: String
    let granted: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(granted ? Color.green : Color.orange)
                    Spacer()
                    Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(granted ? Color.green : Color.orange)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(granted ? "已就绪" : "去开启")
                        .font(.system(size: 10))
                        .foregroundStyle(granted ? Color.secondary : Color.orange)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        granted
                            ? Color.primary.opacity(isHovering ? 0.075 : 0.045)
                            : Color.orange.opacity(isHovering ? 0.14 : 0.09)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        granted ? Color.primary.opacity(0.08) : Color.orange.opacity(0.35),
                        lineWidth: 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

@MainActor
private final class MenuBarController: NSObject, NSPopoverDelegate {
    private let model: VoiceDeskViewModel
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var pulseTimer: Timer?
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
        Task { await model.probeConnections() }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installOutsideClickMonitor()
    }

    private func closePopover() {
        removeOutsideClickMonitor()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeOutsideClickMonitor()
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
private final class VoiceDeskAppDelegate: NSObject, NSApplicationDelegate {
    private let model = VoiceDeskViewModel()
    private var menuBarController: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Pure menu bar agent: no Dock icon, no persistent main window (Spec Section 1 & 2).
        NSApp.setActivationPolicy(.accessory)
        menuBarController = MenuBarController(model: model)
        model.startService()
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarController?.invalidate()
        model.shutdown()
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
