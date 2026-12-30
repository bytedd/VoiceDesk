import Foundation

/// Cleans and formats streaming Markdown assistant replies for the compact Skydive capsule subtitle.
public enum AssistantSubtitleFormatter {
    public static func formatCapsulePreview(_ rawText: String, maxChars: Int = 68) -> String {
        let stripped = stripCodeBlocks(from: rawText, placeholder: " [代码] ")
        let plain = cleanMarkdownInline(stripped)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let collapsed = collapseSpaces(plain)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxChars {
            return collapsed
        }
        // Show the live rolling tail so streaming text stays readable in a 1-2 line capsule.
        let tail = String(collapsed.suffix(maxChars))
        return "…" + tail.trimmingCharacters(in: .whitespaces)
    }

    public static func cleanForSpeech(_ rawSegment: String) -> String {
        var text = cleanMarkdownInline(rawSegment)
        // Replace long absolute paths `/Users/foo/bar/Baz.swift` with just `Baz.swift` for natural speech.
        text = replaceRegex(in: text, pattern: #"(/[A-Za-z0-9._-]+){2,}/([A-Za-z0-9._-]+)"#, template: "$2")
        // Drop raw URLs so TTS does not spell out https://...
        text = replaceRegex(in: text, pattern: #"https?://\S+"#, template: "")
        text = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: "，")
        text = collapseSpaces(text)
        return text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-•*#>|")))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripCodeBlocks(from text: String, placeholder: String) -> String {
        var result = ""
        var index = text.startIndex
        var inFence = false
        while index < text.endIndex {
            if text[index...].hasPrefix("```") {
                inFence.toggle()
                if inFence, !placeholder.isEmpty {
                    result.append(placeholder)
                }
                index = text.index(index, offsetBy: 3, limitedBy: text.endIndex) ?? text.endIndex
                // Skip optional language tag on opening fence line
                if inFence {
                    while index < text.endIndex && text[index] != "\n" {
                        index = text.index(after: index)
                    }
                }
                continue
            }
            if !inFence {
                result.append(text[index])
            }
            index = text.index(after: index)
        }
        return result
    }

    private static func cleanMarkdownInline(_ input: String) -> String {
        var s = input
        // Markdown links `[label](url)` -> `label`
        s = replaceRegex(in: s, pattern: #"\[([^\]]+)\]\([^)]+\)"#, template: "$1")
        // Inline formatting markers
        for token in ["**", "__", "`", "~~"] {
            s = s.replacingOccurrences(of: token, with: "")
        }
        // Leading markdown heading markers
        s = replaceRegex(in: s, pattern: #"(?m)^\s{0,3}#{1,6}\s*"#, template: "")
        return s
    }

    private static func replaceRegex(in text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func collapseSpaces(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var prevSpace = false
        for ch in text {
            if ch.isWhitespace {
                if !prevSpace {
                    out.append(" ")
                    prevSpace = true
                }
            } else {
                out.append(ch)
                prevSpace = false
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Incremental sentence segmenter turning streaming LLM `fullText` snapshots into low-latency spoken clauses
/// while skipping fenced code blocks and capping excessively long replies.
public struct AssistantSpeechSegmenter: Sendable, Equatable {
    public let softSplitMinLength: Int
    public let maxSpokenCharactersPerTurn: Int

    public private(set) var activeSeq: Int?
    private var processedChars: Int = 0
    private var insideCodeFence: Bool = false
    private var fenceTickRun: Int = 0
    private var skippingFenceLanguageLine: Bool = false
    private var pendingBuffer: String = ""
    private var totalSpokenChars: Int = 0
    private var didEmitTruncationCue: Bool = false

    public static let truncationCue = "其余内容请看屏幕。"

    public init(
        softSplitMinLength: Int = 18,
        maxSpokenCharactersPerTurn: Int = 90
    ) {
        self.softSplitMinLength = softSplitMinLength
        self.maxSpokenCharactersPerTurn = maxSpokenCharactersPerTurn
    }

    public mutating func reset() {
        activeSeq = nil
        processedChars = 0
        insideCodeFence = false
        fenceTickRun = 0
        skippingFenceLanguageLine = false
        pendingBuffer = ""
        totalSpokenChars = 0
        didEmitTruncationCue = false
    }

    /// Consumes the latest accumulated text for reply `seq` and returns any newly ready spoken sentences.
    public mutating func ingest(seq: Int, fullText: String, isFinal: Bool) -> [String] {
        if activeSeq != seq || fullText.count < processedChars {
            reset()
            activeSeq = seq
        }
        guard totalSpokenChars < maxSpokenCharactersPerTurn else {
            let unreadSlice = processedChars < fullText.count ? String(Array(fullText)[processedChars...]) : ""
            processedChars = fullText.count
            pendingBuffer = ""
            if !didEmitTruncationCue, Self.containsSpeakableWord(AssistantSubtitleFormatter.cleanForSpeech(unreadSlice)) {
                didEmitTruncationCue = true
                return [Self.truncationCue]
            }
            return []
        }

        let chars = Array(fullText)
        var emitted: [String] = []

        while processedChars < chars.count {
            let ch = chars[processedChars]
            processedChars += 1

            if ch == "`" {
                fenceTickRun += 1
                if fenceTickRun == 3 {
                    fenceTickRun = 0
                    insideCodeFence.toggle()
                    skippingFenceLanguageLine = insideCodeFence
                    continue
                }
                continue
            } else if fenceTickRun > 0 {
                // Fewer than 3 backticks (inline code): ignore the backtick characters themselves.
                fenceTickRun = 0
            }

            if insideCodeFence {
                if skippingFenceLanguageLine && ch == "\n" {
                    skippingFenceLanguageLine = false
                }
                continue
            }

            pendingBuffer.append(ch)

            let isHardBoundary = Self.isStrongSentenceEnd(ch, nextChar: processedChars < chars.count ? chars[processedChars] : nil)
            let isSoftBoundary = pendingBuffer.count >= softSplitMinLength
                && Self.isSoftClauseEnd(ch)
                && !Self.hasUnclosedMarkdownLink(pendingBuffer)

            if isHardBoundary || isSoftBoundary {
                let flushed = flushPendingIfSpeakable()
                if let text = flushed.text {
                    emitted.append(text)
                }
                if totalSpokenChars >= maxSpokenCharactersPerTurn {
                    let unreadHasSpeakable = flushed.wasTruncated || (
                        processedChars < chars.count
                            && Self.containsSpeakableWord(AssistantSubtitleFormatter.cleanForSpeech(String(chars[processedChars...])))
                    )
                    processedChars = chars.count
                    pendingBuffer = ""
                    if unreadHasSpeakable && !didEmitTruncationCue {
                        didEmitTruncationCue = true
                        emitted.append(Self.truncationCue)
                    }
                    return emitted
                }
            }
        }

        if isFinal {
            fenceTickRun = 0
            let flushed = flushPendingIfSpeakable()
            if let text = flushed.text {
                emitted.append(text)
            }
            if flushed.wasTruncated && !didEmitTruncationCue {
                didEmitTruncationCue = true
                emitted.append(Self.truncationCue)
            }
        }

        return emitted
    }

    private mutating func flushPendingIfSpeakable() -> (text: String?, wasTruncated: Bool) {
        let raw = pendingBuffer
        pendingBuffer = ""
        let cleaned = AssistantSubtitleFormatter.cleanForSpeech(raw)
        guard Self.containsSpeakableWord(cleaned) else { return (nil, false) }
        let remaining = maxSpokenCharactersPerTurn - totalSpokenChars
        guard remaining > 0 else { return (nil, true) }
        let wasTruncated = cleaned.count > remaining
        let clipped = wasTruncated ? String(cleaned.prefix(remaining)) : cleaned
        totalSpokenChars += clipped.count
        return (clipped, wasTruncated)
    }

    private static func isStrongSentenceEnd(_ ch: Character, nextChar: Character?) -> Bool {
        switch ch {
        case "。", "！", "？", "；", "\n":
            return true
        case ".", "!", "?", ";":
            if let nextChar {
                return nextChar.isWhitespace
            }
            return false
        default:
            return false
        }
    }

    private static func isSoftClauseEnd(_ ch: Character) -> Bool {
        switch ch {
        case "，", "、", "：":
            return true
        default:
            return false
        }
    }

    private static func hasUnclosedMarkdownLink(_ buffer: String) -> Bool {
        guard let openBracket = buffer.lastIndex(of: "[") else { return false }
        let tail = buffer[openBracket...]
        if let mid = tail.range(of: "](") {
            return !tail[mid.upperBound...].contains(")")
        }
        return !tail.contains("]")
    }

    private static func containsSpeakableWord(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) { return true }
            if (0x4E00...0x9FFF).contains(scalar.value) { return true }
        }
        return false
    }
}

/// Filters out microphone transcripts that merely echo what VoiceDesk's own local TTS speaker just said,
/// while extracting genuine user barge-in words if the user speaks over ongoing TTS playback.
public enum AssistantEchoFilter {
    private static let shortUserAcknowledgments: Set<String> = [
        "好", "好的", "对", "嗯", "是", "是的", "行", "可以", "继续",
        "不对", "不是", "不用", "没问题", "可以的", "ok", "yes", "no", "sure"
    ]

    public static func isLikelySelfEcho(recognized: String, recentSpokenText: String) -> Bool {
        extractUserSpeech(recognized: recognized, recentSpokenText: recentSpokenText) == nil
            && !normalize(recognized).isEmpty
    }

    /// Returns `nil` if `recognized` is purely echoed TTS playback; otherwise returns the user's non-echo speech.
    /// - Parameters:
    ///   - isPostSpeechTail: true when TTS already finished and we are in the post-playback echo tail;
    ///     protects short user acknowledgments ("好的", "对", "继续") from false suppression.
    ///   - isSpeakerActivelyPlaying: true when built-in speakers are actively playing TTS right now;
    ///     blocks tiny 1–3 char misheard homophone partials (e.g. "到我" for "好，我") from self-cancelling the assistant,
    ///     while still letting explicit stop commands ("停"/"停止"/"别动") pass immediately.
    public static func extractUserSpeech(
        recognized: String,
        recentSpokenText: String,
        isPostSpeechTail: Bool = false,
        isSpeakerActivelyPlaying: Bool = false,
        isHardwareAECActive: Bool = false
    ) -> String? {
        let trimmed = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let recNorm = normalize(trimmed)
        let spokenNorm = normalize(recentSpokenText)
        guard !recNorm.isEmpty else { return nil }
        guard !spokenNorm.isEmpty else { return trimmed }

        // Never suppress an explicit standalone stop command ("停" / "停止" / "别动") unless TTS literally only spoke that exact token.
        if LocalStopPhraseMatcher.isStopCommand(trimmed), spokenNorm != recNorm {
            return trimmed
        }

        // When macOS hardware Voice Processing AEC (`AUVoiceIO`) is active on the unified audio graph,
        // speaker echo is cancelled at the DSP layer; only filter exact verbatim substring leaks in the recent tail
        // and NEVER drop short (< 4 char) user barge-in words or apply char-set heuristics!
        if isHardwareAECActive {
            let recentTail = spokenNorm.count > 48 ? String(spokenNorm.suffix(48)) : spokenNorm
            if recNorm.count >= 4 && recentTail.contains(recNorm) {
                return nil
            }
            return trimmed
        }

        // Fallback software-only path (non-VPIO virtual audio devices on built-in speakers):
        // ignore 1–3 char non-stop partials while speakers are actively playing so homophone bleed
        // (e.g. "到我" for "好，我") never triggers a false self-barge-in.
        if isSpeakerActivelyPlaying && recNorm.count < 4 {
            return nil
        }

        // After TTS finishes playing, preserve short user acknowledgments unless the assistant literally spoke only that token.
        if isPostSpeechTail, shortUserAcknowledgments.contains(recNorm), spokenNorm != recNorm {
            return trimmed
        }

        // Only compare against the most recent spoken window (<= 96 chars) so long earlier replies
        // never create a massive vocabulary set that swallows genuine user barge-in speech.
        let recentWindow = spokenNorm.count > 96 ? String(spokenNorm.suffix(96)) : spokenNorm

        if recentWindow.contains(recNorm) {
            return nil
        }

        if recNorm.count >= 4 {
            let recBigrams = bigrams(of: recNorm)
            let spokenBigrams = Set(bigrams(of: recentWindow))
            if !recBigrams.isEmpty, !spokenBigrams.isEmpty {
                let matched = recBigrams.filter { spokenBigrams.contains($0) }.count
                let ratio = Double(matched) / Double(recBigrams.count)
                let threshold = isSpeakerActivelyPlaying ? 0.62 : 0.68
                if ratio >= threshold {
                    return nil
                }
            }
        }

        // If the buffer starts with echoed TTS words followed by the user's barge-in words, strip the echoed prefix.
        let stripped = stripLeadingEchoPrefix(from: trimmed, spokenNorm: recentWindow)
        let strippedNorm = normalize(stripped)
        if strippedNorm.isEmpty || recentWindow.contains(strippedNorm) {
            return nil
        }
        return stripped
    }

    private static func stripLeadingEchoPrefix(from recognized: String, spokenNorm: String) -> String {
        let chars = Array(recognized)
        var bestCutCharIndex = 0
        var prefixNorm = ""
        for i in 0..<chars.count {
            let chNorm = normalize(String(chars[i]))
            if chNorm.isEmpty { continue }
            prefixNorm += chNorm
            if prefixNorm.count >= 3 && spokenNorm.contains(prefixNorm) {
                bestCutCharIndex = i + 1
            } else if bestCutCharIndex > 0 {
                break
            }
        }
        guard bestCutCharIndex > 0, bestCutCharIndex < chars.count else {
            return recognized
        }
        let remainder = String(chars[bestCutCharIndex...])
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return remainder.isEmpty ? recognized : remainder
    }

    static func normalize(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || (0x4E00...0x9FFF).contains(scalar.value) {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func bigrams(of text: String) -> [String] {
        let chars = Array(text)
        guard chars.count >= 2 else { return [] }
        var out: [String] = []
        out.reserveCapacity(chars.count - 1)
        for i in 0..<(chars.count - 1) {
            out.append(String([chars[i], chars[i + 1]]))
        }
        return out
    }
}
