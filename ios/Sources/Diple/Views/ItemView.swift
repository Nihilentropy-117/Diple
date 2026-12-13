import DipleCore
import SwiftUI

/// A book (play, download, its snips) or a podcast (its episodes).
struct ItemView: View {
    let itemID: String

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: Downloads

    @State private var detail: ABSItemDetail?
    @State private var snips: [SnipSummary] = []
    @State private var errorText: String?

    var body: some View {
        List {
            if let detail {
                Section {
                    header(detail)
                }
                if detail.isPodcast {
                    Section("Episodes") {
                        ForEach(detail.episodes) { episode in
                            EpisodeRow(item: detail, episode: episode)
                        }
                    }
                } else {
                    Section {
                        Button {
                            Task { await model.play(item: detail, episode: nil) }
                        } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        DownloadButton(item: detail, episode: nil)
                    }
                    if !snips.isEmpty {
                        Section("Snips") {
                            ForEach(snips) { SnipRow(snip: $0, showSource: false) }
                        }
                    }
                }
            } else if let errorText {
                ContentUnavailableView {
                    Label("Can't load this item", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(errorText)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(detail?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder
    private func header(_ detail: ABSItemDetail) -> some View {
        HStack(alignment: .top, spacing: 14) {
            AsyncImage(url: model.abs?.coverURL(itemID: detail.id, width: 240)) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            }
            .frame(width: 96, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(detail.title).font(.headline)
                if !detail.author.isEmpty {
                    Text(detail.author).font(.subheadline).foregroundStyle(.secondary)
                }
                if !detail.isPodcast, detail.duration > 0 {
                    Text(formatTime(detail.duration)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    private func load() async {
        guard let abs = model.abs else {
            errorText = "Add your Audiobookshelf server in Settings."
            return
        }
        do {
            let loaded = try await abs.item(id: itemID)
            detail = loaded
            errorText = nil
            if !loaded.isPodcast, let diple = model.diple {
                snips = (try? await diple.snips(itemID: itemID, episodeID: nil)) ?? []
            }
        } catch {
            if detail == nil { errorText = error.localizedDescription }
        }
    }
}

private struct EpisodeRow: View {
    let item: ABSItemDetail
    let episode: ABSEpisode

    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.play(item: item, episode: episode) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title).foregroundStyle(episode.track == nil ? .secondary : .primary)
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(episode.track == nil)

            if episode.track != nil {
                DownloadButton(item: item, episode: episode, compact: true)
            }
        }
    }

    private var caption: String {
        var parts: [String] = []
        if let date = episode.publishedAt {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        if let d = episode.duration, d > 0 { parts.append(formatTime(d)) }
        if episode.track == nil { parts.append("Not on server") }
        return parts.joined(separator: " · ")
    }
}

/// Download, show progress, or remove, depending on state.
struct DownloadButton: View {
    let item: ABSItemDetail
    let episode: ABSEpisode?
    var compact = false

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: Downloads

    private var key: String { mediaKey(itemID: item.id, episodeID: episode?.id) }

    var body: some View {
        if let fraction = downloads.progress[key] {
            if compact {
                ProgressView(value: fraction).progressViewStyle(.circular)
            } else {
                ProgressView(value: fraction) {
                    Text("Downloading \(Int(fraction * 100))%")
                }
            }
        } else if downloads.isDownloaded(key) {
            if compact {
                // Removal lives in the Library's "On this phone" list, away from stray taps.
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Downloaded")
            } else {
                Button(role: .destructive) {
                    downloads.remove(key)
                } label: {
                    Label("Remove download", systemImage: "trash")
                }
            }
        } else {
            Button {
                Task { await model.download(item: item, episode: episode) }
            } label: {
                if compact {
                    Image(systemName: "arrow.down.circle")
                } else {
                    Label("Download for offline", systemImage: "arrow.down.circle")
                }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Download")
        }
    }
}
