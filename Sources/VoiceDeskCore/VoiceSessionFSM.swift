import Foundation

/// Explicit finite-state phase for a continuous Skydive voice session.
public enum VoiceSessionPhase: Sendable, Equatable {
    case inactive
    case muted
    case listening
    case userSpeaking(turnId: UInt64, isBargeIn: Bool)
    case thinking(turnId: UInt64)
    case speaking(turnId: UInt64)
    case executing(turnId: UInt64)
    case awaitingConfirmation
}

/// Deterministic side effects emitted by `VoiceSessionStateMachine` transitions.
public enum VoiceSessionEffect: Sendable, Equatable {
    case stopPlaybackImmediately
    case cancelRemoteSpeechSynthesis
    case cancelFastBrainTurn
    case cancelDSHTurn
    case pauseDesktopExecution
    case resetSpeechSegmenter
    case clearReplyPreview
}

/// Pure, unit-testable finite state machine coordinating turn generations (`turnId`) and instant barge-in.
/// Any late LLM token, TTS PCM buffer, or DSH chunk whose `turnId < activeTurnId` is dropped deterministically.
public struct VoiceSessionStateMachine: Sendable, Equatable {
    public private(set) var phase: VoiceSessionPhase = .inactive
    public private(set) var activeTurnId: UInt64 = 0
    public private(set) var bargeInCancelledTurnId: UInt64 = 0

    public private(set) var isAssistantSpeaking: Bool = false
    public private(set) var isFastBrainThinking: Bool = false
    public private(set) var isDSHBusy: Bool = false
    public private(set) var isToolExecuting: Bool = false
    public private(set) var hasPendingConfirmation: Bool = false

    public init() {}

    public var isActive: Bool {
        phase != .inactive
    }

    public var isUserSpeaking: Bool {
        if case .userSpeaking = phase { return true }
        return false
    }

    public var hasActiveWork: Bool {
        isAssistantSpeaking || isFastBrainThinking || isDSHBusy || isToolExecuting
    }

    public func isCurrentTurn(_ turnId: UInt64) -> Bool {
        turnId != 0 && turnId == activeTurnId
    }

    public mutating func startSession(muted: Bool = false) {
        activeTurnId &+= 1
        bargeInCancelledTurnId = 0
        isAssistantSpeaking = false
        isFastBrainThinking = false
        isToolExecuting = false
        phase = muted ? .muted : .listening
    }

    public mutating func stopSession() -> [VoiceSessionEffect] {
        activeTurnId &+= 1
        bargeInCancelledTurnId = 0
        isAssistantSpeaking = false
        isFastBrainThinking = false
        isDSHBusy = false
        isToolExecuting = false
        phase = .inactive
        return [
            .stopPlaybackImmediately,
            .cancelRemoteSpeechSynthesis,
            .cancelFastBrainTurn,
            .resetSpeechSegmenter,
            .clearReplyPreview
        ]
    }

    public mutating func setMuted(_ muted: Bool) {
        guard phase != .inactive else { return }
        if muted {
            phase = .muted
        } else if phase == .muted {
            phase = .listening
            reconcileIdlePhase()
        }
    }

    public mutating func setPendingConfirmation(_ pending: Bool) {
        hasPendingConfirmation = pending
        guard phase != .inactive else { return }
        if pending {
            phase = .awaitingConfirmation
        } else if phase == .awaitingConfirmation {
            reconcileIdlePhase()
        }
    }

    public mutating func setDSHBusy(_ busy: Bool) {
        isDSHBusy = busy
        guard phase != .inactive, !isUserSpeaking, !hasPendingConfirmation else { return }
        reconcileIdlePhase()
    }

    public mutating func setToolExecuting(_ executing: Bool) {
        isToolExecuting = executing
        guard phase != .inactive, !isUserSpeaking, !hasPendingConfirmation else { return }
        reconcileIdlePhase()
    }

    /// Called immediately when acoustic VAD or partial ASR confirms user speech onset.
    /// If the assistant is currently speaking or thinking, this IMMEDIATELY stops playback and invalidates
    /// the previous `turnId` in < 5 ms without waiting for ASR finalization.
    public mutating func beginUserSpeech(acousticBargeIn: Bool) -> (turnId: UInt64, isBargeIn: Bool, effects: [VoiceSessionEffect]) {
        guard phase != .inactive, phase != .muted, !hasPendingConfirmation else {
            return (activeTurnId, false, [])
        }
        if case .userSpeaking(let currentId, let alreadyBargeIn) = phase {
            return (currentId, alreadyBargeIn, [])
        }

        let wasSpeaking = isAssistantSpeaking
        let wasThinking = isFastBrainThinking
        let wasDSHBusy = isDSHBusy
        let wasExecuting = isToolExecuting
        let isBargeIn = acousticBargeIn || wasSpeaking || wasThinking || wasDSHBusy || wasExecuting

        activeTurnId &+= 1
        let newTurnId = activeTurnId
        var effects: [VoiceSessionEffect] = []

        if wasSpeaking || acousticBargeIn {
            isAssistantSpeaking = false
            effects.append(.stopPlaybackImmediately)
            effects.append(.cancelRemoteSpeechSynthesis)
            effects.append(.resetSpeechSegmenter)
            effects.append(.clearReplyPreview)
        }
        if wasThinking {
            isFastBrainThinking = false
            effects.append(.cancelFastBrainTurn)
        }
        if wasSpeaking && !wasExecuting {
            effects.append(.pauseDesktopExecution)
            if wasDSHBusy {
                bargeInCancelledTurnId = newTurnId
                effects.append(.cancelDSHTurn)
            }
        }

        phase = .userSpeaking(turnId: newTurnId, isBargeIn: isBargeIn)
        return (newTurnId, isBargeIn, deduplicate(effects))
    }

    /// Called when an utterance finalizes and is ready to route (Tier 0 / FastBrain / DSH).
    public mutating func finishUserSpeech() -> (turnId: UInt64, didAlreadyCancelDSH: Bool) {
        if case .userSpeaking(let turnId, _) = phase {
            let alreadyCancelled = (turnId != 0 && bargeInCancelledTurnId == turnId)
            phase = .thinking(turnId: turnId)
            return (turnId, alreadyCancelled)
        }
        activeTurnId &+= 1
        let turnId = activeTurnId
        if phase != .inactive && phase != .muted {
            phase = .thinking(turnId: turnId)
        }
        return (turnId, false)
    }

    public mutating func markFastBrainThinking(_ thinking: Bool, turnId: UInt64) {
        guard isCurrentTurn(turnId) else { return }
        isFastBrainThinking = thinking
        if thinking, !isUserSpeaking, !hasPendingConfirmation, phase != .inactive, phase != .muted {
            phase = .thinking(turnId: turnId)
        } else if !thinking {
            reconcileIdlePhase()
        }
    }

    public mutating func markAssistantSpeaking(_ speaking: Bool) {
        isAssistantSpeaking = speaking
        guard phase != .inactive, phase != .muted, !isUserSpeaking, !hasPendingConfirmation else { return }
        if speaking {
            phase = .speaking(turnId: activeTurnId)
        } else {
            reconcileIdlePhase()
        }
    }

    /// Explicit stop command ("停" / Esc / Stop button / human takeover): stops all active work while staying hot.
    public mutating func triggerExplicitStop() -> [VoiceSessionEffect] {
        activeTurnId &+= 1
        bargeInCancelledTurnId = 0
        isAssistantSpeaking = false
        isFastBrainThinking = false
        isDSHBusy = false
        isToolExecuting = false
        if phase != .inactive && phase != .muted {
            phase = hasPendingConfirmation ? .awaitingConfirmation : .listening
        }
        return [
            .stopPlaybackImmediately,
            .cancelRemoteSpeechSynthesis,
            .cancelFastBrainTurn,
            .pauseDesktopExecution,
            .cancelDSHTurn,
            .resetSpeechSegmenter,
            .clearReplyPreview
        ]
    }

    private mutating func reconcileIdlePhase() {
        guard phase != .inactive, phase != .muted else { return }
        if hasPendingConfirmation {
            phase = .awaitingConfirmation
        } else if isToolExecuting {
            phase = .executing(turnId: activeTurnId)
        } else if isAssistantSpeaking {
            phase = .speaking(turnId: activeTurnId)
        } else if isFastBrainThinking || isDSHBusy {
            phase = .thinking(turnId: activeTurnId)
        } else {
            phase = .listening
        }
    }

    private func deduplicate(_ effects: [VoiceSessionEffect]) -> [VoiceSessionEffect] {
        var out: [VoiceSessionEffect] = []
        for e in effects where !out.contains(e) {
            out.append(e)
        }
        return out
    }
}
