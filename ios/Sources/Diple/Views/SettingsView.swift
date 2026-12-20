import DipleCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var absStatus: String?
    @State private var testing = false
    @State private var dictationStatus: String?
    /// Why each on-phone recognizer can't be used here; nil entries can. nil until checked.
    @State private var speech: SnipTranscriber.Availability?
    @State private var transcriptionStatus: String?
    @State private var settingUpTranscription = false

    private let captures: [Double] = [20, 30, 45, 60, 90, 120]
    private let skips: [Double] = [10, 15, 30, 45, 60]
    private let caps: [Double] = [1, 2, 5, 10, 20, 50]

    @EnvironmentObject private var downloads: Downloads
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            Group {
                sections
            }
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.separator)
        }
        .themedScreen()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The address as the app will use it, so the scheme it chose is never a guess. Plain http
    /// is allowed, for servers at home; beyond the home network it needs saying.
    @ViewBuilder
    private func resolved(_ url: URL, verb: String = "Connects to") -> some View {
        Text("\(verb) \(url.absoluteString)").font(.footnote).foregroundStyle(.secondary)
        if sendsTokenUnprotected(url) {
            Label(
                "This address is not encrypted. The API key and everything sent with it can be read on the networks in between. Use an https:// address if the server has one.",
                systemImage: "lock.open"
            )
            .font(.footnote).foregroundStyle(.orange)
        } else if url.scheme == "http" {
            Text("Not encrypted, which is usual on a home network. Type https:// in front if the server has a certificate.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var sections: some View {
        Section("Appearance") {
            Picker("Theme", selection: $model.settings.theme) {
                ForEach(AppTheme.allCases, id: \.self) { Text($0.label).tag($0) }
            }
        }

        Section {
            TextField("Address, e.g. 10.0.0.5:13378", text: $model.settings.absAddress)
                .serverField()
            SecureField("API key", text: $model.absToken)
            if let url = model.settings.absURL {
                resolved(url)
            }
            if let absStatus {
                Text(absStatus).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Audiobookshelf")
        } footer: {
            Text("Create a key in Audiobookshelf under Settings, API Keys.")
        }

        Section {
            Button {
                Task { await test() }
            } label: {
                if testing {
                    ProgressView()
                } else {
                    Text("Test connection")
                }
            }
            .disabled(testing)
            // Offered only until a server is set, so it can never replace someone's own.
            if DemoServer.isOffered, model.abs == nil {
                Button("Try the demo server") {
                    model.settings.absAddress = DemoServer.address
                    model.absToken = DemoServer.apiKey
                    Task { await test() }
                }
                .disabled(testing)
            }
        } footer: {
            if DemoServer.isOffered, model.abs == nil {
                Text("No server yet? The demo server has free public-domain audiobooks to try the app with.")
            }
        }

        Section {
            Picker("Snip with", selection: $model.settings.trigger) {
                ForEach(SnipTrigger.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if model.settings.trigger == .doubleNext || model.settings.trigger == .doublePrevious {
                Stepper(value: $model.settings.pressWindow, in: 0.4...1.5, step: 0.1) {
                    Text("Double-press window: \(model.settings.pressWindow.formatted(.number.precision(.fractionLength(1)))) s")
                }
            }
            Picker("Reach back", selection: $model.settings.captureSeconds) {
                Text("Default (45 seconds)").tag(Double?.none)
                ForEach(captures, id: \.self) { Text("\(Int($0)) seconds").tag(Double?.some($0)) }
            }
            Toggle("Confirmation chime", isOn: $model.settings.chime)
        } header: {
            Text("Snipping")
        } footer: {
            Text(
                "Cars send each ▶▶ press separately, so a double press works there. Most headsets turn a double click into a single ▶▶, so pick single press for those. A longer window is easier to hit but delays ordinary skips."
            )
        }

        Section {
            LabeledContent("Transcribe with") {
                Menu {
                    ForEach(SnipTranscription.allCases, id: \.self) { option in
                        Button {
                            choose(option)
                        } label: {
                            if model.settings.transcription == option {
                                Label(option.label, systemImage: "checkmark")
                            } else {
                                Text(option.label)
                            }
                        }
                        .disabled(unavailable(option) != nil)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(model.settings.transcription.label)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                }
                .disabled(settingUpTranscription)
            }
            if model.settings.transcription == .openAI {
                TextField("Address, e.g. openrouter.ai", text: $model.settings.openAIAddress)
                    .serverField()
                SecureField("API key", text: $model.openAIKey)
                if let url = OpenAITranscriber.endpoint(model.settings.openAIAddress) {
                    resolved(url, verb: "Sends audio to")
                }
                TextField("Model, e.g. openai/whisper-large-v3-turbo", text: $model.settings.openAIModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if settingUpTranscription {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Setting up…").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let transcriptionStatus {
                Text(transcriptionStatus).font(.footnote).foregroundStyle(.orange)
            }
            ForEach(SnipTranscription.allCases, id: \.self) { option in
                if let reason = unavailable(option) {
                    Text("\(option.label): \(reason)").font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Transcription")
        } footer: {
            Text(
                "Snips are made on this phone: it cuts the audio around each press out of the book and turns it into words. The first two choices do that without the audio leaving the phone. The third sends that audio to any OpenAI-compatible speech-to-text server, your own or a hosted one; a bare address gets /v1/audio/transcriptions added. A snip that can't be transcribed is kept and tried again."
            )
        }
        .task { speech = await SnipTranscriber.availability() }

        Section {
            Toggle("Ask for a note after each snip", isOn: dictateNote)
            if let dictationStatus {
                Text(dictationStatus).font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("Spoken notes")
        } footer: {
            Text(
                "After the chime, playback pauses and Diple listens. Speak your note; it stops after two seconds of quiet, then playback carries on. Press the snip button again to finish early. The note is turned into text on this phone."
            )
        }

        Section {
            Picker("Storage limit", selection: $model.settings.cacheCapGB) {
                Text("No limit").tag(Double?.none)
                ForEach(caps, id: \.self) { Text("\(Int($0)) GB").tag(Double?.some($0)) }
            }
            Stepper(value: $model.settings.autoKeepCount, in: 1...20) {
                Text("Auto-download keeps \(model.settings.autoKeepCount) per show")
            }
            Toggle("Fetch whole files on cellular", isOn: $model.settings.wholeFileOnCellular)
            LabeledContent("In use", value: ByteCountFormatter.string(fromByteCount: downloads.totalBytes, countStyle: .file))
        } header: {
            Text("Downloads")
        } footer: {
            Text("Over the limit, finished items are removed first, then the least recently played. Pinned items, whatever is playing, and anything with a snip still waiting to be transcribed are never removed. A snip from an item that is not downloaded sometimes needs its whole audio file fetched; that waits for Wi-Fi unless the last switch is on.")
        }

        Section {
            Toggle("Show groups as folders", isOn: $model.settings.groupsAsFolders)
        } header: {
            Text("Library")
        } footer: {
            Text("When sorting by author or series, each one becomes a folder to open. Items without that field go in a last folder, such as No series.")
        }

        Section("Playback") {
            Picker("Skip forward", selection: $model.settings.skipForward) {
                ForEach(skips, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
            Picker("Skip back", selection: $model.settings.skipBackward) {
                ForEach(skips, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
        }

        Section {
            NavigationLink("Logs") { LogView() }
        } footer: {
            Text("What the app did and what went wrong. Kept on this iPhone; holds no keys and no transcripts.")
        }
    }

    /// Turning the option on asks for the microphone and speech recognition first, here, so the
    /// system never has to ask in the middle of a drive.
    private var dictateNote: Binding<Bool> {
        Binding(
            get: { model.settings.dictateNote },
            set: { on in
                guard on else {
                    model.settings.dictateNote = false
                    dictationStatus = nil
                    return
                }
                Task {
                    guard NoteDictation.isSupported else {
                        model.settings.dictateNote = false
                        dictationStatus = "This iPhone can't turn speech into text on the device in its language, so notes can't be spoken."
                        return
                    }
                    if await NoteDictation.requestPermission() {
                        model.settings.dictateNote = true
                        dictationStatus = nil
                    } else {
                        model.settings.dictateNote = false
                        dictationStatus = "Allow Microphone and Speech Recognition for Diple in the Settings app, then turn this on."
                    }
                }
            })
    }

    /// Why a transcription choice is greyed out, or nil when it can be picked.
    private func unavailable(_ option: SnipTranscription) -> String? {
        switch option {
        case .localHigh: return speech.map(\.high) ?? "checking…"
        case .localLow: return speech.map(\.low) ?? "checking…"
        case .openAI: return nil
        }
    }

    /// The on-phone choices ask for speech recognition, and fetch the model, here, so neither
    /// happens in the middle of a drive. A choice that cannot be set up is not kept.
    private func choose(_ option: SnipTranscription) {
        transcriptionStatus = nil
        guard option == .localHigh || option == .localLow else {
            model.settings.transcription = option
            return
        }
        settingUpTranscription = true
        Task {
            defer { settingUpTranscription = false }
            guard await SnipTranscriber.requestPermission() else {
                transcriptionStatus = "Allow Speech Recognition for Diple in the Settings app, then pick this again."
                return
            }
            if option == .localHigh, await SnipTranscriber.availability().high == nil, #available(iOS 26.0, *) {
                do {
                    try await SnipTranscriber.installModel()
                } catch {
                    let reason = (error as? SnipTranscriber.Failure)?.message ?? error.localizedDescription
                    transcriptionStatus = "The speech model couldn't be downloaded: \(reason)"
                    return
                }
            }
            model.settings.transcription = option
            // Snips that failed for want of a working choice can go through now.
            await model.retryUnfinishedSnips()
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }

        if let abs = model.abs {
            do {
                let libraries = try await abs.libraries()
                absStatus = "Connected. \(libraries.count) \(libraries.count == 1 ? "library" : "libraries")."
                // On a fresh install the on-phone choice is selected but was never set up, and the
                // first snip would fail for want of permission. Set it up now, here in Settings.
                if model.settings.transcription != .openAI, SnipTranscriber.permissionNotAsked {
                    choose(model.settings.transcription)
                }
            } catch {
                absStatus = error.localizedDescription
            }
        } else {
            absStatus = "Enter an address and an API key."
        }
    }
}

private extension View {
    func serverField() -> some View {
        textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
    }
}
