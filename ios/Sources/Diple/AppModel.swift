import Combine
import DipleCore
import Foundation
import Network

/// App-wide state: settings, server clients, the cached library, the snip queue, and the glue
/// between the player and the servers.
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
    @Published var dipleToken: String {
        didSet { Keychain.set(dipleToken, for: "diple-token") }
    }
    @Published var openAIKey: String {
        didSet { Keychain.set(openAIKey, for: "openai-key") }
    }
    /// Ids of snips the phone is transcribing right now.
    @Published private(set) var transcribing: Set<String> = []
    /// Snips made on this phone that the server does not have yet.
    @Published private(set) var pending: [PendingSnip] = []
    /// The last library listing that loaded, from the network or from disk.
    @Published private(set) var library: LibrarySnapshot?
    /// True when the last attempt to reach Audiobookshelf failed and the cached copy is showing.
    @Published private(set) var offline = false
    @Published private(set) var loadingLibrary = false
    /// One-line status shown briefly over the mini player.
    @Published var banner: String?
    @Published var showPlayer = false
    /// The book or show the player was loaded from; previous and next move within it.
    @Published private(set) var playingItem: ABSItemDetail?

    let player = Player()
    let downloads = Downloads()
    let dictation = NoteDictation()

    /// Ids of snips with edits made on this phone that the server has not taken yet.
    @Published private(set) var unsyncedSnips: Set<String> = []

    private let queue: SnipQueue
    private let store: LibraryStore
    /// The server's snips as last seen, and the edits waiting to go back.
    private let snipStore: SnipStore
    private var syncingSnips = false
    private var lastSnipSync: Date?
    private var positions: [String: LocalPosition]
    /// Item id to when this phone last played it; drives the "recently played" sorts.
    @Published private(set) var lastPlayed: [String: Date]
    private let monitor = NWPathMonitor()
    private var bannerTask: Task<Void, Never>?
    private var autoDownloading = false

    private static let settingsKey = "settings"
    private static let positionsKey = "positions"
    private static let lastPlayedKey = "lastPlayed"

    init() {
        let defaults = UserDefaults.standard
        let loaded = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        settings = loaded ?? AppSettings()
        absToken = Keychain.get("abs-token")
        dipleToken = Keychain.get("diple-token")
        openAIKey = Keychain.get("openai-key")
        positions =
            defaults.data(forKey: Self.positionsKey).flatMap { try? JSONDecoder().decode([String: LocalPosition].self, from: $0) } ?? [:]
        lastPlayed =
            defaults.data(forKey: Self.lastPlayedKey).flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        queue = SnipQueue(file: support.appendingPathComponent("snip-queue.json"))
        store = LibraryStore(directory: support.appendingPathComponent("Library", isDirectory: true))
        snipStore = SnipStore(directory: support.appendingPathComponent("Snips", isDirectory: true))
        library = store.loadSnapshot()

        player.settings = settings
        player.onSnip = { [weak self] info, position in
            self?.snipped(info, at: position)
        }
        player.onProgress = { [weak self] info, position in
            self?.progressed(info, position: position)
        }
        // While a note is being spoken, any snip or skip press means "that's all".
        player.interceptPress = { [weak self] in
            guard let dictation = self?.dictation, dictation.isListening else { return false }
            dictation.stop()
            return true
        }

        // Coming back into coverage is the moment to send whatever queued up and refresh the library.
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.becameReachable() }
        }
        monitor.start(queue: DispatchQueue(label: "diple.network"))

        Task {
            await self.flush()
            self.enforceCap()
        }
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

    private func becameReachable() async {
        await flush()
        await syncSnips(force: true)
        if offline {
            await refreshLibrary()
        }
    }

    /// Called when the app comes to the foreground.
    func becameActive() async {
        await flush()
        await syncSnips(force: true)
        await refreshLibrary()
    }

    // MARK: Library cache

    /// Fetch every library's listing and save it. On failure the saved copy stays on screen.
    func refreshLibrary() async {
        guard let abs, !loadingLibrary else { return }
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
            offline = false
            Task { await runAutoDownloads() }
        } catch {
            offline = true
        }
    }

    /// Details for one item: fresh when the server answers, otherwise the saved copy, otherwise
    /// whatever can be rebuilt from downloads on this phone.
    func detail(itemID: String) async -> ABSItemDetail? {
        if let abs, let fresh = try? await abs.item(id: itemID) {
            store.save(fresh)
            return fresh
        }
        if let saved = store.loadDetail(itemID: itemID) {
            return saved
        }
        return detailFromDownloads(itemID: itemID)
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
        playingItem = item
        await start(info, tracks: playable, chapters: episode == nil ? item.chapters : [])
    }

    private func start(_ info: NowPlaying, tracks: [PlayableTrack], chapters: [ABSChapter]) async {
        if player.nowPlaying == info {
            player.play()
            showPlayer = true
            return
        }
        // Whichever of this phone and the server heard it last decides where to resume.
        var server: ABSProgress?
        if !offline {
            server = try? await abs?.progress(itemID: info.itemID, episodeID: info.episodeID)
        }
        let startAt = resumePosition(local: positions[info.key], server: server)
        player.load(info, tracks: tracks, chapters: chapters, startAt: startAt, autoplay: true)
        showPlayer = true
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
        positions[info.key] = LocalPosition(position: position)
        lastPlayed[info.itemID] = Date()
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(positions) {
            defaults.set(data, forKey: Self.positionsKey)
        }
        if let data = try? JSONEncoder().encode(lastPlayed) {
            defaults.set(data, forKey: Self.lastPlayedKey)
        }
        if let abs {
            Task {
                try? await abs.saveProgress(
                    itemID: info.itemID, episodeID: info.episodeID, currentTime: position, duration: info.duration)
            }
        }
        // Playback ticks double as retry ticks for queued snips and queued edits.
        if !pending.isEmpty || !unsyncedSnips.isEmpty {
            Task { await flush() }
        }
    }

    // MARK: Snips

    private func snipped(_ info: NowPlaying, at position: Double) {
        let request = SnipRequest(
            itemID: info.itemID, episodeID: info.episodeID, position: position, capture: settings.captureSeconds)
        let wantsNote = settings.dictateNote && !dictation.isListening
        let wasPlaying = player.isPlaying
        let job = transcriptionJob(for: info, at: position)
        show("Snipped at \(formatTime(position))")
        Task {
            // On disk first, then the network: a snip is never only in memory.
            // One that is waiting for its spoken note or its transcript is held back from upload.
            let held = wantsNote || job != nil
            await queue.add(PendingSnip(request: request, title: info.title, awaitingNote: held))
            pending = await queue.pending
            var note: String?
            if wantsNote {
                note = await takeNote(resume: wasPlaying)
            }
            if let job {
                transcribing.insert(request.id)
                if let made = await transcribe(job) {
                    await queue.setTranscript(id: request.id, window: made.window, quote: made.quote)
                }
                transcribing.remove(request.id)
            }
            if held {
                await queue.setNote(id: request.id, note: note)
                pending = await queue.pending
            }
            await flush()
        }
    }

    // MARK: Transcribing from the phone

    /// One stretch of a downloaded file to turn into words, and who does it.
    private struct TranscriptionJob {
        let file: URL
        let plan: SnipWindowPlan
        let mode: SnipTranscription
    }

    /// The OpenAI-compatible server typed into Settings, when there is one.
    var openAI: OpenAITranscriber? {
        OpenAITranscriber(address: settings.openAIAddress, key: openAIKey, model: settings.openAIModel)
    }

    /// What the phone should transcribe for a press, or nil to leave the words to the Diple server:
    /// when that is the setting, when the item is streamed rather than downloaded, or when the
    /// chosen recognizer has not been set up.
    private func transcriptionJob(for info: NowPlaying, at position: Double) -> TranscriptionJob? {
        let mode = settings.transcription
        switch mode {
        case .server: return nil
        case .openAI: guard openAI != nil else { return nil }
        case .localHigh, .localLow: guard SnipTranscriber.isAuthorized else { return nil }
        }
        guard let tracks = downloads.localTracks(key: info.key),
            let plan = SnipWindowPlan(position: position, tracks: tracks.map(\.track), capture: settings.captureSeconds),
            tracks.indices.contains(plan.trackIndex)
        else { return nil }
        return TranscriptionJob(file: tracks[plan.trackIndex].url, plan: plan, mode: mode)
    }

    /// Words for the window, and the quote they give. Any failure means the Diple server transcribes.
    private func transcribe(_ job: TranscriptionJob) async -> (window: SnipRequest.Window, quote: String?)? {
        do {
            let clip = try await SnipTranscriber.exportWindow(from: job.file, start: job.plan.startS, end: job.plan.endS)
            defer { try? FileManager.default.removeItem(at: clip) }
            let words: [TranscriptWord]
            var language = SnipTranscriber.language
            switch job.mode {
            case .localHigh:
                guard #available(iOS 26.0, *) else { return nil }
                words = try await SnipTranscriber.transcribeHigh(file: clip)
            case .localLow:
                words = try await SnipTranscriber.transcribeLow(file: clip)
            case .openAI:
                guard let openAI else { return nil }
                words = try await openAI.transcribe(audio: try Data(contentsOf: clip), fileName: "window.m4a", mime: "audio/mp4")
                language = nil
            case .server:
                return nil
            }
            // Silence and a recognizer that heard nothing look alike; let the server have a go.
            guard !words.isEmpty else { return nil }
            let window = job.plan.window(words: words, language: language)
            let quote = Transcript.select(window.words, press: job.plan.offsetS, capture: job.plan.captureS)?.text
            return (window, quote)
        } catch {
            let reason =
                (error as? SnipTranscriber.Failure)?.message ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            show("Not transcribed here, the Diple server will do it: \(reason)")
            return nil
        }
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

    /// Upload queued snips. Quietly does nothing when the server is unreachable.
    func flush() async {
        guard let diple else {
            pending = await queue.pending
            return
        }
        let delivered = await queue.flush { request in
            _ = try await diple.createSnip(request)
        }
        pending = await queue.pending
        await pushSnipEdits()
        if delivered > 0 { lastSnipSync = nil }  // the server has new snips to fetch
    }

    // MARK: Snip sync
    //
    // The server is the one copy every client shares. The phone keeps its own copy of that, so
    // snips made anywhere can be read, reviewed and exported here with no server, and sends the
    // edits made meanwhile back in order.

    struct SnipLists {
        var toReview: [SnipSummary] = []
        var saved: [SnipSummary] = []
        /// Set when the lists come from the phone's copy: when that copy was fetched.
        var offlineSince: Date?
    }

    /// The snip store, pointed at the current server.
    private func snips(for diple: DipleClient) async -> SnipStore {
        await snipStore.use(server: diple.baseURL.absoluteString)
        return snipStore
    }

    /// Send edits made while the server was out of reach.
    private func pushSnipEdits() async {
        guard let diple else { return }
        let store = await snips(for: diple)
        guard await !store.pendingEdits.isEmpty else {
            if !unsyncedSnips.isEmpty { unsyncedSnips = [] }
            return
        }
        let result = await store.flush(
            update: { id, change in try await diple.update(id: id, change) },
            delete: { id in try await diple.delete(id: id) })
        unsyncedSnips = await store.unsynced
        if let reason = result.rejected.last {
            show("The server refused a change made offline: \(reason)")
        }
    }

    /// Bring the phone's copy level with the server: push waiting edits, then fetch every snip,
    /// the transcript of each one that changed, and the audio for the ones still to review.
    /// Without `force` it does nothing when it last ran under a minute ago.
    func syncSnips(force: Bool = false) async {
        guard let diple, !syncingSnips else { return }
        if !force, let last = lastSnipSync, Date().timeIntervalSince(last) < 60 { return }
        syncingSnips = true
        defer { syncingSnips = false }
        let store = await snips(for: diple)
        await pushSnipEdits()
        guard let all = try? await diple.all() else { return }
        await store.replaceList(all)
        lastSnipSync = Date()
        for row in all where row.isReady {
            if await store.needsDetail(row) {
                do {
                    await store.save(try await diple.snip(id: row.id))
                } catch let error as APIError where error.isUnreachable {
                    return
                } catch {
                    continue
                }
            }
            if !row.isReviewed, let kept = await store.detail(id: row.id) {
                await keepAudio(for: kept, from: diple)
            }
        }
    }

    private func keepAudio(for snip: SnipDetail, from diple: DipleClient) async {
        guard snip.window != nil, await snipStore.audio(for: snip) == nil else { return }
        if let data = try? await diple.windowAudio(id: snip.id) {
            await snipStore.saveAudio(data, for: snip)
        }
    }

    /// Every snip in one tab, for export: from the server, or the phone's copy without it.
    func allSnips(reviewed: Bool, query: String) async throws -> [SnipSummary] {
        guard let diple else { throw APIError.transport("the Diple server isn't set up") }
        let store = await snips(for: diple)
        await pushSnipEdits()
        if unsyncedSnips.isEmpty {
            do {
                return try await diple.all(reviewed: reviewed, query: query)
            } catch let error as APIError where error.isUnreachable {
                guard await store.savedAt != nil else { throw error }
            }
        }
        return await store.summaries(reviewed: reviewed, query: query)
    }

    /// Both tabs of the Snips screen. Falls back to the phone's copy when the server is out of
    /// reach, and uses it too while edits are still waiting, so those edits stay visible.
    func snipLists(query: String) async throws -> SnipLists {
        guard let diple else { return SnipLists() }
        let store = await snips(for: diple)
        await pushSnipEdits()
        if unsyncedSnips.isEmpty {
            do {
                async let open = diple.recent(limit: 200, reviewed: false, query: query)
                async let kept = diple.recent(limit: 200, reviewed: true, query: query)
                let lists = SnipLists(toReview: try await open, saved: try await kept)
                Task { await syncSnips() }
                return lists
            } catch let error as APIError where error.isUnreachable {
                guard await store.savedAt != nil else { throw error }
            }
        } else {
            Task { await syncSnips() }
        }
        return SnipLists(
            toReview: await store.summaries(reviewed: false, query: query),
            saved: await store.summaries(reviewed: true, query: query),
            offlineSince: await store.savedAt)
    }

    /// A book's snips, from the server or the phone's copy.
    func snips(itemID: String) async -> [SnipSummary] {
        guard let diple else { return [] }
        let store = await snips(for: diple)
        if unsyncedSnips.isEmpty, let list = try? await diple.snips(itemID: itemID, episodeID: nil) {
            return list
        }
        return await store.summaries(itemID: itemID)
    }

    /// One snip for the review screen. `offline` is true when it is the phone's copy.
    func snipDetail(id: String) async throws -> (snip: SnipDetail, offline: Bool) {
        guard let diple else { throw APIError.transport("the Diple server isn't set up") }
        let store = await snips(for: diple)
        await pushSnipEdits()
        do {
            let fresh = try await diple.snip(id: id)
            await store.save(fresh)
            // Edits still waiting are shown on top of what the server has.
            if unsyncedSnips.contains(id), let merged = await store.detail(id: id) {
                return (merged, true)
            }
            return (fresh, false)
        } catch let error as APIError where error.isUnreachable {
            guard let kept = await store.detail(id: id) else { throw error }
            return (kept, true)
        }
    }

    /// Keep a snip the server just sent, e.g. after its transcript was widened.
    func keepSnip(_ snip: SnipDetail) async {
        guard let diple else { return }
        await snips(for: diple).save(snip)
    }

    /// Where the review screen's audio plays from: the phone's copy when there is one. Otherwise
    /// the server, and a copy is fetched for next time.
    func snipAudioURL(_ snip: SnipDetail) async -> URL? {
        guard snip.window != nil else { return nil }
        if let local = await snipStore.audio(for: snip) { return local }
        guard let diple else { return nil }
        Task { await keepAudio(for: snip, from: diple) }
        return diple.windowAudioURL(id: snip.id)
    }

    /// Change a snip. With no server the change is applied to the phone's copy and queued;
    /// `offline` says so. Errors are the server refusing the change.
    func updateSnip(id: String, _ change: SnipUpdate) async throws -> (snip: SnipDetail, offline: Bool) {
        guard let diple else { throw APIError.transport("the Diple server isn't set up") }
        let store = await snips(for: diple)
        // Edits apply in order: anything already waiting for this snip must go first.
        await pushSnipEdits()
        if !unsyncedSnips.contains(id) {
            do {
                let fresh = try await diple.update(id: id, change)
                await store.save(fresh)
                return (fresh, false)
            } catch let error as APIError where error.isUnreachable {
                guard await store.detail(id: id) != nil else { throw error }
            }
        }
        await store.enqueue(SnipEdit(snipID: id, update: change))
        unsyncedSnips = await store.unsynced
        guard let local = await store.detail(id: id) else {
            throw APIError.transport("this snip isn't saved on the phone")
        }
        return (local, true)
    }

    /// Discard a snip, now or as soon as the server is back.
    func deleteSnip(id: String) async throws {
        guard let diple else { throw APIError.transport("the Diple server isn't set up") }
        let store = await snips(for: diple)
        do {
            try await diple.delete(id: id)
            await store.forget(id: id)
        } catch APIError.http(status: 404, message: _) {
            await store.forget(id: id)
        } catch let error as APIError where error.isUnreachable {
            await store.enqueue(SnipEdit(snipID: id, update: nil))
        }
        unsyncedSnips = await store.unsynced
    }

    func discard(_ snip: PendingSnip) async {
        await queue.remove(id: snip.id)
        pending = await queue.pending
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
        for snip in pending {
            keys.insert(mediaKey(itemID: snip.request.source.absItemID, episodeID: snip.request.source.absEpisodeID))
        }
        return keys
    }

    /// For each show set to auto-download: fetch its newest episodes and tidy away older ones
    /// that were fetched automatically. Runs while the app is open and the server is in reach.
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
