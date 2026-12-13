import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import DipleCore

/// Talks to real servers. Skipped unless these are set:
///   DIPLE_LIVE_ABS_URL, DIPLE_LIVE_ABS_TOKEN, DIPLE_LIVE_URL, DIPLE_LIVE_TOKEN
final class LiveTests: XCTestCase {
    struct Live {
        let abs: ABSClient
        let diple: DipleClient
    }

    func live() throws -> Live {
        let env = ProcessInfo.processInfo.environment
        guard let absURL = env["DIPLE_LIVE_ABS_URL"].flatMap(normalizeServerURL),
            let absToken = env["DIPLE_LIVE_ABS_TOKEN"],
            let url = env["DIPLE_LIVE_URL"].flatMap(normalizeServerURL),
            let token = env["DIPLE_LIVE_TOKEN"]
        else { throw XCTSkip("live servers not configured") }
        return Live(abs: ABSClient(baseURL: absURL, token: absToken), diple: DipleClient(baseURL: url, token: token))
    }

    func fetch(_ url: URL, headers: [String: String], range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return try await withCheckedThrowingContinuation { cont in
            URLSession.shared.dataTask(with: req) { data, resp, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: (data ?? Data(), resp as! HTTPURLResponse)) }
            }.resume()
        }
    }

    func testBrowsePlayAndProgressAgainstAudiobookshelf() async throws {
        let abs = try live().abs
        let libraries = try await abs.libraries()
        let books = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let pods = try XCTUnwrap(libraries.first { $0.isPodcast })

        // Book: listing, detail, tracks.
        let bookItems = try await abs.items(libraryID: books.id)
        let bookSummary = try XCTUnwrap(bookItems.first)
        XCTAssertFalse(bookSummary.title.isEmpty)
        XCTAssertGreaterThan(bookSummary.duration ?? 0, 1)
        let book = try await abs.item(id: bookSummary.id)
        XCTAssertFalse(book.isPodcast)
        let track = try XCTUnwrap(book.tracks.first)
        XCTAssertEqual(track.startOffset, 0)
        XCTAssertGreaterThan(track.duration, 1)
        XCTAssertEqual(TrackMath.totalDuration(book.tracks), book.duration, accuracy: 1)

        // The file URL streams with Range support, which seeking depends on.
        let (part, partResp) = try await fetch(try abs.trackURL(track), headers: abs.authHeaders, range: "bytes=0-1023")
        XCTAssertEqual(partResp.statusCode, 206)
        XCTAssertEqual(part.count, 1024)
        let (whole, wholeResp) = try await fetch(try abs.trackURL(track), headers: abs.authHeaders)
        XCTAssertEqual(wholeResp.statusCode, 200)
        if let path = ProcessInfo.processInfo.environment["DIPLE_LIVE_BOOK_FILE"] {
            // What the phone downloads is the server's file, byte for byte.
            XCTAssertEqual(whole, try Data(contentsOf: URL(fileURLWithPath: path)))
        }

        // Cover URL authenticates through the query string (may be 404 when the item has no cover).
        let (_, coverResp) = try await fetch(try XCTUnwrap(abs.coverURL(itemID: book.id)), headers: [:])
        XCTAssertTrue([200, 404].contains(coverResp.statusCode), "cover gave \(coverResp.statusCode)")

        // Podcast: episodes carry a playable track.
        let podItems = try await abs.items(libraryID: pods.id)
        let podSummary = try XCTUnwrap(podItems.first)
        XCTAssertEqual(podSummary.episodeCount, 1)
        let pod = try await abs.item(id: podSummary.id)
        XCTAssertTrue(pod.isPodcast)
        let episode = try XCTUnwrap(pod.episodes.first)
        let epTrack = try XCTUnwrap(episode.track)
        XCTAssertEqual(epTrack.ext, "mp3")
        let (_, epResp) = try await fetch(try abs.trackURL(epTrack), headers: abs.authHeaders, range: "bytes=0-9")
        XCTAssertEqual(epResp.statusCode, 206)

        // Progress round trip, for a book and for an episode.
        try await abs.saveProgress(itemID: book.id, episodeID: nil, currentTime: 42.5, duration: book.duration)
        let fetched = try await abs.progress(itemID: book.id, episodeID: nil)
        let saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.currentTime, 42.5, accuracy: 0.01)
        XCTAssertFalse(saved.isFinished)
        let stamp = try XCTUnwrap(saved.lastUpdate)
        XCTAssertLessThan(abs_(stamp.timeIntervalSinceNow), 60)

        try await abs.saveProgress(itemID: pod.id, episodeID: episode.id, currentTime: 7, duration: episode.duration ?? 0)
        let epSaved = try await abs.progress(itemID: pod.id, episodeID: episode.id)
        XCTAssertEqual(epSaved?.currentTime ?? 0, 7, accuracy: 0.01)

        let missing = try await abs.progress(itemID: "00000000-0000-4000-8000-000000000000", episodeID: nil)
        XCTAssertNil(missing)
    }

    func abs_(_ v: Double) -> Double { v < 0 ? -v : v }

    func testSnipRoundTripThroughBothServers() async throws {
        let l = try live()
        let healthy = try await l.diple.health()
        XCTAssertTrue(healthy)
        try await l.diple.verify()

        let libraries = try await l.abs.libraries()
        let pods = try XCTUnwrap(libraries.first { $0.isPodcast })
        let podItems = try await l.abs.items(libraryID: pods.id)
        let pod = try await l.abs.item(id: try XCTUnwrap(podItems.first).id)
        let episode = try XCTUnwrap(pod.episodes.first)

        // Exactly what the phone sends on a double press, routed through the offline queue.
        let request = SnipRequest(itemID: pod.id, episodeID: episode.id, position: 47.0, capture: 8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("live-queue-\(UUID().uuidString).json")
        let queue = SnipQueue(file: file)
        await queue.add(PendingSnip(request: request, title: episode.title))
        let diple = l.diple
        let delivered = await queue.flush { req in _ = try await diple.createSnip(req) }
        XCTAssertEqual(delivered, 1)

        // A replay of the same request must not create a second snip.
        let replay = try await l.diple.createSnip(request)
        XCTAssertEqual(replay.id, request.id)

        var done: SnipSummary?
        for _ in 0..<240 {
            let mine = try await l.diple.snips(itemID: pod.id, episodeID: episode.id).filter { $0.id == request.id }
            XCTAssertEqual(mine.count, 1)
            if let s = mine.first, s.isReady || s.isFailed {
                done = s
                break
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let snip = try XCTUnwrap(done, "snip never finished")
        XCTAssertTrue(snip.isReady, snip.error ?? "")
        XCTAssertTrue((snip.text ?? "").contains("copier ran"), "got: \(snip.text ?? "")")
        XCTAssertEqual(snip.media?.title, pod.title)
        XCTAssertEqual(snip.sourceLabel, "\(pod.title) · \(episode.title)")
        let recent = try await l.diple.recent(limit: 5)
        XCTAssertTrue(recent.contains { $0.id == request.id })

        // A wrong token is reported as such and counts as retryable.
        let bad = DipleClient(baseURL: try XCTUnwrap(normalizeServerURL(ProcessInfo.processInfo.environment["DIPLE_LIVE_URL"]!)), token: "wrong")
        do {
            try await bad.verify()
            XCTFail("expected 401")
        } catch let e as APIError {
            XCTAssertEqual(e, .http(status: 401, message: "missing or wrong token"))
            XCTAssertTrue(e.isRetryable)
        }
    }
}
