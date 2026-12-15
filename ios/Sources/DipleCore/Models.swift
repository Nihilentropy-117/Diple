import Foundation

// MARK: - Audiobookshelf

public struct ABSLibrary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mediaType: String

    public init(id: String, name: String, mediaType: String) {
        self.id = id
        self.name = name
        self.mediaType = mediaType
    }

    public var isPodcast: Bool { mediaType == "podcast" }
}

public struct ABSItemSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let mediaType: String
    public let title: String
    public let author: String
    /// "Last, First" when the server provides it; used only for sorting.
    public let authorSort: String?
    public let duration: Double?
    public let episodeCount: Int?
    public let seriesName: String?
    public let seriesSequence: Double?
    public let addedAt: Date?
    public let updatedAt: Date?

    public init(
        id: String, mediaType: String, title: String, author: String, authorSort: String? = nil, duration: Double? = nil,
        episodeCount: Int? = nil, seriesName: String? = nil, seriesSequence: Double? = nil, addedAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.mediaType = mediaType
        self.title = title
        self.author = author
        self.authorSort = authorSort
        self.duration = duration
        self.episodeCount = episodeCount
        self.seriesName = seriesName
        self.seriesSequence = seriesSequence
        self.addedAt = addedAt
        self.updatedAt = updatedAt
    }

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

public struct ABSEpisode: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let publishedAt: Date?
    public let duration: Double?
    /// nil when the episode has not been downloaded to the server.
    public let track: ABSTrack?

    public init(id: String, title: String, publishedAt: Date?, duration: Double?, track: ABSTrack?) {
        self.id = id
        self.title = title
        self.publishedAt = publishedAt
        self.duration = duration
        self.track = track
    }
}

/// A named stretch of a book's timeline.
public struct ABSChapter: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let title: String

    public init(start: Double, end: Double, title: String) {
        self.start = start
        self.end = end
        self.title = title
    }
}

public struct ABSItemDetail: Codable, Equatable, Sendable {
    public let id: String
    public let mediaType: String
    public let title: String
    public let author: String
    public let duration: Double
    /// Book audio files in play order. Empty for podcasts.
    public let tracks: [ABSTrack]
    /// Podcast episodes, newest first. Empty for books.
    public let episodes: [ABSEpisode]
    /// Book chapters in order. Empty for podcasts and for books without chapter marks.
    public let chapters: [ABSChapter]

    public init(
        id: String, mediaType: String, title: String, author: String, duration: Double, tracks: [ABSTrack],
        episodes: [ABSEpisode], chapters: [ABSChapter] = []
    ) {
        self.id = id
        self.mediaType = mediaType
        self.title = title
        self.author = author
        self.duration = duration
        self.tracks = tracks
        self.episodes = episodes
        self.chapters = chapters
    }

    // Details saved by a build that predates chapters still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        mediaType = try c.decode(String.self, forKey: .mediaType)
        title = try c.decode(String.self, forKey: .title)
        author = try c.decode(String.self, forKey: .author)
        duration = try c.decode(Double.self, forKey: .duration)
        tracks = try c.decode([ABSTrack].self, forKey: .tracks)
        episodes = try c.decode([ABSEpisode].self, forKey: .episodes)
        chapters = try c.decodeIfPresent([ABSChapter].self, forKey: .chapters) ?? []
    }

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
    let authorNameLF: String?
    let author: String?
    /// Present in list responses, e.g. "The Expanse #3".
    let seriesName: String?
}

struct RawFileMeta: Decodable {
    let filename: String?
    let ext: String?
}

/// Decodes a list, leaving out entries that do not fit instead of failing the whole payload.
struct Lossy<T: Decodable>: Decodable {
    private struct Anything: Decodable {
        init(from decoder: Decoder) throws {}
    }

    let items: [T]

    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        var out: [T] = []
        while !list.isAtEnd {
            if let item = try? list.decode(T.self) {
                out.append(item)
            } else {
                _ = try list.decode(Anything.self)
            }
        }
        items = out
    }
}

extension KeyedDecodingContainer {
    /// The value when it is there and of the right kind, nil otherwise. Never throws.
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// A string that some versions send as a number.
    func lenientString(_ key: Key) -> String? {
        if let text = lenient(String.self, key) { return text }
        if let number = lenient(Int.self, key) { return String(number) }
        return nil
    }

    func lenientList<T: Decodable>(_ type: T.Type, _ key: Key) -> [T]? {
        lenient(Lossy<T>.self, key)?.items
    }
}

struct RawTrack: Decodable {
    let index: Int?
    let startOffset: Double?
    let duration: Double?
    let contentUrl: String?
    /// A track is its audio file with a few fields added, so the file's id rides along.
    let ino: String?
    let mimeType: String?
    let metadata: RawFileMeta?

    enum CodingKeys: String, CodingKey {
        case index, startOffset, duration, contentUrl, ino, mimeType, metadata
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = c.lenient(Int.self, .index)
        startOffset = c.lenient(Double.self, .startOffset)
        duration = c.lenient(Double.self, .duration)
        contentUrl = c.lenient(String.self, .contentUrl)
        ino = c.lenientString(.ino)
        mimeType = c.lenient(String.self, .mimeType)
        metadata = c.lenient(RawFileMeta.self, .metadata)
    }
}

struct RawAudioFile: Decodable {
    let index: Int?
    let ino: String?
    let duration: Double?
    let mimeType: String?
    let metadata: RawFileMeta?
    /// Files the listener left out of the book in Audiobookshelf.
    let exclude: Bool?

    enum CodingKeys: String, CodingKey {
        case index, ino, duration, mimeType, metadata, exclude
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = c.lenient(Int.self, .index)
        ino = c.lenientString(.ino)
        duration = c.lenient(Double.self, .duration)
        mimeType = c.lenient(String.self, .mimeType)
        metadata = c.lenient(RawFileMeta.self, .metadata)
        exclude = c.lenient(Bool.self, .exclude)
    }
}

struct RawEpisode: Decodable {
    let id: String
    let title: String?
    let publishedAt: Double?
    let duration: Double?
    let audioTrack: RawTrack?
    let audioFile: RawAudioFile?
}

struct RawChapter: Decodable {
    let start: Double?
    let end: Double?
    let title: String?
}

struct RawMedia: Decodable {
    let metadata: RawMetadata?
    let duration: Double?
    let numEpisodes: Int?
    let tracks: [RawTrack]?
    /// A book's audio files. The track list is built from these when the server sends none.
    let audioFiles: [RawAudioFile]?
    let episodes: [RawEpisode]?
    let chapters: [RawChapter]?

    enum CodingKeys: String, CodingKey {
        case metadata, duration, numEpisodes, tracks, audioFiles, episodes, chapters
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        metadata = c.lenient(RawMetadata.self, .metadata)
        duration = c.lenient(Double.self, .duration)
        numEpisodes = c.lenient(Int.self, .numEpisodes)
        tracks = c.lenientList(RawTrack.self, .tracks)
        audioFiles = c.lenientList(RawAudioFile.self, .audioFiles)
        episodes = c.lenientList(RawEpisode.self, .episodes)
        chapters = c.lenientList(RawChapter.self, .chapters)
    }
}

struct RawItem: Decodable {
    let id: String
    let mediaType: String?
    let addedAt: Double?
    let updatedAt: Double?
    let media: RawMedia?
}

/// Split Audiobookshelf's "Name #3" series label. Only the first series is used when a book has several.
public func parseSeries(_ label: String?) -> (name: String, sequence: Double?)? {
    guard let first = label?.split(separator: ",").first.map({ $0.trimmingCharacters(in: .whitespaces) }), !first.isEmpty
    else { return nil }
    if let hash = first.range(of: " #", options: .backwards) {
        let name = String(first[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces)
        let seq = Double(first[hash.upperBound...].trimmingCharacters(in: .whitespaces))
        if !name.isEmpty { return (name, seq) }
    }
    return (first, nil)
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
    /// `itemID` lets a track that came without its address be found through its audio file.
    init?(raw: RawTrack, fallbackIndex: Int, itemID: String? = nil) {
        var address = raw.contentUrl ?? ""
        if address.isEmpty, let itemID, let ino = raw.ino, !ino.isEmpty {
            address = "/api/items/\(itemID)/file/\(ino)"
        }
        guard !address.isEmpty else { return nil }
        let url = address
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
        let series = parseSeries(meta?.seriesName)
        self.init(
            id: raw.id,
            mediaType: raw.mediaType ?? "book",
            title: meta?.title ?? "Untitled",
            author: meta?.authorName ?? meta?.author ?? "",
            authorSort: meta?.authorNameLF,
            duration: raw.media?.duration,
            episodeCount: raw.media?.numEpisodes,
            seriesName: series?.name,
            seriesSequence: series?.sequence,
            addedAt: raw.addedAt.map { Date(timeIntervalSince1970: $0 / 1000) },
            updatedAt: raw.updatedAt.map { Date(timeIntervalSince1970: $0 / 1000) }
        )
    }
}

extension ABSItemDetail {
    init(raw: RawItem) {
        let meta = raw.media?.metadata
        let itemID = raw.id
        var tracks = (raw.media?.tracks ?? []).enumerated()
            .compactMap { ABSTrack(raw: $0.element, fallbackIndex: $0.offset + 1, itemID: itemID) }
            .sorted { $0.startOffset < $1.startOffset }
        if tracks.isEmpty {
            // No usable track list: the audio files in order are the same thing.
            let files = (raw.media?.audioFiles ?? [])
                .filter { $0.exclude != true && !($0.ino ?? "").isEmpty }
                .enumerated()
                .sorted { ($0.element.index ?? $0.offset + 1, $0.offset) < ($1.element.index ?? $1.offset + 1, $1.offset) }
                .map(\.element)
            var at = 0.0
            for (n, file) in files.enumerated() {
                tracks.append(
                    ABSTrack(
                        index: file.index ?? n + 1, startOffset: at, duration: file.duration ?? 0,
                        contentUrl: "/api/items/\(itemID)/file/\(file.ino ?? "")", mimeType: file.mimeType,
                        ext: fileExtension(meta: file.metadata, mime: file.mimeType)))
                at += file.duration ?? 0
            }
        }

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

        let chapters: [ABSChapter] = (raw.media?.chapters ?? []).enumerated()
            .compactMap { n, ch in
                guard let start = ch.start else { return nil }
                let title = ch.title?.trimmingCharacters(in: .whitespaces) ?? ""
                return ABSChapter(start: start, end: ch.end ?? start, title: title.isEmpty ? "Chapter \(n + 1)" : title)
            }
            .sorted { $0.start < $1.start }

        self.init(
            id: raw.id,
            mediaType: raw.mediaType ?? "book",
            title: meta?.title ?? "Untitled",
            author: meta?.authorName ?? meta?.author ?? "",
            duration: raw.media?.duration ?? tracks.reduce(0) { $0 + $1.duration },
            tracks: tracks,
            episodes: episodes,
            chapters: chapters)
    }
}

// MARK: - Snips

/// What a press of the snip button records: which item, where in it, and when.
public struct SnipRequest: Codable, Equatable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public var absItemID: String
        public var absEpisodeID: String?

        enum CodingKeys: String, CodingKey {
            case absItemID = "abs_item_id"
            case absEpisodeID = "abs_episode_id"
        }

        // Snips kept from before the app stood alone may carry no item id.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            absItemID = try c.decodeIfPresent(String.self, forKey: .absItemID) ?? ""
            absEpisodeID = try c.decodeIfPresent(String.self, forKey: .absEpisodeID)
        }

        public init(absItemID: String, absEpisodeID: String?) {
            self.absItemID = absItemID
            self.absEpisodeID = absEpisodeID
        }
    }

    /// Lowercase UUID generated at the press.
    public var id: String
    public var source: Source
    public var positionS: Double
    public var pressedAt: String
    public var captureS: Double?
    public var note: String?
    /// The words around the press, once they have been transcribed.
    public var window: Window?

    /// A transcript of one stretch of audio. Times are seconds on the audio file's timeline.
    public struct Window: Codable, Equatable, Sendable {
        public var startS: Double
        public var endS: Double
        public var language: String?
        public var words: [TranscriptWord]

        enum CodingKeys: String, CodingKey {
            case language, words
            case startS = "start_s"
            case endS = "end_s"
        }

        public init(startS: Double, endS: Double, language: String? = nil, words: [TranscriptWord]) {
            self.startS = startS
            self.endS = endS
            self.language = language
            self.words = words
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, source, note, window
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

/// A snip as the lists show it: everything but the transcript window.
public struct SnipSummary: Codable, Identifiable, Equatable, Sendable {
    public struct Media: Codable, Equatable, Sendable {
        public let title: String?
        public let author: String?
        public let episodeTitle: String?

        enum CodingKeys: String, CodingKey {
            case title, author
            case episodeTitle = "episode_title"
        }

        public init(title: String?, author: String?, episodeTitle: String?) {
            self.title = title
            self.author = author
            self.episodeTitle = episodeTitle
        }
    }

    /// Where the snip's audio file sits in its item.
    public struct File: Codable, Equatable, Sendable {
        /// Where the snip's audio file starts on the item's timeline. 0 for single-file items.
        public let trackStartS: Double?

        enum CodingKeys: String, CodingKey {
            case trackStartS = "track_start_s"
        }

        public init(trackStartS: Double?) {
            self.trackStartS = trackStartS
        }
    }

    public let id: String
    /// `pending` from the press, `processing` while the audio is cut and transcribed, then `ready` or `failed`.
    public var status: String
    public var error: String?
    public var text: String?
    public var note: String?
    public var media: Media?
    public let positionS: Double
    public var startS: Double?
    public var endS: Double?
    public var reviewedAt: String?
    public var textEdited: Bool?
    public let createdAt: String?
    /// Changes whenever the snip is saved.
    public var updatedAt: String?
    public var file: File?
    /// Which Audiobookshelf item the snip came from.
    public let source: SnipRequest.Source?
    /// Seconds before the press the snip aims to cover. nil means the default.
    public var captureS: Double?

    enum CodingKeys: String, CodingKey {
        case id, status, error, text, note, media, file, source
        case positionS = "position_s"
        case startS = "start_s"
        case endS = "end_s"
        case reviewedAt = "reviewed_at"
        case textEdited = "text_edited"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case captureS = "capture_s"
    }

    /// A snip as it stands the moment the button is pressed: nothing cut or transcribed yet.
    public init(pressed request: SnipRequest, media: Media?) {
        id = request.id
        status = "pending"
        error = nil
        text = nil
        note = request.note
        self.media = media
        positionS = request.positionS
        startS = nil
        endS = nil
        reviewedAt = nil
        textEdited = nil
        createdAt = request.pressedAt
        updatedAt = request.pressedAt
        file = nil
        source = request.source
        captureS = request.captureS
    }

    public var isReviewed: Bool { reviewedAt != nil }

    /// Where the snip starts on the item's timeline. `startS` counts from the start of one audio
    /// file, so a multi-file book needs that file's offset added. Before processing, the press stands in.
    public var itemStartS: Double {
        guard let startS else { return positionS }
        return (file?.trackStartS ?? 0) + startS
    }

    /// Where the snip ends on the item's timeline, once it has been cut.
    public var itemEndS: Double? {
        endS.map { (file?.trackStartS ?? 0) + $0 }
    }

    public var isReady: Bool { status == "ready" }
    public var isFailed: Bool { status == "failed" }

    /// "Show · Episode" for podcasts, the book title otherwise.
    public var sourceLabel: String {
        [media?.title, media?.episodeTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// One transcribed word; times are seconds on the audio file's timeline.
public struct TranscriptWord: Codable, Equatable, Sendable {
    public let w: String
    public let s: Double
    public let e: Double

    public init(w: String, s: Double, e: Double) {
        self.w = w
        self.s = s
        self.e = e
    }
}

/// A snip with everything the review screen needs.
public struct SnipDetail: Codable, Identifiable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public let startS: Double
        public let endS: Double
        public var words: [TranscriptWord]

        enum CodingKeys: String, CodingKey {
            case words
            case startS = "start_s"
            case endS = "end_s"
        }

        public init(startS: Double, endS: Double, words: [TranscriptWord]) {
            self.startS = startS
            self.endS = endS
            self.words = words
        }
    }

    public struct File: Codable, Equatable, Sendable {
        /// Length of the audio file the snip was cut from. 0 when it is not known.
        public let durationS: Double
        /// The press, on that file's timeline.
        public let offsetS: Double

        enum CodingKeys: String, CodingKey {
            case durationS = "duration_s"
            case offsetS = "offset_s"
        }

        public init(durationS: Double, offsetS: Double) {
            self.durationS = durationS
            self.offsetS = offsetS
        }
    }

    /// Where and when the snip was made: the part of its list row that nothing else records.
    /// Kept with the snip itself so the row can be rebuilt whole if the list is ever lost.
    public struct Origin: Codable, Equatable, Sendable {
        public var source: SnipRequest.Source?
        /// The press, on the item's timeline.
        public var positionS: Double
        public var createdAt: String?
        /// Where the snip's audio file starts on the item's timeline.
        public var trackStartS: Double?
        public var captureS: Double?

        enum CodingKeys: String, CodingKey {
            case source
            case positionS = "position_s"
            case createdAt = "created_at"
            case trackStartS = "track_start_s"
            case captureS = "capture_s"
        }

        public init(row: SnipSummary) {
            source = row.source
            positionS = row.positionS
            createdAt = row.createdAt
            trackStartS = row.file?.trackStartS
            captureS = row.captureS
        }
    }

    public let id: String
    public var status: String
    public var error: String?
    public var text: String?
    public var note: String?
    public var media: SnipSummary.Media?
    public var startS: Double?
    public var endS: Double?
    public var window: Window?
    public var file: File?
    public var reviewedAt: String?
    public var textEdited: Bool?
    public var updatedAt: String?
    /// Filled in by the store whenever the snip is saved. nil in files from before it was kept.
    public var origin: Origin?

    enum CodingKeys: String, CodingKey {
        case id, status, error, text, note, media, window, file, origin
        case startS = "start_s"
        case endS = "end_s"
        case reviewedAt = "reviewed_at"
        case textEdited = "text_edited"
        case updatedAt = "updated_at"
    }

    /// What is known of a snip from its list row alone: no transcript window.
    public init(row: SnipSummary) {
        id = row.id
        status = row.status
        error = row.error
        text = row.text
        note = row.note
        media = row.media
        startS = row.startS
        endS = row.endS
        window = nil
        file = nil
        reviewedAt = row.reviewedAt
        textEdited = row.textEdited
        updatedAt = row.updatedAt
        origin = Origin(row: row)
    }

    public var isReady: Bool { status == "ready" }
    public var isFailed: Bool { status == "failed" }
    public var isBusy: Bool { status == "pending" || status == "processing" }
}

/// Changes made when a snip is reviewed. nil fields are left as they are.
public struct SnipUpdate: Codable, Equatable, Sendable {
    public var startS: Double?
    public var endS: Double?
    public var text: String?
    public var reviewed: Bool?
    /// nil leaves the note alone. An empty string clears it.
    public var note: String?

    enum CodingKeys: String, CodingKey {
        case text, reviewed, note
        case startS = "start_s"
        case endS = "end_s"
    }

    public init(startS: Double? = nil, endS: Double? = nil, text: String? = nil, reviewed: Bool? = nil, note: String? = nil) {
        self.startS = startS
        self.endS = endS
        self.text = text
        self.reviewed = reviewed
        self.note = note
    }
}
