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
///
/// So nothing here fails quietly. A change is on disk before it is in memory, a write that
/// fails is thrown to the caller, and a file that cannot be read is set aside, never overwritten.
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

    /// Names the snip whose transcript is being rewritten, from before the first file changes
    /// until the last one has. Found at launch, it says which snip a crash may have left half saved.
    private struct Journal: Codable {
        let id: String
    }

    private let dir: URL
    private var saved: Saved

    /// What went wrong while the store was opened, one sentence each, for the log and the screen.
    /// Empty on a normal launch.
    public nonisolated let startupProblems: [String]

    /// `legacyQueue` is the file an older build kept presses in while they waited to upload.
    /// Those presses, and edits that build had not sent yet, are folded into the store once.
    public init(directory: URL, legacyQueue: URL? = nil) {
        dir = directory
        var problems: [String] = []
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            problems.append("The folder for snips could not be made: \(error.localizedDescription)")
        }
        var list = Self.loadList(in: directory, problems: &problems)
        Self.finishInterruptedSave(in: directory, list: &list, problems: &problems)
        Self.adoptLegacy(in: directory, queue: legacyQueue, list: &list, problems: &problems)
        saved = list
        startupProblems = problems
    }

    // MARK: Files

    private static func listFile(in dir: URL) -> URL { dir.appendingPathComponent("list.json") }
    private static func backupFile(in dir: URL) -> URL { dir.appendingPathComponent("list.backup.json") }
    private static func journalFile(in dir: URL) -> URL { dir.appendingPathComponent("saving.json") }
    /// Present once every snip has a file of its own. From then on a snip without one was discarded.
    private static func completeMarker(in dir: URL) -> URL { dir.appendingPathComponent("origins-kept") }

    private static func detailFile(_ id: String, in dir: URL) -> URL {
        dir.appendingPathComponent("detail-\(JSONFile.safeName(id)).json")
    }

    private func detailFile(_ id: String) -> URL { Self.detailFile(id, in: dir) }

    /// Named for the window it covers, so audio from before the window was widened is never played.
    private func audioFile(_ snip: SnipDetail) -> URL? {
        guard let window = snip.window else { return nil }
        let name = "window-\(JSONFile.safeName(snip.id))-\(Int(window.startS * 1000))-\(Int(window.endS * 1000)).m4a"
        return dir.appendingPathComponent(name)
    }

    private static func removeAudio(id: String, in dir: URL, except keep: URL? = nil) {
        let prefix = "window-\(JSONFile.safeName(id))-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix(prefix) && name != keep?.lastPathComponent {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Put a list on disk. Memory follows only once this has returned.
    private func persist(_ list: Saved) throws {
        do {
            try JSONFile.write(list, to: Self.listFile(in: dir))
        } catch {
            throw Failure(message: "The snips could not be saved on this phone: \(error.localizedDescription)")
        }
    }

    /// A snip's transcript as kept. nil when there is none, or when its file cannot be read.
    private static func rawDetail(_ id: String, in dir: URL) -> SnipDetail? {
        (try? JSONFile.read(SnipDetail.self, at: detailFile(id, in: dir))) ?? nil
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

    // MARK: Opening

    /// Read the list. A list that is missing while snips are plainly here, or that cannot be
    /// read, is rebuilt from the copy made at the last launch and from the snips' own files;
    /// the unreadable file is set aside under another name, not written over.
    private static func loadList(in dir: URL, problems: inout [String]) -> Saved {
        let (file, backup) = (listFile(in: dir), backupFile(in: dir))
        do {
            if let list = try JSONFile.read(Saved.self, at: file) {
                // A good list: keep a copy of it as it stood when the app opened.
                if let data = try? Data(contentsOf: file) { try? data.write(to: backup, options: .atomic) }
                return list
            }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            guard names.contains(where: { $0.hasPrefix("detail-") }) || names.contains(backup.lastPathComponent) else {
                return Saved(snips: [])  // a first launch
            }
            problems.append("The list of snips was missing. It was rebuilt from what is on this phone.")
        } catch {
            let aside = dir.appendingPathComponent("list-damaged-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: file, to: aside)
            problems.append(
                "The list of snips could not be read (\(error.localizedDescription)). It was rebuilt from what is on this phone, "
                    + "and the unreadable file was kept as \(aside.lastPathComponent).")
        }
        var list = ((try? JSONFile.read(Saved.self, at: backup)) ?? nil) ?? Saved(snips: [])
        recover(in: dir, into: &list)
        do {
            try JSONFile.write(list, to: file)
        } catch {
            problems.append("The rebuilt list of snips could not be saved: \(error.localizedDescription)")
        }
        return list
    }

    /// Bring a list up to date from the snips' own files: rows the list lacks are made from
    /// them, and rows older than their file are refreshed.
    private static func recover(in dir: URL, into list: inout Saved) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        for name in names where name.hasPrefix("detail-") && name.hasSuffix(".json") {
            let file = dir.appendingPathComponent(name)
            guard let snip = (try? JSONFile.read(SnipDetail.self, at: file)) ?? nil else { continue }
            if let i = list.snips.firstIndex(where: { $0.id == snip.id }) {
                if (snip.updatedAt ?? "") > (list.snips[i].updatedAt ?? "") { list.snips[i] = row(list.snips[i], from: snip) }
            } else if let made = recoveredRow(snip, file: file) {
                list.snips.append(made)
            }
        }
        // The copy of the list is from the last launch. A snip in it with no file of its own
        // was discarded since then, and stays discarded.
        if FileManager.default.fileExists(atPath: completeMarker(in: dir).path) {
            list.snips.removeAll { !FileManager.default.fileExists(atPath: detailFile($0.id, in: dir).path) }
        }
        list.snips.sort { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
    }

    /// A list row for a snip known only from its own file. The file says where and when the
    /// snip was made, so the row comes back whole. A file from before that was recorded gives a
    /// snip that can be read, edited and exported, but not widened from the book.
    private static func recoveredRow(_ snip: SnipDetail, file: URL) -> SnipSummary? {
        let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        var row: [String: Any] = ["id": snip.id, "status": snip.status]
        if let origin = snip.origin {
            row["position_s"] = origin.positionS
            if let made = origin.createdAt { row["created_at"] = made }
            if let capture = origin.captureS { row["capture_s"] = capture }
            if let start = origin.trackStartS { row["file"] = ["track_start_s": start] }
            if let source = origin.source {
                var from: [String: Any] = ["abs_item_id": source.absItemID]
                if let episode = source.absEpisodeID { from["abs_episode_id"] = episode }
                row["source"] = from
            }
        } else {
            row["position_s"] = snip.startS ?? snip.file?.offsetS ?? 0
            if let made = snip.updatedAt ?? written.map(SnipRequest.timestamp) { row["created_at"] = made }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: row),
            let bare = try? JSONDecoder().decode(SnipSummary.self, from: data)
        else { return nil }
        var out = Self.row(bare, from: snip)
        out.media = snip.media
        return out
    }

    /// A crash between writing a snip's transcript and writing the list leaves the two out of
    /// step. The journal names the snip; the transcript is the newer of the two, so the list follows it.
    private static func finishInterruptedSave(in dir: URL, list: inout Saved, problems: inout [String]) {
        let journal = journalFile(in: dir)
        guard FileManager.default.fileExists(atPath: journal.path) else { return }
        if let id = ((try? JSONFile.read(Journal.self, at: journal)) ?? nil)?.id, let snip = rawDetail(id, in: dir) {
            if let i = list.snips.firstIndex(where: { $0.id == id }) {
                list.snips[i] = row(list.snips[i], from: snip)
            } else if snip.origin != nil, let made = recoveredRow(snip, file: detailFile(id, in: dir)) {
                // A press whose own file was written but whose row was not.
                list.snips.insert(made, at: 0)
            }
            do {
                try JSONFile.write(list, to: listFile(in: dir))
            } catch {
                // Left in place, so the next launch tries again.
                problems.append("A snip saved just before the app closed could not be finished: \(error.localizedDescription)")
                return
            }
        }
        try? FileManager.default.removeItem(at: journal)
    }

    // MARK: Carrying over an older build's data

    private struct LegacyEdit: Decodable {
        let snipID: String
        let update: SnipUpdate?
        let madeAt: String?
    }

    private struct LegacyPending: Decodable {
        let request: SnipRequest
        let title: String?
    }

    /// A legacy file's contents. A file that cannot be understood is renamed, not deleted, so
    /// it is neither lost nor tried again at every launch.
    private static func legacy<T: Decodable>(_ type: T.Type, at file: URL, problems: inout [String]) -> T? {
        do {
            return try JSONFile.read(T.self, at: file)
        } catch {
            let aside = file.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file, to: aside)
            problems.append(
                "\(file.lastPathComponent), left by an older build, could not be read and was kept as \(aside.lastPathComponent).")
            return nil
        }
    }

    /// Fold in what an older build left: edits made while its server was out of reach, which
    /// were only ever applied on top of the kept copy when read, and presses still waiting to
    /// upload. The old files go only after everything they held is safely on disk here; if a
    /// write fails they stay, and the next launch carries them over again.
    private static func adoptLegacy(in dir: URL, queue: URL?, list: inout Saved, problems: inout [String]) {
        let editsFile = dir.appendingPathComponent("edits.json")
        var done: [URL] = []
        var details: [SnipDetail] = []
        var discarded: [String] = []
        var merged = list

        if let edits = legacy([LegacyEdit].self, at: editsFile, problems: &problems) {
            done.append(editsFile)
            for edit in edits {
                guard let i = merged.snips.firstIndex(where: { $0.id == edit.snipID }) else { continue }
                guard let update = edit.update else {
                    merged.snips.remove(at: i)
                    discarded.append(edit.snipID)
                    continue
                }
                let date = edit.madeAt.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
                let before = details.last { $0.id == edit.snipID } ?? rawDetail(edit.snipID, in: dir) ?? SnipDetail(row: merged.snips[i])
                let changed = update.applied(to: before, at: date)
                if changed.window != nil {
                    details.removeAll { $0.id == changed.id }
                    details.append(changed)
                }
                merged.snips[i] = row(merged.snips[i], from: changed)
            }
        }
        if let queue, let queued = legacy([LegacyPending].self, at: queue, problems: &problems) {
            done.append(queue)
            for item in queued where !merged.snips.contains(where: { $0.id == item.request.id }) {
                let media = item.title.map { SnipSummary.Media(title: $0, author: nil, episodeTitle: nil) }
                merged.snips.insert(SnipSummary(pressed: item.request, media: media), at: 0)
            }
        }
        guard !done.isEmpty else { return }

        // The snips are usable this session either way.
        list = merged
        do {
            for snip in details { try JSONFile.write(snip, to: detailFile(snip.id, in: dir)) }
            try JSONFile.write(merged, to: listFile(in: dir))
        } catch {
            problems.append("Snips from an older build could not be saved yet and will be carried over again: \(error.localizedDescription)")
            return
        }
        for id in discarded {
            try? FileManager.default.removeItem(at: detailFile(id, in: dir))
            removeAudio(id: id, in: dir)
        }
        for file in done { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Writing

    /// Keep a snip the moment the button is pressed. Newest first.
    public func add(_ row: SnipSummary) throws {
        guard !saved.snips.contains(where: { $0.id == row.id }) else { return }
        var list = saved
        list.snips.insert(row, at: 0)
        // The snip gets its own file at once, so it does not depend on the list alone.
        try commit(SnipDetail(row: row), list: list)
    }

    /// Mark a snip as being worked on, or as failed with the reason.
    public func setStatus(_ status: String, error: String? = nil, id: String, at date: Date = Date()) throws {
        guard let i = saved.snips.firstIndex(where: { $0.id == id }) else { return }
        var list = saved
        list.snips[i].status = status
        list.snips[i].error = error
        list.snips[i].updatedAt = SnipRequest.timestamp(date)
        var snip = rawDetail(id) ?? SnipDetail(row: list.snips[i])
        snip.status = status
        snip.error = error
        snip.updatedAt = list.snips[i].updatedAt
        try commit(snip, list: list)
    }

    /// Write a snip's own file and its list row as one change: both, or neither. The journal
    /// covers a crash in between; a write that fails puts the snip's file back as it was.
    private func commit(_ snip: SnipDetail, list: Saved) throws {
        var snip = snip
        // Where and when the snip was made rides along, taken from the row as it will now stand.
        if let row = list.snips.first(where: { $0.id == snip.id }) { snip.origin = SnipDetail.Origin(row: row) }
        let (file, journal) = (detailFile(snip.id), Self.journalFile(in: dir))
        let before = try? Data(contentsOf: file)
        do {
            try JSONFile.write(Journal(id: snip.id), to: journal)
            try JSONFile.write(snip, to: file)
            try JSONFile.write(list, to: Self.listFile(in: dir))
        } catch {
            if let before {
                try? before.write(to: file, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: file)
            }
            try? FileManager.default.removeItem(at: journal)
            throw Failure(message: "The snip could not be saved on this phone: \(error.localizedDescription)")
        }
        saved = list
        try? FileManager.default.removeItem(at: journal)
    }

    /// Keep a snip with its transcript window, and bring its list row up to date. `trackStartS`
    /// says where the snip's audio file starts in its item, when that has just been worked out.
    /// A snip discarded in the meantime stays discarded, and false is returned.
    ///
    /// Hand the window's audio to `keepAudio` first: audio of an older window is cleared here
    /// only once the new window's audio is in place.
    @discardableResult
    public func save(_ snip: SnipDetail, trackStartS: Double? = nil) throws -> Bool {
        guard let i = saved.snips.firstIndex(where: { $0.id == snip.id }) else { return false }
        var snip = snip
        // A note spoken while the snip was being transcribed is already on the row.
        if snip.note == nil { snip.note = saved.snips[i].note }
        var list = saved
        list.snips[i] = Self.row(list.snips[i], from: snip)
        if let trackStartS { list.snips[i].file = SnipSummary.File(trackStartS: trackStartS) }
        try commit(snip, list: list)
        if let current = audioFile(snip), FileManager.default.fileExists(atPath: current.path) {
            Self.removeAudio(id: snip.id, in: dir, except: current)
        }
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
        var list = saved
        list.snips[i] = Self.row(list.snips[i], from: after)
        try commit(after, list: list)
        return after
    }

    /// Discard a snip, its transcript and its audio. The list goes first: if that cannot be
    /// saved, nothing is deleted.
    public func forget(id: String) throws {
        try forget(ids: [id])
    }

    /// Discard several snips as one change: all of them, or, if the list cannot be saved, none.
    public func forget(ids: [String]) throws {
        let going = Set(ids).intersection(saved.snips.map(\.id))
        guard !going.isEmpty else { return }
        var list = saved
        list.snips.removeAll { going.contains($0.id) }
        try persist(list)
        saved = list
        for id in going {
            try? FileManager.default.removeItem(at: detailFile(id))
            Self.removeAudio(id: id, in: dir)
        }
    }

    /// Give every snip a file of its own that says where and when it was made. Snips kept by
    /// an earlier build have none, or one without that. Done once; returns how many were written.
    @discardableResult
    public func completeSnipFiles() throws -> Int {
        let marker = Self.completeMarker(in: dir)
        guard !FileManager.default.fileExists(atPath: marker.path) else { return 0 }
        var written = 0
        do {
            for row in saved.snips {
                let kept = rawDetail(row.id)
                var snip = kept ?? SnipDetail(row: row)
                let origin = SnipDetail.Origin(row: row)
                guard kept == nil || snip.origin != origin else { continue }
                snip.origin = origin
                try JSONFile.write(snip, to: detailFile(row.id))
                written += 1
            }
            try Data().write(to: marker)
        } catch {
            throw Failure(message: "Some snips could not be given their own file yet: \(error.localizedDescription)")
        }
        return written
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
    /// Audio already kept for that window is replaced in one step, and stays if the move fails;
    /// the incoming file is then left where it was for the caller to deal with. nil, with the
    /// incoming file removed, when the snip has been discarded or has no window.
    @discardableResult
    public func keepAudio(at source: URL, for snip: SnipDetail) throws -> URL? {
        guard let file = audioFile(snip), row(id: snip.id) != nil else {
            try? FileManager.default.removeItem(at: source)
            return nil
        }
        // Bring the file into the snips' folder first, then rename it into place. A rename
        // swaps the old audio for the new in one step, so there is never a moment with neither.
        let staged = dir.appendingPathComponent("incoming-\(UUID().uuidString).m4a")
        do {
            try FileManager.default.moveItem(at: source, to: staged)
        } catch {
            throw Failure(message: "The snip's audio could not be kept on this phone: \(error.localizedDescription)")
        }
        guard rename(staged.path, file.path) == 0 else {
            let reason = String(cString: strerror(errno))
            // Hand the file back, so the caller still has it.
            try? FileManager.default.moveItem(at: staged, to: source)
            throw Failure(message: "The snip's audio could not be kept on this phone: \(reason)")
        }
        // When the saved snip already points at this window, audio of older windows has no use left.
        if rawDetail(snip.id)?.window.map({ ($0.startS, $0.endS) }) ?? (-1, -1) == (snip.window?.startS ?? -2, snip.window?.endS ?? -2) {
            Self.removeAudio(id: snip.id, in: dir, except: file)
        }
        return file
    }
}
