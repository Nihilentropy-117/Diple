import DipleCore
import Foundation

/// What was saved for one book or episode, so it can be played with no server in reach.
struct DownloadManifest: Codable, Identifiable, Equatable {
    let itemID: String
    let episodeID: String?
    let title: String
    let author: String
    let duration: Double
    let tracks: [ABSTrack]
    /// Fetched by the auto-downloader rather than by hand; only these are tidied away automatically.
    var auto: Bool = false
    /// Pinned items are never removed to make room.
    var pinned: Bool = false
    var downloadedAt: Date = Date()
    var bytes: Int64 = 0
    /// Episode publish date, so a show's downloads can be listed in order with no server.
    var publishedAt: Date? = nil

    var id: String { mediaKey(itemID: itemID, episodeID: episodeID) }

    func fileName(for track: ABSTrack) -> String {
        "\(track.index).\(track.ext)"
    }

    init(
        itemID: String, episodeID: String?, title: String, author: String, duration: Double, tracks: [ABSTrack],
        auto: Bool = false, publishedAt: Date? = nil
    ) {
        self.itemID = itemID
        self.episodeID = episodeID
        self.title = title
        self.author = author
        self.duration = duration
        self.tracks = tracks
        self.auto = auto
        self.publishedAt = publishedAt
    }

    // Tolerates manifests written before the newer fields existed.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try c.decode(String.self, forKey: .itemID)
        episodeID = try c.decodeIfPresent(String.self, forKey: .episodeID)
        title = try c.decode(String.self, forKey: .title)
        author = try c.decode(String.self, forKey: .author)
        duration = try c.decode(Double.self, forKey: .duration)
        tracks = try c.decode([ABSTrack].self, forKey: .tracks)
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto) ?? false
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        downloadedAt = try c.decodeIfPresent(Date.self, forKey: .downloadedAt) ?? Date()
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        publishedAt = try c.decodeIfPresent(Date.self, forKey: .publishedAt)
    }
}

/// Keeps byte-identical copies of Audiobookshelf's audio files on the phone. Because they are the
/// same files, a position means the same thing in a downloaded copy as in a streamed one.
@MainActor
final class Downloads: ObservableObject {
    @Published private(set) var manifests: [String: DownloadManifest] = [:]
    /// 0...1 per item while a download runs.
    @Published private(set) var progress: [String: Double] = [:]

    private let root: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = support.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Audio can be fetched again; keep it out of device backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        root = dir
        loadManifests()
    }

    private func folder(_ key: String) -> URL {
        root.appendingPathComponent(safePathName(key), isDirectory: true)
    }

    private func folderSize(_ dir: URL) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private func loadManifests() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var found: [String: DownloadManifest] = [:]
        for dir in dirs {
            let file = dir.appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: file), var m = try? JSONDecoder().decode(DownloadManifest.self, from: data) {
                if m.bytes == 0 { m.bytes = folderSize(dir) }
                found[m.id] = m
            } else {
                // A download that never finished: nothing can play it, so reclaim the space.
                try? FileManager.default.removeItem(at: dir)
            }
        }
        manifests = found
    }

    private func write(_ manifest: DownloadManifest) {
        let file = folder(manifest.id).appendingPathComponent("manifest.json")
        try? JSONEncoder().encode(manifest).write(to: file, options: .atomic)
    }

    var totalBytes: Int64 {
        manifests.values.reduce(0) { $0 + $1.bytes }
    }

    func isDownloaded(_ key: String) -> Bool {
        manifests[key] != nil
    }

    /// Downloaded episodes of one show, or the single manifest of a book.
    func manifests(forItem itemID: String) -> [DownloadManifest] {
        manifests.values.filter { $0.itemID == itemID }
    }

    /// Local tracks for an item, or nil unless every file is present.
    func localTracks(key: String) -> [PlayableTrack]? {
        guard let m = manifests[key], !m.tracks.isEmpty else { return nil }
        var out: [PlayableTrack] = []
        for t in m.tracks {
            let url = folder(key).appendingPathComponent(m.fileName(for: t))
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            out.append(PlayableTrack(track: t, url: url, headers: [:], isLocal: true))
        }
        return out
    }

    func download(_ manifest: DownloadManifest, from client: ABSClient) async throws {
        let key = manifest.id
        guard progress[key] == nil, manifests[key] == nil else { return }  // running or done
        progress[key] = 0
        defer { progress[key] = nil }

        let dir = folder(key)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let total = max(manifest.tracks.reduce(0) { $0 + $1.duration }, 1)
        var doneSeconds = 0.0

        do {
            for track in manifest.tracks {
                var request = URLRequest(url: try client.trackURL(track))
                for (name, value) in client.authHeaders {
                    request.setValue(value, forHTTPHeaderField: name)
                }
                let dest = dir.appendingPathComponent(manifest.fileName(for: track))
                let base = doneSeconds
                try await Downloads.fetch(request, to: dest) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.progress[key] != nil else { return }
                        self.progress[key] = (base + fraction * track.duration) / total
                    }
                }
                doneSeconds += track.duration
            }
            var done = manifest
            done.downloadedAt = Date()
            done.bytes = folderSize(dir)
            write(done)
            manifests[key] = done
        } catch {
            try? FileManager.default.removeItem(at: dir)
            AppLog.note("download", "\(key) failed: \(SnipTranscriber.describe(error))")
            throw error
        }
    }

    func remove(_ key: String) {
        try? FileManager.default.removeItem(at: folder(key))
        manifests[key] = nil
    }

    func setPinned(_ key: String, _ pinned: Bool) {
        guard var m = manifests[key] else { return }
        m.pinned = pinned
        // Pinning something the auto-downloader fetched makes it yours to keep.
        if pinned { m.auto = false }
        manifests[key] = m
        write(m)
    }

    private final class ObservationBox: @unchecked Sendable {
        var observation: NSKeyValueObservation?
    }

    nonisolated private static func fetch(
        _ request: URLRequest, to dest: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let box = ObservationBox()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: request) { tmp, response, error in
                box.observation = nil
                if let error {
                    cont.resume(throwing: APIError.transport(error.localizedDescription))
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard let tmp, (200..<300).contains(status) else {
                    cont.resume(throwing: APIError.http(status: status, message: "download failed"))
                    return
                }
                do {
                    try? FileManager.default.removeItem(at: dest)
                    // The temp file vanishes when this handler returns, so move it now.
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
            box.observation = task.progress.observe(\.fractionCompleted) { progress, _ in
                onProgress(progress.fractionCompleted)
            }
            task.resume()
        }
    }
}
