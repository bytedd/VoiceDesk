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

    public init(
        softSplitMinLength: Int = 18,
        maxSpokenCharactersPerTurn: Int = 420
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
    }

    /// Consumes the latest accumulated text for reply `seq` and returns any newly ready spoken sentences.
    public mutating func ingest(seq: Int, fullText: String, isFinal: Bool) -> [String] {
        if activeSeq != seq || fullText.count < processedChars {
            reset()
            activeSeq = seq
        }
        guard totalSpokenChars < maxSpokenCharactersPerTurn else {
            processedChars = fullText.count
            pendingBuffer = ""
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
                if let cleaned = flushPendingIfSpeakable() {
                    emitted.append(cleaned)
                    if totalSpokenChars >= maxSpokenCharactersPerTurn {
                        processedChars = chars.count
                        pendingBuffer = ""
                        return emitted
                    }
                }
            }
        }

        if isFinal {
            fenceTickRun = 0
            if let cleaned = flushPendingIfSpeakable() {
                emitted.append(cleaned)
            }
        }

        return emitted
    }

    private mutating func flushPendingIfSpeakable() -> String? {
        let raw = pendingBuffer
        pendingBuffer = ""
        let cleaned = AssistantSubtitleFormatter.cleanForSpeech(raw)
        guard Self.containsSpeakableWord(cleaned) else { return nil }
        let remaining = maxSpokenCharactersPerTurn - totalSpokenChars
        guard remaining > 0 else { return nil }
        let clipped = cleaned.count <= remaining ? cleaned : String(cleaned.prefix(remaining))
        totalSpokenChars += clipped.count
        return clipped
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

/// Filters out microphone transcripts that merely echo what VoiceDesk's own local TTS speaker just said.
public enum AssistantEchoFilter {
    public static func isLikelySelfEcho(recognized: String, recentSpokenText: String) -> Bool {
        let recNorm = normalize(recognized)
        let spokenNorm = normalize(recentSpokenText)
        guard !recNorm.isEmpty, !spokenNorm.isEmpty else { return false }

        // Never suppress an explicit standalone stop command ("停" / "停止" / "别动") unless the TTS literally only spoke that exact token.
        if LocalStopPhraseMatcher.isStopCommand(recognized), spokenNorm != recNorm {
            return false
        }

        if spokenNorm.contains(recNorm) {
            return true
        }
        guard recNorm.count >= 4 else { return false }

        // Check character bigram overlap against recent TTS output to handle slight ASR homophone drift on speaker bleed.
        let recBigrams = bigrams(of: recNorm)
        let spokenBigrams = bigrams(of: spokenNorm)
        guard !recBigrams.isEmpty, !spokenBigrams.isEmpty else { return false }
        let matched = recBigrams.filter { spokenBigrams.contains($0) }.count
        let ratio = Double(matched) / Double(recBigrams.count)
        return ratio >= 0.72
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
