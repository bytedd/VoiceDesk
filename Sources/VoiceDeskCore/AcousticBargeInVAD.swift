import Foundation

/// Unconditionally stable first-order cascaded speech-band bandpass filter (250 Hz – 3400 Hz).
/// Rejects DC drift, low-frequency desk thumps / HVAC rumble, and high-frequency keyboard clicks
/// across any CoreAudio sample rate (16 kHz, 44.1 kHz, 48 kHz, 96 kHz) with zero allocations.
public struct SpeechBandFilter: Sendable {
    private var lastSampleRate: Double = 0
    private var alphaHP: Float = 0
    private var alphaLP: Float = 0
    private var prevInput: Float = 0
    private var prevHP: Float = 0
    private var prevLP: Float = 0

    public init() {}

    public mutating func reset() {
        prevInput = 0
        prevHP = 0
        prevLP = 0
    }

    private mutating func configureIfNeeded(sampleRate: Double) {
        guard sampleRate > 0, sampleRate != lastSampleRate else { return }
        lastSampleRate = sampleRate
        let dt = 1.0 / sampleRate
        let rcHP = 1.0 / (2.0 * Double.pi * 250.0)
        let rcLP = 1.0 / (2.0 * Double.pi * 3400.0)
        alphaHP = Float(rcHP / (rcHP + dt))
        alphaLP = Float(dt / (rcLP + dt))
        reset()
    }

    /// Computes full-band RMS, speech-band (250–3400 Hz) RMS, and speech-band zero-crossing rate in one pass.
    public mutating func analyze(
        samples: UnsafePointer<Float>,
        count: Int,
        sampleRate: Double
    ) -> (rms: Double, speechBandRMS: Double, zeroCrossingRate: Double) {
        guard count > 0, sampleRate > 0 else { return (0, 0, 0) }
        configureIfNeeded(sampleRate: sampleRate)

        var fullSum: Float = 0
        var bandSum: Float = 0
        var zeroCrossings = 0

        var xPrev = prevInput
        var yHP = prevHP
        var yLP = prevLP
        let aHP = alphaHP
        let aLP = alphaLP

        for i in 0..<count {
            let x = samples[i]
            fullSum += x * x

            let hp = aHP * (yHP + x - xPrev)
            let lp = yLP + aLP * (hp - yLP)
            bandSum += lp * lp

            if (yLP >= 0 && lp < 0) || (yLP < 0 && lp >= 0) {
                zeroCrossings += 1
            }

            xPrev = x
            yHP = hp
            yLP = lp
        }

        prevInput = xPrev
        prevHP = yHP
        prevLP = yLP

        let invCount = 1.0 / Double(count)
        let rms = sqrt(Double(fullSum) * invCount)
        let bandRMS = sqrt(Double(bandSum) * invCount)
        let zcr = Double(zeroCrossings) * invCount
        return (rms, bandRMS, zcr)
    }

    /// Convenience array overload for deterministic unit tests.
    public mutating func analyze(
        samples: [Float],
        sampleRate: Double
    ) -> (rms: Double, speechBandRMS: Double, zeroCrossingRate: Double) {
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return (0, 0, 0) }
            return analyze(samples: base, count: buf.count, sampleRate: sampleRate)
        }
    }
}

/// Per-buffer DSP metrics emitted by the unified full-duplex audio engine at ~50 Hz.
public struct AudioFrameMetrics: Sendable, Equatable {
    public let rms: Double
    public let speechBandRMS: Double
    public let zeroCrossingRate: Double
    public let duration: TimeInterval
    public let isPlaybackActive: Bool
    public let isHardwareAECActive: Bool
    public let isHeadphoneOutput: Bool

    public init(
        rms: Double,
        speechBandRMS: Double,
        zeroCrossingRate: Double,
        duration: TimeInterval,
        isPlaybackActive: Bool,
        isHardwareAECActive: Bool,
        isHeadphoneOutput: Bool
    ) {
        self.rms = rms
        self.speechBandRMS = speechBandRMS
        self.zeroCrossingRate = zeroCrossingRate
        self.duration = duration
        self.isPlaybackActive = isPlaybackActive
        self.isHardwareAECActive = isHardwareAECActive
        self.isHeadphoneOutput = isHeadphoneOutput
    }

    /// Normalized visual meter level (0.0...1.0) suitable for the HUD waveform.
    public var normalizedLevel: Double {
        min(1.0, max(0.0, speechBandRMS * 11.0))
    }
}

public struct AcousticBargeInConfiguration: Sendable, Equatable {
    public let idleStartRMS: Double
    public let continueRMS: Double
    public let aecBargeInStartRMS: Double
    public let softwareFallbackBargeInRMS: Double
    public let idleSNRMultiplier: Double
    public let aecBargeInSNRMultiplier: Double
    public let minimumIdleSpeechDuration: TimeInterval
    public let minimumAECBargeInDuration: TimeInterval
    public let minimumSoftwareBargeInDuration: TimeInterval
    public let silenceTimeout: TimeInterval
    public let maximumUtteranceDuration: TimeInterval
    public let minSpeechBandRatio: Double
    public let minSpeechZCR: Double
    public let maxSpeechZCR: Double

    public init(
        idleStartRMS: Double = 0.018,
        continueRMS: Double = 0.011,
        aecBargeInStartRMS: Double = 0.024,
        softwareFallbackBargeInRMS: Double = 0.075,
        idleSNRMultiplier: Double = 2.6,
        aecBargeInSNRMultiplier: Double = 3.0,
        minimumIdleSpeechDuration: TimeInterval = 0.14,
        minimumAECBargeInDuration: TimeInterval = 0.08,
        minimumSoftwareBargeInDuration: TimeInterval = 0.16,
        silenceTimeout: TimeInterval = 0.72,
        maximumUtteranceDuration: TimeInterval = 25.0,
        minSpeechBandRatio: Double = 0.32,
        minSpeechZCR: Double = 0.004,
        maxSpeechZCR: Double = 0.42
    ) {
        self.idleStartRMS = idleStartRMS
        self.continueRMS = continueRMS
        self.aecBargeInStartRMS = aecBargeInStartRMS
        self.softwareFallbackBargeInRMS = softwareFallbackBargeInRMS
        self.idleSNRMultiplier = idleSNRMultiplier
        self.aecBargeInSNRMultiplier = aecBargeInSNRMultiplier
        self.minimumIdleSpeechDuration = minimumIdleSpeechDuration
        self.minimumAECBargeInDuration = minimumAECBargeInDuration
        self.minimumSoftwareBargeInDuration = minimumSoftwareBargeInDuration
        self.silenceTimeout = silenceTimeout
        self.maximumUtteranceDuration = maximumUtteranceDuration
        self.minSpeechBandRatio = minSpeechBandRatio
        self.minSpeechZCR = minSpeechZCR
        self.maxSpeechZCR = maxSpeechZCR
    }
}

public enum AcousticVADEvent: Sendable, Equatable {
    case none
    case speechStarted(isBargeIn: Bool)
    case finishRequested
}

/// Real-time full-duplex speech-band VAD with adaptive noise floor and < 80 ms acoustic barge-in.
/// When hardware VPIO AEC or headphones are active, barge-in runs continuously during TTS playback
/// without disabling capture or waiting for ASR text heuristics.
public struct AcousticBargeInVAD: Sendable, Equatable {
    public let configuration: AcousticBargeInConfiguration
    public private(set) var isSpeaking: Bool = false
    public private(set) var noiseFloorRMS: Double = 0.006
    public private(set) var elapsedTime: TimeInterval = 0

    private var candidateDuration: TimeInterval = 0
    private var silenceDuration: TimeInterval = 0
    private var utteranceDuration: TimeInterval = 0

    public init(configuration: AcousticBargeInConfiguration = AcousticBargeInConfiguration()) {
        self.configuration = configuration
    }

    public mutating func resetUtterance() {
        isSpeaking = false
        candidateDuration = 0
        silenceDuration = 0
        utteranceDuration = 0
    }

    public mutating func resetAll() {
        resetUtterance()
        noiseFloorRMS = 0.006
        elapsedTime = 0
    }

    public mutating func process(_ frame: AudioFrameMetrics) -> AcousticVADEvent {
        guard frame.duration > 0,
              frame.duration.isFinite,
              frame.rms.isFinite,
              frame.speechBandRMS.isFinite else {
            return .none
        }
        elapsedTime += frame.duration

        let bandRatio = frame.rms > 1e-6 ? (frame.speechBandRMS / frame.rms) : 0
        let looksLikeSpeechSpectrum = bandRatio >= configuration.minSpeechBandRatio
            && frame.zeroCrossingRate >= configuration.minSpeechZCR
            && frame.zeroCrossingRate <= configuration.maxSpeechZCR

        let isProtectedFullDuplex = frame.isHardwareAECActive || frame.isHeadphoneOutput

        if !isSpeaking {
            let startThreshold: Double
            let requiredDuration: TimeInterval

            if frame.isPlaybackActive {
                if isProtectedFullDuplex {
                    startThreshold = max(
                        configuration.aecBargeInStartRMS,
                        noiseFloorRMS * configuration.aecBargeInSNRMultiplier
                    )
                    requiredDuration = configuration.minimumAECBargeInDuration
                } else {
                    // Fallback non-AEC speaker mode: require a high SNR surge to avoid self-triggering.
                    startThreshold = max(
                        configuration.softwareFallbackBargeInRMS,
                        noiseFloorRMS * 4.5
                    )
                    requiredDuration = configuration.minimumSoftwareBargeInDuration
                }
            } else {
                startThreshold = max(
                    configuration.idleStartRMS,
                    noiseFloorRMS * configuration.idleSNRMultiplier
                )
                requiredDuration = configuration.minimumIdleSpeechDuration
            }

            if frame.speechBandRMS >= startThreshold && looksLikeSpeechSpectrum {
                candidateDuration += frame.duration
            } else {
                candidateDuration = max(0, candidateDuration - frame.duration * 1.5)
                // Adapt ambient noise floor during non-speech frames (slightly faster when idle).
                let alpha = frame.isPlaybackActive ? 0.025 : 0.045
                let sampleFloor = min(0.035, max(0.0025, frame.speechBandRMS))
                noiseFloorRMS = noiseFloorRMS * (1.0 - alpha) + sampleFloor * alpha
            }

            guard candidateDuration >= requiredDuration else { return .none }
            isSpeaking = true
            utteranceDuration = candidateDuration
            silenceDuration = 0
            return .speechStarted(isBargeIn: frame.isPlaybackActive)
        }

        utteranceDuration += frame.duration
        let contThreshold = max(configuration.continueRMS, noiseFloorRMS * 1.8)
        if frame.speechBandRMS >= contThreshold && bandRatio >= (configuration.minSpeechBandRatio * 0.75) {
            silenceDuration = 0
        } else {
            silenceDuration += frame.duration
        }

        if silenceDuration >= configuration.silenceTimeout
            || utteranceDuration >= configuration.maximumUtteranceDuration {
            resetUtterance()
            return .finishRequested
        }
        return .none
    }
}
