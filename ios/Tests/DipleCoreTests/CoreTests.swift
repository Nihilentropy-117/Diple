import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

@testable import DipleCore

final class PressDetectorTests: XCTestCase {
    func testDoublePressSnips() {
        var d = PressDetector(trigger: .doubleNext, window: 0.8)
        XCTAssertEqual(d.press(.next, at: 10.0), .wait(0.8))
        XCTAssertEqual(d.press(.next, at: 10.5), .act(.snip))
        // The pair is consumed: a late timeout does nothing.
        XCTAssertNil(d.timeout(at: 10.8))
    }

    func testSinglePressSkipsAfterTheWindow() {
        var d = PressDetector(trigger: .doubleNext, window: 0.8)
        XCTAssertEqual(d.press(.next, at: 10.0), .wait(0.8))
        XCTAssertNil(d.timeout(at: 10.3), "too early to give up on a second press")
        XCTAssertEqual(d.timeout(at: 10.8), .skipForward)
        XCTAssertNil(d.timeout(at: 11.0))
    }

    func testSlowSecondPressIsTwoSingles() {
        var d = PressDetector(trigger: .doubleNext, window: 0.8)
        XCTAssertEqual(d.press(.next, at: 10.0), .wait(0.8))
        XCTAssertEqual(d.timeout(at: 10.8), .skipForward)
        XCTAssertEqual(d.press(.next, at: 11.5), .wait(0.8))
    }

    func testThreePressesAreASnipThenAPendingSingle() {
        var d = PressDetector(trigger: .doubleNext, window: 0.8)
        _ = d.press(.next, at: 0.0)
        XCTAssertEqual(d.press(.next, at: 0.3), .act(.snip))
        XCTAssertEqual(d.press(.next, at: 0.6), .wait(0.8))
    }

    func testOtherButtonKeepsItsJob() {
        var d = PressDetector(trigger: .doubleNext)
        XCTAssertEqual(d.press(.previous, at: 1.0), .act(.skipBackward))
        var p = PressDetector(trigger: .doublePrevious)
        XCTAssertEqual(p.press(.next, at: 1.0), .act(.skipForward))
        XCTAssertEqual(p.press(.previous, at: 1.0), .wait(0.8))
        XCTAssertEqual(p.timeout(at: 2.0), .skipBackward)
    }

    func testSingleTriggersFireImmediately() {
        var d = PressDetector(trigger: .singleNext)
        XCTAssertEqual(d.press(.next, at: 1.0), .act(.snip))
        XCTAssertEqual(d.press(.next, at: 1.1), .act(.snip))
        var p = PressDetector(trigger: .singlePrevious)
        XCTAssertEqual(p.press(.previous, at: 1.0), .act(.snip))
        XCTAssertEqual(p.press(.next, at: 1.0), .act(.skipForward))
    }
}

final class TrackMathTests: XCTestCase {
    let tracks = [
        ABSTrack(index: 1, startOffset: 0, duration: 100, contentUrl: "/a", mimeType: nil, ext: "mp3"),
        ABSTrack(index: 2, startOffset: 100, duration: 80, contentUrl: "/b", mimeType: nil, ext: "mp3"),
    ]

    func testLocate() {
        XCTAssertEqual(TrackMath.locate(30, in: tracks)?.index, 0)
        let second = TrackMath.locate(130.5, in: tracks)!
        XCTAssertEqual(second.index, 1)
        XCTAssertEqual(second.offset, 30.5, accuracy: 1e-9)
        XCTAssertEqual(TrackMath.locate(100, in: tracks)?.index, 1)
        XCTAssertEqual(TrackMath.locate(999, in: tracks)?.offset, 80)
        XCTAssertEqual(TrackMath.locate(-5, in: tracks)?.offset, 0)
        XCTAssertNil(TrackMath.locate(1, in: []))
    }

    func testRoundTripAndDuration() {
        XCTAssertEqual(TrackMath.position(trackIndex: 1, offset: 30.5, in: tracks), 130.5)
        XCTAssertEqual(TrackMath.totalDuration(tracks), 180)
        XCTAssertEqual(formatTime(3725), "1:02:05")
        XCTAssertEqual(formatTime(65), "1:05")
    }
}

final class SettingsTests: XCTestCase {
    func testServerURLNormalization() {
        XCTAssertEqual(normalizeServerURL(" 10.1.10.40:13378/ ")?.absoluteString, "http://10.1.10.40:13378")
        XCTAssertEqual(normalizeServerURL("https://abs.example.net/audio//")?.absoluteString, "https://abs.example.net/audio")
        XCTAssertNil(normalizeServerURL(""))
        XCTAssertNil(normalizeServerURL("http://"))
    }

    func testSettingsSurviveMissingKeys() throws {
        let old = #"{"absAddress":"abs.lan","trigger":"somethingRemoved"}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(AppSettings.self, from: old)
        XCTAssertEqual(s.absAddress, "abs.lan")
        XCTAssertEqual(s.trigger, .doubleNext)
        XCTAssertEqual(s.skipForward, 30)
        let round = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(round, s)
    }

    func testResumePicksTheNewerSide() {
        let now = Date()
        let local = LocalPosition(position: 500, savedAt: now)
        let older = ABSProgress(currentTime: 300, isFinished: false, lastUpdate: now.addingTimeInterval(-60))
        let newer = ABSProgress(currentTime: 900, isFinished: false, lastUpdate: now.addingTimeInterval(60))
        let finished = ABSProgress(currentTime: 900, isFinished: true, lastUpdate: now.addingTimeInterval(60))
        XCTAssertEqual(resumePosition(local: local, server: older), 500)
        XCTAssertEqual(resumePosition(local: local, server: newer), 900)
        XCTAssertEqual(resumePosition(local: local, server: finished), 0)
        XCTAssertEqual(resumePosition(local: nil, server: older), 300)
        XCTAssertEqual(resumePosition(local: local, server: nil), 500)
        XCTAssertEqual(resumePosition(local: nil, server: nil), 0)
        XCTAssertEqual(mediaKey(itemID: "li_1", episodeID: "ep_2"), "li_1_ep_2")
    }
}

final class ModelTests: XCTestCase {
    func testSnipRequestKeepsItsShapeOnDisk() throws {
        let id = UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!
        let when = Date(timeIntervalSince1970: 1_797_170_400)
        let req = SnipRequest(id: id, itemID: "li_1", episodeID: "ep_2", position: 1234.56789, pressedAt: when, capture: 30)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as! [String: Any]
        XCTAssertEqual(obj["id"] as? String, "e621e1f8-c36c-495a-93fc-0c247a3e6e5f")
        XCTAssertEqual(obj["position_s"] as? Double, 1234.568)
        XCTAssertEqual(obj["capture_s"] as? Double, 30)
        XCTAssertEqual(obj["pressed_at"] as? String, "2026-12-13T14:00:00Z")
        let source = obj["source"] as! [String: Any]
        XCTAssertEqual(source["abs_item_id"] as? String, "li_1")
        XCTAssertEqual(source["abs_episode_id"] as? String, "ep_2")
        XCTAssertNil(obj["note"])
    }

    func testBookDetailDecoding() throws {
        let json = #"""
        {"id":"li_b","mediaType":"book","media":{"metadata":{"title":"Field Notes","authorName":"T. Author"},"duration":180,
         "tracks":[{"index":2,"startOffset":100,"duration":80,"contentUrl":"/api/items/li_b/file/22","mimeType":"audio/mpeg","metadata":{"filename":"2.mp3","ext":".mp3"}},
                   {"index":1,"startOffset":0,"duration":100,"contentUrl":"/api/items/li_b/file/11","mimeType":"audio/mpeg","metadata":{"filename":"1.mp3","ext":".mp3"}}]}}
        """#.data(using: .utf8)!
        let detail = ABSItemDetail(raw: try JSONDecoder().decode(RawItem.self, from: json))
        XCTAssertEqual(detail.title, "Field Notes")
        XCTAssertEqual(detail.author, "T. Author")
        XCTAssertEqual(detail.tracks.map(\.index), [1, 2])
        XCTAssertEqual(detail.tracks[0].ext, "mp3")
        XCTAssertFalse(detail.isPodcast)
    }

    func testBookWithoutATrackListPlaysFromItsAudioFiles() throws {
        // No tracks, a numeric file id, an excluded file, one broken entry, and a chapter list of the wrong kind.
        let json = #"""
        {"id":"li_c","mediaType":"book","media":{"metadata":{"title":"Loose Files"},"duration":"long","chapters":"none",
         "audioFiles":[{"index":2,"ino":22,"duration":80,"mimeType":"audio/mp4","metadata":{"filename":"b.m4b","ext":".m4b"}},
                       "junk",
                       {"index":3,"ino":"33","duration":5,"exclude":true},
                       {"index":1,"ino":"11","duration":100,"mimeType":"audio/mpeg","metadata":{"filename":"a.mp3","ext":".mp3"}}]}}
        """#.data(using: .utf8)!
        let detail = ABSItemDetail(raw: try JSONDecoder().decode(RawItem.self, from: json))
        XCTAssertEqual(detail.tracks.map(\.contentUrl), ["/api/items/li_c/file/11", "/api/items/li_c/file/22"])
        XCTAssertEqual(detail.tracks.map(\.startOffset), [0, 100])
        XCTAssertEqual(detail.tracks.map(\.ext), ["mp3", "m4b"])
        XCTAssertEqual(detail.duration, 180)
    }

    func testTrackWithoutAnAddressIsFoundThroughItsFile() throws {
        let json = #"""
        {"id":"li_d","mediaType":"book","media":{"tracks":[{"index":1,"startOffset":0,"duration":60,"ino":"9","metadata":{"ext":".mp3"}}]}}
        """#.data(using: .utf8)!
        let detail = ABSItemDetail(raw: try JSONDecoder().decode(RawItem.self, from: json))
        XCTAssertEqual(detail.tracks.map(\.contentUrl), ["/api/items/li_d/file/9"])
    }

    func testLogKeepsItsNewestLinesAcrossRuns() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let log = AppLog()
        log.add("app", "before the file")
        log.start(file: file)
        for n in 1...(AppLog.maxLines + 50) {
            log.add("test", "line \(n)\nsecond half")
        }
        XCTAssertEqual(log.entries.count, AppLog.maxLines)
        XCTAssertTrue(log.entries.last?.hasSuffix("[test] line \(AppLog.maxLines + 50) second half") ?? false)

        let later = AppLog()
        later.start(file: file)
        XCTAssertEqual(later.entries.count, AppLog.maxLines)
        XCTAssertEqual(later.entries.last, log.entries.last)
        later.clear()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "")
    }

    func testServerUnderAPathIsNotNamedTwiceInATrackAddress() throws {
        let track = ABSTrack(index: 1, startOffset: 0, duration: 1, contentUrl: "/audiobookshelf/api/items/li_b/file/11", mimeType: nil, ext: "mp3")
        let under = ABSClient(baseURL: URL(string: "https://abs.example/audiobookshelf")!, token: "t")
        XCTAssertEqual(try under.trackURL(track).absoluteString, "https://abs.example/audiobookshelf/api/items/li_b/file/11")
        let root = ABSClient(baseURL: URL(string: "https://abs.example")!, token: "t")
        XCTAssertEqual(try root.trackURL(track).absoluteString, "https://abs.example/audiobookshelf/api/items/li_b/file/11")
    }

    func testShapeOfAnAnswerLeavesOutItsText() {
        let json = #"""
        {"id":"li_e","mediaType":"book","isMissing":false,"libraryFiles":[{"fileType":"audio","metadata":{"ext":".opus"}},{"fileType":"image","metadata":{"ext":".jpg"}}],
         "media":{"metadata":{"title":"Private Title"},"tracks":[],"audioFiles":[],"numTracks":0,"ebookFile":null}}
        """#.data(using: .utf8)!
        let lines = ABSClient.shape(of: json)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("isMissing: 0") || lines[0].contains("isMissing: false"), lines[0])
        XCTAssertTrue(lines[1].contains("kinds audio 1, image 1, extensions .jpg .opus"), lines[1])
        XCTAssertTrue(lines[2].contains("audioFiles: list of 0") && lines[2].contains("numTracks: 0"), lines[2])
        XCTAssertFalse(lines.joined().contains("Private Title"))
    }

    func testFailedRequestsAreLoggedWithoutTheirQuery() {
        var req = URLRequest(url: URL(string: "http://10.0.0.5:13378/api/items/li_b/cover?token=secret")!)
        req.httpMethod = "GET"
        XCTAssertEqual(HTTP.label(req), "GET /api/items/li_b/cover")
    }

    func testPodcastDetailDecoding() throws {
        let json = #"""
        {"id":"li_p","mediaType":"podcast","media":{"metadata":{"title":"Shop Talk","author":"Host"},
         "episodes":[
           {"id":"old","title":"Old","publishedAt":1700000000000,"duration":600,"audioFile":{"ino":"77","duration":600,"mimeType":"audio/mpeg","metadata":{"filename":"old.mp3"}}},
           {"id":"new","title":"New","publishedAt":1790000000000,"audioTrack":{"index":1,"startOffset":0,"duration":900,"contentUrl":"/api/items/li_p/file/88","mimeType":"audio/mp4","metadata":{"ext":".m4a"}}},
           {"id":"remote","title":"Not downloaded","publishedAt":null}
         ]}}
        """#.data(using: .utf8)!
        let detail = ABSItemDetail(raw: try JSONDecoder().decode(RawItem.self, from: json))
        XCTAssertTrue(detail.isPodcast)
        XCTAssertEqual(detail.episodes.map(\.id), ["new", "old", "remote"])
        XCTAssertEqual(detail.episodes[0].track?.ext, "m4a")
        XCTAssertEqual(detail.episodes[0].duration, 900)
        XCTAssertEqual(detail.episodes[1].track?.contentUrl, "/api/items/li_p/file/77")
        XCTAssertEqual(detail.episodes[1].track?.ext, "mp3")
        XCTAssertNil(detail.episodes[2].track)
    }
}

final class ChimeTests: XCTestCase {
    func testWavHeaderIsWellFormed() {
        let wav = ChimeWAV.make()
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<16], as: UTF8.self), "WAVEfmt ")
        let riffSize = wav[4..<8].enumerated().reduce(0) { $0 + Int($1.element) << (8 * $1.offset) }
        XCTAssertEqual(riffSize, wav.count - 8)
        let dataSize = wav[40..<44].enumerated().reduce(0) { $0 + Int($1.element) << (8 * $1.offset) }
        XCTAssertEqual(dataSize, wav.count - 44)
        let seconds = Double(dataSize / 2) / Double(ChimeWAV.sampleRate)
        XCTAssertEqual(seconds, 0.25, accuracy: 0.01)
    }
}

final class LibraryTests: XCTestCase {
    func book(_ id: String, _ title: String, _ author: String, lf: String? = nil, series: String? = nil, seq: Double? = nil,
              added: Double? = nil, dur: Double? = nil) -> ABSItemSummary {
        ABSItemSummary(id: id, mediaType: "book", title: title, author: author, authorSort: lf, duration: dur,
                       seriesName: series, seriesSequence: seq, addedAt: added.map { Date(timeIntervalSince1970: $0) })
    }

    lazy var shelf = [
        book("1", "The Way of Kings", "Brandon Sanderson", lf: "Sanderson, Brandon", series: "Stormlight", seq: 1, added: 10, dur: 100),
        book("2", "Words of Radiance", "Brandon Sanderson", lf: "Sanderson, Brandon", series: "Stormlight", seq: 2, added: 30, dur: 300),
        book("3", "A Memory Called Empire", "Arkady Martine", lf: "Martine, Arkady", added: 20, dur: 200),
        book("4", "Elantris", "Brandon Sanderson", lf: "Sanderson, Brandon", added: 5, dur: 50),
    ]

    func testSeriesLabelParsing() {
        XCTAssertEqual(parseSeries("The Expanse #3")?.name, "The Expanse")
        XCTAssertEqual(parseSeries("The Expanse #3")?.sequence, 3)
        XCTAssertEqual(parseSeries("Discworld #2.5, Death #1")?.sequence, 2.5)
        XCTAssertEqual(parseSeries("Standalone Saga")?.name, "Standalone Saga")
        XCTAssertNil(parseSeries("Standalone Saga")?.sequence)
        XCTAssertNil(parseSeries(nil))
        XCTAssertNil(parseSeries(""))
    }

    func testTitleSortIgnoresArticles() {
        let ids = LibrarySort.books(shelf, by: .title)[0].items.map(\.id)
        XCTAssertEqual(ids, ["4", "3", "1", "2"])  // Elantris, Memory, Way, Words
    }

    func testAuthorGroupsUseLastNamesAndKeepSeriesInOrder() {
        let groups = LibrarySort.books(shelf, by: .author)
        XCTAssertEqual(groups.map(\.title), ["Martine, Arkady", "Sanderson, Brandon"])
        XCTAssertEqual(groups[1].items.map(\.id), ["1", "2", "4"])
    }

    func testAuthorVariantsMergeIntoOneGroup() {
        let messy = [
            book("1", "A", "Robert Asprin"), book("2", "B", "Asprin, Robert"), book("3", "C", "Robert Asprin (rsv)"),
            book("4", "D", "Robert Asprin, Linda Evans"), book("5", "E", "Robert Asprin, Jody Lynn Nye"),
            book("6", "F", "Mary H. Herbert – (ebook by Undead)"), book("7", "G", "mary h herbert"),
            book("8", "H", "L. David Allen"), book("9", "I", "Isaac Asimov"), book("10", "J", "(unknown)"),
        ]
        let groups = LibrarySort.books(messy, by: .author)
        XCTAssertEqual(groups.map(\.title), ["Allen, L. David", "Asimov, Isaac", "Asprin, Robert", "Herbert, Mary H.", "No author"])
        XCTAssertEqual(groups[2].items.map(\.id), ["1", "2", "3", "4", "5"])
        XCTAssertEqual(groups[3].items.map(\.id), ["6", "7"])

        XCTAssertEqual(AuthorName.filed("Ursula K. Le Guin"), "Le Guin, Ursula K.")
        XCTAssertEqual(AuthorName.filed("Le Guin, Ursula K."), "Le Guin, Ursula K.")
        XCTAssertEqual(AuthorName.filed("Martin Luther King, Jr."), "King, Martin Luther")
        XCTAssertEqual(AuthorName.filed("Neil Gaiman & Terry Pratchett"), "Gaiman, Neil")
        XCTAssertEqual(AuthorName.filed("Plato"), "Plato")
        XCTAssertEqual(AuthorName.key("J.R.R. Tolkien"), AuthorName.key("J. R. R. Tolkien"))
    }

    func testPodcastWebURL() {
        let server = URL(string: "https://abs.example.com/audiobookshelf")!
        XCTAssertEqual(LibrarySnapshot().podcastWebURL(server: server), server)
        let data = #"{"libraries":[{"id":"lb","name":"Books","mediaType":"book"},{"id":"lp","name":"Pods","mediaType":"podcast"}]}"#
        let libs = try! JSONDecoder().decode([String: [ABSLibrary]].self, from: data.data(using: .utf8)!)["libraries"]!
        XCTAssertEqual(
            LibrarySnapshot(libraries: libs).podcastWebURL(server: server).absoluteString,
            "https://abs.example.com/audiobookshelf/library/lp")
    }

    func testSeriesGroups() {
        let groups = LibrarySort.books(shelf, by: .series)
        XCTAssertEqual(groups.map(\.title), ["Stormlight", "No series"])
        XCTAssertEqual(groups[0].items.map(\.id), ["1", "2"])
    }

    func testItemsMissingTheFieldGoInALastFolder() {
        let anon = book("9", "Anonymous Tales", "")
        let byAuthor = LibrarySort.books(shelf + [anon], by: .author)
        XCTAssertEqual(byAuthor.map(\.title), ["Martine, Arkady", "Sanderson, Brandon", "No author"])
        XCTAssertEqual(byAuthor.last?.items.map(\.id), ["9"])

        func pod(_ id: String, _ title: String, _ author: String) -> ABSItemSummary {
            ABSItemSummary(id: id, mediaType: "podcast", title: title, author: author)
        }
        let pods = [pod("a", "Zebra Talk", ""), pod("b", "Shop Talk", "Host B"), pod("c", "Alpha Hour", "Host A"), pod("d", "Beta Hour", "Host A")]
        let groups = LibrarySort.podcastGroups(pods, by: .author)
        XCTAssertEqual(groups.map(\.title), ["Host A", "Host B", "No author"])
        XCTAssertEqual(groups[0].items.map(\.id), ["c", "d"])
        XCTAssertEqual(LibrarySort.podcastGroups(pods, by: .title).map(\.title), [""])
        XCTAssertTrue(LibrarySort.hasFolders(BookSort.series))
        XCTAssertFalse(LibrarySort.hasFolders(BookSort.title))
        XCTAssertTrue(LibrarySort.hasFolders(PodcastSort.author))
    }

    func testDateAndLengthSorts() {
        XCTAssertEqual(LibrarySort.books(shelf, by: .recentlyAdded)[0].items.map(\.id), ["2", "3", "1", "4"])
        XCTAssertEqual(LibrarySort.books(shelf, by: .duration)[0].items.map(\.id), ["2", "3", "1", "4"])
        let played = ["4": Date(timeIntervalSince1970: 99), "1": Date(timeIntervalSince1970: 50)]
        XCTAssertEqual(LibrarySort.books(shelf, by: .recentlyPlayed, lastPlayed: played)[0].items.map(\.id), ["4", "1", "3", "2"])
    }

    func testEpisodeSorts() {
        func ep(_ id: String, _ t: Double) -> ABSEpisode {
            ABSEpisode(id: id, title: id, publishedAt: Date(timeIntervalSince1970: t), duration: 1, track: nil)
        }
        let eps = [ep("a", 1), ep("c", 3), ep("b", 2)]
        XCTAssertEqual(LibrarySort.episodes(eps, by: .newest).map(\.id), ["c", "b", "a"])
        XCTAssertEqual(LibrarySort.episodes(eps, by: .oldest).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(LibrarySort.episodes(eps, by: .unplayed, played: ["c"]).map(\.id), ["b", "a", "c"])
    }

    func testEpisodeNeighbors() {
        func ep(_ id: String, _ t: Double) -> ABSEpisode {
            ABSEpisode(id: id, title: id, publishedAt: Date(timeIntervalSince1970: t), duration: 1, track: nil)
        }
        let eps = [ep("a", 1), ep("c", 3), ep("b", 2)]
        XCTAssertEqual(LibrarySort.neighbors(of: "b", in: eps).older?.id, "a")
        XCTAssertEqual(LibrarySort.neighbors(of: "b", in: eps).newer?.id, "c")
        XCTAssertNil(LibrarySort.neighbors(of: "c", in: eps).newer)
        XCTAssertNil(LibrarySort.neighbors(of: "a", in: eps).older)
        XCTAssertNil(LibrarySort.neighbors(of: "zz", in: eps).newer)
    }

    func testChapterMath() throws {
        let json = #"""
        {"id":"li_c","mediaType":"book","media":{"metadata":{"title":"T"},"duration":300,
         "tracks":[{"index":1,"startOffset":0,"duration":300,"contentUrl":"/f/1"}],
         "chapters":[{"id":1,"start":100,"end":200,"title":" "},{"id":0,"start":0,"end":100,"title":"Intro"},{"id":2,"start":200,"end":300,"title":"End"}]}}
        """#.data(using: .utf8)!
        let detail = ABSItemDetail(raw: try JSONDecoder().decode(RawItem.self, from: json))
        XCTAssertEqual(detail.chapters.map(\.title), ["Intro", "Chapter 1", "End"])
        XCTAssertEqual(try JSONDecoder().decode(ABSItemDetail.self, from: JSONEncoder().encode(detail)), detail)
        // A detail saved before chapters existed still decodes.
        let legacy = #"{"id":"x","mediaType":"book","title":"T","author":"","duration":1,"tracks":[],"episodes":[]}"#.data(using: .utf8)!
        XCTAssertEqual(try JSONDecoder().decode(ABSItemDetail.self, from: legacy).chapters, [])

        let marks = ChapterMath.marks(chapters: detail.chapters, tracks: detail.tracks)
        XCTAssertEqual(marks, [0, 100, 200])
        XCTAssertEqual(ChapterMath.next(from: 50, marks: marks), 100)
        XCTAssertEqual(ChapterMath.next(from: 99.8, marks: marks), 200)
        XCTAssertNil(ChapterMath.next(from: 250, marks: marks))
        XCTAssertEqual(ChapterMath.previous(from: 150, marks: marks), 100)
        XCTAssertEqual(ChapterMath.previous(from: 101, marks: marks), 0)
        XCTAssertEqual(ChapterMath.previous(from: 1, marks: marks), 0)
        XCTAssertEqual(ChapterMath.previous(from: 40, marks: []), 0)
        XCTAssertEqual(ChapterMath.chapter(at: 150, in: detail.chapters)?.title, "Chapter 1")

        // Without chapters the audio files are the stretches.
        let files = [
            ABSTrack(index: 1, startOffset: 0, duration: 60, contentUrl: "/a", mimeType: nil, ext: "mp3"),
            ABSTrack(index: 2, startOffset: 60, duration: 60, contentUrl: "/b", mimeType: nil, ext: "mp3"),
        ]
        XCTAssertEqual(ChapterMath.marks(chapters: [], tracks: files), [0, 60])
    }

    func testThemeSetting() throws {
        var s = AppSettings()
        XCTAssertEqual(s.theme, .system)
        s.theme = .retro
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)).theme, .retro)
        let unknown = #"{"theme":"vaporwave"}"#.data(using: .utf8)!
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: unknown).theme, .system)
    }

    func testStoreRoundTrip() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("diple-store-\(UUID().uuidString)")
        let store = LibraryStore(directory: dir)
        XCTAssertNil(store.loadSnapshot())
        let libs = [ABSLibrary(id: "L1", name: "Books", mediaType: "book"), ABSLibrary(id: "L2", name: "Pods", mediaType: "podcast")]
        let pod = ABSItemSummary(id: "p", mediaType: "podcast", title: "Show", author: "Host", episodeCount: 4)
        store.save(LibrarySnapshot(libraries: libs, items: ["L1": shelf, "L2": [pod]]))
        let back = LibraryStore(directory: dir).loadSnapshot()
        XCTAssertEqual(back?.items(podcasts: false).count, 4)
        XCTAssertEqual(back?.items(podcasts: true), [pod])

        let detail = ABSItemDetail(
            id: "li/odd id", mediaType: "podcast", title: "Show", author: "Host", duration: 0, tracks: [],
            episodes: [ABSEpisode(id: "e", title: "E", publishedAt: nil, duration: 9,
                                  track: ABSTrack(index: 1, startOffset: 0, duration: 9, contentUrl: "/x", mimeType: nil, ext: "mp3"))])
        store.save(detail)
        XCTAssertEqual(store.loadDetail(itemID: "li/odd id"), detail)
        XCTAssertNil(store.loadDetail(itemID: "missing"))
    }
}

final class EvictionTests: XCTestCase {
    func entry(_ key: String, gb: Double, finished: Bool = false, played: Double? = nil, downloaded: Double = 0, protected: Bool = false) -> CacheEntry {
        CacheEntry(key: key, bytes: Int64(gb * 1e9), finished: finished, lastPlayed: played.map { Date(timeIntervalSince1970: $0) },
                   downloadedAt: Date(timeIntervalSince1970: downloaded), protected: protected)
    }

    func testNothingToDoUnderTheCapOrWithoutOne() {
        let e = [entry("a", gb: 1), entry("b", gb: 1)]
        XCTAssertEqual(Eviction.plan(e, capBytes: Int64(3e9)), [])
        XCTAssertEqual(Eviction.plan(e, capBytes: nil), [])
    }

    func testFinishedGoFirstThenLeastRecentlyPlayed() {
        let e = [
            entry("recent", gb: 2, played: 300),
            entry("stale", gb: 2, played: 100),
            entry("done-new", gb: 1, finished: true, downloaded: 50),
            entry("done-old", gb: 1, finished: true, downloaded: 10),
            entry("never", gb: 2, downloaded: 20),
        ]
        // 8 GB held, cap 5: drop both finished (2), then the never-played one (2) to reach 4.
        XCTAssertEqual(Eviction.plan(e, capBytes: Int64(5e9)), ["done-old", "done-new", "never"])
        XCTAssertEqual(Eviction.plan(e, capBytes: Int64(7e9)), ["done-old"])
    }

    func testProtectedItemsSurviveEvenOverTheCap() {
        let e = [entry("playing", gb: 4, protected: true), entry("pinned", gb: 4, finished: true, protected: true), entry("x", gb: 1)]
        XCTAssertEqual(Eviction.plan(e, capBytes: Int64(2e9)), ["x"])
    }

    func testAutoDownloadPlan() {
        let plan = Eviction.autoDownloadPlan(
            episodes: ["e5", "e4", "e3", "e2", "e1"], keep: 3, downloaded: ["e4", "e2", "e1"],
            autoDownloaded: ["e2", "e1"], protected: ["e1"])
        XCTAssertEqual(plan.fetch, ["e5", "e3"])
        XCTAssertEqual(plan.drop, ["e2"], "e1 is protected; manual downloads are never dropped")
    }
}

final class TranscriptTests: XCTestCase {
    let words: [TranscriptWord] = {
        let spec: [(String, Double)] = [
            ("Dr.", 0), ("Alvarez", 0.4), ("asked.", 0.8), ("It", 1.4), ("was", 1.8), ("not.", 2.2), ("Later", 5.0), ("on", 5.4),
        ]
        return spec.map { TranscriptWord(w: $0.0, s: $0.1, e: $0.1 + 0.35) }
    }()

    func testSentenceSplitting() {
        let s = Transcript.sentences(words)
        XCTAssertEqual(s.map(\.text), ["Dr. Alvarez asked.", "It was not.", "Later on"])
        XCTAssertEqual(s[1].start, 1.4)
        XCTAssertEqual(s[1].end, 2.55, accuracy: 1e-9)
    }

    func testSelectionAndText() {
        let s = Transcript.sentences(words)
        XCTAssertEqual(Transcript.selection(s, start: 1.2, end: 2.9), 1...1)
        XCTAssertEqual(Transcript.selection(s, start: 0, end: 6), 0...2)
        XCTAssertNil(Transcript.selection(s, start: 3, end: 4))
        XCTAssertEqual(Transcript.text(words, from: 1.4, to: 2.55), "It was not.")
    }

    func testTapToGrowAndTrim() {
        XCTAssertEqual(Transcript.toggle(0, in: 1...1), 0...1, "tap above grows upward")
        XCTAssertEqual(Transcript.toggle(2, in: 0...1), 0...2, "tap below grows downward")
        XCTAssertEqual(Transcript.toggle(0, in: 0...2), 1...2, "tap first trims it")
        XCTAssertEqual(Transcript.toggle(2, in: 0...2), 0...1, "tap last trims it")
        XCTAssertEqual(Transcript.toggle(1, in: 0...2), 0...2, "tap in the middle does nothing")
        XCTAssertEqual(Transcript.toggle(1, in: 1...1), 1...1, "the last sentence cannot be trimmed away")
        XCTAssertEqual(Transcript.toggle(4, in: nil), 4...4)
    }
}

final class DictationEndpointerTests: XCTestCase {
    func testGivesUpWhenNothingIsSaid() {
        var e = DictationEndpointer(silence: 2, noSpeech: 5, maxLength: 30)
        XCTAssertFalse(e.shouldStop(at: 100), "not started yet")
        e.start(at: 100)
        XCTAssertFalse(e.shouldStop(at: 104.9))
        XCTAssertTrue(e.shouldStop(at: 105))
    }

    func testStopsAfterAPauseOnceSomethingWasSaid() {
        var e = DictationEndpointer(silence: 2, noSpeech: 5, maxLength: 30)
        e.start(at: 0)
        e.heard(at: 4.5)
        XCTAssertTrue(e.hasHeardSpeech)
        XCTAssertFalse(e.shouldStop(at: 6.4), "speech moves the deadline past the no-speech limit")
        XCTAssertTrue(e.shouldStop(at: 6.5))
        e.heard(at: 6.4)
        XCTAssertFalse(e.shouldStop(at: 8.3))
    }

    func testHardLimit() {
        var e = DictationEndpointer(silence: 2, noSpeech: 5, maxLength: 30)
        e.start(at: 0)
        for t in stride(from: 1.0, through: 30.0, by: 1.0) { e.heard(at: t) }
        XCTAssertFalse(e.shouldStop(at: 29.9))
        XCTAssertTrue(e.shouldStop(at: 30), "someone who never pauses is still cut off")
    }

    func testRestartForgetsTheLastNote() {
        var e = DictationEndpointer()
        e.start(at: 0)
        e.heard(at: 1)
        e.start(at: 50)
        XCTAssertFalse(e.hasHeardSpeech)
        XCTAssertFalse(e.shouldStop(at: 54))
    }
}

final class SnipExportTests: XCTestCase {
    let utc = TimeZone(identifier: "UTC")!
    let exportedAt = Date(timeIntervalSince1970: 1_797_206_400)  // 2026-12-14 00:00 UTC

    /// Build a snip from the JSON it is kept as.
    func snip(
        id: String = UUID().uuidString.lowercased(), title: String? = "The Book", author: String? = "Last, First",
        episode: String? = nil, start: Double? = 10, end: Double? = 25, trackStart: Double? = nil, text: String? = "A quote.",
        note: String? = nil, created: String? = "2026-11-30T15:04:05Z", reviewed: String? = nil, edited: Bool = false,
        itemID: String? = nil, episodeID: String? = nil
    ) -> SnipSummary {
        var obj: [String: Any] = ["id": id, "status": "ready", "position_s": 20.0]
        if let itemID {
            var source: [String: Any] = ["abs_item_id": itemID]
            if let episodeID { source["abs_episode_id"] = episodeID }
            obj["source"] = source
        }
        var media: [String: Any] = [:]
        if let title { media["title"] = title }
        if let author { media["author"] = author }
        if let episode { media["episode_title"] = episode }
        if !media.isEmpty { obj["media"] = media }
        if let start { obj["start_s"] = start }
        if let end { obj["end_s"] = end }
        if let trackStart {
            obj["file"] = [
                "root": "/books", "rel_path": "a/b.mp3", "sha256": "00", "size": 1, "duration_s": 100.0, "track_start_s": trackStart,
                "offset_s": 20.0,
            ]
        }
        if let text { obj["text"] = text }
        if let note { obj["note"] = note }
        if let created { obj["created_at"] = created }
        if let reviewed { obj["reviewed_at"] = reviewed }
        if edited { obj["text_edited"] = true }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(SnipSummary.self, from: data)
    }

    /// A small RFC 4180 reader, written apart from the writer so the two can disagree.
    func parseCSV(_ raw: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        // Work in scalars: Swift treats "\r\n" as one Character, which would hide the line ends.
        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < scalars.count, scalars[i + 1] == "\"" {
                        field.unicodeScalars.append("\"")
                        i += 1
                    } else {
                        quoted = false
                    }
                } else {
                    field.unicodeScalars.append(c)
                }
            } else if c == "\"" {
                quoted = true
            } else if c == "," {
                row.append(field)
                field = ""
            } else if c == "\r", i + 1 < scalars.count, scalars[i + 1] == "\n" {
                row.append(field)
                rows.append(row)
                row = []
                field = ""
                i += 1
            } else {
                field.unicodeScalars.append(c)
            }
            i += 1
        }
        return rows
    }

    func testSummaryDecodesWithAndWithoutTheNewFields() {
        let bare = snip(start: nil, end: nil, created: nil)
        XCTAssertNil(bare.createdAt)
        XCTAssertNil(bare.file)
        XCTAssertEqual(bare.itemStartS, 20, "an unprocessed snip stands at its press")
        XCTAssertNil(bare.itemEndS)

        let second = snip(start: 10, end: 25, trackStart: 3600)
        XCTAssertEqual(second.createdAt, "2026-11-30T15:04:05Z")
        XCTAssertEqual(second.itemStartS, 3610, "file times are moved onto the book's timeline")
        XCTAssertEqual(second.itemEndS, 3625)
        XCTAssertEqual(snip(start: 10, end: 25).itemStartS, 10)
    }

    func testUpdateEncodesNoteOnlyWhenSet() throws {
        func keys(_ u: SnipUpdate) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(u)) as! [String: Any]
        }
        XCTAssertNil(try keys(SnipUpdate(reviewed: true))["note"], "nil must leave the note alone")
        XCTAssertEqual(try keys(SnipUpdate(note: ""))["note"] as? String, "", "an empty note is sent, and clears it")
        XCTAssertEqual(try keys(SnipUpdate(note: "hi"))["note"] as? String, "hi")
    }

    func testDetailDecodesItsNote() throws {
        let json = #"{"id":"a","status":"ready","note":"remember this"}"#
        XCTAssertEqual(try JSONDecoder().decode(SnipDetail.self, from: Data(json.utf8)).note, "remember this")
        let none = #"{"id":"a","status":"ready"}"#
        XCTAssertNil(try JSONDecoder().decode(SnipDetail.self, from: Data(none.utf8)).note)
    }

    func testGroupsByBookAndEpisodeInListeningOrder() {
        let snips = [
            snip(id: "late", start: 500, text: "late"),
            snip(id: "ep", title: "A Show", author: "Host", episode: "Episode 2", text: "ep"),
            snip(id: "early", start: 5, text: "early"),
            snip(id: "part2", start: 1, trackStart: 3600, text: "part two"),
            snip(id: "none", title: nil, author: nil, text: "orphan"),
        ]
        let groups = SnipExport.groups(snips)
        XCTAssertEqual(groups.map(\.title), ["A Show", "The Book", nil], "sorted by title, untitled last")
        XCTAssertEqual(groups[0].episodeTitle, "Episode 2")
        XCTAssertEqual(groups[1].snips.map(\.id), ["early", "late", "part2"], "a later file sorts after an earlier one")
        XCTAssertEqual(groups[1].author, "Last, First")

        let namesakes = SnipExport.groups([snip(title: "Poems", author: "A"), snip(title: "Poems", author: "B")])
        XCTAssertEqual(namesakes.count, 2, "two books that share a title stay apart")
    }

    func testFileNames() {
        let book = SnipExport.groups([snip()])[0]
        XCTAssertEqual(SnipExport.baseName(book), "Last, First - The Book")
        let episode = SnipExport.groups([snip(title: "A Show", author: "Host", episode: "Ep: 1/2?")])[0]
        XCTAssertEqual(SnipExport.baseName(episode), "A Show - Ep 1 2", "podcasts are named by show and episode")

        XCTAssertEqual(SnipExport.safeFileName("a/b\\c:d*e?f\"g<h>i|j"), "a b c d e f g h i j")
        XCTAssertEqual(SnipExport.safeFileName("  .hidden.  "), "hidden")
        XCTAssertEqual(SnipExport.safeFileName("tab\there\nnewline"), "tab here newline")
        XCTAssertEqual(SnipExport.safeFileName("///"), "Untitled")
        XCTAssertEqual(SnipExport.safeFileName(String(repeating: "x", count: 300)).count, 120)
        XCTAssertEqual(SnipExport.safeFileName("Ünïcödé 日本語"), "Ünïcödé 日本語")

        let untitled = SnipExport.groups([snip(title: nil, author: nil)])[0]
        XCTAssertEqual(SnipExport.baseName(untitled), "Untitled")
    }

    func testCollidingNamesAreNumbered() {
        // Different titles that become the same file name once unsafe characters are gone.
        let groups = SnipExport.groups([
            snip(title: "What?", author: "A"), snip(title: "What", author: "A"), snip(title: "WHAT:", author: "a"),
        ])
        XCTAssertEqual(groups.count, 3)
        let names = SnipExport.fileNames(groups)
        XCTAssertEqual(Set(names.map { $0.lowercased() }).count, 3, "names must differ even without case")
        XCTAssertTrue(names.allSatisfy { $0.hasSuffix(".md") })
        XCTAssertEqual(names.filter { $0.contains("(2)") }.count, 1)
        XCTAssertEqual(names.filter { $0.contains("(3)") }.count, 1)
    }

    func testMarkdownForABook() {
        let group = SnipExport.groups([
            snip(id: "b", start: 3755, text: "Second quote.", note: "  check this  "),
            snip(id: "a", start: 65, text: "First line.\nSecond line."),
        ])[0]
        let md = SnipExport.markdown(group, exportedAt: exportedAt, timeZone: utc)
        let expected = """
            ---
            title: "The Book"
            author: "Last, First"
            source: diple
            exported: 2026-12-14
            snips: 2
            ---

            # The Book

            *Last, First*

            > First line.
            > Second line.

            — 1:05 · snipped 2026-11-30

            ---

            > Second quote.

            — 1:02:35 · snipped 2026-11-30

            **Note:** check this

            """
        XCTAssertEqual(md, expected)
        XCTAssertFalse(md.contains("clips/"), "audio is linked only when asked for")
    }

    func testMarkdownForAnEpisodeWithClips() {
        let group = SnipExport.groups([snip(id: "abc", title: "A \"Quoted\" Show", author: "Host", episode: "Episode 9")])[0]
        let md = SnipExport.markdown(group, clipsFolder: "clips", exportedAt: exportedAt, timeZone: utc)
        XCTAssertTrue(md.contains(#"title: "A \"Quoted\" Show""#), "quotes are escaped in the front matter")
        XCTAssertTrue(md.contains(#"episode: "Episode 9""#))
        XCTAssertTrue(md.contains("\n# Episode 9\n\n*A \"Quoted\" Show*\n"))
        XCTAssertTrue(md.contains("![clip](clips/abc.m4a)"))
    }

    func testMarkdownWithoutSpeechOrDate() {
        let group = SnipExport.groups([snip(text: "  ", note: "just the sound", created: nil)])[0]
        let md = SnipExport.markdown(group, exportedAt: exportedAt, timeZone: utc)
        XCTAssertTrue(md.contains("*(No speech found.)*\n\n— 0:10\n\n**Note:** just the sound"))
    }

    func testMarkdownDatesFollowTheTimeZone() throws {
        // 23:30 UTC is already the next day in Tokyo.
        let group = SnipExport.groups([snip(created: "2026-11-30T23:30:00.250Z")])[0]
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        XCTAssertTrue(SnipExport.markdown(group, exportedAt: exportedAt, timeZone: tokyo).contains("snipped 2026-12-01"))
        XCTAssertTrue(SnipExport.markdown(group, exportedAt: exportedAt, timeZone: utc).contains("snipped 2026-11-30"))
    }

    func testExportNames() {
        XCTAssertEqual(SnipExport.folderName(exportedAt: exportedAt, timeZone: utc), "Diple snips 2026-12-14")
        XCTAssertEqual(SnipExport.csvFileName(exportedAt: exportedAt, timeZone: utc), "diple-snips-2026-12-14.csv")
    }

    // MARK: Sorting and filtering

    /// A small collection: one show with two episodes, two books by one author, one by another.
    func collection() -> [SnipSummary] {
        [
            snip(id: "e9a", title: "A Show", author: "Host", episode: "Episode 9", start: 50, end: 60, created: "2026-12-14T09:00:00Z",
                itemID: "show", episodeID: "e9"),
            snip(id: "e9b", title: "A Show", author: "Host", episode: "Episode 9", start: 5, end: 105, note: "hm",
                created: "2026-12-13T09:00:00Z", itemID: "show", episodeID: "e9"),
            snip(id: "e2", title: "A Show", author: "Host", episode: "Episode 2", start: 0, end: 20, created: "2026-10-02T09:00:00Z",
                itemID: "show", episodeID: "e2"),
            snip(id: "b1", title: "The Book", start: 10, end: 50, created: "2026-12-09T09:00:00Z", edited: true, itemID: "book"),
            snip(id: "b2", title: "Another Book", start: 10, end: 300, created: "2025-03-01T09:00:00Z", itemID: "other"),
            snip(id: "z", title: "Zed", author: "Someone Else", start: nil, end: nil, created: nil, itemID: "zed"),
        ]
    }

    var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar
    }

    func testSortByShowNestsEpisodesInTheirShow() {
        let tree = SnipBrowse.tree(collection(), sort: .source)
        XCTAssertEqual(tree.map(\.title), ["Another Book", "The Book", "A Show", "Zed"], "by title, ignoring articles")
        let show = tree[2]
        XCTAssertEqual(show.kind, .show)
        XCTAssertEqual(show.subtitle, "Host")
        XCTAssertEqual(show.itemID, "show")
        XCTAssertEqual(show.count, 3)
        XCTAssertTrue(show.snips.isEmpty, "a show holds episodes, not snips")
        XCTAssertEqual(show.folders.map(\.title), ["Episode 9", "Episode 2"], "the episode snipped most recently leads")
        XCTAssertEqual(show.folders[0].snips.map(\.id), ["e9b", "e9a"], "listening order inside an episode")
        XCTAssertEqual(tree[1].kind, .book)
        XCTAssertEqual(tree[1].snips.map(\.id), ["b1"])

        XCTAssertEqual(SnipBrowse.find(show.folders[1].id, in: tree)?.title, "Episode 2")
        XCTAssertNil(SnipBrowse.find("nowhere", in: tree))
        XCTAssertEqual(Set(tree.flatMap { [$0.id] + $0.folders.map(\.id) }).count, 6, "every folder has its own id")
    }

    func testARenamedItemStaysOneFolderAndNamesakesStayApart() {
        let renamed = SnipBrowse.tree(
            [
                snip(title: "Old Name", created: "2026-01-01T00:00:00Z", itemID: "x"),
                snip(title: "New Name", created: "2026-06-01T00:00:00Z", itemID: "x"),
            ], sort: .source)
        XCTAssertEqual(renamed.map(\.title), ["New Name"])
        XCTAssertEqual(renamed[0].count, 2)

        let namesakes = SnipBrowse.tree([snip(title: "Poems", author: "A"), snip(title: "Poems", author: "B")], sort: .source)
        XCTAssertEqual(namesakes.count, 2)
        XCTAssertEqual(SnipBrowse.tree([snip(title: nil, author: nil), snip(title: "Zebra")], sort: .source).map(\.title), ["Zebra", "Untitled"])
    }

    func testSortByAuthor() {
        let tree = SnipBrowse.tree(collection(), sort: .author)
        XCTAssertEqual(tree.map(\.title), ["Host", "Last, First", "Someone Else"])
        XCTAssertEqual(tree[1].folders.map(\.title), ["Another Book", "The Book"])
        XCTAssertEqual(tree[0].folders[0].folders.map(\.title), ["Episode 9", "Episode 2"])
        XCTAssertEqual(SnipBrowse.tree([snip(author: nil), snip(author: "Abe")], sort: .author).map(\.title), ["Abe", "Unknown author"])
    }

    func testSortByDate() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T12:00:00Z"))
        let newest = SnipBrowse.tree(collection(), sort: .newest, now: now, calendar: utcCalendar)
        XCTAssertEqual(newest.map(\.title), ["Today", "Yesterday", "Earlier this week", "October 2026", "March 2025", "Undated"])
        XCTAssertEqual(newest.flatMap(\.allSnips).map(\.id), ["e9a", "e9b", "b1", "e2", "b2", "z"])
        XCTAssertTrue(newest.allSatisfy { $0.folders.isEmpty })

        let oldest = SnipBrowse.tree(collection(), sort: .oldest, relativeDates: false, now: now, calendar: utcCalendar)
        XCTAssertEqual(oldest.map(\.title), ["2025-03 March", "2026-10 October", "2026-12 December", "Undated"])
        XCTAssertEqual(oldest[2].snips.map(\.id), ["b1", "e9b", "e9a"])
    }

    func testSortByLength() {
        let longest = SnipBrowse.tree(collection(), sort: .longest)
        XCTAssertEqual(longest.map(\.title), ["Over 2 minutes", "1 to 2 minutes", "30 to 60 seconds", "15 to 30 seconds", "Under 15 seconds", "Not cut yet"])
        XCTAssertEqual(longest.flatMap(\.allSnips).map(\.id), ["b2", "e9b", "b1", "e2", "e9a", "z"])
        let shortest = SnipBrowse.tree(collection(), sort: .shortest)
        XCTAssertEqual(shortest.flatMap(\.allSnips).map(\.id), ["e9a", "e2", "b1", "e9b", "b2", "z"], "snips not cut yet go last either way")
    }

    func testFilters() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T12:00:00Z"))
        func ids(_ change: (inout SnipFilter) -> Void) -> [String] {
            var filter = SnipFilter()
            change(&filter)
            return filter.apply(collection(), now: now, calendar: utcCalendar).map(\.id)
        }
        XCTAssertFalse(SnipFilter().isActive)
        XCTAssertEqual(ids { _ in }.count, 6)
        XCTAssertEqual(ids { $0.kind = .podcasts }, ["e9a", "e9b", "e2"])
        XCTAssertEqual(ids { $0.kind = .books }, ["b1", "b2", "z"])
        XCTAssertEqual(ids { $0.notedOnly = true }, ["e9b"])
        XCTAssertEqual(ids { $0.editedOnly = true }, ["b1"])
        XCTAssertEqual(ids { $0.period = .today }, ["e9a"])
        XCTAssertEqual(ids { $0.period = .week }, ["e9a", "e9b", "b1"])
        XCTAssertEqual(ids { $0.period = .month }, ["e9a", "e9b", "b1"])
        XCTAssertEqual(ids { $0.period = .year }, ["e9a", "e9b", "e2", "b1"], "a snip with no date is in no range")
        XCTAssertEqual(
            ids {
                $0.kind = .podcasts
                $0.period = .week
                $0.notedOnly = true
            }, ["e9b"], "filters narrow together")

        let from = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-02T23:00:00Z"))
        let to = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T01:00:00Z"))
        XCTAssertEqual(ids { $0.period = .custom(from: from, to: to) }, ["e2", "b1"], "whole days at both ends")
        XCTAssertEqual(ids { $0.period = .custom(from: to, to: from) }, ["e2", "b1"], "ends given backwards still work")

        var described = SnipFilter()
        XCTAssertEqual(described.labels(calendar: utcCalendar), [])
        described.kind = .podcasts
        described.period = .custom(from: to, to: from)
        described.notedOnly = true
        XCTAssertEqual(described.labels(calendar: utcCalendar), ["Podcasts", "2026-10-02 to 2026-12-09", "With a note"])
        described.period = .week
        XCTAssertEqual(described.periodLabel(), "Past 7 days")

        // A podcast snip kept from an older build has an episode title but no episode id.
        XCTAssertTrue(snip(episode: "Ep").isPodcast)
        XCTAssertFalse(snip().isPodcast)
    }

    func testSnipSortSettingSurvivesOldSettings() throws {
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).snipSort, .newest)
        var settings = AppSettings()
        settings.snipSort = .source
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(back.snipSort, .source)
    }

    // MARK: Arranged exports

    func testFilesKeepTheFoldersOfTheSort() {
        let tree = SnipBrowse.tree(collection(), sort: .source)
        let files = SnipExport.files(tree, exportedAt: exportedAt, timeZone: utc)
        XCTAssertEqual(
            files.map { $0.path.joined(separator: "/") },
            ["Another Book.md", "The Book.md", "A Show/Episode 9.md", "A Show/Episode 2.md", "Zed.md"])
        XCTAssertTrue(files[2].text.contains("title: \"A Show\"\nauthor: \"Host\"\nepisode: \"Episode 9\""))
        XCTAssertTrue(files[2].text.contains("# Episode 9\n\n*A Show*"))
        XCTAssertTrue(files[2].text.contains("— 0:05 · snipped 2026-12-13"), "a file about one episode does not repeat its name on each snip")
        XCTAssertTrue(files[0].text.contains("title: \"Another Book\"\nauthor: \"Last, First\""))

        let byAuthor = SnipExport.files(SnipBrowse.tree(collection(), sort: .author), clips: true, exportedAt: exportedAt, timeZone: utc)
        XCTAssertEqual(byAuthor[0].path, ["Host", "A Show", "Episode 9.md"])
        XCTAssertTrue(byAuthor[0].text.contains("![clip](../../clips/e9b.m4a)"), "clips sit at the top, whatever the depth")
        XCTAssertEqual(byAuthor.last?.path, ["Someone Else", "Zed.md"])
    }

    func testFilesByDateNameWhereEachSnipCameFrom() {
        let tree = SnipBrowse.tree(collection(), sort: .newest, relativeDates: false, calendar: utcCalendar)
        let files = SnipExport.files(tree, clips: true, exportedAt: exportedAt, timeZone: utc)
        XCTAssertEqual(files.map(\.path), [["2026-12 December.md"], ["2026-10 October.md"], ["2025-03 March.md"], ["Undated.md"]])
        let december = files[0].text
        XCTAssertTrue(december.hasPrefix("---\ntitle: \"2026-12 December\"\nsource: diple\nexported: 2026-12-14\nsnips: 3\n---\n\n# 2026-12 December\n"))
        XCTAssertTrue(december.contains("— *A Show* · Episode 9 · 0:50 · snipped 2026-12-14"))
        XCTAssertTrue(december.contains("— *The Book* · Last, First · 0:10 · snipped 2026-12-09"))
        XCTAssertTrue(december.contains("![clip](clips/b1.m4a)"))
    }

    func testFileNamesInOneFolderNeverCollide() {
        let tree = SnipBrowse.tree(
            [
                snip(title: "What?", author: "A"), snip(title: "What", author: "A"), snip(title: "clips", author: "A"),
                snip(title: "S", episode: "Ep: 1"), snip(title: "S", episode: "Ep 1"),
            ], sort: .source)
        let paths = SnipExport.files(tree, clips: true, exportedAt: exportedAt, timeZone: utc).map { $0.path.joined(separator: "/") }
        XCTAssertEqual(Set(paths.map { $0.lowercased() }).count, 5)
        XCTAssertEqual(paths.sorted(), ["S/Ep 1 (2).md", "S/Ep 1.md", "What (2).md", "What.md", "clips (2).md"], "nothing takes the clips folder's name")
    }

    func testOneDocument() {
        let tree = SnipBrowse.tree(collection(), sort: .source)
        let md = SnipExport.document(tree, details: ["Saved", "sorted by show or book"], exportedAt: exportedAt, timeZone: utc)
        XCTAssertTrue(
            md.hasPrefix(
                """
                ---
                title: "Diple snips"
                source: diple
                exported: 2026-12-14
                snips: 6
                ---

                # Diple snips

                *6 snips · Saved · sorted by show or book · exported 2026-12-14*

                ## Contents

                - Another Book (1)
                - The Book (1)
                - A Show (3)
                  - Episode 9 (2)
                  - Episode 2 (1)
                - Zed (1)

                ## Another Book

                *Last, First*

                > A quote.

                — 0:10 · snipped 2025-03-01

                ## The Book

                *Last, First*

                > A quote.

                — 0:10 · snipped 2026-12-09

                ## A Show

                *Host*

                ### Episode 9

                > A quote.

                — 0:05 · snipped 2026-12-13

                **Note:** hm

                ---

                > A quote.

                — 0:50 · snipped 2026-12-14

                ### Episode 2

                """), md)

        let flat = SnipExport.document(SnipBrowse.tree([snip()], sort: .longest), exportedAt: exportedAt, timeZone: utc)
        XCTAssertFalse(flat.contains("## Contents"), "one heading needs no table of contents")
        XCTAssertTrue(flat.contains("*1 snip · exported 2026-12-14*"))
        XCTAssertTrue(flat.contains("## 15 to 30 seconds\n\n> A quote.\n\n— *The Book* · Last, First · 0:10 · snipped 2026-11-30"))

        let byAuthor = SnipExport.document(SnipBrowse.tree([snip()], sort: .author), exportedAt: exportedAt, timeZone: utc)
        XCTAssertTrue(byAuthor.contains("## Last, First\n\n### The Book\n\n> A quote."), "the author is not repeated under their own heading")
        XCTAssertEqual(SnipExport.zipFileName(exportedAt: exportedAt, timeZone: utc), "Diple snips 2026-12-14.zip")
        XCTAssertEqual(SnipExport.documentFileName(exportedAt: exportedAt, timeZone: utc), "Diple snips 2026-12-14.md")
    }

    // MARK: ZIP

    func testChecksum() {
        XCTAssertEqual(ZipArchive.crc32(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(ZipArchive.crc32(Data()), 0)
    }

    /// Reads an archive back by its directory, written apart from the writer so the two can disagree.
    func readZip(_ data: Data) throws -> [String: Data] {
        func u16(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        let end = data.count - 22
        XCTAssertEqual(u32(end), 0x0605_4B50, "the archive ends with its end record")
        XCTAssertEqual(end, u32(end + 16) + u32(end + 12), "the directory runs up to the end record")
        var files: [String: Data] = [:]
        var at = u32(end + 16)
        for _ in 0..<u16(end + 10) {
            XCTAssertEqual(u32(at), 0x0201_4B50)
            XCTAssertEqual(u16(at + 8) & 0x0800, 0x0800, "names are marked as UTF-8")
            XCTAssertEqual(u16(at + 10), 0, "stored, not compressed")
            let (crc, size, nameLength, local) = (u32(at + 16), u32(at + 24), u16(at + 28), u32(at + 42))
            let name = try XCTUnwrap(String(data: data.subdata(in: at + 46..<at + 46 + nameLength), encoding: .utf8))
            XCTAssertEqual(u32(local), 0x0403_4B50)
            XCTAssertEqual(u32(local + 14), crc, "both headers agree")
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            let body = data.subdata(in: start..<start + size)
            XCTAssertEqual(Int(ZipArchive.crc32(body)), crc)
            files[name] = body
            at += 46 + nameLength + u16(at + 30) + u16(at + 32)
        }
        return files
    }

    func testZipHoldsTheFolderAsItIs() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("diple-zip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let folder = work.appendingPathComponent("Diple snips", isDirectory: true)
        let contents: [String: Data] = [
            "The Book.md": Data("# The Book\n".utf8),
            "A Show/Épisode 日本.md": Data("> naïve\n".utf8),
            "A Show/empty.md": Data(),
            "clips/a.m4a": Data((0..<70_000).map { UInt8($0 % 251) }),
        ]
        for (path, body) in contents {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: file)
        }
        let archive = work.appendingPathComponent("out.zip")
        try ZipArchive.write(folder: folder, to: archive, modified: exportedAt, timeZone: utc)

        let read = try readZip(Data(contentsOf: archive))
        XCTAssertEqual(read.count, 4)
        for (path, body) in contents {
            XCTAssertEqual(read["Diple snips/\(path)"], body, path)
        }
    }

    func testCSVSurvivesAwkwardText() {
        let awkward = "He said, \"wait\",\r\nthen left.\nNaïve café 日本語"
        let snips = [
            snip(
                id: "one", start: 10, end: 25.3, trackStart: 3600, text: awkward, note: "a, b", reviewed: "2026-12-01T00:00:00Z",
                edited: true),
            snip(id: "two", title: "A Show", author: "Host", episode: "Ep 1", start: nil, end: nil, text: nil, created: nil),
        ]
        let csv = SnipExport.csv(snips)
        XCTAssertEqual(csv.unicodeScalars.first, "\u{FEFF}", "the byte-order mark tells spreadsheets this is UTF-8")
        XCTAssertTrue(csv.hasSuffix("\r\n"))

        let rows = parseCSV(String(csv.unicodeScalars.dropFirst()))
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0], SnipExport.csvColumns)
        XCTAssertEqual(
            rows[1],
            [
                "one", "2026-11-30T15:04:05Z", "2026-12-01T00:00:00Z", "The Book", "Last, First", "", "1:00:10", "1:00:25", "15.3",
                awkward, "a, b", "true",
            ])
        XCTAssertEqual(rows[2], ["two", "", "", "A Show", "Host", "Ep 1", "0:20", "", "", "", "", "false"])
    }

    func testDictationSettingDefaultsOffAndSurvivesOldSettings() throws {
        XCTAssertFalse(AppSettings().dictateNote)
        let old = #"{"chime":true}"#.data(using: .utf8)!
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: old).dictateNote)
        var s = AppSettings()
        s.dictateNote = true
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)).dictateNote)
    }

    func testListenTonesAreValidWAVAndDiffer() {
        let start = ChimeWAV.listenStart()
        let end = ChimeWAV.listenEnd()
        XCTAssertEqual(String(decoding: start.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(start.count, end.count)
        XCTAssertNotEqual(start, end)
        XCTAssertNotEqual(start, ChimeWAV.make())
    }
}

final class OfflineSnipTests: XCTestCase {
    /// Each word is 0.4 s long.
    let sample: [TranscriptWord] = [
        ("Earlier", 0.0), ("stuff.", 0.5), ("The", 10.0), ("quote", 10.5), ("starts", 11.0), ("here.", 11.5), ("It", 12.2),
        ("keeps", 12.7), ("going", 13.2), ("until", 13.7), ("now.", 14.2), ("Next", 15.0), ("thought", 15.5), ("begins.", 16.0),
    ].map { TranscriptWord(w: $0.0, s: $0.1, e: $0.1 + 0.4) }

    func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("diple-snips-\(UUID().uuidString)", isDirectory: true)
    }

    func row(_ id: String, text: String = "The quote starts here.", reviewed: Bool = false, item: String = "li_1", updated: String = "t1") -> SnipSummary {
        var obj: [String: Any] = [
            "id": id, "status": "ready", "position_s": 12.0, "start_s": 10.0, "end_s": 11.9, "text": text, "updated_at": updated,
            "media": ["title": "The Book", "author": "Aurelius, Marcus"], "source": ["abs_item_id": item],
        ]
        if reviewed { obj["reviewed_at"] = "2026-12-01T00:00:00Z" }
        return try! JSONDecoder().decode(SnipSummary.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    func detail(_ id: String, updated: String = "t1") -> SnipDetail {
        let words = sample.map { ["w": $0.w, "s": $0.s, "e": $0.e] as [String: Any] }
        let obj: [String: Any] = [
            "id": id, "status": "ready", "start_s": 10.0, "end_s": 11.9, "text": "The quote starts here.", "updated_at": updated,
            "window": ["start_s": 0.0, "end_s": 20.0, "words": words], "file": ["duration_s": 100.0, "offset_s": 0.0],
        ]
        return try! JSONDecoder().decode(SnipDetail.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    func testRewriteKeepsTimesOfUnchangedWords() {
        var w = Transcript.rewrite(sample, from: 10.0, to: 11.9, text: "The best quote begins here.")
        XCTAssertEqual(w[2], TranscriptWord(w: "The", s: 10.0, e: 10.4))
        XCTAssertEqual(w[3].w, "best")
        XCTAssertTrue(w[3].s >= 10.4 && w[3].s < 10.5)
        XCTAssertEqual(w[4].s, 10.5)
        XCTAssertEqual(w[5].w, "begins")
        XCTAssertEqual(w[6].s, 11.5)
        XCTAssertEqual(w[1].w, "stuff.")
        XCTAssertEqual(w[7].w, "It")
        XCTAssertTrue(zip(w, w.dropFirst()).allSatisfy { $0.s <= $1.s })
        XCTAssertEqual(Transcript.text(w, from: 10.0, to: 11.9), "The best quote begins here.")

        w = Transcript.rewrite(sample, from: 12.2, to: 14.6, text: "It keeps going.")
        XCTAssertEqual(Transcript.text(w, from: 12.2, to: 14.6), "It keeps going.")
        XCTAssertEqual(w.count, sample.count - 2)

        w = Transcript.rewrite(sample, from: 10.0, to: 11.9, text: "   ")
        XCTAssertEqual(w.count, sample.count - 4)

        w = Transcript.rewrite(sample, from: 3.0, to: 7.0, text: "music plays")
        XCTAssertEqual(Transcript.text(w, from: 3.0, to: 7.0), "music plays")
        XCTAssertTrue(zip(w, w.dropFirst()).allSatisfy { $0.s <= $1.s })
    }

    func testEditCorrectsTheTranscriptAndLaterMovesReadIt() {
        let base = detail("a")
        let when = Date(timeIntervalSince1970: 1_797_170_400)
        // Typed text corrects the transcript; a later move of the range reads the corrected words.
        let typed = SnipUpdate(text: "The  best quote\nstarts here.").applied(to: base, at: when)
        let out = SnipUpdate(startS: 10.0, endS: 14.6, reviewed: true, note: "  ").applied(to: typed, at: when)
        XCTAssertEqual(out.text, "The best quote starts here. It keeps going until now.")
        XCTAssertEqual(out.textEdited, true)
        XCTAssertEqual(out.endS, 14.6)
        XCTAssertEqual(out.reviewedAt, "2026-12-13T14:00:00Z")
        XCTAssertEqual(out.updatedAt, "2026-12-13T14:00:00Z")
        XCTAssertNil(out.note, "a blank note is no note")
        // Typing the transcript back unchanged is not an edit.
        XCTAssertNil(SnipUpdate(text: "The quote starts here.").applied(to: base).textEdited)

        XCTAssertNil(SnipUpdate(startS: 10, endS: 14.6).problem(for: base))
        XCTAssertNotNil(SnipUpdate(startS: 5, endS: 5.1).problem(for: base), "too short")
        XCTAssertNotNil(SnipUpdate(endS: 101).problem(for: base), "past the end of the audio")
        XCTAssertNil(SnipUpdate(note: "x").problem(for: SnipDetail(row: pressed("p"))), "a note needs no transcript")
        XCTAssertNotNil(SnipUpdate(endS: 30).problem(for: SnipDetail(row: pressed("p"))))
    }

    func pressed(_ id: String, at position: Double = 200, item: String = "li_1") -> SnipSummary {
        var request = SnipRequest(itemID: item, episodeID: nil, position: position, pressedAt: Date(timeIntervalSince1970: 1_797_170_400))
        request.id = id
        return SnipSummary(pressed: request, media: SnipSummary.Media(title: "The Book", author: "Aurelius, Marcus", episodeTitle: nil))
    }

    func audioFile(_ bytes: [UInt8] = [1, 2, 3]) -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("diple-audio-\(UUID().uuidString).m4a")
        try! Data(bytes).write(to: file)
        return file
    }

    func testSnipLivesOnThePhoneFromPressToReview() async throws {
        let dir = tempDir()
        let store = SnipStore(directory: dir)
        try await store.add(pressed("a"))
        try await store.add(pressed("a"))
        try await store.add(pressed("b", item: "li_2"))
        var rows = await store.summaries()
        XCTAssertEqual(rows.map(\.id), ["b", "a"], "newest first, and a press is kept once")
        XCTAssertEqual(rows[1].status, "pending")
        let waiting = await store.unfinished.map(\.id)
        XCTAssertEqual(waiting, ["a", "b"], "oldest first")
        let bare = await store.detail(id: "a")
        XCTAssertNil(bare?.window)
        XCTAssertEqual(bare?.isBusy, true)

        // A note spoken while the snip is being transcribed survives the transcript arriving.
        try await store.update(id: "a", SnipUpdate(note: "remember"))
        try await store.setStatus("processing", id: "a")

        let plan = try XCTUnwrap(SnipWindowPlan(position: 200, tracks: [ABSTrack(index: 1, startOffset: 0, duration: 600, contentUrl: "/f", mimeType: nil, ext: "mp3")], capture: nil))
        let heard = [("Before.", 60.0), ("The", 70.0), ("road", 70.5), ("was", 71.0), ("empty.", 71.5), ("After", 80.0)]
            .map { TranscriptWord(w: $0.0, s: $0.1, e: $0.1 + 0.4) }
        let rowFound = await store.row(id: "a")
        let row = try XCTUnwrap(rowFound)
        let made = SnipCut.finish(row, plan: plan, heard: heard, duration: 600)
        let kept = try await store.keepAudio(at: audioFile(), for: made)
        XCTAssertNotNil(kept)
        let stored = try await store.save(made, trackStartS: 0)
        XCTAssertTrue(stored)

        // Everything is still there after a restart.
        let again = SnipStore(directory: dir)
        let readyFound = await again.detail(id: "a")
        let ready = try XCTUnwrap(readyFound)
        XCTAssertTrue(ready.isReady)
        XCTAssertEqual(ready.text, "Before. The road was empty.")
        XCTAssertEqual(ready.note, "remember")
        XCTAssertEqual(ready.window?.startS, 125)
        XCTAssertEqual(ready.file, SnipDetail.File(durationS: 600, offsetS: 200))
        let audio = await again.audio(for: ready)
        XCTAssertNotNil(audio)
        rows = await again.summaries(query: " EMPTY ")
        XCTAssertEqual(rows.map(\.id), ["a"])
        XCTAssertEqual(rows[0].file?.trackStartS, 0)
        let book = await again.summaries(itemID: "li_2").map(\.id)
        XCTAssertEqual(book, ["b"])
        let left = await again.unfinished.map(\.id)
        XCTAssertEqual(left, ["b"])

        // Review: trim to the last sentence, correct it, approve.
        let trimmed = try await again.update(id: "a", SnipUpdate(startS: 194.8, endS: 197.25))
        XCTAssertEqual(trimmed.text, "The road was empty.")
        let approved = try await again.update(id: "a", SnipUpdate(text: "The road was quite empty.", reviewed: true))
        XCTAssertEqual(approved.textEdited, true)
        let saved = await again.summaries(reviewed: true)
        XCTAssertEqual(saved.map(\.text), ["The road was quite empty."])
        let open = await again.summaries(reviewed: false).map(\.id)
        XCTAssertEqual(open, ["b"])
        do {
            try await again.update(id: "a", SnipUpdate(startS: 196, endS: 196.1))
            XCTFail("a snip that short must be refused")
        } catch let error as SnipStore.Failure {
            XCTAssertTrue(error.message.contains("half a second"))
        }

        // Transcribing more replaces the window and its audio, and keeps the edges.
        let wider = try SnipCut.widen(try XCTUnwrap(approved.window), before: 60, after: 0, duration: 600)
        XCTAssertEqual(wider.startS, 65)
        XCTAssertEqual(wider.endS, 215)
        let widened = SnipCut.widened(approved, startS: wider.startS, endS: wider.endS, heard: [TranscriptWord(w: "Fresh.", s: 130.5, e: 131)])
        try await again.keepAudio(at: audioFile([9]), for: widened)
        let old = await again.audio(for: approved)
        XCTAssertNotNil(old, "the old window's audio stays until the snip is saved with the new one")
        try await again.save(widened)
        let nowFound = await again.detail(id: "a")
        let now = try XCTUnwrap(nowFound)
        XCTAssertEqual(now.text, "Fresh.")
        XCTAssertNil(now.textEdited)
        XCTAssertEqual(now.startS, 194.8)
        let stale = await again.audio(for: approved)
        XCTAssertNil(stale, "audio of the old window is gone")
        let fresh = await again.audio(for: now)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(fresh)), Data([9]))
        XCTAssertThrowsError(try SnipCut.widen(try XCTUnwrap(now.window), before: 0, after: 60, duration: 215.2))
        XCTAssertThrowsError(try SnipCut.widen(SnipDetail.Window(startS: 0, endS: 1190, words: []), before: 0, after: 60, duration: 0))

        // A failure is kept with its reason; discarding takes the files along.
        try await again.setStatus("failed", error: "no speech model", id: "b")
        let failed = await again.detail(id: "b")
        XCTAssertEqual(failed?.error, "no speech model")
        XCTAssertEqual(failed?.isFailed, true)
        try await again.forget(id: "a")
        let gone = await again.detail(id: "a")
        XCTAssertNil(gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(fresh).path))
        // A snip discarded while it was being transcribed stays discarded.
        let late = try await again.save(made)
        XCTAssertFalse(late)
        let refused = try await again.keepAudio(at: audioFile(), for: made)
        XCTAssertNil(refused)
    }

    func testCutPadsTheQuoteAndFallsBackWithoutSpeech() {
        let cut = SnipCut.edges(words: sample, press: 14.0, capture: 3.5, duration: 16.2)
        XCTAssertEqual(cut.startS, 9.8)
        XCTAssertEqual(cut.endS, 14.95)
        XCTAssertEqual(cut.text, "The quote starts here. It keeps going until now.")
        XCTAssertEqual(SnipCut.edges(words: sample, press: 14.0, capture: 3.5, duration: 14.7).endS, 14.7, "never past the end of the audio")
        XCTAssertEqual(SnipCut.edges(words: [], press: 100, capture: 45, duration: 0), Transcript.Quote(startS: 55, endS: 100, text: ""))
        XCTAssertEqual(SnipCut.edges(words: [], press: 10, capture: 45, duration: 600).startS, 0)

        let stutter = [("next", 51.96, 52.08), ("address.", 52.08, 52.42), ("address.", 52.42, 52.52), ("No.", 53.0, 53.4), ("No.", 53.5, 53.9)]
            .map { TranscriptWord(w: $0.0, s: $0.1, e: $0.2) }
        XCTAssertEqual(SnipCut.dropStutters(stutter).map(\.w), ["next", "address.", "No.", "No."])

        var snip = detail("a")
        let range = SnipCut.clipRange(snip)
        XCTAssertEqual(range?.start, 10)
        XCTAssertEqual(range?.end ?? 0, 11.9, accuracy: 0.001)
        snip.endS = 40
        XCTAssertEqual(SnipCut.clipRange(snip)?.end, 20, "clamped to the audio that was kept")
        snip.window = nil
        XCTAssertNil(SnipCut.clipRange(snip))
    }

    func testDataFromAnOlderBuildIsCarriedOver() async throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func put(_ object: Any, _ name: String) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: dir.appendingPathComponent(name))
        }
        func json(_ value: some Encodable) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
        // The copy an older build kept of its server's snips, with edits it had not sent yet.
        try put(["server": "http://one", "savedAt": 0, "snips": [try json(row("a")), try json(row("b")), try json(row("c"))]], "list.json")
        try put(try json(detail("a")), "detail-a.json")
        try put(
            [
                ["id": "1", "snipID": "a", "update": ["text": "The best quote starts here."], "madeAt": "2026-12-01T10:00:00Z", "attempts": 0],
                ["id": "2", "snipID": "a", "update": ["reviewed": true, "note": "keep"], "madeAt": "2026-12-01T10:05:00Z", "attempts": 0],
                ["id": "3", "snipID": "b", "madeAt": "2026-12-01T10:06:00Z", "attempts": 0],
                ["id": "4", "snipID": "c", "update": ["reviewed": true], "madeAt": "2026-12-01T10:07:00Z", "attempts": 0],
            ], "edits.json")
        // A press that build was still waiting to upload.
        let queue = dir.appendingPathComponent("snip-queue.json")
        var request = SnipRequest(itemID: "li_9", episodeID: "ep_1", position: 42, capture: 30, note: "spoken")
        request.id = "q"
        try JSONSerialization.data(withJSONObject: [["request": try json(request), "title": "An Episode", "attempts": 3, "awaitingNote": false]])
            .write(to: queue)

        let store = SnipStore(directory: dir, legacyQueue: queue)
        let rows = await store.summaries()
        XCTAssertEqual(rows.map(\.id), ["q", "a", "c"], "the discarded snip is gone, the waiting press is in")
        let aFound = await store.detail(id: "a")
        let a = try XCTUnwrap(aFound)
        XCTAssertEqual(a.text, "The best quote starts here.")
        XCTAssertEqual(a.textEdited, true)
        XCTAssertEqual(a.note, "keep")
        XCTAssertEqual(a.reviewedAt, "2026-12-01T10:05:00Z")
        XCTAssertNotNil(a.window)
        let cFound = await store.detail(id: "c")
        let c = try XCTUnwrap(cFound)
        XCTAssertNotNil(c.reviewedAt)
        XCTAssertNil(c.window, "its transcript was never copied to the phone")
        let q = try XCTUnwrap(rows.first)
        XCTAssertEqual(q.status, "pending")
        XCTAssertEqual(q.source, SnipRequest.Source(absItemID: "li_9", absEpisodeID: "ep_1"))
        XCTAssertEqual(q.captureS, 30)
        XCTAssertEqual(q.note, "spoken")
        XCTAssertEqual(q.media?.title, "An Episode")

        // Carried over once: the old files are gone and a restart changes nothing.
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("edits.json").path))
        let again = SnipStore(directory: dir, legacyQueue: queue)
        let same = await again.summaries()
        XCTAssertEqual(same, rows)
    }

    func testCachedModelsRoundTrip() throws {
        let d = detail("a")
        XCTAssertEqual(try JSONDecoder().decode(SnipDetail.self, from: JSONEncoder().encode(d)), d)
        let r = row("a", reviewed: true)
        XCTAssertEqual(try JSONDecoder().decode(SnipSummary.self, from: JSONEncoder().encode(r)), r)
        XCTAssertEqual(r.source?.absItemID, "li_1")
        XCTAssertTrue(APIError.transport("x").isUnreachable)
        XCTAssertTrue(APIError.http(status: 503, message: "").isUnreachable)
        XCTAssertFalse(APIError.http(status: 401, message: "").isUnreachable)
    }
}

final class PhoneTranscriptTests: XCTestCase {
    func words(_ spec: [(String, Double)]) -> [TranscriptWord] {
        spec.map { TranscriptWord(w: $0.0, s: $0.1, e: $0.1 + 0.4) }
    }

    var sample: [TranscriptWord] {
        words([
            ("It", 0.0), ("was", 0.5), ("late.", 1.0),
            ("The", 10.0), ("road", 10.5), ("was", 11.0), ("empty.", 11.5),
            ("She", 20.0), ("kept", 20.5), ("driving", 21.0), ("north.", 21.5),
            ("Nobody", 30.0), ("followed.", 30.5),
        ])
    }

    func testPressMidSentenceFinishesTheSentence() {
        let quote = Transcript.select(sample, press: 21.2, capture: 10)
        XCTAssertEqual(quote?.text, "The road was empty. She kept driving north.")
        XCTAssertEqual(quote?.startS, 10.0)
        XCTAssertEqual(quote?.endS ?? 0, 21.9, accuracy: 0.001)
    }

    func testPressInAGapEndsAtThePreviousSentence() {
        let quote = Transcript.select(sample, press: 25, capture: 14)
        XCTAssertEqual(quote?.text, "The road was empty. She kept driving north.")
        XCTAssertEqual(quote?.endS ?? 0, 21.9, accuracy: 0.001)
    }

    func testUnfinishedSentenceAtTheEdgeIsDropped() {
        let cut = words([("It", 0.0), ("was", 0.5), ("late.", 1.0), ("The", 2.0), ("road", 2.5)])
        XCTAssertEqual(Transcript.select(cut, press: 2.7, capture: 10)?.text, "It was late.")
    }

    func testNoSpeechBeforeThePressIsNoQuote() {
        XCTAssertNil(Transcript.select(sample, press: -5, capture: 2))
        XCTAssertNil(Transcript.select([], press: 10, capture: 5))
    }

    func track(_ index: Int, start: Double, duration: Double) -> ABSTrack {
        ABSTrack(index: index, startOffset: start, duration: duration, contentUrl: "/f/\(index)", mimeType: nil, ext: "mp3")
    }

    func testWindowPlanDefaults() {
        let tracks = [track(1, start: 0, duration: 600), track(2, start: 600, duration: 300)]
        let plan = SnipWindowPlan(position: 800, tracks: tracks, capture: nil)
        XCTAssertEqual(plan?.trackIndex, 1)
        XCTAssertEqual(plan?.offsetS, 200)
        XCTAssertEqual(plan?.captureS, 45)
        XCTAssertEqual(plan?.startS, 125)
        XCTAssertEqual(plan?.endS, 215)

        // Clamped to the file at both ends.
        let early = SnipWindowPlan(position: 610, tracks: tracks, capture: 20)
        XCTAssertEqual(early?.startS, 0)
        XCTAssertEqual(early?.endS, 25)
        let late = SnipWindowPlan(position: 895, tracks: tracks, capture: 20)
        XCTAssertEqual(late?.endS, 300)
        XCTAssertNil(SnipWindowPlan(position: 5, tracks: [], capture: nil))
    }

    func testWindowPutsWordsOnTheFileTimeline() throws {
        let plan = try XCTUnwrap(SnipWindowPlan(position: 200, tracks: [track(1, start: 0, duration: 600)], capture: nil))
        let window = plan.window(
            words: [TranscriptWord(w: " there.", s: 1.0, e: 1.5), TranscriptWord(w: "Hello", s: 0.25, e: 0.75), TranscriptWord(w: " ", s: 2, e: 2)],
            language: "en")
        XCTAssertEqual(window.startS, 125)
        XCTAssertEqual(window.endS, 215)
        XCTAssertEqual(window.words, [TranscriptWord(w: "Hello", s: 125.25, e: 125.75), TranscriptWord(w: "there.", s: 126, e: 126.5)])

        XCTAssertEqual(window.language, "en")
    }

    func testAssemblerJoinsFragmentsAndSplitsPhrases() {
        var a = TranscriptAssembler()
        a.add("Hello", start: 0, end: 0.4)
        a.add(",", start: 0.4, end: 0.4)
        a.add(" big wide", start: 0.5, end: 1.5)
        a.add(" wor", start: 1.6, end: 1.8)
        a.add("ld", start: 1.8, end: 2.0)
        a.add(".", start: nil, end: nil)
        a.breakWord()
        a.add("Next", start: 3, end: 3.5)
        XCTAssertEqual(a.words.map(\.w), ["Hello,", "big", "wide", "world.", "Next"])
        XCTAssertEqual(a.words[1].s, 0.5)
        XCTAssertEqual(a.words[1].e, 1.0)
        XCTAssertEqual(a.words[2].e, 1.5)
        XCTAssertEqual(a.words[3].s, 1.6)
        XCTAssertEqual(a.words[3].e, 2.0)
    }

    func testAssemblerTreatsSeparateWordsAsSeparate() {
        var a = TranscriptAssembler()
        a.add("One ", start: 0, end: 0.4)
        a.add("two", start: 0.5, end: 0.9)
        a.add(" ", start: nil, end: nil)
        a.add("three", start: 1, end: 1.4)
        XCTAssertEqual(a.words.map(\.w), ["One", "two", "three"])
    }

    func testOpenAIEndpointFromATypedAddress() {
        XCTAssertEqual(OpenAITranscriber.endpoint("10.0.0.5:8000")?.absoluteString, "http://10.0.0.5:8000/v1/audio/transcriptions")
        XCTAssertEqual(OpenAITranscriber.endpoint(" https://api.openai.com/v1/ ")?.absoluteString, "https://api.openai.com/v1/audio/transcriptions")
        XCTAssertEqual(
            OpenAITranscriber.endpoint("http://box:9000/v1/audio/transcriptions")?.absoluteString, "http://box:9000/v1/audio/transcriptions")
        XCTAssertNil(OpenAITranscriber.endpoint("  "))
        XCTAssertNil(OpenAITranscriber(address: "", key: "k", model: "m"))
        XCTAssertEqual(OpenAITranscriber(address: "box:9000", key: "k", model: "  ")?.model, "whisper-1")
    }

    func testOpenAIResponseParsing() throws {
        let body = #"""
            {"task":"transcribe","language":"en","text":"Hello there.",
             "words":[{"word":" Hello","start":0.0,"end":0.4},{"word":"there.","start":0.5,"end":0.9},{"word":"lost","start":null,"end":1.0}]}
            """#
        let words = try OpenAITranscriber.parse(Data(body.utf8), model: "m")
        XCTAssertEqual(words, [TranscriptWord(w: "Hello", s: 0, e: 0.4), TranscriptWord(w: "there.", s: 0.5, e: 0.9)])

        XCTAssertEqual(try OpenAITranscriber.parse(Data(#"{"text":"","words":[]}"#.utf8), model: "m"), [])
        XCTAssertThrowsError(try OpenAITranscriber.parse(Data(#"{"text":"Hello there."}"#.utf8), model: "m"))
        XCTAssertThrowsError(try OpenAITranscriber.parse(Data("not json".utf8), model: "m"))
    }

    func testPunctuationIsRestoredFromText() throws {
        // whisper-1 style: punctuated text, bare words.
        let body = #"""
            {"text":"Well, hello there. It's a well-known fact, isn't it? Yes.",
             "words":[{"word":"Well","start":0.0,"end":0.2},{"word":"hello","start":0.3,"end":0.5},
             {"word":"there","start":0.6,"end":0.8},{"word":"It's","start":1.0,"end":1.2},
             {"word":"a","start":1.3,"end":1.4},{"word":"well","start":1.5,"end":1.6},
             {"word":"known","start":1.7,"end":1.9},{"word":"fact","start":2.0,"end":2.2},
             {"word":"isn't","start":2.3,"end":2.5},{"word":"it","start":2.6,"end":2.7},
             {"word":"Yes","start":3.0,"end":3.2}]}
            """#
        let words = try OpenAITranscriber.parse(Data(body.utf8), model: "whisper-1")
        XCTAssertEqual(words.map(\.w), ["Well,", "hello", "there.", "It's", "a", "well", "known", "fact,", "isn't", "it?", "Yes."])
        XCTAssertEqual(words[2].e, 0.8)
    }

    func testMultipartBodyCarriesFieldsAndFile() {
        let body = OpenAITranscriber.multipart(
            fields: [("model", "whisper-1")], file: Data("AUDIO".utf8), fileName: "window.m4a", mime: "audio/mp4", boundary: "B")
        let expected =
            "--B\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"window.m4a\"\r\nContent-Type: audio/mp4\r\n\r\nAUDIO\r\n--B--\r\n"
        XCTAssertEqual(String(data: body, encoding: .utf8), expected)
    }

    func testTranscriptionSettingDefaultsAndSurvivesOldSettings() throws {
        XCTAssertEqual(AppSettings().transcription, .localHigh)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"absAddress":"a"}"#.utf8))
        XCTAssertEqual(old.transcription, .localHigh)
        // Nobody who never typed an address is left without one: audio goes to OpenRouter.
        XCTAssertEqual(AppSettings().openAIAddress, "https://openrouter.ai/api/v1")
        XCTAssertEqual(old.openAIAddress, "https://openrouter.ai/api/v1")
        XCTAssertEqual(old.openAIModel, "openai/whisper-large-v3-turbo")
        XCTAssertEqual(OpenAITranscriber.endpoint(old.openAIAddress)?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        let untouched = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"openAIAddress":"","openAIModel":"whisper-1"}"#.utf8))
        XCTAssertEqual(untouched.openAIAddress, "https://openrouter.ai/api/v1")
        XCTAssertEqual(untouched.openAIModel, "openai/whisper-large-v3-turbo")
        let own = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"openAIAddress":"box:9000","openAIModel":"whisper-1"}"#.utf8))
        XCTAssertEqual(own.openAIAddress, "box:9000")
        XCTAssertEqual(own.openAIModel, "whisper-1")
        // A build that could leave transcription to a Diple server saved that choice; it is gone.
        let server = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"transcription":"server","dipleAddress":"10.0.0.5:8787"}"#.utf8))
        XCTAssertEqual(server.transcription, .localHigh)
        var s = AppSettings()
        s.transcription = .openAI
        s.openAIAddress = "10.0.0.5:8000"
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)), s)
        XCTAssertEqual(SnipTranscription.allCases.map(\.label), [
            "On this iPhone (high quality)", "On this iPhone (low quality)", "OpenAI-compatible server",
        ])
    }
}
