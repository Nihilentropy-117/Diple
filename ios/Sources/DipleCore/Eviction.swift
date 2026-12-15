import Foundation

/// One downloaded book or episode, as the size-cap logic sees it.
public struct CacheEntry: Equatable, Sendable {
    public let key: String
    public let bytes: Int64
    public let finished: Bool
    public let lastPlayed: Date?
    public let downloadedAt: Date
    /// Playing now, pinned, or holding a snip still waiting to be transcribed: never removed automatically.
    public let protected: Bool

    public init(key: String, bytes: Int64, finished: Bool, lastPlayed: Date?, downloadedAt: Date, protected: Bool) {
        self.key = key
        self.bytes = bytes
        self.finished = finished
        self.lastPlayed = lastPlayed
        self.downloadedAt = downloadedAt
        self.protected = protected
    }
}

public enum Eviction {
    /// Keys to delete, in order, to bring the cache under `capBytes`.
    ///
    /// Finished items go first, oldest download first. Then unfinished ones, least recently played
    /// first (never-played items count as oldest). Protected items are skipped even if that leaves
    /// the cache over the cap.
    public static func plan(_ entries: [CacheEntry], capBytes: Int64?) -> [String] {
        guard let cap = capBytes, cap > 0 else { return [] }
        var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > cap else { return [] }

        let removable = entries.filter { !$0.protected }
        let finished = removable.filter(\.finished).sorted { $0.downloadedAt < $1.downloadedAt }
        let unfinished = removable.filter { !$0.finished }.sorted {
            let (l, r) = ($0.lastPlayed ?? $0.downloadedAt, $1.lastPlayed ?? $1.downloadedAt)
            return l < r
        }
        var out: [String] = []
        for entry in finished + unfinished where total > cap {
            out.append(entry.key)
            total -= entry.bytes
        }
        return out
    }

    /// Which of a show's downloaded episodes the auto-downloader should fetch and drop.
    ///
    /// `episodes` is newest first. The newest `keep` playable ones are wanted; anything older that
    /// the auto-downloader fetched earlier is dropped, unless it is protected.
    public static func autoDownloadPlan(
        episodes: [String], keep: Int, downloaded: Set<String>, autoDownloaded: Set<String>, protected: Set<String>
    ) -> (fetch: [String], drop: [String]) {
        let wanted = Array(episodes.prefix(max(0, keep)))
        let fetch = wanted.filter { !downloaded.contains($0) }
        let drop = episodes.dropFirst(max(0, keep)).filter { autoDownloaded.contains($0) && !protected.contains($0) }
        return (fetch, Array(drop))
    }
}
