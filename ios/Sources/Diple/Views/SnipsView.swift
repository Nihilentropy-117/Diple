import DipleCore
import SwiftUI

/// Snips waiting on the phone, snips to review, and snips already kept.
struct SnipsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme

    @State private var showSaved = false
    @State private var toReview: [SnipSummary] = []
    @State private var saved: [SnipSummary] = []
    @State private var errorText: String?
    /// Set while the lists come from the phone's copy: when that copy was fetched.
    @State private var offlineSince: Date?
    @State private var loaded = false
    @State private var query = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var exportMode: ExportMode?

    private var shown: [SnipSummary] { showSaved ? saved : toReview }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Snips still on the phone match on their title, their note, and the quote when the phone transcribed it.
    private var shownPending: [PendingSnip] {
        guard !search.isEmpty else { return model.pending }
        return model.pending.filter {
            $0.title.localizedCaseInsensitiveContains(search) || ($0.request.note ?? "").localizedCaseInsensitiveContains(search)
                || ($0.quote ?? "").localizedCaseInsensitiveContains(search)
        }
    }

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
            // Wait for a pause in typing before asking the server.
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
                .disabled(model.diple == nil)
            }
        }
        .sheet(item: $exportMode) { mode in
            ExportSheet(mode: mode, saved: showSaved, query: search) {
                Task {
                    await model.syncSnips(force: true)
                    await load()
                }
            }
            .environmentObject(model)
            .themed(Theme.named(model.settings.theme))
        }
        .onAppear { Task { await load() } }
        .refreshable {
            await model.flush()
            await model.syncSnips(force: true)
            await load()
        }
    }

    @ViewBuilder
    private var rows: some View {
        if !shownPending.isEmpty && !showSaved {
            Section {
                ForEach(shownPending) { snip in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(snip.title)
                        Text("At \(formatTime(snip.request.positionS))").font(.caption).foregroundStyle(.secondary)
                        if let quote = snip.quote, !quote.isEmpty {
                            Text(quote).font(.callout)
                        }
                        if model.transcribing.contains(snip.id) {
                            Text("Transcribing…").font(.caption).foregroundStyle(.secondary)
                        } else if snip.awaitingNote {
                            Text("Listening for a note…").font(.caption).foregroundStyle(.secondary)
                        } else if let note = snip.request.note, !note.isEmpty {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                        if let error = snip.lastError {
                            Text(error).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .swipeActions {
                        Button("Discard", role: .destructive) {
                            Task { await model.discard(snip) }
                        }
                    }
                }
                Button("Send now") {
                    Task {
                        await model.flush()
                        await load()
                    }
                }
            } header: {
                Text("Waiting to upload")
            } footer: {
                Text("Saved on this phone. They upload on their own once the server is reachable.")
            }
        }

        if let offlineSince {
            Section {
                Label(
                    "Offline. Showing snips as of \(offlineSince.formatted(date: .abbreviated, time: .shortened)). Changes sync when the server is back.",
                    systemImage: "wifi.slash"
                )
                .font(.footnote).foregroundStyle(.secondary)
            }
        }

        Section {
            if model.diple == nil {
                Text("Add your Diple server in Settings.").foregroundStyle(.secondary)
            } else if let errorText {
                Text(errorText).foregroundStyle(.secondary)
            } else if shown.isEmpty && loaded && !search.isEmpty {
                Text("No snips match “\(search)”.").foregroundStyle(.secondary)
            } else if shown.isEmpty && loaded {
                Text(showSaved ? "Nothing saved yet. Approve a snip to keep it here." : "Nothing to review.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(shown) { snip in
                    NavigationLink {
                        ReviewView(snipID: snip.id)
                    } label: {
                        SnipRow(snip: snip, showSource: true, unsynced: model.unsyncedSnips.contains(snip.id))
                    }
                    .swipeActions {
                        Button("Discard", role: .destructive) {
                            Task { await discard(snip) }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        guard model.diple != nil else { return }
        let asked = search
        do {
            let lists = try await model.snipLists(query: asked)
            // A slower answer to an older search must not replace a newer one.
            guard asked == search else { return }
            (toReview, saved, offlineSince) = (lists.toReview, lists.saved, lists.offlineSince)
            errorText = nil
        } catch {
            guard asked == search else { return }
            errorText = error.localizedDescription
        }
        loaded = true
    }

    private func discard(_ snip: SnipSummary) async {
        do {
            try await model.deleteSnip(id: snip.id)
            toReview.removeAll { $0.id == snip.id }
            saved.removeAll { $0.id == snip.id }
        } catch {
            model.show("Couldn't discard: \(error.localizedDescription)")
        }
    }
}

struct SnipRow: View {
    let snip: SnipSummary
    let showSource: Bool
    /// True when this phone holds changes to the snip that the server has not taken yet.
    var unsynced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if snip.isReady {
                if let text = snip.text, !text.isEmpty {
                    Text(text).lineLimit(4)
                } else {
                    Text("No speech found; the audio clip was still saved.").foregroundStyle(.secondary)
                }
            } else if snip.isFailed {
                Label(snip.error ?? "Processing failed", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(3)
            } else {
                Label("Processing…", systemImage: "hourglass").foregroundStyle(.secondary)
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
        if unsynced { parts.append("Waiting to sync") }
        return parts.joined(separator: " · ")
    }
}
