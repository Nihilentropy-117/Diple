import Foundation

/// A snip waiting to reach the server, with enough context to show it in the app meanwhile.
public struct PendingSnip: Codable, Equatable, Identifiable, Sendable {
    public var request: SnipRequest
    public var title: String
    public var attempts: Int
    public var lastError: String?
    /// True while the phone is still listening for this snip's spoken note, or still transcribing
    /// it. Held snips do not upload.
    public var awaitingNote: Bool
    /// The quote as the phone heard it, when the phone made the transcript. The server's cut replaces it.
    public var quote: String?

    public var id: String { request.id }

    public init(request: SnipRequest, title: String, awaitingNote: Bool = false) {
        self.request = request
        self.title = title
        self.attempts = 0
        self.lastError = nil
        self.awaitingNote = awaitingNote
    }

    // Decoding tolerates queues saved by an older build that lacked some keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        request = try c.decode(SnipRequest.self, forKey: .request)
        title = try c.decode(String.self, forKey: .title)
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        awaitingNote = try c.decodeIfPresent(Bool.self, forKey: .awaitingNote) ?? false
        quote = try c.decodeIfPresent(String.self, forKey: .quote)
    }
}

/// Snips are written to disk the moment the button is pressed and only removed once the server has
/// them. A press in a parking garage with no signal survives until the next successful flush.
public actor SnipQueue {
    private let file: URL
    private var items: [PendingSnip]
    private var flushing = false

    public init(file: URL) {
        self.file = file
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([PendingSnip].self, from: data) {
            // A hold only outlives the app when it died while listening. Those snips go up without a note.
            self.items = saved.map { snip in
                var snip = snip
                snip.awaitingNote = false
                return snip
            }
        } else {
            self.items = []
        }
    }

    public var pending: [PendingSnip] { items }

    public func add(_ snip: PendingSnip) {
        items.append(snip)
        save()
    }

    public func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    /// Attach a transcript made from the phone. The snip stays held; `setNote` lets it go.
    public func setTranscript(id: String, window: SnipRequest.Window, quote: String?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].request.window = window
        items[i].quote = quote
        save()
    }

    /// Attach the spoken note, if there was one, and let the snip upload.
    public func setNote(id: String, note: String?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { items[i].request.note = trimmed }
        items[i].awaitingNote = false
        save()
    }

    /// Try to upload everything, oldest first. Returns how many were delivered.
    ///
    /// Snips still waiting for their note are passed over; the ones behind them still go.
    ///
    /// A request the server rejects as malformed is dropped, since retrying cannot fix it. Anything
    /// else (offline, server down, bad token) stays queued and stops the run until next time.
    @discardableResult
    public func flush(send: @Sendable (SnipRequest) async throws -> Void) async -> Int {
        guard !flushing else { return 0 }
        flushing = true
        defer { flushing = false }

        var delivered = 0
        for queued in items {
            // Read the snip afresh: its note may have arrived while an earlier upload was in flight.
            guard let snip = items.first(where: { $0.id == queued.id }), !snip.awaitingNote else { continue }
            do {
                try await send(snip.request)
                items.removeAll { $0.id == snip.id }
                delivered += 1
            } catch let error as APIError where !error.isRetryable {
                items.removeAll { $0.id == snip.id }
            } catch {
                if let i = items.firstIndex(where: { $0.id == snip.id }) {
                    items[i].attempts += 1
                    items[i].lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                }
                break
            }
            save()
        }
        save()
        return delivered
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
