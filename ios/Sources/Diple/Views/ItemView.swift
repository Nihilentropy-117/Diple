import DipleCore
import SwiftUI

/// A book (play, download, its snips) or a podcast (its episodes).
struct ItemView: View {
    let itemID: String

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: Downloads
    @Environment(\.theme) private var theme

    @State private var detail: ABSItemDetail?
    @State private var snips: [SnipSummary] = []
    @State private var loaded = false

    var body: some View {
        List {
            Group {
                rows
            }
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.separator)
        }
        .themedScreen()
        .navigationTitle(detail?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let detail, detail.isPodcast {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Order", selection: $model.settings.episodeSort) {
                            ForEach(EpisodeSort.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        Toggle("Downloaded only", isOn: $model.settings.podcastsDownloadedOnly)
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort episodes")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder
    private var rows: some View {
        if let detail {
            Section { header(detail) }
            if detail.isPodcast {
                podcastSections(detail)
            } else {
                bookSections(detail)
            }
        } else if loaded {
            ContentUnavailableView {
                Label("Can't load this item", systemImage: "wifi.exclamationmark")
            } description: {
                Text("The server is out of reach and nothing was saved for it.")
            } actions: {
                Button("Try again") { Task { await load() } }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    private func header(_ detail: ABSItemDetail) -> some View {
        HStack(alignment: .top, spacing: 14) {
            CoverView(itemID: detail.id, size: 96)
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

    @ViewBuilder
    private func bookSections(_ detail: ABSItemDetail) -> some View {
        let key = mediaKey(itemID: detail.id, episodeID: nil)
        Section {
            Button {
                Task { await model.play(item: detail, episode: nil) }
            } label: {
                Label(model.position(for: key) ?? 0 > 5 ? "Resume" : "Play", systemImage: "play.fill")
            }
            DownloadButton(item: detail, episode: nil)
            if downloads.isDownloaded(key) {
                Toggle("Keep when clearing space", isOn: pinBinding(key))
            }
        }
        if !snips.isEmpty {
            Section("Snips") {
                ForEach(snips) { snip in
                    NavigationLink {
                        ReviewView(snipID: snip.id)
                    } label: {
                        SnipRow(snip: snip, showSource: false)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func podcastSections(_ detail: ABSItemDetail) -> some View {
        Section {
            Toggle("Download new episodes", isOn: Binding(
                get: { model.isAutoDownloading(detail.id) },
                set: { model.setAutoDownload(detail.id, $0) }))
        } footer: {
            Text("Keeps the newest \(model.settings.autoKeepCount) on this phone. Fetches when the app is open and the server is in reach.")
        }
        let episodes = visibleEpisodes(detail)
        Section("Episodes") {
            if episodes.isEmpty {
                Text(model.settings.podcastsDownloadedOnly ? "No downloaded episodes." : "No episodes.")
                    .foregroundStyle(.secondary)
            }
            ForEach(episodes) { episode in
                let key = mediaKey(itemID: detail.id, episodeID: episode.id)
                EpisodeRow(item: detail, episode: episode, played: model.position(for: key) != nil)
                    .swipeActions {
                        if let m = downloads.manifests[key] {
                            Button("Remove", role: .destructive) { downloads.remove(key) }
                            Button(m.pinned ? "Unpin" : "Pin") { downloads.setPinned(key, !m.pinned) }.tint(.orange)
                        }
                    }
            }
        }
    }

    private func visibleEpisodes(_ detail: ABSItemDetail) -> [ABSEpisode] {
        var list = LibrarySort.episodes(detail.episodes, by: model.settings.episodeSort, played: model.playedEpisodes(of: detail.id))
        if model.settings.podcastsDownloadedOnly {
            list = list.filter { downloads.isDownloaded(mediaKey(itemID: detail.id, episodeID: $0.id)) }
        }
        return list
    }

    private func pinBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { downloads.manifests[key]?.pinned ?? false },
            set: { downloads.setPinned(key, $0) })
    }

    private func load() async {
        let found = await model.detail(itemID: itemID)
        if let found { detail = found }
        loaded = true
        if let found, !found.isPodcast, let diple = model.diple {
            if let list = try? await diple.snips(itemID: itemID, episodeID: nil) {
                snips = list
            }
        }
    }
}

private struct EpisodeRow: View {
    let item: ABSItemDetail
    let episode: ABSEpisode
    let played: Bool

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: Downloads

    var body: some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.play(item: item, episode: episode) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title).foregroundStyle(episode.track == nil || played ? .secondary : .primary)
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
        if downloads.manifests[mediaKey(itemID: item.id, episodeID: episode.id)]?.pinned == true { parts.append("Pinned") }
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
                // Removal is a swipe on the row, away from stray taps.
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
