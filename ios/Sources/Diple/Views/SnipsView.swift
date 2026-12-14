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
    @State private var loaded = false

    private var shown: [SnipSummary] { showSaved ? saved : toReview }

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
        .onAppear { Task { await load() } }
        .refreshable {
            await model.flush()
            await load()
        }
    }

    @ViewBuilder
    private var rows: some View {
        if !model.pending.isEmpty && !showSaved {
            Section {
                ForEach(model.pending) { snip in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(snip.title)
                        Text("At \(formatTime(snip.request.positionS))").font(.caption).foregroundStyle(.secondary)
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

        Section {
            if model.diple == nil {
                Text("Add your Diple server in Settings.").foregroundStyle(.secondary)
            } else if let errorText {
                Text(errorText).foregroundStyle(.secondary)
            } else if shown.isEmpty && loaded {
                Text(showSaved ? "Nothing saved yet. Approve a snip to keep it here." : "Nothing to review.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(shown) { snip in
                    NavigationLink {
                        ReviewView(snipID: snip.id)
                    } label: {
                        SnipRow(snip: snip, showSource: true)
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
        guard let diple = model.diple else { return }
        do {
            async let open = diple.recent(limit: 200, reviewed: false)
            async let kept = diple.recent(limit: 200, reviewed: true)
            (toReview, saved) = try await (open, kept)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
        loaded = true
    }

    private func discard(_ snip: SnipSummary) async {
        guard let diple = model.diple else { return }
        do {
            try await diple.delete(id: snip.id)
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
        parts.append(formatTime(snip.startS ?? snip.positionS))
        if snip.textEdited == true { parts.append("Edited") }
        if let note = snip.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}
