import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Client for the snip service. See contracts/openapi.yaml.
public struct DipleClient: Sendable {
    let http: HTTP

    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.http = HTTP(base: baseURL, token: token, session: session)
    }

    public var baseURL: URL { http.base }

    private struct Health: Decodable { let ok: Bool }

    public func health() async throws -> Bool {
        try await http.get(Health.self, "/healthz").ok
    }

    /// Checks the address and the token together.
    public func verify() async throws {
        _ = try await http.get(RawSnipList.self, "/v1/snips", query: [("limit", "1")])
    }

    /// Safe to call repeatedly with the same request: the server keys on `id`.
    @discardableResult
    public func createSnip(_ request: SnipRequest) async throws -> SnipSummary {
        let body = try JSONEncoder().encode(request)
        let (data, _) = try await http.send(try http.request("POST", "/v1/snips", body: body))
        do {
            return try JSONDecoder().decode(SnipSummary.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    /// Newest first. `reviewed` nil returns both kinds. `query` searches quotes, notes and titles.
    public func recent(limit: Int = 50, reviewed: Bool? = nil, query: String = "", offset: Int = 0) async throws -> [SnipSummary] {
        var items = [("limit", String(limit))]
        if offset > 0 { items.append(("offset", String(offset))) }
        if let reviewed { items.append(("reviewed", reviewed ? "true" : "false")) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { items.append(("q", q)) }
        return try await http.get(RawSnipList.self, "/v1/snips", query: items).snips
    }

    /// Every matching snip, not only the newest page. Export uses this.
    public func all(reviewed: Bool? = nil, query: String = "", pageSize: Int = 1000) async throws -> [SnipSummary] {
        var out: [SnipSummary] = []
        var seen = Set<String>()
        while true {
            let page = try await recent(limit: pageSize, reviewed: reviewed, query: query, offset: out.count)
            // A snip made while paging shifts the pages by one; skip anything already collected.
            let fresh = page.filter { seen.insert($0.id).inserted }
            out += fresh
            if page.count < pageSize || fresh.isEmpty { return out }
        }
    }

    public func snip(id: String) async throws -> SnipDetail {
        try await http.get(SnipDetail.self, "/v1/snips/\(id)")
    }

    private func decodeDetail(_ data: Data) throws -> SnipDetail {
        do {
            return try JSONDecoder().decode(SnipDetail.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    /// Move boundaries (re-cuts the clip), replace the text, or mark reviewed.
    @discardableResult
    public func update(id: String, _ change: SnipUpdate) async throws -> SnipDetail {
        let body = try JSONEncoder().encode(change)
        var req = try http.request("PATCH", "/v1/snips/\(id)", body: body)
        req.timeoutInterval = 120  // re-cutting a long MP3 decodes from the start
        let (data, _) = try await http.send(req)
        return try decodeDetail(data)
    }

    /// Ask the server to transcribe further out. The snip goes back to processing until that is done.
    public func extend(id: String, before: Double = 0, after: Double = 0) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["before_s": before, "after_s": after])
        try await http.send(try http.request("POST", "/v1/snips/\(id)/extend", body: body))
    }

    public func delete(id: String) async throws {
        try await http.send(try http.request("DELETE", "/v1/snips/\(id)"))
    }

    /// Audio covering the whole transcript window. The token rides in the query for the audio player.
    public func windowAudioURL(id: String) -> URL? {
        try? http.url("/v1/snips/\(id)/window", query: http.token.isEmpty ? [] : [("token", http.token)])
    }

    /// The snip's own audio clip. The token rides in the query for the audio player.
    public func clipURL(id: String) -> URL? {
        try? http.url("/v1/snips/\(id)/clip", query: http.token.isEmpty ? [] : [("token", http.token)])
    }

    /// Fetch the snip's clip and write it to `file`.
    public func downloadClip(id: String, to file: URL) async throws {
        var req = try http.request("GET", "/v1/snips/\(id)/clip")
        req.timeoutInterval = 60
        let (data, _) = try await http.send(req)
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            throw APIError.transport("could not save the clip: \(error.localizedDescription)")
        }
    }

    /// The audio of the whole transcript window, for keeping on the phone.
    public func windowAudio(id: String) async throws -> Data {
        var req = try http.request("GET", "/v1/snips/\(id)/window")
        req.timeoutInterval = 120  // the server cuts it on first request
        return try await http.send(req).0
    }

    public func snips(itemID: String, episodeID: String?) async throws -> [SnipSummary] {
        var query = [("item", itemID)]
        if let episodeID { query.append(("episode", episodeID)) }
        return try await http.get(RawSnipList.self, "/v1/snips", query: query).snips
    }
}
