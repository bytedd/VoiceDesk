import Foundation
import Testing
@testable import VoiceDeskCore

@Suite("Continuous voice endpoint & routing policy tests")
struct VoiceEndpointDetectorTests {
    private func feed(
        _ detector: inout VoiceEndpointDetector,
        rms: Double,
        count: Int,
        step: TimeInterval = 0.05
    ) -> [VoiceEndpointEvent] {
        var events: [VoiceEndpointEvent] = []
        for _ in 0..<count {
            let event = detector.process(rms: rms, duration: step)
            if event != .none { events.append(event) }
        }
        return events
    }

    @Test("Silence and isolated clicks never produce an utterance")
    func ignoresSilenceAndClicks() {
        var detector = VoiceEndpointDetector()
        #expect(feed(&detector, rms: 0.002, count: 200).isEmpty)
        // Three brief 0.1s clicks separated by silence must decay rather than accumulate.
        for _ in 0..<3 {
            #expect(feed(&detector, rms: 0.08, count: 2) == [])
            #expect(feed(&detector, rms: 0.0, count: 10) == [])
        }
        #expect(!detector.hasConfirmedSpeech)
    }

    @Test("Sustained speech confirms once and tolerates short pauses before endpoint")
    func detectsSpeechAndSilenceEndpoint() {
        var detector = VoiceEndpointDetector()
        #expect(feed(&detector, rms: 0.05, count: 4) == [.speechStarted])
        #expect(detector.hasConfirmedSpeech)
        // 0.4s pause is shorter than the 0.85s endpoint timeout.
        #expect(feed(&detector, rms: 0.0, count: 8) == [])
        // Hysteresis-level phoneme resets silence accumulation.
        #expect(feed(&detector, rms: 0.013, count: 10) == [])
        #expect(feed(&detector, rms: 0.001, count: 16) == [])
        #expect(feed(&detector, rms: 0.001, count: 2) == [.finishRequested])
        #expect(!detector.hasConfirmedSpeech)
        // Detector is reusable immediately after emitting a boundary.
        #expect(feed(&detector, rms: 0.04, count: 4) == [.speechStarted])
    }

    @Test("Maximum utterance duration bounds continuous nonstop audio")
    func enforcesMaximumUtteranceDuration() {
        var detector = VoiceEndpointDetector(configuration: VoiceEndpointConfiguration(maximumUtteranceDuration: 1.0))
        var events: [VoiceEndpointEvent] = []
        for _ in 0..<24 {
            let event = detector.process(rms: 0.05, duration: 0.05)
            if event != .none { events.append(event) }
            if event == .finishRequested { break }
        }
        #expect(events == [.speechStarted, .finishRequested])
    }

    @Test("Continuous speech routing interrupts busy sessions, queues idle sessions, and holds for confirmation")
    func speechRoutingPolicy() {
        #expect(ContinuousSpeechPolicy.decide(
            rawText: "  ", sessionId: "s1", sessionBusy: false, confirmationPending: false
        ) == .drop)
        #expect(ContinuousSpeechPolicy.decide(
            rawText: "改成红色", sessionId: "s1", sessionBusy: true, confirmationPending: true
        ) == .holdForConfirmation)
        #expect(ContinuousSpeechPolicy.decide(
            rawText: "改成红色", sessionId: "s1", sessionBusy: true, confirmationPending: false
        ) == .deliver(text: "改成红色", sessionId: "s1", interruptRunning: true))
        #expect(ContinuousSpeechPolicy.decide(
            rawText: "改成红色", sessionId: "s1", sessionBusy: false, confirmationPending: false
        ) == .deliver(text: "改成红色", sessionId: "s1", interruptRunning: false))
    }
}
