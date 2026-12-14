import Foundation

public enum BookSort: String, Codable, CaseIterable, Sendable {
    case title, author, series, recentlyAdded, recentlyPlayed, duration

    public var label: String {
        switch self {
        case .title: return "Title"
        case .author: return "Author"
        case .series: return "Series"
        case .recentlyAdded: return "Recently added"
        case .recentlyPlayed: return "Recently played"
        case .duration: return "Length"
        }
    }
}

public enum PodcastSort: String, Codable, CaseIterable, Sendable {
    case title, author, recentlyUpdated, recentlyPlayed

    public var label: String {
        switch self {
        case .title: return "Show"
        case .author: return "Author"
        case .recentlyUpdated: return "Recently updated"
        case .recentlyPlayed: return "Recently played"
        }
    }
}

public enum EpisodeSort: String, Codable, CaseIterable, Sendable {
    case newest, oldest, unplayed

    public var label: String {
        switch self {
        case .newest: return "Newest first"
        case .oldest: return "Oldest first"
        case .unplayed: return "Unplayed first"
        }
    }
}

public struct ItemGroup: Equatable, Identifiable, Sendable {
    /// Empty for an ungrouped list.
    public let title: String
    public let items: [ABSItemSummary]

    public init(title: String, items: [ABSItemSummary]) {
        self.title = title
        self.items = items
    }

    public var id: String { title }
}

public enum LibrarySort {
    /// Sort key for titles: case-insensitive, ignoring a leading article.
    public static func titleKey(_ title: String) -> String {
        let lower = title.lowercased().trimmingCharacters(in: .whitespaces)
        for article in ["the ", "a ", "an "] where lower.hasPrefix(article) {
            return String(lower.dropFirst(article.count))
        }
        return lower
    }

    static func authorKey(_ item: ABSItemSummary) -> String {
        (item.authorSort ?? item.author).lowercased()
    }

    static func byTitle(_ a: ABSItemSummary, _ b: ABSItemSummary) -> Bool {
        titleKey(a.title) < titleKey(b.title)
    }

    /// Most recent first; items with no date go last, in title order.
    static func byDate(_ a: Date?, _ b: Date?, _ x: ABSItemSummary, _ y: ABSItemSummary) -> Bool {
        switch (a, b) {
        case (let l?, let r?): return l == r ? byTitle(x, y) : l > r
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): return byTitle(x, y)
        }
    }

    static func bySeries(_ a: ABSItemSummary, _ b: ABSItemSummary) -> Bool {
        let sa = a.seriesSequence ?? .greatestFiniteMagnitude
        let sb = b.seriesSequence ?? .greatestFiniteMagnitude
        return sa == sb ? byTitle(a, b) : sa < sb
    }

    /// `lastPlayed` maps item id to when this phone last played it.
    public static func books(_ items: [ABSItemSummary], by sort: BookSort, lastPlayed: [String: Date] = [:]) -> [ItemGroup] {
        switch sort {
        case .title:
            return [ItemGroup(title: "", items: items.sorted(by: byTitle))]
        case .recentlyAdded:
            return [ItemGroup(title: "", items: items.sorted { byDate($0.addedAt, $1.addedAt, $0, $1) })]
        case .recentlyPlayed:
            return [ItemGroup(title: "", items: items.sorted { byDate(lastPlayed[$0.id], lastPlayed[$1.id], $0, $1) })]
        case .duration:
            return [ItemGroup(title: "", items: items.sorted { ($0.duration ?? 0) == ($1.duration ?? 0) ? byTitle($0, $1) : ($0.duration ?? 0) > ($1.duration ?? 0) })]
        case .author:
            let groups = Dictionary(grouping: items) { $0.author.isEmpty ? noAuthor : $0.author }
            return groups.map { name, books in
                // Within an author: series together and in order, then standalone titles.
                ItemGroup(title: name, items: books.sorted {
                    let (l, r) = ($0.seriesName ?? "\u{10FFFF}", $1.seriesName ?? "\u{10FFFF}")
                    return l == r ? bySeries($0, $1) : l.lowercased() < r.lowercased()
                })
            }
            .sorted(by: authorGroupOrder)
        case .series:
            let inSeries = items.filter { $0.seriesName != nil }
            let alone = items.filter { $0.seriesName == nil }
            var groups = Dictionary(grouping: inSeries) { $0.seriesName ?? "" }
                .map { ItemGroup(title: $0.key, items: $0.value.sorted(by: bySeries)) }
                .sorted { titleKey($0.title) < titleKey($1.title) }
            if !alone.isEmpty {
                groups.append(ItemGroup(title: noSeries, items: alone.sorted(by: byTitle)))
            }
            return groups
        }
    }

    public static let noAuthor = "No author"
    public static let noSeries = "No series"

    /// Authors by last name, with the "No author" group always last.
    static func authorGroupOrder(_ l: ItemGroup, _ r: ItemGroup) -> Bool {
        if (l.title == noAuthor) != (r.title == noAuthor) { return r.title == noAuthor }
        let (lk, rk) = (l.items.first.map(authorKey) ?? "", r.items.first.map(authorKey) ?? "")
        return lk == rk ? l.title < r.title : lk < rk
    }

    /// True when the sort has a field that items can be filed under.
    public static func hasFolders(_ sort: BookSort) -> Bool { sort == .author || sort == .series }
    public static func hasFolders(_ sort: PodcastSort) -> Bool { sort == .author }

    /// Podcasts in sorted groups: one per author for the author sort, a single unnamed group otherwise.
    public static func podcastGroups(_ items: [ABSItemSummary], by sort: PodcastSort, lastPlayed: [String: Date] = [:]) -> [ItemGroup] {
        guard sort == .author else {
            return [ItemGroup(title: "", items: podcasts(items, by: sort, lastPlayed: lastPlayed))]
        }
        return Dictionary(grouping: items) { $0.author.isEmpty ? noAuthor : $0.author }
            .map { ItemGroup(title: $0.key, items: $0.value.sorted(by: byTitle)) }
            .sorted(by: authorGroupOrder)
    }

    public static func podcasts(_ items: [ABSItemSummary], by sort: PodcastSort, lastPlayed: [String: Date] = [:]) -> [ABSItemSummary] {
        switch sort {
        case .title: return items.sorted(by: byTitle)
        case .author: return items.sorted { authorKey($0) == authorKey($1) ? byTitle($0, $1) : authorKey($0) < authorKey($1) }
        case .recentlyUpdated: return items.sorted { byDate($0.updatedAt, $1.updatedAt, $0, $1) }
        case .recentlyPlayed: return items.sorted { byDate(lastPlayed[$0.id], lastPlayed[$1.id], $0, $1) }
        }
    }

    /// `played` holds the ids of episodes already started or finished on this phone.
    public static func episodes(_ episodes: [ABSEpisode], by sort: EpisodeSort, played: Set<String> = []) -> [ABSEpisode] {
        let newest = episodes.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        switch sort {
        case .newest: return newest
        case .oldest: return newest.reversed()
        case .unplayed: return newest.filter { !played.contains($0.id) } + newest.filter { played.contains($0.id) }
        }
    }

    /// The episodes published just before and just after the one with `id`, whatever order the list shows.
    public static func neighbors(of id: String, in episodes: [ABSEpisode]) -> (older: ABSEpisode?, newer: ABSEpisode?) {
        let newest = Self.episodes(episodes, by: .newest)
        guard let i = newest.firstIndex(where: { $0.id == id }) else { return (nil, nil) }
        return (i + 1 < newest.count ? newest[i + 1] : nil, i > 0 ? newest[i - 1] : nil)
    }
}
