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
}
