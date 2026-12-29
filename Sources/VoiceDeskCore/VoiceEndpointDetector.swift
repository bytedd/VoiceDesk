import Foundation

public struct VoiceEndpointConfiguration: Sendable, Equatable {
    public let startRMS: Double
    public let continueRMS: Double
    public let minimumSpeechDuration: TimeInterval
    public let silenceTimeout: TimeInterval
    public let maximumUtteranceDuration: TimeInterval

    public init(
        startRMS: Double = 0.018,
        continueRMS: Double = 0.012,
        minimumSpeechDuration: TimeInterval = 0.20,
        silenceTimeout: TimeInterval = 0.85,
        maximumUtteranceDuration: TimeInterval = 25.0
    ) {
        self.startRMS = startRMS
        self.continueRMS = continueRMS
        self.minimumSpeechDuration = minimumSpeechDuration
        self.silenceTimeout = silenceTimeout
        self.maximumUtteranceDuration = maximumUtteranceDuration
    }
}

public enum VoiceEndpointEvent: Sendable, Equatable {
    case none
    case speechStarted
    case finishRequested
}

/// Deterministic energy VAD with hysteresis for hands-free utterance segmentation.
/// Audio is continuously fed to the active recognition request; this type only decides boundaries.
public struct VoiceEndpointDetector: Sendable, Equatable {
    public let configuration: VoiceEndpointConfiguration
    public private(set) var hasConfirmedSpeech: Bool = false
    public private(set) var elapsedTime: TimeInterval = 0

    public var isSpeaking: Bool { hasConfirmedSpeech }

    private var candidateDuration: TimeInterval = 0
    private var silenceDuration: TimeInterval = 0
    private var utteranceDuration: TimeInterval = 0

    public init(configuration: VoiceEndpointConfiguration = VoiceEndpointConfiguration()) {
        self.configuration = configuration
    }

    public mutating func reset() {
        hasConfirmedSpeech = false
        elapsedTime = 0
        candidateDuration = 0
        silenceDuration = 0
        utteranceDuration = 0
    }

    public mutating func process(rms: Double, duration: TimeInterval) -> VoiceEndpointEvent {
        guard duration > 0, duration.isFinite, rms.isFinite else { return .none }
        elapsedTime += duration

        if !hasConfirmedSpeech {
            if rms >= configuration.startRMS {
                candidateDuration += duration
            } else {
                candidateDuration = max(0, candidateDuration - duration)
            }
            utteranceDuration = candidateDuration

            guard candidateDuration >= configuration.minimumSpeechDuration else { return .none }
            hasConfirmedSpeech = true
            silenceDuration = 0
            return .speechStarted
        }

        utteranceDuration += duration
        if rms >= configuration.continueRMS {
            silenceDuration = 0
        } else {
            silenceDuration += duration
        }

        if silenceDuration >= configuration.silenceTimeout
            || utteranceDuration >= configuration.maximumUtteranceDuration {
            reset()
            return .finishRequested
        }
        return .none
    }
}

public enum ContinuousSpeechDisposition: Sendable, Equatable {
    case drop
    case holdForConfirmation
    case deliver(text: String, sessionId: String, interruptRunning: Bool)
}

/// Pure routing policy for completed voice utterances during a continuous session.
public enum ContinuousSpeechPolicy {
    public static func decide(
        rawText: String,
        sessionId: String?,
        sessionBusy: Bool,
        confirmationPending: Bool
    ) -> ContinuousSpeechDisposition {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let sessionId, !sessionId.isEmpty else { return .drop }
        if confirmationPending { return .holdForConfirmation }
        return .deliver(text: text, sessionId: sessionId, interruptRunning: sessionBusy)
    }
}
