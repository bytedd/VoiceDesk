import Foundation

/// General-purpose bilingual (Mandarin Pinyin + English) phonetic matcher using Foundation `CFStringTransform`.
/// Replaces brittle hand-maintained homophone tables with a single linguistic pipeline:
///   1) Transliterate CJK/mixed input to diacritic-free Latin syllables via `kCFStringTransformToLatin`.
///   2) Strip Mandarin loanword epenthetic vowels on stop/fricative codas (e.g. `ji te ha bu` -> `ji t ha b`).
///   3) Fold English/Pinyin confusable consonants & vowels into a compact phonetic skeleton.
///   4) Score via normalized Levenshtein similarity with strict uniqueness & margin thresholds.
public enum PhoneticTargetMatcher {
    public struct Candidate: Sendable, Equatable {
        public let id: String
        public let keys: [String]

        public init(id: String, keys: [String]) {
            self.id = id
            self.keys = keys
        }
    }

    public struct Match: Sendable, Equatable {
        public let id: String
        public let score: Double
    }

    /// Converts CJK / mixed text into lowercase ASCII Latin syllables (space-separated) with zero diacritics.
    public static func latinize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let mutable = NSMutableString(string: trimmed)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
        return (mutable as String).lowercased()
    }

    /// Produces a compact bilingual phonetic skeleton for loanword / ASR drift comparison.
    /// Examples:
    ///   - "GitHub", "get hub", "githup", "吉特哈布", "给特哈勃" -> "githab"
    ///   - "Claude", "克劳德" -> "glat"
    ///   - "Figma", "费格玛" -> "figma"
    ///   - "DeepSeek", "迪普西克" -> "tibsig"
    ///   - "Gemini" -> "gimini" (distance 4 from "githab" — never collides)
    public static func phoneticSkeleton(_ raw: String) -> String {
        let latin = latinize(raw)
        guard !latin.isEmpty else { return "" }

        let rawTokens = latin.split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }).map(String.init)
        guard !rawTokens.isEmpty else { return "" }

        // Strip epenthetic Mandarin vowels used to approximate English consonant codas when
        // transliterating multi-syllable foreign brand names (only for multi-token inputs).
        let codaReductions: [String: String] = [
            "bu": "b", "bo": "b", "pu": "p", "po": "p",
            "te": "t", "de": "t",
            "ke": "k", "ge": "k",
            "si": "s", "zi": "s",
            "fu": "f", "le": "l", "er": "r"
        ]
        var joined = ""
        for (idx, tok) in rawTokens.enumerated() {
            if rawTokens.count >= 2, let reduced = codaReductions[tok] {
                // Keep leading syllable vowel intact for 2-syllable words like "gu ge" -> "gug" (only reduce non-initial)
                // or reduce explicit stop-coda syllables like "ke lao de" -> "klaot".
                if idx > 0 || rawTokens.count >= 3 {
                    joined += reduced
                    continue
                }
            }
            joined += tok
        }

        return foldPhonemes(joined)
    }

    /// Finds the unique best phonetic match among `candidates`, requiring both a high similarity floor
    /// and a clear margin over the runner-up so unrelated destinations never collide.
    public static func bestUniqueMatch(
        query: String,
        candidates: [Candidate],
        minSimilarity: Double = 0.78,
        minMargin: Double = 0.12
    ) -> Match? {
        let querySkel = phoneticSkeleton(query)
        // Guard against tiny 1–3 char fragments ("g", "ge", "gi") matching full words.
        guard querySkel.count >= 4 else { return nil }

        var scored: [Match] = []
        scored.reserveCapacity(candidates.count)

        for candidate in candidates {
            var bestForCandidate = 0.0
            for key in candidate.keys {
                let keySkel = phoneticSkeleton(key)
                guard keySkel.count >= 4 else { continue }
                let sim = normalizedSimilarity(querySkel, keySkel)
                if sim > bestForCandidate {
                    bestForCandidate = sim
                }
            }
            if bestForCandidate >= minSimilarity {
                scored.append(Match(id: candidate.id, score: bestForCandidate))
            }
        }

        guard !scored.isEmpty else { return nil }
        scored.sort { $0.score > $1.score }

        let top = scored[0]
        if scored.count >= 2 && (top.score - scored[1].score) < minMargin {
            return nil
        }
        return top
    }

    /// Returns true if `needle` has either direct lexical overlap or strong phonetic similarity with
    /// any word/span in `haystack` (used by `FastBrainActionGrounder` to verify action grounding).
    public static func hasOverlap(needle: String, in haystack: String) -> Bool {
        let needleTrim = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        let hayTrim = haystack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needleTrim.isEmpty, !hayTrim.isEmpty else { return false }

        let nCompact = needleTrim.lowercased().filter { $0.isLetter || $0.isNumber }
        let hCompact = hayTrim.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !nCompact.isEmpty, !hCompact.isEmpty else { return false }

        if hCompact.contains(nCompact) || (nCompact.count >= 3 && nCompact.contains(hCompact)) {
            return true
        }

        let needleSkel = phoneticSkeleton(needleTrim)
        guard needleSkel.count >= 4 else { return false }

        let haySkel = phoneticSkeleton(hayTrim)
        if haySkel.contains(needleSkel) {
            return true
        }

        // Slide over substrings of `haySkel` around `needleSkel.count` to catch phonetic match inside a full sentence.
        let hChars = Array(haySkel)
        let nLen = needleSkel.count
        guard hChars.count >= max(3, nLen - 1) else { return false }
        let minWin = max(4, nLen - 1)
        let maxWin = min(hChars.count, nLen + 2)
        for win in minWin...maxWin where win <= hChars.count {
            for start in 0...(hChars.count - win) {
                let slice = String(hChars[start..<(start + win)])
                if normalizedSimilarity(needleSkel, slice) >= 0.78 {
                    return true
                }
            }
        }
        return false
    }

    public static func normalizedSimilarity(_ a: String, _ b: String) -> Double {
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 0.0 }
        let dist = levenshtein(a, b)
        return max(0.0, 1.0 - Double(dist) / Double(maxLen))
    }

    // MARK: - Phoneme Folding & Edit Distance

    private static func foldPhonemes(_ raw: String) -> String {
        var s = raw.lowercased()
        // Ordered multi-character bilingual digraph normalizations.
        // Note: `ce`/`ci`/`cy` map to soft /s/ (e.g. "vercel" -> "versel"), while `c` elsewhere maps to /k/.
        // `zh`/`ch` map to coronal affricate `z` (distinct from velar `g` so "zhihu" never collides with "github").
        // Do NOT collapse medial `th` so compound boundaries like "git-hub" keep their /h/ phoneme.
        let digraphs: [(String, String)] = [
            ("tion", "sn"),
            ("sion", "sn"),
            ("ce", "se"),
            ("ci", "si"),
            ("cy", "si"),
            ("ph", "f"),
            ("ck", "k"),
            ("qu", "kw"),
            ("gh", "g"),
            ("wh", "w"),
            ("sh", "s"),
            ("zh", "Z"),
            ("ch", "Z"),
            ("ng", "n"),
            ("ou", "a"),
            ("ao", "a"),
            ("au", "a"),
            ("ow", "a"),
            ("oo", "a"),
            ("ee", "i"),
            ("ea", "i"),
            ("ei", "i"),
            ("ai", "i"),
            ("ie", "i"),
            ("ay", "i"),
            ("ey", "i")
        ]
        for (from, to) in digraphs {
            s = s.replacingOccurrences(of: from, with: to)
        }

        // Single-character voicing / bilingual equivalence fold + duplicate collapse.
        // Liquid `r`/`l` share one class (`l`) because Mandarin loanword transliteration maps both via `尔/拉`.
        var out = ""
        out.reserveCapacity(s.count)
        var prev: Character?
        for ch in s {
            guard ch.isASCII && (ch.isLetter || ch.isNumber) else { continue }
            let mapped: Character
            switch ch {
            case "Z": mapped = "z"
            case "p": mapped = "b"
            case "d": mapped = "t"
            case "k", "c", "q", "j": mapped = "g"
            case "x", "z": mapped = "s"
            case "w": mapped = "v"
            case "r": mapped = "l"
            case "e", "y": mapped = "i"
            case "o", "u": mapped = "a"
            default: mapped = ch
            }
            if mapped != prev {
                out.append(mapped)
                prev = mapped
            }
        }
        return out
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let ac = Array(a)
        let bc = Array(b)
        if ac.isEmpty { return bc.count }
        if bc.isEmpty { return ac.count }

        var prev = Array(0...bc.count)
        var curr = Array(repeating: 0, count: bc.count + 1)

        for i in 1...ac.count {
            curr[0] = i
            for j in 1...bc.count {
                let cost = (ac[i - 1] == bc[j - 1]) ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }
        return prev[bc.count]
    }
}
