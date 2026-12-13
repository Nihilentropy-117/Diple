import Foundation

/// A snip waiting to reach the server, with enough context to show it in the app meanwhile.
public struct PendingSnip: Codable, Equatable, Identifiable, Sendable {
    public var request: SnipRequest
    public var title: String
    public var attempts: Int
    public var lastError: String?

    public var id: String { request.id }

    public init(request: SnipRequest, title: String) {
        self.request = request
        self.title = title
        self.attempts = 0
        self.lastError = nil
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
            self.items = saved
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

    /// Try to upload everything, oldest first. Returns how many were delivered.
    ///
    /// A request the server rejects as malformed is dropped, since retrying cannot fix it. Anything
    /// else (offline, server down, bad token) stays queued and stops the run until next time.
    @discardableResult
    public func flush(send: @Sendable (SnipRequest) async throws -> Void) async -> Int {
        guard !flushing else { return 0 }
        flushing = true
        defer { flushing = false }

        var delivered = 0
        for snip in items {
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
