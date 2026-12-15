import DipleCore
import SwiftUI

/// What the Snips screen is showing: both tabs, narrowed by the search and the filters, and
/// arranged by the sort. The folders pushed on top of the screen read the same arrangement.
@MainActor
final class SnipBrowser: ObservableObject {
    @Published var showSaved = false {
        didSet { if showSaved != oldValue { arrange() } }
    }
    @Published var filter = SnipFilter() {
        didSet { if filter != oldValue { arrange() } }
    }
    @Published var sort: SnipSort = .newest {
        didSet { if sort != oldValue { arrange() } }
    }
    @Published var query = ""

    @Published private(set) var toReview: [SnipSummary] = []
    @Published private(set) var saved: [SnipSummary] = []
    /// The snips of the tab in view that pass the filters.
    @Published private(set) var shown: [SnipSummary] = []
    @Published private(set) var tree: [SnipFolder] = []
    @Published private(set) var loaded = false

    var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load(_ model: AppModel) async {
        let asked = search
        let lists = await model.snipLists(query: asked)
        // A slower answer to an older search must not replace a newer one.
        guard asked == search else { return }
        (toReview, saved) = (lists.toReview, lists.saved)
        loaded = true
        arrange()
    }

    func discard(_ snip: SnipSummary, _ model: AppModel) async {
        guard await model.deleteSnip(id: snip.id) else { return }
        toReview.removeAll { $0.id == snip.id }
        saved.removeAll { $0.id == snip.id }
        arrange()
    }

    /// Delete every snip the screen is showing.
    func deleteShown(_ model: AppModel) async {
        let ids = shown.map(\.id)
        guard !ids.isEmpty, await model.deleteSnips(ids: ids) else { return }
        await load(model)
    }

    private func arrange() {
        shown = filter.apply(showSaved ? saved : toReview)
        tree = SnipBrowse.tree(shown, sort: sort)
    }
}

/// A folder of the Snips screen to open: a show, an episode, a book, an author.
struct SnipFolderRoute: Hashable {
    let id: String
    let title: String
}

/// Snips to review, and snips already kept: sorted, filtered, and filed into folders.
struct SnipsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme

    @StateObject private var browser = SnipBrowser()
    @State private var searchTask: Task<Void, Never>?
    @State private var exporting = false
    @State private var confirmingDelete = false
    @State private var choosingRange = false

    /// Folders to open when the sort nests and nothing is searched. A search lays every match out
    /// under its heading, so the quotes themselves can be read.
    private var showFolders: Bool { browser.sort.hasFolders && browser.search.isEmpty }

    var body: some View {
        List {
            Section {
                Picker("Show", selection: $browser.showSaved) {
                    Text("To review\(browser.toReview.isEmpty ? "" : " (\(browser.toReview.count))")").tag(false)
                    Text("Saved").tag(true)
                }
                .pickerStyle(.segmented)
                if browser.filter.isActive {
                    chips
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)

            if let problem = model.snipProblem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Dismiss") { model.snipProblem = nil }
                }
                .listRowBackground(theme.surface)
                .listRowSeparatorTint(theme.separator)
            }

            Group {
                content
            }
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.separator)
        }
        .themedScreen()
        .navigationTitle("Snips")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: SnipFolderRoute.self) { route in
            SnipFolderView(route: route, browser: browser)
        }
        .searchable(text: $browser.query, prompt: "Search quotes, notes, titles")
        .onChange(of: browser.query) { _, _ in
            // Wait for a pause in typing before searching.
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                await browser.load(model)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { arrangeMenu }
            ToolbarItem(placement: .topBarTrailing) { exportButton }
            // Apart from the others, so it is not pressed by a slip of the thumb.
            ToolbarItem(placement: .topBarLeading) { deleteButton }
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button(deleteTitle, role: .destructive) {
                Task { await browser.deleteShown(model) }
            }
        } message: {
            Text("\(deleteScope) These snips and their audio are removed from this phone. Anything not exported is gone for good.")
        }
        .sheet(isPresented: $exporting) {
            ExportSheet(saved: browser.showSaved, query: browser.search, filter: browser.filter, sort: browser.sort)
                .environmentObject(model)
                .themed(Theme.named(model.settings.theme))
        }
        .sheet(isPresented: $choosingRange) {
            DateRangeSheet(period: browser.filter.period) { from, to in
                browser.filter.period = .custom(from: from, to: to)
            }
            .themed(Theme.named(model.settings.theme))
        }
        .onAppear {
            browser.sort = model.settings.snipSort
            Task { await browser.load(model) }
        }
        // A snip finishing in the background, or a new press, shows up without a pull.
        .onChange(of: model.snipRevision) { _, _ in
            Task { await browser.load(model) }
        }
        .refreshable {
            await model.retryUnfinishedSnips()
            await browser.load(model)
        }
    }

    // MARK: Rows

    @ViewBuilder
    private var content: some View {
        if browser.shown.isEmpty {
            Section {
                if browser.loaded { emptyState }
            }
        } else if showFolders {
            folders
        } else {
            ForEach(headings) { heading in
                Section {
                    SnipRows(
                        snips: heading.folder.snips, showSource: heading.folder.kind == .heading,
                        showLength: browser.sort == .longest || browser.sort == .shortest, browser: browser)
                } header: {
                    HStack {
                        Text(heading.title)
                        Spacer()
                        Text("\(heading.folder.count)").monospacedDigit()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var folders: some View {
        let shows = browser.tree.filter { $0.kind == .show }
        let books = browser.tree.filter { $0.kind == .book }
        if browser.sort == .source, !shows.isEmpty, !books.isEmpty {
            // Both kinds at once: keep the shows together and the books together.
            folderSection(shows, title: "Podcasts")
            folderSection(books, title: "Audiobooks")
        } else {
            folderSection(browser.tree, title: nil)
        }
    }

    private func folderSection(_ folders: [SnipFolder], title: String?) -> some View {
        Section {
            ForEach(folders) { folder in
                NavigationLink(value: SnipFolderRoute(id: folder.id, title: folder.title)) {
                    SnipFolderRow(folder: folder)
                }
            }
        } header: {
            if let title {
                HStack {
                    Text(title)
                    Spacer()
                    Text("\(folders.reduce(0) { $0 + $1.count })").monospacedDigit()
                }
            }
        }
    }

    private struct Heading: Identifiable {
        let id: String
        let title: String
        let folder: SnipFolder
    }

    /// Every folder that holds snips, named by the folders above it: "Show · Episode".
    private var headings: [Heading] {
        var out: [Heading] = []
        func walk(_ folders: [SnipFolder], _ path: [String]) {
            for folder in folders {
                let here = path + [folder.title]
                if folder.folders.isEmpty {
                    out.append(Heading(id: folder.id, title: here.joined(separator: " · "), folder: folder))
                } else {
                    walk(folder.folders, here)
                }
            }
        }
        walk(browser.tree, [])
        return out
    }

    @ViewBuilder
    private var emptyState: some View {
        let tab = browser.showSaved ? browser.saved : browser.toReview
        if !tab.isEmpty {
            // The filters, not the search, hid what there is.
            VStack(alignment: .leading, spacing: 8) {
                Text("No snips match these filters.").foregroundStyle(.secondary)
                Button("Clear filters") { browser.filter = SnipFilter() }
            }
        } else if !browser.search.isEmpty {
            Text("No snips match “\(browser.search)”.").foregroundStyle(.secondary)
        } else {
            Text(browser.showSaved ? "Nothing saved yet. Approve a snip to keep it here." : "Nothing to review.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Filters

    /// The filters that are on, each one tap from off.
    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if browser.filter.kind != .all {
                    chip(browser.filter.kind.label) { browser.filter.kind = .all }
                }
                if browser.filter.period != .any {
                    chip(browser.filter.periodLabel()) { browser.filter.period = .any }
                }
                if browser.filter.notedOnly {
                    chip("With a note") { browser.filter.notedOnly = false }
                }
                if browser.filter.editedOnly {
                    chip("Edited") { browser.filter.editedOnly = false }
                }
                Text("\(browser.shown.count) snip\(browser.shown.count == 1 ? "" : "s")")
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.top, 10)
        }
    }

    private func chip(_ label: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 4) {
                Text(label)
                Image(systemName: "xmark").font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background((theme.accent ?? Color.accentColor).opacity(0.18), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove filter: \(label)")
    }

    private var arrangeMenu: some View {
        Menu {
            Picker(
                "Sort by",
                selection: Binding(
                    get: { browser.sort },
                    set: {
                        browser.sort = $0
                        model.settings.snipSort = $0
                    })
            ) {
                ForEach(SnipSort.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)

            Section("Filter") {
                Picker("From", selection: $browser.filter.kind) {
                    ForEach(SnipFilter.Kind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)

                Picker("Snipped", selection: $browser.filter.period) {
                    ForEach([SnipFilter.Period.any, .today, .week, .month, .year], id: \.self) { Text($0.label).tag($0) }
                    if case .custom = browser.filter.period {
                        Text(browser.filter.periodLabel()).tag(browser.filter.period)
                    }
                }
                .pickerStyle(.menu)

                Button {
                    choosingRange = true
                } label: {
                    Label("Date range…", systemImage: "calendar")
                }
                Toggle("With a note", isOn: $browser.filter.notedOnly)
                Toggle("Edited quotes", isOn: $browser.filter.editedOnly)
            }

            if browser.filter.isActive {
                Button(role: .destructive) {
                    browser.filter = SnipFilter()
                } label: {
                    Label("Clear filters", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: browser.filter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .accessibilityLabel("Sort and filter")
    }

    private var exportButton: some View {
        Button {
            exporting = true
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .accessibilityLabel("Export")
    }

    /// Deletes what the screen is showing: the tab in view, narrowed by the search and the filters.
    private var deleteButton: some View {
        Button(role: .destructive) {
            confirmingDelete = true
        } label: {
            Image(systemName: "trash")
        }
        .disabled(browser.shown.isEmpty)
        .accessibilityLabel("Delete the snips shown")
    }

    private var deleteTitle: String {
        "Delete \(browser.shown.count) snip\(browser.shown.count == 1 ? "" : "s")"
    }

    /// Which snips the delete covers, in a sentence.
    private var deleteScope: String {
        var parts = [browser.showSaved ? "Saved" : "To review"]
        if !browser.search.isEmpty { parts.append("matching “\(browser.search)”") }
        parts += browser.filter.labels()
        let narrowed = parts.count > 1
        return "\(narrowed ? "Only the snips showing" : "Every snip in this tab"): \(parts.joined(separator: ", "))."
    }
}

/// One folder opened: its episodes or books to open in turn, or its snips.
struct SnipFolderView: View {
    let route: SnipFolderRoute
    @ObservedObject var browser: SnipBrowser

    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme

    /// Looked up fresh, so the folder follows snips being reviewed, discarded and finished.
    private var folder: SnipFolder? { SnipBrowse.find(route.id, in: browser.tree) }

    var body: some View {
        List {
            if let folder {
                Section {
                    if folder.folders.isEmpty {
                        SnipRows(snips: folder.snips, showSource: false, showLength: false, browser: browser)
                    } else {
                        ForEach(folder.folders) { inner in
                            NavigationLink(value: SnipFolderRoute(id: inner.id, title: inner.title)) {
                                SnipFolderRow(folder: inner)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(folder.subtitle ?? "")
                        Spacer()
                        Text("\(folder.count) snip\(folder.count == 1 ? "" : "s")").monospacedDigit()
                    }
                }
                .listRowBackground(theme.surface)
                .listRowSeparatorTint(theme.separator)
            }
        }
        .themedScreen()
        .navigationTitle(folder?.title ?? route.title)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if folder == nil { ContentUnavailableView("Nothing here now", systemImage: "folder") }
        }
        .onChange(of: model.snipRevision) { _, _ in
            Task { await browser.load(model) }
        }
        .refreshable {
            await model.retryUnfinishedSnips()
            await browser.load(model)
        }
    }
}

/// A folder as a row: its cover or an icon, what it is, and how many snips are inside.
struct SnipFolderRow: View {
    let folder: SnipFolder

    var body: some View {
        HStack(spacing: 12) {
            if folder.kind == .show || folder.kind == .book, let itemID = folder.itemID {
                CoverView(itemID: itemID)
            } else {
                Image(systemName: icon).font(.title3).foregroundStyle(.secondary).frame(width: 48, height: 48)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(folder.title).lineLimit(2)
                if !caption.isEmpty {
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Text("\(folder.count)").foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch folder.kind {
        case .show: return "mic"
        case .book: return "book"
        case .episode: return "waveform"
        case .author: return "person"
        case .heading: return "folder"
        }
    }

    private var caption: String {
        var parts: [String] = []
        let inside = folder.folders.count
        switch folder.kind {
        case .show:
            if let host = folder.subtitle { parts.append(host) }
            parts.append("\(inside) episode\(inside == 1 ? "" : "s")")
        case .book:
            if let author = folder.subtitle { parts.append(author) }
        case .author:
            parts.append("\(inside) title\(inside == 1 ? "" : "s")")
        case .episode, .heading:
            break
        }
        if let latest = folder.latest.flatMap(SnipRow.shortDate) { parts.append("Last snip \(latest)") }
        return parts.joined(separator: " · ")
    }
}

/// Snips as rows that open the review screen, with their swipe actions.
struct SnipRows: View {
    let snips: [SnipSummary]
    let showSource: Bool
    let showLength: Bool
    @ObservedObject var browser: SnipBrowser

    @EnvironmentObject private var model: AppModel

    var body: some View {
        ForEach(snips) { snip in
            NavigationLink {
                ReviewView(snipID: snip.id)
            } label: {
                SnipRow(
                    snip: snip, showSource: showSource, working: model.transcribing.contains(snip.id), showDate: true,
                    showLength: showLength)
            }
            .swipeActions {
                Button("Discard", role: .destructive) {
                    Task { await browser.discard(snip, model) }
                }
                if snip.isFailed {
                    Button("Try again") {
                        Task { await model.retrySnip(id: snip.id) }
                    }
                }
            }
        }
    }
}

/// Pick the first and last day of a custom date filter.
struct DateRangeSheet: View {
    let onApply: (Date, Date) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var from: Date
    @State private var to: Date

    init(period: SnipFilter.Period, onApply: @escaping (Date, Date) -> Void) {
        self.onApply = onApply
        if case .custom(let from, let to) = period {
            _from = State(initialValue: from)
            _to = State(initialValue: to)
        } else {
            let now = Date()
            _from = State(initialValue: Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now)
            _to = State(initialValue: now)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("From", selection: $from, in: ...to, displayedComponents: .date)
                    DatePicker("To", selection: $to, in: from..., displayedComponents: .date)
                } footer: {
                    Text("Shows snips made from the first day through the last.")
                }
                .listRowBackground(theme.surface)
                .listRowSeparatorTint(theme.separator)
            }
            .themedScreen()
            .navigationTitle("Date range")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        onApply(from, to)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct SnipRow: View {
    let snip: SnipSummary
    let showSource: Bool
    /// True while the phone is cutting and transcribing this snip.
    var working = false
    /// Add the day the snip was made to the caption.
    var showDate = false
    /// Add how long the snip runs to the caption.
    var showLength = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if snip.isReady {
                if let text = snip.text, !text.isEmpty {
                    Text(text).lineLimit(4)
                } else {
                    Text("No speech found; the audio was still saved.").foregroundStyle(.secondary)
                }
            } else if snip.isFailed && !working {
                Label(snip.error ?? "Couldn't be transcribed", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(3)
            } else {
                Label(working ? "Transcribing…" : "Waiting to be transcribed", systemImage: "hourglass").foregroundStyle(.secondary)
            }
            if let note = snip.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                Label(note, systemImage: "note.text").font(.caption).lineLimit(2)
            }
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        var parts: [String] = []
        if showSource, !snip.sourceLabel.isEmpty { parts.append(snip.sourceLabel) }
        parts.append(formatTime(snip.itemStartS))
        if showLength, let length = snip.durationS { parts.append("\(Int(length.rounded())) s long") }
        if showDate, let made = snip.createdAt.flatMap(Self.shortDate) { parts.append(made) }
        if snip.textEdited == true { parts.append("Edited") }
        return parts.joined(separator: " · ")
    }

    /// "Dec 14", with the year once it is not this one.
    static func shortDate(_ timestamp: String) -> String? {
        guard let date = SnipSummary.date(from: timestamp) else { return nil }
        let thisYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        return date.formatted(thisYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
    }
}
