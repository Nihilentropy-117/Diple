import Foundation

// MARK: - Audiobookshelf

public struct ABSLibrary: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mediaType: String

    public var isPodcast: Bool { mediaType == "podcast" }
}

public struct ABSItemSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let mediaType: String
    public let title: String
    public let author: String
    public let duration: Double?
    public let episodeCount: Int?

    public var isPodcast: Bool { mediaType == "podcast" }
}

/// One audio file of an item, positioned on the item's timeline.
public struct ABSTrack: Codable, Equatable, Sendable {
    public let index: Int
    public let startOffset: Double
    public let duration: Double
    /// Server-relative URL of the original file, e.g. `/api/items/<id>/file/<ino>`.
    public let contentUrl: String
    public let mimeType: String?
    /// File extension without the dot, used to name the downloaded copy.
    public let ext: String

    public init(index: Int, startOffset: Double, duration: Double, contentUrl: String, mimeType: String?, ext: String) {
        self.index = index
        self.startOffset = startOffset
        self.duration = duration
        self.contentUrl = contentUrl
        self.mimeType = mimeType
        self.ext = ext
    }
}

public struct ABSEpisode: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let publishedAt: Date?
    public let duration: Double?
    /// nil when the episode has not been downloaded to the server.
    public let track: ABSTrack?
}

public struct ABSItemDetail: Equatable, Sendable {
    public let id: String
    public let mediaType: String
    public let title: String
    public let author: String
    public let duration: Double
    /// Book audio files in play order. Empty for podcasts.
    public let tracks: [ABSTrack]
    /// Podcast episodes, newest first. Empty for books.
    public let episodes: [ABSEpisode]

    public var isPodcast: Bool { mediaType == "podcast" }
}

public struct ABSProgress: Equatable, Sendable {
    public let currentTime: Double
    public let isFinished: Bool
    public let lastUpdate: Date?
}

// Raw shapes as the server sends them. Everything is optional: Audiobookshelf's payloads vary by version.

struct RawMetadata: Decodable {
    let title: String?
    let authorName: String?
    let author: String?
}

struct RawFileMeta: Decodable {
    let filename: String?
    let ext: String?
}

struct RawTrack: Decodable {
    let index: Int?
    let startOffset: Double?
    let duration: Double?
    let contentUrl: String?
    let mimeType: String?
    let metadata: RawFileMeta?
}

struct RawAudioFile: Decodable {
    let ino: String?
    let duration: Double?
    let mimeType: String?
    let metadata: RawFileMeta?
}

struct RawEpisode: Decodable {
    let id: String
    let title: String?
    let publishedAt: Double?
    let duration: Double?
    let audioTrack: RawTrack?
    let audioFile: RawAudioFile?
}

struct RawMedia: Decodable {
    let metadata: RawMetadata?
    let duration: Double?
    let numEpisodes: Int?
    let tracks: [RawTrack]?
    let episodes: [RawEpisode]?
}

struct RawItem: Decodable {
    let id: String
    let mediaType: String?
    let media: RawMedia?
}

struct RawLibraries: Decodable {
    let libraries: [ABSLibrary]
}

struct RawItemsPage: Decodable {
    let results: [RawItem]
}

struct RawProgress: Decodable {
    let currentTime: Double?
    let isFinished: Bool?
    let lastUpdate: Double?
}

func fileExtension(meta: RawFileMeta?, mime: String?) -> String {
    if let e = meta?.ext?.trimmingCharacters(in: CharacterSet(charactersIn: ".")), !e.isEmpty {
        return e.lowercased()
    }
    if let name = meta?.filename, let dot = name.lastIndex(of: "."), name.index(after: dot) < name.endIndex {
        return String(name[name.index(after: dot)...]).lowercased()
    }
    switch mime {
    case "audio/mpeg": return "mp3"
    case "audio/mp4", "audio/x-m4a", "audio/x-m4b": return "m4a"
    case "audio/flac": return "flac"
    default: return "audio"
    }
}

extension ABSTrack {
    init?(raw: RawTrack, fallbackIndex: Int) {
        guard let url = raw.contentUrl, !url.isEmpty else { return nil }
        self.init(
            index: raw.index ?? fallbackIndex,
            startOffset: raw.startOffset ?? 0,
            duration: raw.duration ?? 0,
            contentUrl: url,
            mimeType: raw.mimeType,
            ext: fileExtension(meta: raw.metadata, mime: raw.mimeType)
        )
    }
}

extension ABSItemSummary {
    init(raw: RawItem) {
        let meta = raw.media?.metadata
        self.init(
            id: raw.id,
            mediaType: raw.mediaType ?? "book",
            title: meta?.title ?? "Untitled",
            author: meta?.authorName ?? meta?.author ?? "",
            duration: raw.media?.duration,
            episodeCount: raw.media?.numEpisodes
        )
    }
}

extension ABSItemDetail {
    init(raw: RawItem) {
        let meta = raw.media?.metadata
        let itemID = raw.id
        let tracks = (raw.media?.tracks ?? []).enumerated()
            .compactMap { ABSTrack(raw: $0.element, fallbackIndex: $0.offset + 1) }
            .sorted { $0.startOffset < $1.startOffset }

        let episodes: [ABSEpisode] = (raw.media?.episodes ?? []).map { ep in
            var track: ABSTrack?
            if let t = ep.audioTrack, let built = ABSTrack(raw: t, fallbackIndex: 1) {
                track = built
            } else if let f = ep.audioFile, let ino = f.ino {
                // Older servers omit audioTrack; the file endpoint is the same thing.
                track = ABSTrack(
                    index: 1, startOffset: 0, duration: f.duration ?? ep.duration ?? 0,
                    contentUrl: "/api/items/\(itemID)/file/\(ino)", mimeType: f.mimeType,
                    ext: fileExtension(meta: f.metadata, mime: f.mimeType))
            }
            return ABSEpisode(
                id: ep.id,
                title: ep.title ?? "Untitled episode",
                publishedAt: ep.publishedAt.map { Date(timeIntervalSince1970: $0 / 1000) },
                duration: ep.duration ?? track?.duration,
                track: track)
        }
        .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }

        self.init(
            id: raw.id,
            mediaType: raw.mediaType ?? "book",
            title: meta?.title ?? "Untitled",
            author: meta?.authorName ?? meta?.author ?? "",
            duration: raw.media?.duration ?? tracks.reduce(0) { $0 + $1.duration },
            tracks: tracks,
            episodes: episodes)
    }
}

// MARK: - Diple

/// What the phone sends when the snip button is pressed. Mirrors `CreateSnip` in contracts/openapi.yaml.
public struct SnipRequest: Codable, Equatable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public var absItemID: String
        public var absEpisodeID: String?

        enum CodingKeys: String, CodingKey {
            case absItemID = "abs_item_id"
            case absEpisodeID = "abs_episode_id"
        }

        public init(absItemID: String, absEpisodeID: String?) {
            self.absItemID = absItemID
            self.absEpisodeID = absEpisodeID
        }
    }

    /// Lowercase UUID generated on the phone, so a retried upload cannot create a duplicate.
    public var id: String
    public var source: Source
    public var positionS: Double
    public var pressedAt: String
    public var captureS: Double?
    public var note: String?

    enum CodingKeys: String, CodingKey {
        case id, source, note
        case positionS = "position_s"
        case pressedAt = "pressed_at"
        case captureS = "capture_s"
    }

    public init(
        id: UUID = UUID(), itemID: String, episodeID: String?, position: Double, pressedAt: Date = Date(),
        capture: Double? = nil, note: String? = nil
    ) {
        self.id = id.uuidString.lowercased()
        self.source = Source(absItemID: itemID, absEpisodeID: episodeID)
        self.positionS = (position * 1000).rounded() / 1000
        self.pressedAt = SnipRequest.timestamp(pressedAt)
        self.captureS = capture
        self.note = note
    }

    static func timestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}

/// A snip as the server reports it. Mirrors the parts of `Snip` the app shows.
public struct SnipSummary: Decodable, Identifiable, Equatable, Sendable {
    public struct Media: Decodable, Equatable, Sendable {
        public let title: String?
        public let author: String?
        public let episodeTitle: String?

        enum CodingKeys: String, CodingKey {
            case title, author
            case episodeTitle = "episode_title"
        }
    }

    public let id: String
    public let status: String
    public let error: String?
    public let text: String?
    public let note: String?
    public let media: Media?
    public let positionS: Double
    public let startS: Double?
    public let endS: Double?

    enum CodingKeys: String, CodingKey {
        case id, status, error, text, note, media
        case positionS = "position_s"
        case startS = "start_s"
        case endS = "end_s"
    }

    public var isReady: Bool { status == "ready" }
    public var isFailed: Bool { status == "failed" }

    /// "Show · Episode" for podcasts, the book title otherwise.
    public var sourceLabel: String {
        [media?.title, media?.episodeTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct RawSnipList: Decodable {
    let snips: [SnipSummary]
}
