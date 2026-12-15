import DipleCore
import SwiftUI
import UniformTypeIdentifiers

enum ExportMode: String, Identifiable {
    /// Export and leave everything on the server.
    case keep
    /// Export, then delete what was exported from the server.
    case delete

    var id: String { rawValue }
}

/// Hands a finished export, a folder or a single file in the temporary directory, to the system's
/// save dialog.
struct ExportedFiles: FileDocument {
    static let readableContentTypes: [UTType] = [.folder, .commaSeparatedText]

    let url: URL

    init(url: URL) {
        self.url = url
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)  // exports are written, never opened
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: url, options: .immediate)
    }
}

/// The work behind the export sheet: fetch every matching snip, build the files, and, for
/// "Export and delete", remove from the server exactly what was saved.
@MainActor
final class ExportJob: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case working(String)
        /// The save dialog is up.
        case saving
        case finished(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .loading
    /// Finished snips in scope, grouped by book and in listening order. Exactly these are exported.
    @Published private(set) var snips: [SnipSummary] = []
    /// Snips in scope that are still processing or failed. They are neither exported nor deleted.
    @Published private(set) var leftOut = 0

    private(set) var document: ExportedFiles?
    private(set) var contentType: UTType = .folder
    private(set) var fileName = ""
    private var workDir: URL?

    var isBusy: Bool {
        switch phase {
        case .loading, .working, .saving: return true
        case .ready, .finished, .failed: return false
        }
    }

    func load(_ model: AppModel, saved: Bool, query: String) async {
        guard model.diple != nil else {
            phase = .failed("Add your Diple server in Settings.")
            return
        }
        phase = .loading
        do {
            // From the server, or from the phone's copy of it when the server is out of reach.
            let all = try await model.allSnips(reviewed: saved, query: query)
            let ready = all.filter(\.isReady)
            leftOut = all.count - ready.count
            snips = SnipExport.groups(ready).flatMap(\.snips)
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Write the export into a temporary folder. True when it is ready for the save dialog.
    func build(_ diple: DipleClient?, format: ExportFormat, includeClips: Bool) async -> Bool {
        guard let diple, !snips.isEmpty else { return false }
        cleanUp()
        phase = .working("Preparing…")
        let now = Date()
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("diple-export-\(UUID().uuidString)", isDirectory: true)
        workDir = root
        do {
            switch format {
            case .csv:
                try files.createDirectory(at: root, withIntermediateDirectories: true)
                let name = SnipExport.csvFileName(exportedAt: now)
                let file = root.appendingPathComponent(name)
                try Data(SnipExport.csv(snips).utf8).write(to: file, options: .atomic)
                document = ExportedFiles(url: file)
                contentType = .commaSeparatedText
                fileName = String(name.dropLast(4))  // the dialog adds ".csv" back

            case .markdown:
                let name = SnipExport.folderName(exportedAt: now)
                let folder = root.appendingPathComponent(name, isDirectory: true)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                let groups = SnipExport.groups(snips)
                for (group, file) in zip(groups, SnipExport.fileNames(groups)) {
                    let text = SnipExport.markdown(group, clipsFolder: includeClips ? "clips" : nil, exportedAt: now)
                    try Data(text.utf8).write(to: folder.appendingPathComponent(file), options: .atomic)
                }
                if includeClips {
                    let clips = folder.appendingPathComponent("clips", isDirectory: true)
                    try files.createDirectory(at: clips, withIntermediateDirectories: true)
                    try await downloadClips(diple, into: clips)
                }
                document = ExportedFiles(url: folder)
                contentType = .folder
                fileName = name
            }
            phase = .saving
            return true
        } catch {
            cleanUp()
            phase = .failed("Nothing was exported or deleted. \(error.localizedDescription)")
            return false
        }
    }

    /// Four at a time. One missing clip fails the whole export: with "Export and delete" a clip
    /// left out here would be gone for good.
    private func downloadClips(_ diple: DipleClient, into folder: URL) async throws {
        let total = snips.count
        var done = 0
        while done < total {
            phase = .working("Downloading clips: \(done) of \(total)")
            let batch = Array(snips[done..<min(done + 4, total)])
            try await withThrowingTaskGroup(of: Void.self) { group in
                for snip in batch {
                    let target = folder.appendingPathComponent(SnipExport.clipFileName(snip))
                    group.addTask { try await diple.downloadClip(id: snip.id, to: target) }
                }
                try await group.waitForAll()
            }
            done += batch.count
        }
    }

    /// The save dialog was dismissed without saving.
    func cancelled() {
        guard phase == .saving else { return }
        cleanUp()
        phase = .ready
    }

    /// The save dialog finished. Deleting happens only here, after a successful save.
    func saved(_ result: Result<URL, Error>, mode: ExportMode, model: AppModel) async {
        guard phase == .saving else { return }
        cleanUp()
        let count = "\(snips.count) snip\(snips.count == 1 ? "" : "s")"
        switch result {
        case .failure(let error):
            phase = .failed("The export wasn't saved, so nothing was deleted. \(error.localizedDescription)")
        case .success:
            guard mode == .delete else {
                phase = .finished("Exported \(count).")
                return
            }
            var failures = 0
            var reason = ""
            // One at a time: each delete rewrites a file beside the audio on the server.
            // With no server the deletes are queued on the phone and sent when it is back.
            for (i, snip) in snips.enumerated() {
                phase = .working("Deleting \(i + 1) of \(snips.count)")
                do {
                    try await model.deleteSnip(id: snip.id)
                } catch {
                    failures += 1
                    reason = error.localizedDescription
                }
            }
            let queued = snips.filter { model.unsyncedSnips.contains($0.id) }.count
            if failures == 0 && queued > 0 {
                phase = .finished("Exported \(count). The server is out of reach, so they are deleted from it when it is back.")
            } else if failures == 0 {
                phase = .finished("Exported and deleted \(count).")
            } else {
                phase = .finished(
                    "Exported \(count). Deleted \(snips.count - failures); \(failures) could not be deleted and are still on the server. \(reason)")
            }
        }
    }

    func cleanUp() {
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        workDir = nil
        document = nil
    }
}

/// Choose a format, then save the snips the Snips screen is showing.
struct ExportSheet: View {
    let mode: ExportMode
    /// Which tab was showing: Saved (true) or To review (false).
    let saved: Bool
    let query: String
    /// Called when the sheet closes after an export, so the list behind it can reload.
    let onDone: () -> Void

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @StateObject private var job = ExportJob()
    @State private var format: ExportFormat = .markdown
    @State private var includeClips = false
    @State private var showExporter = false

    private var scope: String {
        var parts = [saved ? "Saved" : "To review"]
        if !query.isEmpty { parts.append("matching “\(query)”") }
        parts.append("\(job.snips.count) snip\(job.snips.count == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }

    private var isFinished: Bool {
        if case .finished = job.phase { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    sections
                }
                .listRowBackground(theme.surface)
                .listRowSeparatorTint(theme.separator)
            }
            .themedScreen()
            .navigationTitle(mode == .delete ? "Export and delete" : "Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isFinished ? "Done" : "Cancel") { close() }
                        .disabled(job.isBusy)
                }
            }
        }
        .interactiveDismissDisabled(job.isBusy)
        .task { await job.load(model, saved: saved, query: query) }
        .fileExporter(
            isPresented: $showExporter,
            document: job.document,
            contentTypes: [job.contentType],
            defaultFilename: job.fileName,
            onCompletion: { result in
                Task { await job.saved(result, mode: mode, model: model) }
            },
            onCancellation: {
                job.cancelled()
            }
        )
        .onDisappear { job.cleanUp() }
    }

    @ViewBuilder
    private var sections: some View {
        Section {
            Picker("Format", selection: $format) {
                ForEach(ExportFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if format == .markdown {
                Toggle("Include audio clips", isOn: $includeClips)
            }
        } footer: {
            Text(
                format == .markdown
                    ? "One Markdown file per book or episode, with quotes in listening order. Works with Obsidian, Logseq and any text editor."
                    : "One spreadsheet with a row per snip. Audio clips are not included.")
        }
        .disabled(job.isBusy || isFinished)

        Section {
            switch job.phase {
            case .loading:
                Label("Counting snips…", systemImage: "hourglass").foregroundStyle(.secondary)
            default:
                Text(scope)
                if job.leftOut > 0 {
                    Text("\(job.leftOut) still processing or failed \(job.leftOut == 1 ? "is" : "are") left out, and will not be deleted.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("What is exported")
        } footer: {
            Text("The export covers what the Snips screen was showing: the tab you were on and your search.")
        }

        if mode == .delete && !isFinished {
            Section {
                Label(
                    "After the export is saved, these snips and their audio clips are deleted from the server. This can't be undone.",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.red)
            }
        }

        Section {
            switch job.phase {
            case .working(let message):
                Label(message, systemImage: "hourglass").foregroundStyle(.secondary)
            case .saving:
                Label("Choose where to save…", systemImage: "folder").foregroundStyle(.secondary)
            case .finished(let message):
                Label(message, systemImage: "checkmark.circle")
                Button("Done") { close() }
            case .failed(let message):
                Text(message).foregroundStyle(.orange)
                if job.snips.isEmpty {
                    Button("Try again") {
                        Task { await job.load(model, saved: saved, query: query) }
                    }
                } else {
                    startButton
                }
            case .loading, .ready:
                startButton
            }
        }
    }

    private var startButton: some View {
        Button(mode == .delete ? "Export and delete" : "Export", role: mode == .delete ? .destructive : nil) {
            Task {
                if await job.build(model.diple, format: format, includeClips: format == .markdown && includeClips) {
                    showExporter = true
                }
            }
        }
        .disabled(job.isBusy || job.snips.isEmpty)
    }

    private func close() {
        let exported = isFinished
        dismiss()
        if exported { onDone() }
    }
}
