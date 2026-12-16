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
        let req = try http.request("GET", "/api/items/\(id)", query: [("expanded", "1")])
        let (data, _) = try await http.send(req)
        let raw: RawItem
        do {
            raw = try JSONDecoder().decode(RawItem.self, from: data)
        } catch {
            AppLog.note("http", "\(HTTP.label(req)) sent something unreadable: \(String(describing: error).prefix(400))")
            throw APIError.decoding(String(describing: error))
        }
        let item = ABSItemDetail(raw: raw)
        if !item.isPodcast && item.tracks.isEmpty {
            // Say what did come back, so the reason a book will not play can be read from the log.
            for line in Self.shape(of: data) {
                AppLog.note("abs", "book \(id) has no playable audio. \(line)")
            }
        }
        return item
    }

    /// What an item's answer holds, without its descriptive text: which fields, how many of each
    /// list, and the start of the media section. For the log.
    static func shape(of data: Data) -> [String] {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["The answer is \(data.count) bytes and is not a JSON object: \(String(data: data.prefix(300), encoding: .utf8) ?? "unreadable")"]
        }
        func brief(_ value: Any?) -> String {
            switch value {
            case nil: return "absent"
            case let list as [Any]: return "list of \(list.count)"
            case let map as [String: Any]: return "object with \(map.count) fields"
            case let text as String: return text.count > 40 ? "text of \(text.count)" : "\"\(text)\""
            case let other?: return "\(other)"
            }
        }
        func fields(_ map: [String: Any], skipping: Set<String> = []) -> String {
            map.keys.sorted().filter { !skipping.contains($0) }.map { "\($0): \(brief(map[$0]))" }.joined(separator: ", ")
        }
        var lines = ["\(data.count) bytes. Item: " + fields(top, skipping: ["media", "libraryFiles"])]
        if let files = top["libraryFiles"] as? [[String: Any]] {
            var kinds: [String: Int] = [:]
            var names: [String] = []
            for file in files {
                kinds[file["fileType"] as? String ?? "?", default: 0] += 1
                if let ext = (file["metadata"] as? [String: Any])?["ext"] as? String { names.append(ext) }
            }
            lines.append(
                "Library files: \(files.count), kinds \(kinds.keys.sorted().map { "\($0) \(kinds[$0] ?? 0)" }.joined(separator: ", ")), "
                    + "extensions \(Set(names).sorted().joined(separator: " "))")
        } else {
            lines.append("Library files: \(brief(top["libraryFiles"]))")
        }
        if let media = top["media"] as? [String: Any] {
            lines.append("Media: " + fields(media, skipping: ["metadata"]))
            for key in ["tracks", "audioFiles"] {
                if let first = (media[key] as? [Any])?.first as? [String: Any] {
                    lines.append("First of \(key): " + fields(first))
                }
            }
        } else {
            lines.append("Media: \(brief(top["media"]))")
        }
        return lines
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
        // Sent every few seconds while playing: the caller logs a failure once, not every time.
        try await http.send(try http.request("PATCH", Self.progressPath(itemID, episodeID), body: body), log: false)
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

    /// Cover art. The token rides in a header, never in the address, where caches and server logs would keep it.
    public func coverRequest(itemID: String, width: Int = 400) -> URLRequest? {
        try? http.request("GET", "/api/items/\(itemID)/cover", query: [("width", String(width))])
    }

    static func progressPath(_ itemID: String, _ episodeID: String?) -> String {
        "/api/me/progress/\(itemID)" + (episodeID.map { "/\($0)" } ?? "")
    }
}
