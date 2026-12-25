import Foundation
import Testing
@testable import StreamifyCore

@Suite struct OldDataImporterTests {
    let day = 86_400.0

    /// A library like a real 1.x one: a show stuck with one episode, a movie, a custom title and one HLS download.
    func realistic(_ format: OldData.Format) throws -> OldData {
        let old = try OldData()
        try old.write([
            ["i": "tmdb_tv_1396", "fp": "tmdb_tv_1396", "da": 800_000_000.0],
            ["i": "tmdb_movie_27205", "fp": "tmdb_movie_27205", "da": 800_100_000.0],
            ["i": "My Home Video", "fp": "My%20Home%20Video", "da": 700_000_000.0],
            ["i": "tmdb_movie_9", "fp": "tmdb_movie_9", "da": 600_000_000.0]
        ], to: "library", as: format)
        try old.write([
            "i": "tmdb_tv_1396", "t": "Breaking Bad", "d": "Chemistry.", "tp": "series", "g": ["Drama"], "tm": 1396,
            "pt": "https://image.tmdb.org/t/p/w342/poster.jpg", "th": "thumbnail.jpg",
            "ep": [[
                "s": 2, "e": 4, "t": "Down", "d": "", "lf": "episode_4_1080p_ab12cd34.mkv", "in": 10.0, "ir": 30.0, "en": 2800.0,
                "vq": [["qi": "q", "n": "1080p", "bw": 1.0, "hd": false, "ls": "episode_4_1080p_ab12cd34.mkv", "r": "1920x1080"]],
                "st": [["l": "English", "s": "ep4_subtitle_en.vtt", "ti": "t1", "li": "en"], ["l": "French", "s": "https://x/y.vtt", "ti": "t2", "li": "fr"]]
            ]]
        ], to: "Content/tmdb_tv_1396/metadata", as: format)
        try old.touch("Content/tmdb_tv_1396/thumbnail.jpg")
        try old.touch("Content/tmdb_tv_1396/season_2_episode_4/episode_4_1080p_ab12cd34.mkv", bytes: 5000)
        try old.touch("Content/tmdb_tv_1396/season_2_episode_4/ep4_subtitle_en.vtt")
        try old.write([
            ["si": 2, "ei": 3, "ts": 2700.0, "du": 2800.0, "lw": 800_000_000.0, "iw": true],
            ["si": 2, "ei": 4, "ts": 600.5, "du": 2800.0, "lw": 800_000_000.0 + day]
        ], to: "Content/tmdb_tv_1396/progress", as: format)

        try old.write([
            "i": "tmdb_movie_27205", "t": "Inception", "d": "Dreams.", "tp": "movie", "ge": "Sci-Fi", "tm": 27205,
            "vq": [["qi": "q", "n": "2160p", "bw": 2.0, "hd": true, "ls": "inception.mkv"]]
        ], to: "Content/tmdb_movie_27205/metadata", as: format)
        try old.touch("Content/tmdb_movie_27205/inception.mkv", bytes: 9000)
        try old.write([["ts": 100.0, "du": 8880.0, "lw": 800_200_000.0]], to: "Content/tmdb_movie_27205/progress", as: format)

        try old.write(["i": "My Home Video", "t": "Holiday", "d": "", "tp": "movie"], to: "Content/My%20Home%20Video/metadata", as: format)
        try old.touch("Content/My%20Home%20Video/holiday.mp4")

        try old.write([
            "i": "tmdb_movie_9", "t": "Old HLS", "d": "", "tp": "movie", "tm": 9,
            "vq": [["qi": "q", "n": "1080p", "bw": 2.0, "hd": false, "ls": "video_1080p_x/video.m3u8"]],
            "at": [["l": "English", "s": "audio_en.mp3", "ti": "a", "li": "en"]]
        ], to: "Content/tmdb_movie_9/metadata", as: format)
        try old.touch("Content/tmdb_movie_9/video_1080p_x/video.m3u8")
        try old.touch("Content/tmdb_movie_9/audio_en.mp3")
        return old
    }

    @Test(arguments: [OldData.Format.json, .zlib, .gz, .sizePrefixed])
    func everyFormat(_ format: OldData.Format) async throws {
        let old = try realistic(format)
        let before = old.snapshot()
        let db = try AppDatabase.inMemory()
        let report = try #require(try await OldDataImporter(documents: old.documents, database: db).run())

        #expect(report.titles == 4)
        #expect(report.progress == 3)
        #expect(report.files == 4)
        #expect(try await db.list().map(\.name) == ["Inception", "Breaking Bad", "Holiday", "Old HLS"])

        let ref = MediaRef(titleId: "tmdb_tv_1396", season: 2, episode: 4)
        let files = try await db.files(for: ref)
        #expect(Set(files.map(\.path)) == ["tmdb_tv_1396/season_2_episode_4/episode_4_1080p_ab12cd34.mkv", "tmdb_tv_1396/season_2_episode_4/ep4_subtitle_en.vtt"])
        #expect(files.first { $0.kind == .video }?.size == 5000)
        #expect(files.first { $0.kind == .video }?.resolution == "1920x1080")
        #expect(try await db.timing(for: ref)?.introEnd == 40)
        #expect(try await db.progress(for: ref)?.position == 600.5)
        #expect(try await db.files(for: MediaRef(titleId: "tmdb_movie_27205")).first?.isHDR == true)

        let show = try #require(try await db.title("tmdb_tv_1396"))
        #expect(show.poster == "/poster.jpg")
        #expect(show.backdrop == "tmdb_tv_1396/thumbnail.jpg")
        #expect(old.snapshot() == before)
    }

    /// The 1.x bug: one saved episode made the whole show look complete.
    @Test func showWithOneEpisodeIsNotComplete() async throws {
        let old = try realistic(.zlib)
        let db = try AppDatabase.inMemory()
        _ = try await OldDataImporter(documents: old.documents, database: db).run()
        #expect(try await db.title("tmdb_tv_1396")?.detailsLoadedAt == nil)
        #expect(try await db.missingSeasons(of: "tmdb_tv_1396") == [2])
        #expect(try await db.title("My Home Video")?.detailsLoadedAt != nil)
    }

    @Test func segmentDownloadsAreLeftOut() async throws {
        let old = try realistic(.zlib)
        let db = try AppDatabase.inMemory()
        let report = try #require(try await OldDataImporter(documents: old.documents, database: db).run())
        #expect(try await db.files(for: MediaRef(titleId: "tmdb_movie_9")).isEmpty)
        #expect(report.skipped.contains { $0.contains("old segment format") })
        #expect(FileManager.default.fileExists(atPath: old.content.appendingPathComponent("tmdb_movie_9/video_1080p_x/video.m3u8").path))
    }

    @Test func continueWatchingOrder() async throws {
        let old = try realistic(.zlib)
        let db = try AppDatabase.inMemory()
        _ = try await OldDataImporter(documents: old.documents, database: db).run()
        let items = try await db.continueWatching()
        #expect(items.map(\.title.name) == ["Inception", "Breaking Bad"])
        #expect(items.last?.episode?.name == "Down")
    }

    @Test func runsOnlyOnce() async throws {
        let old = try realistic(.zlib)
        let db = try AppDatabase.inMemory()
        let importer = OldDataImporter(documents: old.documents, database: db)
        #expect(try await importer.run() != nil)
        try await db.removeFromList("tmdb_movie_27205")
        #expect(try await importer.run() == nil)
        #expect(try await db.list().count == 3)
    }

    @Test func nothingToImport() async throws {
        let old = try OldData()
        let db = try AppDatabase.inMemory()
        #expect(try await OldDataImporter(documents: old.documents, database: db).run() == nil)
        #expect(try await db.list().isEmpty)
    }

    @Test func damagedIndexIsRebuiltFromFolders() async throws {
        let old = try realistic(.zlib)
        try old.write(Data([0x78, 0xDA, 1, 2, 3, 4, 5, 6, 7]), to: "library.json.zlib")
        let db = try AppDatabase.inMemory()
        let report = try #require(try await OldDataImporter(documents: old.documents, database: db).run())
        #expect(report.rebuiltFromFolders)
        #expect(report.titles == 4)
        #expect(try await db.progress(for: MediaRef(titleId: "tmdb_movie_27205"))?.position == 100)
    }

    @Test func damagedIndexWithNoFoldersChangesNothing() async throws {
        let old = try OldData()
        try old.write(Data("not json".utf8), to: "library.json")
        let db = try AppDatabase.inMemory()
        await #expect(throws: OldImportError.unreadable("library")) {
            _ = try await OldDataImporter(documents: old.documents, database: db).run()
        }
        // It may try again next time, because nothing was marked as done.
        try old.write([["i": "tmdb_movie_1", "fp": "tmdb_movie_1", "da": 1.0]], to: "library", as: .json)
        #expect(try await OldDataImporter(documents: old.documents, database: db).run()?.titles == 1)
    }

    @Test func damagedProgressAndMissingMetadataOnlyLoseThemselves() async throws {
        let old = try realistic(.json)
        try old.write(Data("oops".utf8), to: "Content/tmdb_movie_27205/progress.json")
        try FileManager.default.removeItem(at: old.content.appendingPathComponent("tmdb_tv_1396/metadata.json"))
        let db = try AppDatabase.inMemory()
        let report = try #require(try await OldDataImporter(documents: old.documents, database: db).run())
        #expect(report.titles == 4)
        #expect(report.progress == 2)
        // The show is still known by its TMDB number, so its details can be fetched again.
        #expect(try await db.title("tmdb_tv_1396")?.tmdbId == 1396)
        #expect(report.skipped.contains { $0.contains("progress file is damaged") })
    }

    @Test func longFieldNamesFromTheFirstVersions() async throws {
        let old = try OldData()
        try old.write([["id": "tmdb_tv_5", "folderPath": "tmdb_tv_5", "dateAdded": 5.0]], to: "library", as: .json)
        try old.write([
            "id": "tmdb_tv_5", "title": "Old Show", "description": "x", "type": "series", "tmdb_id": 5,
            "seasons": [["season": 1, "title": "One", "episodes": [["season": 1, "episode": 1, "title": "Pilot", "local_file": "episode_1.mp4"]]]]
        ], to: "Content/tmdb_tv_5/metadata", as: .json)
        try old.touch("Content/tmdb_tv_5/episode_1.mp4")
        try old.write([["contentId": "tmdb_tv_5", "episodeIndex": 1, "timestamp": 5.0, "duration": 10.0, "lastWatched": 9.0]], to: "Content/tmdb_tv_5/progress", as: .json)
        let db = try AppDatabase.inMemory()
        _ = try await OldDataImporter(documents: old.documents, database: db).run()
        let ref = MediaRef(titleId: "tmdb_tv_5", season: 1, episode: 1)
        #expect(try await db.files(for: ref).first?.path == "tmdb_tv_5/episode_1.mp4")
        #expect(try await db.progress(for: ref)?.fraction == 0.5)
        #expect(try await db.seasons(of: "tmdb_tv_5").first?.name == "One")
    }

    @Test func customTitleWithTMDBMatchGetsItsNewId() async throws {
        let old = try OldData()
        try old.write([["i": "my-dune", "fp": "my-dune", "da": 5.0]], to: "library")
        try old.write(["i": "src", "n": "Mine", "m": [["i": "my-dune", "t": "Dune", "d": "", "tp": "movie", "tm": 438631]]], to: "Sources/src")
        try old.write([["ts": 50.0, "du": 100.0, "lw": 9.0]], to: "Content/my-dune/progress")
        let db = try AppDatabase.inMemory()
        _ = try await OldDataImporter(documents: old.documents, database: db).run()
        #expect(try await db.list().map(\.id) == ["tmdb_movie_438631"])
        #expect(try await db.progress(for: MediaRef(titleId: "tmdb_movie_438631"))?.fraction == 0.5)
        #expect(try await db.title("tmdb_movie_438631")?.folder == "my-dune")
    }

    @Test func unfinishedDownloads() async throws {
        let old = try realistic(.zlib)
        let hash = String(repeating: "a1", count: 20)
        try old.write([
            ["i": "11111111-2222", "ci": "tmdb_tv_1396_ep5", "ei": 5, "si": 2, "vu": "https://torrentio.strem.fun/resolve/torbox/KEY/\(hash)/null/3/Show.S02E05.mkv", "qn": "1080p", "s": "paused", "sn": "Torrentio", "da": 1.0, "ti": 1396],
            ["i": "33333333", "ci": "tmdb_movie_27205", "vu": "https://x/v.m3u8", "hs": true, "s": "Paused", "sn": "VidLove", "da": 2.0],
            ["i": "44444444", "ci": "My Home Video", "vu": "https://x/v.m3u8", "hs": true, "s": "failed", "da": 2.0],
            ["i": "55555555", "ci": "tmdb_movie_27205", "vu": "https://x/v.mkv", "s": "completed", "da": 2.0]
        ], to: "downloads")
        let db = try AppDatabase.inMemory()
        let report = try #require(try await OldDataImporter(documents: old.documents, database: db).run())
        #expect(report.downloads == 2)
        let show = try #require(try await db.download("11111111-2222"))
        #expect(show.key == "tmdb_tv_1396/s2e5")
        #expect(show.state == .paused)
        #expect(show.url == nil)
        #expect(show.stream == StreamIdentity(infoHash: hash, fileIndex: 3, fileName: "Show.S02E05.mkv", quality: "1080p"))
        #expect(show.path == "tmdb_tv_1396/season_2_episode_5/1080p_11111111.mkv")
    }
}
