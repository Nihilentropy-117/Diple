import Foundation

/// A short running record of what the app did and what went wrong, kept on the phone so a
/// failure can be read after the fact. Shown under Settings, Logs. Never holds tokens, and never
/// leaves the phone unless the listener shares it.
public final class AppLog: @unchecked Sendable {
    public static let shared = AppLog()

    /// Older lines are dropped past this many.
    public static let maxLines = 1500
    static let maxLineLength = 600

    private let lock = NSLock()
    private var lines: [String] = []
    private var file: URL?
    private var sinceTrim = 0
    private let stamp: DateFormatter

    public init() {
        stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "MM-dd HH:mm:ss"
    }

    /// Shorthand for `AppLog.shared.add`.
    public static func note(_ area: String, _ message: String) {
        shared.add(area, message)
    }

    /// Keep the log in `file` from now on, picking up what an earlier run left there.
    public func start(file: URL) {
        lock.lock()
        defer { lock.unlock() }
        self.file = file
        let kept = (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        lines = Array((kept + lines).suffix(Self.maxLines))
        rewrite()
    }

    /// Add one line: when, which part of the app, and what happened.
    public func add(_ area: String, _ message: String, at date: Date = Date()) {
        let flat = Self.redacted(message.replacingOccurrences(of: "\n", with: " "))
        let line = "\(stamp.string(from: date)) [\(area)] \(flat.prefix(Self.maxLineLength))"
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        sinceTrim += 1
        if lines.count > Self.maxLines {
            lines.removeFirst(lines.count - Self.maxLines)
        }
        guard let file else { return }
        // The file is trimmed now and then, not on every line.
        if sinceTrim >= 200 {
            rewrite()
        } else if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((line + "\n").utf8))
        } else {
            rewrite()
        }
    }

    private static let secrets: [(NSRegularExpression, String)] = [
        // "Bearer abc", as in an echoed Authorization header.
        (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{6,}"#, "$1 [hidden]"),
        // token=abc, "api_key": "abc", password: abc
        (#"(?i)\b(token|api[_-]?key|apikey|key|secret|password|passwd|authorization)("?\s*[=:]\s*"?)[^\s"&,;}]{4,}"#, "$1$2[hidden]"),
        // A JSON Web Token, wherever it turns up.
        (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, "[hidden]"),
    ].compactMap { pattern, with in (try? NSRegularExpression(pattern: pattern)).map { ($0, with) } }

    /// A line with anything that looks like a credential blanked out. Every line passes through
    /// here, because servers answer with text of their own choosing and errors quote it.
    public static func redacted(_ text: String) -> String {
        var out = text
        for (pattern, with) in secrets {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: with)
        }
        return out
    }

    /// Every line, oldest first.
    public var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    public var text: String { entries.joined(separator: "\n") }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        lines = []
        rewrite()
    }

    /// Call with the lock held.
    private func rewrite() {
        sinceTrim = 0
        guard let file else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        try? Data(body.utf8).write(to: file, options: .atomic)
    }
}
