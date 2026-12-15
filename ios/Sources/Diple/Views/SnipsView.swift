import DipleCore
import SwiftUI

/// Snips to review, and snips already kept.
struct SnipsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme

    @State private var showSaved = false
    @State private var toReview: [SnipSummary] = []
    @State private var saved: [SnipSummary] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var exportMode: ExportMode?

    private var shown: [SnipSummary] { showSaved ? saved : toReview }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            Section {
                Picker("Show", selection: $showSaved) {
                    Text("To review\(toReview.isEmpty ? "" : " (\(toReview.count))")").tag(false)
                    Text("Saved").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            Group {
                rows
            }
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.separator)
        }
        .themedScreen()
        .navigationTitle("Snips")
        .searchable(text: $query, prompt: "Search quotes, notes, titles")
        .onChange(of: query) { _, _ in
            // Wait for a pause in typing before searching.
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                await load()
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        exportMode = .keep
                    } label: {
                        Label("Export…", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        exportMode = .delete
                    } label: {
                        Label("Export and delete…", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Export")
            }
        }
        .sheet(item: $exportMode) { mode in
            ExportSheet(mode: mode, saved: showSaved, query: search) {
                Task { await load() }
            }
            .environmentObject(model)
            .themed(Theme.named(model.settings.theme))
        }
        .onAppear { Task { await load() } }
        // A snip finishing in the background, or a new press, shows up without a pull.
        .onChange(of: model.snipRevision) { _, _ in
            Task { await load() }
        }
        .refreshable {
            await model.retryUnfinishedSnips()
            await load()
        }
    }

    @ViewBuilder
    private var rows: some View {
        Section {
            if shown.isEmpty && loaded && !search.isEmpty {
                Text("No snips match “\(search)”.").foregroundStyle(.secondary)
            } else if shown.isEmpty && loaded {
                Text(showSaved ? "Nothing saved yet. Approve a snip to keep it here." : "Nothing to review.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(shown) { snip in
                    NavigationLink {
                        ReviewView(snipID: snip.id)
                    } label: {
                        SnipRow(snip: snip, showSource: true, working: model.transcribing.contains(snip.id))
                    }
                    .swipeActions {
                        Button("Discard", role: .destructive) {
                            Task { await discard(snip) }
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
    }

    private func load() async {
        let asked = search
        let lists = await model.snipLists(query: asked)
        // A slower answer to an older search must not replace a newer one.
        guard asked == search else { return }
        (toReview, saved) = (lists.toReview, lists.saved)
        loaded = true
    }

    private func discard(_ snip: SnipSummary) async {
        await model.deleteSnip(id: snip.id)
        toReview.removeAll { $0.id == snip.id }
        saved.removeAll { $0.id == snip.id }
    }
}

struct SnipRow: View {
    let snip: SnipSummary
    let showSource: Bool
    /// True while the phone is cutting and transcribing this snip.
    var working = false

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
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        var parts: [String] = []
        if showSource, !snip.sourceLabel.isEmpty { parts.append(snip.sourceLabel) }
        parts.append(formatTime(snip.itemStartS))
        if snip.textEdited == true { parts.append("Edited") }
        if let note = snip.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}
