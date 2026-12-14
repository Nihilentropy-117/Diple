import Foundation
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
    func testSnipRequestMatchesTheContract() throws {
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

final class SnipQueueTests: XCTestCase {
    func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("diple-queue-\(UUID().uuidString).json")
    }

    func snip(_ pos: Double) -> PendingSnip {
        PendingSnip(request: SnipRequest(itemID: "li_1", episodeID: nil, position: pos), title: "Book")
    }

    func testQueueSurvivesRestartAndFlushesInOrder() async {
        let file = tempFile()
        let q = SnipQueue(file: file)
        await q.add(snip(10))
        await q.add(snip(20))

        let reopened = SnipQueue(file: file)
        let restored = await reopened.pending
        XCTAssertEqual(restored.map(\.request.positionS), [10, 20])

        let sent = Recorder()
        let delivered = await reopened.flush { req in await sent.add(req.positionS) }
        XCTAssertEqual(delivered, 2)
        let order = await sent.values
        XCTAssertEqual(order, [10, 20])
        let left = await SnipQueue(file: file).pending
        XCTAssertTrue(left.isEmpty)
    }

    func testOfflineKeepsEverythingAndRecordsTheError() async {
        let q = SnipQueue(file: tempFile())
        await q.add(snip(10))
        await q.add(snip(20))
        let delivered = await q.flush { _ in throw APIError.transport("offline") }
        XCTAssertEqual(delivered, 0)
        let pending = await q.pending
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(pending[0].attempts, 1)
        XCTAssertEqual(pending[1].attempts, 0, "the run stops at the first failure")
        XCTAssertNotNil(pending[0].lastError)
    }

    func testRejectedRequestIsDroppedButOthersStillGo() async {
        let q = SnipQueue(file: tempFile())
        await q.add(snip(10))
        await q.add(snip(20))
        let delivered = await q.flush { req in
            if req.positionS == 10 { throw APIError.http(status: 400, message: "bad") }
        }
        XCTAssertEqual(delivered, 1)
        let pending = await q.pending
        XCTAssertTrue(pending.isEmpty)
    }

    func testBadTokenIsRetryable() async {
        let q = SnipQueue(file: tempFile())
        await q.add(snip(10))
        _ = await q.flush { _ in throw APIError.http(status: 401, message: "") }
        let pending = await q.pending
        XCTAssertEqual(pending.count, 1, "a wrong token is fixable in settings, so the snip must wait")
    }
}

actor Recorder {
    var values: [Double] = []
    func add(_ v: Double) { values.append(v) }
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
