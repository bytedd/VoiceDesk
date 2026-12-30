import AVFoundation
import Foundation
import VoiceDeskCore

/// Unified, strictly local TTS speaker routing ALL audio (streaming Qwen3-TTS PCM, WAV fallback,
/// `AVSpeechSynthesizer.write` PCM fallback, and Earcons) through `FullDuplexAudioEngine`.
///
/// Because every audio output path flows through the same `AVAudioEngine` with `AUVoiceIO` Voice Processing AEC,
/// built-in Mac speakers receive hardware reference-signal echo cancellation and < 5 ms barge-in cut-off.
@MainActor
final class AssistantVoiceSpeaker {
    var onSpeakingStateChanged: (Bool) -> Void = { _ in }
    /// Preferred streaming neural TTS provider returning raw 24kHz mono s16le PCM byte chunks.
    var neuralTTSStreamProvider: (@Sendable (String) -> AsyncThrowingStream<Data, Error>)?
    /// Fallback full-WAV neural TTS provider.
    var neuralTTSProvider: (@Sendable (String) async throws -> Data)?
    /// Preempts active server-side GPU TTS synthesis immediately upon barge-in.
    var onCancelRemoteSynthesis: (() -> Void)?
    var useNeuralTTS: Bool = false

    let audioEngine: FullDuplexAudioEngine

    private let synthesizer = AVSpeechSynthesizer()
    private let preferredChineseVoice: AVSpeechSynthesisVoice?
    private let preferredEnglishVoice: AVSpeechSynthesisVoice?

    private(set) var isSpeaking: Bool = false
    private var lastSpeechEndedUptime: TimeInterval = 0
    private var recentSpokenHistory: String = ""

    private var speechGeneration: UInt64 = 0
    private var sentenceQueue: [String] = []
    private var drainTask: Task<Void, Never>?

    var currentRoute: AudioRouteSnapshot {
        audioEngine.currentRoute
    }

    var isHardwareAECActive: Bool {
        audioEngine.isHardwareAECActive
    }

    init(audioEngine: FullDuplexAudioEngine) {
        self.audioEngine = audioEngine
        self.preferredChineseVoice = Self.selectBestVoice(languagePrefix: "zh-cn", fallback: "zh-CN")
        self.preferredEnglishVoice = Self.selectBestVoice(languagePrefix: "en-us", fallback: "en-US")
    }

    @discardableResult
    func refreshAudioRoute() -> AudioRouteSnapshot {
        audioEngine.refreshRoute()
    }

    /// True while TTS is actively playing out of speakers WITHOUT headphone isolation.
    var isActivelySpeakingOnSpeakers: Bool {
        if currentRoute.isHeadphoneOutput { return false }
        return isSpeaking || audioEngine.isPlaying
    }

    /// True while TTS is playing on speakers or inside the brief 2.5 s post-playback echo tail.
    /// Automatically returns false on headphones.
    var isWithinEchoWindow: Bool {
        if currentRoute.isHeadphoneOutput { return false }
        if isSpeaking || audioEngine.isPlaying { return true }
        guard !recentSpokenHistory.isEmpty else { return false }
        let tailWindow: TimeInterval = isHardwareAECActive ? 1.5 : 3.5
        return (ProcessInfo.processInfo.systemUptime - lastSpeechEndedUptime) < tailWindow
    }

    func resetTurnHistory() {
        stopImmediately()
        recentSpokenHistory = ""
        lastSpeechEndedUptime = 0
    }

    /// Plays a subtle confirmation earcon through the unified AEC audio graph (zero monologue).
    func playEarcon(_ kind: VoiceEarconKind) {
        _ = refreshAudioRoute()
        audioEngine.playEarcon(kind)
    }

    func enqueue(sentences: [String]) {
        _ = refreshAudioRoute()
        let cleaned = sentences
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }

        let gen = speechGeneration
        for text in cleaned {
            appendSpokenHistory(text)
            sentenceQueue.append(text)
        }
        updateSpeakingFlag(true)
        if drainTask == nil {
            drainTask = Task { @MainActor [weak self] in
                await self?.drainQueue(generation: gen)
            }
        }
    }

    private func drainQueue(generation: UInt64) async {
        defer {
            if speechGeneration == generation {
                drainTask = nil
                if sentenceQueue.isEmpty && !audioEngine.isPlaying {
                    lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
                    updateSpeakingFlag(false)
                }
            }
        }

        while !sentenceQueue.isEmpty {
            guard !Task.isCancelled, speechGeneration == generation else { return }
            let text = sentenceQueue.removeFirst()

            // 1. Preferred low-latency streaming neural PCM (~350–450 ms first audio) via unified VPIO graph.
            if useNeuralTTS, let streamProvider = neuralTTSStreamProvider {
                let played = await playStreamingPCM(text: text, provider: streamProvider, generation: generation)
                if played { continue }
                guard !Task.isCancelled, speechGeneration == generation else { return }
            }

            // 2. Fallback to full WAV neural TTS routed through unified VPIO graph.
            if useNeuralTTS,
               let wavProvider = neuralTTSProvider,
               let wavData = try? await wavProvider(text),
               !wavData.isEmpty,
               !Task.isCancelled, speechGeneration == generation {
                let streamGen = audioEngine.beginPlaybackStream()
                let played = await audioEngine.playWAVData(wavData, generation: streamGen)
                if played { continue }
                guard !Task.isCancelled, speechGeneration == generation else { return }
            }

            // 3. Local system TTS rendered via `AVSpeechSynthesizer.write(_:toBufferCallback:)` into the SAME VPIO graph!
            guard !Task.isCancelled, speechGeneration == generation else { return }
            await playSystemTTSViaUnifiedGraph(text: text, generation: generation)
        }
    }

    private func playStreamingPCM(
        text: String,
        provider: @escaping @Sendable (String) -> AsyncThrowingStream<Data, Error>,
        generation: UInt64
    ) async -> Bool {
        guard speechGeneration == generation else { return false }
        let stream = provider(text)
        let streamGen = audioEngine.beginPlaybackStream()
        var carryByte = Data()
        var scheduledAny = false

        do {
            for try await rawChunk in stream {
                guard !Task.isCancelled, speechGeneration == generation else {
                    audioEngine.stopPlaybackImmediately()
                    return false
                }
                var combined = carryByte
                combined.append(rawChunk)
                if combined.count < 2 {
                    carryByte = combined
                    continue
                }
                if combined.count % 2 == 1 {
                    carryByte = combined.suffix(1)
                    combined.removeLast()
                } else {
                    carryByte.removeAll(keepingCapacity: true)
                }
                if try audioEngine.schedulePCM16Chunk(combined, sampleRate: 24_000.0, generation: streamGen) {
                    scheduledAny = true
                    updateSpeakingFlag(true)
                }
            }
        } catch {
            if !scheduledAny {
                audioEngine.stopPlaybackImmediately()
                return false
            }
        }

        guard scheduledAny else { return false }
        await audioEngine.finishPlaybackStreamAndWaitForDrain(generation: streamGen)
        return speechGeneration == generation
    }

    /// Renders `AVSpeechUtterance` directly into PCM buffers scheduled onto `FullDuplexAudioEngine`
    /// so even system fallback voices benefit from hardware `AUVoiceIO` AEC reference cancellation.
    private func playSystemTTSViaUnifiedGraph(text: String, generation: UInt64) async {
        guard speechGeneration == generation else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voiceForSentence(text)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.08)
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.02

        let streamGen = audioEngine.beginPlaybackStream()
        let synth = self.synthesizer

        let buffers: [AVAudioPCMBuffer] = await withCheckedContinuation { continuation in
            let collector = SystemTTSBufferCollector(continuation: continuation)
            synth.write(utterance) { @Sendable buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    collector.finish()
                } else {
                    collector.append(pcm)
                }
            }
            // Safety cap in case a voice does not emit a trailing 0-frame sentinel.
            Task {
                try? await Task.sleep(for: .seconds(6))
                collector.finish()
            }
        }

        guard !Task.isCancelled, speechGeneration == generation else { return }
        var scheduledAny = false
        for buf in buffers {
            guard !Task.isCancelled, speechGeneration == generation else {
                audioEngine.stopPlaybackImmediately()
                return
            }
            if (try? audioEngine.schedulePCMBuffer(buf, generation: streamGen)) == true {
                scheduledAny = true
                updateSpeakingFlag(true)
            }
        }
        if scheduledAny {
            await audioEngine.finishPlaybackStreamAndWaitForDrain(generation: streamGen)
        }
    }

    func stopImmediately() {
        speechGeneration &+= 1
        drainTask?.cancel()
        drainTask = nil
        sentenceQueue.removeAll()
        audioEngine.stopPlaybackImmediately()
        onCancelRemoteSynthesis?()

        if synthesizer.isSpeaking || synthesizer.isPaused {
            _ = synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
            updateSpeakingFlag(false)
        }
    }

    func shouldIgnoreRecognizedEcho(_ recognizedText: String) -> Bool {
        filterRecognizedSpeech(recognizedText) == nil
    }

    func filterRecognizedSpeech(_ recognizedText: String) -> String? {
        let trimmed = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard isWithinEchoWindow, !recentSpokenHistory.isEmpty else { return trimmed }
        let activelyPlaying = isActivelySpeakingOnSpeakers
        return AssistantEchoFilter.extractUserSpeech(
            recognized: trimmed,
            recentSpokenText: recentSpokenHistory,
            isPostSpeechTail: !activelyPlaying,
            isSpeakerActivelyPlaying: activelyPlaying,
            isHardwareAECActive: isHardwareAECActive
        )
    }

    private func voiceForSentence(_ text: String) -> AVSpeechSynthesisVoice? {
        var cjkCount = 0
        var latinCount = 0
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                cjkCount += 1
            } else if (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122) {
                latinCount += 1
            }
        }
        if cjkCount == 0 && latinCount >= 3 {
            return preferredEnglishVoice ?? preferredChineseVoice
        }
        return preferredChineseVoice ?? preferredEnglishVoice
    }

    private func appendSpokenHistory(_ sentence: String) {
        if recentSpokenHistory.isEmpty {
            recentSpokenHistory = sentence
        } else {
            recentSpokenHistory += " " + sentence
        }
        // Keep only a tight recent window (100 chars) so old replies never poison echo checks.
        if recentSpokenHistory.count > 100 {
            recentSpokenHistory = String(recentSpokenHistory.suffix(100))
        }
    }

    private func updateSpeakingFlag(_ active: Bool) {
        guard isSpeaking != active else { return }
        isSpeaking = active
        onSpeakingStateChanged(active)
    }

    private static func selectBestVoice(languagePrefix: String, fallback: String) -> AVSpeechSynthesisVoice? {
        let altPrefix = languagePrefix.replacingOccurrences(of: "-", with: "_")
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            let lang = voice.language.lowercased()
            return lang.hasPrefix(languagePrefix) || lang.hasPrefix(altPrefix)
        }
        if let best = candidates.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return best
        }
        return AVSpeechSynthesisVoice(language: fallback)
    }
}

private final class SystemTTSBufferCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var continuation: CheckedContinuation<[AVAudioPCMBuffer], Never>?

    init(continuation: CheckedContinuation<[AVAudioPCMBuffer], Never>) {
        self.continuation = continuation
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        // Deep-copy buffer frames since AVSpeechSynthesizer may reuse internal backing storage across callbacks.
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
        copy.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for ch in 0..<channels {
                dst[ch].update(from: src[ch], count: frames)
            }
        } else if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            for ch in 0..<channels {
                dst[ch].update(from: src[ch], count: frames)
            }
        } else if let src = buffer.int32ChannelData, let dst = copy.int32ChannelData {
            for ch in 0..<channels {
                dst[ch].update(from: src[ch], count: frames)
            }
        }
        lock.lock()
        if continuation != nil {
            buffers.append(copy)
        }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        let cont = continuation
        continuation = nil
        let out = buffers
        buffers.removeAll()
        lock.unlock()
        cont?.resume(returning: out)
    }
}
