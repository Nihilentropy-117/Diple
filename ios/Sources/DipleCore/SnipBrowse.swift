import Foundation

/// How the Snips screen, and an export of it, is arranged.
public enum SnipSort: String, Codable, CaseIterable, Sendable {
    case source, author, newest, oldest, longest, shortest

    public var label: String {
        switch self {
        case .source: return "Show or book"
        case .author: return "Author"
        case .newest: return "Newest first"
        case .oldest: return "Oldest first"
        case .longest: return "Longest first"
        case .shortest: return "Shortest first"
        }
    }

    /// True when the arrangement nests: folders to open, rather than one list under headings.
    public var hasFolders: Bool { self == .source || self == .author }
}

/// Which snips the Snips screen shows, on top of its tab and its search.
public struct SnipFilter: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case all, books, podcasts

        public var label: String {
            switch self {
            case .all: return "Everything"
            case .books: return "Audiobooks"
            case .podcasts: return "Podcasts"
            }
        }
    }

    /// When the snip was made.
    public enum Period: Hashable, Sendable {
        case any, today, week, month, year
        /// From the start of the first day to the end of the last.
        case custom(from: Date, to: Date)

        public var label: String {
            switch self {
            case .any: return "Any time"
            case .today: return "Today"
            case .week: return "Past 7 days"
            case .month: return "Past 30 days"
            case .year: return "This year"
            case .custom: return "Custom range"
            }
        }
    }

    public var kind: Kind = .all
    public var period: Period = .any
    /// Only snips that carry a note.
    public var notedOnly = false
    /// Only snips whose quote was corrected by hand.
    public var editedOnly = false

    public init() {}

    public var isActive: Bool { self != SnipFilter() }

    /// The period in a few words; a custom range by its two days.
    public func periodLabel(calendar: Calendar = .current) -> String {
        guard case .custom(let from, let to) = period else { return period.label }
        func day(_ date: Date) -> String {
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
        let (first, last) = from <= to ? (from, to) : (to, from)
        return day(first) == day(last) ? day(first) : "\(day(first)) to \(day(last))"
    }

    /// Each filter that is on, in a few words.
    public func labels(calendar: Calendar = .current) -> [String] {
        var out: [String] = []
        if kind != .all { out.append(kind.label) }
        if period != .any { out.append(periodLabel(calendar: calendar)) }
        if notedOnly { out.append("With a note") }
        if editedOnly { out.append("Edited") }
        return out
    }

    /// The stretch of time the period covers. nil for any time.
    public func interval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval? {
        let today = calendar.startOfDay(for: now)
        func endOfDay(_ day: Date) -> Date { calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day)) ?? day }
        func daysBack(_ n: Int) -> Date { calendar.date(byAdding: .day, value: -n, to: today) ?? today }
        switch period {
        case .any: return nil
        case .today: return DateInterval(start: today, end: endOfDay(now))
        case .week: return DateInterval(start: daysBack(6), end: endOfDay(now))
        case .month: return DateInterval(start: daysBack(29), end: endOfDay(now))
        case .year:
            let start = calendar.date(from: calendar.dateComponents([.year], from: now)) ?? today
            return DateInterval(start: start, end: endOfDay(now))
        case .custom(let from, let to):
            let (first, last) = from <= to ? (from, to) : (to, from)
            return DateInterval(start: calendar.startOfDay(for: first), end: endOfDay(last))
        }
    }

    public func apply(_ snips: [SnipSummary], now: Date = Date(), calendar: Calendar = .current) -> [SnipSummary] {
        guard isActive else { return snips }
        let span = interval(now: now, calendar: calendar)
        return snips.filter { snip in
            switch kind {
            case .all: break
            case .books: if snip.isPodcast { return false }
            case .podcasts: if !snip.isPodcast { return false }
            }
            if notedOnly, SnipBrowse.clean(snip.note) == nil { return false }
            if editedOnly, snip.textEdited != true { return false }
            if let span {
                // A snip with no date cannot be said to fall inside any range.
                guard let made = snip.createdDate, made >= span.start, made < span.end else { return false }
            }
            return true
        }
    }
}

extension SnipSummary {
    /// A snip from a podcast episode, not from a book.
    public var isPodcast: Bool {
        if let episode = source?.absEpisodeID, !episode.isEmpty { return true }
        return SnipBrowse.clean(media?.episodeTitle) != nil
    }

    public var createdDate: Date? { createdAt.flatMap(SnipExport.parseDate) }

    /// Read one of the timestamps snips carry.
    public static func date(from timestamp: String) -> Date? { SnipExport.parseDate(timestamp) }

    /// How long the snip runs, once it has been cut.
    public var durationS: Double? {
        guard let startS, let endS else { return nil }
        return max(0, endS - startS)
    }
}

/// One level of the arranged snips: a show, an episode, a book, an author, or a heading such as a
/// month. It holds more folders or it holds snips, never both.
public struct SnipFolder: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        case show, book, episode, author
        /// A heading that is not a thing listened to: a month, a length.
        case heading
    }

    /// Unique in the whole tree, and the same from one build of the tree to the next.
    public let id: String
    public let kind: Kind
    public let title: String
    /// The author of a book or a show.
    public let subtitle: String?
    /// The Audiobookshelf item behind a show or a book, for its cover.
    public let itemID: String?
    public let folders: [SnipFolder]
    public let snips: [SnipSummary]

    public init(
        id: String, kind: Kind, title: String, subtitle: String? = nil, itemID: String? = nil, folders: [SnipFolder] = [],
        snips: [SnipSummary] = []
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.itemID = itemID
        self.folders = folders
        self.snips = snips
    }

    /// Every snip inside, at any depth, in the order shown.
    public var allSnips: [SnipSummary] { snips + folders.flatMap(\.allSnips) }

    public var count: Int { snips.count + folders.reduce(0) { $0 + $1.count } }

    /// When the newest snip inside was made.
    public var latest: String? { allSnips.compactMap(\.createdAt).max() }

    /// The folder with this id, here or anywhere below.
    public func find(_ id: String) -> SnipFolder? {
        if self.id == id { return self }
        for folder in folders {
            if let found = folder.find(id) { return found }
        }
        return nil
    }
}

/// Arranges snips for the Snips screen and for export.
public enum SnipBrowse {
    public static let monthNames = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December",
    ]

    static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The snips arranged for a sort.
    ///
    /// - `source`: a folder per show holding a folder per episode, and a folder per book.
    /// - `author`: a folder per author holding those.
    /// - by date: one heading per month. With `relativeDates`, the last week is split out as
    ///   Today, Yesterday and Earlier this week; an export leaves that off so its names stay true.
    /// - by length: one heading per band of lengths.
    public static func tree(
        _ snips: [SnipSummary], sort: SnipSort, relativeDates: Bool = true, now: Date = Date(), calendar: Calendar = .current
    ) -> [SnipFolder] {
        switch sort {
        case .source: return sources(snips, under: "")
        case .author: return authors(snips)
        case .newest, .oldest:
            return byDate(snips, newestFirst: sort == .newest, relative: relativeDates, now: now, calendar: calendar)
        case .longest, .shortest: return byLength(snips, longestFirst: sort == .longest)
        }
    }

    public static func find(_ id: String, in tree: [SnipFolder]) -> SnipFolder? {
        for folder in tree {
            if let found = folder.find(id) { return found }
        }
        return nil
    }

    // MARK: By show or book

    /// Buckets that keep the order their keys first appeared in.
    private static func bucket<T>(_ items: [T], by key: (T) -> String) -> [(key: String, items: [T])] {
        var order: [String] = []
        var buckets: [String: [T]] = [:]
        for item in items {
            let k = key(item)
            if buckets[k] == nil { order.append(k) }
            buckets[k, default: []].append(item)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    /// The same item on the server is one folder even if its title was changed between snips.
    private static func sourceKey(_ snip: SnipSummary) -> String {
        let kind = snip.isPodcast ? "show" : "book"
        if let id = snip.source?.absItemID, !id.isEmpty { return "\(kind):\(id)" }
        return "\(kind):\(clean(snip.media?.title) ?? "")\u{1F}\(clean(snip.media?.author) ?? "")"
    }

    private static func episodeKey(_ snip: SnipSummary) -> String {
        if let id = snip.source?.absEpisodeID, !id.isEmpty { return id }
        return clean(snip.media?.episodeTitle) ?? ""
    }

    private static func listeningOrder(_ a: SnipSummary, _ b: SnipSummary) -> Bool {
        if a.itemStartS != b.itemStartS { return a.itemStartS < b.itemStartS }
        return (a.createdAt ?? "") < (b.createdAt ?? "")
    }

    /// Untitled sorts last.
    private static func titleOrder(_ a: SnipFolder, _ b: SnipFolder) -> Bool {
        let (ua, ub) = (a.title == untitled, b.title == untitled)
        if ua != ub { return ub }
        let (ka, kb) = (LibrarySort.titleKey(a.title), LibrarySort.titleKey(b.title))
        if ka != kb { return ka < kb }
        return (a.subtitle ?? "").lowercased() < (b.subtitle ?? "").lowercased()
    }

    public static let untitled = "Untitled"

    private static func sources(_ snips: [SnipSummary], under parent: String) -> [SnipFolder] {
        let folders: [SnipFolder] = bucket(snips, by: sourceKey).map { key, members in
            let id = "\(parent)/\(key)"
            // The newest snip carries the name the item has now.
            let newest = members.max { ($0.createdAt ?? "") < ($1.createdAt ?? "") } ?? members[0]
            let title = clean(newest.media?.title) ?? untitled
            let author = clean(newest.media?.author)
            let itemID = clean(newest.source?.absItemID)
            guard newest.isPodcast else {
                return SnipFolder(id: id, kind: .book, title: title, subtitle: author, itemID: itemID, snips: members.sorted(by: listeningOrder))
            }
            let episodes: [SnipFolder] = bucket(members, by: episodeKey).map { episode, heard in
                let name = heard.compactMap { clean($0.media?.episodeTitle) }.first ?? "Untitled episode"
                return SnipFolder(
                    id: "\(id)/\(episode)", kind: .episode, title: name, subtitle: title, itemID: itemID, snips: heard.sorted(by: listeningOrder))
            }
            // Episodes carry no date of their own here, so the one snipped most recently leads.
            let recent = episodes.sorted { a, b in
                let (la, lb) = (a.latest ?? "", b.latest ?? "")
                if la != lb { return la > lb }
                return a.title.lowercased() < b.title.lowercased()
            }
            return SnipFolder(id: id, kind: .show, title: title, subtitle: author, itemID: itemID, folders: recent)
        }
        return folders.sorted(by: titleOrder)
    }

    // MARK: By author

    private static func authors(_ snips: [SnipSummary]) -> [SnipFolder] {
        let unknown = "Unknown author"
        let folders: [SnipFolder] = bucket(snips) { clean($0.media?.author)?.lowercased() ?? "" }.map { key, members in
            let id = "author:\(key)"
            let name = members.compactMap { clean($0.media?.author) }.first ?? unknown
            return SnipFolder(id: id, kind: .author, title: name, folders: sources(members, under: id))
        }
        return folders.sorted { a, b in
            if (a.title == unknown) != (b.title == unknown) { return b.title == unknown }
            return a.title.lowercased() < b.title.lowercased()
        }
    }

    // MARK: By date

    private static func byDate(_ snips: [SnipSummary], newestFirst: Bool, relative: Bool, now: Date, calendar: Calendar) -> [SnipFolder] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let weekAgo = calendar.date(byAdding: .day, value: -6, to: today) ?? today

        struct Dated {
            let snip: SnipSummary
            let date: Date?
        }
        let dated = snips.map { Dated(snip: $0, date: $0.createdDate) }.sorted { a, b in
            switch (a.date, b.date) {
            case (let x?, let y?):
                if x != y { return newestFirst ? x > y : x < y }
                return a.snip.id < b.snip.id
            case (nil, nil): return a.snip.id < b.snip.id
            // Undated snips go last either way.
            case (nil, _): return false
            case (_, nil): return true
            }
        }
        // Sorted first, so the headings come out in order on their own.
        return bucket(dated) { entry -> String in
            guard let date = entry.date else { return "Undated" }
            if relative, date >= weekAgo {
                if date >= today { return "Today" }
                if date >= yesterday { return "Yesterday" }
                return "Earlier this week"
            }
            let c = calendar.dateComponents([.year, .month], from: date)
            let (year, month) = (c.year ?? 0, c.month ?? 1)
            let name = monthNames[max(1, min(12, month)) - 1]
            // An export's names sort by date in any file browser.
            return relative ? "\(name) \(year)" : String(format: "%04d-%02d %@", year, month, name)
        }.map { title, members in
            SnipFolder(id: "date:\(title)", kind: .heading, title: title, snips: members.map(\.snip))
        }
    }

    // MARK: By length

    static let lengthBands: [(limit: Double, title: String)] = [
        (15, "Under 15 seconds"), (30, "15 to 30 seconds"), (60, "30 to 60 seconds"), (120, "1 to 2 minutes"),
        (.infinity, "Over 2 minutes"),
    ]

    private static func byLength(_ snips: [SnipSummary], longestFirst: Bool) -> [SnipFolder] {
        let uncut = "Not cut yet"
        let sorted = snips.sorted { a, b in
            switch (a.durationS, b.durationS) {
            case (let x?, let y?):
                if x != y { return longestFirst ? x > y : x < y }
                return (a.createdAt ?? "") > (b.createdAt ?? "")
            case (nil, nil): return (a.createdAt ?? "") > (b.createdAt ?? "")
            case (nil, _): return false
            case (_, nil): return true
            }
        }
        return bucket(sorted) { snip -> String in
            guard let length = snip.durationS else { return uncut }
            return lengthBands.first { length < $0.limit }?.title ?? uncut
        }.map { title, members in
            SnipFolder(id: "length:\(title)", kind: .heading, title: title, snips: members)
        }
    }
}
