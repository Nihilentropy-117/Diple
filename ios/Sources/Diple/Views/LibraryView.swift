import DipleCore
import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: Downloads

    @State private var libraries: [ABSLibrary] = []
    @State private var libraryID: String?
    @State private var items: [ABSItemSummary] = []
    @State private var search = ""
    @State private var loading = false
    @State private var errorText: String?

    private var filtered: [ABSItemSummary] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { $0.title.lowercased().contains(q) || $0.author.lowercased().contains(q) }
    }

    private var downloaded: [DownloadManifest] {
        downloads.manifests.values.sorted { $0.title < $1.title }
    }

    var body: some View {
        List {
            if !downloaded.isEmpty {
                Section("On this phone") {
                    ForEach(downloaded) { manifest in
                        Button {
                            Task { await model.play(downloaded: manifest) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(manifest.title).foregroundStyle(.primary)
                                Text(manifest.author).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { downloads.remove(manifest.id) }
                        }
                    }
                }
            }

            if !model.isConfigured {
                Section {
                    ContentUnavailableView(
                        "Connect Audiobookshelf", systemImage: "server.rack",
                        description: Text("Add your server address and API key in Settings."))
                }
            } else if let errorText {
                Section {
                    ContentUnavailableView {
                        Label("Can't load the library", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(errorText)
                    } actions: {
                        Button("Try again") { Task { await reload() } }
                    }
                }
            } else {
                Section {
                    ForEach(filtered) { item in
                        NavigationLink(value: item.id) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                Text(subtitle(item)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    if loading { ProgressView() }
                }
            }
        }
        .navigationTitle(libraries.first { $0.id == libraryID }?.name ?? "Library")
        .navigationDestination(for: String.self) { ItemView(itemID: $0) }
        .searchable(text: $search)
        .toolbar {
            if libraries.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Library", selection: $libraryID) {
                            ForEach(libraries) { Text($0.name).tag(Optional($0.id)) }
                        }
                    } label: {
                        Image(systemName: "square.stack")
                    }
                    .accessibilityLabel("Choose library")
                }
            }
        }
        .refreshable { await reload() }
        .task(id: model.connectionID) { await reload() }
        .onChange(of: libraryID) { _, _ in
            Task { await loadItems() }
        }
    }

    private func subtitle(_ item: ABSItemSummary) -> String {
        var parts: [String] = []
        if !item.author.isEmpty { parts.append(item.author) }
        if let n = item.episodeCount { parts.append("\(n) episodes") }
        if let d = item.duration, d > 0 { parts.append(formatTime(d)) }
        return parts.joined(separator: " · ")
    }

    private func reload() async {
        guard let abs = model.abs else {
            libraries = []
            items = []
            return
        }
        loading = true
        defer { loading = false }
        do {
            libraries = try await abs.libraries()
            errorText = nil
            if libraryID == nil || !libraries.contains(where: { $0.id == libraryID }) {
                libraryID = libraries.first?.id  // triggers loadItems through onChange
            } else {
                await loadItems()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func loadItems() async {
        guard let abs = model.abs, let libraryID else { return }
        loading = true
        defer { loading = false }
        do {
            items = try await abs.items(libraryID: libraryID)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }
}
