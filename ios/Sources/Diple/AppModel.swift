import Combine
import DipleCore
import Foundation
import Network

/// App-wide state: settings, server clients, the snip queue, and the glue between player and servers.
@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            if let data = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(data, forKey: Self.settingsKey)
            }
            player.settings = settings
        }
    }
    @Published var absToken: String {
        didSet { Keychain.set(absToken, for: "abs-token") }
    }
    @Published var dipleToken: String {
        didSet { Keychain.set(dipleToken, for: "diple-token") }
    }
    /// Snips made on this phone that the server does not have yet.
    @Published private(set) var pending: [PendingSnip] = []
    /// One-line status shown briefly over the mini player.
    @Published var banner: String?
    @Published var showPlayer = false

    let player = Player()
    let downloads = Downloads()

    private let queue: SnipQueue
    private var positions: [String: LocalPosition]
    private let monitor = NWPathMonitor()
    private var bannerTask: Task<Void, Never>?

    private static let settingsKey = "settings"
    private static let positionsKey = "positions"

    init() {
        let defaults = UserDefaults.standard
        let loaded = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        settings = loaded ?? AppSettings()
        absToken = Keychain.get("abs-token")
        dipleToken = Keychain.get("diple-token")
        positions =
            defaults.data(forKey: Self.positionsKey).flatMap { try? JSONDecoder().decode([String: LocalPosition].self, from: $0) } ?? [:]

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        queue = SnipQueue(file: support.appendingPathComponent("snip-queue.json"))

        player.settings = settings
        player.onSnip = { [weak self] info, position in
            self?.snipped(info, at: position)
        }
        player.onProgress = { [weak self] info, position in
            self?.progressed(info, position: position)
        }

        // Coming back into coverage is the moment to send whatever queued up.
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.flush() }
        }
        monitor.start(queue: DispatchQueue(label: "diple.network"))

        Task { await self.flush() }
    }

    // MARK: Servers

    var abs: ABSClient? {
        guard let url = settings.absURL, !absToken.isEmpty else { return nil }
        return ABSClient(baseURL: url, token: absToken)
    }

    var diple: DipleClient? {
        guard let url = settings.dipleURL else { return nil }
        return DipleClient(baseURL: url, token: dipleToken)
    }

    var isConfigured: Bool { abs != nil }

    /// Changes whenever the Audiobookshelf connection details do, so views know to reload.
    var connectionID: String { "\(settings.absAddress)|\(absToken.count)|\(absToken.hashValue)" }

    // MARK: Playback

    /// Play a book, or one episode of a podcast. Uses the downloaded copy when there is one.
    func play(item: ABSItemDetail, episode: ABSEpisode?) async {
        let key = mediaKey(itemID: item.id, episodeID: episode?.id)
        let serverTracks: [ABSTrack] = episode.map { $0.track.map { [$0] } ?? [] } ?? item.tracks

        var playable: [PlayableTrack] = []
        if let local = downloads.localTracks(key: key) {
            playable = local
        } else if let abs {
            playable = serverTracks.compactMap { track in
                (try? abs.trackURL(track)).map { PlayableTrack(track: track, url: $0, headers: abs.authHeaders, isLocal: false) }
            }
        }
        guard !playable.isEmpty else {
            show(episode != nil && serverTracks.isEmpty ? "That episode is not downloaded on the server." : "No audio to play.")
            return
        }

        let duration: Double
        if let episode {
            duration = episode.duration ?? TrackMath.totalDuration(playable.map(\.track))
        } else {
            duration = item.duration > 0 ? item.duration : TrackMath.totalDuration(playable.map(\.track))
        }
        let info = NowPlaying(
            itemID: item.id, episodeID: episode?.id,
            title: episode?.title ?? item.title,
            author: episode == nil ? item.author : item.title,
            duration: duration,
            coverURL: abs?.coverURL(itemID: item.id))
        await start(info, tracks: playable)
    }

    /// Play something from the downloads list. Works with no connection at all.
    func play(downloaded manifest: DownloadManifest) async {
        guard let local = downloads.localTracks(key: manifest.id) else {
            show("The downloaded files are missing. Remove it and download again.")
            return
        }
        let info = NowPlaying(
            itemID: manifest.itemID, episodeID: manifest.episodeID, title: manifest.title, author: manifest.author,
            duration: manifest.duration, coverURL: abs?.coverURL(itemID: manifest.itemID))
        await start(info, tracks: local)
    }

    private func start(_ info: NowPlaying, tracks: [PlayableTrack]) async {
        if player.nowPlaying == info {
            player.play()
            showPlayer = true
            return
        }
        // Whichever of this phone and the server heard it last decides where to resume.
        let server = try? await abs?.progress(itemID: info.itemID, episodeID: info.episodeID)
        let startAt = resumePosition(local: positions[info.key], server: server)
        player.load(info, tracks: tracks, startAt: startAt, autoplay: true)
        showPlayer = true
    }

    private func progressed(_ info: NowPlaying, position: Double) {
        positions[info.key] = LocalPosition(position: position)
        if let data = try? JSONEncoder().encode(positions) {
            UserDefaults.standard.set(data, forKey: Self.positionsKey)
        }
        if let abs {
            Task {
                try? await abs.saveProgress(
                    itemID: info.itemID, episodeID: info.episodeID, currentTime: position, duration: info.duration)
            }
        }
        // Playback ticks double as retry ticks for queued snips.
        if !pending.isEmpty {
            Task { await flush() }
        }
    }

    // MARK: Snips

    private func snipped(_ info: NowPlaying, at position: Double) {
        let request = SnipRequest(
            itemID: info.itemID, episodeID: info.episodeID, position: position, capture: settings.captureSeconds)
        show("Snipped at \(formatTime(position))")
        Task {
            // On disk first, then the network: a snip is never only in memory.
            await queue.add(PendingSnip(request: request, title: info.title))
            pending = await queue.pending
            await flush()
        }
    }

    /// Upload queued snips. Quietly does nothing when the server is unreachable.
    func flush() async {
        guard let diple else {
            pending = await queue.pending
            return
        }
        await queue.flush { request in
            _ = try await diple.createSnip(request)
        }
        pending = await queue.pending
    }

    func discard(_ snip: PendingSnip) async {
        await queue.remove(id: snip.id)
        pending = await queue.pending
    }

    // MARK: Downloads

    func download(item: ABSItemDetail, episode: ABSEpisode?) async {
        guard let abs else { return }
        let tracks: [ABSTrack] = episode.map { $0.track.map { [$0] } ?? [] } ?? item.tracks
        guard !tracks.isEmpty else {
            show("Nothing to download.")
            return
        }
        let manifest = DownloadManifest(
            itemID: item.id, episodeID: episode?.id,
            title: episode?.title ?? item.title,
            author: episode == nil ? item.author : item.title,
            duration: episode?.duration ?? (item.duration > 0 ? item.duration : TrackMath.totalDuration(tracks)),
            tracks: tracks)
        do {
            try await downloads.download(manifest, from: abs)
        } catch {
            show("Download failed: \(error.localizedDescription)")
        }
    }

    // MARK: Banner

    func show(_ message: String) {
        banner = message
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.banner = nil
        }
    }
}
