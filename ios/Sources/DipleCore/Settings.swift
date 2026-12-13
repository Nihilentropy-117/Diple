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

    public init() {}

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
