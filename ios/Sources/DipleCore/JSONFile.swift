import Foundation

/// Reading and writing the JSON files the stores keep. Failures are thrown, never swallowed:
/// what a caller does about one depends on whether the file can be fetched again.
enum JSONFile {
    /// The value in `file`, or nil when there is no such file. Throws when the file is there
    /// but cannot be read or does not hold what was expected.
    static func read<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(T.self, from: try Data(contentsOf: file))
    }

    /// Replace `file` with `value` in one step: a crash leaves the old file or the new one, whole.
    static func write<T: Encodable>(_ value: T, to file: URL) throws {
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
    }

    /// An id as part of a file name. Ids are UUIDs and Audiobookshelf ids, which pass unchanged.
    static func safeName(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }
}
