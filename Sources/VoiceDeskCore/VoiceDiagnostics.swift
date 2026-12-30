import Foundation
import os

public enum VoiceDiagnosticKind: String, Sendable, Codable, CaseIterable {
    case asrPartial = "ASR"
    case asrFinal = "语音"
    case echoFiltered = "回声过滤"
    case stopCommand = "口令停止"
    case audioRoute = "音频路由"
    case delivery = "发往DSH"
    case tts = "语音播报"
    case lease = "窗口租约"
    case mcpEvent = "桌面控制"
    case focus = "焦点恢复"
    case system = "系统"
}

public struct VoiceDiagnosticEntry: Identifiable, Sendable, Codable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let kind: VoiceDiagnosticKind
    public let summary: String
    public let detail: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: VoiceDiagnosticKind,
        summary: String,
        detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.summary = summary
        self.detail = detail
    }
}

/// Thread-safe bounded ring buffer capturing live VoiceDesk audio/ASR/echo/bridge/lease diagnostics
/// so users can inspect "why didn't it hear or answer me" directly inside the app without Terminal `log show`.
public final class VoiceDiagnosticsRingBuffer: Sendable {
    private struct Storage: Sendable {
        var entries: [VoiceDiagnosticEntry] = []
    }

    public let capacity: Int
    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    public init(capacity: Int = 60) {
        self.capacity = max(8, capacity)
    }

    public func record(
        _ kind: VoiceDiagnosticKind,
        summary: String,
        detail: String? = nil,
        timestamp: Date = Date()
    ) {
        let entry = VoiceDiagnosticEntry(
            timestamp: timestamp,
            kind: kind,
            summary: String(summary.prefix(160)),
            detail: detail.map { String($0.prefix(320)) }
        )
        lock.withLock { storage in
            storage.entries.append(entry)
            if storage.entries.count > capacity {
                storage.entries.removeFirst(storage.entries.count - capacity)
            }
        }
    }

    public func snapshot() -> [VoiceDiagnosticEntry] {
        lock.withLock { $0.entries }
    }

    public func clear() {
        lock.withLock { $0.entries.removeAll(keepingCapacity: true) }
    }

    public func exportText() -> String {
        let items = snapshot()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withTime, .withColonSeparatorInTime, .withFractionalSeconds]
        return items.map { entry in
            let ts = formatter.string(from: entry.timestamp)
            if let detail = entry.detail, !detail.isEmpty {
                return "[\(ts)] [\(entry.kind.rawValue)] \(entry.summary) — \(detail)"
            }
            return "[\(ts)] [\(entry.kind.rawValue)] \(entry.summary)"
        }.joined(separator: "\n")
    }
}

/// Decides how a newly finalized user utterance should be delivered to DSH when a turn is already running.
/// Prevents natural follow-ups ("切到网络", "顺便看一下日志") from destructively killing an in-progress action,
/// while ensuring explicit redirects/interruptions immediately cancel and replace the running turn.
public enum VoiceTurnDeliveryStrategy: Sendable, Equatable {
    case queue
    case steer
    case interruptAndSend
}

public enum VoiceTurnInterruptionPolicy {
    private static let explicitRedirectPrefixes: [String] = [
        "算了", "不用了", "别做了", "别点", "别动", "别弄", "别管",
        "等等", "等一下", "先等等", "停一下", "先停", "换一个", "换个",
        "不是这个", "不是那个", "重来", "重新来", "取消", "停止",
        "never mind", "nevermind", "cancel", "stop", "wait", "actually no"
    ]

    public static func isExplicitRedirect(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        if LocalStopPhraseMatcher.isStopCommand(trimmed) {
            return true
        }
        return explicitRedirectPrefixes.contains { prefix in
            trimmed.hasPrefix(prefix) || trimmed == prefix
        }
    }

    public static func classify(
        text: String,
        isTargetSessionBusy: Bool,
        isAssistantSpeaking: Bool,
        isToolExecuting: Bool,
        didAlreadyCancelForCurrentUtterance: Bool
    ) -> VoiceTurnDeliveryStrategy {
        guard isTargetSessionBusy else {
            return .queue
        }
        if didAlreadyCancelForCurrentUtterance {
            // Avoid redundant double-cancel when barge-in already issued cancelSession.
            return .queue
        }
        if isExplicitRedirect(text) {
            return .interruptAndSend
        }
        if isAssistantSpeaking && !isToolExecuting {
            // User spoke over assistant TTS playback: interrupt the spoken reply and start fresh.
            return .interruptAndSend
        }
        // Natural follow-up while agent is thinking/executing: steer cleanly without killing current tool chain.
        return .steer
    }
}

/// Client-side watchdog detecting DSH turns that end silently with zero assistant output
/// (e.g. instant 429 rate-limit errors before the host bridge plugin is reloaded) or stall silently.
public struct DSHTurnOutcomeWatchdog: Sendable, Equatable {
    public enum Alert: Sendable, Equatable {
        case emptyTurnEnded(promptText: String)
        case stalledWaiting(promptText: String)
    }

    public private(set) var sessionId: String?
    public private(set) var promptText: String = ""
    public private(set) var dispatchedAtUptime: TimeInterval = 0
    public private(set) var sawRunning: Bool = false
    public private(set) var sawAssistantOutput: Bool = false
    public private(set) var didEmitEmptyAlert: Bool = false
    public private(set) var didEmitStalledAlert: Bool = false

    public let fastFailGraceSeconds: TimeInterval
    public let stallNoticeSeconds: TimeInterval

    public init(fastFailGraceSeconds: TimeInterval = 2.6, stallNoticeSeconds: TimeInterval = 18.0) {
        self.fastFailGraceSeconds = fastFailGraceSeconds
        self.stallNoticeSeconds = stallNoticeSeconds
    }

    public mutating func markDispatched(sessionId: String, promptText: String, nowUptime: TimeInterval) {
        self.sessionId = sessionId
        self.promptText = promptText
        self.dispatchedAtUptime = nowUptime
        self.sawRunning = false
        self.sawAssistantOutput = false
        self.didEmitEmptyAlert = false
        self.didEmitStalledAlert = false
    }

    public mutating func markAssistantOutput(for sessionId: String) {
        guard self.sessionId == sessionId else { return }
        self.sawAssistantOutput = true
        self.sessionId = nil
    }

    public mutating func clear() {
        self.sessionId = nil
        self.promptText = ""
        self.sawRunning = false
        self.sawAssistantOutput = false
        self.didEmitEmptyAlert = false
        self.didEmitStalledAlert = false
    }

    public mutating func evaluate(
        sessionId: String,
        isBusy: Bool,
        needsInput: Bool,
        isToolExecuting: Bool,
        nowUptime: TimeInterval
    ) -> Alert? {
        guard let activeSid = self.sessionId, activeSid == sessionId, !sawAssistantOutput else {
            return nil
        }
        if isBusy {
            sawRunning = true
            let elapsed = nowUptime - dispatchedAtUptime
            if !isToolExecuting && !didEmitStalledAlert && elapsed >= stallNoticeSeconds {
                didEmitStalledAlert = true
                return .stalledWaiting(promptText: promptText)
            }
            return nil
        }
        if needsInput {
            return nil
        }
        // DSH is now idle with zero assistant output: either we observed `running: true -> false`,
        // or the turn crashed in < 500ms between polls (e.g. HTTP 429 rate limit) and grace elapsed.
        let elapsed = nowUptime - dispatchedAtUptime
        if !didEmitEmptyAlert && (sawRunning || elapsed >= fastFailGraceSeconds) {
            didEmitEmptyAlert = true
            let failedPrompt = promptText
            self.sessionId = nil
            return .emptyTurnEnded(promptText: failedPrompt)
        }
        return nil
    }
}
