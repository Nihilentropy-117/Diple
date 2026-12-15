import Foundation

extension SnipUpdate {
    /// Why this change cannot be made to `snip`, or nil when it can.
    public func problem(for snip: SnipDetail) -> String? {
        guard startS != nil || endS != nil else { return nil }
        guard snip.isReady else { return "A snip's edges can be moved once it has been transcribed." }
        let start = startS ?? snip.startS ?? 0
        let end = endS ?? snip.endS ?? 0
        let duration = (snip.file?.durationS).flatMap { $0 > 0 ? $0 : nil } ?? Double.greatestFiniteMagnitude
        guard start.isFinite, end.isFinite, start >= 0, end <= duration + 0.5, end - start >= 0.5 else {
            return "A snip needs its start before its end, at least half a second apart, inside the audio."
        }
        guard end - start <= 900 else { return "A snip may be at most 15 minutes long." }
        return nil
    }

    /// The snip with this change made. Moved edges take their text from the transcript; typed
    /// text corrects the transcript words inside the snip, so later moves pick the corrections up.
    public func applied(to snip: SnipDetail, at date: Date = Date()) -> SnipDetail {
        var out = snip
        if let note {
            out.note = note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note
        }
        if startS != nil || endS != nil {
            let start = startS ?? out.startS ?? 0
            let end = endS ?? out.endS ?? 0
            out.startS = start
            out.endS = end
            if let window = out.window {
                out.text = Transcript.text(window.words, from: start, to: end)
            }
        }
        if let typed = text {
            let text = typed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if var window = out.window, let start = out.startS, let end = out.endS {
                if Transcript.text(window.words, from: start, to: end) != text {
                    window.words = Transcript.rewrite(window.words, from: start, to: end, text: text)
                    out.window = window
                    out.textEdited = true
                }
            } else if out.text != text {
                out.textEdited = true
            }
            out.text = text
        }
        switch reviewed {
        case .some(true): if out.reviewedAt == nil { out.reviewedAt = SnipRequest.timestamp(date) }
        case .some(false): out.reviewedAt = nil
        case .none: break
        }
        out.updatedAt = SnipRequest.timestamp(date)
        return out
    }
}

/// Every snip, kept on the phone: the list, each snip's transcript window, and the audio of that
/// window. This is the only copy; nothing else holds the snips.
public actor SnipStore {
    public struct Failure: Error, LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }

        public init(message: String) {
            self.message = message
        }
    }

    private struct Saved: Codable {
        var snips: [SnipSummary]
    }

    private let dir: URL
    private var saved: Saved

    /// `legacyQueue` is the file an older build kept presses in while they waited to upload.
    /// Those presses, and edits that build had not sent yet, are folded into the store once.
    public init(directory: URL, legacyQueue: URL? = nil) {
        dir = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var list =
            (try? Data(contentsOf: directory.appendingPathComponent("list.json")))
            .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved(snips: [])
        var changed = Self.adoptEdits(in: directory, into: &list)
        if let legacyQueue, Self.adoptQueue(legacyQueue, into: &list) { changed = true }
        saved = list
        if changed { Self.write(list, to: directory.appendingPathComponent("list.json")) }
    }

    // MARK: Files

    private static func safe(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private static func detailFile(_ id: String, in dir: URL) -> URL {
        dir.appendingPathComponent("detail-\(safe(id)).json")
    }

    private func detailFile(_ id: String) -> URL { Self.detailFile(id, in: dir) }

    /// Named for the window it covers, so audio from before the window was widened is never played.
    private func audioFile(_ snip: SnipDetail) -> URL? {
        guard let window = snip.window else { return nil }
        let name = "window-\(Self.safe(snip.id))-\(Int(window.startS * 1000))-\(Int(window.endS * 1000)).m4a"
        return dir.appendingPathComponent(name)
    }

    private static func removeAudio(id: String, in dir: URL, except keep: URL? = nil) {
        let prefix = "window-\(safe(id))-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix(prefix) && name != keep?.lastPathComponent {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    private static func write<T: Encodable>(_ value: T, to file: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func saveList() { Self.write(saved, to: dir.appendingPathComponent("list.json")) }

    private static func rawDetail(_ id: String, in dir: URL) -> SnipDetail? {
        (try? Data(contentsOf: detailFile(id, in: dir))).flatMap { try? JSONDecoder().decode(SnipDetail.self, from: $0) }
    }

    private func rawDetail(_ id: String) -> SnipDetail? { Self.rawDetail(id, in: dir) }

    private static func row(_ row: SnipSummary, from snip: SnipDetail) -> SnipSummary {
        var out = row
        out.status = snip.status
        out.error = snip.error
        out.text = snip.text
        out.note = snip.note
        out.startS = snip.startS
        out.endS = snip.endS
        out.reviewedAt = snip.reviewedAt
        out.textEdited = snip.textEdited
        out.updatedAt = snip.updatedAt ?? row.updatedAt
        return out
    }

    // MARK: Carrying over an older build's data

    private struct LegacyEdit: Decodable {
        let snipID: String
        let update: SnipUpdate?
        let madeAt: String?
    }

    /// Edits an older build made while its server was out of reach. They were only ever applied
    /// on top of the kept copy when read; write them into it for good.
    private static func adoptEdits(in dir: URL, into list: inout Saved) -> Bool {
        let file = dir.appendingPathComponent("edits.json")
        guard let data = try? Data(contentsOf: file) else { return false }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let edits = try? JSONDecoder().decode([LegacyEdit].self, from: data), !edits.isEmpty else { return false }
        for edit in edits {
            guard let i = list.snips.firstIndex(where: { $0.id == edit.snipID }) else { continue }
            guard let update = edit.update else {
                list.snips.remove(at: i)
                try? FileManager.default.removeItem(at: detailFile(edit.snipID, in: dir))
                removeAudio(id: edit.snipID, in: dir)
                continue
            }
            let date = edit.madeAt.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
            let changed = update.applied(to: rawDetail(edit.snipID, in: dir) ?? SnipDetail(row: list.snips[i]), at: date)
            if changed.window != nil { write(changed, to: detailFile(edit.snipID, in: dir)) }
            list.snips[i] = row(list.snips[i], from: changed)
        }
        return true
    }

    private struct LegacyPending: Decodable {
        let request: SnipRequest
        let title: String?
    }

    /// Presses an older build was still waiting to upload. They become snips to process here.
    private static func adoptQueue(_ file: URL, into list: inout Saved) -> Bool {
        guard let data = try? Data(contentsOf: file) else { return false }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let queued = try? JSONDecoder().decode([LegacyPending].self, from: data), !queued.isEmpty else { return false }
        for item in queued where !list.snips.contains(where: { $0.id == item.request.id }) {
            let media = item.title.map { SnipSummary.Media(title: $0, author: nil, episodeTitle: nil) }
            list.snips.insert(SnipSummary(pressed: item.request, media: media), at: 0)
        }
        return true
    }

    // MARK: Writing

    /// Keep a snip the moment the button is pressed. Newest first.
    public func add(_ row: SnipSummary) {
        guard !saved.snips.contains(where: { $0.id == row.id }) else { return }
        saved.snips.insert(row, at: 0)
        saveList()
    }

    /// Mark a snip as being worked on, or as failed with the reason.
    public func setStatus(_ status: String, error: String? = nil, id: String, at date: Date = Date()) {
        guard let i = saved.snips.firstIndex(where: { $0.id == id }) else { return }
        saved.snips[i].status = status
        saved.snips[i].error = error
        saved.snips[i].updatedAt = SnipRequest.timestamp(date)
        saveList()
    }

    /// Keep a snip with its transcript window, and bring its list row up to date. `trackStartS`
    /// says where the snip's audio file starts in its item, when that has just been worked out.
    /// A snip discarded in the meantime stays discarded.
    @discardableResult
    public func save(_ snip: SnipDetail, trackStartS: Double? = nil) -> Bool {
        guard let i = saved.snips.firstIndex(where: { $0.id == snip.id }) else { return false }
        var snip = snip
        // A note spoken while the snip was being transcribed is already on the row.
        if snip.note == nil { snip.note = saved.snips[i].note }
        Self.write(snip, to: detailFile(snip.id))
        Self.removeAudio(id: snip.id, in: dir, except: audioFile(snip))
        saved.snips[i] = Self.row(saved.snips[i], from: snip)
        if let trackStartS { saved.snips[i].file = SnipSummary.File(trackStartS: trackStartS) }
        saveList()
        return true
    }

    /// Change a snip: its edges, text, note, or whether it has been reviewed.
    @discardableResult
    public func update(id: String, _ change: SnipUpdate, at date: Date = Date()) throws -> SnipDetail {
        guard let i = saved.snips.firstIndex(where: { $0.id == id }) else {
            throw Failure(message: "This snip is no longer on the phone.")
        }
        let kept = rawDetail(id)
        let before = kept ?? SnipDetail(row: saved.snips[i])
        if let problem = change.problem(for: before) { throw Failure(message: problem) }
        let after = change.applied(to: before, at: date)
        if kept != nil { Self.write(after, to: detailFile(id)) }
        saved.snips[i] = Self.row(saved.snips[i], from: after)
        saveList()
        return after
    }

    /// Discard a snip, its transcript and its audio.
    public func forget(id: String) {
        saved.snips.removeAll { $0.id == id }
        saveList()
        try? FileManager.default.removeItem(at: detailFile(id))
        Self.removeAudio(id: id, in: dir)
    }

    // MARK: Reading

    public func row(id: String) -> SnipSummary? {
        saved.snips.first { $0.id == id }
    }

    /// A snip with its transcript window. Before it has been transcribed, what its row holds.
    public func detail(id: String) -> SnipDetail? {
        guard let row = row(id: id) else { return nil }
        return rawDetail(id) ?? SnipDetail(row: row)
    }

    /// Snips that have not been cut and transcribed yet, oldest first.
    public var unfinished: [SnipSummary] {
        saved.snips.filter { !$0.isReady }.reversed()
    }

    /// The list, newest first. `query` is one phrase, matched anywhere in the quote, the note,
    /// the title, the author or the episode title, ignoring case.
    public func summaries(reviewed: Bool? = nil, query: String = "", itemID: String? = nil, episodeID: String? = nil) -> [SnipSummary] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return saved.snips.filter { row in
            if let reviewed, row.isReviewed != reviewed { return false }
            if let itemID, row.source?.absItemID != itemID { return false }
            if let episodeID, row.source?.absEpisodeID != episodeID { return false }
            if !q.isEmpty {
                let fields = [row.text, row.note, row.media?.title, row.media?.author, row.media?.episodeTitle]
                guard fields.contains(where: { $0?.lowercased().contains(q) == true }) else { return false }
            }
            return true
        }
    }

    // MARK: Audio

    /// The audio of this snip's transcript window, if it is on the phone.
    public func audio(for snip: SnipDetail) -> URL? {
        guard let file = audioFile(snip), FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    /// Take over an audio file that covers this snip's transcript window. The file is moved.
    @discardableResult
    public func keepAudio(at source: URL, for snip: SnipDetail) -> URL? {
        guard let file = audioFile(snip), row(id: snip.id) != nil else {
            try? FileManager.default.removeItem(at: source)
            return nil
        }
        try? FileManager.default.removeItem(at: file)
        do {
            try FileManager.default.moveItem(at: source, to: file)
        } catch {
            try? FileManager.default.removeItem(at: source)
            return nil
        }
        Self.removeAudio(id: snip.id, in: dir, except: file)
        return file
    }
}
