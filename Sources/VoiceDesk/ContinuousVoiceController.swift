import AVFoundation
import Foundation
import Speech
import VoiceDeskCore

/// Serializes PCM buffer handoff so a recognition request is never appended to after `endAudio()`.
private final class ContinuousAudioTapForwarder: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private let onMetrics: @Sendable (Double, TimeInterval) -> Void

    init(onMetrics: @escaping @Sendable (Double, TimeInterval) -> Void) {
        self.onMetrics = onMetrics
    }

    func replaceRequest(with next: SFSpeechAudioBufferRecognitionRequest?, endingPrevious: Bool) {
        lock.lock()
        let previous = request
        request = next
        if endingPrevious, let previous, previous !== next {
            previous.endAudio()
        }
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let sampleRate = buffer.format.sampleRate
        guard frames > 0, sampleRate > 0, let channel = buffer.floatChannelData?[0] else { return }

        var sum: Float = 0
        for index in 0..<frames {
            let sample = channel[index]
            sum += sample * sample
        }
        let rms = Double(sqrt(sum / Float(frames)))
        let duration = Double(frames) / sampleRate

        lock.lock()
        request?.append(buffer)
        lock.unlock()

        onMetrics(rms, duration)
    }
}

private final class ContinuousUtteranceContext {
    let id = UUID()
    let request: SFSpeechAudioBufferRecognitionRequest
    var task: SFSpeechRecognitionTask?
    var detector: VoiceEndpointDetector
    var latestText: String = ""
    var isEndpointed: Bool = false
    var isCompleted: Bool = false
    var isSilentRotation: Bool = false
    var isBargeIn: Bool = false
    var stopTriggered: Bool = false
    var didNotifyBargeInSpeech: Bool = false
    var timeoutTask: Task<Void, Never>?

    init(configuration: VoiceEndpointConfiguration) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        self.detector = VoiceEndpointDetector(configuration: configuration)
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

/// Persistent microphone capture with hot-swapped streaming recognition requests.
/// Utterances auto-segment on local energy VAD or native `isFinal`; callbacks stay on MainActor.
@MainActor
final class ContinuousVoiceController {
    var onAudioLevel: (Double) -> Void = { _ in }
    var onPartialText: (String) -> Void = { _ in }
    var onSpeechStarted: (_ isBargeIn: Bool) -> Void = { _ in }
    var onBargeInSpeech: () -> Void = {}
    var onUtterance: (_ text: String, _ wasBargeIn: Bool) -> Void = { _, _ in }
    var onStopCommand: () -> Void = {}
    var onFatalError: (String) -> Void = { _ in }
    var isBargeInContext: () -> Bool = { false }
    var isAssistantSpeakingContext: () -> Bool = { false }
    var shouldSuppressEchoText: (String) -> Bool = { _ in false }

    private let configuration: VoiceEndpointConfiguration
    private var recognizer: SFSpeechRecognizer?
    private var audioEngine: AVAudioEngine?
    private var tapForwarder: ContinuousAudioTapForwarder?
    private var utterances: [UUID: ContinuousUtteranceContext] = [:]
    private var activeUtteranceId: UUID?
    private(set) var isRunning: Bool = false
    private(set) var isEchoCancellationActive: Bool = false

    private var idleErrorCount: Int = 0
    private var lastIdleErrorUptime: TimeInterval = 0

    init(configuration: VoiceEndpointConfiguration = VoiceEndpointConfiguration()) {
        self.configuration = configuration
    }

    func start(localeId: String = "zh-CN") throws {
        guard !isRunning else { throw ContinuousVoiceError.alreadyRunning }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw ContinuousVoiceError.recognizerUnavailable
        }
        self.recognizer = recognizer

        let engine = AVAudioEngine()
        let forwarder = ContinuousAudioTapForwarder { [weak self] rms, duration in
            Task { @MainActor [weak self] in
                self?.handleAudioMetrics(rms: rms, duration: duration)
            }
        }
        let inputNode = engine.inputNode

        // Prefer Apple's native hardware-accelerated Voice Processing AEC so TTS playback does not self-trigger the mic.
        // Fall back gracefully on external/virtual audio devices that reject VoiceProcessingIO.
        var aecEnabled = false
        if (try? inputNode.setVoiceProcessingEnabled(true)) != nil {
            aecEnabled = true
        }

        func startEngineWithCurrentNodeConfig() throws {
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw ContinuousVoiceError.recognizerUnavailable
            }
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
                forwarder.append(buffer)
            }
            do {
                engine.prepare()
                try engine.start()
            } catch {
                inputNode.removeTap(onBus: 0)
                throw error
            }
        }

        do {
            try startEngineWithCurrentNodeConfig()
        } catch {
            if aecEnabled {
                aecEnabled = false
                try? inputNode.setVoiceProcessingEnabled(false)
                try startEngineWithCurrentNodeConfig()
            } else {
                throw error
            }
        }

        audioEngine = engine
        tapForwarder = forwarder
        isRunning = true
        isEchoCancellationActive = aecEnabled
        idleErrorCount = 0
        installUtterance(endingPreviousAudio: false)
    }

    func stop() {
        isRunning = false
        tapForwarder?.replaceRequest(with: nil, endingPrevious: false)
        for context in utterances.values {
            context.isCompleted = true
            context.timeoutTask?.cancel()
            context.task?.cancel()
        }
        utterances.removeAll()
        activeUtteranceId = nil

        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        tapForwarder = nil
        recognizer = nil
        isEchoCancellationActive = false
        onAudioLevel(0)
    }

    func finishCurrentUtteranceManually() {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id] else { return }
        endpointUtterance(context, manual: true)
    }

    /// Discards any in-progress draft utterance while keeping continuous listening hot.
    func discardCurrentUtterance() {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id] else { return }
        discardUtterance(context, startReplacement: true, endPreviousAudio: true)
    }

    private func installUtterance(endingPreviousAudio: Bool) {
        guard isRunning, let recognizer else { return }
        let context = ContinuousUtteranceContext(configuration: configuration)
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
        tapForwarder?.replaceRequest(with: context.request, endingPrevious: endingPreviousAudio)
        onPartialText("")
    }

    private func handleAudioMetrics(rms: Double, duration: TimeInterval) {
        guard isRunning, let id = activeUtteranceId, let context = utterances[id], !context.isEndpointed else {
            return
        }

        onAudioLevel(min(1.0, max(0.0, rms * 10.0)))
        let event = context.detector.process(rms: rms, duration: duration)

        switch event {
        case .speechStarted:
            idleErrorCount = 0
            context.isBargeIn = isBargeInContext()
            // While local TTS is playing out of speakers, wait for confirmed non-echo recognized text before notifying UI.
            if !isAssistantSpeakingContext() {
                onSpeechStarted(context.isBargeIn)
            }
        case .finishRequested:
            endpointUtterance(context, manual: false)
            return
        case .none:
            break
        }

        // Rotate an idle recognition request before Apple's per-task inactivity limit (~1 minute).
        if !context.detector.hasConfirmedSpeech,
           context.latestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           context.detector.elapsedTime >= 25.0 {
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

            // Suppress speaker-to-mic bleed if the recognized text matches what local TTS just spoke.
            if shouldSuppressEchoText(resolved) {
                context.latestText = ""
                if activeUtteranceId == context.id {
                    onPartialText("")
                }
                return
            }

            context.latestText = resolved
            if isBargeInContext() {
                context.isBargeIn = true
            }

            if context.isBargeIn, !context.didNotifyBargeInSpeech {
                context.didNotifyBargeInSpeech = true
                onSpeechStarted(true)
                onBargeInSpeech()
            }

            if !context.isEndpointed {
                if !context.stopTriggered, LocalStopPhraseMatcher.isStopCommand(resolved) {
                    context.stopTriggered = true
                    discardUtterance(context, startReplacement: true, endPreviousAudio: true)
                    onStopCommand()
                    return
                }
                if activeUtteranceId == context.id {
                    onPartialText(resolved)
                }
            }
        }

        if errorDescription != nil {
            if context.isEndpointed {
                completeUtterance(context)
            } else if context.detector.hasConfirmedSpeech || !context.latestText.isEmpty {
                // The stream ended with an error, so use the text already recognized rather than losing it.
                _ = hasResult
                installUtterance(endingPreviousAudio: false)
                completeUtterance(context)
            } else {
                registerIdleFailureAndRotate(context)
            }
            return
        }

        if isFinal {
            if context.isEndpointed {
                completeUtterance(context)
            } else if context.detector.hasConfirmedSpeech || !context.latestText.isEmpty {
                // Apple Speech naturally finalized this phrase; deliver now and keep listening.
                installUtterance(endingPreviousAudio: false)
                completeUtterance(context)
            } else {
                registerIdleFailureAndRotate(context)
            }
        }
    }

    private func registerIdleFailureAndRotate(_ context: ContinuousUtteranceContext) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastIdleErrorUptime > 10 { idleErrorCount = 0 }
        lastIdleErrorUptime = now
        idleErrorCount += 1

        guard idleErrorCount < 6 else {
            onFatalError("本地语音识别连续中断，请检查系统听写状态后重试")
            return
        }
        discardUtterance(context, startReplacement: true, endPreviousAudio: false)
    }

    private func endpointUtterance(_ context: ContinuousUtteranceContext, manual: Bool) {
        guard !context.isEndpointed, !context.isCompleted else { return }
        let trimmed = context.latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        if manual && !context.detector.hasConfirmedSpeech && trimmed.isEmpty {
            return
        }

        context.isEndpointed = true
        installUtterance(endingPreviousAudio: true)

        context.timeoutTask?.cancel()
        context.timeoutTask = Task { [weak self, weak context] in
            try? await Task.sleep(for: .seconds(1.8))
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

        let text = context.latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !shouldSuppressEchoText(text) {
            onUtterance(text, context.isBargeIn)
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
}
