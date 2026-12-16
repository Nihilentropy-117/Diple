import Foundation

/// One book or episode this phone has played, with enough to show it and pick it up again
/// without asking Audiobookshelf.
public struct PlayedEntry: Codable, Equatable, Identifiable, Sendable {
    public let itemID: String
    public let episodeID: String?
    public var title: String
    /// The book's author, or the show an episode belongs to.
    public var author: String
    public var duration: Double
    public var position: Double
    public var playedAt: Date

    public init(
        itemID: String, episodeID: String?, title: String, author: String, duration: Double, position: Double,
        playedAt: Date = Date()
    ) {
        self.itemID = itemID
        self.episodeID = episodeID
        self.title = title
        self.author = author
        self.duration = duration
        self.position = position
        self.playedAt = playedAt
    }

    public var id: String { mediaKey(itemID: itemID, episodeID: episodeID) }

    /// Within the last half minute counts as heard to the end.
    public var isFinished: Bool { duration > 0 && position >= max(duration - 30, 1) }

    /// How far through, 0...1.
    public var fraction: Double {
        guard duration > 0, position.isFinite else { return 0 }
        return min(max(position / duration, 0), 1)
    }
}

/// What this phone has played, most recent first.
public struct PlayHistory: Codable, Equatable, Sendable {
    public private(set) var entries: [PlayedEntry] = []

    public static let limit = 100

    public init() {}

    /// Put an entry at the top, replacing any earlier one for the same book or episode.
    public mutating func record(_ entry: PlayedEntry) {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit {
            entries.removeLast(entries.count - Self.limit)
        }
    }

    public mutating func remove(id: String) {
        entries.removeAll { $0.id == id }
    }
}
