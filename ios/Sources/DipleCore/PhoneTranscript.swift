import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The stretch of one audio file the phone transcribes for a snip. Follows the server's defaults:
/// the capture span, 30 seconds more before it, and 15 seconds after the press.
public struct SnipWindowPlan: Equatable, Sendable {
    /// Seconds before the press a snip covers when the user left "Reach back" on the server default.
    public static let defaultCapture = 45.0
    static let lookbackExtra = 30.0
    static let lookahead = 15.0

    /// Position of the file in the item's track list.
    public let trackIndex: Int
    /// The press, on the file's timeline.
    public let offsetS: Double
    public let captureS: Double
    public let startS: Double
    public let endS: Double

    /// nil when the item has no tracks or there is nothing around the press to transcribe.
    public init?(position: Double, tracks: [ABSTrack], capture: Double?) {
        guard let at = TrackMath.locate(position, in: tracks) else { return nil }
        let duration = tracks[at.index].duration
        let capture = capture ?? Self.defaultCapture
        let start = max(0, at.offset - capture - Self.lookbackExtra)
        var end = at.offset + Self.lookahead
        if duration > 0 { end = min(end, duration) }
        guard end - start >= 0.2 else { return nil }
        trackIndex = at.index
        offsetS = at.offset
        captureS = capture
        startS = (start * 1000).rounded() / 1000
        endS = (end * 1000).rounded() / 1000
    }

    /// Words timed from the start of the cut-out audio, moved onto the file's timeline.
    public func window(words: [TranscriptWord], language: String?) -> SnipRequest.Window {
        func place(_ t: Double) -> Double { ((startS + max(0, t)) * 1000).rounded() / 1000 }
        let placed =
            words
            .map { TranscriptWord(w: $0.w.trimmingCharacters(in: .whitespacesAndNewlines), s: place($0.s), e: place(max($0.s, $0.e))) }
            .filter { !$0.w.isEmpty }
            .sorted { $0.s < $1.s }
        return SnipRequest.Window(startS: startS, endS: endS, language: language, words: placed)
    }
}

/// Builds words from the pieces a recognizer hands over. A piece may be a word with its leading
/// space, several words, or a fragment (a punctuation mark, the tail of a word) that belongs to the
/// word before it. Whitespace decides: a piece that follows the last one with no space between
/// them continues that word.
public struct TranscriptAssembler: Sendable {
    public private(set) var words: [TranscriptWord] = []
    private var open = false

    public init() {}

    /// The next piece must start a new word, whatever its spacing. Call between results.
    public mutating func breakWord() {
        open = false
    }

    /// Add a piece. Without times it takes the end of the last word as its place.
    public mutating func add(_ piece: String, start: Double?, end: Double?) {
        let tokens = piece.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            if !piece.isEmpty { open = false }
            return
        }
        let s = start ?? words.last?.e ?? 0
        let e = max(end ?? s, s)
        var rest = tokens[...]
        let joins = open && !(piece.first?.isWhitespace ?? true)
        if joins, let last = words.last, let head = rest.first {
            words[words.count - 1] = TranscriptWord(w: last.w + head, s: last.s, e: max(last.e, tokens.count == 1 ? e : s))
            rest = rest.dropFirst()
        }
        let step = (e - s) / Double(max(rest.count, 1))
        for (i, token) in rest.enumerated() {
            words.append(TranscriptWord(w: token, s: s + step * Double(i), e: s + step * Double(i + 1)))
        }
        open = !(piece.last?.isWhitespace ?? true)
    }
}

/// Speech-to-text from any OpenAI-compatible server: `POST <base>/audio/transcriptions`.
public struct OpenAITranscriber: Sendable {
    let http: HTTP
    let model: String

    /// Where the audio goes for a typed address. A bare host and port gets `/v1/audio/transcriptions`;
    /// an address that already has a path (`https://api.openai.com/v1`) gets `/audio/transcriptions`.
    public static func endpoint(_ address: String) -> URL? {
        guard let base = normalizeServerURL(address) else { return nil }
        let suffix = "/audio/transcriptions"
        if base.path.hasSuffix(suffix) { return base }
        let path = base.path.isEmpty || base.path == "/" ? "/v1" + suffix : suffix
        return URL(string: base.absoluteString + path)
    }

    /// nil when the address is not usable.
    public init?(address: String, key: String, model: String, session: URLSession = .shared) {
        guard let url = Self.endpoint(address) else { return nil }
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.http = HTTP(base: url, token: key.trimmingCharacters(in: .whitespacesAndNewlines), session: session)
        self.model = name.isEmpty ? "whisper-1" : name
    }

    static func multipart(fields: [(String, String)], file: Data, fileName: String, mime: String, boundary: String) -> Data {
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(
            Data(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\nContent-Type: \(mime)\r\n\r\n"
                    .utf8))
        body.append(file)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// Transcribe one audio file. Word times count from the start of that file.
    public func transcribe(audio: Data, fileName: String, mime: String, language: String? = nil) async throws -> [TranscriptWord] {
        // Snapping to sentences needs a time for every word, which only this format carries.
        var fields = [("model", model), ("response_format", "verbose_json"), ("timestamp_granularities[]", "word")]
        if let language, !language.isEmpty { fields.append(("language", language)) }
        let boundary = "diple-\(UUID().uuidString)"
        var req = URLRequest(url: http.base)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        if !http.token.isEmpty {
            req.setValue("Bearer \(http.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.multipart(fields: fields, file: audio, fileName: fileName, mime: mime, boundary: boundary)
        let (data, _) = try await http.send(req)
        return try Self.parse(data, model: model)
    }

    // What providers actually send: any field may be missing or null.
    private struct RawWord: Decodable {
        let word: String?
        let start: Double?
        let end: Double?
    }

    private struct RawResult: Decodable {
        let text: String?
        let words: [RawWord]?
    }

    static func parse(_ data: Data, model: String) throws -> [TranscriptWord] {
        let raw: RawResult
        do {
            raw = try JSONDecoder().decode(RawResult.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
        // A word without both times cannot be placed, so it counts as not having been timed at all.
        var words: [TranscriptWord] = (raw.words ?? []).compactMap { w in
            guard let word = w.word?.trimmingCharacters(in: .whitespacesAndNewlines), !word.isEmpty, let s = w.start, let e = w.end, e >= s
            else { return nil }
            return TranscriptWord(w: word, s: s, e: e)
        }
        let text = (raw.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            if words.isEmpty {
                throw APIError.decoding("model \(model) returned text but no word timestamps; pick a model that supports them")
            }
            if !words.contains(where: { punctuated($0.w) }) && text.split(whereSeparator: \.isWhitespace).contains(where: { punctuated(String($0)) }) {
                words = restorePunctuation(words, text: text)
            }
        }
        return words
    }

    static func punctuated(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201d}\u{2019})]"))
        guard let last = trimmed.last else { return false }
        return ".!?,;:\u{2026}".contains(last)
    }

    /// Some models (OpenAI's whisper-1 among them) punctuate `text` but strip punctuation from the
    /// timed words, and sentence snapping reads it off the words. Walk both in step and give each
    /// word the spelling `text` has for it. Words that cannot be matched keep what they had.
    /// A port of the server's `stt::restore_punctuation`.
    static func restorePunctuation(_ timed: [TranscriptWord], text: String) -> [TranscriptWord] {
        let lookahead = 6
        var words = timed
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var (i, j) = (0, 0)
        while i < words.count && j < tokens.count {
            let w = Transcript.norm(words[i].w)
            var found: (k: Int, n: Int)?
            if !w.isEmpty {
                for k in j..<min(tokens.count, j + lookahead) {
                    let t = Transcript.norm(tokens[k])
                    if t.isEmpty { continue }
                    if t == w {
                        found = (k, 1)
                        break
                    }
                    // One token of text can be several timed words: "well-known" is "well", "known".
                    if t.hasPrefix(w) {
                        var acc = w
                        var n = 1
                        while acc.count < t.count && i + n < words.count {
                            acc += Transcript.norm(words[i + n].w)
                            n += 1
                        }
                        if acc == t {
                            found = (k, n)
                            break
                        }
                    }
                }
            }
            guard let match = found else {
                i += 1
                continue
            }
            if match.n == 1 {
                words[i] = TranscriptWord(w: tokens[match.k], s: words[i].s, e: words[i].e)
            } else {
                let tail = String(tokens[match.k].reversed().prefix { !($0.isLetter || $0.isNumber) }.reversed())
                let last = words[i + match.n - 1]
                words[i + match.n - 1] = TranscriptWord(w: last.w + tail, s: last.s, e: last.e)
            }
            i += match.n
            j = match.k + 1
        }
        return words
    }
}
