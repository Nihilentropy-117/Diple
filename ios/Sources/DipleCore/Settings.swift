import Foundation

/// Everything the user configures, minus the two tokens (those live in the keychain).
public struct AppSettings: Codable, Equatable, Sendable {
    public var absAddress: String = ""
    /// Seconds before the press a snip should reach back. nil uses the default, 45.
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
    /// How the Snips screen is arranged.
    public var snipSort: SnipSort = .newest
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
    /// Let a snip fetch a whole audio file from Audiobookshelf over cellular data when iOS cannot
    /// cut it in place. Off, such a snip waits for Wi-Fi.
    public var wholeFileOnCellular: Bool = false
    /// What turns a snip's audio into words.
    public var transcription: SnipTranscription = .localHigh
    /// An OpenAI-compatible speech-to-text server, for `SnipTranscription.openAI`. Its key lives in the keychain.
    public var openAIAddress: String = AppSettings.defaultOpenAIAddress
    public var openAIModel: String = AppSettings.defaultOpenAIModel

    /// Where audio goes until the user names a server of their own.
    public static let defaultOpenAIAddress = "https://openrouter.ai/api/v1"
    public static let defaultOpenAIModel = "openai/whisper-large-v3-turbo"

    public init() {}

    public var cacheCapBytes: Int64? { cacheCapGB.map { Int64($0 * 1_000_000_000) } }

    public var absURL: URL? { normalizeServerURL(absAddress) }

    // Decoding tolerates settings saved by an older build that lacked some keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        absAddress = try c.decodeIfPresent(String.self, forKey: .absAddress) ?? d.absAddress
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
        snipSort = (try? c.decodeIfPresent(SnipSort.self, forKey: .snipSort)) ?? d.snipSort
        booksDownloadedOnly = try c.decodeIfPresent(Bool.self, forKey: .booksDownloadedOnly) ?? false
        podcastsDownloadedOnly = try c.decodeIfPresent(Bool.self, forKey: .podcastsDownloadedOnly) ?? false
        groupsAsFolders = try c.decodeIfPresent(Bool.self, forKey: .groupsAsFolders) ?? false
        autoDownloadShows = try c.decodeIfPresent([String].self, forKey: .autoDownloadShows) ?? []
        autoKeepCount = try c.decodeIfPresent(Int.self, forKey: .autoKeepCount) ?? d.autoKeepCount
        cacheCapGB = try c.decodeIfPresent(Double.self, forKey: .cacheCapGB)
        theme = (try? c.decodeIfPresent(AppTheme.self, forKey: .theme)) ?? d.theme
        wholeFileOnCellular = try c.decodeIfPresent(Bool.self, forKey: .wholeFileOnCellular) ?? d.wholeFileOnCellular
        transcription = (try? c.decodeIfPresent(SnipTranscription.self, forKey: .transcription)) ?? d.transcription
        // Earlier builds saved an empty address and "whisper-1" before the user had typed anything.
        let address = (try c.decodeIfPresent(String.self, forKey: .openAIAddress) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (try c.decodeIfPresent(String.self, forKey: .openAIModel) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        openAIAddress = address.isEmpty ? d.openAIAddress : address
        openAIModel = name.isEmpty || (address.isEmpty && name == "whisper-1") ? d.openAIModel : name
    }
}

/// What turns the audio around a press into words. The phone always does it, on its own or by
/// sending that audio to a speech-to-text server of the listener's choosing.
public enum SnipTranscription: String, Codable, CaseIterable, Sendable {
    /// Apple's long-form on-device model (iOS 26 and later).
    case localHigh
    /// Apple's older on-device dictation recognizer.
    case localLow
    /// An OpenAI-compatible endpoint the phone calls.
    case openAI

    public var label: String {
        switch self {
        case .localHigh: return "On this iPhone (high quality)"
        case .localLow: return "On this iPhone (low quality)"
        case .openAI: return "OpenAI-compatible server"
        }
    }
}

/// The app's look. Colors and effects for each live in the app target. The raw values are what
/// settings files hold; the names on screen are nods to where each look comes from.
public enum AppTheme: String, Codable, CaseIterable, Sendable {
    case system, cyber, retro

    public var label: String {
        switch self {
        case .system: return "Cupertino"
        case .cyber: return "Tokyo"
        case .retro: return "Chicago"
        }
    }
}

/// Where playback stopped on this device, and when, so it can be weighed against Audiobookshelf's copy.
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

/// An id as part of a file or folder name: anything but letters, digits, "-" and "_" becomes "_".
/// Ids come from the server, and a name such as "../.." must stay one name. UUIDs and
/// Audiobookshelf ids pass unchanged.
public func safePathName(_ id: String) -> String {
    JSONFile.safeName(id)
}

/// Stable key for one playable thing: a book, or one episode of a podcast.
public func mediaKey(itemID: String, episodeID: String?) -> String {
    episodeID.map { "\(itemID)_\($0)" } ?? itemID
}
