import AVFoundation
import Combine
import DipleCore
import MediaPlayer
import UIKit

/// One audio file ready to play: either the server's original over HTTP or the downloaded copy of it.
struct PlayableTrack {
    let track: ABSTrack
    let url: URL
    let headers: [String: String]
    let isLocal: Bool
}

struct NowPlaying: Equatable {
    let itemID: String
    let episodeID: String?
    let title: String
    let author: String
    let duration: Double

    var key: String { mediaKey(itemID: itemID, episodeID: episodeID) }
}

/// AVPlayer wrapper. Owns the audio session, the lock-screen controls and the hardware buttons,
/// and reports positions on the item's timeline, which is what Audiobookshelf understands.
@MainActor
final class Player: ObservableObject {
    @Published private(set) var nowPlaying: NowPlaying?
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var position: Double = 0
    /// Chapters of the loaded book. Empty for episodes and for books without chapter marks.
    @Published private(set) var chapters: [ABSChapter] = []
    @Published var errorMessage: String?

    /// Called with the position at the moment of the press.
    var onSnip: ((NowPlaying, Double) -> Void)?
    /// Called every few seconds while playing, and on pause.
    var onProgress: ((NowPlaying, Double) -> Void)?
    /// Asked before any snip or hardware skip press. Answering true means the press was used up,
    /// which is how a press ends a spoken note early.
    var interceptPress: (() -> Bool)?
    /// Fetches an item's cover for the lock screen and the car display.
    var loadCover: ((String) async -> UIImage?)?

    var settings = AppSettings() {
        didSet { applySettings() }
    }

    private let player = AVPlayer()
    private let chime = Chime()
    private var tracks: [PlayableTrack] = []
    /// Where previous and next land: chapter starts, or file starts without chapters.
    private var marks: [Double] = []
    private var currentIndex = 0
    private var wantsToPlay = false
    private var resumeAfterInterruption = false
    /// True once the last file has played to its end, until something moves the position.
    private var finished = false
    private var detector = PressDetector()
    private var pendingPress: DispatchWorkItem?
    private var timeObserver: Any?
    private var cancellables = Set<AnyCancellable>()
    private var itemStatus: AnyCancellable?
    private var lastReport = Date.distantPast
    private var artwork: MPMediaItemArtwork?

    private var absTracks: [ABSTrack] { tracks.map(\.track) }

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        observePlayer()
        observeSession()
        registerRemoteCommands()
        applySettings()
    }

    // MARK: Loading

    func load(_ info: NowPlaying, tracks newTracks: [PlayableTrack], chapters newChapters: [ABSChapter] = [], startAt: Double, autoplay: Bool) {
        let sorted = newTracks.sorted { $0.track.startOffset < $1.track.startOffset }
        let start = min(max(0, startAt), max(0, info.duration - 1))
        guard let spot = TrackMath.locate(start, in: sorted.map(\.track)) else {
            errorMessage = "Nothing to play: this item has no audio files."
            return
        }
        reportProgress()  // save where the previous item stopped before replacing it
        tracks = sorted
        chapters = newChapters
        marks = ChapterMath.marks(chapters: newChapters, tracks: sorted.map(\.track))
        nowPlaying = info
        finished = false
        position = start
        errorMessage = nil
        artwork = nil
        setItem(index: spot.index, offset: spot.offset)
        updateNowPlayingInfo()
        loadArtwork(for: info)
        if autoplay {
            play()
        }
    }

    private func setItem(index: Int, offset: Double) {
        currentIndex = index
        let t = tracks[index]
        var options: [String: Any] = [:]
        if t.isLocal {
            // Exact seeking in MP3s needs a full scan, which is only cheap for files on disk.
            options[AVURLAssetPreferPreciseDurationAndTimingKey] = true
        } else if !t.headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = t.headers
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: t.url, options: options))
        item.audioTimePitchAlgorithm = .timeDomain
        if offset > 0 {
            item.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
        }
        itemStatus = item.publisher(for: \.status).sink { [weak self, weak item] status in
            guard status == .failed else { return }
            let reason = item?.error?.localizedDescription ?? "unknown error"
            let detail = item?.error.map { SnipTranscriber.describe($0) } ?? "unknown error"
            AppLog.note("play", "track \(index + 1) \(t.isLocal ? "downloaded" : "from the server") (\(t.track.ext)) failed: \(detail)")
            Task { @MainActor in
                self?.wantsToPlay = false
                self?.errorMessage = "Playback failed: \(reason)"
            }
        }
        player.replaceCurrentItem(with: item)
    }

    /// Put the audio session back to plain playback after something else borrowed it to record.
    func restoreSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
    }

    // MARK: Transport

    func play() {
        guard player.currentItem != nil else { return }
        // Heard to the end: play starts over, or the button would do nothing.
        if finished { seek(to: 0) }
        try? AVAudioSession.sharedInstance().setActive(true)
        wantsToPlay = true
        player.defaultRate = Float(settings.playbackRate)
        player.play()
    }

    func pause() {
        wantsToPlay = false
        player.pause()
        reportProgress()
    }

    func toggle() {
        if player.timeControlStatus == .paused { play() } else { pause() }
    }

    /// Position on the item's timeline right now, straight from the player.
    func currentPosition() -> Double {
        guard nowPlaying != nil, player.currentItem != nil else { return position }
        let t = player.currentTime().seconds
        return TrackMath.position(trackIndex: currentIndex, offset: t.isFinite ? t : 0, in: absTracks)
    }

    func seek(to target: Double) {
        guard let info = nowPlaying else { return }
        let clamped = min(max(0, target), info.duration)
        guard let spot = TrackMath.locate(clamped, in: absTracks) else { return }
        finished = false
        position = TrackMath.position(trackIndex: spot.index, offset: spot.offset, in: absTracks)
        if spot.index != currentIndex {
            let resume = wantsToPlay
            setItem(index: spot.index, offset: spot.offset)
            if resume { play() }
        } else {
            player.seek(to: CMTime(seconds: spot.offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        updateNowPlayingInfo()
    }

    func skipForward() { seek(to: currentPosition() + settings.skipForward) }
    func skipBackward() { seek(to: currentPosition() - settings.skipBackward) }

    var currentChapter: ABSChapter? { ChapterMath.chapter(at: position, in: chapters) }
    var hasNextChapter: Bool { ChapterMath.next(from: position, marks: marks) != nil }
    /// False for a single file without chapters, where "previous" could only throw away the listener's place.
    var hasPreviousChapter: Bool { marks.count > 1 }

    func nextChapter() {
        if let target = ChapterMath.next(from: currentPosition(), marks: marks) { seek(to: target) }
    }

    /// Back to the start of this chapter, or to the one before when already at the start.
    func previousChapter() {
        seek(to: ChapterMath.previous(from: currentPosition(), marks: marks))
    }

    func snip() {
        if interceptPress?() == true { return }
        guard let info = nowPlaying else { return }
        let at = currentPosition()
        if settings.chime { chime.play() }
        onSnip?(info, at)
    }

    // MARK: Hardware buttons

    /// Steering-wheel and headset skip keys land here. The detector decides whether a press is a
    /// snip, a skip, or the first half of a double press.
    func remotePress(_ button: RemoteButton) {
        if interceptPress?() == true { return }
        let now = ProcessInfo.processInfo.systemUptime
        pendingPress?.cancel()
        pendingPress = nil
        switch detector.press(button, at: now) {
        case .act(let action):
            perform(action)
        case .wait(let seconds):
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in self?.pressTimedOut() }
            }
            pendingPress = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    private func pressTimedOut() {
        pendingPress = nil
        if let action = detector.timeout(at: ProcessInfo.processInfo.systemUptime) {
            perform(action)
        }
    }

    private func perform(_ action: PressAction) {
        switch action {
        case .snip: snip()
        case .skipForward: skipForward()
        case .skipBackward: skipBackward()
        }
    }

    private func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        // Lock-screen buttons show the skip intervals. iOS draws them in place of ◀◀ ▶▶ wherever
        // the skip commands are enabled, so applyRemoteLayout turns them off on CarPlay.
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipForward() }
            return .success
        }
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipBackward() }
            return .success
        }
        // ...while physical next/previous keys go through the press detector.
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remotePress(.next) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remotePress(.previous) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let change = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = change.positionTime
            Task { @MainActor in self?.seek(to: target) }
            return .success
        }
    }

    /// The system Now Playing screen shows either the skip-interval buttons or ◀◀ ▶▶, never both.
    /// The interval buttons bypass the press detector, so a snip is impossible from them. On
    /// CarPlay the arrows win: a single press still skips by the interval, a double press snips.
    /// Everywhere else the interval buttons stay.
    private func applyRemoteLayout() {
        let onCarPlay = AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .carAudio }
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.isEnabled = !onCarPlay
        center.skipBackwardCommand.isEnabled = !onCarPlay
    }

    private func applySettings() {
        detector.trigger = settings.trigger
        detector.window = settings.pressWindow
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: settings.skipForward)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: settings.skipBackward)]
        applyRemoteLayout()
        if wantsToPlay {
            player.defaultRate = Float(settings.playbackRate)
            player.rate = Float(settings.playbackRate)
        }
        updateNowPlayingInfo()
    }

    // MARK: Observation

    private func observePlayer() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }

        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                Task { @MainActor in self?.statusChanged(status) }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let finished = note.object as? AVPlayerItem
                Task { @MainActor in self?.itemEnded(finished) }
            }
            .store(in: &cancellables)
    }

    private func tick() {
        guard nowPlaying != nil, wantsToPlay else { return }
        position = currentPosition()
        if Date().timeIntervalSince(lastReport) >= 15 {
            reportProgress()
        }
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        isPlaying = status == .playing
        isBuffering = status == .waitingToPlayAtSpecifiedRate
        updateNowPlayingInfo()
    }

    private func itemEnded(_ item: AVPlayerItem?) {
        guard let item, item === player.currentItem else { return }
        if currentIndex + 1 < tracks.count {
            setItem(index: currentIndex + 1, offset: 0)
            play()
        } else {
            wantsToPlay = false
            finished = true
            if let info = nowPlaying { position = info.duration }
            reportProgress()
            updateNowPlayingInfo()
        }
    }

    private func reportProgress() {
        guard let info = nowPlaying else { return }
        lastReport = Date()
        if wantsToPlay { position = currentPosition() }
        onProgress?(info, position)
    }

    private func observeSession() {
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                    let type = AVAudioSession.InterruptionType(rawValue: raw)
                else { return }
                let optionBits = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionBits).contains(.shouldResume)
                Task { @MainActor in self?.interrupted(type, shouldResume: shouldResume) }
            }
            .store(in: &cancellables)

        // CarPlay connected or gone: swap which transport buttons the system shows.
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.applyRemoteLayout() }
            }
            .store(in: &cancellables)

        // Headphones unplugged or the car switched off: iOS stops the audio, so stop wanting it.
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                    AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
                else { return }
                Task { @MainActor in self?.pause() }
            }
            .store(in: &cancellables)
    }

    /// Phone calls, Siri and navigation prompts pause playback; pick up again afterwards if iOS says to.
    private func interrupted(_ type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            resumeAfterInterruption = wantsToPlay
            reportProgress()
            wantsToPlay = false
        case .ended:
            let resume = resumeAfterInterruption && shouldResume
            resumeAfterInterruption = false
            if resume {
                play()
            }
        @unknown default:
            break
        }
    }

    // MARK: Lock screen and car display

    private func updateNowPlayingInfo() {
        guard let info = nowPlaying else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var dict: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPMediaItemPropertyArtist: info.author,
            MPMediaItemPropertyPlaybackDuration: info.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? settings.playbackRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: settings.playbackRate,
        ]
        if let artwork {
            dict[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = dict
    }

    private func loadArtwork(for info: NowPlaying) {
        guard let loadCover else { return }
        Task { [weak self] in
            guard let image = await loadCover(info.itemID) else { return }
            guard let self, self.nowPlaying == info else { return }
            self.artwork = Player.makeArtwork(image)
            self.updateNowPlayingInfo()
        }
    }

    /// Built outside the main actor on purpose: the system calls the artwork closure on its own queue.
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}

/// Plays a short tone, by default the snip confirmation, through the same output as the book.
final class Chime {
    private let player: AVAudioPlayer?

    init(data: Data = ChimeWAV.make()) {
        player = try? AVAudioPlayer(data: data)
        player?.volume = 0.7
        player?.prepareToPlay()
    }

    func play() {
        player?.currentTime = 0
        player?.play()
    }
}
