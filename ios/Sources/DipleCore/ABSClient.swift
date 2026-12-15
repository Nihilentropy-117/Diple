import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The slice of the Audiobookshelf API the player needs. Stateless: no play sessions to open or close.
public struct ABSClient: Sendable {
    let http: HTTP

    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.http = HTTP(base: baseURL, token: token, session: session)
    }

    public var authHeaders: [String: String] {
        http.token.isEmpty ? [:] : ["Authorization": "Bearer \(http.token)"]
    }

    public func libraries() async throws -> [ABSLibrary] {
        try await http.get(RawLibraries.self, "/api/libraries").libraries
    }

    public func items(libraryID: String) async throws -> [ABSItemSummary] {
        let page = try await http.get(
            RawItemsPage.self, "/api/libraries/\(libraryID)/items",
            query: [("limit", "0"), ("minified", "1"), ("sort", "media.metadata.title")])
        return page.results.map(ABSItemSummary.init(raw:))
    }

    public func item(id: String) async throws -> ABSItemDetail {
        let raw = try await http.get(RawItem.self, "/api/items/\(id)", query: [("expanded", "1")])
        let item = ABSItemDetail(raw: raw)
        if !item.isPodcast && item.tracks.isEmpty {
            // Say what did come back, so the reason a book will not play can be read from the log.
            let tracks = raw.media?.tracks
            let files = raw.media?.audioFiles
            AppLog.note(
                "abs",
                "book \(id) came back with no playable audio: media \(raw.media == nil ? "missing" : "present"), "
                    + "tracks \(tracks.map { String($0.count) } ?? "missing") (with an address: \(tracks?.filter { !($0.contentUrl ?? "").isEmpty }.count ?? 0)), "
                    + "audioFiles \(files.map { String($0.count) } ?? "missing") (with an id: \(files?.filter { !($0.ino ?? "").isEmpty }.count ?? 0))")
        }
        return item
    }

    /// Saved listening position, or nil if the item has never been played.
    public func progress(itemID: String, episodeID: String?, timeout: TimeInterval = 5) async throws -> ABSProgress? {
        do {
            let raw = try await http.get(RawProgress.self, Self.progressPath(itemID, episodeID), timeout: timeout)
            return ABSProgress(
                currentTime: raw.currentTime ?? 0,
                isFinished: raw.isFinished ?? false,
                lastUpdate: raw.lastUpdate.map { Date(timeIntervalSince1970: $0 / 1000) })
        } catch APIError.http(404, _) {
            return nil
        }
    }

    public func saveProgress(itemID: String, episodeID: String?, currentTime: Double, duration: Double) async throws {
        let finished = duration > 0 && currentTime >= duration - 5
        let payload: [String: Any] = [
            "currentTime": currentTime,
            "duration": duration,
            "progress": duration > 0 ? min(1, max(0, currentTime / duration)) : 0,
            "isFinished": finished,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        try await http.send(try http.request("PATCH", Self.progressPath(itemID, episodeID), body: body))
    }

    /// The original file, byte for byte. Never a transcode: a position must mean the same thing streamed or downloaded.
    public func trackURL(_ track: ABSTrack) throws -> URL {
        // A server that lives under a path, such as /audiobookshelf, puts that path in the track's
        // address too. The address typed into Settings already has it, so it is not added twice.
        var path = track.contentUrl
        let under = http.base.path
        if under.count > 1, path.hasPrefix(under + "/") {
            path.removeFirst(under.count)
        }
        return try http.url(path)
    }

    /// Cover art. The token rides in the query because image views cannot set headers.
    public func coverURL(itemID: String, width: Int = 400) -> URL? {
        try? http.url("/api/items/\(itemID)/cover", query: [("width", String(width)), ("token", http.token)])
    }

    static func progressPath(_ itemID: String, _ episodeID: String?) -> String {
        "/api/me/progress/\(itemID)" + (episodeID.map { "/\($0)" } ?? "")
    }
}
