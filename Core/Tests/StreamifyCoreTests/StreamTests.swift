import Foundation
import Testing
@testable import StreamifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

let hashA = String(repeating: "a1", count: 20), hashB = String(repeating: "b2", count: 20)

func torrentioReply(_ base: String) -> [String: Any] {
    ["streams": [
        [
            "name": "[TB download] Torrentio\n4k DV | HDR",
            "title": "The Matrix [1999 WEB-DL 2160p HDR10 Dolby Vision]\n👤 378 💾 18.45 GB ⚙️ Rutracker\n🇬🇧 / 🇷🇺",
            "url": "\(base)/resolve/torbox/KEY/\(hashA)/null/0/Matrix.2160p.mkv", "behaviorHints": ["filename": "Matrix.2160p.mkv"]
        ],
        [
            "name": "[TB+] Torrentio\n1080p", "title": "The Matrix Trilogy 720p 1080p\nThe.Matrix.1999.1080p.mkv\n👤 118 💾 900 MB ⚙️ RARBG",
            "url": "\(base)/resolve/torbox/KEY/\(hashB)/null/2/The.Matrix.1999.1080p.mkv",
            "behaviorHints": ["filename": "The.Matrix.1999.1080p.mkv"], "subtitles": [["url": "https://x/s.srt", "lang": "eng"]]
        ],
        ["name": "[TB+] Torrentio\n720p", "title": "Small\n👤 3 💾 700.5 MB", "url": "\(base)/resolve/torbox/KEY/\(hashB)/null/3/Small.720p.mkv"],
        ["name": "Torrentio\n480p", "title": "Torrent only", "infoHash": hashA, "fileIdx": 1]
    ]]
}

@Suite struct TorrentioTests {
    @Test func parsing() throws {
        let options = Torrentio.parse(try JSONSerialization.data(withJSONObject: torrentioReply("https://torrentio.strem.fun")))
        #expect(options.count == 3)
        #expect(options[0].quality == "2160p" && options[0].isDolbyVision && options[0].isHDR && !options[0].isReady)
        #expect(options[0].seeders == 378)
        #expect(options[0].size == Int64(18.45 * 1_073_741_824))
        #expect(options[1].isReady && options[1].quality == "1080p" && !options[1].isHDR)
        #expect(options[1].size == 900 << 20)
        #expect(options[1].identity == StreamIdentity(infoHash: hashB, fileIndex: 2, fileName: "The.Matrix.1999.1080p.mkv", quality: "1080p"))
        #expect(options[1].subtitles.first?.language == "eng")
        #expect(Torrentio.parse(Data("<html>".utf8)).isEmpty)
    }

    @Test func addresses() {
        let account = DebridAccount(service: .torbox, key: " a/b|c ")
        #expect(Torrentio.address(imdbId: "tt1", season: nil, episode: nil, account: account).absoluteString == "https://torrentio.strem.fun/torbox=a%2Fb%7Cc/stream/movie/tt1.json")
        #expect(Torrentio.address(imdbId: "tt1", season: 2, episode: 4, account: account).absoluteString.hasSuffix("/stream/series/tt1%3A2%3A4.json"))
    }

    @Test func order() throws {
        let options = Torrentio.parse(try JSONSerialization.data(withJSONObject: torrentioReply("https://h")))
        #expect(StreamFinder.ranked(options, last: nil, quality: nil).map(\.quality) == ["1080p", "720p"])
        #expect(StreamFinder.ranked(options, last: nil, quality: "720p").map(\.quality) == ["720p", "1080p"])
        #expect(StreamFinder.ranked(options, last: options[2].identity, quality: nil).first?.quality == "720p")
    }

    @Test func keyCheck() async {
        let broken: Fetch = { _ in
            HTTPReply(status: 200, data: Data(#"{"streams":[{"name":"Torrentio\nTB error","title":"Expired/invalid TorBox subscription!","url":"https://torrentio.strem.fun/videos/failed_access_v3.mp4"}]}"#.utf8))
        }
        #expect(await StreamFinder.check(DebridAccount(service: .torbox, key: "x"), fetch: broken) == .rejected)
        #expect(await StreamFinder.check(DebridAccount(service: .torbox, key: "x")) { _ in throw URLError(.timedOut) } == .unknown)
    }

    @Test func introTimes() {
        let ref = MediaRef(titleId: "t", season: 1, episode: 1)
        let timing = IntroDB.parse(Data(#"{"intro":{"start_ms":30000,"end_ms":90000},"outro":{"start_sec":2500.5}}"#.utf8), ref: ref)
        #expect(timing.introStart == 30 && timing.introEnd == 90 && timing.creditsStart == 2500.5)
        #expect(IntroDB.parse(Data(#"{"intro":{"start_sec":90,"end_sec":30}}"#.utf8), ref: ref).introStart == nil)
    }
}

/// The whole path from a movie to bytes on disk, with only the web services faked.
@Suite(.serialized) struct QueueTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
    let ref = MediaRef(titleId: "tmdb_movie_603")

    struct World {
        let database: AppDatabase
        let finder: StreamFinder
        let queue: DownloadQueue
    }

    /// Stands in for iOS: it holds on to parts until the test says what happened to them.
    final class FakeBackground: BackgroundWorker, @unchecked Sendable {
        var parts: [BackgroundPart] = []
        var url: URL?
        var cancelled: [String] = []
        func start(_ parts: [BackgroundPart], url: URL) { self.parts += parts; self.url = url }
        func running() async -> [BackgroundPart] { parts }
        func cancelUnstarted() async {}
        func cancel(downloadId: String) async { cancelled.append(downloadId) }
    }

    func makeWorld(_ server: TestServer, limit: Int = 2, background: FakeBackground? = nil) async throws -> World {
        let database = try AppDatabase.inMemory()
        let base = "http://127.0.0.1:\(server.port)"
        let catalog = Catalog(database: database, client: TMDBClient(key: { "k" }, fetch: { _ in
            HTTPReply(status: 200, data: Data(#"{"id":603,"title":"The Matrix","external_ids":{"imdb_id":"tt0133093"}}"#.utf8))
        }))
        let torrentio = Torrentio(account: { DebridAccount(service: .torbox, key: "KEY") }) { _ in
            HTTPReply(status: 200, data: try JSONSerialization.data(withJSONObject: torrentioReply(base)))
        }
        let finder = StreamFinder(database: database, catalog: catalog, torrentio: torrentio)
        let queue = DownloadQueue(
            database: database, content: folder, limit: limit,
            link: { finder.link(for: $0.stream, ref: $0.ref, first: $0.url) },
            options: { var options = Transfer.Options(keepsWholeFile: true); options.patience = 1; return options },
            background: background
        )
        try await database.saveSummaries([Title(id: ref.titleId, kind: .movie, tmdbId: 603, name: "The Matrix")])
        return World(database: database, finder: finder, queue: queue)
    }

    func waitFor(_ seconds: Double = 10, _ condition: () async throws -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await condition() { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    @Test func downloadsFromStartToFinish() async throws {
        let server = try TestServer(size: 10 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 2 << 20 }
        let world = try await makeWorld(server)
        let stream = try #require(try await world.finder.options(for: ref).first(where: \.isReady))
        let download = try #require(try await world.queue.add(stream, for: ref))
        // Adding the same file twice doesn't download it twice.
        #expect(try await world.queue.add(stream, for: ref)?.id == download.id)

        var speeds: [Double] = []
        for await activity in await world.queue.activityUpdates() {
            if let one = activity[download.id] { speeds.append(one.bytesPerSecond) } else if !speeds.isEmpty { break }
        }
        #expect(speeds.contains { $0 > 0 })
        #expect(try await waitFor { try await world.database.downloads().isEmpty })
        let file = try #require(try await world.database.files(for: ref).first)
        #expect(file.path.hasPrefix("tmdb_movie_603/1080p_") && file.path.hasSuffix(".mkv"))
        #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body)

        try await world.queue.delete(file)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(file.path).path))
    }

    /// Links aren't saved, so a download that goes on after a restart has to find its file again.
    @Test func goesOnAfterARestartWithoutItsLink() async throws {
        let server = try TestServer(size: 16 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 2 << 20 }
        let world = try await makeWorld(server)
        let stream = try #require(try await world.finder.options(for: ref).first(where: \.isReady))
        let id = try #require(try await world.queue.add(stream, for: ref)?.id)
        #expect(try await waitFor { try await world.queue.running(for: ref)?.transfer.status.receivedBytes ?? 0 > 4 << 20 })
        try await world.queue.pause(id)
        #expect(try await world.database.download(id)?.url == nil)

        server.change { $0.bytesPerSecond = 20 << 20 }
        let finder = world.finder
        let restarted = DownloadQueue(
            database: world.database, content: folder, link: { finder.link(for: $0.stream, ref: $0.ref, first: $0.url) }
        )
        try await restarted.start()
        try await restarted.resume(id)
        #expect(try await waitFor { try await !world.database.files(for: ref).isEmpty })
        let file = try #require(try await world.database.files(for: ref).first)
        #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body)
        #expect(server.sentBytes < server.body.count + (4 << 20))
    }

    @Test func pauseResumeAndCancel() async throws {
        let server = try TestServer(size: 24 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 2 << 20 }
        let world = try await makeWorld(server)
        let stream = try #require(try await world.finder.options(for: ref).first(where: \.isReady))
        let id = try #require(try await world.queue.add(stream, for: ref)?.id)
        #expect(try await waitFor { try await world.queue.running(for: ref)?.transfer.status.receivedBytes ?? 0 > 6 << 20 })
        try await world.queue.pause(id)
        let paused = try #require(try await world.database.download(id))
        #expect(paused.state == .paused)
        #expect(paused.receivedBytes > 5 << 20)
        let sent = server.sentBytes
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(server.sentBytes - sent < 1 << 20)

        server.change { $0.bytesPerSecond = 10 << 20 }
        try await world.queue.resume(id)
        #expect(try await waitFor { try await !world.database.files(for: ref).isEmpty })
        let file = try #require(try await world.database.files(for: ref).first)
        #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body)
        #expect(server.sentBytes < server.body.count + (6 << 20))

        server.change { $0.bytesPerSecond = 1 << 20 }
        let small = try #require(try await world.finder.options(for: ref).last)
        let second = try #require(try await world.queue.add(small, for: ref)?.id)
        try await Task.sleep(nanoseconds: 200_000_000)
        try await world.queue.cancel(second)
        #expect(try await world.database.download(second) == nil)
        let left = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".part") }
        #expect(left.isEmpty)
    }

    @Test func lostConnectionWaitsAndContinues() async throws {
        let server = try TestServer(size: 16 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 2 << 20 }
        let world = try await makeWorld(server)
        let stream = try #require(try await world.finder.options(for: ref).first(where: \.isReady))
        let id = try #require(try await world.queue.add(stream, for: ref)?.id)
        #expect(try await waitFor { try await world.queue.running(for: ref)?.transfer.status.receivedBytes ?? 0 > 2 << 20 })
        server.change { $0.dropAfter = 1 }
        // Every answer now breaks off, and with nothing usable arriving the queue has to back off.
        try await Task.sleep(nanoseconds: 500_000_000)
        server.change { $0.dropAfter = nil; $0.bytesPerSecond = nil }
        #expect(try await waitFor(40) { try await world.database.download(id) == nil })
        let file = try #require(try await world.database.files(for: ref).first)
        #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body)
    }

    @Test func brokenDownloadsDontBlockOthers() async throws {
        let server = try TestServer(size: 2 << 20)
        defer { server.stop() }
        let world = try await makeWorld(server, limit: 1)
        let broken = Download(ref: ref, url: server.brokenLink.absoluteString, stream: StreamIdentity(fileName: "x"), path: "a/b.mkv")
        try await world.database.enqueue(broken)
        let stream = try #require(try await world.finder.options(for: ref).first(where: \.isReady))
        try await world.queue.add(stream, for: ref)
        #expect(try await waitFor { try await world.database.files(for: ref).count == 1 })
        #expect(try await world.database.download(broken.id)?.state == .failed)
        #expect(try await world.database.download(broken.id)?.error == "badKey")
    }

    @Test func playingPicksTheNextStreamWhenOneFails() async throws {
        let server = try TestServer(size: 3 << 20)
        defer { server.stop() }
        let world = try await makeWorld(server)
        let opened = try await world.finder.open(ref, cache: folder)
        #expect(opened.stream.quality == "1080p")
        #expect(opened.transfer.size == 3 << 20)
        opened.transfer.stop()

        try await world.database.saveProgress(Progress(ref: ref, position: 5, duration: 10, stream: StreamIdentity(infoHash: hashB, fileIndex: 3, quality: "720p")))
        let again = try await world.finder.open(ref, cache: folder)
        #expect(again.stream.quality == "720p")
        again.transfer.stop()
    }

    func deliver(_ part: BackgroundPart, from server: TestServer) throws {
        let file = try SparseFile(url: folder.appendingPathComponent(part.path), size: part.fileSize)
        try file.write(server.body[part.start..<part.end], at: part.start)
    }

    @Test func iOSFinishesWhatIsLeft() async throws {
        let server = try TestServer(size: 80 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 2 << 20 }
        let background = FakeBackground()
        let world = try await makeWorld(server, background: background)
        let stream = try #require(try await world.finder.options(for: ref).first(where: \.isReady))
        try await world.queue.add(stream, for: ref)
        #expect(try await waitFor { try await world.queue.running(for: ref)?.transfer.status.receivedBytes ?? 0 > 6 << 20 })

        await world.queue.willLeaveForeground()
        let parts = background.parts
        #expect(parts.count >= 4 && background.url?.path.contains("/file/") == true)
        #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.end <= $1.start })
        let sent = server.sentBytes
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(server.sentBytes - sent < 1 << 20)

        // iOS finishes all but the last part, which comes back because its link expired.
        for part in parts.dropLast() {
            try deliver(part, from: server)
            await world.queue.partEnded(part, isOnDisk: true)
        }
        server.expireLinks()
        await world.queue.didReturnToForeground()
        await world.queue.partEnded(parts.last!, isOnDisk: false)
        #expect(try await waitFor(20) { try await !world.database.files(for: ref).isEmpty })
        let file = try #require(try await world.database.files(for: ref).first)
        #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body)
    }

    /// Leaving the app with a queue: iOS also gets the ones that have not started, and they are finished without the app.
    @Test func waitingDownloadsAreHandedOverToo() async throws {
        let server = try TestServer(size: 40 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 1 << 20 }
        let background = FakeBackground()
        let world = try await makeWorld(server, limit: 1, background: background)
        let streams = try await world.finder.options(for: ref).filter { $0.identity.infoHash != nil }
        var ids: [String] = []
        for stream in streams.prefix(2) { ids.append(try #require(try await world.queue.add(stream, for: ref)?.id)) }
        #expect(ids.count == 2 && Set(ids).count == 2)
        #expect(try await waitFor { try await world.queue.running(for: ref)?.transfer.status.receivedBytes ?? 0 > 1 << 20 })
        #expect(await waitForPrepared(world.queue, ids[1]))

        await world.queue.willLeaveForeground()
        let second = background.parts.filter { $0.downloadId == ids[1] }
        #expect(background.parts.contains { $0.downloadId == ids[0] })
        #expect(second.first?.start == 0 && second.last?.end == Int64(server.body.count))
        #expect(zip(second, second.dropFirst()).allSatisfy { $0.end == $1.start })
        // Leaving again must not ask for the same parts twice.
        let count = background.parts.count
        await world.queue.willLeaveForeground()
        #expect(background.parts.count == count)

        for part in second {
            try deliver(part, from: server)
            await world.queue.partEnded(part, isOnDisk: true)
        }
        let file = try #require(try await world.database.files(for: ref).first)
        #expect(file.id == ids[1])
        #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body)
        // Nothing new starts while the app is away.
        #expect(try await world.database.downloads().map(\.id) == [ids[0]])
    }

    private func waitForPrepared(_ queue: DownloadQueue, _ id: String) async -> Bool {
        (try? await waitFor { await queue.isPrepared(id) }) ?? false
    }

    /// Two versions of one movie at the same time, followed the way the Downloads screen does it.
    @Test func severalVersionsOfOneMovie() async throws {
        let server = try TestServer(size: 6 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 1 << 20 }
        let world = try await makeWorld(server)
        let streams = Array(try await world.finder.options(for: ref).prefix(2))
        var ids: [String] = []
        for stream in streams { ids.append(try #require(try await world.queue.add(stream, for: ref)?.id)) }
        #expect(try await world.database.downloads().map(\.download.range) == ["Dolby Vision", nil])

        // Both run at once, and each can be asked for by itself.
        #expect(try await waitFor {
            let first = try await world.queue.running(for: ref, id: ids[0]), second = try await world.queue.running(for: ref, id: ids[1])
            return first?.download.id == ids[0] && second?.download.id == ids[1]
        })

        var last = DownloadLibrary(), sawBothWaiting = false
        defer { #expect(sawBothWaiting) }
        for try await library in world.database.observeDownloadLibrary() {
            if library.waiting.count == 2 { sawBothWaiting = true }
            #expect(library.waiting.count + library.finished.count == 2 && Set(library.ids).count == 2)
            // A row that turns into a finished one must not keep its ID.
            #expect(Set(last.waiting.map(\.id)).isDisjoint(with: library.finished.map(\.id)))
            last = library
            if library.waiting.isEmpty { break }
        }
        let files = last.finished.map(\.file)
        #expect(Set(files.map { [$0.quality, $0.range] }) == [["2160p", "Dolby Vision"], ["1080p", nil]])
        for file in files { #expect(try Data(contentsOf: folder.appendingPathComponent(file.path)) == server.body) }

        // The best one plays, unless another one was watched last.
        #expect(MediaFile.best(of: files, last: nil)?.quality == "2160p")
        #expect(MediaFile.best(of: files, last: streams[1].identity)?.quality == "1080p")
        // What is already here isn't downloaded again, until it is deleted.
        #expect(try await world.queue.add(streams[0], for: ref) == nil)
        try await world.queue.delete(try #require(files.first { $0.quality == "2160p" }))
        #expect(try await world.queue.add(streams[0], for: ref) != nil)
    }

    /// A download that was started before 2.0.2 and files that were finished before it.
    @Test func olderDownloadsGetTheRightNames() {
        let dolby = Download(ref: ref, url: nil, stream: StreamIdentity(fileName: "Movie.2160p.DV.HDR10.mkv", quality: "2160p"), isHDR: true, path: "a.mkv")
        #expect(dolby.range == "Dolby Vision")
        let old = MediaFile(ref: ref, kind: .video, path: "b.mkv", name: "1080p HDR", isHDR: true)
        #expect(old.quality == "1080p" && old.range == "HDR" && old.isDolbyVision == nil)
    }

    @Test func progressCountsTheWholeQueue() async throws {
        let server = try TestServer(size: 6 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 1 << 20 }
        let world = try await makeWorld(server, limit: 1)
        await world.queue.beginBatch()
        #expect(try await world.queue.progress().fraction == 1)
        for stream in try await world.finder.options(for: ref).prefix(2) { try await world.queue.add(stream, for: ref) }
        let start = try await world.queue.progress()
        #expect(start.count == 2 && start.waiting.count == 2 && start.fraction < 0.5)

        var seen: [QueueProgress] = [start]
        let isDone = try await waitFor(20) {
            seen.append(try await world.queue.progress())
            return seen.last!.waiting.isEmpty
        }
        #expect(isDone)
        #expect(seen.allSatisfy { $0.count == 2 && (0...1).contains($0.fraction) })
        // The bar never jumps back noticeably.
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1.fraction > $0.fraction - 0.05 })
        #expect(seen.last?.finished == 2 && seen.last?.failed == 0 && seen.last?.fraction == 1)
    }

    @Test func partsCountEvenWhenTheAppWasClosed() async throws {
        let server = try TestServer(size: 40 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 1 << 20 }
        let background = FakeBackground()
        let first = try await makeWorld(server, background: background)
        let stream = try #require(try await first.finder.options(for: ref).first(where: \.isReady))
        let id = try #require(try await first.queue.add(stream, for: ref)?.id)
        #expect(try await waitFor { try await first.queue.running(for: ref)?.transfer.status.receivedBytes ?? 0 > 2 << 20 })
        await first.queue.willLeaveForeground()
        let saved = try #require(try await first.database.download(id))

        // A new start of the app: nothing is running, and then iOS reports a part.
        let second = try await makeWorld(server, limit: 0, background: background)
        try await second.database.enqueue(saved)
        let part = background.parts[0]
        try deliver(part, from: server)
        await second.queue.partEnded(part, isOnDisk: true)
        let after = try #require(try await second.database.download(id))
        #expect(after.receivedBytes > saved.receivedBytes)
        try await second.queue.pause(id)
        #expect(background.cancelled == [id])
    }

    @Test func leftoversAreRemoved() async throws {
        let server = try TestServer(size: 1 << 20)
        defer { server.stop() }
        let world = try await makeWorld(server)
        let orphan = folder.appendingPathComponent("a/old.mkv.part"), video = folder.appendingPathComponent("a/keep.mkv")
        try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: orphan)
        try Data([1]).write(to: video)
        try await world.queue.removeLeftovers()
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(FileManager.default.fileExists(atPath: video.path))
    }

    @Test func sortsByQualityThenSizeThenLanguage() {
        func stream(_ name: String, _ details: String, isReady: Bool = true) -> [String: Any] {
            ["name": "[TB\(isReady ? "+" : " download")] Torrentio", "title": "\(name)\n👤 5 💾 \(details)", "url": "https://torrentio.strem.fun/x/\(name)"]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["streams": [
            stream("Movie.1080p.small", "2 GB"), stream("Movie.2160p.big", "60 GB"), stream("Movie.2160p.missing", "3 GB", isReady: false),
            stream("Movie.2160p.small.ITA", "14.1 GB ⚙️ Site\n🇮🇹"), stream("Movie.2160p.small.multi", "14.6 GB ⚙️ Site\nMulti Audio / 🇬🇧 / 🇩🇪"),
            stream("Movie.unknown", "1 GB"), stream("Movie.2160p.nosize", "")
        ]])
        let options = Torrentio.parse(data)
        func names(_ languages: [String]) -> [String] { StreamOption.sorted(options, languages: languages).map { String($0.releaseName.dropFirst(6)) } }
        let rest = ["2160p.big", "2160p.nosize", "2160p.missing", "1080p.small", "unknown"]
        #expect(names(["de", "en"]) == ["2160p.small.multi", "2160p.small.ITA"] + rest)
        #expect(names([]) == ["2160p.small.ITA", "2160p.small.multi"] + rest)
        #expect(StreamOption.groups(StreamOption.sorted(options, languages: [])).map(\.quality) == ["2160p", "1080p", nil])
        #expect(options[4].languages == ["en", "de"])
    }
}
