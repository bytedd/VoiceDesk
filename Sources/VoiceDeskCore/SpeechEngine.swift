import AVFoundation
import Foundation
import Speech
import os

public struct SpeechCapabilityReport: Sendable, Codable, Equatable {
    public let localeIdentifier: String
    public let recognizerInitialized: Bool
    public let isAvailable: Bool
    public let supportsOnDeviceRecognition: Bool
    public let authorizationStatus: String
    public let microphoneAuthorizationStatus: String
}

public struct BenchmarkCorpusCase: Sendable, Codable {
    public let caseId: String
    public let category: String
    public let audioPath: String
    public let speechOnsetMs: Double
    public let lastSpeechFrameMs: Double
    public let audioDurationMs: Double
    public let expectedIntentKeywords: [String]
    public let expectedForbiddenKeywords: [String]?
    public let isStopCommand: Bool?
}

public struct BenchmarkCaseResult: Sendable, Codable {
    public let caseId: String
    public let category: String
    public let concurrentAX: Bool
    public let status: String
    public let errorCode: String?
    public let errorDetail: String?
    public let requiresOnDeviceEnforced: Bool
    public let partialCount: Int
    public let partialRevisionsDiscarded: Int
    public let firstPartialWallMs: Double?
    public let finalResultWallMs: Double?
    public let finalMinusAudioDurationMs: Double?
    public let intentMatched: Bool
    public let forbiddenViolated: Bool
    public let localStopTriggered: Bool
    public let rawFinalText: String?
    public let resolvedText: String?

    public init(
        caseId: String, category: String, concurrentAX: Bool, status: String,
        errorCode: String?, errorDetail: String?, requiresOnDeviceEnforced: Bool,
        partialCount: Int, partialRevisionsDiscarded: Int,
        firstPartialWallMs: Double?, finalResultWallMs: Double?, finalMinusAudioDurationMs: Double?,
        intentMatched: Bool, forbiddenViolated: Bool, localStopTriggered: Bool,
        rawFinalText: String? = nil, resolvedText: String? = nil
    ) {
        self.caseId = caseId
        self.category = category
        self.concurrentAX = concurrentAX
        self.status = status
        self.errorCode = errorCode
        self.errorDetail = errorDetail
        self.requiresOnDeviceEnforced = requiresOnDeviceEnforced
        self.partialCount = partialCount
        self.partialRevisionsDiscarded = partialRevisionsDiscarded
        self.firstPartialWallMs = firstPartialWallMs
        self.finalResultWallMs = finalResultWallMs
        self.finalMinusAudioDurationMs = finalMinusAudioDurationMs
        self.intentMatched = intentMatched
        self.forbiddenViolated = forbiddenViolated
        self.localStopTriggered = localStopTriggered
        self.rawFinalText = rawFinalText
        self.resolvedText = resolvedText
    }
}

/// Strictly on-device (`requiresOnDeviceRecognition = true`) Apple Speech engine for `zh-CN`.
/// Never falls back to cloud recognition; immediately fails with `ASR_UNAVAILABLE` if offline capability or TCC grant is absent.
public enum SpeechEngine {
    public static func authorizationStatusString(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .authorized: return "authorized"
        @unknown default: return "unknown"
        }
    }

    public static func micAuthorizationStatusString(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "unknown"
        }
    }

    /// Passive capability inspection: does NOT trigger TCC prompts or open audio devices.
    public static func probeCapabilities(localeId: String = "zh-CN") -> SpeechCapabilityReport {
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
        let speechAuth = SFSpeechRecognizer.authorizationStatus()
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        return SpeechCapabilityReport(
            localeIdentifier: localeId,
            recognizerInitialized: recognizer != nil,
            isAvailable: recognizer?.isAvailable ?? false,
            supportsOnDeviceRecognition: recognizer?.supportsOnDeviceRecognition ?? false,
            authorizationStatus: authorizationStatusString(speechAuth),
            microphoneAuthorizationStatus: micAuthorizationStatusString(micAuth)
        )
    }

    /// Requests Speech Recognition TCC permission when explicitly invoked by user action or interactive `--request-speech-auth`.
    public static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    /// Recognizes a pre-recorded local test audio file using `SFSpeechURLRecognitionRequest` with `requiresOnDeviceRecognition = true`.
    /// Records monotonic clock timings and self-correction partial revisions without persisting user transcripts to logs.
    public static func benchmarkAudioFile(
        item: BenchmarkCorpusCase,
        concurrentAX: Bool,
        localeId: String = "zh-CN",
        timeoutMs: UInt64 = 10_000
    ) async -> BenchmarkCaseResult {
        let auth = SFSpeechRecognizer.authorizationStatus()
        guard auth == .authorized else {
            return BenchmarkCaseResult(
                caseId: item.caseId,
                category: item.category,
                concurrentAX: concurrentAX,
                status: "blocked",
                errorCode: ExecutionErrorCode.asrUnavailable.rawValue,
                errorDetail: "Speech recognition TCC status is \(authorizationStatusString(auth)); refusing cloud fallback",
                requiresOnDeviceEnforced: true,
                partialCount: 0,
                partialRevisionsDiscarded: 0,
                firstPartialWallMs: nil,
                finalResultWallMs: nil,
                finalMinusAudioDurationMs: nil,
                intentMatched: false,
                forbiddenViolated: false,
                localStopTriggered: false
            )
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            return BenchmarkCaseResult(
                caseId: item.caseId,
                category: item.category,
                concurrentAX: concurrentAX,
                status: "blocked",
                errorCode: ExecutionErrorCode.asrUnavailable.rawValue,
                errorDetail: "On-device zh-CN recognizer unavailable; refusing cloud fallback",
                requiresOnDeviceEnforced: true,
                partialCount: 0,
                partialRevisionsDiscarded: 0,
                firstPartialWallMs: nil,
                finalResultWallMs: nil,
                finalMinusAudioDurationMs: nil,
                intentMatched: false,
                forbiddenViolated: false,
                localStopTriggered: false
            )
        }

        let url = URL(fileURLWithPath: item.audioPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return BenchmarkCaseResult(
                caseId: item.caseId,
                category: item.category,
                concurrentAX: concurrentAX,
                status: "error",
                errorCode: ExecutionErrorCode.asrUnavailable.rawValue,
                errorDetail: "Audio fixture file missing",
                requiresOnDeviceEnforced: true,
                partialCount: 0,
                partialRevisionsDiscarded: 0,
                firstPartialWallMs: nil,
                finalResultWallMs: nil,
                finalMinusAudioDurationMs: nil,
                intentMatched: false,
                forbiddenViolated: false,
                localStopTriggered: false
            )
        }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true

        struct TaskState: Sendable {
            var completed = false
            var firstPartialNs: UInt64?
            var finalNs: UInt64?
            var partialCount = 0
            var revisionsDiscarded = 0
            var previousPartial: String = ""
            var finalText: String = ""
            var localStopHit = false
            var errorMessage: String?
        }

        // Objective-C SFSpeechRecognitionTask lacks a Sendable annotation in Speech.framework headers;
        // protect cancellation access behind an unfair lock so timeout cancellation is race-free.
        final class LockedSpeechTaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: SFSpeechRecognitionTask?
            func set(_ t: SFSpeechRecognitionTask) {
                lock.lock(); task = t; lock.unlock()
            }
            func cancel() {
                lock.lock(); let t = task; task = nil; lock.unlock()
                t?.cancel()
            }
        }

        let taskBox = LockedSpeechTaskBox()
        let stateLock = OSAllocatedUnfairLock(initialState: TaskState())
        let startNs = DispatchTime.now().uptimeNanoseconds

        let outcome: TaskState = await withCheckedContinuation { continuation in
            let resumeOnce: @Sendable () -> Void = {
                let snap = stateLock.withLock { s -> TaskState? in
                    if s.completed { return nil }
                    s.completed = true
                    return s
                }
                if let snap {
                    continuation.resume(returning: snap)
                }
            }

            let createdTask = recognizer.recognitionTask(with: request) { result, error in
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if let result {
                    let text = result.bestTranscription.formattedString
                    let isFinal = result.isFinal
                    let shouldFinish = stateLock.withLock { s -> Bool in
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if s.firstPartialNs == nil {
                                s.firstPartialNs = nowNs
                            }
                            if !isFinal {
                                s.partialCount += 1
                                if !s.previousPartial.isEmpty && !text.hasPrefix(s.previousPartial) {
                                    s.revisionsDiscarded += 1
                                }
                                s.previousPartial = text
                            }
                            if LocalStopPhraseMatcher.isStopCommand(text) {
                                s.localStopHit = true
                            }
                        }
                        if isFinal {
                            s.finalNs = nowNs
                            s.finalText = text
                            return true
                        }
                        return false
                    }
                    if shouldFinish {
                        resumeOnce()
                        return
                    }
                }
                if let error {
                    stateLock.withLock { s in
                        s.errorMessage = error.localizedDescription
                        if s.finalNs == nil { s.finalNs = nowNs }
                    }
                    resumeOnce()
                }
            }
            taskBox.set(createdTask)

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs))) { @Sendable in
                let timedOut = stateLock.withLock { s -> Bool in
                    if s.completed { return false }
                    s.errorMessage = "ASR recognition timed out after \(timeoutMs)ms"
                    return true
                }
                if timedOut {
                    taskBox.cancel()
                    resumeOnce()
                }
            }
        }

        if let errMsg = outcome.errorMessage, outcome.finalText.isEmpty {
            return BenchmarkCaseResult(
                caseId: item.caseId,
                category: item.category,
                concurrentAX: concurrentAX,
                status: "blocked",
                errorCode: ExecutionErrorCode.asrUnavailable.rawValue,
                errorDetail: errMsg,
                requiresOnDeviceEnforced: true,
                partialCount: outcome.partialCount,
                partialRevisionsDiscarded: outcome.revisionsDiscarded,
                firstPartialWallMs: outcome.firstPartialNs.map { Double($0 &- startNs) / 1_000_000.0 },
                finalResultWallMs: outcome.finalNs.map { Double($0 &- startNs) / 1_000_000.0 },
                finalMinusAudioDurationMs: nil,
                intentMatched: false,
                forbiddenViolated: false,
                localStopTriggered: outcome.localStopHit,
                rawFinalText: outcome.finalText,
                resolvedText: Self.resolveSelfCorrection(outcome.finalText)
            )
        }

        // Resolve self-corrections such as "张三……不对，张珊" -> keep corrected tail after "不对" / "改成" / "不是"
        let normalizedResolved = Self.resolveSelfCorrection(outcome.finalText)
        let intentMatched = item.expectedIntentKeywords.allSatisfy { kw in
            normalizedResolved.localizedCaseInsensitiveContains(kw)
        }
        let forbiddenViolated = (item.expectedForbiddenKeywords ?? []).contains { bad in
            normalizedResolved.localizedCaseInsensitiveContains(bad)
        }
        let firstMs = outcome.firstPartialNs.map { Double($0 &- startNs) / 1_000_000.0 }
        let finalMs = outcome.finalNs.map { Double($0 &- startNs) / 1_000_000.0 }

        return BenchmarkCaseResult(
            caseId: item.caseId,
            category: item.category,
            concurrentAX: concurrentAX,
            status: "ok",
            errorCode: nil,
            errorDetail: nil,
            requiresOnDeviceEnforced: true,
            partialCount: outcome.partialCount,
            partialRevisionsDiscarded: outcome.revisionsDiscarded,
            firstPartialWallMs: firstMs,
            finalResultWallMs: finalMs,
            finalMinusAudioDurationMs: finalMs.map { $0 - item.audioDurationMs },
            intentMatched: intentMatched,
            forbiddenViolated: forbiddenViolated,
            localStopTriggered: outcome.localStopHit,
            rawFinalText: outcome.finalText,
            resolvedText: normalizedResolved
        )
    }

    /// Resolves spoken self-correction markers ("不对，" / "更正一下" / "说错了") without corrupting normal clauses like "为什么不对".
    public static func resolveSelfCorrection(_ raw: String) -> String {
        let markers = [
            "更正一下，", "更正一下,", "更正一下",
            "说错了，", "说错了,", "说错了",
            "不是，是", "不是,是",
            "不对，", "不对,", "不对是",
            "……不对", "...不对", "，不对", ",不对"
        ]
        var working = raw
        for marker in markers {
            if let range = working.range(of: marker, options: .backwards) {
                let tail = String(working[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。：:；;")))
                if !tail.isEmpty {
                    working = tail
                    break
                }
            }
        }
        return working
    }
}
