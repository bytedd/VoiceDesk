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

    var shortcut: HotkeyShortcut {
        HotkeyShortcut(keyCode: keyCode, modifierFlags: requiredModifiers)
    }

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

enum PermissionRequest: Equatable {
    case all
    case single(SystemPermission)
}

private func loadSavedCustomHotkey() -> HotkeyShortcut? {
    guard let data = UserDefaults.standard.data(forKey: "VoiceDesk.customHotkey") else { return nil }
    return try? JSONDecoder().decode(HotkeyShortcut.self, from: data)
}

struct PermissionNotice: Equatable {
    enum Tone {
        case info
        case success
        case error
    }

    let tone: Tone
    let text: String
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
    var customHotkey: HotkeyShortcut? = loadSavedCustomHotkey()
    var isCustomHotkeySelected: Bool = {
        UserDefaults.standard.string(forKey: "VoiceDesk.hotkeyPreset") == "custom"
            && loadSavedCustomHotkey() != nil
    }()
    var isRecordingHotkey: Bool = false
    var hotkeyRecordingError: String?

    var activeHotkeyShortcut: HotkeyShortcut {
        if isCustomHotkeySelected, let customHotkey { return customHotkey }
        return hotkeyPreset.shortcut
    }


    // Capsule HUD State Machine
    var capsuleState: CapsuleState = .idle
    var isHoveringCancelZone: Bool = false

    // Engine & Permissions
    var selectedEngine: ASREngineKind = .appleSpeech
    var capabilities: SpeechCapabilityReport = SpeechEngine.probeCapabilities(localeId: "zh-CN")
    var sherpaCapabilities: SherpaCapabilityReport = SherpaASRBridge.probe()
    var axTrusted: Bool = AXProbe.isAccessibilityTrusted()
    private(set) var activePermissionRequest: PermissionRequest?
    private(set) var permissionNotice: PermissionNotice?
    var bridgeConnected: Bool = false
    var controlConnected: Bool = false
    var dshModelState: HostBridgeModelState?
    var isDshModelLoading: Bool = false
    var isSelectingDshModel: Bool = false
    var dshModelError: String?

    // Real-time continuous voice conversation (Skydive mode)
    var continuousVoiceEnabled: Bool = UserDefaults.standard.object(
        forKey: "VoiceDesk.continuousVoiceEnabled"
    ) as? Bool ?? true
    var voiceReplyEnabled: Bool = UserDefaults.standard.object(
        forKey: "VoiceDesk.voiceReplyEnabled"
    ) as? Bool ?? true
    var isContinuousSessionActive: Bool = false
    var isContinuousMicMuted: Bool = false
    var isContinuousComposerExpanded: Bool = false
    var continuousComposerText: String = ""
    var isAssistantSpeaking: Bool = false
    var assistantReplyFullText: String = ""
    var assistantReplyPreview: String = ""
    var isTargetSessionBusy: Bool = false
    var isContinuousToolExecuting: Bool = false
    var targetSessionNeedsInput: Bool = false
    var continuousSessionId: String?
    var continuousTransientStatus: String?
    var failedContinuousPromptText: String?

    var hasFailedContinuousPrompt: Bool { failedContinuousPromptText != nil }

    var continuousStatusLine: String {
        if pendingConfirmation != nil { return "高危操作待确认 · 请点卡片或说「停」" }
        if let continuousTransientStatus, !continuousTransientStatus.isEmpty { return continuousTransientStatus }
        if isContinuousMicMuted { return "麦克风已静音 · 点恢复继续说" }
        if !bridgeConnected { return "等待连接 DSH · 连通后自动就绪" }
        if targetSessionNeedsInput { return "DSH 等待输入 · 可直接说或打字" }
        if isTargetSessionBusy { return "正在思考处理 · 直接说话即可插话" }
        return "聆听中 · 直接说话"
    }

    var continuousSubheadline: String {
        if isAssistantSpeaking { return "正在语音回话 · 开口即打断" }
        if isContinuousMicMuted { return "会话保持中 · ⌘D 可直接打字" }
        if isContinuousToolExecuting { return "正在操作桌面 · 动键鼠或说「停」即停不断麦" }
        if isTargetSessionBusy { return "正在生成回复 · 开口插话或点停止" }
        return "自动断句 · 静音 · ⌘D 打字 · 结束"
    }

    var dshCurrentModelTitle: String {
        if isSelectingDshModel { return "切换中…" }
        guard let selection = dshModelState?.current else {
            return isDshModelLoading ? "读取中…" : (bridgeConnected ? "选择模型" : "未连接")
        }
        return dshModelName(for: selection)
    }

    var dshDefaultModelTitle: String {
        guard let selection = dshModelState?.defaultSelection else { return "未知" }
        return dshModelName(for: selection)
    }

    var isUsingDshDefaultModel: Bool {
        guard let state = dshModelState else { return false }
        return state.current == state.defaultSelection
    }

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
    var speechAuthorizationOK: Bool { capabilities.authorizationStatus == "authorized" }
    var speechPermissionOK: Bool {
        selectedEngine == .sherpaOnnx
            ? sherpaCapabilities.isReady
            : (capabilities.authorizationStatus == "authorized" && capabilities.supportsOnDeviceRecognition && capabilities.isAvailable)
    }
    var needsAuthorization: Bool {
        !micPermissionOK || (selectedEngine == .appleSpeech && !speechPermissionOK) || !axTrusted
    }

    var onStateChanged: (() -> Void)?

    @ObservationIgnored let gate = CancellationGate()
    @ObservationIgnored private let dualEsc: DualEscDetector
    @ObservationIgnored private let controlCoordinator = ControlChannelCoordinator()
    @ObservationIgnored private var sharedBridgeClient: HostBridgeClient?
    @ObservationIgnored private var sharedBridgePath: String = ""
    @ObservationIgnored private var controlSubscriber: LocalControlEventSubscriber?
    @ObservationIgnored private var bridgeEventSubscriber: HostBridgeEventSubscriber?
    @ObservationIgnored let capsuleController = CapsuleHUDController()
    @ObservationIgnored let highlightOverlay = HighlightOverlayController()
    @ObservationIgnored let annotationOverlay = AnnotationOverlayController()
    @ObservationIgnored private let assistantSpeaker = AssistantVoiceSpeaker()
    @ObservationIgnored private var speechSegmenter = AssistantSpeechSegmenter()
    @ObservationIgnored private var baselineReplySeqBySession: [String: Int] = [:]
    @ObservationIgnored private var activeStreamingReplyKey: String = ""

    @ObservationIgnored private var cachedSpeechRecognizer: SFSpeechRecognizer?
    @ObservationIgnored private var leaseAllowedWindowIds: Set<Int> = []
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var sherpaBuffer: SherpaPCMRecorderBuffer?
    @ObservationIgnored private var finishTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var autoHideTimer: Timer?
    @ObservationIgnored private var toastGeneration: UInt64 = 0
    @ObservationIgnored private var permissionRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var dshModelGeneration: UInt64 = 0
    @ObservationIgnored private var continuousVoiceController = ContinuousVoiceController()
    @ObservationIgnored private var continuousMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var continuousDeliveryTail: Task<Void, Never>?
    @ObservationIgnored private var continuousGeneration: UInt64 = 0
    @ObservationIgnored private var failedContinuousRequestId: String?
    @ObservationIgnored private var isUserSpeakingContinuousUtterance: Bool = false
    @ObservationIgnored private var thinkingFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var lastOverlayTimestamp: UInt64 = 0
    @ObservationIgnored private var lastAnnotationTimestamp: UInt64 = 0
    @ObservationIgnored private var lastMouseLocation: NSPoint?

    // Event monitors (torn down cleanly when paused or exiting)
    @ObservationIgnored private var localKeyDownMonitor: Any?
    @ObservationIgnored private var localKeyUpMonitor: Any?
    @ObservationIgnored private var localFlagsMonitor: Any?
    @ObservationIgnored private var globalKeyDownMonitor: Any?
    @ObservationIgnored private var globalKeyUpMonitor: Any?
    @ObservationIgnored private var globalFlagsMonitor: Any?
    @ObservationIgnored private var globalMouseMonitor: Any?
    @ObservationIgnored private var hotkeyRecordingMonitor: Any?
    @ObservationIgnored private var hotkeyCurrentlyHeld: Bool = false
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?

    init() {
        self.dualEsc = DualEscDetector(gate: gate, maxIntervalMs: 300)
        self.assistantSpeaker.onSpeakingStateChanged = { [weak self] speaking in
            guard let self else { return }
            self.isAssistantSpeaking = speaking
            self.onStateChanged?()
        }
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
                self.annotationOverlay.hide()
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
        refreshPermissions()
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
            // Auto-enter Skydive continuous listening whenever enabled and permissions are already granted (no extra click!).
            if self.isServiceEnabled,
               self.continuousVoiceEnabled,
               self.selectedEngine == .appleSpeech,
               !self.isContinuousSessionActive,
               self.isSpeechReady {
                await self.startContinuousSession(autoTriggered: true)
            }
            onStateChanged?()
        }
        onStateChanged?()
    }

    func pauseService() {
        isServiceEnabled = false
        stopContinuousSession(resetHUD: false)
        cancelAutoHide()
        thinkingFallbackTask?.cancel()
        thinkingFallbackTask = nil
        cancelRecordingIfActive()
        assistantSpeaker.resetTurnHistory()
        annotationOverlay.hide()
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
        cancelHotkeyRecording()
        hotkeyPreset = preset
        isCustomHotkeySelected = false
        UserDefaults.standard.set(preset.rawValue, forKey: "VoiceDesk.hotkeyPreset")
        onStateChanged?()
    }

    func setCustomHotkey(_ shortcut: HotkeyShortcut) {
        cancelHotkeyRecording()
        customHotkey = shortcut
        isCustomHotkeySelected = true
        if let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: "VoiceDesk.customHotkey")
        }
        UserDefaults.standard.set("custom", forKey: "VoiceDesk.hotkeyPreset")
        onStateChanged?()
    }

    func startHotkeyRecording() {
        cancelHotkeyRecording()
        isRecordingHotkey = true
        hotkeyRecordingError = nil
        hotkeyRecordingMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let eventType = event.type
            let isRepeat = event.isARepeat
            let keyCode = event.keyCode
            let modifierFlags = event.modifierFlags
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isRecordingHotkey else { return false }
                if eventType == .flagsChanged || isRepeat { return true }
                if keyCode == 53 {
                    self.cancelHotkeyRecording()
                    return true
                }
                if let error = HotkeyShortcut.validationError(
                    keyCode: keyCode,
                    modifierFlags: modifierFlags
                ) {
                    self.hotkeyRecordingError = error.localizedDescription
                    return true
                }
                self.setCustomHotkey(HotkeyShortcut(keyCode: keyCode, modifierFlags: modifierFlags))
                return true
            }
            return consumed ? nil : event
        }
    }

    func cancelHotkeyRecording() {
        if let monitor = hotkeyRecordingMonitor {
            NSEvent.removeMonitor(monitor)
            hotkeyRecordingMonitor = nil
        }
        isRecordingHotkey = false
        hotkeyRecordingError = nil
    }

    func shutdown() {
        stopContinuousSession(resetHUD: false)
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
        assistantSpeaker.resetTurnHistory()
        removeMonitors()
        highlightOverlay.hide()
        annotationOverlay.hide()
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
            let size: CGSize
            let allowKey: Bool
            if isContinuousSessionActive {
                size = isContinuousComposerExpanded
                    ? CGSize(width: 508, height: 112)
                    : CGSize(width: 508, height: 68)
                allowKey = isContinuousComposerExpanded
            } else {
                size = CGSize(width: 400, height: 68)
                allowKey = false
            }
            capsuleController.show(
                rootView: CapsuleHUDView(model: self),
                preferredSize: size,
                allowKeyForInput: allowKey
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
        // Never hide the microphone indicator while continuous capture is still running.
        if isContinuousSessionActive {
            cancelAutoHide()
            capsuleState = .listening(handsFree: true)
            syncCapsuleUI()
            return
        }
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
        permissionRefreshGeneration &+= 1
        capabilities = SpeechEngine.probeCapabilities(localeId: "zh-CN")
        sherpaCapabilities = SherpaASRBridge.probe()
        axTrusted = AXProbe.isAccessibilityTrusted()
        onStateChanged?()
    }

    func refreshPermissionsAsync() {
        permissionRefreshGeneration &+= 1
        let generation = permissionRefreshGeneration
        Task.detached(priority: .utility) { [weak self] in
            let cap = SpeechEngine.probeCapabilities(localeId: "zh-CN")
            let sherpa = SherpaASRBridge.probe()
            let ax = AXProbe.isAccessibilityTrusted()
            await MainActor.run { [weak self] in
                guard let self, self.permissionRefreshGeneration == generation else { return }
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
        bridgeConnected = await bridgeStatus
        onStateChanged?()
        if bridgeConnected {
            await refreshDshModelState()
        }
        let ctrlReply: ControlReply? = try? await Task.detached {
            try coord.send(ControlCommand(op: "status"), socketPath: cPath)
        }.value
        controlConnected = ctrlReply?.ok ?? false
        if let ctrlReply {
            applyControlReply(ctrlReply)
        }
        onStateChanged?()
    }

    private func dshModelName(for selection: BridgeModelSelection) -> String {
        dshModelState?.providers
            .first(where: { $0.id == selection.provider })?
            .models.first(where: { $0.model == selection.model })?
            .name ?? selection.model
    }

    func refreshDshModelState() async {
        guard bridgeConnected, !isDshModelLoading else { return }
        dshModelGeneration &+= 1
        let generation = dshModelGeneration
        isDshModelLoading = true
        defer { isDshModelLoading = false }
        let client = activeBridgeClient()
        do {
            let targetSessionId = isContinuousSessionActive ? continuousSessionId : nil
            let state = try await Task.detached {
                try client.modelState(sessionId: targetSessionId)
            }.value
            guard generation == dshModelGeneration else { return }
            dshModelState = state
            dshModelError = nil
        } catch {
            guard generation == dshModelGeneration else { return }
            dshModelError = "无法读取模型，请点击刷新重试"
        }
    }

    func selectDshModel(provider: String, model: String) async {
        let selection = BridgeModelSelection(provider: provider, model: model)
        let sessionId = dshModelState?.sessionId
        await applyDshModelSelection { client in
            try client.selectModel(sessionId: sessionId, selection: selection)
        }
    }

    func restoreDshDefaultModel() async {
        let sessionId = dshModelState?.sessionId
        await applyDshModelSelection { client in
            try client.restoreDefaultModel(sessionId: sessionId)
        }
    }

    private func applyDshModelSelection(
        _ operation: @escaping @Sendable (HostBridgeClient) throws -> HostBridgeModelSelectionResult
    ) async {
        guard bridgeConnected, !isSelectingDshModel else { return }
        dshModelGeneration &+= 1
        isSelectingDshModel = true
        defer { isSelectingDshModel = false }
        dshModelError = nil
        let client = activeBridgeClient()
        do {
            let result = try await Task.detached {
                try operation(client)
            }.value
            dshModelState?.sessionId = result.sessionId
            dshModelState?.current = result.selected
            dshModelState?.defaultSelection = result.defaultSelection
        } catch let error as HostBridgeError {
            if case .remoteError(let code, _) = error, code == "MODEL_UNAVAILABLE" {
                dshModelError = "该模型当前不可用，请刷新列表后重试"
            } else {
                dshModelError = "无法切换模型，请检查 DSH 连接后重试"
            }
        } catch {
            dshModelError = "无法切换模型，请检查 DSH 连接后重试"
        }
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

        // Handle Tutor screen annotations (`mcp__skydive__annotate`) across both continuous and standard modes.
        if let ann = reply.annotationState {
            if ann.updatedAtUptimeNs != lastAnnotationTimestamp {
                lastAnnotationTimestamp = ann.updatedAtUptimeNs
                annotationOverlay.show(ann)
            }
        } else if lastAnnotationTimestamp != 0 {
            lastAnnotationTimestamp = 0
            annotationOverlay.hide()
        }

        if isContinuousSessionActive {
            if let overlay = reply.overlayState, overlay.updatedAtUptimeNs != lastOverlayTimestamp {
                lastOverlayTimestamp = overlay.updatedAtUptimeNs
                switch overlay.phase {
                case .executing:
                    isContinuousToolExecuting = true
                    continuousTransientStatus = overlay.summary ?? "正在执行桌面操作…"
                    if let rect = overlay.targetFrame {
                        highlightOverlay.show(targetFrameQuartz: rect.cgRect, isAmber: overlay.isAmber)
                    } else {
                        highlightOverlay.hide()
                    }
                case .completed:
                    isContinuousToolExecuting = false
                    if !hasFailedContinuousPrompt, !isUserSpeakingContinuousUtterance {
                        continuousTransientStatus = nil
                    }
                    highlightOverlay.hide()
                case .interrupted:
                    isContinuousToolExecuting = false
                    continuousTransientStatus = "操作已中断 · 可继续直接说"
                    highlightOverlay.hide()
                case .idle:
                    isContinuousToolExecuting = false
                case .awaitingConfirmation:
                    break
                }
            }
            if pendingConfirmation == nil {
                if case .listening = capsuleState { return }
                capsuleState = .listening(handsFree: true)
                syncCapsuleUI()
            }
            return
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
        guard activePermissionRequest == nil else { return }
        activePermissionRequest = .all
        defer { activePermissionRequest = nil }
        permissionNotice = nil
        // Bring this .accessory app forward briefly so macOS does not bury the TCC dialog behind other windows.
        NSApp.activate(ignoringOtherApps: true)
        refreshPermissions()

        if capabilities.microphoneAuthorizationStatus == "notDetermined" {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            refreshPermissions()
        }
        if selectedEngine == .appleSpeech, capabilities.authorizationStatus == "notDetermined" {
            _ = await SpeechEngine.requestSpeechAuthorization()
            refreshPermissions()
        }
        if !axTrusted {
            axTrusted = AXProbe.requestAccessibilityPermission()
        }

        finishPermissionTransitionIfReady()
        guard needsAuthorization else {
            permissionNotice = PermissionNotice(tone: .success, text: "所需系统权限均已就绪。")
            return
        }

        if capabilities.microphoneAuthorizationStatus == "restricted" {
            permissionNotice = PermissionNotice(tone: .error, text: "麦克风权限受设备管理限制，请联系管理员。")
            return
        }
        if selectedEngine == .appleSpeech, capabilities.authorizationStatus == "restricted" {
            permissionNotice = PermissionNotice(tone: .error, text: "语音识别权限受设备管理限制，请联系管理员。")
            return
        }

        if selectedEngine == .appleSpeech,
           speechAuthorizationOK,
           !speechPermissionOK {
            if openDictationSettings() {
                permissionNotice = PermissionNotice(
                    tone: .info,
                    text: "语音识别已授权，但本机中文离线识别不可用。请检查听写与语言资源，或切换 sherpa。"
                )
            }
            return
        }

        if let next = PermissionGuidance.firstMissing(
            microphoneAuthorized: micPermissionOK,
            speechRecognitionAuthorized: selectedEngine == .sherpaOnnx || speechAuthorizationOK,
            accessibilityAuthorized: axTrusted
        ), openPermissionSettings(next) {
            permissionNotice = PermissionNotice(
                tone: .info,
                text: "已打开\(next.displayName)设置。请允许 VoiceDesk，返回后状态会自动更新。"
            )
        }
    }

    func requestPermission(_ permission: SystemPermission) async {
        guard activePermissionRequest == nil else { return }
        activePermissionRequest = .single(permission)
        defer { activePermissionRequest = nil }
        permissionNotice = nil
        NSApp.activate(ignoringOtherApps: true)
        refreshPermissions()

        switch permission {
        case .microphone:
            if capabilities.microphoneAuthorizationStatus == "notDetermined" {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
        case .speechRecognition:
            guard selectedEngine == .appleSpeech else {
                showSherpaSetup()
                return
            }
            if capabilities.authorizationStatus == "notDetermined" {
                _ = await SpeechEngine.requestSpeechAuthorization()
            }
        case .accessibility:
            if !axTrusted {
                axTrusted = AXProbe.requestAccessibilityPermission()
            }
        }

        refreshPermissions()
        finishPermissionTransitionIfReady()

        if permission == .microphone, capabilities.microphoneAuthorizationStatus == "restricted" {
            permissionNotice = PermissionNotice(tone: .error, text: "麦克风权限受设备管理限制，请联系管理员。")
            return
        }
        if permission == .speechRecognition, capabilities.authorizationStatus == "restricted" {
            permissionNotice = PermissionNotice(tone: .error, text: "语音识别权限受设备管理限制，请联系管理员。")
            return
        }

        let ready: Bool
        switch permission {
        case .microphone: ready = micPermissionOK
        case .speechRecognition: ready = speechPermissionOK
        case .accessibility: ready = axTrusted
        }
        if ready {
            permissionNotice = PermissionNotice(tone: .success, text: "\(permission.displayName)已就绪。")
            return
        }

        if permission == .speechRecognition, speechAuthorizationOK {
            if openDictationSettings() {
                permissionNotice = PermissionNotice(
                    tone: .info,
                    text: "请检查中文听写与离线语言资源，或切换 sherpa。"
                )
            }
        } else if openPermissionSettings(permission) {
            permissionNotice = PermissionNotice(
                tone: .info,
                text: "已打开\(permission.displayName)设置。请允许 VoiceDesk，返回后状态会自动更新。"
            )
        }
    }

    func showSherpaSetup() {
        let detail: String
        if sherpaCapabilities.runtimeFound {
            detail = "sherpa 运行时已就绪，但缺少离线模型。请将 model.int8.onnx 与 tokens.txt 放入 ~/.voicedesk/models/sherpa-onnx/，或切换 Apple。"
        } else {
            detail = "未检测到 sherpa 本机运行时。请完成 sherpa 配置，或切换 Apple 离线语音。"
        }
        permissionNotice = PermissionNotice(tone: .info, text: detail)
    }

    func clearPermissionNotice() {
        permissionNotice = nil
    }

    private func finishPermissionTransitionIfReady() {
        if micPermissionOK && speechPermissionOK,
           case .interrupted(let reason, _) = capsuleState,
           reason.contains("权限") {
            transitionToIdle()
        }
    }

    @discardableResult
    private func openPermissionSettings(_ permission: SystemPermission) -> Bool {
        let opened = NSWorkspace.shared.open(permission.settingsURL)
        if !opened {
            permissionNotice = PermissionNotice(
                tone: .error,
                text: "无法打开系统设置。请手动前往“隐私与安全性 > \(permission.displayName)”。"
            )
        }
        return opened
    }

    func openMicrophoneSettings() {
        _ = openPermissionSettings(.microphone)
    }

    func openAccessibilitySettings() {
        _ = openPermissionSettings(.accessibility)
    }

    @discardableResult
    func openDictationSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.keyboard?Dictation") else {
            return false
        }
        let opened = NSWorkspace.shared.open(url)
        if !opened {
            permissionNotice = PermissionNotice(
                tone: .error,
                text: "无法打开听写设置。请手动前往“键盘 > 听写”，或切换 sherpa。"
            )
        }
        return opened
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
                if self.isRecordingHotkey { return false }
                if keyCode == 53 {
                    return self.handleEscPress(at: ts)
                }
                if self.isContinuousSessionActive, !isRepeat,
                   keyCode == 2,
                   event.modifierFlags.intersection([.option, .control, .command, .shift]) == [.command] {
                    self.toggleContinuousComposer()
                    return true
                }
                if self.continuousVoiceEnabled, !isRepeat, self.activeHotkeyShortcut.matches(event: event) {
                    self.hotkeyCurrentlyHeld = false
                    self.toggleContinuousSessionFromShortcut()
                    return true
                }
                if !isRepeat && self.activeHotkeyShortcut.matches(event: event) && !self.hotkeyCurrentlyHeld {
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
                guard let self, self.hotkeyCurrentlyHeld, keyCode == self.activeHotkeyShortcut.keyCode else { return }
                self.hotkeyCurrentlyHeld = false
                self.handlePushToTalkRelease()
            }
            return event
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld else { return }
                let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
                if !relevant.contains(self.activeHotkeyShortcut.modifierFlags) {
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
                if self.isRecordingHotkey { return }
                if keyCode == 53 {
                    _ = self.handleEscPress(at: ts)
                    return
                }
                if self.isContinuousSessionActive, !isRepeat,
                   keyCode == 2,
                   event.modifierFlags.intersection([.option, .control, .command, .shift]) == [.command] {
                    self.toggleContinuousComposer()
                    return
                }
                if !isRepeat && self.activeHotkeyShortcut.matches(event: event) && !self.hotkeyCurrentlyHeld {
                    if self.continuousVoiceEnabled {
                        self.toggleContinuousSessionFromShortcut()
                        return
                    }
                    self.hotkeyCurrentlyHeld = true
                    self.beginPushToTalk(handsFree: false)
                    return
                }
                // Human keyboard takeover during active execution: in Skydive mode, stop ONLY the action and keep mic listening!
                if self.isContinuousToolExecuting {
                    self.interruptCurrentWorkKeepingSession(reason: .humanInputTakeover)
                } else if case .executing = self.capsuleState {
                    self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                }
            }
        }

        globalKeyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld, keyCode == self.activeHotkeyShortcut.keyCode else { return }
                self.hotkeyCurrentlyHeld = false
                self.handlePushToTalkRelease()
            }
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld else { return }
                let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
                if !relevant.contains(self.activeHotkeyShortcut.modifierFlags) {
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
                    let loc = NSEvent.mouseLocation
                    if self.isContinuousSessionActive, self.isContinuousToolExecuting {
                        if let frame = self.capsuleController.currentFrame, frame.contains(loc) {
                            self.lastMouseLocation = loc
                            return
                        }
                        if evType == .leftMouseDown || evType == .rightMouseDown {
                            self.interruptCurrentWorkKeepingSession(reason: .humanInputTakeover)
                            return
                        }
                        if evType == .mouseMoved {
                            if let prev = self.lastMouseLocation {
                                if hypot(loc.x - prev.x, loc.y - prev.y) > 45.0 {
                                    self.lastMouseLocation = loc
                                    self.interruptCurrentWorkKeepingSession(reason: .humanInputTakeover)
                                }
                            } else {
                                self.lastMouseLocation = loc
                            }
                        }
                    } else {
                        self.lastMouseLocation = loc
                    }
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
        cancelHotkeyRecording()
        hotkeyCurrentlyHeld = false
    }

    @discardableResult
    func handleEscPress(at uptimeNs: UInt64) -> Bool {
        if isContinuousSessionActive {
            // 1. Collapse inline typing bar if expanded.
            if isContinuousComposerExpanded {
                isContinuousComposerExpanded = false
                continuousComposerText = ""
                syncCapsuleUI()
                return true
            }
            // 2. Discard current half-spoken draft utterance without closing mic.
            if !partialPreviewText.isEmpty {
                continuousVoiceController.discardCurrentUtterance()
                partialPreviewText = ""
                isUserSpeakingContinuousUtterance = false
                continuousTransientStatus = "已取消当前半句 · 继续聆听中"
                return true
            }
            // 3. Stop active desktop action, confirmation, TTS playback, or running generation WITHOUT closing mic.
            if pendingConfirmation != nil || isContinuousToolExecuting || isTargetSessionBusy || isAssistantSpeaking {
                interruptCurrentWorkKeepingSession(reason: .dualEsc)
                return true
            }
            // 4. When quietly listening in background, never hijack Esc from the user's frontmost app (e.g. Vim/VS Code/Chrome).
            return false
        }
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

    /// Stops any active desktop action, confirmation, TTS speech, and DSH turn while keeping Skydive continuous listening hot.
    func interruptCurrentWorkKeepingSession(reason: StopReason) {
        guard isContinuousSessionActive else {
            triggerImmediateStop(reason: reason, showHUD: true)
            return
        }
        let sessionToCancel = continuousSessionId
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        _ = gate.trip(reason: reason)
        leaseActive = false
        leaseAllowedWindowIds.removeAll()
        pendingConfirmation = nil
        heartbeatTask?.cancel()
        isContinuousToolExecuting = false
        isTargetSessionBusy = false
        highlightOverlay.hide()
        annotationOverlay.hide()
        lastAnnotationTimestamp = 0
        assistantReplyPreview = ""
        sendRemoteStop(reason: reason, cancelBridgeSession: true, sessionId: sessionToCancel)

        switch reason {
        case .humanInputTakeover:
            continuousTransientStatus = "已让出键鼠控制 · 继续聆听中"
        case .voiceStopKeyword:
            continuousTransientStatus = "已按口令「停」中断 · 继续聆听中"
        case .dualEsc:
            continuousTransientStatus = "已按 Esc 中断当前任务 · 继续聆听中"
        default:
            continuousTransientStatus = "已停止当前任务 · 继续聆听中"
        }
        capsuleState = .listening(handsFree: true)
        syncCapsuleUI()
    }

    func triggerImmediateStop(reason: StopReason = .userStopButton, showHUD: Bool = true) {
        let sessionToCancel = isContinuousSessionActive ? continuousSessionId : nil
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        stopContinuousSession(resetHUD: false)
        _ = gate.trip(reason: reason)
        cancelRecordingIfActive()
        leaseActive = false
        pendingConfirmation = nil
        heartbeatTask?.cancel()
        highlightOverlay.hide()
        annotationOverlay.hide()
        lastAnnotationTimestamp = 0
        sendRemoteStop(reason: reason, cancelBridgeSession: true, sessionId: sessionToCancel)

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

    private func sendRemoteStop(
        reason: StopReason,
        cancelBridgeSession: Bool,
        sessionId: String? = nil
    ) {
        let cPath = controlSocketPath
        let client = activeBridgeClient()
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(ControlCommand(op: "cancel", reason: reason), socketPath: cPath)
            if cancelBridgeSession {
                _ = try? client.cancelSession(sessionId: sessionId)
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
                capsuleState = isContinuousSessionActive
                    ? .listening(handsFree: true)
                    : .executing(summary: "正在执行已确认动作…")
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
        if isContinuousSessionActive {
            continuousTransientStatus = "已取消该高危操作 · 继续聆听中"
            capsuleState = .listening(handsFree: true)
            syncCapsuleUI()
            return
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

    // MARK: - Continuous Real-Time Voice Conversation (Skydive Mode)

    func setContinuousVoiceEnabled(_ enabled: Bool) {
        continuousVoiceEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.continuousVoiceEnabled")
        if !enabled {
            stopContinuousSession(resetHUD: true)
        } else if !isContinuousSessionActive {
            Task { await startContinuousSession() }
        }
    }

    func setVoiceReplyEnabled(_ enabled: Bool) {
        voiceReplyEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.voiceReplyEnabled")
        if !enabled {
            assistantSpeaker.stopImmediately()
        }
        onStateChanged?()
    }

    func toggleVoiceReply() {
        setVoiceReplyEnabled(!voiceReplyEnabled)
    }

    func toggleContinuousMicMute() {
        guard isContinuousSessionActive else { return }
        if isContinuousMicMuted {
            do {
                configureContinuousVoiceCallbacks()
                try continuousVoiceController.start(localeId: "zh-CN")
                isContinuousMicMuted = false
                continuousTransientStatus = nil
            } catch {
                continuousTransientStatus = "麦克风恢复失败 · 请检查音频输入设备"
            }
        } else {
            continuousVoiceController.stop()
            isContinuousMicMuted = true
            isUserSpeakingContinuousUtterance = false
            partialPreviewText = ""
            audioLevel = 0
            continuousTransientStatus = nil
        }
        syncCapsuleUI()
    }

    func toggleContinuousComposer() {
        guard isContinuousSessionActive else { return }
        isContinuousComposerExpanded.toggle()
        if !isContinuousComposerExpanded {
            continuousComposerText = ""
        }
        syncCapsuleUI()
    }

    func submitContinuousTypedPrompt() {
        guard isContinuousSessionActive else { return }
        let text = continuousComposerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        continuousComposerText = ""
        isContinuousComposerExpanded = false
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        assistantReplyPreview = ""
        syncCapsuleUI()
        handleContinuousUtterance(text)
    }

    func toggleContinuousSessionFromShortcut() {
        if isContinuousSessionActive {
            stopContinuousSession(resetHUD: true)
        } else {
            continuousVoiceEnabled = true
            UserDefaults.standard.set(true, forKey: "VoiceDesk.continuousVoiceEnabled")
            Task { await startContinuousSession() }
        }
    }

    func startContinuousSession(autoTriggered: Bool = false) async {
        guard isServiceEnabled, !isContinuousSessionActive else { return }
        continuousVoiceEnabled = true
        UserDefaults.standard.set(true, forKey: "VoiceDesk.continuousVoiceEnabled")

        guard selectedEngine == .appleSpeech else {
            if !autoTriggered {
                capsuleState = .interrupted(
                    reason: "实时连续语音使用 Apple 流式离线识别，请先把离线引擎切到 Apple",
                    isWarning: true
                )
                syncCapsuleUI()
            }
            return
        }

        refreshPermissions()
        if !isSpeechReady, !autoTriggered,
           capabilities.authorizationStatus == "notDetermined"
            || capabilities.microphoneAuthorizationStatus == "notDetermined" {
            await requestPermissions()
            refreshPermissions()
        }
        guard isSpeechReady else {
            if !autoTriggered {
                capsuleState = .fallbackInput(reason: "实时连续语音需要麦克风和 Apple 离线语音识别权限")
                syncCapsuleUI()
            }
            return
        }

        cancelRecordingIfActive()
        cancelAutoHide()

        let client = activeBridgeClient()
        let bootstrap = try? await Task.detached { () throws -> (HostBridgeModelState, HostBridgeSessionState) in
            let models = try client.modelState()
            let session = try client.sessionState(sessionId: models.sessionId)
            return (models, session)
        }.value

        if let bootstrap {
            dshModelState = bootstrap.0
            bridgeConnected = true
            continuousSessionId = bootstrap.1.sessionId
            isTargetSessionBusy = bootstrap.1.isBusy
            targetSessionNeedsInput = bootstrap.1.needsInput
            continuousTransientStatus = bootstrap.1.isBusy ? "正在处理现有任务 · 直接说话即可插话" : nil
            if let existingReply = bootstrap.1.assistantReply, !existingReply.streaming {
                // Record existing historical reply seq so startup never reads yesterday's chat aloud.
                baselineReplySeqBySession[bootstrap.1.sessionId] = existingReply.seq
            }
        } else {
            bridgeConnected = false
            continuousSessionId = nil
            isTargetSessionBusy = false
            targetSessionNeedsInput = false
            continuousTransientStatus = "等待连接 DSH · 连通后自动就绪"
        }

        failedContinuousPromptText = nil
        failedContinuousRequestId = nil
        partialPreviewText = ""
        assistantReplyFullText = ""
        assistantReplyPreview = ""
        activeStreamingReplyKey = ""
        speechSegmenter.reset()
        assistantSpeaker.resetTurnHistory()
        isContinuousMicMuted = false
        isContinuousComposerExpanded = false
        continuousComposerText = ""
        isUserSpeakingContinuousUtterance = false
        isContinuousToolExecuting = false
        continuousGeneration &+= 1

        configureContinuousVoiceCallbacks()
        isContinuousSessionActive = true
        do {
            try continuousVoiceController.start(localeId: "zh-CN")
        } catch {
            isContinuousSessionActive = false
            continuousSessionId = nil
            if !autoTriggered {
                capsuleState = .fallbackInput(reason: "实时麦克风启动失败，可改用文字输入")
                syncCapsuleUI()
            }
            return
        }

        capsuleState = .listening(handsFree: true)
        syncCapsuleUI()
        startBridgeEventSubscriber()
        startContinuousSessionMonitor()
    }

    func stopContinuousSession(resetHUD: Bool = true) {
        continuousGeneration &+= 1
        let wasActive = isContinuousSessionActive || continuousVoiceController.isRunning
        isContinuousSessionActive = false
        isContinuousMicMuted = false
        isContinuousComposerExpanded = false
        continuousComposerText = ""
        continuousMonitorTask?.cancel()
        continuousMonitorTask = nil
        continuousDeliveryTail?.cancel()
        continuousDeliveryTail = nil
        bridgeEventSubscriber?.stop()
        bridgeEventSubscriber = nil
        continuousVoiceController.stop()
        assistantSpeaker.resetTurnHistory()
        speechSegmenter.reset()
        assistantReplyFullText = ""
        assistantReplyPreview = ""
        activeStreamingReplyKey = ""
        isUserSpeakingContinuousUtterance = false
        isContinuousToolExecuting = false
        isTargetSessionBusy = false
        targetSessionNeedsInput = false
        continuousTransientStatus = nil
        partialPreviewText = ""
        audioLevel = 0
        highlightOverlay.hide()
        annotationOverlay.hide()
        lastAnnotationTimestamp = 0

        guard wasActive, resetHUD else { return }
        transitionToIdle()
    }

    func finishContinuousUtteranceManually() {
        continuousVoiceController.finishCurrentUtteranceManually()
    }

    func retryFailedContinuousPrompt() {
        guard isContinuousSessionActive,
              let text = failedContinuousPromptText,
              let requestId = failedContinuousRequestId else { return }
        failedContinuousPromptText = nil
        failedContinuousRequestId = nil
        enqueueContinuousDelivery(
            text: text,
            sessionId: continuousSessionId,
            requestId: requestId,
            interruptRunningOverride: false
        )
    }

    private func configureContinuousVoiceCallbacks() {
        let controller = continuousVoiceController
        controller.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.audioLevel = self.audioLevel * 0.55 + level * 0.45
        }
        controller.onPartialText = { [weak self] text in
            guard let self, self.isContinuousSessionActive else { return }
            self.partialPreviewText = text
        }
        controller.isAssistantSpeakingContext = { [weak self] in
            guard let self else { return false }
            return self.assistantSpeaker.isWithinEchoWindow
        }
        controller.shouldSuppressEchoText = { [weak self] recognized in
            guard let self else { return false }
            return self.assistantSpeaker.shouldIgnoreRecognizedEcho(recognized)
        }
        controller.isBargeInContext = { [weak self] in
            guard let self, self.isContinuousSessionActive else { return false }
            return self.pendingConfirmation == nil
                && (self.isTargetSessionBusy || self.isContinuousToolExecuting || self.isAssistantSpeaking)
        }
        controller.onSpeechStarted = { [weak self] isBargeIn in
            guard let self, self.isContinuousSessionActive else { return }
            self.isUserSpeakingContinuousUtterance = true
            if self.pendingConfirmation == nil {
                if isBargeIn {
                    self.continuousTransientStatus = "正在插话 · 停顿后自动接入"
                } else if !self.hasFailedContinuousPrompt && self.bridgeConnected {
                    self.continuousTransientStatus = nil
                }
                if case .listening = self.capsuleState {} else {
                    self.capsuleState = .listening(handsFree: true)
                    self.syncCapsuleUI()
                }
            }
        }
        controller.onBargeInSpeech = { [weak self] in
            guard let self, self.isContinuousSessionActive else { return }
            self.assistantSpeaker.stopImmediately()
            self.speechSegmenter.reset()
            self.assistantReplyPreview = ""
            self.annotationOverlay.hide()
            self.lastAnnotationTimestamp = 0
            self.pauseDesktopExecutionForBargeIn()
            // `sessionController.cancel` uses keepInbox:true, so pending messages are preserved.
            if self.isTargetSessionBusy {
                let targetSid = self.continuousSessionId
                let socketPath = self.bridgeSocketPath
                self.continuousTransientStatus = "已打断当前回答 · 正在听你插话"
                Task.detached {
                    _ = try? HostBridgeClient(socketPath: socketPath).cancelSession(sessionId: targetSid)
                }
            }
        }
        controller.onUtterance = { [weak self] text, _ in
            guard let self, self.isContinuousSessionActive else { return }
            self.isUserSpeakingContinuousUtterance = false
            self.partialPreviewText = ""
            self.handleContinuousUtterance(text)
        }
        controller.onStopCommand = { [weak self] in
            guard let self, self.isContinuousSessionActive else { return }
            // Skydive behavior: saying "停" stops the active task/TTS immediately while keeping the mic listening!
            self.interruptCurrentWorkKeepingSession(reason: .voiceStopKeyword)
        }
        controller.onFatalError = { [weak self] message in
            guard let self else { return }
            self.stopContinuousSession(resetHUD: false)
            self.capsuleState = .interrupted(reason: message, isWarning: true)
            self.syncCapsuleUI()
        }
    }

    private func pauseDesktopExecutionForBargeIn() {
        guard leaseActive || isContinuousToolExecuting else { return }
        _ = gate.trip(reason: .pushToTalkInterrupt)
        leaseActive = false
        leaseAllowedWindowIds.removeAll()
        heartbeatTask?.cancel()
        isContinuousToolExecuting = false
        highlightOverlay.hide()

        let cPath = controlSocketPath
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(
                ControlCommand(op: "pause_ptt", reason: .pushToTalkInterrupt),
                socketPath: cPath
            )
        }
    }

    private func handleContinuousUtterance(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingConfirmation != nil {
            continuousTransientStatus = "请先处理确认卡片，或说「停」"
            return
        }
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        assistantReplyPreview = ""
        enqueueContinuousDelivery(
            text: trimmed,
            sessionId: nil, // Dynamically follows DSH's latest active session
            requestId: UUID().uuidString,
            interruptRunningOverride: isTargetSessionBusy
        )
    }

    private func enqueueContinuousDelivery(
        text: String,
        sessionId: String?,
        requestId: String,
        interruptRunningOverride: Bool? = nil
    ) {
        let previous = continuousDeliveryTail
        let generation = continuousGeneration
        continuousDeliveryTail = Task { [weak self] in
            if let previous { await previous.value }
            guard let self, !Task.isCancelled,
                  self.isContinuousSessionActive,
                  self.continuousGeneration == generation else { return }
            let interruptRunning = interruptRunningOverride ?? self.isTargetSessionBusy
            await self.performContinuousDelivery(
                text: text,
                sessionId: sessionId,
                interruptRunning: interruptRunning,
                requestId: requestId,
                generation: generation
            )
        }
    }

    private func performContinuousDelivery(
        text: String,
        sessionId: String?,
        interruptRunning: Bool,
        requestId: String,
        generation: UInt64
    ) async {
        continuousTransientStatus = interruptRunning ? "正在打断并发送插话…" : "正在思考…"
        failedContinuousPromptText = nil
        failedContinuousRequestId = nil

        let frontWin = frontmostNonSelfWindowId()
        let canReuseLease = leaseActive && !activeTaskId.isEmpty
            && (frontWin == nil || leaseAllowedWindowIds.contains(frontWin!))
        if !canReuseLease {
            Task { [weak self] in _ = await self?.ensureDefaultGlobalLease() }
        }

        let cancelSid = sessionId ?? continuousSessionId
        let socketPath = bridgeSocketPath
        let sendOnce = { (shouldInterrupt: Bool) async throws -> String in
            try await Task.detached {
                let client = HostBridgeClient(socketPath: socketPath)
                if shouldInterrupt {
                    _ = try? client.cancelSession(sessionId: cancelSid)
                }
                let result = try client.bindAndPrompt(
                    sessionId: sessionId, // nil auto-routes to DSH latest active session
                    requestId: requestId,
                    text: text,
                    taskId: nil,
                    delivery: "queue",
                    ttlMs: 120_000
                )
                guard result.accepted else { throw HostBridgeError.invalidResponse("prompt was not accepted") }
                return result.sessionId
            }.value
        }

        do {
            let resolvedSid = try await sendOnce(interruptRunning)
            if !resolvedSid.isEmpty {
                continuousSessionId = resolvedSid
            }
            bridgeConnected = true
            isTargetSessionBusy = true
            continuousTransientStatus = nil
            return
        } catch {}

        // Retry once with the same requestId: DSH deduplicates already-admitted requestIds.
        try? await Task.sleep(for: .seconds(1.0))
        guard !Task.isCancelled, isContinuousSessionActive, continuousGeneration == generation else { return }
        do {
            // Never cancel again on retry: the first prompt may already be running.
            let resolvedSid = try await sendOnce(false)
            if !resolvedSid.isEmpty {
                continuousSessionId = resolvedSid
            }
            bridgeConnected = true
            isTargetSessionBusy = true
            continuousTransientStatus = nil
        } catch {
            failedContinuousPromptText = text
            failedContinuousRequestId = requestId
            continuousTransientStatus = "未连通 DSH · 可点「重试」"
        }
    }

    private func startBridgeEventSubscriber() {
        bridgeEventSubscriber?.stop()
        let sub = HostBridgeEventSubscriber(socketPath: bridgeSocketPath) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isContinuousSessionActive else { return }
                self.bridgeConnected = true
                self.applyBridgeStreamEvent(event)
            }
        }
        bridgeEventSubscriber = sub
        sub.start()
    }

    private func applyBridgeStreamEvent(_ event: HostBridgeStreamEvent) {
        switch event {
        case .ready(let lastSid):
            if let lastSid, !lastSid.isEmpty, continuousSessionId == nil {
                continuousSessionId = lastSid
            }
            if continuousTransientStatus?.contains("等待连接 DSH") == true {
                continuousTransientStatus = nil
            }

        case .sessionSwitched(let sid):
            if continuousSessionId != sid {
                continuousSessionId = sid
                assistantSpeaker.stopImmediately()
                speechSegmenter.reset()
                assistantReplyPreview = ""
                assistantReplyFullText = ""
            }

        case .assistantDelta(let sid, let seq, _, let fullText):
            if continuousSessionId == nil || !isTargetSessionBusy {
                continuousSessionId = sid
            }
            guard continuousSessionId == nil || continuousSessionId == sid else { return }
            ingestAssistantReply(sessionId: sid, seq: seq, fullText: fullText, isFinal: false)

        case .assistantDone(let sid, let seq, let fullText):
            guard continuousSessionId == nil || continuousSessionId == sid else { return }
            ingestAssistantReply(sessionId: sid, seq: seq, fullText: fullText, isFinal: true)
        }
    }

    private func ingestAssistantReply(sessionId: String, seq: Int, fullText: String, isFinal: Bool) {
        if let baseline = baselineReplySeqBySession[sessionId], seq <= baseline {
            return
        }
        let key = "\(sessionId)#\(seq)"
        if activeStreamingReplyKey != key {
            activeStreamingReplyKey = key
            speechSegmenter.reset()
        }
        assistantReplyFullText = fullText
        if !isUserSpeakingContinuousUtterance {
            let preview = AssistantSubtitleFormatter.formatCapsulePreview(fullText)
            if !preview.isEmpty {
                assistantReplyPreview = preview
                continuousTransientStatus = nil
            }
            if voiceReplyEnabled {
                let sentences = speechSegmenter.ingest(seq: seq, fullText: fullText, isFinal: isFinal)
                if !sentences.isEmpty {
                    assistantSpeaker.enqueue(sentences: sentences)
                }
            }
        }
        if isFinal {
            baselineReplySeqBySession[sessionId] = seq
        }
    }

    private func startContinuousSessionMonitor() {
        continuousMonitorTask?.cancel()
        let socketPath = bridgeSocketPath
        continuousMonitorTask = Task { [weak self] in
            let monitorClient = HostBridgeClient(socketPath: socketPath, timeoutSec: 3)
            defer { monitorClient.disconnect() }
            var failureCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                if Task.isCancelled { break }
                let snapshot = try? await Task.detached {
                    // Pass nil so the bridge dynamically resolves whichever DSH session is currently active.
                    try monitorClient.sessionState(sessionId: nil)
                }.value
                guard !Task.isCancelled, let self, self.isContinuousSessionActive else { break }

                guard let snapshot else {
                    failureCount += 1
                    if failureCount >= 4 {
                        self.bridgeConnected = false
                        if !self.hasFailedContinuousPrompt {
                            self.continuousTransientStatus = "等待连接 DSH · 连通后自动就绪"
                        }
                    }
                    continue
                }

                let reconnected = !self.bridgeConnected
                failureCount = 0
                self.bridgeConnected = true
                if reconnected {
                    Task { [weak self] in await self?.refreshDshModelState() }
                }

                let sessionChanged = (self.continuousSessionId != snapshot.sessionId)
                if sessionChanged {
                    self.continuousSessionId = snapshot.sessionId
                    if let existingReply = snapshot.assistantReply, !existingReply.streaming,
                       self.baselineReplySeqBySession[snapshot.sessionId] == nil {
                        self.baselineReplySeqBySession[snapshot.sessionId] = existingReply.seq
                    }
                } else if let reply = snapshot.assistantReply {
                    self.ingestAssistantReply(
                        sessionId: snapshot.sessionId,
                        seq: reply.seq,
                        fullText: reply.text,
                        isFinal: !reply.streaming
                    )
                }

                let wasBusy = self.isTargetSessionBusy
                self.isTargetSessionBusy = snapshot.isBusy
                self.targetSessionNeedsInput = snapshot.needsInput
                if self.continuousTransientStatus?.contains("等待连接 DSH") == true {
                    self.continuousTransientStatus = nil
                }
                if wasBusy, !snapshot.isBusy, !self.hasFailedContinuousPrompt,
                   !self.isUserSpeakingContinuousUtterance {
                    self.continuousTransientStatus = nil
                }
            }
        }
    }

    // MARK: - Push-to-Talk Local Speech (zh-CN, Strictly On-Device)

    func triggerSpeakFromMenuBar() {
        guard isServiceEnabled else { return }
        if continuousVoiceEnabled {
            if isContinuousSessionActive {
                stopContinuousSession(resetHUD: true)
            } else {
                Task { await startContinuousSession() }
            }
            return
        }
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
    @FocusState private var isComposerFocused: Bool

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
        case .listening: return model.isContinuousSessionActive && model.isContinuousComposerExpanded
        default: return false
        }
    }

    private var borderColor: Color {
        switch model.capsuleState {
        case .listening:
            if model.isContinuousSessionActive && model.isContinuousMicMuted {
                return Color.orange.opacity(0.45)
            }
            return Color.accentColor.opacity(0.45)
        case .awaitingConfirmation: return Color.orange.opacity(0.70)
        case .completed: return Color.green.opacity(0.45)
        case .interrupted(_, let warn): return warn ? Color.orange.opacity(0.45) : Color.primary.opacity(0.14)
        default: return Color.primary.opacity(0.14)
        }
    }

    // 1. Listening Capsule
    private func listeningView(handsFree: Bool) -> some View {
        if model.isContinuousSessionActive {
            return AnyView(continuousListeningView)
        }
        return AnyView(standardListeningView(handsFree: handsFree))
    }

    private var continuousPrimaryDisplayLine: (text: String, isPrimaryTone: Bool, fullHelp: String) {
        if !model.partialPreviewText.isEmpty {
            return (model.partialPreviewText, true, model.partialPreviewText)
        }
        if !model.assistantReplyPreview.isEmpty {
            let full = model.assistantReplyFullText.isEmpty ? model.assistantReplyPreview : model.assistantReplyFullText
            return (model.assistantReplyPreview, true, full)
        }
        return (model.continuousStatusLine, false, model.continuousStatusLine)
    }

    private var continuousListeningView: some View {
        let primaryLine = continuousPrimaryDisplayLine
        let hasActiveWork = model.isTargetSessionBusy || model.isContinuousToolExecuting || model.isAssistantSpeaking

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                continuousLeftIndicator
                    .frame(width: 28, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(primaryLine.text)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(primaryLine.isPrimaryTone ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(primaryLine.fullHelp)
                    Text(model.continuousSubheadline)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if model.hasFailedContinuousPrompt {
                    Button {
                        model.retryFailedContinuousPrompt()
                    } label: {
                        Text("重试")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                            .background(Capsule().fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                    .help("重试刚才未发出的语音指令")
                }

                if hasActiveWork {
                    Button {
                        model.interruptCurrentWorkKeepingSession(reason: .userStopButton)
                    } label: {
                        Text("停止")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                            .background(Capsule().fill(Color.red))
                    }
                    .buttonStyle(.plain)
                    .help("停止当前动作与生成，保持麦克风继续聆听 (Esc)")
                }

                Button {
                    model.toggleContinuousMicMute()
                } label: {
                    Label(
                        model.isContinuousMicMuted ? "恢复" : "静音",
                        systemImage: model.isContinuousMicMuted ? "mic.slash.fill" : "mic.fill"
                    )
                    .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(model.isContinuousMicMuted ? .orange : nil)
                .controlSize(.small)
                .help(model.isContinuousMicMuted ? "恢复麦克风聆听" : "静音麦克风，保持当前会话与任务不中断")

                Button {
                    model.toggleContinuousComposer()
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.bordered)
                .tint(model.isContinuousComposerExpanded ? .accentColor : nil)
                .controlSize(.small)
                .help("展开或收起打字输入框 (⌘D)")
                .accessibilityLabel("打字")

                Button {
                    model.toggleVoiceReply()
                } label: {
                    Image(systemName: model.voiceReplyEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(model.voiceReplyEnabled ? "关闭语音回话朗读（仍显示文字字幕）" : "开启语音回话朗读")
                .accessibilityLabel("语音回话")

                Button("结束") {
                    model.stopContinuousSession(resetHUD: true)
                }
                .font(.system(size: 11, weight: .medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("结束实时语音会话并收起浮层")
            }

            if model.isContinuousComposerExpanded {
                Divider().opacity(0.4)
                HStack(spacing: 8) {
                    TextField("输入对话或指令，回车直接发送…", text: $model.continuousComposerText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .focused($isComposerFocused)
                        .onSubmit {
                            model.submitContinuousTypedPrompt()
                        }

                    let canSendTyped = !model.continuousComposerText
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                    Button {
                        model.submitContinuousTypedPrompt()
                    } label: {
                        Text("发送")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(canSendTyped ? Color.white : Color.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                Capsule().fill(
                                    canSendTyped ? Color.accentColor : Color.primary.opacity(0.08)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSendTyped)
                }
                .onAppear {
                    isComposerFocused = true
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 500, height: model.isContinuousComposerExpanded ? 104 : 60)
    }

    @ViewBuilder
    private var continuousLeftIndicator: some View {
        if model.isContinuousMicMuted {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.orange)
        } else if model.isAssistantSpeaking {
            speakingBars
        } else {
            waveformBars
        }
    }

    private var speakingBars: some View {
        let heights: [CGFloat] = [11, 18, 15, 10]
        return HStack(spacing: 3) {
            ForEach(0..<4, id: \.self) { i in
                Capsule()
                    .fill(Color.accentColor.gradient)
                    .frame(width: 3.5, height: heights[i])
            }
        }
    }

    private func standardListeningView(handsFree: Bool) -> some View {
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
                    Task { await model.requestPermissions() }
                } label: {
                    Text("去授权")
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
                    Image(systemName: heroIcon)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(heroTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
                    Text(heroSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(model.isServiceEnabled ? Color.white.opacity(0.82) : Color.secondary.opacity(0.7))
                }

                Spacer()

                Text(model.isCustomHotkeySelected
                     ? model.activeHotkeyShortcut.compactLabel
                     : shortHotkeyLabel(model.hotkeyPreset))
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
        if model.isHoldingToTalk || model.isContinuousSessionActive {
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

    private var heroIcon: String {
        if model.continuousVoiceEnabled {
            if model.isContinuousSessionActive {
                return model.isContinuousMicMuted ? "mic.slash.fill" : "waveform"
            }
            return "mic.fill"
        }
        return model.isHoldingToTalk ? "stop.fill" : "mic.fill"
    }

    private var heroTitle: String {
        if model.continuousVoiceEnabled {
            if model.isContinuousSessionActive {
                return model.isContinuousMicMuted ? "实时语音（已静音）" : "实时语音聆听中"
            }
            return "开启实时语音"
        }
        return model.isHoldingToTalk ? "结束说话并发送" : "立即说话"
    }

    private var heroSubtitle: String {
        if model.continuousVoiceEnabled {
            return model.isContinuousSessionActive
                ? "点击结束 · 胶囊可静音或打字"
                : "默认监听 · 自动断句与语音回话"
        }
        return model.isHoldingToTalk ? "点击完成本次语音指令" : "按住快捷键或点击免手触发"
    }

    // 3. Permissions 3-Card Grid
    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("系统权限")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if model.needsAuthorization {
                    Button {
                        Task { await model.requestPermissions() }
                    } label: {
                        HStack(spacing: 4) {
                            if model.activePermissionRequest != nil {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            Text(model.activePermissionRequest == nil ? "一键授权" : "正在授权")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.orange)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.activePermissionRequest != nil)
                    .help("依次请求所需权限；若已拒绝，则打开对应的系统设置")
                }
            }

            HStack(spacing: 7) {
                PermissionTile(
                    icon: model.micPermissionOK ? "mic.fill" : "mic.slash.fill",
                    title: "麦克风",
                    granted: model.micPermissionOK,
                    statusLabel: microphoneStatusLabel,
                    busy: model.activePermissionRequest != nil
                ) {
                    Task { await model.requestPermission(.microphone) }
                }
                .disabled(model.micPermissionOK || model.activePermissionRequest != nil)

                PermissionTile(
                    icon: model.selectedEngine == .sherpaOnnx ? "cpu" : "waveform.and.mic",
                    title: model.selectedEngine == .sherpaOnnx ? "本地模型" : "离线语音",
                    granted: model.speechPermissionOK,
                    statusLabel: speechStatusLabel,
                    busy: model.activePermissionRequest != nil && model.selectedEngine == .appleSpeech
                ) {
                    if model.selectedEngine == .sherpaOnnx {
                        model.showSherpaSetup()
                    } else {
                        Task { await model.requestPermission(.speechRecognition) }
                    }
                }
                .disabled(model.speechPermissionOK || model.activePermissionRequest != nil)

                PermissionTile(
                    icon: "hand.raised.fill",
                    title: "辅助功能",
                    granted: model.axTrusted,
                    statusLabel: model.axTrusted ? "已授权" : "去设置",
                    busy: model.activePermissionRequest != nil
                ) {
                    Task { await model.requestPermission(.accessibility) }
                }
                .disabled(model.axTrusted || model.activePermissionRequest != nil)
            }

            if let notice = model.permissionNotice {
                permissionNoticeView(notice)
            }
        }
    }

    private var microphoneStatusLabel: String {
        switch model.capabilities.microphoneAuthorizationStatus {
        case "authorized": return "已授权"
        case "notDetermined": return "授权"
        case "restricted": return "受限制"
        default: return "去设置"
        }
    }

    private var speechStatusLabel: String {
        if model.selectedEngine == .sherpaOnnx {
            return model.speechPermissionOK ? "已就绪" : "去配置"
        }
        switch model.capabilities.authorizationStatus {
        case "authorized": return model.speechPermissionOK ? "已就绪" : "检查资源"
        case "notDetermined": return "授权"
        case "restricted": return "受限制"
        default: return "去设置"
        }
    }

    private func permissionNoticeView(_ notice: PermissionNotice) -> some View {
        let icon: String
        let color: Color
        switch notice.tone {
        case .info:
            icon = "info.circle.fill"
            color = .accentColor
        case .success:
            icon = "checkmark.circle.fill"
            color = .green
        case .error:
            icon = "exclamationmark.circle.fill"
            color = .orange
        }

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(notice.text)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.clearPermissionNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
            .accessibilityLabel("关闭权限提示")
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.08))
        )
        .help(notice.text)
    }

    // 4. Visual Keycap Hotkey Picker
    private var hotkeySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(model.continuousVoiceEnabled ? "实时语音快捷键（点按开启 / 暂停）" : "按住说话快捷键")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.secondary)

            LazyVGrid(columns: hotkeyColumns, spacing: 7) {
                ForEach(HotkeyPreset.allCases) { preset in
                    let selected = (!model.isCustomHotkeySelected && preset == model.hotkeyPreset)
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

            Button {
                if model.isRecordingHotkey {
                    model.cancelHotkeyRecording()
                } else {
                    model.startHotkeyRecording()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(customRowHighlight ? Color.accentColor : Color.secondary)
                    Text("自定义")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                    Spacer(minLength: 4)
                    Text(customShortcutTrailingLabel)
                        .font(.system(size: 11.5, weight: customRowHighlight ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(customRowHighlight ? Color.accentColor : Color.primary)
                    if model.isCustomHotkeySelected && !model.isRecordingHotkey {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(customRowHighlight ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            customRowHighlight ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                            lineWidth: customRowHighlight ? 1.1 : 0.7
                        )
                )
            }
            .buttonStyle(.plain)
            .help("点击后按下新的快捷键组合，Esc 取消录制")
            .accessibilityLabel("自定义快捷键")

            if let hint = customHotkeyHint {
                Text(hint.text)
                    .font(.system(size: 10))
                    .foregroundStyle(hint.isWarning ? Color.orange : Color.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var customRowHighlight: Bool {
        model.isRecordingHotkey || model.isCustomHotkeySelected
    }

    private var customShortcutTrailingLabel: String {
        if model.isRecordingHotkey { return "按下快捷键…" }
        return model.customHotkey?.compactLabel ?? "点击录制"
    }

    private var customHotkeyHint: (text: String, isWarning: Bool)? {
        if model.isRecordingHotkey {
            if let error = model.hotkeyRecordingError {
                return (error, true)
            }
            return ("请按下新组合键（需含修饰键，Esc 取消）", false)
        }
        if model.isCustomHotkeySelected, let conflict = model.customHotkey?.systemConflictHint {
            return (conflict, true)
        }
        return nil
    }

    // 5. Grouped Model, Engine, Phase 3 Crop & Connection Health Card
    private var settingsCard: some View {
        VStack(spacing: 0) {
            modelSection

            if let error = model.dshModelError {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .help(error)
            }

            Divider().opacity(0.45).padding(.horizontal, 12)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("实时连续语音")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text("开启即默认监听 · 接管不断麦")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.continuousVoiceEnabled },
                    set: { model.setContinuousVoiceEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("实时连续语音")
                .help("开启后默认常驻聆听、静音自动断句发送并支持随时插话")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("语音回话")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text("本机流式朗读回复 · 开口即打断")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.voiceReplyEnabled },
                    set: { model.setVoiceReplyEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("语音回话")
                .help("开启或关闭本机语音合成朗读 DSH 的回复内容")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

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

    private var modelSection: some View {
        HStack(spacing: 8) {
            Text("执行模型")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary)
            Spacer()
            Menu {
                Button("恢复默认") {
                    Task { await model.restoreDshDefaultModel() }
                }
                .disabled(model.isUsingDshDefaultModel)

                Text("默认：\(model.dshDefaultModelTitle)")

                Divider()

                if model.isDshModelLoading, model.dshModelState == nil {
                    Text("正在读取模型…")
                } else if model.dshModelState?.providers.isEmpty != false {
                    Text("暂无可用模型")
                } else {
                    ForEach(model.dshModelState?.providers ?? []) { provider in
                        Section(provider.name) {
                            ForEach(provider.models) { item in
                                Button {
                                    Task { await model.selectDshModel(provider: item.provider, model: item.model) }
                                } label: {
                                    HStack {
                                        Text(item.name)
                                        Spacer()
                                        if model.dshModelState?.current.provider == item.provider,
                                           model.dshModelState?.current.model == item.model {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if let failures = model.dshModelState?.failures, !failures.isEmpty {
                    Divider()
                    Text("部分提供方不可用：\(failures.joined(separator: "、"))")
                }
            } label: {
                HStack(spacing: 4) {
                    if model.isDshModelLoading || model.isSelectingDshModel {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(model.dshCurrentModelTitle)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 168)
                }
            }
            .menuStyle(.borderlessButton)
            .disabled(
                !model.bridgeConnected
                || model.isSelectingDshModel
                || (model.isDshModelLoading && model.dshModelState == nil)
            )
            .accessibilityLabel("执行模型")
            .accessibilityValue(model.dshCurrentModelTitle)
            .help("选择 DSH 当前会话下一次请求使用的模型")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func engineSegment(title: String, kind: ASREngineKind) -> some View {
        let active = (model.selectedEngine == kind)
        return Button {
            if model.selectedEngine != kind, model.isContinuousSessionActive {
                model.stopContinuousSession(resetHUD: false)
            }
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
    let statusLabel: String
    let busy: Bool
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
                    if busy {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(granted ? Color.green : Color.orange)
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(busy ? "请稍候" : statusLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(granted || busy ? Color.secondary : Color.orange)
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
        .help("\(title)：\(statusLabel)")
    }
}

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
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.refreshPermissionsAsync()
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
            model.isContinuousMicMuted = false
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
            model.isAssistantSpeaking = true
            model.assistantReplyFullText = "我已经用蓝色箭头帮你标出右上角的执行模型菜单了，直接点击就能切换。"
            model.assistantReplyPreview = AssistantSubtitleFormatter.formatCapsulePreview(model.assistantReplyFullText)
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-replying-\(name).png"),
                colorScheme: colorScheme
            )

            model.isAssistantSpeaking = false
            model.isTargetSessionBusy = false
            model.assistantReplyPreview = ""
            model.assistantReplyFullText = ""
            model.isContinuousMicMuted = true
            try render(
                CapsuleHUDView(model: model),
                to: directory.appendingPathComponent("voicedesk-capsule-muted-\(name).png"),
                colorScheme: colorScheme
            )

            model.isContinuousMicMuted = false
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
    private let model = VoiceDeskViewModel()
    private var menuBarController: MenuBarController?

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
        menuBarController = MenuBarController(model: model)
        model.startService()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshPermissionsAsync()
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
