import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum APIError: Error, Equatable, LocalizedError {
    case badURL(String)
    case http(status: Int, message: String)
    case transport(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .badURL(let u): return "Not a valid server address: \(u)"
        case .http(let status, let message):
            switch status {
            case 401, 403: return "The server rejected the token (HTTP \(status))."
            case 404: return "Not found on the server."
            default: return message.isEmpty ? "Server error (HTTP \(status))." : "HTTP \(status): \(message)"
            }
        case .transport(let m): return "Could not reach the server: \(m)"
        case .decoding(let m): return "Unexpected response from the server: \(m)"
        }
    }

    /// True when retrying later could succeed (offline, server down), false when the request itself is wrong.
    public var isRetryable: Bool {
        switch self {
        case .transport: return true
        case .http(let status, _): return status == 401 || status == 403 || status == 408 || status == 429 || status >= 500
        case .badURL, .decoding: return false
        }
    }

    /// True when the server could not be reached at all: no network, or a proxy answering for a
    /// server that is down. The request itself may be fine, so it is worth keeping for later.
    public var isUnreachable: Bool {
        switch self {
        case .transport: return true
        case .http(let status, _): return status == 502 || status == 503 || status == 504
        case .badURL, .decoding: return false
        }
    }
}

/// Tidy a server address typed on a phone keyboard: add a scheme, drop trailing slashes and spaces.
public func normalizeServerURL(_ raw: String) -> URL? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
        s = "http://" + s
    }
    while s.hasSuffix("/") { s.removeLast() }
    guard let url = URL(string: s), let host = url.host, !host.isEmpty else { return nil }
    return url
}

struct HTTP: Sendable {
    let base: URL
    let token: String
    let session: URLSession
    var timeout: TimeInterval = 15

    func url(_ path: String, query: [(String, String)] = []) throws -> URL {
        let joined = base.absoluteString + (path.hasPrefix("/") ? path : "/" + path)
        guard var comps = URLComponents(string: joined) else { throw APIError.badURL(joined) }
        if !query.isEmpty {
            comps.queryItems = (comps.queryItems ?? []) + query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        guard let url = comps.url else { throw APIError.badURL(joined) }
        return url
    }

    func request(_ method: String, _ path: String, query: [(String, String)] = [], body: Data? = nil) throws -> URLRequest {
        var req = URLRequest(url: try url(path, query: query))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    /// Returns the body and status for any 2xx; throws `APIError` otherwise.
    @discardableResult
    func send(_ req: URLRequest) async throws -> (Data, Int) {
        let (data, status): (Data, Int) = try await withCheckedThrowingContinuation { cont in
            let task = session.dataTask(with: req) { data, response, error in
                if let error {
                    AppLog.note("http", "\(Self.label(req)) did not get through: \(error.localizedDescription)")
                    cont.resume(throwing: APIError.transport(error.localizedDescription))
                } else if let http = response as? HTTPURLResponse {
                    cont.resume(returning: (data ?? Data(), http.statusCode))
                } else {
                    cont.resume(throwing: APIError.transport("no HTTP response"))
                }
            }
            task.resume()
        }
        guard (200..<300).contains(status) else {
            var message = String(data: data.prefix(300), encoding: .utf8) ?? ""
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = obj["error"] as? String {
                message = e
            }
            AppLog.note("http", "\(Self.label(req)) answered \(status): \(message.prefix(200))")
            throw APIError.http(status: status, message: message)
        }
        return (data, status)
    }

    /// A request as the log names it: the method and the path. Never the query, which can carry a token.
    static func label(_ req: URLRequest) -> String {
        "\(req.httpMethod ?? "GET") \(req.url?.path ?? "?")"
    }

    func get<T: Decodable>(
        _ type: T.Type, _ path: String, query: [(String, String)] = [], timeout: TimeInterval? = nil
    ) async throws -> T {
        var req = try request("GET", path, query: query)
        if let timeout { req.timeoutInterval = timeout }
        let (data, _) = try await send(req)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            AppLog.note("http", "\(Self.label(req)) sent something unreadable: \(String(describing: error).prefix(400))")
            throw APIError.decoding(String(describing: error))
        }
    }
}
