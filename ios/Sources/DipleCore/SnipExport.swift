import Foundation

public enum ExportFormat: String, CaseIterable, Sendable {
    case zip, document, markdown, csv

    public var label: String {
        switch self {
        case .zip: return "Zip of Markdown files"
        case .document: return "One Markdown file"
        case .markdown: return "Folder of Markdown files"
        case .csv: return "CSV file"
        }
    }

    /// Whether audio clips can go along.
    public var takesClips: Bool { self == .zip || self == .markdown }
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

        out += quotes(group.snips, clipsFolder: clipsFolder, timeZone: timeZone)
        return out.joined(separator: "\n")
    }

    /// The snips of one document or one section, a rule between them. `known` says what the
    /// heading above already names, so each snip names only the rest of where it came from.
    private static func quotes(_ snips: [SnipSummary], known: Known = Known(title: true, episode: true), clipsFolder: String?, timeZone: TimeZone)
        -> [String]
    {
        var out: [String] = []
        for (i, snip) in snips.enumerated() {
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

            var location: [String] = []
            if !known.title {
                location.append("*\(oneLine(clean(snip.media?.title) ?? SnipBrowse.untitled))*")
                // A book is told from its namesakes by its author; a show by the episode that follows.
                if !snip.isPodcast, !known.author, let author = clean(snip.media?.author) { location.append(oneLine(author)) }
            }
            if !known.episode, let episode = clean(snip.media?.episodeTitle) { location.append(oneLine(episode)) }
            location.append(formatTime(snip.itemStartS))
            if let made = snip.createdAt.flatMap(parseDate) { location.append("snipped \(day(made, timeZone))") }
            out.append("— " + location.joined(separator: " · "))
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
        return out
    }

    // MARK: Arranged exports

    /// What the folders above a snip already say about where it came from.
    private struct Known {
        var title = false
        var author = false
        var episode = false
        var titleText: String?
        var authorText: String?

        func inside(_ folder: SnipFolder) -> Known {
            var k = self
            switch folder.kind {
            case .show, .book:
                k.title = true
                k.titleText = folder.title
                if let author = folder.subtitle {
                    k.author = true
                    k.authorText = author
                }
                // A book has no episodes to name.
                if folder.kind == .book { k.episode = true }
            case .episode:
                k.episode = true
            case .author:
                k.author = true
                k.authorText = folder.title
            case .heading:
                break
            }
            return k
        }
    }

    /// One file of an arranged export.
    public struct ExportFile: Equatable, Sendable {
        /// The folders it sits in, outermost first, then its own name.
        public let path: [String]
        public let text: String
    }

    public static let clipsFolderName = "clips"

    /// The Markdown files of an export that keeps the arrangement on screen: a folder that holds
    /// folders becomes a directory, and a folder that holds snips becomes one Markdown file.
    /// With `clips`, each snip links to its audio in a `clips` directory at the top.
    public static func files(_ tree: [SnipFolder], clips: Bool = false, exportedAt: Date, timeZone: TimeZone = .current) -> [ExportFile] {
        var out: [ExportFile] = []
        func walk(_ folders: [SnipFolder], _ path: [String], _ known: Known) {
            // The clips directory sits beside the top-level names, so none of them may take its name.
            var used: Set<String> = path.isEmpty && clips ? [clipsFolderName] : []
            for folder in folders {
                let base = safeFileName(folder.title)
                var name = base
                var n = 2
                // Compare without case: the usual phone and desktop filesystems fold it. A file
                // and a directory may not share a name either, once a sync service has its say.
                while !used.insert(name.lowercased()).inserted {
                    name = "\(base) (\(n))"
                    n += 1
                }
                let inner = known.inside(folder)
                if folder.folders.isEmpty {
                    let up = String(repeating: "../", count: path.count)
                    let text = leaf(folder, known: inner, clipsFolder: clips ? up + clipsFolderName : nil, exportedAt: exportedAt, timeZone: timeZone)
                    out.append(ExportFile(path: path + [name + ".md"], text: text))
                } else {
                    walk(folder.folders, path + [name], inner)
                }
            }
        }
        walk(tree, [], Known())
        return out
    }

    private static func leaf(_ folder: SnipFolder, known: Known, clipsFolder: String?, exportedAt: Date, timeZone: TimeZone) -> String {
        if folder.kind == .book || folder.kind == .episode {
            let group = ExportGroup(
                title: known.titleText, author: known.authorText, episodeTitle: folder.kind == .episode ? folder.title : nil,
                snips: folder.snips)
            return markdown(group, clipsFolder: clipsFolder, exportedAt: exportedAt, timeZone: timeZone)
        }
        var out: [String] = ["---"]
        out.append("title: \(yaml(folder.title))")
        out.append("source: diple")
        out.append("exported: \(day(exportedAt, timeZone))")
        out.append("snips: \(folder.snips.count)")
        out.append("---")
        out.append("")
        out.append("# \(oneLine(folder.title))")
        out.append("")
        out += quotes(folder.snips, known: known, clipsFolder: clipsFolder, timeZone: timeZone)
        return out.joined(separator: "\n")
    }

    /// Every snip in one Markdown document: a title, what it covers, a table of contents, then a
    /// heading per folder in the arrangement on screen. `details` are short phrases for the line
    /// under the title, such as the tab and the filters.
    public static func document(
        _ tree: [SnipFolder], title: String = "Diple snips", details: [String] = [], exportedAt: Date, timeZone: TimeZone = .current
    ) -> String {
        let total = tree.reduce(0) { $0 + $1.count }
        var out: [String] = ["---"]
        out.append("title: \(yaml(title))")
        out.append("source: diple")
        out.append("exported: \(day(exportedAt, timeZone))")
        out.append("snips: \(total)")
        out.append("---")
        out.append("")
        out.append("# \(oneLine(title))")
        out.append("")
        let summary = ["\(total) snip\(total == 1 ? "" : "s")"] + details + ["exported \(day(exportedAt, timeZone))"]
        out.append("*\(summary.map(oneLine).joined(separator: " · "))*")
        out.append("")

        if tree.count > 1 || tree.contains(where: { !$0.folders.isEmpty }) {
            out.append("## Contents")
            out.append("")
            func list(_ folders: [SnipFolder], _ depth: Int) {
                for folder in folders {
                    out.append("\(String(repeating: "  ", count: depth))- \(oneLine(folder.title)) (\(folder.count))")
                    list(folder.folders, depth + 1)
                }
            }
            list(tree, 0)
            out.append("")
        }

        func section(_ folder: SnipFolder, _ depth: Int, _ known: Known) {
            // Markdown stops at six levels; the title took the first.
            out.append("\(String(repeating: "#", count: min(6, depth + 2))) \(oneLine(folder.title))")
            out.append("")
            if folder.kind == .show || folder.kind == .book, let author = folder.subtitle, author != known.authorText {
                out.append("*\(oneLine(author))*")
                out.append("")
            }
            let inner = known.inside(folder)
            out += quotes(folder.snips, known: inner, clipsFolder: nil, timeZone: timeZone)
            for child in folder.folders { section(child, depth + 1, inner) }
        }
        for folder in tree { section(folder, 0, Known()) }
        return out.joined(separator: "\n")
    }

    public static func zipFileName(exportedAt: Date, timeZone: TimeZone = .current) -> String {
        "\(folderName(exportedAt: exportedAt, timeZone: timeZone)).zip"
    }

    public static func documentFileName(exportedAt: Date, timeZone: TimeZone = .current) -> String {
        "\(folderName(exportedAt: exportedAt, timeZone: timeZone)).md"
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

    /// Timestamps are RFC 3339, with or without fractions of a second.
    static func parseDate(_ value: String) -> Date? {
        plainDate.date(from: value) ?? fractionalDate.date(from: value)
    }

    // Built once: the lists parse a date for every snip. The formatters are safe to share.
    nonisolated(unsafe) private static let plainDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    nonisolated(unsafe) private static let fractionalDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
