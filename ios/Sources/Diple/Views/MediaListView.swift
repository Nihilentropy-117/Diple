import DipleCore
import SafariServices
import SwiftUI

/// The Audiobooks tab or the Podcasts tab: the cached library, sortable, with a downloaded-only filter.
struct MediaListView: View {
    let podcasts: Bool

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: Downloads
    @Environment(\.theme) private var theme
    @State private var search = ""
    @State private var managing: WebPage?

    /// The podcast library in the Audiobookshelf web app, for adding and removing shows.
    private var manageURL: URL? {
        guard podcasts, let server = model.settings.absURL else { return nil }
        return (model.library ?? LibrarySnapshot()).podcastWebURL(server: server)
    }

    private var downloadedOnly: Bool {
        podcasts ? model.settings.podcastsDownloadedOnly : model.settings.booksDownloadedOnly
    }

    private var downloadedItemIDs: Set<String> {
        Set(downloads.manifests.values.map(\.itemID))
    }

    /// Library items of this kind. With no saved library at all, falls back to what is on the phone.
    private var items: [ABSItemSummary] {
        var all = model.library?.items(podcasts: podcasts) ?? fallbackFromDownloads
        if downloadedOnly {
            let local = downloadedItemIDs
            all = all.filter { local.contains($0.id) }
        }
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.title.lowercased().contains(q) || $0.author.lowercased().contains(q) || ($0.seriesName ?? "").lowercased().contains(q)
        }
    }

    private var fallbackFromDownloads: [ABSItemSummary] {
        var seen = Set<String>()
        return downloads.manifests.values.compactMap { m in
            guard (m.episodeID != nil) == podcasts, seen.insert(m.itemID).inserted else { return nil }
            return ABSItemSummary(
                id: m.itemID, mediaType: podcasts ? "podcast" : "book", title: podcasts ? m.author : m.title,
                author: podcasts ? "" : m.author, duration: podcasts ? nil : m.duration)
        }
    }

    private var groups: [ItemGroup] {
        if podcasts {
            return LibrarySort.podcastGroups(items, by: model.settings.podcastSort, lastPlayed: model.lastPlayed)
        }
        return LibrarySort.books(items, by: model.settings.bookSort, lastPlayed: model.lastPlayed)
    }

    /// Folders apply when the setting is on, the sort has a field to file under, and nothing is being searched.
    private var showFolders: Bool {
        let sortable = podcasts ? LibrarySort.hasFolders(model.settings.podcastSort) : LibrarySort.hasFolders(model.settings.bookSort)
        return model.settings.groupsAsFolders && sortable && search.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        List {
            Group {
                rows
            }
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.separator)
        }
        .themedScreen()
        .navigationTitle(podcasts ? "Podcasts" : "Audiobooks")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: String.self) { ItemView(itemID: $0) }
        .navigationDestination(for: FolderRoute.self) { route in
            // Looked up fresh so the folder follows library refreshes and the downloaded-only filter.
            let inside = (groups.first { $0.title == route.title }?.items) ?? []
            List(inside) { item in
                NavigationLink(value: item.id) { row(item) }
                    .listRowBackground(theme.surface)
                    .listRowSeparatorTint(theme.separator)
            }
            .themedScreen()
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if inside.isEmpty { ContentUnavailableView("Nothing here now", systemImage: "folder") }
            }
        }
        .searchable(text: $search)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if model.loadingLibrary { ProgressView() }
            }
            if let manageURL {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { managing = WebPage(url: manageURL) } label: { Image(systemName: "globe") }
                        .accessibilityLabel("Manage podcasts in Audiobookshelf")
                }
            }
            ToolbarItem(placement: .topBarTrailing) { sortMenu }
        }
        .sheet(item: $managing, onDismiss: { Task { await model.refreshLibrary() } }) { page in
            SafariView(url: page.url).ignoresSafeArea()
        }
        .refreshable { await model.refreshLibrary() }
        // Keyed on leaving Settings as well as on the connection: while an address is being typed,
        // each half-typed one is a different server, and none of them should be sent the API key.
        .task(id: "\(model.connectionID)|\(model.tab == .settings)") {
            guard model.tab != .settings else { return }
            await model.refreshLibraryIfNeeded()
        }
    }

    @ViewBuilder
    private var rows: some View {
        if model.offline, let saved = model.library?.savedAt {
            Section {
                Label(
                    "Offline. Showing the library as of \(saved.formatted(date: .abbreviated, time: .shortened)).",
                    systemImage: "wifi.slash"
                )
                .font(.footnote).foregroundStyle(.secondary)
            }
        }

        if items.isEmpty {
            Section { emptyState }
        } else if showFolders {
            Section {
                ForEach(groups) { group in
                    NavigationLink(value: FolderRoute(title: group.title, itemIDs: group.items.map(\.id))) {
                        HStack(spacing: 12) {
                            Image(systemName: "folder").foregroundStyle(.secondary).frame(width: 28)
                            Text(group.title)
                            Spacer(minLength: 0)
                            Text("\(group.items.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
        } else {
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { item in
                        NavigationLink(value: item.id) { row(item) }
                    }
                } header: {
                    if !group.title.isEmpty { Text(group.title) }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !model.isConfigured && model.library == nil {
            ContentUnavailableView(
                "Connect Audiobookshelf", systemImage: "server.rack",
                description: Text("Add your server address and API key in Settings."))
        } else if downloadedOnly {
            ContentUnavailableView(
                "Nothing downloaded", systemImage: "arrow.down.circle",
                description: Text("Turn off Downloaded only in the sort menu to see the whole library."))
        } else if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if model.offline {
            ContentUnavailableView {
                Label("Can't reach the server", systemImage: "wifi.exclamationmark")
            } description: {
                Text("Nothing has been saved for offline use yet.")
            } actions: {
                Button("Try again") { Task { await model.refreshLibrary() } }
            }
        } else {
            ContentUnavailableView(podcasts ? "No podcasts" : "No audiobooks", systemImage: "tray")
        }
    }

    private var sortMenu: some View {
        Menu {
            if podcasts {
                Picker("Sort by", selection: $model.settings.podcastSort) {
                    ForEach(PodcastSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Downloaded only", isOn: $model.settings.podcastsDownloadedOnly)
            } else {
                Picker("Sort by", selection: $model.settings.bookSort) {
                    ForEach(BookSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Downloaded only", isOn: $model.settings.booksDownloadedOnly)
            }
        } label: {
            Image(systemName: downloadedOnly ? "line.3.horizontal.decrease.circle.fill" : "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort and filter")
    }

    private func row(_ item: ABSItemSummary) -> some View {
        HStack(spacing: 12) {
            CoverView(itemID: item.id)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(2)
                Text(subtitle(item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if downloadedItemIDs.contains(item.id) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary).font(.footnote)
                    .accessibilityLabel("Downloaded")
            }
        }
    }

    private func subtitle(_ item: ABSItemSummary) -> String {
        var parts: [String] = []
        if !item.author.isEmpty { parts.append(item.author) }
        if let series = item.seriesName, model.settings.bookSort != .series {
            parts.append(item.seriesSequence.map { "\(series) #\($0.formatted())" } ?? series)
        } else if let seq = item.seriesSequence {
            parts.append("Book \(seq.formatted())")
        }
        if let n = item.episodeCount { parts.append("\(n) episode\(n == 1 ? "" : "s")") }
        if let d = item.duration, d > 0 { parts.append(formatTime(d)) }
        return parts.joined(separator: " · ")
    }
}

/// One author's or one series' folder.
struct FolderRoute: Hashable {
    let title: String
    let itemIDs: [String]
}

struct WebPage: Identifiable {
    let url: URL
    var id: URL { url }
}

/// An in-app browser sheet. It keeps its own sign-in, so Audiobookshelf asks for a login once.
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
