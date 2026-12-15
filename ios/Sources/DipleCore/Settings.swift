import Foundation

/// Everything the user configures, minus the two tokens (those live in the keychain).
public struct AppSettings: Codable, Equatable, Sendable {
    public var absAddress: String = ""
    public var dipleAddress: String = ""
    /// Seconds before the press a snip should reach back. nil uses the server's default.
    public var captureSeconds: Double? = nil
    public var trigger: SnipTrigger = .doubleNext
    public var pressWindow: Double = 0.8
    public var skipForward: Double = 30
    public var skipBackward: Double = 15
    public var playbackRate: Double = 1.0
    public var chime: Bool = true
    /// After each snip, pause and listen for a spoken note.
    public var dictateNote: Bool = false
    public var bookSort: BookSort = .title
    public var podcastSort: PodcastSort = .title
    public var episodeSort: EpisodeSort = .newest
    public var booksDownloadedOnly: Bool = false
    public var podcastsDownloadedOnly: Bool = false
    /// Show author and series groups as folders to open, rather than as headed sections.
    public var groupsAsFolders: Bool = false
    /// Shows whose new episodes download on their own.
    public var autoDownloadShows: [String] = []
    /// How many of each show's newest episodes the auto-downloader keeps.
    public var autoKeepCount: Int = 3
    /// Download cache limit in gigabytes. nil means no limit.
    public var cacheCapGB: Double? = nil
    public var theme: AppTheme = .system
    /// What turns a snip's audio into words.
    public var transcription: SnipTranscription = .server
    /// An OpenAI-compatible speech-to-text server, for `SnipTranscription.openAI`. Its key lives in the keychain.
    public var openAIAddress: String = ""
    public var openAIModel: String = "whisper-1"

    public init() {}

    public var cacheCapBytes: Int64? { cacheCapGB.map { Int64($0 * 1_000_000_000) } }

    public var absURL: URL? { normalizeServerURL(absAddress) }
    public var dipleURL: URL? { normalizeServerURL(dipleAddress) }

    // Decoding tolerates settings saved by an older build that lacked some keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        absAddress = try c.decodeIfPresent(String.self, forKey: .absAddress) ?? d.absAddress
        dipleAddress = try c.decodeIfPresent(String.self, forKey: .dipleAddress) ?? d.dipleAddress
        captureSeconds = try c.decodeIfPresent(Double.self, forKey: .captureSeconds)
        trigger = (try? c.decodeIfPresent(SnipTrigger.self, forKey: .trigger)) ?? d.trigger
        pressWindow = try c.decodeIfPresent(Double.self, forKey: .pressWindow) ?? d.pressWindow
        skipForward = try c.decodeIfPresent(Double.self, forKey: .skipForward) ?? d.skipForward
        skipBackward = try c.decodeIfPresent(Double.self, forKey: .skipBackward) ?? d.skipBackward
        playbackRate = try c.decodeIfPresent(Double.self, forKey: .playbackRate) ?? d.playbackRate
        chime = try c.decodeIfPresent(Bool.self, forKey: .chime) ?? d.chime
        dictateNote = try c.decodeIfPresent(Bool.self, forKey: .dictateNote) ?? d.dictateNote
        bookSort = (try? c.decodeIfPresent(BookSort.self, forKey: .bookSort)) ?? d.bookSort
        podcastSort = (try? c.decodeIfPresent(PodcastSort.self, forKey: .podcastSort)) ?? d.podcastSort
        episodeSort = (try? c.decodeIfPresent(EpisodeSort.self, forKey: .episodeSort)) ?? d.episodeSort
        booksDownloadedOnly = try c.decodeIfPresent(Bool.self, forKey: .booksDownloadedOnly) ?? false
        podcastsDownloadedOnly = try c.decodeIfPresent(Bool.self, forKey: .podcastsDownloadedOnly) ?? false
        groupsAsFolders = try c.decodeIfPresent(Bool.self, forKey: .groupsAsFolders) ?? false
        autoDownloadShows = try c.decodeIfPresent([String].self, forKey: .autoDownloadShows) ?? []
        autoKeepCount = try c.decodeIfPresent(Int.self, forKey: .autoKeepCount) ?? d.autoKeepCount
        cacheCapGB = try c.decodeIfPresent(Double.self, forKey: .cacheCapGB)
        theme = (try? c.decodeIfPresent(AppTheme.self, forKey: .theme)) ?? d.theme
        transcription = (try? c.decodeIfPresent(SnipTranscription.self, forKey: .transcription)) ?? d.transcription
        openAIAddress = try c.decodeIfPresent(String.self, forKey: .openAIAddress) ?? d.openAIAddress
        openAIModel = try c.decodeIfPresent(String.self, forKey: .openAIModel) ?? d.openAIModel
    }
}

/// Who transcribes the audio around a press. Every choice but `server` does it from the phone, which
/// then sends the words along with the snip; the Diple server still snaps and cuts the clip.
public enum SnipTranscription: String, Codable, CaseIterable, Sendable {
    /// Apple's long-form on-device model (iOS 26 and later).
    case localHigh
    /// Apple's older on-device dictation recognizer.
    case localLow
    /// The Diple server's own speech-to-text.
    case server
    /// An OpenAI-compatible endpoint the phone calls itself.
    case openAI

    public var label: String {
        switch self {
        case .localHigh: return "Local (high quality)"
        case .localLow: return "Local (low quality)"
        case .server: return "Remote (Diple server)"
        case .openAI: return "Remote (OpenAI server)"
        }
    }

    /// True when the phone makes the transcript, on its own or by asking another server.
    public var isFromPhone: Bool { self != .server }
}

/// The app's look. Colors and effects for each live in the app target.
public enum AppTheme: String, Codable, CaseIterable, Sendable {
    case system, cyber, retro

    public var label: String {
        switch self {
        case .system: return "Standard"
        case .cyber: return "Cyber / Glitchpunk"
        case .retro: return "Retro PC"
        }
    }
}

/// Where playback stopped on this device, and when, so it can be weighed against the server's copy.
public struct LocalPosition: Codable, Equatable, Sendable {
    public var position: Double
    public var savedAt: Date

    public init(position: Double, savedAt: Date = Date()) {
        self.position = position
        self.savedAt = savedAt
    }
}

/// Pick the resume point: whichever of this device and the server heard the item most recently.
public func resumePosition(local: LocalPosition?, server: ABSProgress?) -> Double {
    switch (local, server) {
    case (nil, nil):
        return 0
    case (let l?, nil):
        return l.position
    case (nil, let s?):
        return s.isFinished ? 0 : s.currentTime
    case (let l?, let s?):
        guard let serverTime = s.lastUpdate else { return l.position }
        if serverTime > l.savedAt {
            return s.isFinished ? 0 : s.currentTime
        }
        return l.position
    }
}

/// Stable key for one playable thing: a book, or one episode of a podcast.
public func mediaKey(itemID: String, episodeID: String?) -> String {
    episodeID.map { "\(itemID)_\($0)" } ?? itemID
}
