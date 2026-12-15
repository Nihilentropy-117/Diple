import Foundation

/// Writes a ZIP archive without compressing. The files Diple exports are short text and audio
/// that is already compressed, so storing them as they are costs little and needs no library.
public enum ZipArchive {
    public struct Failure: Error, LocalizedError, Equatable {
        public let message: String

        public init(message: String) {
            self.message = message
        }

        public var errorDescription: String? { message }
    }

    public struct Entry: Equatable, Sendable {
        /// Path inside the archive, with forward slashes.
        public let path: String
        public let file: URL
    }

    /// Every file under `folder`, sorted, with paths that start at the folder's own name.
    public static func entries(of folder: URL) throws -> [Entry] {
        var found: [Entry] = []
        func walk(_ dir: URL, _ prefix: String) throws {
            let children = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let path = "\(prefix)/\(child.lastPathComponent)"
                if (try child.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
                    try walk(child, path)
                } else {
                    found.append(Entry(path: path, file: child))
                }
            }
        }
        try walk(folder, folder.lastPathComponent)
        return found
    }

    /// Pack a folder, itself included, into a ZIP at `destination`.
    public static func write(folder: URL, to destination: URL, modified: Date = Date(), timeZone: TimeZone = .current) throws {
        try write(try entries(of: folder), to: destination, modified: modified, timeZone: timeZone)
    }

    public static func write(_ entries: [Entry], to destination: URL, modified: Date = Date(), timeZone: TimeZone = .current) throws {
        // The plain format counts entries in 16 bits and bytes in 32.
        guard entries.count < 0xFFFF else { throw Failure(message: "There are too many files for one ZIP archive.") }
        let (time, date) = dosStamp(modified, timeZone)

        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw Failure(message: "The ZIP archive could not be created.")
        }
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }

        var directory = Data()
        var offset: UInt64 = 0
        for entry in entries {
            let body = try Data(contentsOf: entry.file)
            let name = Data(entry.path.utf8)
            guard name.count <= 0xFFFF, offset + UInt64(body.count) + UInt64(name.count) + 30 < 0xFFFF_FFFF else {
                throw Failure(message: "The export is too large for one ZIP archive.")
            }
            let crc = crc32(body)

            // What the local header and the directory entry share.
            var shared = Data()
            shared.append(le16(20))  // version needed
            shared.append(le16(0x0800))  // names are UTF-8
            shared.append(le16(0))  // stored
            shared.append(le16(time))
            shared.append(le16(date))
            shared.append(le32(crc))
            shared.append(le32(UInt32(body.count)))
            shared.append(le32(UInt32(body.count)))
            shared.append(le16(UInt16(name.count)))
            shared.append(le16(0))  // no extra field

            var local = le32(0x0403_4B50)
            local.append(shared)
            local.append(name)
            try out.write(contentsOf: local)
            try out.write(contentsOf: body)

            directory.append(le32(0x0201_4B50))
            directory.append(le16(20))  // version made by
            directory.append(shared)
            directory.append(le16(0))  // no comment
            directory.append(le16(0))  // disk
            directory.append(le16(0))  // internal attributes
            directory.append(le32(0))  // external attributes
            directory.append(le32(UInt32(offset)))
            directory.append(name)

            offset += UInt64(local.count) + UInt64(body.count)
        }
        guard offset + UInt64(directory.count) < 0xFFFF_FFFF else {
            throw Failure(message: "The export is too large for one ZIP archive.")
        }

        var end = le32(0x0605_4B50)
        end.append(le16(0))
        end.append(le16(0))
        end.append(le16(UInt16(entries.count)))
        end.append(le16(UInt16(entries.count)))
        end.append(le32(UInt32(directory.count)))
        end.append(le32(UInt32(offset)))
        end.append(le16(0))
        try out.write(contentsOf: directory)
        try out.write(contentsOf: end)
    }

    // MARK: Pieces

    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { bytes in
            for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    private static func le32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
    }

    /// MS-DOS time and date: two-second steps, years from 1980.
    private static func dosStamp(_ moment: Date, _ timeZone: TimeZone) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: moment)
        let year: Int = max(1980, min(2107, c.year ?? 1980))
        let (month, day): (Int, Int) = (c.month ?? 1, c.day ?? 1)
        let (hour, minute, second): (Int, Int, Int) = (c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let time: Int = hour << 11 | minute << 5 | second / 2
        let date: Int = (year - 1980) << 9 | month << 5 | day
        return (UInt16(time), UInt16(date))
    }
}
