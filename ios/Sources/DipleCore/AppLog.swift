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
        let flat = message.replacingOccurrences(of: "\n", with: " ")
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
