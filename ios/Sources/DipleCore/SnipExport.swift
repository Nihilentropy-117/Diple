import Foundation

public enum ExportFormat: String, CaseIterable, Sendable {
    case markdown, csv

    public var label: String {
        switch self {
        case .markdown: return "Folder of Markdown"
        case .csv: return "CSV file"
        }
    }
}

/// The snips of one book or one podcast episode, in listening order.
public struct ExportGroup: Equatable, Sendable {
    /// Book title, or the show's name for a podcast.
    public let title: String?
    public let author: String?
    public let episodeTitle: String?
    public let snips: [SnipSummary]
}

/// Turns snips into files people keep: Markdown for note apps, CSV for spreadsheets.
public enum SnipExport {
    // MARK: Grouping

    /// One group per book or episode, sorted by name; snips inside by where they sit in the audio.
    public static func groups(_ snips: [SnipSummary]) -> [ExportGroup] {
        var order: [String] = []
        var buckets: [String: [SnipSummary]] = [:]
        for snip in snips {
            let media = snip.media
            let key = [media?.title, media?.episodeTitle, media?.author].map { clean($0) ?? "" }.joined(separator: "\u{1F}")
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(snip)
        }
        let groups: [ExportGroup] = order.map { key in
            let members = buckets[key] ?? []
            let sorted = members.sorted { a, b in
                if a.itemStartS != b.itemStartS { return a.itemStartS < b.itemStartS }
                return (a.createdAt ?? "") < (b.createdAt ?? "")
            }
            return ExportGroup(
                title: clean(members.first?.media?.title),
                author: clean(members.first?.media?.author),
                episodeTitle: clean(members.first?.media?.episodeTitle),
                snips: sorted)
        }
        return groups.sorted { sortKey($0) < sortKey($1) }
    }

    private static func sortKey(_ group: ExportGroup) -> String {
        // Untitled sorts last.
        let title = group.title?.lowercased() ?? "\u{10FFFF}"
        return "\(title)\u{1F}\(group.episodeTitle?.lowercased() ?? "")\u{1F}\(group.author?.lowercased() ?? "")"
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: File names

    /// A Markdown file name for each group, in the same order, safe on every filesystem and unique.
    public static func fileNames(_ groups: [ExportGroup]) -> [String] {
        var used = Set<String>()
        return groups.map { group in
            let base = baseName(group)
            var name = base
            var n = 2
            // Compare without case: the usual phone and desktop filesystems fold it.
            while !used.insert(name.lowercased()).inserted {
                name = "\(base) (\(n))"
                n += 1
            }
            return name + ".md"
        }
    }

    /// "Author - Title" for a book, "Show - Episode" for a podcast, without an extension.
    public static func baseName(_ group: ExportGroup) -> String {
        let parts: [String?] = group.episodeTitle == nil ? [group.author, group.title] : [group.title, group.episodeTitle]
        let joined = parts.compactMap { $0 }.joined(separator: " - ")
        return safeFileName(joined)
    }

    /// Strip what Windows, macOS, iOS or a sync service would refuse, and keep the name a sane length.
    public static func safeFileName(_ raw: String, maxLength: Int = 120) -> String {
        let banned = Set("/\\:*?\"<>|")
        let mapped = String(
            raw.unicodeScalars.map { scalar -> Character in
                if scalar.properties.generalCategory == .control { return " " }
                let c = Character(scalar)
                return banned.contains(c) ? " " : c
            })
        var name = mapped.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        if name.count > maxLength { name = String(name.prefix(maxLength)) }
        // A leading dot hides the file; a trailing dot or space is dropped by Windows.
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return name.isEmpty ? "Untitled" : name
    }

    /// The export's own name: "Diple snips 2026-12-14".
    public static func folderName(exportedAt: Date, timeZone: TimeZone = .current) -> String {
        "Diple snips \(day(exportedAt, timeZone))"
    }

    public static func csvFileName(exportedAt: Date, timeZone: TimeZone = .current) -> String {
        "diple-snips-\(day(exportedAt, timeZone)).csv"
    }

    /// Where a snip's clip sits inside the clips folder.
    public static func clipFileName(_ snip: SnipSummary) -> String { "\(snip.id).m4a" }

    // MARK: Markdown

    /// One Markdown document for a group. `clipsFolder` adds a link to each snip's audio in that
    /// folder, relative to the document; nil leaves audio out.
    public static func markdown(
        _ group: ExportGroup, clipsFolder: String? = nil, exportedAt: Date, timeZone: TimeZone = .current
    ) -> String {
        var out: [String] = ["---"]
        out.append("title: \(yaml(group.title ?? "Untitled"))")
        if let author = group.author { out.append("author: \(yaml(author))") }
        if let episode = group.episodeTitle { out.append("episode: \(yaml(episode))") }
        out.append("source: diple")
        out.append("exported: \(day(exportedAt, timeZone))")
        out.append("snips: \(group.snips.count)")
        out.append("---")
        out.append("")
        out.append("# \(oneLine(group.episodeTitle ?? group.title ?? "Untitled"))")
        out.append("")
        if let byline = group.episodeTitle == nil ? group.author : group.title {
            out.append("*\(oneLine(byline))*")
            out.append("")
        }

        for (i, snip) in group.snips.enumerated() {
            if i > 0 {
                // The blank line before the rule matters: without it Markdown reads a heading underline.
                out.append("---")
                out.append("")
            }
            let text = snip.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                out.append("*(No speech found.)*")
            } else {
                out += text.components(separatedBy: .newlines).map { $0.isEmpty ? ">" : "> \($0)" }
            }
            out.append("")

            var location = "— \(formatTime(snip.itemStartS))"
            if let made = snip.createdAt.flatMap(parseDate) { location += " · snipped \(day(made, timeZone))" }
            out.append(location)
            out.append("")

            if let note = clean(snip.note) {
                out.append("**Note:** \(note)")
                out.append("")
            }
            if let clipsFolder {
                out.append("![clip](\(clipsFolder)/\(clipFileName(snip)))")
                out.append("")
            }
        }
        return out.joined(separator: "\n")
    }

    private static func yaml(_ value: String) -> String {
        let escaped = oneLine(value).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func oneLine(_ value: String) -> String {
        value.components(separatedBy: .newlines).joined(separator: " ")
    }

    // MARK: CSV

    public static let csvColumns = [
        "id", "created_at", "reviewed_at", "title", "author", "episode_title", "start", "end", "duration_s", "text", "note",
        "text_edited",
    ]

    /// One spreadsheet of every snip, in the order given. RFC 4180: every field quoted, CRLF line
    /// ends. It opens with a byte-order mark so Excel and Numbers read accents correctly.
    public static func csv(_ snips: [SnipSummary]) -> String {
        var lines = [row(csvColumns)]
        for snip in snips {
            var duration = ""
            if let start = snip.startS, let end = snip.endS {
                duration = String(format: "%.1f", max(0, end - start))
            }
            lines.append(
                row([
                    snip.id,
                    snip.createdAt ?? "",
                    snip.reviewedAt ?? "",
                    snip.media?.title ?? "",
                    snip.media?.author ?? "",
                    snip.media?.episodeTitle ?? "",
                    formatTime(snip.itemStartS),
                    snip.itemEndS.map(formatTime) ?? "",
                    duration,
                    snip.text ?? "",
                    snip.note ?? "",
                    snip.textEdited == true ? "true" : "false",
                ]))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func row(_ fields: [String]) -> String {
        fields.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: ",")
    }

    // MARK: Dates

    private static func day(_ date: Date, _ timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Server timestamps are RFC 3339, with or without fractions of a second.
    static func parseDate(_ value: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value)
    }
}
