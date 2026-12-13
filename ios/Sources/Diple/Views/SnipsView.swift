import DipleCore
import SwiftUI

/// Snips still on the phone, and the most recent ones the server has finished.
struct SnipsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var recent: [SnipSummary] = []
    @State private var errorText: String?

    var body: some View {
        List {
            if !model.pending.isEmpty {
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
                    Text("These are saved on this phone and upload on their own once the server is reachable.")
                }
            }

            Section("Recent") {
                if model.diple == nil {
                    Text("Add your Diple server in Settings.").foregroundStyle(.secondary)
                } else if let errorText {
                    Text(errorText).foregroundStyle(.secondary)
                } else if recent.isEmpty {
                    Text("No snips yet. Double press ▶▶ while something is playing.").foregroundStyle(.secondary)
                } else {
                    ForEach(recent) { SnipRow(snip: $0, showSource: true) }
                }
            }
        }
        .navigationTitle("Snips")
        .task { await load() }
        .refreshable {
            await model.flush()
            await load()
        }
    }

    private func load() async {
        guard let diple = model.diple else { return }
        do {
            recent = try await diple.recent()
            errorText = nil
        } catch {
            errorText = error.localizedDescription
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
                    Text(text)
                } else {
                    Text("No speech found; the audio clip was still saved.").foregroundStyle(.secondary)
                }
            } else if snip.isFailed {
                Label(snip.error ?? "Processing failed", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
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
        if let note = snip.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}
