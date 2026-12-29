import AVFoundation
import Foundation
import VoiceDeskCore

/// Low-latency strictly local TTS speaker (`AVSpeechSynthesizer`) for real-time assistant voice replies.
/// Tracks recently spoken text for acoustic echo suppression and supports sub-millisecond barge-in silence.
@MainActor
final class AssistantVoiceSpeaker {
    var onSpeakingStateChanged: (Bool) -> Void = { _ in }

    private let synthesizer = AVSpeechSynthesizer()
    private var delegateProxy: DelegateProxy?
    private let preferredVoice: AVSpeechSynthesisVoice?
    private(set) var isSpeaking: Bool = false
    private var pendingUtteranceCount: Int = 0
    private var lastSpeechEndedUptime: TimeInterval = 0
    private var recentSpokenHistory: String = ""

    init() {
        self.preferredVoice = Self.selectBestChineseVoice()
        let proxy = DelegateProxy { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleSynthesizerEvent(event)
            }
        }
        self.delegateProxy = proxy
        self.synthesizer.delegate = proxy
    }

    /// True while TTS audio is playing or within a brief post-playback reverberation tail.
    var isWithinEchoWindow: Bool {
        if isSpeaking || synthesizer.isSpeaking { return true }
        guard !recentSpokenHistory.isEmpty else { return false }
        return (ProcessInfo.processInfo.systemUptime - lastSpeechEndedUptime) < 1.6
    }

    func resetTurnHistory() {
        stopImmediately()
        recentSpokenHistory = ""
        lastSpeechEndedUptime = 0
    }

    func enqueue(sentences: [String]) {
        for raw in sentences {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            appendSpokenHistory(text)

            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = preferredVoice
            utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.06)
            utterance.pitchMultiplier = 1.0
            utterance.preUtteranceDelay = 0.0
            utterance.postUtteranceDelay = 0.04

            pendingUtteranceCount += 1
            updateSpeakingFlag(true)
            synthesizer.speak(utterance)
        }
    }

    func stopImmediately() {
        pendingUtteranceCount = 0
        if synthesizer.isSpeaking || synthesizer.isPaused {
            _ = synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
            updateSpeakingFlag(false)
        }
    }

    func shouldIgnoreRecognizedEcho(_ recognizedText: String) -> Bool {
        guard isWithinEchoWindow, !recentSpokenHistory.isEmpty else { return false }
        return AssistantEchoFilter.isLikelySelfEcho(
            recognized: recognizedText,
            recentSpokenText: recentSpokenHistory
        )
    }

    private func appendSpokenHistory(_ sentence: String) {
        if recentSpokenHistory.isEmpty {
            recentSpokenHistory = sentence
        } else {
            recentSpokenHistory += " " + sentence
        }
        if recentSpokenHistory.count > 260 {
            recentSpokenHistory = String(recentSpokenHistory.suffix(260))
        }
    }

    private func updateSpeakingFlag(_ active: Bool) {
        guard isSpeaking != active else { return }
        isSpeaking = active
        onSpeakingStateChanged(active)
    }

    private enum SynthEvent {
        case started
        case ended
    }

    private func handleSynthesizerEvent(_ event: SynthEvent) {
        switch event {
        case .started:
            updateSpeakingFlag(true)
        case .ended:
            pendingUtteranceCount = max(0, pendingUtteranceCount - 1)
            if pendingUtteranceCount == 0 && !synthesizer.isSpeaking {
                lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
                updateSpeakingFlag(false)
            }
        }
    }

    private static func selectBestChineseVoice() -> AVSpeechSynthesisVoice? {
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            let lang = voice.language.lowercased()
            return lang.hasPrefix("zh-cn") || lang.hasPrefix("zh_cn")
        }
        if let best = candidates.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return best
        }
        return AVSpeechSynthesisVoice(language: "zh-CN")
    }

    private final class DelegateProxy: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private let handler: @Sendable (SynthEvent) -> Void

        init(handler: @escaping @Sendable (SynthEvent) -> Void) {
            self.handler = handler
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
            handler(.started)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            handler(.ended)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            handler(.ended)
        }
    }
}
