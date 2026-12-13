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
