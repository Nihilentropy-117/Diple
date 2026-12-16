import Combine
import DipleCore
import Foundation
import Network

/// The tabs along the bottom.
enum AppTab: Hashable {
    case playing, audiobooks, podcasts, snips, settings
}

/// App-wide state: settings, the Audiobookshelf client, the cached library, the snips, and the
/// glue between the player and all of those.
@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            if let data = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(data, forKey: Self.settingsKey)
            }
            player.settings = settings
            if settings.cacheCapGB != oldValue.cacheCapGB {
                enforceCap()
            }
        }
    }
    @Published var absToken: String {
        didSet { Keychain.set(absToken, for: "abs-token") }
    }
    @Published var openAIKey: String {
        didSet { Keychain.set(openAIKey, for: "openai-key") }
    }
    /// Ids of snips being cut and transcribed right now.
    @Published private(set) var transcribing: Set<String> = []
    /// A snip that could not be saved, or a problem found with the kept snips when the app
    /// opened. It stays on the Snips screen until dismissed: the phone holds the only copy.
    @Published var snipProblem: String?
    /// Goes up whenever a snip is added, changed or removed, so open lists know to reload.
    @Published private(set) var snipRevision = 0
    /// The last library listing that loaded, from the network or from disk.
    @Published private(set) var library: LibrarySnapshot?
    /// True when the last attempt to reach Audiobookshelf failed and the cached copy is showing.
    @Published private(set) var offline = false
    @Published private(set) var loadingLibrary = false
    /// One-line status shown briefly over the mini player.
    @Published var banner: String?
    @Published var tab: AppTab = .playing
    /// The play history, pushed over the play screen while something is loaded.
    @Published var showingHistory = false
    /// What this phone has played, newest first. The Playing tab shows it when nothing is loaded.
    @Published private(set) var history = PlayHistory()
    /// The history entry being loaded into the player right now.
    @Published private(set) var resumingID: String?
    /// The book or show the player was loaded from; previous and next move within it.
    @Published private(set) var playingItem: ABSItemDetail?

    let player = Player()
    let downloads = Downloads()
    let dictation = NoteDictation()

    private let store: LibraryStore
    /// Every snip, with its transcript and audio. The phone holds the only copy.
    private let snipStore: SnipStore
    /// How many snips are not transcribed yet: waiting, in progress, or failed.
    @Published private(set) var unfinishedSnipCount = 0
    /// Downloads that snips still waiting to be transcribed will be cut from.
    private var unfinishedKeys: Set<String> = []
    private var retryingSnips = false
    private var positions: [String: LocalPosition]
    /// Item id to when this phone last played it; drives the "recently played" sorts.
    @Published private(set) var lastPlayed: [String: Date]
    private let monitor = NWPathMonitor()
    private var bannerTask: Task<Void, Never>?
    private var autoDownloading = false
    /// The connection details the library was last fetched with.
    private var refreshedConnection: String?
    /// True while Audiobookshelf is not taking listening positions, so the log says so once.
    private var progressUnsaved = false

    private static let settingsKey = "settings"
    private static let positionsKey = "positions"
    private static let lastPlayedKey = "lastPlayed"
    private static let historyKey = "history"

    init() {
        let defaults = UserDefaults.standard
        let loaded = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        settings = loaded ?? AppSettings()
        absToken = Keychain.get("abs-token")
        openAIKey = Keychain.get("openai-key")
        positions =
            defaults.data(forKey: Self.positionsKey).flatMap { try? JSONDecoder().decode([String: LocalPosition].self, from: $0) } ?? [:]
        lastPlayed =
            defaults.data(forKey: Self.lastPlayedKey).flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        AppLog.shared.start(file: support.appendingPathComponent("log.txt"))
        store = LibraryStore(directory: support.appendingPathComponent("Library", isDirectory: true))
        snipStore = SnipStore(directory: support.appendingPathComponent("Snips", isDirectory: true))
        library = store.loadSnapshot()
        for problem in snipStore.startupProblems { AppLog.note("snip", problem) }
        snipProblem = snipStore.startupProblems.first
        if let saved = defaults.data(forKey: Self.historyKey).flatMap({ try? JSONDecoder().decode(PlayHistory.self, from: $0) }) {
            history = saved
        } else {
            history = historyFromPositions()
        }

        player.settings = settings
        let bundle = Bundle.main.infoDictionary
        AppLog.note(
            "app",
            "opened, version \(bundle?["CFBundleShortVersionString"] as? String ?? "?") build \(bundle?["CFBundleVersion"] as? String ?? "?"), "
                + "iOS \(ProcessInfo.processInfo.operatingSystemVersionString), transcription \(settings.transcription.rawValue)")
        player.onSnip = { [weak self] info, position in
            self?.snipped(info, at: position)
        }
        player.onProgress = { [weak self] info, position in
            self?.progressed(info, position: position)
        }
        player.loadCover = { [weak self] itemID in
            await CoverStore.image(itemID: itemID, abs: self?.abs)
        }
        // While a note is being spoken, any snip or skip press means "that's all".
        player.interceptPress = { [weak self] in
            guard let dictation = self?.dictation, dictation.isListening else { return false }
            dictation.stop()
            return true
        }

        // Coming back into coverage is the moment to finish snips that needed the network and refresh the library.
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.becameReachable() }
        }
        monitor.start(queue: DispatchQueue(label: "diple.network"))

        Task {
            await self.retryUnfinishedSnips()
            self.enforceCap()
        }
    }

    // MARK: Audiobookshelf

    var abs: ABSClient? {
        guard let url = settings.absURL, !absToken.isEmpty else { return nil }
        return ABSClient(baseURL: url, token: absToken)
    }

    var isConfigured: Bool { abs != nil }

    /// Changes whenever the Audiobookshelf connection details do, so views know to reload.
    var connectionID: String { "\(settings.absAddress)|\(absToken.count)|\(absToken.hashValue)" }

    private func becameReachable() async {
        await retryUnfinishedSnips()
        if offline {
            await refreshLibrary()
        }
    }

    /// Called when the app comes to the foreground.
    func becameActive() async {
        do {
            let written = try await snipStore.completeSnipFiles()
            if written > 0 { AppLog.note("snip", "\(written) snips were given a file of their own") }
        } catch {
            AppLog.note("snip", Self.reason(error))
        }
        await retryUnfinishedSnips()
        await refreshLibrary()
    }

    // MARK: Library cache

    /// Fetch every library's listing and save it. On failure the saved copy stays on screen.
    func refreshLibrary() async {
        guard let abs, !loadingLibrary else { return }
        refreshedConnection = connectionID
        loadingLibrary = true
        defer { loadingLibrary = false }
        do {
            let libraries = try await abs.libraries()
            var items: [String: [ABSItemSummary]] = [:]
            for lib in libraries {
                items[lib.id] = try await abs.items(libraryID: lib.id)
            }
            let snapshot = LibrarySnapshot(libraries: libraries, items: items)
            store.save(snapshot)
            library = snapshot
            if offline { AppLog.note("library", "Audiobookshelf is back in reach") }
            offline = false
            Task { await runAutoDownloads() }
        } catch is CancellationError {
            // The screen that asked went away. That says nothing about the server.
        } catch {
            if !offline { AppLog.note("library", "refresh failed: \(Self.reason(error))") }
            if (error as? APIError)?.isRejectedToken == true { show("Audiobookshelf rejected the API key. Check it in Settings.") }
            offline = true
        }
    }

    /// Refresh for a library screen coming into view: when the connection details have changed
    /// since the last fetch, when nothing is saved, or when the server was in reach last time.
    func refreshLibraryIfNeeded() async {
        if refreshedConnection != connectionID || library == nil || !offline {
            await refreshLibrary()
        }
    }

    /// Details for one item: fresh when the server answers, otherwise the saved copy, otherwise
    /// whatever can be rebuilt from downloads on this phone.
    func detail(itemID: String) async -> ABSItemDetail? {
        if let abs {
            do {
                let fresh = try await abs.item(id: itemID)
                store.save(fresh)
                return fresh
            } catch {
                AppLog.note("library", "item \(itemID) did not load from Audiobookshelf: \(Self.reason(error))")
            }
        }
        if let saved = store.loadDetail(itemID: itemID) {
            AppLog.note("library", "item \(itemID): using the saved copy, \(saved.tracks.count) tracks, \(saved.episodes.count) episodes")
            return saved
        }
        let rebuilt = detailFromDownloads(itemID: itemID)
        AppLog.note("library", "item \(itemID): \(rebuilt == nil ? "nothing saved for it" : "rebuilt from downloads")")
        return rebuilt
    }

    private func detailFromDownloads(itemID: String) -> ABSItemDetail? {
        let local = downloads.manifests(forItem: itemID)
        guard let first = local.first else { return nil }
        if first.episodeID == nil {
            return ABSItemDetail(
                id: itemID, mediaType: "book", title: first.title, author: first.author, duration: first.duration,
                tracks: first.tracks, episodes: [])
        }
        let episodes = local.compactMap { m -> ABSEpisode? in
            guard let id = m.episodeID else { return nil }
            return ABSEpisode(id: id, title: m.title, publishedAt: m.publishedAt, duration: m.duration, track: m.tracks.first)
        }
        return ABSItemDetail(
            id: itemID, mediaType: "podcast", title: first.author, author: "", duration: 0, tracks: [], episodes: episodes)
    }

    /// Episodes this phone has started, for the "unplayed first" sort.
    func playedEpisodes(of itemID: String) -> Set<String> {
        let prefix = itemID + "_"
        return Set(positions.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
    }

    func position(for key: String) -> Double? {
        positions[key]?.position
    }

    // MARK: Playback

    /// Play a book, or one episode of a podcast. Uses the downloaded copy when there is one.
    func play(item: ABSItemDetail, episode: ABSEpisode?) async {
        let key = mediaKey(itemID: item.id, episodeID: episode?.id)
        let serverTracks: [ABSTrack] = episode.map { $0.track.map { [$0] } ?? [] } ?? item.tracks

        var playable: [PlayableTrack] = []
        var from = "nowhere: not downloaded and Audiobookshelf is not set up"
        if let local = downloads.localTracks(key: key) {
            playable = local
            from = "downloaded files"
        } else if let abs {
            from = "Audiobookshelf"
            playable = serverTracks.compactMap { track -> PlayableTrack? in
                do {
                    return PlayableTrack(track: track, url: try abs.trackURL(track), headers: abs.authHeaders, isLocal: false)
                } catch {
                    AppLog.note("play", "track \(track.index) has an address that is not a URL: \(track.contentUrl.prefix(200))")
                    return nil
                }
            }
        }
        let kinds = Set(playable.map(\.track.ext)).sorted().joined(separator: ",")
        AppLog.note(
            "play",
            "\(episode == nil ? "book" : "episode") \(key): \(serverTracks.count) tracks listed, \(playable.count) playable from \(from)"
                + (kinds.isEmpty ? "" : " (\(kinds))"))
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
            duration: duration)
        playingItem = item
        await start(info, tracks: playable, chapters: episode == nil ? item.chapters : [])
    }

    private func start(_ info: NowPlaying, tracks: [PlayableTrack], chapters: [ABSChapter]) async {
        if player.nowPlaying == info {
            player.play()
            openPlayer()
            return
        }
        // Whichever of this phone and the server heard it last decides where to resume.
        var server: ABSProgress?
        if !offline {
            server = try? await abs?.progress(itemID: info.itemID, episodeID: info.episodeID)
        }
        let startAt = resumePosition(local: positions[info.key], server: server)
        player.load(info, tracks: tracks, chapters: chapters, startAt: startAt, autoplay: true)
        if player.nowPlaying == info {
            remember(info, position: player.position)
        }
        openPlayer()
    }

    /// Bring the play screen to the front.
    func openPlayer() {
        showingHistory = false
        tab = .playing
    }

    // MARK: History

    /// Load a history entry into the player and carry on from where it stopped.
    func resume(_ entry: PlayedEntry) async {
        guard resumingID == nil else { return }
        resumingID = entry.id
        defer { resumingID = nil }
        guard let item = await detail(itemID: entry.itemID) else {
            show("Audiobookshelf is out of reach and that one isn't downloaded.")
            return
        }
        var episode: ABSEpisode?
        if let episodeID = entry.episodeID {
            guard let found = item.episodes.first(where: { $0.id == episodeID }) else {
                show("That episode is no longer in the show.")
                return
            }
            episode = found
        }
        await play(item: item, episode: episode)
        // Something heard to the end starts over.
        if entry.isFinished, player.nowPlaying?.key == entry.id {
            player.seek(to: 0)
        }
    }

    func forget(_ entry: PlayedEntry) {
        history.remove(id: entry.id)
        saveHistory()
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    /// A history for a phone that was playing things before the app kept one: every saved
    /// position whose title can still be found in the library or the downloads.
    private func historyFromPositions() -> PlayHistory {
        var rebuilt = PlayHistory()
        let items = (library?.items(podcasts: false) ?? []) + (library?.items(podcasts: true) ?? [])
        var details: [String: ABSItemDetail?] = [:]
        for (key, saved) in positions.sorted(by: { $0.value.savedAt < $1.value.savedAt }) {
            if let m = downloads.manifests[key] {
                rebuilt.record(
                    PlayedEntry(
                        itemID: m.itemID, episodeID: m.episodeID, title: m.title, author: m.author, duration: m.duration,
                        position: saved.position, playedAt: saved.savedAt))
            } else if let book = items.first(where: { $0.id == key }) {
                rebuilt.record(
                    PlayedEntry(
                        itemID: key, episodeID: nil, title: book.title, author: book.author, duration: book.duration ?? 0,
                        position: saved.position, playedAt: saved.savedAt))
            } else if let show = items.first(where: { key.hasPrefix($0.id + "_") }) {
                let showDetail: ABSItemDetail?
                if let known = details[show.id] {
                    showDetail = known
                } else {
                    showDetail = store.loadDetail(itemID: show.id)
                    details[show.id] = .some(showDetail)
                }
                let episodeID = String(key.dropFirst(show.id.count + 1))
                if let episode = showDetail?.episodes.first(where: { $0.id == episodeID }) {
                    rebuilt.record(
                        PlayedEntry(
                            itemID: show.id, episodeID: episodeID, title: episode.title, author: show.title,
                            duration: episode.duration ?? 0, position: saved.position, playedAt: saved.savedAt))
                }
            }
        }
        return rebuilt
    }

    // MARK: Previous and next

    /// In a book the buttons move by chapter; in a podcast, to the episode published before or after.
    var playingEpisode: Bool { player.nowPlaying?.episodeID != nil }

    /// Episodes either side of the playing one, counting only those that can play right now.
    private var episodeNeighbors: (older: ABSEpisode?, newer: ABSEpisode?) {
        guard let item = playingItem, let info = player.nowPlaying, info.itemID == item.id, let current = info.episodeID
        else { return (nil, nil) }
        let reachable = abs != nil && !offline
        let playable = item.episodes.filter { episode in
            episode.id == current
                || downloads.isDownloaded(mediaKey(itemID: item.id, episodeID: episode.id))
                || (reachable && episode.track != nil)
        }
        return LibrarySort.neighbors(of: current, in: playable)
    }

    var canGoPrevious: Bool {
        playingEpisode ? episodeNeighbors.older != nil : player.hasPreviousChapter
    }

    var canGoNext: Bool {
        playingEpisode ? episodeNeighbors.newer != nil : player.hasNextChapter
    }

    func goPrevious() {
        guard playingEpisode else { return player.previousChapter() }
        if let item = playingItem, let episode = episodeNeighbors.older {
            Task { await play(item: item, episode: episode) }
        }
    }

    func goNext() {
        guard playingEpisode else { return player.nextChapter() }
        if let item = playingItem, let episode = episodeNeighbors.newer {
            Task { await play(item: item, episode: episode) }
        }
    }

    private func progressed(_ info: NowPlaying, position: Double) {
        remember(info, position: position)
        if let abs {
            Task {
                do {
                    try await abs.saveProgress(
                        itemID: info.itemID, episodeID: info.episodeID, currentTime: position, duration: info.duration)
                    if progressUnsaved { AppLog.note("play", "Audiobookshelf is taking listening positions again") }
                    progressUnsaved = false
                } catch {
                    // This runs every few seconds while playing: one line when it starts failing, not one per try.
                    if !progressUnsaved {
                        AppLog.note("play", "the listening position is not reaching Audiobookshelf; it is kept on this phone: \(Self.reason(error))")
                    }
                    progressUnsaved = true
                }
            }
        }
    }

    /// Keep on this phone where an item stopped and that it was the last thing played.
    private func remember(_ info: NowPlaying, position: Double) {
        positions[info.key] = LocalPosition(position: position)
        lastPlayed[info.itemID] = Date()
        history.record(
            PlayedEntry(
                itemID: info.itemID, episodeID: info.episodeID, title: info.title, author: info.author, duration: info.duration,
                position: position))
        saveHistory()
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(positions) {
            defaults.set(data, forKey: Self.positionsKey)
        }
        if let data = try? JSONEncoder().encode(lastPlayed) {
            defaults.set(data, forKey: Self.lastPlayedKey)
        }
    }

    // MARK: Snips
    //
    // The phone does all of it: cuts the audio around the press out of the book, turns it into
    // words, snaps the snip to whole sentences, and keeps the result. Nothing is uploaded.

    private func snipped(_ info: NowPlaying, at position: Double) {
        let request = SnipRequest(
            itemID: info.itemID, episodeID: info.episodeID, position: position, capture: settings.captureSeconds)
        // For an episode the player's "author" line is the show.
        let media =
            info.episodeID == nil
            ? SnipSummary.Media(title: info.title, author: info.author, episodeTitle: nil)
            : SnipSummary.Media(title: info.author, author: nil, episodeTitle: info.title)
        let wantsNote = settings.dictateNote && !dictation.isListening
        let wasPlaying = player.isPlaying
        show("Snipped at \(formatTime(position))")
        AppLog.note("snip", "\(request.id.prefix(8)) pressed at \(formatTime(position)) in \(info.key)")
        Task {
            // On disk first: a snip is never only in memory.
            do {
                try await snipStore.add(SnipSummary(pressed: request, media: media))
            } catch {
                snipNotSaved("The snip at \(formatTime(position)) was not kept.", error)
                return
            }
            await snipsChanged()
            if wantsNote, let note = await takeNote(resume: wasPlaying) {
                do {
                    _ = try await snipStore.update(id: request.id, SnipUpdate(note: note))
                } catch {
                    snipNotSaved("The spoken note was not kept.", error)
                }
                await snipsChanged()
            }
            await process(request.id)
        }
    }

    /// Say plainly that something about a snip did not reach the disk, and why.
    private func snipNotSaved(_ what: String, _ error: Error) {
        AppLog.note("snip", "\(what) \(Self.reason(error))")
        snipProblem = "\(what) \(Self.reason(error))"
    }

    /// A snip's progress mark is a convenience: if it cannot be written, the work goes on.
    private func mark(_ status: String, error: String? = nil, id: String) async {
        do {
            try await snipStore.setStatus(status, error: error, id: id)
        } catch let failure {
            AppLog.note("snip", "\(id.prefix(8)) could not be marked \(status): \(Self.reason(failure))")
        }
    }

    private func snipsChanged() async {
        let waiting = await snipStore.unfinished
        unfinishedKeys = Set(
            waiting.compactMap { row in
                row.source.map { mediaKey(itemID: $0.absItemID, episodeID: $0.absEpisodeID) }
            })
        unfinishedSnipCount = waiting.count
        snipRevision += 1
    }

    /// A failure as one sentence for the screen.
    private static func reason(_ error: Error) -> String {
        let text =
            (error as? SnipTranscriber.Failure)?.message ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return text.prefix(1).uppercased() + String(text.dropFirst())
    }

    /// The OpenAI-compatible server typed into Settings, when there is one.
    var openAI: OpenAITranscriber? {
        OpenAITranscriber(address: settings.openAIAddress, key: openAIKey, model: settings.openAIModel)
    }

    /// The audio files a snip's item is made of: the downloaded copies when they are on the
    /// phone, otherwise the originals on Audiobookshelf.
    private func playableTracks(for row: SnipSummary) async throws -> [PlayableTrack] {
        guard let source = row.source, !source.absItemID.isEmpty else {
            throw SnipTranscriber.Failure(message: "this snip doesn't say which book or episode it came from.")
        }
        let key = mediaKey(itemID: source.absItemID, episodeID: source.absEpisodeID)
        if let local = downloads.localTracks(key: key) {
            return local.sorted { $0.track.startOffset < $1.track.startOffset }
        }
        guard let abs else {
            throw SnipTranscriber.Failure(message: "connect to Audiobookshelf, or download this item, so its audio can be read.")
        }
        guard let item = await detail(itemID: source.absItemID) else {
            throw SnipTranscriber.Failure(message: "Audiobookshelf is out of reach and this item isn't downloaded.")
        }
        let tracks: [ABSTrack]
        if let episodeID = source.absEpisodeID {
            tracks = item.episodes.first { $0.id == episodeID }?.track.map { [$0] } ?? []
        } else {
            tracks = item.tracks
        }
        let playable = tracks.sorted { $0.startOffset < $1.startOffset }.compactMap { track in
            (try? abs.trackURL(track)).map { PlayableTrack(track: track, url: $0, headers: abs.authHeaders, isLocal: false) }
        }
        guard !playable.isEmpty else {
            throw SnipTranscriber.Failure(message: "Audiobookshelf has no audio for this item.")
        }
        return playable
    }

    /// Words for one cut-out stretch of audio, timed from its start, by whatever Settings chose.
    private func transcribe(_ audio: URL) async throws -> [TranscriptWord] {
        switch settings.transcription {
        case .openAI:
            guard let openAI else {
                throw SnipTranscriber.Failure(message: "enter the speech-to-text server's address under Transcription in Settings.")
            }
            return try await openAI.transcribe(audio: try Data(contentsOf: audio), fileName: "window.m4a", mime: "audio/mp4")
        case .localHigh, .localLow:
            guard SnipTranscriber.isAuthorized else {
                throw SnipTranscriber.Failure(message: "pick a choice under Transcription in Settings to allow speech recognition.")
            }
            // Where the long-form model cannot run (the phone, or its language), the older recognizer does the work.
            if settings.transcription == .localHigh, #available(iOS 26.0, *), await SnipTranscriber.availability().high == nil {
                return try await SnipTranscriber.transcribeHigh(file: audio)
            }
            return try await SnipTranscriber.transcribeLow(file: audio)
        }
    }

    /// `transcribe`, with a failure marked as the recognizer's so it is not mistaken for the cutter's.
    private func heardWords(in audio: URL) async throws -> [TranscriptWord] {
        do {
            return try await transcribe(audio)
        } catch let failure as SnipTranscriber.Failure {
            throw failure
        } catch {
            throw SnipTranscriber.Failure(message: "the audio couldn't be transcribed (\(SnipTranscriber.describe(error))).")
        }
    }

    /// Cut the audio around a snip's press, transcribe it, and keep the finished snip. A failure
    /// is kept on the snip with its reason, and the snip is tried again later.
    private func process(_ id: String) async {
        guard !transcribing.contains(id), let row = await snipStore.row(id: id), !row.isReady else { return }
        transcribing.insert(id)
        await mark("processing", id: id)
        await snipsChanged()
        let tag = String(id.prefix(8))
        do {
            let tracks = try await playableTracks(for: row)
            guard let plan = SnipWindowPlan(position: row.positionS, tracks: tracks.map(\.track), capture: row.captureS),
                tracks.indices.contains(plan.trackIndex)
            else {
                throw SnipTranscriber.Failure(message: "there is no audio around that moment.")
            }
            let source = tracks[plan.trackIndex]
            AppLog.note(
                "snip",
                "\(tag) track \(plan.trackIndex + 1) of \(tracks.count), \(source.isLocal ? "downloaded" : "on the server"), "
                    + "\(source.track.ext), transcription \(settings.transcription.rawValue)")
            let audio = try await SnipTranscriber.exportWindow(
                from: source.url, headers: source.headers, ext: source.track.ext, start: plan.startS, end: plan.endS,
                wholeFileOnCellular: settings.wholeFileOnCellular)
            do {
                let heard = try await heardWords(in: audio)
                AppLog.note("snip", "\(tag) heard \(heard.count) words")
                // Read the row again: a note may have been added while this ran.
                let current = await snipStore.row(id: id)
                let snip = SnipCut.finish(current ?? row, plan: plan, heard: heard, duration: source.track.duration)
                // The audio goes in first, so the snip never points at audio that is not there.
                // nil means the snip was discarded meanwhile; the audio went with it.
                if try await snipStore.keepAudio(at: audio, for: snip) != nil {
                    try await snipStore.save(snip, trackStartS: source.track.startOffset)
                }
            } catch {
                try? FileManager.default.removeItem(at: audio)
                throw error
            }
        } catch {
            AppLog.note("snip", "\(tag) failed: \(Self.reason(error))")
            await mark("failed", error: Self.reason(error), id: id)
        }
        transcribing.remove(id)
        await snipsChanged()
    }

    /// Have another go at one snip that failed.
    func retrySnip(id: String) async {
        await process(id)
    }

    /// Finish every snip that is not ready yet: ones that failed, and ones the app was closed on.
    func retryUnfinishedSnips() async {
        guard !retryingSnips else { return }
        retryingSnips = true
        defer { retryingSnips = false }
        for row in await snipStore.unfinished {
            await process(row.id)
        }
        await snipsChanged()
    }

    /// Pause, listen for a spoken note, and carry on. Any failure just means no note.
    private func takeNote(resume: Bool) async -> String? {
        try? await Task.sleep(nanoseconds: 350_000_000)  // let the snip chime finish
        player.pause()
        let result = await dictation.listen()
        player.restoreSession()
        if resume { player.play() }
        switch result {
        case .success(let note):
            if let note { show("Note: \(note)") }
            return note
        case .failure(let failure):
            show("Couldn't take a note: \(failure.message)")
            return nil
        }
    }

    struct SnipLists {
        var toReview: [SnipSummary] = []
        var saved: [SnipSummary] = []
    }

    /// Both tabs of the Snips screen.
    func snipLists(query: String) async -> SnipLists {
        SnipLists(
            toReview: await snipStore.summaries(reviewed: false, query: query),
            saved: await snipStore.summaries(reviewed: true, query: query))
    }

    /// Every snip in one tab, for export.
    func allSnips(reviewed: Bool, query: String) async -> [SnipSummary] {
        await snipStore.summaries(reviewed: reviewed, query: query)
    }

    /// A book's snips.
    func snips(itemID: String) async -> [SnipSummary] {
        await snipStore.summaries(itemID: itemID)
    }

    /// One snip for the review screen. nil when it has been discarded.
    func snipDetail(id: String) async -> SnipDetail? {
        await snipStore.detail(id: id)
    }

    /// The audio of a snip's transcript window, when it is on the phone.
    func snipAudioURL(_ snip: SnipDetail) async -> URL? {
        await snipStore.audio(for: snip)
    }

    /// Change a snip. Throws when the change makes no sense, such as edges half a second apart.
    func updateSnip(id: String, _ change: SnipUpdate) async throws -> SnipDetail {
        let fresh = try await snipStore.update(id: id, change)
        await snipsChanged()
        return fresh
    }

    /// Discard a snip. False when the phone could not save the change; the snip is then still there.
    @discardableResult
    func deleteSnip(id: String) async -> Bool {
        do {
            try await snipStore.forget(id: id)
        } catch {
            snipNotSaved("The snip could not be discarded.", error)
            return false
        }
        await snipsChanged()
        return true
    }

    /// Discard several snips at once: all of them, or none. False when the phone could not save the change.
    @discardableResult
    func deleteSnips(ids: [String]) async -> Bool {
        do {
            try await snipStore.forget(ids: ids)
        } catch {
            snipNotSaved("The snips could not be deleted.", error)
            return false
        }
        AppLog.note("snip", "\(ids.count) snips deleted from the Snips screen")
        await snipsChanged()
        return true
    }

    /// Transcribe further out on either side of a snip's transcript, from the book's audio, and
    /// rebuild the snip's text from the whole wider transcript. The snip's edges stay put.
    func extendSnip(id: String, before: Double, after: Double) async throws -> SnipDetail {
        guard let row = await snipStore.row(id: id), let snip = await snipStore.detail(id: id), let window = snip.window else {
            throw SnipStore.Failure(message: "This snip has no transcript yet.")
        }
        do {
            let tracks = try await playableTracks(for: row)
            let trackStart = row.file?.trackStartS ?? 0
            guard let source = tracks.min(by: { ($0.track.startOffset - trackStart).magnitude < ($1.track.startOffset - trackStart).magnitude })
            else {
                throw SnipTranscriber.Failure(message: "the audio this snip was cut from can't be found.")
            }
            let duration = source.track.duration > 0 ? source.track.duration : (snip.file?.durationS ?? 0)
            let wider = try SnipCut.widen(window, before: before, after: after, duration: duration)
            let audio = try await SnipTranscriber.exportWindow(
                from: source.url, headers: source.headers, ext: source.track.ext, start: wider.startS, end: wider.endS,
                wholeFileOnCellular: settings.wholeFileOnCellular)
            do {
                let heard = try await heardWords(in: audio)
                guard let current = await snipStore.detail(id: id) else {
                    throw SnipStore.Failure(message: "This snip is no longer on the phone.")
                }
                let widened = SnipCut.widened(current, startS: wider.startS, endS: wider.endS, heard: heard)
                guard try await snipStore.keepAudio(at: audio, for: widened) != nil else {
                    throw SnipStore.Failure(message: "This snip is no longer on the phone.")
                }
                try await snipStore.save(widened)
                await snipsChanged()
                return widened
            } catch {
                try? FileManager.default.removeItem(at: audio)
                throw error
            }
        } catch {
            AppLog.note("snip", "\(id.prefix(8)) could not be extended: \(Self.reason(error))")
            throw SnipStore.Failure(message: Self.reason(error))
        }
    }

    /// Write one snip's own audio, cut from the audio kept for its transcript window, to `file`.
    func exportClip(for snip: SnipSummary, to file: URL) async throws {
        guard let detail = await snipStore.detail(id: snip.id), let range = SnipCut.clipRange(detail),
            let audio = await snipStore.audio(for: detail)
        else {
            throw SnipStore.Failure(message: "The audio for the snip at \(formatTime(snip.itemStartS)) in \(snip.sourceLabel) isn't on this phone.")
        }
        do {
            _ = try await SnipTranscriber.exportWindow(from: audio, headers: [:], start: range.start, end: range.end, to: file)
        } catch {
            throw SnipStore.Failure(message: Self.reason(error))
        }
    }

    // MARK: Downloads

    private func manifest(item: ABSItemDetail, episode: ABSEpisode?, auto: Bool) -> DownloadManifest? {
        let tracks: [ABSTrack] = episode.map { $0.track.map { [$0] } ?? [] } ?? item.tracks
        guard !tracks.isEmpty else { return nil }
        return DownloadManifest(
            itemID: item.id, episodeID: episode?.id,
            title: episode?.title ?? item.title,
            author: episode == nil ? item.author : item.title,
            duration: episode?.duration ?? (item.duration > 0 ? item.duration : TrackMath.totalDuration(tracks)),
            tracks: tracks, auto: auto, publishedAt: episode?.publishedAt)
    }

    func download(item: ABSItemDetail, episode: ABSEpisode?) async {
        guard let abs else {
            show("Connect to Audiobookshelf to download.")
            return
        }
        guard let manifest = manifest(item: item, episode: episode, auto: false) else {
            show("Nothing to download.")
            return
        }
        do {
            try await downloads.download(manifest, from: abs)
            enforceCap()
        } catch {
            show("Download failed: \(error.localizedDescription)")
        }
    }

    /// Remove a download by hand. Not the one that is playing: the player is reading those files.
    func removeDownload(_ key: String) {
        guard player.nowPlaying?.key != key else {
            show("That one is playing. Play something else first, then remove it.")
            return
        }
        downloads.remove(key)
    }

    func isAutoDownloading(_ itemID: String) -> Bool {
        settings.autoDownloadShows.contains(itemID)
    }

    func setAutoDownload(_ itemID: String, _ on: Bool) {
        var shows = settings.autoDownloadShows.filter { $0 != itemID }
        if on { shows.append(itemID) }
        settings.autoDownloadShows = shows
        if on {
            Task { await runAutoDownloads() }
        }
    }

    /// Keys that must never be removed to make room.
    private var protectedKeys: Set<String> {
        var keys = Set(downloads.manifests.values.filter(\.pinned).map(\.id))
        if let playing = player.nowPlaying { keys.insert(playing.key) }
        return keys.union(unfinishedKeys)
    }

    /// For each show set to auto-download: fetch its newest episodes and tidy away older ones
    /// that were fetched automatically. Runs while the app is open and Audiobookshelf is in reach.
    func runAutoDownloads() async {
        guard let abs, !autoDownloading, !settings.autoDownloadShows.isEmpty else { return }
        autoDownloading = true
        defer { autoDownloading = false }

        for itemID in settings.autoDownloadShows {
            guard let item = try? await abs.item(id: itemID) else { continue }
            store.save(item)
            let playable = item.episodes.filter { $0.track != nil }
            let local = downloads.manifests(forItem: itemID)
            let plan = Eviction.autoDownloadPlan(
                episodes: playable.map(\.id), keep: settings.autoKeepCount,
                downloaded: Set(local.compactMap(\.episodeID)),
                autoDownloaded: Set(local.filter(\.auto).compactMap(\.episodeID)),
                protected: Set(protectedKeys.compactMap { key in
                    key.hasPrefix(itemID + "_") ? String(key.dropFirst(itemID.count + 1)) : nil
                }))
            for episodeID in plan.drop {
                downloads.remove(mediaKey(itemID: itemID, episodeID: episodeID))
            }
            for episodeID in plan.fetch {
                guard let episode = playable.first(where: { $0.id == episodeID }),
                    let manifest = manifest(item: item, episode: episode, auto: true)
                else { continue }
                try? await downloads.download(manifest, from: abs)
            }
        }
        enforceCap()
    }

    /// Delete downloads until the cache fits under the cap the user chose.
    func enforceCap() {
        let protected = protectedKeys
        let entries = downloads.manifests.values.map { m in
            CacheEntry(
                key: m.id, bytes: m.bytes,
                finished: (positions[m.id]?.position ?? 0) >= max(m.duration - 30, 1),
                lastPlayed: positions[m.id]?.savedAt, downloadedAt: m.downloadedAt,
                protected: protected.contains(m.id))
        }
        let doomed = Eviction.plan(entries, capBytes: settings.cacheCapBytes)
        guard !doomed.isEmpty else { return }
        doomed.forEach { downloads.remove($0) }
        show("Removed \(doomed.count) download\(doomed.count == 1 ? "" : "s") to stay under the storage limit.")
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
