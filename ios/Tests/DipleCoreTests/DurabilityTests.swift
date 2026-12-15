import XCTest

@testable import DipleCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What happens to the snips when a disk write fails, a file is damaged, or the app dies mid-save.
final class SnipDurabilityTests: XCTestCase {
    let files = FileManager.default

    func tempDir() -> URL {
        files.temporaryDirectory.appendingPathComponent("diple-durable-\(UUID().uuidString)", isDirectory: true)
    }

    func pressed(_ id: String, at date: TimeInterval = 1_797_170_400) -> SnipSummary {
        var request = SnipRequest(itemID: "li_1", episodeID: nil, position: 200, pressedAt: Date(timeIntervalSince1970: date))
        request.id = id
        return SnipSummary(pressed: request, media: SnipSummary.Media(title: "The Book", author: "Aurelius, Marcus", episodeTitle: nil))
    }

    /// A transcribed snip for `row`.
    func ready(_ row: SnipSummary, text: String = "The road was empty.") -> SnipDetail {
        var snip = SnipDetail(row: row)
        snip.status = "ready"
        snip.text = text
        snip.startS = 70
        snip.endS = 72
        snip.window = SnipDetail.Window(startS: 60, endS: 90, words: [TranscriptWord(w: text, s: 70, e: 72)])
        snip.updatedAt = "2026-12-13T14:00:00Z"
        return snip
    }

    func audio(_ bytes: [UInt8]) -> URL {
        let file = files.temporaryDirectory.appendingPathComponent("diple-audio-\(UUID().uuidString).m4a")
        try! Data(bytes).write(to: file)
        return file
    }

    /// A store holding one transcribed snip, "a", with audio, and one just pressed, "b".
    func filled(_ dir: URL) async throws -> SnipStore {
        let store = SnipStore(directory: dir)
        try await store.add(pressed("a"))
        try await store.add(pressed("b", at: 1_797_170_500))
        let snip = ready(pressed("a"))
        try await store.keepAudio(at: audio([1]), for: snip)
        try await store.save(snip, trackStartS: 0)
        return store
    }

    /// Put a folder where the list goes, so the list can no longer be written.
    func blockList(_ dir: URL) throws {
        let list = dir.appendingPathComponent("list.json")
        try files.removeItem(at: list)
        try files.createDirectory(at: list.appendingPathComponent("in the way"), withIntermediateDirectories: true)
    }

    func testAWriteThatFailsIsThrownAndNothingChanges() async throws {
        let dir = tempDir()
        let store = try await filled(dir)
        let detailFile = dir.appendingPathComponent("detail-a.json")
        let before = try Data(contentsOf: detailFile)
        try blockList(dir)

        func refused(_ what: String, _ work: () async throws -> Void) async {
            do {
                try await work()
                XCTFail("\(what) should have been refused")
            } catch let error as SnipStore.Failure {
                XCTAssertTrue(error.message.contains("could not be saved"), error.message)
            } catch {
                XCTFail("\(what): \(error)")
            }
        }
        await refused("a new snip") { try await store.add(self.pressed("c")) }
        await refused("a status") { try await store.setStatus("failed", error: "x", id: "b") }
        await refused("an edit") { try await store.update(id: "a", SnipUpdate(reviewed: true, note: "lost?")) }
        await refused("a save") { try await store.save(self.ready(self.pressed("a"), text: "Other words.")) }
        await refused("a discard") { try await store.forget(id: "a") }

        let rows = await store.summaries()
        XCTAssertEqual(rows.map(\.id), ["b", "a"], "what is shown is what is on disk")
        XCTAssertEqual(rows[0].status, "pending")
        let a = await store.detail(id: "a")
        XCTAssertNil(a?.note)
        XCTAssertNil(a?.reviewedAt)
        XCTAssertEqual(a?.text, "The road was empty.")
        XCTAssertEqual(try Data(contentsOf: detailFile), before, "the transcript was put back as it was")
        XCTAssertFalse(files.fileExists(atPath: dir.appendingPathComponent("saving.json").path))
        let kept = await store.audio(for: try XCTUnwrap(a))
        XCTAssertNotNil(kept, "a discard that could not be saved deletes nothing")
    }

    func testAnUnreadableListIsSetAsideAndRebuilt() async throws {
        let dir = tempDir()
        _ = try await filled(dir)
        // Opening a healthy store keeps a copy of its list.
        let second = SnipStore(directory: dir)
        XCTAssertEqual(second.startupProblems, [])
        XCTAssertTrue(files.fileExists(atPath: dir.appendingPathComponent("list.backup.json").path))
        // An edit after that copy was made.
        try await second.update(id: "a", SnipUpdate(reviewed: true, note: "after the copy"), at: Date(timeIntervalSince1970: 1_797_300_000))

        let list = dir.appendingPathComponent("list.json")
        try Data("{ not json".utf8).write(to: list)
        let third = SnipStore(directory: dir)
        XCTAssertEqual(third.startupProblems.count, 1)
        XCTAssertTrue(third.startupProblems[0].contains("could not be read"), third.startupProblems[0])
        let rows = await third.summaries()
        XCTAssertEqual(rows.map(\.id), ["b", "a"], "both snips are back, newest first")
        XCTAssertEqual(rows[1].note, "after the copy", "the snip's own file was newer than the copy of the list")
        XCTAssertNotNil(rows[1].reviewedAt)
        XCTAssertEqual(rows[1].source?.absItemID, "li_1")
        let aside = try files.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("list-damaged-") }
        XCTAssertEqual(aside.count, 1, "the unreadable list is kept, not written over")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(aside[0]), encoding: .utf8), "{ not json")
        // The rebuilt list is on disk: the next launch is an ordinary one.
        XCTAssertEqual(SnipStore(directory: dir).startupProblems, [])
    }

    func testAMissingListIsRebuiltWholeFromTheSnipsOwnFiles() async throws {
        let dir = tempDir()
        let before = await (try await filled(dir)).summaries()
        try files.removeItem(at: dir.appendingPathComponent("list.json"))
        let store = SnipStore(directory: dir)
        XCTAssertEqual(store.startupProblems.count, 1)
        let rows = await store.summaries()
        XCTAssertEqual(rows, before, "every snip is back exactly as it was, the one still waiting to be transcribed included")
        XCTAssertEqual(rows.map(\.id), ["b", "a"])
        XCTAssertEqual(rows[0].status, "pending")
        XCTAssertEqual(rows[1].source?.absItemID, "li_1", "it still knows its book, so its transcript can be widened")
        XCTAssertEqual(rows[1].createdAt, "2026-12-13T14:00:00Z", "and when it was pressed")
        XCTAssertEqual(rows[1].file?.trackStartS, 0)
        let waiting = await store.unfinished.map(\.id)
        XCTAssertEqual(waiting, ["b"], "the waiting snip is transcribed like any other")
        let a = await store.detail(id: "a")
        let audio = await store.audio(for: try XCTUnwrap(a))
        XCTAssertNotNil(audio, "its audio is still found")

        // A folder with nothing in it is a first launch, not a loss.
        XCTAssertEqual(SnipStore(directory: tempDir()).startupProblems, [])
    }

    func testAPressKeepsItsOwnFileFromTheStart() async throws {
        let dir = tempDir()
        let store = SnipStore(directory: dir)
        try await store.add(pressed("p"))
        XCTAssertTrue(files.fileExists(atPath: dir.appendingPathComponent("detail-p.json").path))
        // A failure is recorded in that file too, so it survives the list.
        try await store.setStatus("failed", error: "no network", id: "p")
        try files.removeItem(at: dir.appendingPathComponent("list.json"))
        let rows = await SnipStore(directory: dir).summaries()
        XCTAssertEqual(rows.map(\.id), ["p"])
        XCTAssertEqual(rows[0].error, "no network")
        XCTAssertEqual(rows[0].positionS, 200)
        XCTAssertEqual(rows[0].source, SnipRequest.Source(absItemID: "li_1", absEpisodeID: nil))

        // The app died after the press reached its own file but before it reached the list.
        let crashed = tempDir()
        try files.createDirectory(at: crashed, withIntermediateDirectories: true)
        try files.copyItem(at: dir.appendingPathComponent("detail-p.json"), to: crashed.appendingPathComponent("detail-p.json"))
        try JSONEncoder().encode(["snips": [SnipSummary]()]).write(to: crashed.appendingPathComponent("list.json"))
        try Data(#"{"id":"p"}"#.utf8).write(to: crashed.appendingPathComponent("saving.json"))
        let recovered = await SnipStore(directory: crashed).summaries()
        XCTAssertEqual(recovered.map(\.id), ["p"], "the press is not lost")
    }

    func testSnipsFromAnEarlierBuildAreGivenTheirOwnFilesOnce() async throws {
        let dir = tempDir()
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        // As an earlier build left them: a transcribed snip whose file says nothing of where it
        // came from, and a pressed one with no file at all.
        var old = ready(pressed("a"))
        old.origin = nil
        try JSONEncoder().encode(old).write(to: dir.appendingPathComponent("detail-a.json"))
        var row = pressed("a")
        row.status = "ready"
        row.text = old.text
        try JSONEncoder().encode(["snips": [pressed("b", at: 1_797_170_500), row]]).write(to: dir.appendingPathComponent("list.json"))

        let store = SnipStore(directory: dir)
        let before = await store.summaries()
        let written = try await store.completeSnipFiles()
        XCTAssertEqual(written, 2)
        let again = try await store.completeSnipFiles()
        XCTAssertEqual(again, 0, "done once")
        let kept = await store.detail(id: "a")
        XCTAssertNotNil(kept?.window, "the transcript is untouched")

        try files.removeItem(at: dir.appendingPathComponent("list.json"))
        try? files.removeItem(at: dir.appendingPathComponent("list.backup.json"))
        let rows = await SnipStore(directory: dir).summaries()
        XCTAssertEqual(rows.map(\.id), before.map(\.id))
        XCTAssertEqual(rows.map(\.source), before.map(\.source))
        XCTAssertEqual(rows.map(\.createdAt), before.map(\.createdAt))
    }

    func testSeveralSnipsAreDiscardedTogetherOrNotAtAll() async throws {
        let dir = tempDir()
        let store = try await filled(dir)
        try await store.add(pressed("c", at: 1_797_170_600))
        try await store.forget(ids: ["a", "c", "never there"])
        let left = await store.summaries().map(\.id)
        XCTAssertEqual(left, ["b"])
        XCTAssertFalse(files.fileExists(atPath: dir.appendingPathComponent("detail-a.json").path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("window-") }, [], "their audio went too")

        try await store.add(pressed("d", at: 1_797_170_700))
        try blockList(dir)
        do {
            try await store.forget(ids: ["b", "d"])
            XCTFail("the list could not be saved")
        } catch {}
        let still = await store.summaries().map(\.id)
        XCTAssertEqual(still, ["d", "b"], "none were discarded")
        XCTAssertTrue(files.fileExists(atPath: dir.appendingPathComponent("detail-d.json").path))
    }

    func testADiscardedSnipDoesNotComeBackWithARebuiltList() async throws {
        let dir = tempDir()
        _ = try await filled(dir)
        // This launch copies a list that still holds "b"; then "b" is discarded.
        let store = SnipStore(directory: dir)
        try await store.completeSnipFiles()
        try await store.forget(id: "b")
        try Data("{ not json".utf8).write(to: dir.appendingPathComponent("list.json"))
        let rows = await SnipStore(directory: dir).summaries()
        XCTAssertEqual(rows.map(\.id), ["a"])
    }

    func testASaveCutShortByACrashIsFinishedAtTheNextLaunch() async throws {
        let dir = tempDir()
        _ = try await filled(dir)
        // As a crash leaves it: the journal and the new transcript written, the list not yet.
        var snip = ready(pressed("a"), text: "Corrected words.")
        snip.note = "written just in time"
        snip.updatedAt = "2026-12-14T09:00:00Z"
        try JSONEncoder().encode(snip).write(to: dir.appendingPathComponent("detail-a.json"))
        try Data(#"{"id":"a"}"#.utf8).write(to: dir.appendingPathComponent("saving.json"))

        let store = SnipStore(directory: dir)
        XCTAssertEqual(store.startupProblems, [])
        let row = await store.row(id: "a")
        XCTAssertEqual(row?.text, "Corrected words.")
        XCTAssertEqual(row?.note, "written just in time")
        XCTAssertFalse(files.fileExists(atPath: dir.appendingPathComponent("saving.json").path))
        let again = await SnipStore(directory: dir).row(id: "a")
        XCTAssertEqual(again, row, "and it was written to the list")
    }

    func testOldFilesThatCannotBeReadAreKept() async throws {
        let dir = tempDir()
        _ = try await filled(dir)
        let queue = dir.appendingPathComponent("snip-queue.json")
        try Data("garbage".utf8).write(to: queue)
        try Data("[{".utf8).write(to: dir.appendingPathComponent("edits.json"))

        let store = SnipStore(directory: dir, legacyQueue: queue)
        XCTAssertEqual(store.startupProblems.count, 2)
        let rows = await store.summaries()
        XCTAssertEqual(rows.map(\.id), ["b", "a"], "the snips already here are untouched")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("snip-queue.json.unreadable"), encoding: .utf8), "garbage")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("edits.json.unreadable"), encoding: .utf8), "[{")
        XCTAssertEqual(SnipStore(directory: dir, legacyQueue: queue).startupProblems, [], "set aside once, not at every launch")
    }

    func testReplacingAudioKeepsTheOldUntilTheNewIsIn() async throws {
        let dir = tempDir()
        let store = try await filled(dir)
        let snip = ready(pressed("a"))

        // New audio for the same window takes the old one's place.
        let incoming = audio([7, 7])
        let kept = try await store.keepAudio(at: incoming, for: snip)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(kept)), Data([7, 7]))
        XCTAssertFalse(files.fileExists(atPath: incoming.path), "the incoming file is moved, not copied")

        // Audio that is not there cannot replace anything.
        let missing = files.temporaryDirectory.appendingPathComponent("diple-missing-\(UUID().uuidString).m4a")
        do {
            try await store.keepAudio(at: missing, for: snip)
            XCTFail("there was nothing to keep")
        } catch let error as SnipStore.Failure {
            XCTAssertTrue(error.message.contains("audio could not be kept"), error.message)
        }
        let still = await store.audio(for: snip)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(still)), Data([7, 7]), "what was kept before is still there")

        // Audio for a wider window sits beside the old until the snip is saved with that window.
        var wider = snip
        wider.window = SnipDetail.Window(startS: 30, endS: 90, words: snip.window?.words ?? [])
        try await store.keepAudio(at: audio([9]), for: wider)
        let old = await store.audio(for: snip)
        XCTAssertNotNil(old)
        try await store.save(wider)
        let gone = await store.audio(for: snip)
        XCTAssertNil(gone)
        let fresh = await store.audio(for: wider)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(fresh)), Data([9]))
    }
}

/// A request that is never answered, to see it given up on.
final class SilentProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var stopped = 0
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {
        Self.lock.lock()
        Self.stopped += 1
        Self.lock.unlock()
    }
}

final class NetworkSafetyTests: XCTestCase {
    func testCancellingTheTaskCancelsTheRequest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SilentProtocol.self]
        let http = HTTP(base: URL(string: "http://server.test")!, token: "t", session: URLSession(configuration: config), timeout: 60)
        let request = try http.request("GET", "/api/slow")
        let started = Date()
        let work = Task { try await http.send(request) }
        try await Task.sleep(nanoseconds: 200_000_000)
        work.cancel()
        do {
            _ = try await work.value
            XCTFail("nothing ever answered")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "it did not wait for the timeout")
        } catch {
            XCTFail("a cancelled request is not a failed one: \(error)")
        }

        // Cancelled before it starts: the request is stopped as soon as it exists.
        let early = Task { () -> (Data, Int) in
            try await Task.sleep(nanoseconds: 50_000_000)
            return try await http.send(request)
        }
        early.cancel()
        do {
            _ = try await early.value
            XCTFail("nothing ever answered")
        } catch is CancellationError {
        } catch {
            XCTFail("\(error)")
        }
    }

    func testServerAddresses() {
        XCTAssertEqual(normalizeServerURL("abs.example.net/audio/?x=1#top")?.absoluteString, "https://abs.example.net/audio")
        XCTAssertEqual(normalizeServerURL("HTTPS://Abs.Example.net")?.absoluteString, "https://Abs.Example.net")
        XCTAssertEqual(normalizeServerURL("http://[fd00::1]:13378/")?.absoluteString, "http://[fd00::1]:13378")
        XCTAssertNil(normalizeServerURL("ftp://abs.example.net"), "only http and https are servers")

        // With no scheme typed, an address is encrypted unless it is on the home network.
        XCTAssertEqual(normalizeServerURL("abs.example.net")?.absoluteString, "https://abs.example.net")
        XCTAssertEqual(normalizeServerURL("abs.example.net:13378")?.absoluteString, "https://abs.example.net:13378")
        XCTAssertEqual(normalizeServerURL("8.8.8.8:13378")?.absoluteString, "https://8.8.8.8:13378")
        XCTAssertEqual(normalizeServerURL("10.0.0.5:13378")?.absoluteString, "http://10.0.0.5:13378")
        XCTAssertEqual(normalizeServerURL("nas.local:13378")?.absoluteString, "http://nas.local:13378")
        XCTAssertEqual(normalizeServerURL("nas:13378")?.absoluteString, "http://nas:13378")
        XCTAssertEqual(normalizeServerURL("box.tail1234.ts.net")?.absoluteString, "http://box.tail1234.ts.net")
        // A typed scheme is always respected, either way.
        XCTAssertEqual(normalizeServerURL("http://abs.example.net")?.absoluteString, "http://abs.example.net")
        XCTAssertEqual(normalizeServerURL("https://10.0.0.5:13378")?.absoluteString, "https://10.0.0.5:13378")
        XCTAssertEqual(OpenAITranscriber.endpoint("api.example.com")?.absoluteString, "https://api.example.com/v1/audio/transcriptions")
        XCTAssertNil(normalizeServerURL("not a server"))

        let base = normalizeServerURL("https://abs.example.net/audio?token=pasted")!
        let http = HTTP(base: base, token: "", session: .shared)
        XCTAssertEqual(
            try http.url("/api/items/li_1", query: [("expanded", "1")]).absoluteString,
            "https://abs.example.net/audio/api/items/li_1?expanded=1", "a query pasted with the address does not swallow the path")
    }

    func testPlainHTTPIsFlaggedOnlyBeyondTheHomeNetwork() {
        // Typed with http:// where there is no scheme, as someone whose server has no certificate would.
        func open(_ address: String) -> Bool {
            sendsTokenUnprotected(normalizeServerURL(address.contains("://") ? address : "http://" + address)!)
        }
        XCTAssertFalse(sendsTokenUnprotected(normalizeServerURL("abs.example.net")!), "left to the default, nothing leaves home unencrypted")
        for home in [
            "10.0.0.5:13378", "192.168.1.20", "172.20.1.1", "127.0.0.1:80", "localhost:13378", "nas.local", "nas", "100.101.102.103",
            "box.tail1234.ts.net", "http://[fd00::1]:13378", "http://[::1]", "media.lan",
        ] {
            XCTAssertFalse(open(home), home)
        }
        for open_ in ["abs.example.net", "http://8.8.8.8:13378", "172.32.0.1", "100.128.0.1", "http://[2001:db8::1]"] {
            XCTAssertTrue(open(open_), open_)
        }
        XCTAssertFalse(open("https://abs.example.net"), "https is protected wherever it goes")
    }

    func testSpeechToTextAddressesAndRefusals() throws {
        // The API of some services is not at /v1 on the name people know them by.
        XCTAssertEqual(OpenAITranscriber.endpoint("https://openrouter.ai")?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(OpenAITranscriber.endpoint("openrouter.ai/")?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(OpenAITranscriber.endpoint("api.groq.com")?.absoluteString, "https://api.groq.com/openai/v1/audio/transcriptions")
        XCTAssertEqual(OpenAITranscriber.endpoint("https://openrouter.ai/api/v1")?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(OpenAITranscriber.endpoint("api.openai.com")?.absoluteString, "https://api.openai.com/v1/audio/transcriptions")
        XCTAssertEqual(OpenAITranscriber.endpoint("10.0.0.5:8000")?.absoluteString, "http://10.0.0.5:8000/v1/audio/transcriptions")

        let endpoint = try XCTUnwrap(URL(string: "https://example.net/v1/audio/transcriptions"))
        func told(_ status: Int, _ message: String = "") -> String {
            (OpenAITranscriber.explained(.http(status: status, message: message), endpoint: endpoint, model: "m") as? LocalizedError)?
                .errorDescription ?? ""
        }
        XCTAssertTrue(told(403).contains("The audio was sent to https://example.net/v1/audio/transcriptions"), told(403))
        XCTAssertFalse(told(403, "<html>Forbidden</html>").contains("<html>"), "a web page is not quoted")
        XCTAssertTrue(told(404).contains("HTTP 404"))
        XCTAssertTrue(told(401).contains("rejected the API key"))
        XCTAssertTrue(told(400, "response_format not supported").hasSuffix("It said: response_format not supported"))
        XCTAssertEqual(told(503), APIError.http(status: 503, message: "").errorDescription, "a server that is down is left as it is")

        XCTAssertEqual(APIError.http(status: 403, message: "No access to this library").errorDescription, "The server refused the request (HTTP 403). It said: No access to this library")
        XCTAssertEqual(APIError.http(status: 401, message: "x").errorDescription, "The server rejected the API key (HTTP 401).")
    }

    func testOnlyPassingFailuresAreRetried() {
        XCTAssertTrue(APIError.transport("offline").isRetryable)
        XCTAssertTrue(APIError.http(status: 503, message: "").isRetryable)
        XCTAssertTrue(APIError.http(status: 429, message: "").isRetryable)
        XCTAssertTrue(APIError.http(status: 408, message: "").isRetryable)
        for status in [400, 401, 403, 404] {
            XCTAssertFalse(APIError.http(status: status, message: "").isRetryable, "\(status)")
        }
        XCTAssertTrue(APIError.http(status: 401, message: "").isRejectedToken)
        XCTAssertTrue(APIError.http(status: 403, message: "").isRejectedToken)
        XCTAssertFalse(APIError.http(status: 500, message: "").isRejectedToken)
        XCTAssertFalse(APIError.transport("offline").isRejectedToken)
    }

    func testTheLogHidesAnythingThatLooksLikeACredential() {
        XCTAssertEqual(AppLog.redacted("GET /api/items answered 401: bad header Bearer abc123.def-456"), "GET /api/items answered 401: bad header Bearer [hidden]")
        XCTAssertEqual(AppLog.redacted("redirect to /login?token=s3cr3tvalue&next=/"), "redirect to /login?token=[hidden]&next=/")
        XCTAssertEqual(AppLog.redacted(#"{"error":"bad","api_key": "sk-live-1234"}"#), #"{"error":"bad","api_key": "[hidden]"}"#)
        XCTAssertEqual(
            AppLog.redacted("saw eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U here"),
            "saw [hidden] here")
        let plain = "a3f9 track 2 of 14, downloaded, mp3, heard 212 words; the key to the book"
        XCTAssertEqual(AppLog.redacted(plain), plain, "ordinary lines pass unchanged")

        let log = AppLog()
        log.add("http", "answered 403: Authorization: Bearer topsecrettoken")
        XCTAssertFalse(log.text.contains("topsecrettoken"))
    }
}
