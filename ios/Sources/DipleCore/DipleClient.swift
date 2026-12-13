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

    public func recent(limit: Int = 50) async throws -> [SnipSummary] {
        try await http.get(RawSnipList.self, "/v1/snips", query: [("limit", String(limit))]).snips
    }

    public func snips(itemID: String, episodeID: String?) async throws -> [SnipSummary] {
        var query = [("item", itemID)]
        if let episodeID { query.append(("episode", episodeID)) }
        return try await http.get(RawSnipList.self, "/v1/snips", query: query).snips
    }
}
