import AVFoundation
import Foundation
import Speech
import VoiceDeskCore
import os

private final class ContinuousUtteranceContext {
    let id = UUID()
    let startedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    let request: SFSpeechAudioBufferRecognitionRequest
    var task: SFSpeechRecognitionTask?
    var latestText: String = ""
    var lastTextChangeUptime: TimeInterval = 0
    var quietSinceTextDuration: TimeInterval = 0
    var isEndpointed: Bool = false
    var isCompleted: Bool = false
    var isSilentRotation: Bool = false
    var isBargeIn: Bool = false
    var stopTriggered: Bool = false
    var didNotifyBargeInSpeech: Bool = false
    var timeoutTask: Task<Void, Never>?

    init(contextualStrings: [String]) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
        }
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }
        self.request = request
    }
}

enum ContinuousVoiceError: LocalizedError {
    case recognizerUnavailable
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable: return "本机离线中文流式识别不可用"
        case .alreadyRunning: return "实时语音已经在运行"
        }
    }
}

/// Full-duplex continuous speech controller backed by the unified `FullDuplexAudioEngine` (VPIO Hardware AEC)
/// and real-time `AcousticBargeInVAD`.
///
/// Key architectural invariants:
///   1. Never creates a second `AVAudioEngine` — shares the single VPIO AEC graph with `AssistantVoiceSpeaker`.
///   2. When hardware VPIO AEC or headphones are active, acoustic VAD stays 100% live during TTS playback
///      and triggers instant (< 80 ms) barge-in without waiting for ASR text heuristics.
///   3. Ambient noise or clicks that produce zero words never tear down the warm on-device `SFSpeechRecognizer` task.
@MainActor
final class ContinuousVoiceController {
    private static let logger = Logger(subsystem: "com.voicedesk.skydive-lite", category: "ContinuousVoice")

    let audioEngine: FullDuplexAudioEngine

    var onAudioLevel: (Double) -> Void = { _ in }
    var onPartialText: (String) -> Void = { _ in }
    var onSpeechStarted: (_ isBargeIn: Bool) -> Void = { _ in }
    var onBargeInSpeech: () -> Void = {}
    var onUtterance: (_ text: String, _ wasBargeIn: Bool) -> Void = { _, _ in }
    var onStopCommand: () -> Void = {}
    var onFatalError: (String) -> Void = { _ in }
    var onRouteRestarted: (String) -> Void = { _ in }
    var onEchoFiltered: (String) -> Void = { _ in }
    var isBargeInContext: () -> Bool = { false }
    /// Returns true only when active work or a confirmation card exists so idle phrases like "停止监听" are not cut short at partial "停止".
    var canTriggerImmediateStop: () -> Bool = { true }
    var isAssistantSpeakingContext: () -> Bool = { false }
    var filterEchoFromRecognizedText: (String) -> String? = { $0 }
    var dynamicContextualStringsProvider: () -> [String] = { [] }

    private var lastContextRotationUptime: TimeInterval = 0
    private var lastAppliedContextSignature: String = ""

    private let vadConfig: AcousticBargeInConfiguration
    private var vad: AcousticBargeInVAD
    private var activeLocaleId: String = "zh-CN"
    private var recognizer: SFSpeechRecognizer?
    private var utterances: [UUID: ContinuousUtteranceContext] = [:]
    private var activeUtteranceId: UUID?
    private var retryRotationTask: Task<Void, Never>?
    private(set) var isRunning: Bool = false

    private var idleErrorCount: Int = 0
    private var lastIdleErrorUptime: TimeInterval = 0

    init(
        audioEngine: FullDuplexAudioEngine,
        vadConfiguration: AcousticBargeInConfiguration = AcousticBargeInConfiguration()
    ) {
        self.audioEngine = audioEngine
        self.vadConfig = vadConfiguration
        self.vad = AcousticBargeInVAD(configuration: vadConfiguration)
    }

    func start(localeId: String = "zh-CN") throws {
        guard !isRunning else { throw ContinuousVoiceError.alreadyRunning }
        activeLocaleId = localeId
        try startAudioPipeline(localeId: localeId)
    }

    func restartIfRunning(reason: String = "manual") {
        guard isRunning else { return }
        Self.logger.notice("Restarting full-duplex voice controller reason=\(reason, privacy: .public)")
        cancelAllUtterances()
        vad.resetUtterance()
        audioEngine.rebuildIfCapturing(reason: reason)
        guard isRunning, audioEngine.isCaptureActive else { return }
        installUtterance(endingPreviousAudio: false)
    }

    private func startAudioPipeline(localeId: String) throws {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw ContinuousVoiceError.recognizerUnavailable
        }
        self.recognizer = recognizer
        self.vad.resetAll()

        audioEngine.onAudioFrame = { [weak self] frame in
            self?.handleAudioFrame(frame)
        }
        audioEngine.onRouteRebuilt = { [weak self] reason in
            guard let self, self.isRunning else { return }
            self.cancelAllUtterances()
            self.vad.resetUtterance()
            self.installUtterance(endingPreviousAudio: false)
            self.onRouteRestarted(reason)
        }
        audioEngine.onCaptureFatalError = { [weak self] message in
            guard let self else { return }
            self.isRunning = false
            self.cancelAllUtterances()
            self.onFatalError(message)
        }

        try audioEngine.startFullDuplexCapture()
        isRunning = true
        idleErrorCount = 0
        retryRotationTask?.cancel()
        retryRotationTask = nil

        installUtterance(endingPreviousAudio: false)
    }

    func stop() {
        isRunning = false
        retryRotationTask?.cancel()
        retryRotationTask = nil
        audioEngine.onAudioFrame = nil
        audioEngine.onRouteRebuilt = nil
        audioEngine.onCaptureFatalError = nil
        cancelAllUtterances()
        audioEngine.stopCapture()
        recognizer = nil
        vad.resetAll()
        onAudioLevel(0)
        Self.logger.notice("Continuous full-duplex controller stopped")
    }

    func finishCurrentUtteranceManually() {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id] else { return }
        endpointUtterance(context, manual: true)
    }

    func discardCurrentUtterance() {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id] else { return }
        discardUtterance(context, startReplacement: true, endPreviousAudio: true)
    }

    /// Rotates an idle recognition request after TTS completes so any subtle residual never pollutes the next turn.
    func rotateCleanUtteranceIfIdle() {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id], !context.isEndpointed else { return }
        let trimmed = context.latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || filterEchoFromRecognizedText(trimmed) == nil {
            discardUtterance(context, startReplacement: true, endPreviousAudio: true)
        }
    }

    func refreshContextualHintsIfIdle(contextSignature: String) {
        guard isRunning,
              !contextSignature.isEmpty,
              contextSignature != lastAppliedContextSignature,
              let id = activeUtteranceId,
              let context = utterances[id],
              !context.isEndpointed,
              !vad.isSpeaking,
              context.latestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastContextRotationUptime) >= 2.5 else { return }
        lastContextRotationUptime = now
        lastAppliedContextSignature = contextSignature
        discardUtterance(context, startReplacement: true, endPreviousAudio: true)
    }

    private func cancelAllUtterances() {
        audioEngine.attachRecognitionRequest(nil, endingPrevious: false)
        for context in utterances.values {
            context.isCompleted = true
            context.timeoutTask?.cancel()
            context.task?.cancel()
        }
        utterances.removeAll()
        activeUtteranceId = nil
    }

    private func installUtterance(endingPreviousAudio: Bool) {
        guard isRunning, let recognizer else { return }
        retryRotationTask?.cancel()
        retryRotationTask = nil
        let hints = dynamicContextualStringsProvider()
        let context = ContinuousUtteranceContext(contextualStrings: hints)
        utterances[context.id] = context
        activeUtteranceId = context.id

        let task = recognizer.recognitionTask(with: context.request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let hasResult = result != nil
            let isFinal = result?.isFinal ?? false
            let errorDescription = error?.localizedDescription
            let utteranceId = context.id
            Task { @MainActor [weak self] in
                self?.handleRecognition(
                    utteranceId: utteranceId,
                    text: text,
                    hasResult: hasResult,
                    isFinal: isFinal,
                    errorDescription: errorDescription
                )
            }
        }
        context.task = task
        audioEngine.attachRecognitionRequest(context.request, endingPrevious: endingPreviousAudio)
        onPartialText("")
    }

    private func handleAudioFrame(_ frame: AudioFrameMetrics) {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id], !context.isEndpointed else {
            return
        }

        onAudioLevel(frame.normalizedLevel)
        let hasText = !context.latestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let now = ProcessInfo.processInfo.systemUptime

        // True full-duplex acoustic VAD: stays LIVE even while TTS is playing whenever Hardware VPIO AEC or headphones are active!
        let event = vad.process(frame)

        switch event {
        case .speechStarted(let acousticBargeIn):
            idleErrorCount = 0
            let isBargeIn = acousticBargeIn || isBargeInContext()
            context.isBargeIn = isBargeIn

            // Instant (< 80 ms) acoustic barge-in: cut TTS immediately at the audio layer without waiting for ASR text!
            if isBargeIn && !context.didNotifyBargeInSpeech {
                let canTriggerAcousticBargeIn = frame.isHardwareAECActive
                    || frame.isHeadphoneOutput
                    || !isAssistantSpeakingContext()
                if canTriggerAcousticBargeIn {
                    context.didNotifyBargeInSpeech = true
                    onSpeechStarted(true)
                    onBargeInSpeech()
                }
            } else if !isBargeIn {
                onSpeechStarted(false)
            }

        case .finishRequested:
            if hasText {
                if now - context.lastTextChangeUptime >= 0.40 {
                    Self.logger.notice("VAD endpointing utterance chars=\(context.latestText.count, privacy: .public)")
                    endpointUtterance(context, manual: false)
                    return
                }
            } else {
                // Non-verbal sound with zero recognized words: keep the warm Speech task alive.
                vad.resetUtterance()
            }

        case .none:
            break
        }

        // Secondary text-driven silence endpointing with snappier 0.42 s pause for crisp short commands ("打开 GitHub").
        if hasText {
            let contThreshold = max(vadConfig.continueRMS, vad.noiseFloorRMS * 1.8)
            if frame.speechBandRMS < contThreshold {
                context.quietSinceTextDuration += frame.duration
            } else {
                context.quietSinceTextDuration = 0
            }
            let isShortComplete = Self.isLikelyShortCompleteUtterance(context.latestText)
            let targetSilence = isShortComplete ? min(vadConfig.silenceTimeout, 0.42) : vadConfig.silenceTimeout
            let settleWindow = isShortComplete ? 0.32 : 0.50
            if context.quietSinceTextDuration >= targetSilence
                && (now - context.lastTextChangeUptime) >= settleWindow {
                Self.logger.notice("Post-text silence endpointing chars=\(context.latestText.count, privacy: .public) fast=\(isShortComplete, privacy: .public)")
                endpointUtterance(context, manual: false)
                return
            }
        }

        // Rotate a completely silent idle task every 45s (safely under Apple Speech's 60s task ceiling).
        let taskAge = now - context.startedUptime
        if !hasText, !vad.isSpeaking, taskAge >= 45.0 {
            discardUtterance(context, startReplacement: true, endPreviousAudio: true)
        }
    }

    private func handleRecognition(
        utteranceId: UUID,
        text: String?,
        hasResult: Bool,
        isFinal: Bool,
        errorDescription: String?
    ) {
        guard let context = utterances[utteranceId], !context.isCompleted, !context.isSilentRotation else { return }

        if let text, !text.isEmpty {
            let resolved = SpeechEngine.resolveSelfCorrection(text)
            idleErrorCount = 0

            guard let userText = filterEchoFromRecognizedText(resolved), !userText.isEmpty else {
                if !resolved.isEmpty {
                    onEchoFiltered(resolved)
                }
                context.latestText = ""
                if activeUtteranceId == context.id {
                    onPartialText("")
                }
                if isFinal {
                    discardUtterance(context, startReplacement: true, endPreviousAudio: true)
                }
                return
            }

            if context.latestText != userText {
                context.latestText = userText
                context.lastTextChangeUptime = ProcessInfo.processInfo.systemUptime
                context.quietSinceTextDuration = 0
            }
            if isBargeInContext() {
                context.isBargeIn = true
            }

            if context.isBargeIn, !context.didNotifyBargeInSpeech {
                // With Hardware AEC or headphones, ANY confirmed non-echo word triggers barge-in immediately;
                // only fallback non-AEC speakers require >= 4 chars or an explicit stop command.
                let protectedDuplex = audioEngine.isHardwareAECActive || audioEngine.currentRoute.isHeadphoneOutput
                let cleanLen = userText.trimmingCharacters(in: .whitespacesAndNewlines).count
                if protectedDuplex || !isAssistantSpeakingContext() || cleanLen >= 4 || LocalStopPhraseMatcher.isStopCommand(userText) {
                    context.didNotifyBargeInSpeech = true
                    onSpeechStarted(true)
                    onBargeInSpeech()
                }
            }

            if !context.isEndpointed {
                if !context.stopTriggered,
                   canTriggerImmediateStop(),
                   LocalStopPhraseMatcher.isStopCommand(userText) {
                    context.stopTriggered = true
                    discardUtterance(context, startReplacement: true, endPreviousAudio: true)
                    onStopCommand()
                    return
                }
                if activeUtteranceId == context.id {
                    onPartialText(userText)
                }
            }
        }

        if let errorDescription {
            if context.isEndpointed {
                completeUtterance(context)
            } else if !context.latestText.isEmpty {
                _ = hasResult
                installUtterance(endingPreviousAudio: false)
                completeUtterance(context)
            } else {
                Self.logger.warning("Idle recognition ended with error: \(errorDescription, privacy: .public)")
                registerIdleFailureAndRotate(context)
            }
            return
        }

        if isFinal {
            if context.isEndpointed {
                completeUtterance(context)
            } else if !context.latestText.isEmpty {
                installUtterance(endingPreviousAudio: false)
                completeUtterance(context)
            } else {
                registerIdleFailureAndRotate(context)
            }
        }
    }

    private func registerIdleFailureAndRotate(_ context: ContinuousUtteranceContext) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastIdleErrorUptime > 12 { idleErrorCount = 0 }
        lastIdleErrorUptime = now
        idleErrorCount += 1

        guard idleErrorCount < 10 else {
            Self.logger.error("Stopping continuous recognition after repeated idle failures")
            onFatalError("本地语音识别连续中断，请检查系统听写状态后重试")
            return
        }
        discardUtterance(context, startReplacement: false, endPreviousAudio: false)
        let delayMs = min(1200, 200 * idleErrorCount)
        retryRotationTask?.cancel()
        retryRotationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled, self.isRunning, self.activeUtteranceId == nil else { return }
            self.installUtterance(endingPreviousAudio: false)
        }
    }

    private func endpointUtterance(_ context: ContinuousUtteranceContext, manual: Bool) {
        guard !context.isEndpointed, !context.isCompleted else { return }
        let trimmed = context.latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if !manual { vad.resetUtterance() }
            return
        }

        context.isEndpointed = true
        vad.resetUtterance()
        installUtterance(endingPreviousAudio: true)

        context.timeoutTask?.cancel()
        context.timeoutTask = Task { [weak self, weak context] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, let context, !Task.isCancelled else { return }
            self.completeUtterance(context)
        }
    }

    private func completeUtterance(_ context: ContinuousUtteranceContext) {
        guard !context.isCompleted else { return }
        context.isCompleted = true
        context.timeoutTask?.cancel()
        context.task?.cancel()
        context.task = nil
        utterances.removeValue(forKey: context.id)

        let raw = context.latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let clean = filterEchoFromRecognizedText(raw), !clean.isEmpty {
            Self.logger.notice("Utterance finalized chars=\(clean.count, privacy: .public) bargeIn=\(context.isBargeIn, privacy: .public)")
            onUtterance(clean, context.isBargeIn)
        }
    }

    private func discardUtterance(
        _ context: ContinuousUtteranceContext,
        startReplacement: Bool,
        endPreviousAudio: Bool
    ) {
        context.isCompleted = true
        context.isSilentRotation = true
        context.timeoutTask?.cancel()
        utterances.removeValue(forKey: context.id)
        context.task?.cancel()
        context.task = nil
        if activeUtteranceId == context.id {
            activeUtteranceId = nil
            onPartialText("")
        }
        if startReplacement {
            installUtterance(endingPreviousAudio: endPreviousAudio)
        }
    }

    private static func isLikelyShortCompleteUtterance(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let count = trimmed.count
        guard count >= 2, count <= 14 else { return false }
        let trailingHesitations = [
            "的", "了", "吗", "呢", "啊", "嗯", "那个", "这个", "然后", "就是",
            "帮我", "我想", "我要", "请", "把", "给", "和", "跟", "或者", "但是", "如果"
        ]
        for tail in trailingHesitations where trimmed.hasSuffix(tail) {
            return false
        }
        return true
    }
}
