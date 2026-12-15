import Foundation

/// A run of words ending at punctuation or a long pause. Mirrors the server's sentence splitting
/// closely enough for the review screen; the server stays the authority for the final cut.
public struct TranscriptSentence: Equatable, Identifiable, Sendable {
    public let index: Int
    public let start: Double
    public let end: Double
    public let text: String

    public var id: Int { index }
}

public enum Transcript {
    static let gapBreak = 1.5
    static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "vs", "etc", "jr", "sr", "prof", "gen", "col", "lt", "sgt", "mt", "ft", "inc", "ltd", "co",
    ]

    static func endsSentence(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201d}\u{2019})]"))
        guard let last = trimmed.last else { return false }
        if last == "!" || last == "?" || last == "\u{2026}" { return true }
        guard last == "." else { return false }
        let stem = String(trimmed.dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: ".\"'\u{201c}\u{2018}(["))
        if stem.isEmpty { return true }
        if stem.count == 1, let c = stem.first, c.isLetter, c.isUppercase, c != "I" { return false }
        return !abbreviations.contains(stem.lowercased())
    }

    public static func sentences(_ words: [TranscriptWord]) -> [TranscriptSentence] {
        var out: [TranscriptSentence] = []
        var current: [TranscriptWord] = []
        for (i, word) in words.enumerated() {
            current.append(word)
            let gapAfter = i + 1 < words.count && words[i + 1].s - word.e >= gapBreak
            if endsSentence(word.w) || gapAfter || i + 1 == words.count {
                out.append(
                    TranscriptSentence(
                        index: out.count, start: current[0].s, end: word.e,
                        text: current.map { $0.w.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")))
                current = []
            }
        }
        return out
    }

    /// How far a boundary may move away from the raw target to reach a sentence edge.
    static let maxStretch = 20.0

    /// Boundaries and text of a snip, before the server has cut it.
    public struct Quote: Equatable, Sendable {
        public let startS: Double
        public let endS: Double
        public let text: String
    }

    /// Pick boundaries for a snip: a port of the server's `snap::select`, so the phone can show
    /// the quote it transcribed before the server has seen it. The server stays the authority.
    ///
    /// The start snaps back to the beginning of the sentence in progress at `press - capture`; the
    /// end runs forward to finish the sentence in progress at `press`.
    public static func select(_ words: [TranscriptWord], press: Double, capture: Double) -> Quote? {
        guard !words.isEmpty else { return nil }
        struct Span {
            let start: Double
            let end: Double
            let first: Int
            let last: Int
            /// False when the sentence only ended because the transcript ran out.
            let terminated: Bool
        }
        var spans: [Span] = []
        var first = 0
        for (i, word) in words.enumerated() {
            let gapAfter = i + 1 < words.count && words[i + 1].s - word.e >= gapBreak
            let punct = endsSentence(word.w)
            if punct || gapAfter || i + 1 == words.count {
                spans.append(Span(start: words[first].s, end: word.e, first: first, last: i, terminated: punct || gapAfter))
                first = i + 1
            }
        }
        let target = press - capture

        // Start: the first sentence still running at (or beginning after) the target.
        guard let startSpan = spans.first(where: { $0.end > target }), startSpan.start < press else { return nil }
        let start: Double
        if startSpan.start >= target - maxStretch {
            start = startSpan.start
        } else {
            // Run-on stretch with no sentence edge nearby: start at the first word past the target.
            start = words[startSpan.first...startSpan.last].first { $0.s >= target }?.s ?? startSpan.start
        }

        // End: finish the sentence being spoken at the press, if it finishes soon enough.
        guard let index = spans.lastIndex(where: { $0.start <= press }) else { return nil }
        let pressSpan = spans[index]
        let finishesSoon = pressSpan.terminated && pressSpan.end - press <= maxStretch
        let end: Double
        if pressSpan.end <= press || finishesSoon {
            end = pressSpan.end
        } else if index > 0, spans[index - 1].end > start {
            end = spans[index - 1].end
        } else {
            end = words.last { $0.e <= press && $0.e > start }?.e ?? press
        }

        guard end > start else { return nil }
        let quote = text(words, from: start, to: end)
        guard !quote.isEmpty else { return nil }
        return Quote(startS: start, endS: end, text: quote)
    }

    /// Text of the words whose midpoint lies inside the range: the same rule the server applies.
    public static func text(_ words: [TranscriptWord], from start: Double, to end: Double) -> String {
        words.filter {
            let mid = ($0.s + $0.e) / 2
            return mid >= start - 0.05 && mid <= end + 0.05
        }
        .map { $0.w.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    }

    /// Indices of the sentences a clip range covers.
    public static func selection(_ sentences: [TranscriptSentence], start: Double, end: Double) -> ClosedRange<Int>? {
        let inside = sentences.filter {
            let mid = ($0.start + $0.end) / 2
            return mid >= start && mid <= end
        }
        guard let first = inside.first, let last = inside.last else { return nil }
        return first.index...last.index
    }

    /// What a tap on a sentence does to the selection: a tap outside grows the selection to reach
    /// it, a tap on the first or last selected sentence trims that one off.
    public static func toggle(_ index: Int, in selection: ClosedRange<Int>?) -> ClosedRange<Int> {
        guard let sel = selection else { return index...index }
        if index < sel.lowerBound { return index...sel.upperBound }
        if index > sel.upperBound { return sel.lowerBound...index }
        if sel.count > 1 {
            if index == sel.lowerBound { return (index + 1)...sel.upperBound }
            if index == sel.upperBound { return sel.lowerBound...(index - 1) }
        }
        return sel
    }

    /// A word without case or punctuation, for comparing what was typed with what was heard.
    static func norm(_ token: String) -> String {
        String(token.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
    }

    /// Replace the words inside `[start, end]` with the words of `text`. A port of the server's
    /// `snap::rewrite`, so a correction typed with no server reads the same once it has synced.
    ///
    /// Words the edit kept hold on to their times. New or changed words are spread evenly across
    /// the gap between their unchanged neighbours.
    public static func rewrite(_ words: [TranscriptWord], from start: Double, to end: Double, text: String) -> [TranscriptWord] {
        func inside(_ w: TranscriptWord) -> Bool {
            let mid = (w.s + w.e) / 2
            return mid >= start - 0.05 && mid <= end + 0.05
        }
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var out = words
        guard let first = words.firstIndex(where: inside), let last = words.lastIndex(where: inside) else {
            // Nothing was transcribed here: lay the typed words evenly over the range.
            let step = max(end - start, 0) / Double(max(tokens.count, 1))
            let at = words.firstIndex { $0.s >= end } ?? words.count
            let fresh = tokens.enumerated().map { i, t in
                TranscriptWord(w: t, s: start + step * Double(i), e: start + step * Double(i + 1))
            }
            out.insert(contentsOf: fresh, at: at)
            return out
        }
        let old = Array(words[first...last])

        // Longest common subsequence of the old and new words.
        let a = old.map { norm($0.w) }
        let b = tokens.map(norm)
        let (n, m) = (a.count, b.count)
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = !a[i].isEmpty && a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var times = [(s: Double, e: Double)?](repeating: nil, count: m)
        var (i, j) = (0, 0)
        while i < n && j < m {
            if !a[i].isEmpty && a[i] == b[j] {
                times[j] = (old[i].s, old[i].e)
                i += 1
                j += 1
            } else if lcs[i + 1][j] >= lcs[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }

        // Fill each run of unmatched words between the nearest anchors, or the edges of the old span.
        let (spanStart, spanEnd) = (old[0].s, old[old.count - 1].e)
        var k = 0
        while k < m {
            if times[k] != nil {
                k += 1
                continue
            }
            let runEnd = (k..<m).first { times[$0] != nil } ?? m
            let left = k == 0 ? spanStart : (times[k - 1]?.e ?? spanStart)
            let right = max(runEnd == m ? spanEnd : (times[runEnd]?.s ?? spanEnd), left)
            let step = (right - left) / Double(runEnd - k)
            for x in k..<runEnd {
                times[x] = (left + step * Double(x - k), left + step * Double(x - k + 1))
            }
            k = runEnd
        }

        let fresh = zip(tokens, times).map { token, time in
            let t = time ?? (spanStart, spanEnd)
            return TranscriptWord(w: token, s: (t.s * 1000).rounded() / 1000, e: (t.e * 1000).rounded() / 1000)
        }
        out.replaceSubrange(first...last, with: fresh)
        return out
    }
}
