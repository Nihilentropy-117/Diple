import Foundation

/// Decides when a spoken note is over. Time is passed in, so the logic is testable without a clock.
///
/// Listening stops when the speaker has gone quiet after saying something, when nothing was said at
/// all, or at a hard limit.
public struct DictationEndpointer: Sendable {
    /// Quiet time after the last heard word that ends the note.
    public var silence: TimeInterval
    /// How long to wait for a first word before giving up.
    public var noSpeech: TimeInterval
    /// Longest note, however much is still being said.
    public var maxLength: TimeInterval

    private var startedAt: TimeInterval?
    private var lastHeardAt: TimeInterval?

    public init(silence: TimeInterval = 2.0, noSpeech: TimeInterval = 5.0, maxLength: TimeInterval = 30.0) {
        self.silence = silence
        self.noSpeech = noSpeech
        self.maxLength = maxLength
    }

    public mutating func start(at now: TimeInterval) {
        startedAt = now
        lastHeardAt = nil
    }

    /// Call whenever the recognizer reports new words.
    public mutating func heard(at now: TimeInterval) {
        lastHeardAt = now
    }

    public var hasHeardSpeech: Bool { lastHeardAt != nil }

    public func shouldStop(at now: TimeInterval) -> Bool {
        guard let startedAt else { return false }
        if now - startedAt >= maxLength { return true }
        if let lastHeardAt { return now - lastHeardAt >= silence }
        return now - startedAt >= noSpeech
    }
}
