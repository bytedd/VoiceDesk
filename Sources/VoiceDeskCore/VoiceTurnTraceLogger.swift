import Foundation
import os

/// One structured JSONL record per finalized voice turn for post-hoc root-cause diagnosis.
/// Written strictly locally (owner-only 0600, size-bounded rotation) and never sent over the network.
public struct VoiceTurnTraceRecord: Sendable, Codable, Equatable {
    public let timestamp: String
    public let turnId: UInt64
    public let asrText: String
    public let route: String
    public let tier0Decision: String
    public let screenContextMode: String?
    public let screenApp: String?
    public let screenTitle: String?
    public let fastBrainLatencyMs: Double?
    public let fastBrainAction: String?
    public let fastBrainSpoken: String?
    public let guardDecision: String?
    public let outcome: String

    public init(
        timestamp: String = VoiceTurnTraceLogger.isoTimestamp(),
        turnId: UInt64,
        asrText: String,
        route: String,
        tier0Decision: String,
        screenContextMode: String? = nil,
        screenApp: String? = nil,
        screenTitle: String? = nil,
        fastBrainLatencyMs: Double? = nil,
        fastBrainAction: String? = nil,
        fastBrainSpoken: String? = nil,
        guardDecision: String? = nil,
        outcome: String
    ) {
        self.timestamp = timestamp
        self.turnId = turnId
        self.asrText = asrText
        self.route = route
        self.tier0Decision = tier0Decision
        self.screenContextMode = screenContextMode
        self.screenApp = screenApp
        self.screenTitle = screenTitle
        self.fastBrainLatencyMs = fastBrainLatencyMs
        self.fastBrainAction = fastBrainAction
        self.fastBrainSpoken = fastBrainSpoken
        self.guardDecision = guardDecision
        self.outcome = outcome
    }
}

/// Thread-safe, size-bounded local JSONL turn tracer (`~/.voicedesk/logs/voice-turns.jsonl`).
/// Eliminates blind debugging by recording every turn's ASR text, Tier-0/1/2 route, context mode,
/// FastBrain action, grounding guard decision, and final execution outcome.
public final class VoiceTurnTraceLogger: Sendable {
    public let fileURL: URL
    public let maxFileBytes: UInt64
    public let isEnabled: Bool

    private let ioQueue = DispatchQueue(label: "com.voicedesk.turn-trace", qos: .utility)

    public static var defaultLogURL: URL {
        if let custom = ProcessInfo.processInfo.environment["VOICEDESK_TURN_TRACE_PATH"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".voicedesk/logs/voice-turns.jsonl")
    }

    public init(
        fileURL: URL = VoiceTurnTraceLogger.defaultLogURL,
        maxFileBytes: UInt64 = 512 * 1024,
        isEnabled: Bool? = nil
    ) {
        self.fileURL = fileURL
        self.maxFileBytes = max(16 * 1024, maxFileBytes)
        if let isEnabled {
            self.isEnabled = isEnabled
        } else {
            self.isEnabled = ProcessInfo.processInfo.environment["VOICEDESK_DISABLE_TURN_TRACE"] != "1"
        }
    }

    public func record(_ entry: VoiceTurnTraceRecord) {
        guard isEnabled else { return }
        ioQueue.async { [fileURL, maxFileBytes] in
            Self.appendLine(entry, to: fileURL, maxFileBytes: maxFileBytes)
        }
    }

    /// Synchronous write helper intended for unit tests and shutdown flushes.
    public func recordSync(_ entry: VoiceTurnTraceRecord) {
        guard isEnabled else { return }
        ioQueue.sync {
            Self.appendLine(entry, to: fileURL, maxFileBytes: maxFileBytes)
        }
    }

    public static func isoTimestamp(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    private static func appendLine(_ entry: VoiceTurnTraceRecord, to url: URL, maxFileBytes: UInt64) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size >= maxFileBytes {
                let rotated = dir.appendingPathComponent("voice-turns.prev.jsonl")
                try? fm.removeItem(at: rotated)
                try? fm.moveItem(at: url, to: rotated)
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var line = try encoder.encode(entry)
            line.append(0x0A) // '\n'

            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: line, attributes: [.posixPermissions: 0o600])
            } else {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            }
        } catch {
            // Best-effort diagnostics; never disrupt voice execution on disk I/O errors.
        }
    }
}
