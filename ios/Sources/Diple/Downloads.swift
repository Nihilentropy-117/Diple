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

    var id: String { mediaKey(itemID: itemID, episodeID: episodeID) }

    func fileName(for track: ABSTrack) -> String {
        "\(track.index).\(track.ext)"
    }
}

/// Keeps byte-identical copies of the server's audio files on the phone. Because they are the same
/// files the server holds, a position in a downloaded copy means the same thing to the snip service.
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
        root.appendingPathComponent(key, isDirectory: true)
    }

    private func loadManifests() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var found: [String: DownloadManifest] = [:]
        for dir in dirs {
            let file = dir.appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: file), let m = try? JSONDecoder().decode(DownloadManifest.self, from: data) {
                found[m.id] = m
            }
        }
        manifests = found
    }

    func isDownloaded(_ key: String) -> Bool {
        manifests[key] != nil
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
        guard progress[key] == nil else { return }  // already running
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
                        self?.progress[key] = (base + fraction * track.duration) / total
                    }
                }
                doneSeconds += track.duration
            }
            try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
            manifests[key] = manifest
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    func remove(_ key: String) {
        try? FileManager.default.removeItem(at: folder(key))
        manifests[key] = nil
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
