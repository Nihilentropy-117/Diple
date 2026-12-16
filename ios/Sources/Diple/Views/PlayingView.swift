import DipleCore
import SwiftUI

/// The Playing tab. With something loaded it is the play screen; with nothing loaded it is the
/// play history, so a listener coming back to the app can pick up where they stopped.
struct PlayingView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: Player

    var body: some View {
        NavigationStack {
            Group {
                if player.nowPlaying != nil {
                    PlayerView()
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button {
                                    model.showingHistory = true
                                } label: {
                                    Image(systemName: "clock.arrow.circlepath")
                                }
                                .accessibilityLabel("History")
                            }
                        }
                } else {
                    HistoryView().withMiniPlayer()
                }
            }
            .navigationTitle("Playing")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $model.showingHistory) {
                HistoryView()
                    .withMiniPlayer()
                    .navigationTitle("History")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

/// Everything this phone has played, newest first, with the latest set apart and ready to resume.
struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme

    var body: some View {
        let entries = model.history.entries
        List {
            Group {
                if let latest = entries.first {
                    Section { LastPlayedCard(entry: latest) }
                    if entries.count > 1 {
                        Section("Earlier") {
                            ForEach(Array(entries.dropFirst())) { entry in
                                HistoryRow(entry: entry)
                            }
                        }
                    }
                } else {
                    Section {
                        ContentUnavailableView(
                            "Nothing played yet", systemImage: "headphones",
                            description: Text("Start a book or an episode and it will wait here for you."))
                    }
                }
            }
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.separator)
        }
        .themedScreen()
    }
}

/// "1:02:03 of 9:00:00", or that it was heard to the end.
private func progressText(_ entry: PlayedEntry) -> String {
    if entry.isFinished { return "Finished" }
    guard entry.duration > 0 else { return formatTime(entry.position) }
    return "\(formatTime(entry.position)) of \(formatTime(entry.duration))"
}

/// The most recent thing played: large, with one big button to carry on.
private struct LastPlayedCard: View {
    let entry: PlayedEntry

    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                CoverView(itemID: entry.itemID, size: 112)
                VStack(alignment: .leading, spacing: 4) {
                    Text("LAST PLAYED").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(entry.title).font(.title3.weight(.semibold)).lineLimit(3)
                    if !entry.author.isEmpty {
                        Text(entry.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }

            VStack(spacing: 4) {
                ProgressView(value: entry.fraction)
                HStack {
                    Text(progressText(entry))
                    Spacer()
                    Text(entry.playedAt.formatted(.relative(presentation: .named)))
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }

            Button {
                Task { await model.resume(entry) }
            } label: {
                HStack(spacing: 8) {
                    if model.resumingID == entry.id {
                        ProgressView()
                    } else {
                        Image(systemName: "play.fill")
                    }
                    Text(entry.isFinished ? "Play again" : "Resume")
                }
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .themedProminentButton()
            .disabled(model.resumingID != nil)
        }
        .padding(.vertical, 6)
    }
}

private struct HistoryRow: View {
    let entry: PlayedEntry

    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            Task { await model.resume(entry) }
        } label: {
            HStack(spacing: 12) {
                CoverView(itemID: entry.itemID)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).lineLimit(2)
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if model.resumingID == entry.id {
                    ProgressView()
                } else {
                    Text(entry.playedAt.formatted(.relative(presentation: .named)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.resumingID != nil)
        .swipeActions {
            Button("Remove", role: .destructive) { model.forget(entry) }
        }
    }

    private var caption: String {
        entry.author.isEmpty ? progressText(entry) : "\(entry.author) · \(progressText(entry))"
    }
}
