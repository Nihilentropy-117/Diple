import Foundation

/// Conversions between an item's timeline (what Audiobookshelf and the snip service use) and a
/// position inside one of its audio files (what the audio player uses).
public enum TrackMath {
    /// The track containing `position` and the offset into it. Positions past the end land in the last track.
    public static func locate(_ position: Double, in tracks: [ABSTrack]) -> (index: Int, offset: Double)? {
        guard !tracks.isEmpty else { return nil }
        let p = max(0, position)
        var chosen = 0
        for (i, t) in tracks.enumerated() where t.startOffset <= p {
            chosen = i
        }
        let t = tracks[chosen]
        let offset = t.duration > 0 ? min(p - t.startOffset, t.duration) : p - t.startOffset
        return (chosen, max(0, offset))
    }

    public static func position(trackIndex: Int, offset: Double, in tracks: [ABSTrack]) -> Double {
        guard tracks.indices.contains(trackIndex) else { return max(0, offset) }
        return tracks[trackIndex].startOffset + max(0, offset)
    }

    public static func totalDuration(_ tracks: [ABSTrack]) -> Double {
        tracks.map { $0.startOffset + $0.duration }.max() ?? 0
    }
}

public func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}
