import AVFoundation
import Combine

/// A small second player for the review screen. It plays the audio of a snip's transcript window,
/// so times here are seconds from the start of that window, not of the book.
@MainActor
final class ClipPlayer: ObservableObject {
    @Published private(set) var time: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var failed = false

    private let player = AVPlayer()
    private var observer: Any?
    private var cancellables = Set<AnyCancellable>()
    private var stopAt: Double?
    private var loadedURL: URL?

    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) {
            [weak self] t in
            let seconds = t.seconds
            Task { @MainActor in self?.tick(seconds) }
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                Task { @MainActor in self?.isPlaying = status != .paused }
            }
            .store(in: &cancellables)
    }

    func load(_ url: URL) {
        guard url != loadedURL else { return }
        loadedURL = url
        failed = false
        let item = AVPlayerItem(url: url)
        item.publisher(for: \.status)
            .sink { [weak self] status in
                guard status == .failed else { return }
                Task { @MainActor in self?.failed = true }
            }
            .store(in: &cancellables)
        player.replaceCurrentItem(with: item)
    }

    /// Forget the loaded audio, e.g. after the window was widened and the old file is stale.
    func reset() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadedURL = nil
        time = 0
        stopAt = nil
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = seconds
        if let stopAt, seconds >= stopAt {
            player.pause()
            self.stopAt = nil
        }
    }

    func seek(to seconds: Double) {
        time = max(0, seconds)
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Play from `start`, stopping at `end` when one is given.
    func play(from start: Double, to end: Double? = nil) {
        try? AVAudioSession.sharedInstance().setActive(true)
        stopAt = end
        seek(to: start)
        player.play()
    }

    func toggle() {
        if isPlaying {
            player.pause()
        } else {
            stopAt = nil
            try? AVAudioSession.sharedInstance().setActive(true)
            player.play()
        }
    }

    func pause() {
        player.pause()
    }
}
