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

    /// True on a fresh install: iOS has not asked about speech recognition yet.
    static var permissionNotAsked: Bool {
        SFSpeechRecognizer.authorizationStatus() == .notDetermined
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
    ///
    /// iOS refuses to cut some files in place, most often ones read over the network ("Operation
    /// Stopped"). When it does, the file is fetched whole if it is not on the phone, and cut by
    /// decoding it directly.
    @discardableResult
    static func exportWindow(
        from file: URL, headers: [String: String], ext: String = "", start: Double, end: Double, to target: URL? = nil,
        wholeFileOnCellular: Bool = false
    ) async throws -> URL {
        let out = target ?? FileManager.default.temporaryDirectory.appendingPathComponent("snip-window-\(UUID().uuidString).m4a")
        let remote = !file.isFileURL
        let name = remote ? "server file \(file.lastPathComponent)" : "local file \(file.lastPathComponent)"
        AppLog.note("cut", "\(name), \(Int(start))s to \(Int(end))s")
        do {
            try await exportSession(from: file, headers: headers, start: start, end: end, to: out)
            return out
        } catch {
            AppLog.note("cut", "iOS would not cut the \(remote ? "server" : "local") file in place: \(describe(error))")
        }

        var local = file
        if remote {
            local = try await fetchWhole(file, headers: headers, ext: ext, onCellular: wholeFileOnCellular)
            do {
                try await exportSession(from: local, headers: [:], start: start, end: end, to: out)
                AppLog.note("cut", "cut from a fetched copy")
                return out
            } catch {
                AppLog.note("cut", "iOS would not cut the fetched copy either: \(describe(error))")
            }
        }
        do {
            try decodeWindow(from: local, start: start, end: end, to: out)
            AppLog.note("cut", "cut by decoding the file directly")
            return out
        } catch {
            try? FileManager.default.removeItem(at: out)
            AppLog.note("cut", "decoding the file failed: \(describe(error))")
            throw Failure(message: "the audio couldn't be cut out (\(describe(error))).")
        }
    }

    /// An error with the detail that tells one cause from another.
    static func describe(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.message }
        // An error of the app's own already says what happened; a domain and code add nothing.
        if error is APIError || error is OpenAITranscriber.Failure || error is SnipStore.Failure || error is CancellationError {
            return (error as? LocalizedError)?.errorDescription ?? "it was stopped"
        }
        let ns = error as NSError
        var text = ns.localizedDescription
        if let why = ns.localizedFailureReason, !why.isEmpty, !text.contains(why) {
            text += " " + why
        }
        var codes = "\(ns.domain) \(ns.code)"
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            codes += ", from \(under.domain) \(under.code)"
        }
        return "\(text) [\(codes)]"
    }

    /// The quick way: have iOS copy the stretch out without the app touching the samples.
    private static func exportSession(from file: URL, headers: [String: String], start: Double, end: Double, to out: URL) async throws {
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: file, options: options)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure(message: "the audio file can't be read.")
        }
        try? FileManager.default.removeItem(at: out)
        export.outputURL = out
        export.outputFileType = .m4a
        export.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 44100), end: CMTime(seconds: end, preferredTimescale: 44100))
        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: out)
            if let error = export.error { throw error }
            throw Failure(message: "the audio couldn't be cut out.")
        }
    }

    /// The slow way: decode the stretch and encode it again.
    private static func decodeWindow(from file: URL, start: Double, end: Double, to out: URL) throws {
        let source = try AVAudioFile(forReading: file)
        let format = source.processingFormat
        let rate = format.sampleRate
        let first = min(max(0, AVAudioFramePosition(start * rate)), source.length)
        let last = min(max(first, AVAudioFramePosition(end * rate)), source.length)
        guard last > first else {
            throw Failure(message: "that stretch is past the end of the file")
        }
        try? FileManager.default.removeItem(at: out)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderBitRateKey: format.channelCount > 1 ? 96_000 : 64_000,
        ]
        // Scoped so the output file is closed, and so complete, before anyone reads it.
        do {
            let target = try AVAudioFile(forWriting: out, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else {
                throw Failure(message: "no room to decode the audio")
            }
            source.framePosition = first
            var left = last - first
            while left > 0 {
                try source.read(into: buffer, frameCount: AVAudioFrameCount(min(left, 32_768)))
                if buffer.frameLength == 0 { break }
                try target.write(from: buffer)
                left -= AVAudioFramePosition(buffer.frameLength)
            }
        }
    }

    /// Fetch a whole file from Audiobookshelf so it can be cut on the phone. The last file
    /// fetched is kept in the temporary folder, so several snips from one file fetch it once.
    ///
    /// A book in one file can be hundreds of megabytes, so unless `onCellular` is set the fetch
    /// is refused on cellular data and personal hotspots, and the snip waits for Wi-Fi.
    private static func fetchWhole(_ url: URL, headers: [String: String], ext: String, onCellular: Bool) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("snip-source", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = url.path.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined().suffix(120)
        var suffix = ext.isEmpty ? url.pathExtension : ext
        if suffix.hasPrefix(".") { suffix.removeFirst() }
        let kept = folder.appendingPathComponent(String(safe)).appendingPathExtension(suffix.isEmpty ? "mp3" : suffix)
        if FileManager.default.fileExists(atPath: kept.path) {
            AppLog.note("cut", "using the copy fetched earlier")
            return kept
        }
        for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: old)
        }
        AppLog.note("cut", "fetching the whole file to cut it on the phone")
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.allowsExpensiveNetworkAccess = onCellular
        let tmp: URL
        let response: URLResponse
        do {
            (tmp, response) = try await URLSession.shared.download(for: request)
        } catch let error as URLError where error.networkUnavailableReason == .expensive {
            throw Failure(
                message: "this file has to be fetched whole to cut the snip out, and that waits for Wi-Fi. "
                    + "Download the item, or allow it on cellular under Downloads in Settings.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: tmp)
            throw Failure(message: "Audiobookshelf answered \(status) for the audio file")
        }
        try FileManager.default.moveItem(at: tmp, to: kept)
        let size = (try? kept.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        AppLog.note("cut", "fetched \(size / 1_048_576) MB")
        return kept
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

        do {
            if let last = try await analyzer.analyzeSequence(from: audio) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            // End the analyzer, or the results never stop coming and the snip waits on them for good.
            await analyzer.cancelAndFinishNow()
            throw error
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
