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

/// Explicit pipeline route badge displayed inside the compact Dynamic-Island capsule
/// so the user always knows whether a turn ran via Tier-0 Direct, Tier-1 Local FastBrain, or Tier-2 DSH Agent.
enum VoiceRouteBadge: Equatable, Sendable {
    case tier0Direct
    case localFastBrain
    case localVision
    case dshAgent(modelHint: String?)

    var shortTitle: String {
        switch self {
        case .tier0Direct: return "直达"
        case .localFastBrain: return "快脑"
        case .localVision: return "视觉"
        case .dshAgent: return "DSH"
        }
    }

    var systemImage: String {
        switch self {
        case .tier0Direct: return "bolt.fill"
        case .localFastBrain: return "cpu"
        case .localVision: return "eye.fill"
        case .dshAgent: return "sparkles"
        }
    }

    var helpDescription: String {
        switch self {
        case .tier0Direct:
            return "Tier-0 本地确定性直达（10ms 内打开目标，不调用大模型）"
        case .localFastBrain:
            return "Tier-1 本机 MLX 快脑（Qwen3.5-4B，纯本地不走云端）"
        case .localVision:
            return "Tier-1.5 本机 MLX 视觉（Qwen3.5-4B，纯本地看屏，不上传截图）"
        case .dshAgent(let model):
            if let model, !model.isEmpty {
                return "Tier-2 后台 DSH 执行面（当前模型：\(model)）"
            }
            return "Tier-2 后台 DSH 执行面（云端大模型 + MCP 桌面工具）"
        }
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
    var screenRecordingTrusted: Bool = VisionInspector.hasScreenRecordingPermission()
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
    var followActiveDshSession: Bool = UserDefaults.standard.object(
        forKey: "VoiceDesk.followActiveDshSession"
    ) as? Bool ?? false
    var localFastBrainEnabled: Bool = UserDefaults.standard.object(
        forKey: "VoiceDesk.localFastBrainEnabled"
    ) as? Bool ?? true
    var localVisionEnabled: Bool = UserDefaults.standard.object(
        forKey: "VoiceDesk.localVisionEnabled"
    ) as? Bool ?? true
    var fastBrainReady: Bool = false
    var fastBrainVisionReady: Bool = false
    var neuralTTSReady: Bool = false
    var fastBrainStatusText: String = "等待启动"
    var isFastBrainThinking: Bool = false
    var isContinuousSessionActive: Bool = false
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
    var activeVoiceRoute: VoiceRouteBadge?
    var failedContinuousPromptText: String?
    var currentAudioRoute: AudioRouteSnapshot = AudioOutputRouteInspector.currentSnapshot()
    var isHardwareAECActive: Bool = false
    var diagnosticEntries: [VoiceDiagnosticEntry] = []

    var hasFailedContinuousPrompt: Bool { failedContinuousPromptText != nil }

    var hasContinuousActiveWork: Bool {
        isFastBrainThinking || isTargetSessionBusy || isContinuousToolExecuting || isAssistantSpeaking
    }

    var hasContinuousExtraAction: Bool {
        hasFailedContinuousPrompt || (targetSessionNeedsInput && pendingConfirmation == nil)
    }

    var hasContinuousRichContent: Bool {
        !partialPreviewText.isEmpty
            || !assistantReplyPreview.isEmpty
            || hasContinuousActiveWork
            || pendingConfirmation != nil
            || hasContinuousExtraAction
            || (continuousTransientStatus != nil && !continuousTransientStatus!.isEmpty)
    }

    var continuousCapsuleContentSize: CGSize {
        if isContinuousComposerExpanded {
            return CGSize(width: 284, height: 84)
        }
        if hasContinuousExtraAction {
            return CGSize(width: 284, height: 58)
        }
        if hasContinuousRichContent {
            return CGSize(width: 268, height: 58)
        }
        // True compact Dynamic-Island resting capsule when idle or muted.
        return CGSize(width: 156, height: 32)
    }

    var continuousCapsulePanelSize: CGSize {
        let inner = continuousCapsuleContentSize
        return CGSize(width: inner.width + 8, height: inner.height + 8)
    }

    var continuousStatusLine: String {
        if pendingConfirmation != nil { return "高危操作待确认" }
        if let continuousTransientStatus, !continuousTransientStatus.isEmpty { return continuousTransientStatus }
        if !bridgeConnected { return "等待 DSH" }
        if targetSessionNeedsInput { return "DSH 等待确认" }
        if isContinuousToolExecuting { return "操作桌面中…" }
        if isTargetSessionBusy { return "思考中…" }
        return "监听中"
    }

    var continuousSubheadline: String {
        if pendingConfirmation != nil { return "高危操作待确认 · 请点卡片或说「打断」" }
        if isAssistantSpeaking { return "正在语音播报 · 开口或按 Esc 即打断" }
        if !bridgeConnected { return "等待连接 DSH · 连通后自动就绪" }
        if isContinuousToolExecuting { return "正在操作桌面 · 动键鼠或按 Esc 即打断并重新监听" }
        if targetSessionNeedsInput { return "DSH 有待处理交互卡片 · 点右侧「切到 DSH」" }
        if isTargetSessionBusy { return "正在生成回复 · 说「打断」或按 Esc 中止并重新监听" }
        return "直接说话 · 说「暂停」静默休眠 · ⌃⌥D 打字 · 可拖动"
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

    var dshAuxiliaryModelTitle: String? {
        guard let selection = dshModelState?.auxiliarySelection else { return nil }
        return dshModelName(for: selection)
    }

    var dshEffectiveDefaultSelection: BridgeModelSelection? {
        guard let state = dshModelState else { return nil }
        return followActiveDshSession ? state.defaultSelection : state.preferredVoiceModel
    }

    var dshEffectiveDefaultLabel: String {
        guard let state = dshModelState else { return "默认：未知" }
        if !followActiveDshSession, let aux = state.auxiliarySelection {
            return "默认（辅助）：\(dshModelName(for: aux))"
        }
        return "默认（主模型）：\(dshModelName(for: state.defaultSelection))"
    }

    var isUsingDshDefaultModel: Bool {
        guard let state = dshModelState, let target = dshEffectiveDefaultSelection else { return false }
        return state.current == target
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
    @ObservationIgnored let dualEsc: DualEscDetector
    @ObservationIgnored let controlCoordinator = ControlChannelCoordinator()
    @ObservationIgnored var sharedBridgeClient: HostBridgeClient?
    @ObservationIgnored var sharedBridgePath: String = ""
    @ObservationIgnored var controlSubscriber: LocalControlEventSubscriber?
    @ObservationIgnored var bridgeEventSubscriber: HostBridgeEventSubscriber?
    @ObservationIgnored let capsuleController = CapsuleHUDController()
    @ObservationIgnored let highlightOverlay = HighlightOverlayController()
    @ObservationIgnored let annotationOverlay = AnnotationOverlayController()
    /// Single unified VPIO AEC full-duplex audio graph shared by BOTH capture and ALL TTS/earcon playback.
    @ObservationIgnored let fullDuplexAudioEngine = FullDuplexAudioEngine()
    @ObservationIgnored let assistantSpeaker: AssistantVoiceSpeaker
    @ObservationIgnored var speechSegmenter = AssistantSpeechSegmenter()
    @ObservationIgnored var sessionFSM = VoiceSessionStateMachine()
    @ObservationIgnored var lastUserUtteranceText: String = ""
    @ObservationIgnored var baselineReplySeqBySession: [String: Int] = [:]
    @ObservationIgnored var activeStreamingReplyKey: String = ""
    /// Session ID where the user explicitly spoke or typed via VoiceDesk; prevents unrelated background DSH coding tasks from hijacking speakers.
    @ObservationIgnored var voiceConversationSessionId: String?
    /// Tracks rolling reuse (idle timeout / calendar day / turn cap) for VoiceDesk's dedicated voice assistant sessions.
    @ObservationIgnored var dedicatedSessionTracker = DedicatedVoiceSessionTracker()
    @ObservationIgnored let dedicatedSessionPolicy = DedicatedVoiceSessionPolicy.default

    @ObservationIgnored var cachedSpeechRecognizer: SFSpeechRecognizer?
    @ObservationIgnored var leaseAllowedWindowIds: Set<Int> = []
    @ObservationIgnored var audioEngine: AVAudioEngine?
    @ObservationIgnored var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored var sherpaBuffer: SherpaPCMRecorderBuffer?
    @ObservationIgnored var finishTimeoutTask: Task<Void, Never>?
    @ObservationIgnored var autoHideTimer: Timer?
    @ObservationIgnored var toastGeneration: UInt64 = 0
    @ObservationIgnored var permissionRefreshGeneration: UInt64 = 0
    @ObservationIgnored var dshModelGeneration: UInt64 = 0
    @ObservationIgnored let continuousVoiceController: ContinuousVoiceController
    @ObservationIgnored var continuousMonitorTask: Task<Void, Never>?
    @ObservationIgnored var continuousDeliveryTail: Task<Void, Never>?
    @ObservationIgnored var continuousGeneration: UInt64 = 0
    @ObservationIgnored var serviceGeneration: UInt64 = 0
    @ObservationIgnored var pauseEarconCleanupTask: Task<Void, Never>?
    @ObservationIgnored var failedContinuousRequestId: String?
    @ObservationIgnored var isUserSpeakingContinuousUtterance: Bool = false
    @ObservationIgnored var previousFrontmostAppBeforeConfirmation: NSRunningApplication?
    @ObservationIgnored var voicePromptConditionedSessions: Set<String> = []
    @ObservationIgnored var voiceModelSyncedSessions: Set<String> = []
    @ObservationIgnored var wasControlConnected: Bool = false
    @ObservationIgnored var userExplicitlyStoppedGate: Bool = false
    @ObservationIgnored let diagnosticsBuffer = VoiceDiagnosticsRingBuffer(capacity: 60)
    @ObservationIgnored let turnTraceLogger = VoiceTurnTraceLogger()
    @ObservationIgnored var diagnosticsWindowController: VoiceDiagnosticsWindowController?
    @ObservationIgnored let fastBrainProcessManager = MLXBrainProcessManager()
    @ObservationIgnored lazy var fastBrainClient = FastBrainClient(baseURL: fastBrainProcessManager.baseURL)
    @ObservationIgnored var fastBrainOrchestrator = FastBrainOrchestrator()
    @ObservationIgnored var fastBrainHealthTask: Task<Void, Never>?
    @ObservationIgnored var activeFastBrainTurnTask: Task<Void, Never>?
    @ObservationIgnored var replyAutoCollapseTask: Task<Void, Never>?
    @ObservationIgnored var lastDispatchedDSHGoal: String?
    @ObservationIgnored var lastDispatchedDSHPayload: String?
    @ObservationIgnored var rateLimitedProvidersUntil: [String: TimeInterval] = [:]
    @ObservationIgnored var dshAutoFailoverAttempts: Int = 0
    @ObservationIgnored var fastBrainReplySeq: Int = 100_000
    @ObservationIgnored var fastBrainLoggedFirstTokenSeq: Int = 0
    @ObservationIgnored var dshTurnWatchdog = DSHTurnOutcomeWatchdog()
    @ObservationIgnored var thinkingFallbackTask: Task<Void, Never>?
    @ObservationIgnored var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored var pollTask: Task<Void, Never>?
    @ObservationIgnored var lastOverlayTimestamp: UInt64 = 0
    @ObservationIgnored var lastAnnotationTimestamp: UInt64 = 0
    @ObservationIgnored var lastMouseLocation: NSPoint?

    // Event monitors (torn down cleanly when paused or exiting)
    @ObservationIgnored var localKeyDownMonitor: Any?
    @ObservationIgnored var localKeyUpMonitor: Any?
    @ObservationIgnored var localFlagsMonitor: Any?
    @ObservationIgnored var globalKeyDownMonitor: Any?
    @ObservationIgnored var globalKeyUpMonitor: Any?
    @ObservationIgnored var globalFlagsMonitor: Any?
    @ObservationIgnored var globalMouseMonitor: Any?
    @ObservationIgnored var hotkeyRecordingMonitor: Any?
    @ObservationIgnored var hotkeyCurrentlyHeld: Bool = false
    @ObservationIgnored var wakeObserver: NSObjectProtocol?
    @ObservationIgnored var screenObserver: NSObjectProtocol?
    @ObservationIgnored var appActivateObserver: NSObjectProtocol?
    @ObservationIgnored var latestDesktopContext = DesktopContextSnapshot()
    @ObservationIgnored var desktopContextTask: Task<Void, Never>?

    init() {
        self.dualEsc = DualEscDetector(gate: gate, maxIntervalMs: 300)
        self.assistantSpeaker = AssistantVoiceSpeaker(audioEngine: fullDuplexAudioEngine)
        self.continuousVoiceController = ContinuousVoiceController(audioEngine: fullDuplexAudioEngine)
        self.assistantSpeaker.onSpeakingStateChanged = { [weak self] speaking in
            guard let self else { return }
            self.isAssistantSpeaking = speaking
            self.sessionFSM.markAssistantSpeaking(speaking)
            if !speaking, self.isContinuousSessionActive, !self.isUserSpeakingContinuousUtterance {
                self.continuousVoiceController.rotateCleanUtteranceIfIdle()
                self.scheduleCapsuleAutoCollapse(afterSeconds: 5.0)
            }
            self.onStateChanged?()
        }
        let brainClient = self.fastBrainClient
        self.assistantSpeaker.neuralTTSStreamProvider = { text in
            brainClient.streamSpeechPCM(text: text, voice: "Vivian", speed: 1.05, streamingInterval: 0.45)
        }
        self.assistantSpeaker.neuralTTSProvider = { text in
            try await brainClient.synthesizeSpeech(text: text, voice: "Vivian", speed: 1.05)
        }
        self.assistantSpeaker.onCancelRemoteSynthesis = {
            brainClient.cancelActiveSpeech()
        }
    }

    func activeBridgeClient() -> HostBridgeClient {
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
                self.recordDiagnostic(.system, summary: "系统从休眠唤醒，正在恢复音频与连接")
                self.refreshPermissionsAsync()
                await self.probeConnections()
                _ = await self.ensureDefaultGlobalLease()
                if self.isContinuousSessionActive {
                    // Give CoreAudio / Bluetooth headsets ~600ms to finish reconnecting after wake.
                    try? await Task.sleep(for: .milliseconds(600))
                    guard self.isContinuousSessionActive else { return }
                    self.refreshAudioRouteInfo()
                    self.continuousVoiceController.restartIfRunning(reason: "system_wake")
                    self.startBridgeEventSubscriber()
                }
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
                    self.capsuleController.handleScreenParametersChanged()
                    self.syncCapsuleUI()
                }
            }
        }
        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshDesktopContextAsync(rotateASRIfIdle: true)
            }
        }
        refreshDesktopContextAsync(rotateASRIfIdle: false)
    }

    func refreshDesktopContextAsync(rotateASRIfIdle: Bool) {
        desktopContextTask?.cancel()
        desktopContextTask = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                DesktopContextReader.capture(timeBudgetMs: 15.0)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.latestDesktopContext = snapshot
            if rotateASRIfIdle, self.isContinuousSessionActive {
                let sig = "\(snapshot.frontmostBundleId ?? "")|\(snapshot.windowTitle ?? "")|\(snapshot.activeURL ?? "")"
                self.continuousVoiceController.refreshContextualHintsIfIdle(contextSignature: sig)
            }
        }
    }

    private func removeSystemObservers() {
        desktopContextTask?.cancel()
        desktopContextTask = nil
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        if let obs = appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appActivateObserver = nil
        }
    }

    // MARK: - Service Lifecycle (Enable / Pause / Shutdown)

    func startService(userInitiated: Bool = false) {
        pauseEarconCleanupTask?.cancel()
        pauseEarconCleanupTask = nil
        serviceGeneration &+= 1
        let gen = serviceGeneration
        isServiceEnabled = true
        refreshPermissions()
        refreshWindows()
        if selectedEngine == .appleSpeech, cachedSpeechRecognizer == nil {
            cachedSpeechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        }
        installMonitors()
        installSystemObservers()
        startEventPushAndReconcile()
        if localFastBrainEnabled {
            startLocalFastBrainMonitor()
        }
        recordDiagnostic(.system, summary: userInitiated ? "已手动开启 VoiceDesk 服务与监听" : "VoiceDesk 服务已启动")
        Task {
            await probeConnections()
            guard self.isServiceEnabled, self.serviceGeneration == gen else { return }
            _ = await ensureDefaultGlobalLease()
            guard self.isServiceEnabled, self.serviceGeneration == gen else { return }
            // Auto-enter continuous listening whenever enabled and permissions are ready.
            if self.continuousVoiceEnabled,
               self.selectedEngine == .appleSpeech,
               !self.isContinuousSessionActive {
                if self.isSpeechReady || userInitiated {
                    await self.startContinuousSession(autoTriggered: !userInitiated)
                }
            }
            onStateChanged?()
        }
        onStateChanged?()
    }

    /// Complete silent pause: stops microphone, ASR, MLX local brain, DSH/MCP polling,
    /// and global hotkey monitors. Only manual "开启" from the menu bar resumes the app.
    func pauseService(reason: String = "手动暂停", playEarcon: Bool = false) {
        pauseEarconCleanupTask?.cancel()
        pauseEarconCleanupTask = nil
        serviceGeneration &+= 1
        let gen = serviceGeneration
        let shouldPlayEarcon = playEarcon && voiceReplyEnabled

        isServiceEnabled = false
        stopContinuousSession(resetHUD: false)
        fastBrainHealthTask?.cancel()
        fastBrainHealthTask = nil
        activeFastBrainTurnTask?.cancel()
        activeFastBrainTurnTask = nil
        isFastBrainThinking = false
        fastBrainReady = false
        fastBrainVisionReady = false
        neuralTTSReady = false
        assistantSpeaker.useNeuralTTS = false
        fastBrainStatusText = "已暂停"
        fastBrainProcessManager.stop()
        desktopContextTask?.cancel()
        desktopContextTask = nil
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
        controlConnected = false
        wasControlConnected = false
        bridgeConnected = false
        dshModelError = nil
        cachedSpeechRecognizer = nil
        sharedBridgeClient?.disconnect()
        sharedBridgeClient = nil
        pollTask?.cancel()
        pollTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        leaseAllowedWindowIds.removeAll()
        transitionToIdle()
        recordDiagnostic(.system, summary: "已暂停（已停止监听与所有后台运行）", detail: reason)

        if shouldPlayEarcon {
            assistantSpeaker.playEarcon(.listeningPaused)
            pauseEarconCleanupTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled, !self.isServiceEnabled, self.serviceGeneration == gen else { return }
                self.fullDuplexAudioEngine.stopCapture()
            }
        }
        onStateChanged?()
    }

    func toggleService() {
        if isServiceEnabled {
            pauseService(reason: "菜单栏暂停", playEarcon: false)
        } else {
            startService(userInitiated: true)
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
        fastBrainHealthTask?.cancel()
        fastBrainHealthTask = nil
        activeFastBrainTurnTask?.cancel()
        activeFastBrainTurnTask = nil
        fastBrainProcessManager.stop()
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
        diagnosticsWindowController?.close()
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
                size = continuousCapsulePanelSize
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

    func syncContinuousCapsuleFrame() {
        guard case .listening = capsuleState, isContinuousSessionActive else { return }
        capsuleController.resize(
            to: continuousCapsulePanelSize,
            allowKeyForInput: isContinuousComposerExpanded
        )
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

    func cancelAutoHide() {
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
        screenRecordingTrusted = VisionInspector.hasScreenRecordingPermission()
        onStateChanged?()
    }

    func refreshPermissionsAsync() {
        permissionRefreshGeneration &+= 1
        let generation = permissionRefreshGeneration
        Task.detached(priority: .utility) { [weak self] in
            let cap = SpeechEngine.probeCapabilities(localeId: "zh-CN")
            let sherpa = SherpaASRBridge.probe()
            let ax = AXProbe.isAccessibilityTrusted()
            let screen = VisionInspector.hasScreenRecordingPermission()
            await MainActor.run { [weak self] in
                guard let self, self.permissionRefreshGeneration == generation else { return }
                self.capabilities = cap
                self.sherpaCapabilities = sherpa
                self.axTrusted = ax
                self.screenRecordingTrusted = screen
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

    func applyDshModelState(_ state: HostBridgeModelState) {
        dshModelState = state
        dshModelError = nil
    }

    func refreshDshModelState() async {
        guard bridgeConnected, !isDshModelLoading else { return }
        dshModelGeneration &+= 1
        let generation = dshModelGeneration
        isDshModelLoading = true
        defer { isDshModelLoading = false }
        let client = activeBridgeClient()
        let followActive = followActiveDshSession
        let pinnedContinuousSid = isContinuousSessionActive ? continuousSessionId : nil
        let trackedDedicatedSid = dedicatedSessionTracker.sessionId
        let policy = dedicatedSessionPolicy
        do {
            let state = try await Task.detached { () throws -> HostBridgeModelState in
                if followActive {
                    if let sid = pinnedContinuousSid, !sid.isEmpty {
                        if let matched = try? client.modelState(sessionId: sid) {
                            return matched
                        }
                    }
                    return try client.modelState(sessionId: nil)
                }
                if let sid = pinnedContinuousSid ?? trackedDedicatedSid, !sid.isEmpty {
                    if let matched = try? client.modelState(sessionId: sid) {
                        return matched
                    }
                }
                // Read-only lookup: prefer an existing recent dedicated voice session without creating one prematurely.
                if let items = try? client.listSessions(),
                   let reusable = policy.pickReusableSession(from: items),
                   let matched = try? client.modelState(sessionId: reusable.sessionId) {
                    return matched
                }
                return try client.modelState(sessionId: nil)
            }.value
            guard generation == dshModelGeneration else { return }
            applyDshModelState(state)
            let userPinnedModel = UserDefaults.standard.bool(forKey: "VoiceDesk.userPinnedVoiceModel")
            if !followActive && !userPinnedModel && state.current != state.preferredVoiceModel {
                voiceModelSyncedSessions.remove(state.sessionId)
            }
        } catch {
            guard generation == dshModelGeneration else { return }
            recordDiagnostic(.system, summary: "读取 DSH 模型列表失败", detail: error.localizedDescription)
            // Keep showing a working cached model silently instead of contradicting it with a stale error banner.
            if dshModelState == nil {
                dshModelError = "无法读取模型，请点击刷新重试"
            }
        }
    }

    func selectDshModel(provider: String, model: String) async {
        UserDefaults.standard.set(true, forKey: "VoiceDesk.userPinnedVoiceModel")
        let selection = BridgeModelSelection(provider: provider, model: model)
        let followActive = followActiveDshSession
        let pinnedSid = followActive
            ? (isContinuousSessionActive ? (continuousSessionId ?? dshModelState?.sessionId) : dshModelState?.sessionId)
            : (continuousSessionId ?? dedicatedSessionTracker.sessionId)
        let forceRotate = !followActive && dedicatedSessionTracker.needsForcedRotation(policy: dedicatedSessionPolicy)
        let policy = dedicatedSessionPolicy
        await applyDshModelSelection { client in
            if followActive {
                return try client.selectModel(sessionId: pinnedSid, selection: selection)
            }
            let resolution = try client.resolveRollingDedicatedVoiceSession(
                currentSessionId: forceRotate ? nil : pinnedSid,
                forceNew: forceRotate,
                policy: policy
            )
            return try client.selectModel(sessionId: resolution.sessionId, selection: selection)
        }
        if !followActive, let sid = dshModelState?.sessionId, !sid.isEmpty {
            dedicatedSessionTracker.bind(sessionId: sid, resetTurns: forceRotate)
            if isContinuousSessionActive {
                continuousSessionId = sid
            }
        }
    }

    func restoreDshDefaultModel() async {
        UserDefaults.standard.set(false, forKey: "VoiceDesk.userPinnedVoiceModel")
        let followActive = followActiveDshSession
        let pinnedSid = followActive
            ? (isContinuousSessionActive ? (continuousSessionId ?? dshModelState?.sessionId) : dshModelState?.sessionId)
            : (continuousSessionId ?? dedicatedSessionTracker.sessionId)
        let forceRotate = !followActive && dedicatedSessionTracker.needsForcedRotation(policy: dedicatedSessionPolicy)
        let policy = dedicatedSessionPolicy
        await applyDshModelSelection { client in
            if followActive {
                return try client.restoreDefaultModel(sessionId: pinnedSid, preferAuxiliary: false)
            }
            let resolution = try client.resolveRollingDedicatedVoiceSession(
                currentSessionId: forceRotate ? nil : pinnedSid,
                forceNew: forceRotate,
                policy: policy
            )
            return try client.restoreDefaultModel(sessionId: resolution.sessionId, preferAuxiliary: true)
        }
        if !followActive, let sid = dshModelState?.sessionId, !sid.isEmpty {
            dedicatedSessionTracker.bind(sessionId: sid, resetTurns: forceRotate)
            voiceModelSyncedSessions.insert(sid)
            if isContinuousSessionActive {
                continuousSessionId = sid
            }
        }
    }

    func startFreshDedicatedVoiceSession() async {
        guard bridgeConnected else { return }
        let client = activeBridgeClient()
        let userPinnedModel = UserDefaults.standard.bool(forKey: "VoiceDesk.userPinnedVoiceModel")
        let policy = dedicatedSessionPolicy
        let now = Date()
        do {
            let (newSid, syncedModelState) = try await Task.detached { () throws -> (String, HostBridgeModelState?) in
                let resolution = try client.resolveRollingDedicatedVoiceSession(
                    cwd: NSHomeDirectory(),
                    forceNew: true,
                    policy: policy,
                    now: now
                )
                let sid = resolution.sessionId
                var syncedState: HostBridgeModelState?
                if !userPinnedModel {
                    syncedState = try? client.applyPreferredVoiceModel(sessionId: sid)
                }
                return (sid, syncedState)
            }.value
            assistantSpeaker.resetTurnHistory()
            speechSegmenter.reset()
            fastBrainOrchestrator.reset()
            assistantReplyFullText = ""
            assistantReplyPreview = ""
            activeStreamingReplyKey = ""
            dedicatedSessionTracker.bind(sessionId: newSid, now: now, resetTurns: true)
            continuousSessionId = newSid
            voiceConversationSessionId = nil
            voicePromptConditionedSessions.remove(newSid)
            if let syncedModelState {
                applyDshModelState(syncedModelState)
                voiceModelSyncedSessions.insert(newSid)
            }
            isTargetSessionBusy = false
            targetSessionNeedsInput = false
            continuousTransientStatus = "已开启新语音对话 · 直接说话"
            recordDiagnostic(.system, summary: "已手动新建独立语音对话", detail: String(newSid.prefix(24)))
            await refreshDshModelState()
        } catch {
            continuousTransientStatus = "新建对话失败 · 请检查 DSH 连接"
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
            dshModelState?.auxiliarySelection = result.auxiliarySelection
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
        let justReconnected = !wasControlConnected && controlConnected
        wasControlConnected = controlConnected
        if (justReconnected || (isContinuousSessionActive && !reply.gate.isDispatchOpen && !userExplicitlyStoppedGate && pendingConfirmation == nil && !leaseActive)),
           reply.pendingConfirmation == nil {
            if !reply.gate.isDispatchOpen {
                recordDiagnostic(.lease, summary: "MCP 控制通道已恢复，自动续租全局窗口权限")
                Task { [weak self] in _ = await self?.ensureDefaultGlobalLease() }
            }
        }

        if let req = reply.pendingConfirmation {
            if pendingConfirmation == nil {
                if let front = NSWorkspace.shared.frontmostApplication,
                   front.processIdentifier != getpid() {
                    previousFrontmostAppBeforeConfirmation = front
                }
            }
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
        case .screenRecording:
            if !screenRecordingTrusted {
                screenRecordingTrusted = VisionInspector.requestScreenRecordingPermission()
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
        case .screenRecording: ready = screenRecordingTrusted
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
            let suffix = permission == .screenRecording
                ? "请允许 VoiceDesk（授权后可能需要重启应用生效）。"
                : "请允许 VoiceDesk，返回后状态会自动更新。"
            permissionNotice = PermissionNotice(
                tone: .info,
                text: "已打开\(permission.displayName)设置。\(suffix)"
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
                    allowDynamicStandardWindows: true,
                    ttlMs: 15_000
                ), socketPath: cPath)
            }.value
            if reply.ok && reply.gate.isDispatchOpen {
                userExplicitlyStoppedGate = false
                activeTaskId = taskId
                leaseActive = true
                leaseAllowedWindowIds = Set(ids)
                controlConnected = true
                wasControlConnected = true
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

    func frontmostNonSelfWindowId() -> Int? {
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
        let followActive = followActiveDshSession
        let now = Date()
        let policy = dedicatedSessionPolicy
        let currentDedicatedSid = dedicatedSessionTracker.sessionId
        let shouldRotateDedicated = !followActive && dedicatedSessionTracker.needsForcedRotation(now: now, policy: policy)
        let userPinnedModel = UserDefaults.standard.bool(forKey: "VoiceDesk.userPinnedVoiceModel")
        let alreadyConditioned = (!shouldRotateDedicated)
            && (currentDedicatedSid.map { voicePromptConditionedSessions.contains($0) } ?? false)
        let alreadySyncedModel = (!shouldRotateDedicated)
            && (currentDedicatedSid.map { voiceModelSyncedSessions.contains($0) } ?? false)
        do {
            let outcome = try await Task.detached { () throws -> (sessionId: String, createdNew: Bool, conditioned: Bool, modelState: HostBridgeModelState?) in
                let targetSid: String?
                var createdNew = false
                var syncedModelState: HostBridgeModelState?
                if followActive {
                    targetSid = nil
                } else {
                    let resolution = try client.resolveRollingDedicatedVoiceSession(
                        cwd: NSHomeDirectory(),
                        currentSessionId: shouldRotateDedicated ? nil : currentDedicatedSid,
                        forceNew: shouldRotateDedicated,
                        policy: policy,
                        now: now
                    )
                    targetSid = resolution.sessionId
                    createdNew = resolution.createdNew
                    if !userPinnedModel && (createdNew || !alreadySyncedModel || resolution.sessionId != currentDedicatedSid) {
                        syncedModelState = try? client.applyPreferredVoiceModel(sessionId: resolution.sessionId)
                    }
                }
                let shouldInjectVoiceHint = !followActive && (createdNew || !alreadyConditioned)
                let outgoingText = shouldInjectVoiceHint
                    ? Self.formatDedicatedVoiceFirstTurnPrompt(text)
                    : text
                let result = try client.bindAndPrompt(
                    sessionId: targetSid,
                    requestId: requestId,
                    text: outgoingText,
                    taskId: taskId,
                    delivery: "queue",
                    ttlMs: 120_000
                )
                return (result.sessionId, createdNew, shouldInjectVoiceHint, syncedModelState)
            }.value
            if !followActive, !outcome.sessionId.isEmpty {
                dedicatedSessionTracker.recordTurn(sessionId: outcome.sessionId, now: now)
                if outcome.conditioned {
                    voicePromptConditionedSessions.insert(outcome.sessionId)
                }
                if let syncedModelState = outcome.modelState {
                    applyDshModelState(syncedModelState)
                    voiceModelSyncedSessions.insert(outcome.sessionId)
                }
                if outcome.createdNew {
                    recordDiagnostic(.system, summary: "按住说话已自动滚动新建独立语音对话", detail: String(outcome.sessionId.prefix(24)))
                }
            }
            bridgeConnected = true
            fallbackDraftText = ""
            // Stay in `.thinking` while DSH plans; if no MCP execution event arrives within 6 s (e.g. pure text reply), settle cleanly.
            thinkingFallbackTask?.cancel()
            let completionLabel = followActive ? "已投递给 DSH 当前会话" : "已投递给 VoiceDesk 独立语音助手"
            thinkingFallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(6000))
                guard let self, !Task.isCancelled else { return }
                if case .thinking = self.capsuleState {
                    self.capsuleState = .completed(summary: completionLabel)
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

}
