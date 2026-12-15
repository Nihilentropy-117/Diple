import DipleCore
import SwiftUI
import UniformTypeIdentifiers

enum ExportMode: String, Identifiable {
    /// Export and keep every snip.
    case keep
    /// Export, then delete what was exported from the phone.
    case delete

    var id: String { rawValue }
}

extension UTType {
    /// Markdown has no constant of its own; the system knows it by its extension.
    static let markdownFile = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
}

/// Hands a finished export, a folder or a single file in the temporary directory, to the system's
/// save dialog.
struct ExportedFiles: FileDocument {
    static let readableContentTypes: [UTType] = [.folder, .commaSeparatedText, .zip, .markdownFile]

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

/// The work behind the export sheet: gather every matching snip, build the files, and, for
/// "Export and delete", remove from the phone exactly what was saved.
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
    /// Finished snips in scope, in the order of the arrangement. Exactly these are exported.
    @Published private(set) var snips: [SnipSummary] = []
    /// Those snips as the Snips screen arranges them. Dates are spelled out: "Today" would not stay true.
    private var tree: [SnipFolder] = []
    /// Snips in scope that are not transcribed yet. They are neither exported nor deleted.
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

    func load(_ model: AppModel, saved: Bool, query: String, filter: SnipFilter, sort: SnipSort) async {
        phase = .loading
        let all = filter.apply(await model.allSnips(reviewed: saved, query: query))
        let ready = all.filter(\.isReady)
        leftOut = all.count - ready.count
        tree = SnipBrowse.tree(ready, sort: sort, relativeDates: false)
        snips = tree.flatMap(\.allSnips)
        phase = .ready
    }

    /// Write the export into a temporary folder. True when it is ready for the save dialog.
    /// `details` are the phrases a single document prints under its title.
    func build(_ model: AppModel, format: ExportFormat, includeClips: Bool, details: [String]) async -> Bool {
        guard !snips.isEmpty else { return false }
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

            case .document:
                try files.createDirectory(at: root, withIntermediateDirectories: true)
                let name = SnipExport.documentFileName(exportedAt: now)
                let file = root.appendingPathComponent(name)
                try Data(SnipExport.document(tree, details: details, exportedAt: now).utf8).write(to: file, options: .atomic)
                document = ExportedFiles(url: file)
                contentType = .markdownFile
                fileName = String(name.dropLast(3))  // the dialog adds ".md" back

            case .markdown, .zip:
                let name = SnipExport.folderName(exportedAt: now)
                let folder = root.appendingPathComponent(name, isDirectory: true)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                for file in SnipExport.files(tree, clips: includeClips, exportedAt: now) {
                    let target = file.path.reduce(folder) { $0.appendingPathComponent($1) }
                    try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(file.text.utf8).write(to: target, options: .atomic)
                }
                if includeClips {
                    let clips = folder.appendingPathComponent(SnipExport.clipsFolderName, isDirectory: true)
                    try files.createDirectory(at: clips, withIntermediateDirectories: true)
                    try await cutClips(model, into: clips)
                }
                if format == .zip {
                    phase = .working("Zipping…")
                    let archive = root.appendingPathComponent(SnipExport.zipFileName(exportedAt: now))
                    // Off the main thread: with clips there can be a lot to read.
                    try await Task.detached { try ZipArchive.write(folder: folder, to: archive, modified: now) }.value
                    document = ExportedFiles(url: archive)
                    contentType = .zip
                } else {
                    document = ExportedFiles(url: folder)
                    contentType = .folder
                }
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

    /// Each clip is cut from the audio kept with its snip. One missing clip fails the whole
    /// export: with "Export and delete" a clip left out here would be gone for good.
    private func cutClips(_ model: AppModel, into folder: URL) async throws {
        for (i, snip) in snips.enumerated() {
            phase = .working("Cutting clips: \(i) of \(snips.count)")
            try await model.exportClip(for: snip, to: folder.appendingPathComponent(SnipExport.clipFileName(snip)))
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
            var deleted = 0
            for (i, snip) in snips.enumerated() {
                phase = .working("Deleting \(i + 1) of \(snips.count)")
                if await model.deleteSnip(id: snip.id) { deleted += 1 }
            }
            let stayed = snips.count - deleted
            phase = .finished(
                stayed == 0
                    ? "Exported and deleted \(count)."
                    : "Exported \(count). \(stayed) could not be deleted and \(stayed == 1 ? "is" : "are") still on this phone.")
        }
    }

    func cleanUp() {
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        workDir = nil
        document = nil
    }
}

/// Choose a format, then save the snips the Snips screen is showing, arranged as it arranges them.
struct ExportSheet: View {
    let mode: ExportMode
    /// Which tab was showing: Saved (true) or To review (false).
    let saved: Bool
    let query: String
    let filter: SnipFilter
    let sort: SnipSort
    /// Called when the sheet closes after an export, so the list behind it can reload.
    let onDone: () -> Void

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @StateObject private var job = ExportJob()
    @State private var format: ExportFormat = .zip
    @State private var includeClips = false
    @State private var showExporter = false

    /// The tab, the search, the filters and the sort, each in a few words.
    private var details: [String] {
        var parts = [saved ? "Saved" : "To review"]
        if !query.isEmpty { parts.append("matching “\(query)”") }
        parts += filter.labels()
        parts.append("sorted by \(sort.label.lowercased())")
        return parts
    }

    private var scope: String {
        (details + ["\(job.snips.count) snip\(job.snips.count == 1 ? "" : "s")"]).joined(separator: " · ")
    }

    private var formatNote: String {
        switch format {
        case .zip:
            return "One zip archive of Markdown files, in the folders of the current sort: \(layoutNote) Works with Obsidian, Logseq and any text editor."
        case .markdown:
            return "A folder of Markdown files, in the folders of the current sort: \(layoutNote)"
        case .document:
            return "One Markdown file with every quote, a table of contents, and a heading for each folder of the current sort. Audio clips are not included."
        case .csv:
            return "One spreadsheet with a row per snip. Audio clips are not included."
        }
    }

    private var layoutNote: String {
        switch sort {
        case .source: return "a folder per show with a file per episode, and a file per book."
        case .author: return "a folder per author, then a folder per show with a file per episode, and a file per book."
        case .newest, .oldest: return "a file per month."
        case .longest, .shortest: return "a file per length."
        }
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
        .task { await job.load(model, saved: saved, query: query, filter: filter, sort: sort) }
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
            if format.takesClips {
                Toggle("Include audio clips", isOn: $includeClips)
            }
        } footer: {
            Text(formatNote)
        }
        .disabled(job.isBusy || isFinished)

        Section {
            switch job.phase {
            case .loading:
                Label("Counting snips…", systemImage: "hourglass").foregroundStyle(.secondary)
            default:
                Text(scope)
                if job.leftOut > 0 {
                    Text("\(job.leftOut) not transcribed yet \(job.leftOut == 1 ? "is" : "are") left out, and will not be deleted.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("What is exported")
        } footer: {
            Text("The export covers what the Snips screen was showing: the tab you were on, your search and your filters.")
        }

        if mode == .delete && !isFinished {
            Section {
                Label(
                    "After the export is saved, these snips and their audio are deleted from this phone. The export is then the only copy. This can't be undone.",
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
                        Task { await job.load(model, saved: saved, query: query, filter: filter, sort: sort) }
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
                if await job.build(model, format: format, includeClips: format.takesClips && includeClips, details: details) {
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
