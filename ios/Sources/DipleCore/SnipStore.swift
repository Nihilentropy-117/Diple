import Foundation

/// A change to a snip made while the server was out of reach, kept until it can be sent.
public struct SnipEdit: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var snipID: String
    /// nil means the snip was discarded.
    public var update: SnipUpdate?
    /// When the change was made. Stands in for the server's review time until the change has synced.
    public var madeAt: String
    public var attempts: Int
    public var lastError: String?

    public init(snipID: String, update: SnipUpdate?, madeAt: Date = Date()) {
        self.id = UUID().uuidString.lowercased()
        self.snipID = snipID
        self.update = update
        self.madeAt = SnipRequest.timestamp(madeAt)
        self.attempts = 0
        self.lastError = nil
    }

    public var isDelete: Bool { update == nil }

    /// What the snip will look like once the server has applied this change. Follows the server's
    /// `PATCH /v1/snips/{id}` step for step; the server's answer replaces this guess after syncing.
    public func applied(to snip: SnipDetail) -> SnipDetail {
        guard let update else { return snip }
        var out = snip
        if let note = update.note {
            out.note = note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note
        }
        if update.startS != nil || update.endS != nil {
            let start = update.startS ?? out.startS ?? 0
            let end = update.endS ?? out.endS ?? 0
            out.startS = start
            out.endS = end
            if let window = out.window {
                out.text = Transcript.text(window.words, from: start, to: end)
            }
        }
        if let typed = update.text {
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
        switch update.reviewed {
        case .some(true): if out.reviewedAt == nil { out.reviewedAt = madeAt }
        case .some(false): out.reviewedAt = nil
        case .none: break
        }
        return out
    }

    /// The same for a list row whose transcript is not on the phone: only what needs no transcript.
    func applied(to snip: SnipSummary) -> SnipSummary {
        guard let update else { return snip }
        var out = snip
        if let note = update.note {
            out.note = note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note
        }
        if let start = update.startS { out.startS = start }
        if let end = update.endS { out.endS = end }
        if let typed = update.text {
            let text = typed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if out.text != text { out.textEdited = true }
            out.text = text
        }
        switch update.reviewed {
        case .some(true): if out.reviewedAt == nil { out.reviewedAt = madeAt }
        case .some(false): out.reviewedAt = nil
        case .none: break
        }
        return out
    }
}

/// What one attempt to send queued edits did.
public struct SnipSyncResult: Equatable, Sendable {
    public var delivered = 0
    /// Reasons the server gave for edits it refused. Those edits are dropped: retrying cannot fix them.
    public var rejected: [String] = []
}

/// The server's snips as last seen, kept on the phone so they can be read and reviewed with no
/// server: the list, each snip's transcript window, the audio of that window, and the edits made
/// since. Reads return the server's copy with the waiting edits applied on top.
public actor SnipStore {
    /// An edit the server keeps failing on is given up after this many tries, so it cannot block the rest.
    static let maxAttempts = 5

    private struct Saved: Codable {
        var server: String?
        var savedAt: Date?
        var snips: [SnipSummary]
    }

    private let dir: URL
    private var saved: Saved
    private var edits: [SnipEdit]
    private var flushing = false

    public init(directory: URL) {
        dir = directory
        let files = FileManager.default
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        saved =
            (try? Data(contentsOf: directory.appendingPathComponent("list.json")))
            .flatMap { try? decoder.decode(Saved.self, from: $0) } ?? Saved(server: nil, savedAt: nil, snips: [])
        edits =
            (try? Data(contentsOf: directory.appendingPathComponent("edits.json")))
            .flatMap { try? decoder.decode([SnipEdit].self, from: $0) } ?? []
    }

    // MARK: Files

    private static func safe(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private func detailFile(_ id: String) -> URL {
        dir.appendingPathComponent("detail-\(Self.safe(id)).json")
    }

    /// Named for the window it covers, so audio from before the window was widened is never played.
    private func audioFile(_ snip: SnipDetail) -> URL? {
        guard let window = snip.window else { return nil }
        let name = "window-\(Self.safe(snip.id))-\(Int(window.startS * 1000))-\(Int(window.endS * 1000)).m4a"
        return dir.appendingPathComponent(name)
    }

    private func removeAudio(id: String, except keep: URL? = nil) {
        let prefix = "window-\(Self.safe(id))-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix(prefix) && name != keep?.lastPathComponent {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    private func write<T: Encodable>(_ value: T, to file: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func saveList() { write(saved, to: dir.appendingPathComponent("list.json")) }
    private func saveEdits() { write(edits, to: dir.appendingPathComponent("edits.json")) }

    private func rawDetail(_ id: String) -> SnipDetail? {
        (try? Data(contentsOf: detailFile(id))).flatMap { try? JSONDecoder().decode(SnipDetail.self, from: $0) }
    }

    // MARK: The server's copy

    /// The copy belongs to one server. Pointing the app at another throws the old copy away,
    /// along with any edits still waiting for the old server.
    public func use(server: String) {
        guard saved.server != server else { return }
        if saved.server != nil {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
            edits = []
        }
        saved = Saved(server: server, savedAt: nil, snips: [])
        saveList()
    }

    /// When the list was last fetched in full. nil until that has happened once.
    public var savedAt: Date? { saved.savedAt }

    /// Replace the list with every snip the server has, and drop what was kept for snips now gone.
    public func replaceList(_ snips: [SnipSummary], at date: Date = Date()) {
        let gone = Set(saved.snips.map(\.id)).subtracting(snips.map(\.id))
        for id in gone {
            try? FileManager.default.removeItem(at: detailFile(id))
            removeAudio(id: id)
        }
        saved.snips = snips
        saved.savedAt = date
        saveList()
    }

    /// Keep a snip as the server just sent it, and bring its list row up to date.
    public func save(_ snip: SnipDetail) {
        write(snip, to: detailFile(snip.id))
        removeAudio(id: snip.id, except: audioFile(snip))
        if let i = saved.snips.firstIndex(where: { $0.id == snip.id }) {
            saved.snips[i] = Self.row(saved.snips[i], from: snip)
            saveList()
        }
    }

    /// The snip no longer exists on the server.
    public func forget(id: String) {
        saved.snips.removeAll { $0.id == id }
        saveList()
        try? FileManager.default.removeItem(at: detailFile(id))
        removeAudio(id: id)
        if edits.contains(where: { $0.snipID == id }) {
            edits.removeAll { $0.snipID == id }
            saveEdits()
        }
    }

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

    /// True when the transcript kept for this snip is missing, or the server has saved the snip
    /// since: this phone or any other client may have changed it.
    public func needsDetail(_ row: SnipSummary) -> Bool {
        guard let kept = rawDetail(row.id) else { return true }
        return Self.row(row, from: kept) != row
    }

    // MARK: Reading

    /// A snip with its transcript window, with waiting edits applied. nil when it was never kept
    /// or is waiting to be discarded.
    public func detail(id: String) -> SnipDetail? {
        let mine = edits.filter { $0.snipID == id }
        guard !mine.contains(where: \.isDelete), let kept = rawDetail(id) else { return nil }
        return mine.reduce(kept) { $1.applied(to: $0) }
    }

    /// The kept list, newest first as the server sent it, with waiting edits applied.
    /// `query` matches the way the server's search does: one phrase, anywhere in the quote, the
    /// note, the title, the author or the episode title, ignoring case.
    public func summaries(reviewed: Bool? = nil, query: String = "", itemID: String? = nil, episodeID: String? = nil) -> [SnipSummary] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let edited = Dictionary(grouping: edits, by: \.snipID)
        return saved.snips.compactMap { row -> SnipSummary? in
            var row = row
            if let mine = edited[row.id] {
                if mine.contains(where: \.isDelete) { return nil }
                if let kept = rawDetail(row.id) {
                    row = Self.row(row, from: mine.reduce(kept) { $1.applied(to: $0) })
                } else {
                    row = mine.reduce(row) { $1.applied(to: $0) }
                }
            }
            if let reviewed, row.isReviewed != reviewed { return nil }
            if let itemID, row.source?.absItemID != itemID { return nil }
            if let episodeID, row.source?.absEpisodeID != episodeID { return nil }
            if !q.isEmpty {
                let fields = [row.text, row.note, row.media?.title, row.media?.author, row.media?.episodeTitle]
                guard fields.contains(where: { $0?.lowercased().contains(q) == true }) else { return nil }
            }
            return row
        }
    }

    // MARK: Audio

    /// The kept audio for this snip's transcript window, if it is on the phone.
    public func audio(for snip: SnipDetail) -> URL? {
        guard let file = audioFile(snip), FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    @discardableResult
    public func saveAudio(_ data: Data, for snip: SnipDetail) -> URL? {
        guard let file = audioFile(snip), (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        removeAudio(id: snip.id, except: file)
        return file
    }

    // MARK: Edits waiting for the server

    public var pendingEdits: [SnipEdit] { edits }

    /// Snips with changes the server has not seen yet.
    public var unsynced: Set<String> { Set(edits.map(\.snipID)) }

    public func enqueue(_ edit: SnipEdit) {
        if edit.isDelete {
            // Nothing done to a snip matters once it is discarded.
            edits.removeAll { $0.snipID == edit.snipID }
        }
        edits.append(edit)
        saveEdits()
    }

    /// Send the waiting edits, oldest first, so the server ends up where the phone did.
    ///
    /// An edit the server refuses is dropped and its reason reported. When the server cannot be
    /// reached, or rejects the token, everything stays for next time. Any other server failure
    /// holds back that snip's edits only, and is given up on after a few tries.
    public func flush(
        update: @Sendable (String, SnipUpdate) async throws -> SnipDetail,
        delete: @Sendable (String) async throws -> Void
    ) async -> SnipSyncResult {
        var result = SnipSyncResult()
        guard !flushing else { return result }
        flushing = true
        defer { flushing = false }

        var held = Set<String>()
        while let edit = edits.first(where: { !held.contains($0.snipID) }) {
            do {
                if let change = edit.update {
                    let fresh = try await update(edit.snipID, change)
                    edits.removeAll { $0.id == edit.id }
                    save(fresh)
                } else {
                    try await delete(edit.snipID)
                    forget(id: edit.snipID)
                }
                result.delivered += 1
            } catch APIError.http(status: 404, message: _) {
                // Already gone from the server: a discard got what it wanted, and nothing else can apply.
                if !edit.isDelete { result.rejected.append("The snip is no longer on the server.") }
                forget(id: edit.snipID)
            } catch {
                let api = error as? APIError
                let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                let status: Int? = { if case .http(let s, _)? = api { return s } else { return nil } }()
                if let api, !api.isRetryable {
                    edits.removeAll { $0.id == edit.id }
                    result.rejected.append(reason)
                } else if api?.isUnreachable ?? true || status == 401 || status == 403 {
                    record(reason, for: edit.id, countsAgainstIt: false)
                    break
                } else {
                    record(reason, for: edit.id, countsAgainstIt: true)
                    if (edits.first { $0.id == edit.id }?.attempts ?? 0) >= Self.maxAttempts {
                        edits.removeAll { $0.id == edit.id }
                        result.rejected.append(reason)
                    } else {
                        held.insert(edit.snipID)
                    }
                }
            }
            saveEdits()
        }
        saveEdits()
        return result
    }

    /// Only failures of the edit itself count towards giving up; an unreachable server never does.
    private func record(_ reason: String, for editID: String, countsAgainstIt: Bool) {
        guard let i = edits.firstIndex(where: { $0.id == editID }) else { return }
        if countsAgainstIt { edits[i].attempts += 1 }
        edits[i].lastError = reason
    }
}
