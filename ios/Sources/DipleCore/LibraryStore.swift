import Foundation

/// The last library listing fetched from Audiobookshelf, kept so the app is browsable with no server.
public struct LibrarySnapshot: Codable, Equatable, Sendable {
    public var libraries: [ABSLibrary]
    /// Library id to its items.
    public var items: [String: [ABSItemSummary]]
    public var savedAt: Date

    public init(libraries: [ABSLibrary] = [], items: [String: [ABSItemSummary]] = [:], savedAt: Date = Date()) {
        self.libraries = libraries
        self.items = items
        self.savedAt = savedAt
    }

    public func items(podcasts: Bool) -> [ABSItemSummary] {
        libraries.filter { $0.isPodcast == podcasts }.flatMap { items[$0.id] ?? [] }
    }

    /// The Audiobookshelf web page for the first podcast library, or the server's front page when none is known.
    public func podcastWebURL(server: URL) -> URL {
        guard let id = libraries.first(where: \.isPodcast)?.id else { return server }
        return server.appendingPathComponent("library").appendingPathComponent(id)
    }
}

/// Plain JSON files in one folder. Small enough that a database would be overkill.
public struct LibraryStore: Sendable {
    let dir: URL

    public init(directory: URL) {
        self.dir = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, _ name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    private func detailName(_ itemID: String) -> String {
        let safe = itemID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return "item-\(String(safe)).json"
    }

    public func loadSnapshot() -> LibrarySnapshot? { read(LibrarySnapshot.self, "library.json") }
    public func save(_ snapshot: LibrarySnapshot) { write(snapshot, "library.json") }

    public func loadDetail(itemID: String) -> ABSItemDetail? { read(ABSItemDetail.self, detailName(itemID)) }
    public func save(_ detail: ABSItemDetail) { write(detail, detailName(detail.id)) }
}
