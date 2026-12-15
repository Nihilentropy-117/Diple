import AVFoundation
import DipleCore
import Speech

/// Cuts the audio around a press out of a book, and turns it into timed words with the phone's
/// own recognizers.
enum SnipTranscriber {
    struct Failure: Error {
        let message: String
    }

    // MARK: What this phone can do

    /// Why each on-phone recognizer cannot be used here. nil means it can.
    struct Availability: Equatable {
        var high: String?
        var low: String?
    }

    static func availability() async -> Availability {
        var out = Availability()
        if let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer() {
            if !recognizer.supportsOnDeviceRecognition {
                out.low = "this iPhone has no on-device recognition for its language."
            }
        } else {
            out.low = "speech recognition isn't available in this iPhone's language."
        }
        if #available(iOS 26.0, *) {
            if !SpeechTranscriber.isAvailable {
                out.high = "this iPhone doesn't support Apple's long-form speech model."
            } else if await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) == nil {
                out.high = "Apple's long-form speech model doesn't cover this iPhone's language."
            }
        } else {
            out.high = "it needs iOS 26 or later."
        }
        return out
    }

    /// True when Apple's long-form model can run on this phone at all.
    static var canUseHigh: Bool {
        if #available(iOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        return false
    }

    static var isAuthorized: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    /// Ask for speech recognition. Called from Settings, never while driving.
    static func requestPermission() async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                done.resume(returning: status == .authorized)
            }
        }
    }

    /// Download the long-form model if this phone does not have it yet. Called from Settings.
    @available(iOS 26.0, *)
    static func installModel() async throws {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            throw Failure(message: "Apple's long-form speech model doesn't cover this iPhone's language.")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    // MARK: Audio

    /// Cut `[start, end]` out of an audio file into a small AAC file: a downloaded file, or the
    /// original on Audiobookshelf read over the network with `headers`. Without `to` the result
    /// lands in the temporary folder and the caller moves or deletes it.
    @discardableResult
    static func exportWindow(from file: URL, headers: [String: String], start: Double, end: Double, to target: URL? = nil) async throws -> URL {
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: file, options: options)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure(message: "the audio file can't be read.")
        }
        let out = target ?? FileManager.default.temporaryDirectory.appendingPathComponent("snip-window-\(UUID().uuidString).m4a")
        try? FileManager.default.removeItem(at: out)
        export.outputURL = out
        export.outputFileType = .m4a
        export.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 44100), end: CMTime(seconds: end, preferredTimescale: 44100))
        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: out)
            throw Failure(message: export.error?.localizedDescription ?? "the audio couldn't be cut out.")
        }
        return out
    }

    // MARK: Recognizers

    /// Apple's long-form model. Word times count from the start of `file`.
    @available(iOS 26.0, *)
    static func transcribeHigh(file: URL) async throws -> [TranscriptWord] {
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            throw Failure(message: "Apple's long-form speech model isn't available.")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        // A model download belongs in Settings, not in the middle of a drive.
        if try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) != nil {
            throw Failure(message: "the speech model isn't downloaded yet; pick the option again in Settings.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audio = try AVAudioFile(forReading: file)

        async let collected = collect(transcriber)

        if let last = try await analyzer.analyzeSequence(from: audio) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await collected
    }

    @available(iOS 26.0, *)
    private static func collect(_ transcriber: SpeechTranscriber) async throws -> [TranscriptWord] {
        var assembler = TranscriptAssembler()
        for try await result in transcriber.results {
            assembler.breakWord()
            let text = result.text
            for (range, span) in text.runs[\.audioTimeRange] {
                assembler.add(String(text[span].characters), start: range?.start.seconds, end: range?.end.seconds)
            }
        }
        return assembler.words
    }

    /// Apple's older on-device recognizer. Word times count from the start of `file`.
    static func transcribeLow(file: URL) async throws -> [TranscriptWord] {
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(), recognizer.isAvailable,
            recognizer.supportsOnDeviceRecognition
        else {
            throw Failure(message: "on-device speech recognition isn't available right now.")
        }
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let collector = await LowCollector(recognizer: recognizer)
        return try await collector.run(request)
    }
}

/// Gathers the older recognizer's results. It can finish a long file in several pieces, each a
/// final result of its own, so the pieces are merged by time rather than the last one trusted.
@MainActor
private final class LowCollector: NSObject, SFSpeechRecognitionTaskDelegate {
    private let recognizer: SFSpeechRecognizer
    private var words: [TranscriptWord] = []
    private var continuation: CheckedContinuation<[TranscriptWord], Error>?
    private var task: SFSpeechRecognitionTask?
    /// Keeps this object alive until the recognizer is done: the task holds its delegate weakly.
    private var keep: LowCollector?

    init(recognizer: SFSpeechRecognizer) {
        self.recognizer = recognizer
    }

    func run(_ request: SFSpeechRecognitionRequest) async throws -> [TranscriptWord] {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            keep = self
            task = recognizer.recognitionTask(with: request, delegate: self)
        }
    }

    private func finish(_ result: Result<[TranscriptWord], Error>) {
        continuation?.resume(with: result)
        continuation = nil
        task = nil
        keep = nil
    }

    nonisolated func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishRecognition recognitionResult: SFSpeechRecognitionResult) {
        let heard = recognitionResult.bestTranscription.segments.map {
            TranscriptWord(w: $0.substring, s: $0.timestamp, e: $0.timestamp + $0.duration)
        }
        // The recognizer calls back on the main queue.
        MainActor.assumeIsolated {
            guard let first = heard.first else { return }
            self.words.removeAll { $0.s >= first.s - 0.01 }
            self.words.append(contentsOf: heard)
        }
    }

    nonisolated func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishSuccessfully successfully: Bool) {
        let reason = task.error?.localizedDescription
        MainActor.assumeIsolated {
            if successfully || !self.words.isEmpty {
                self.finish(.success(self.words))
            } else {
                self.finish(.failure(SnipTranscriber.Failure(message: reason ?? "the recognizer gave up.")))
            }
        }
    }
}
