import Foundation

/// Turns the words around a press into a snip: which stretch to keep, and what it says.
public enum SnipCut {
    /// Breathing room so a snip does not start or stop on a hard word edge.
    static let padBefore = 0.20
    static let padAfter = 0.35
    /// The longest stretch one snip keeps a transcript of.
    public static let maxWindow = 1200.0

    public struct Failure: Error, LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }

        public init(message: String) {
            self.message = message
        }
    }

    static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    /// Words timed from the start of a cut-out stretch of audio, moved onto the file's timeline.
    public static func place(_ words: [TranscriptWord], at start: Double) -> [TranscriptWord] {
        func at(_ t: Double) -> Double { round3(start + max(0, t)) }
        return
            words
            .map { TranscriptWord(w: $0.w.trimmingCharacters(in: .whitespacesAndNewlines), s: at($0.s), e: at(max($0.s, $0.e))) }
            .filter { !$0.w.isEmpty }
            .sorted { $0.s < $1.s }
    }

    /// Recognizers now and then stutter at a pause, giving the closing word of a sentence twice
    /// with the second copy squeezed into a sliver of time. Drop those copies; real repetition
    /// ("no, no") lasts longer.
    public static func dropStutters(_ words: [TranscriptWord]) -> [TranscriptWord] {
        var out: [TranscriptWord] = []
        for word in words {
            if let prev = out.last, word.e - word.s <= 0.15, word.s - prev.e <= 0.05, word.w == prev.w, Transcript.endsSentence(word.w) {
                continue
            }
            out.append(word)
        }
        return out
    }

    /// Sentence-aligned edges and the quote between them, or the raw stretch before the press
    /// when no speech was found. `duration` is the length of the audio file, 0 when unknown.
    public static func edges(words: [TranscriptWord], press: Double, capture: Double, duration: Double) -> Transcript.Quote {
        let limit = duration > 0 ? duration : Double.greatestFiniteMagnitude
        if let quote = Transcript.select(words, press: press, capture: capture) {
            return Transcript.Quote(
                startS: round3(max(0, quote.startS - padBefore)), endS: round3(min(limit, quote.endS + padAfter)), text: quote.text)
        }
        return Transcript.Quote(startS: round3(max(0, press - capture)), endS: round3(min(max(press, 0.2), limit)), text: "")
    }

    /// A finished snip: the transcript window around the press, and the snip cut from it.
    /// `heard` is timed from the start of the planned window.
    public static func finish(
        _ row: SnipSummary, plan: SnipWindowPlan, heard: [TranscriptWord], duration: Double, at date: Date = Date()
    ) -> SnipDetail {
        let words = dropStutters(place(heard, at: plan.startS))
        let cut = edges(words: words, press: plan.offsetS, capture: plan.captureS, duration: duration)
        var snip = SnipDetail(row: row)
        snip.status = "ready"
        snip.error = nil
        snip.window = SnipDetail.Window(startS: plan.startS, endS: plan.endS, words: words)
        snip.file = SnipDetail.File(durationS: duration, offsetS: plan.offsetS)
        snip.startS = cut.startS
        snip.endS = cut.endS
        snip.text = cut.text
        snip.textEdited = nil
        snip.updatedAt = SnipRequest.timestamp(date)
        return snip
    }

    /// The stretch to transcribe when a window is widened by `before` and `after` seconds.
    public static func widen(_ window: SnipDetail.Window, before: Double, after: Double, duration: Double) throws -> (startS: Double, endS: Double) {
        let limit = duration > 0 ? duration : Double.greatestFiniteMagnitude
        let start = round3(max(0, window.startS - max(0, before)))
        let end = round3(min(limit, window.endS + max(0, after)))
        guard start < window.startS - 0.5 || end > window.endS + 0.5 else {
            throw Failure(message: "The transcript already reaches the edge of the audio in that direction.")
        }
        guard end - start <= maxWindow else {
            throw Failure(message: "A transcript may cover at most 20 minutes.")
        }
        return (start, end)
    }

    /// The snip with a wider transcript in place of its old one. `heard` is timed from `startS`.
    /// The edges stay where the listener put them; only the text is rebuilt.
    public static func widened(
        _ snip: SnipDetail, startS: Double, endS: Double, heard: [TranscriptWord], at date: Date = Date()
    ) -> SnipDetail {
        let words = dropStutters(place(heard, at: startS))
        var out = snip
        out.window = SnipDetail.Window(startS: startS, endS: endS, words: words)
        if let start = out.startS, let end = out.endS {
            out.text = Transcript.text(words, from: start, to: end)
        }
        out.textEdited = nil
        out.updatedAt = SnipRequest.timestamp(date)
        return out
    }

    /// Where a snip sits inside the audio kept for its window: seconds from the start of that audio.
    public static func clipRange(_ snip: SnipDetail) -> (start: Double, end: Double)? {
        guard let window = snip.window, let start = snip.startS, let end = snip.endS else { return nil }
        let length = window.endS - window.startS
        let from = min(max(0, start - window.startS), length)
        let to = min(max(0, end - window.startS), length)
        return to - from >= 0.1 ? (from, to) : nil
    }
}
