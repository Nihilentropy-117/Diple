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
            case 401: return "The server rejected the API key (HTTP 401)."
            // A refusal is not always about the key: a wrong path on the right host answers this way too.
            case 403: return "The server refused the request (HTTP 403)." + Self.said(message)
            case 404: return "Not found on the server."
            default: return message.isEmpty ? "Server error (HTTP \(status))." : "HTTP \(status): \(message)"
            }
        case .transport(let m): return "Could not reach the server: \(m)"
        case .decoding(let m): return "Unexpected response from the server: \(m)"
        }
    }

    /// What the server said, when it is short and meant for reading. A web page is neither.
    private static func said(_ message: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 160, !text.contains("<") else { return "" }
        return " It said: \(text)"
    }

    /// True when the same request could succeed later with nothing changed: offline, a server
    /// that is down or busy. A rejected token is not: trying again helps only once it is replaced.
    public var isRetryable: Bool {
        switch self {
        case .transport: return true
        case .http(let status, _): return status == 408 || status == 429 || status >= 500
        case .badURL, .decoding: return false
        }
    }

    /// True when the server turned the token down. Nothing gets through until it is changed.
    public var isRejectedToken: Bool {
        if case .http(let status, _) = self { return status == 401 || status == 403 }
        return false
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

/// Tidy a server address typed on a phone keyboard: add a scheme, drop trailing slashes and
/// spaces. Paths are joined onto the result, so a query or a fragment pasted along with the
/// address is dropped. Only http and https are servers.
///
/// An address typed without a scheme is encrypted: it is taken as https. The one exception is
/// an address on the home network (`10.0.0.5:13378`, `nas.local`), where servers have no
/// certificate and https could not connect; those are taken as http. Plain http to anywhere
/// else happens only when `http://` is typed out.
public func normalizeServerURL(_ raw: String) -> URL? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    let bare = !s.contains("://")
    if bare { s = "https://" + s }
    guard var parts = URLComponents(string: s), var scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
        let host = parts.host, !host.isEmpty
    else { return nil }
    if bare, isHomeNetworkHost(host) { scheme = "http" }
    parts.scheme = scheme
    parts.query = nil
    parts.fragment = nil
    var path = parts.percentEncodedPath
    while path.hasSuffix("/") { path.removeLast() }
    parts.percentEncodedPath = path
    return parts.url
}

/// True when a server address would carry the token unencrypted across networks other people
/// share: plain http to anything but this device, the home network, or a private overlay such
/// as Tailscale. Plain http stays allowed either way; this is for warning the listener.
public func sendsTokenUnprotected(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "http", let host = url.host else { return false }
    return !isHomeNetworkHost(host)
}

/// True for this device, the home network, and private overlays such as Tailscale: names with
/// no dot, `.local` and its kin, and the private address ranges.
public func isHomeNetworkHost(_ name: String) -> Bool {
    let host = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa")
        || host.hasSuffix(".internal") || host.hasSuffix(".ts.net") || !host.contains(".") && !host.contains(":")
    {
        return true
    }
    let parts = host.split(separator: ".").compactMap { Int($0) }
    if parts.count == 4, host.split(separator: ".").count == 4 {
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true  // carrier-grade and Tailscale addresses
        default: return false
        }
    }
    // IPv6: loopback, link-local and unique local addresses.
    if host.contains(":") { return host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") }
    return false
}

/// Lets a Swift task that is cancelled stop the request made for it.
private final class RequestHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func hold(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        let late = cancelled
        lock.unlock()
        if late { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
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
    /// Cancelling the task that waits here cancels the request, and throws `CancellationError`.
    @discardableResult
    func send(_ req: URLRequest) async throws -> (Data, Int) {
        let handle = RequestHandle()
        let (data, status): (Data, Int) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let task = session.dataTask(with: req) { data, response, error in
                    if let error {
                        if (error as? URLError)?.code == .cancelled || (error as NSError).code == NSURLErrorCancelled {
                            // Given up on, not failed: nothing to log, and no sign the server is out of reach.
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        AppLog.note("http", "\(Self.label(req)) did not get through: \(error.localizedDescription)")
                        cont.resume(throwing: APIError.transport(error.localizedDescription))
                    } else if let http = response as? HTTPURLResponse {
                        cont.resume(returning: (data ?? Data(), http.statusCode))
                    } else {
                        cont.resume(throwing: APIError.transport("no HTTP response"))
                    }
                }
                handle.hold(task)
                task.resume()
            }
        } onCancel: {
            handle.cancel()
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
