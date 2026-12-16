import AVFoundation
import Combine
import DipleCore
import Speech

/// Listens for a short spoken note after a snip and turns it into text on the phone.
///
/// The caller pauses the book first and puts the audio session back afterwards
/// (`Player.restoreSession`). Nothing here can fail a snip: every problem ends as "no note".
@MainActor
final class NoteDictation: ObservableObject {
    struct Failure: Error {
        let message: String
    }

    @Published private(set) var isListening = false

    private var stopRequested = false
    private let startTone = Chime(data: ChimeWAV.listenStart())
    private let endTone = Chime(data: ChimeWAV.listenEnd())

    /// True once the user has allowed both the microphone and speech recognition.
    static var isAuthorized: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized && AVAudioApplication.shared.recordPermission == .granted
    }

    /// True when this phone can turn speech into text without sending it anywhere.
    static var isSupported: Bool {
        SFSpeechRecognizer()?.supportsOnDeviceRecognition == true
    }

    /// Ask for both permissions. Called from Settings, never while driving.
    nonisolated static func requestPermission() async -> Bool {
        let speech = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                done.resume(returning: status == .authorized)
            }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    /// End the note now, keeping what was heard so far.
    func stop() {
        stopRequested = true
    }

    /// Listen until the speaker goes quiet. Returns the note, or nil when nothing was said.
    func listen() async -> Result<String?, Failure> {
        guard !isListening else { return .success(nil) }
        guard Self.isAuthorized else {
            return .failure(Failure(message: "allow Microphone and Speech Recognition for Diple in the Settings app."))
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            return .failure(Failure(message: "speech recognition isn't available right now."))
        }
        // Settings promises the note never leaves the phone. Without on-device recognition iOS
        // would send the recording to Apple, so there is no note instead.
        guard recognizer.supportsOnDeviceRecognition else {
            return .failure(Failure(message: "this iPhone can't turn speech into text on the device in its language."))
        }

        let session = AVAudioSession.sharedInstance()
        do {
            // Recording over Bluetooth uses the hands-free profile, as a phone call does, so a car's
            // own microphone takes the note.
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            return .failure(Failure(message: "the microphone couldn't be started (\(error.localizedDescription))."))
        }

        isListening = true
        stopRequested = false
        defer { isListening = false }

        startTone.play()
        try? await Task.sleep(nanoseconds: 300_000_000)  // keep the tone out of the note

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        let engine = AVAudioEngine()
        let heard = HeardText()
        let task: SFSpeechRecognitionTask
        do {
            task = try Self.start(engine: engine, recognizer: recognizer, request: request, heard: heard)
        } catch {
            endTone.play()
            let reason = (error as? Failure)?.message ?? "the microphone couldn't be started (\(error.localizedDescription))."
            return .failure(Failure(message: reason))
        }

        var endpointer = DictationEndpointer()
        endpointer.start(at: ProcessInfo.processInfo.systemUptime)
        var lastText = ""
        while !stopRequested {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let now = ProcessInfo.processInfo.systemUptime
            let state = heard.read()
            if state.text != lastText {
                lastText = state.text
                endpointer.heard(at: now)
            }
            if state.finished || endpointer.shouldStop(at: now) { break }
        }

        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request.endAudio()
        // The recognizer tidies its last words once the audio ends. Give it a moment.
        for _ in 0..<15 where !heard.read().finished {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        task.cancel()
        endTone.play()

        let text = heard.read().text.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(text.isEmpty ? nil : text)
    }

    /// Built outside the main actor on purpose: the system calls both closures on its own threads.
    nonisolated private static func start(
        engine: AVAudioEngine, recognizer: SFSpeechRecognizer, request: SFSpeechAudioBufferRecognitionRequest, heard: HeardText
    ) throws -> SFSpeechRecognitionTask {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw Failure(message: "no microphone is available.")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        return recognizer.recognitionTask(with: request) { result, error in
            if let result {
                heard.set(result.bestTranscription.formattedString, finished: result.isFinal)
            }
            if error != nil {
                // Usually "no speech detected". Whatever was heard before it still counts.
                heard.finish()
            }
        }
    }
}

/// The latest transcript, written from the recognizer's thread and read from the main actor.
private final class HeardText: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var finished = false

    func set(_ value: String, finished done: Bool) {
        lock.lock()
        text = value
        if done { finished = true }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    func read() -> (text: String, finished: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (text, finished)
    }
}
