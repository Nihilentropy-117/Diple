import DipleCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var absStatus: String?
    @State private var dipleStatus: String?
    @State private var testing = false
    @State private var dictationStatus: String?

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
            if let absStatus {
                Text(absStatus).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Audiobookshelf")
        } footer: {
            Text("Create a key in Audiobookshelf under Settings, API Keys.")
        }

        Section {
            TextField("Address, e.g. 10.0.0.5:8787", text: $model.settings.dipleAddress)
                .serverField()
            SecureField("Token", text: $model.dipleToken)
            if let dipleStatus {
                Text(dipleStatus).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Diple server")
        } footer: {
            Text("The DIPLE_TOKEN value from the server's .env file.")
        }

        Section {
            Button {
                Task { await test() }
            } label: {
                if testing {
                    ProgressView()
                } else {
                    Text("Test connections")
                }
            }
            .disabled(testing)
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
                Text("Server default").tag(Double?.none)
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
            LabeledContent("In use", value: ByteCountFormatter.string(fromByteCount: downloads.totalBytes, countStyle: .file))
        } header: {
            Text("Downloads")
        } footer: {
            Text("Over the limit, finished items are removed first, then the least recently played. Pinned items, whatever is playing, and anything with a snip waiting to upload are never removed.")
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

    private func test() async {
        testing = true
        defer { testing = false }

        if let abs = model.abs {
            do {
                let libraries = try await abs.libraries()
                absStatus = "Connected. \(libraries.count) \(libraries.count == 1 ? "library" : "libraries")."
            } catch {
                absStatus = error.localizedDescription
            }
        } else {
            absStatus = "Enter an address and an API key."
        }

        if let diple = model.diple {
            do {
                try await diple.verify()
                dipleStatus = "Connected."
                await model.flush()
            } catch {
                dipleStatus = error.localizedDescription
            }
        } else {
            dipleStatus = "Enter an address."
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
