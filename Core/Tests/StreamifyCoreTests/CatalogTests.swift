import Foundation
import Testing
@testable import StreamifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Answers like TMDB for one show with many seasons.
final class FakeTMDB: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [URLComponents] = []
    let seasonCount: Int
    let episodesPerSeason = 10
    var isOffline = false
    /// Pretends the appended seasons were ignored.
    var ignoresSeasonParts = false

    init(seasons: Int) { seasonCount = seasons }

    var requests: [URLComponents] { lock.withLock { log } }

    func client(key: String = "k") -> TMDBClient { TMDBClient(key: { key }, fetch: { try self.answer($0) }) }

    func season(_ number: Int) -> [String: Any] {
        ["season_number": number, "episodes": (1...episodesPerSeason).map { ["episode_number": $0, "name": "S\(number)E\($0)", "overview": "", "runtime": 42] as [String: Any] }]
    }

    private func answer(_ request: URLRequest) throws -> HTTPReply {
        let parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        lock.withLock { log.append(parts) }
        if isOffline { throw URLError(.notConnectedToInternet) }
        func query(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
        guard query("api_key") == "k" else { return HTTPReply(status: 401, data: Data("{}".utf8)) }

        var json: [String: Any] = [:]
        let path = parts.path.replacingOccurrences(of: "/3/", with: "")
        if path.hasPrefix("tv/7/season/") {
            json = season(Int(path.split(separator: "/").last!)!)
        } else if path == "tv/7" {
            json = [
                "id": 7, "name": "Long Show", "overview": "Goes on.", "status": "Returning Series", "first_air_date": "1999-01-01",
                "genres": [["id": 18, "name": "Drama"]],
                "seasons": (0...seasonCount).map { ["season_number": $0, "name": $0 == 0 ? "Specials" : "Season \($0)", "episode_count": episodesPerSeason] as [String: Any] }
            ]
            let extra = (query("append_to_response") ?? "").split(separator: ",").map(String.init)
            #expect(extra.count <= 20)
            for part in extra {
                if part == "external_ids" { json[part] = ["imdb_id": "tt0000007"] }
                if part == "images" { json[part] = ["logos": [["file_path": "/logo.svg"], ["file_path": "/logo.png"]], "posters": [["file_path": "/text.jpg", "iso_639_1": "en"], ["file_path": "/plain.jpg", "iso_639_1": NSNull()]]] }
                if part == "recommendations" { json[part] = ["results": [["id": 8, "name": "Similar", "genre_ids": [35]]]] }
                if part.hasPrefix("season/"), !ignoresSeasonParts { json[part] = season(Int(part.dropFirst(7))!) }
            }
        } else if path == "trending/all/week" {
            json = ["results": [
                ["id": 7, "media_type": "tv", "name": "Long Show", "poster_path": "/p.jpg", "genre_ids": [18]],
                ["id": 5, "media_type": "movie", "title": "A Movie", "release_date": "2024-05-01", "genre_ids": [28, 878]],
                ["id": 6, "media_type": "person", "name": "Someone"]
            ]]
        } else if path == "configuration" {
            json = ["images": [:] as [String: Any]]
        } else {
            return HTTPReply(status: 404, data: Data("{}".utf8))
        }
        return HTTPReply(status: 200, data: try JSONSerialization.data(withJSONObject: json))
    }
}

@Suite struct CatalogTests {
    let show = Title(id: "tmdb_tv_7", kind: .show, tmdbId: 7, name: "Long Show")

    @Test func longShowNeedsFewRequests() async throws {
        let tmdb = FakeTMDB(seasons: 45)
        let db = try AppDatabase.inMemory()
        let catalog = Catalog(database: db, client: tmdb.client())
        try await catalog.open(show)

        // The full season list and season 1 are there as soon as open() returns.
        #expect(try await db.seasons(of: show.id).count == 46)
        #expect(try await db.seasons(of: show.id).last?.displayName == "Specials")
        #expect(try await db.episodes(of: show.id, season: 1).count == 10)

        await catalog.waitUntilFilled(show.id)
        #expect(try await db.missingSeasons(of: show.id).isEmpty)
        #expect(try await db.episodes(of: show.id, season: 45).count == 10)
        // 45 seasons left, 20 at a time.
        #expect(tmdb.requests.count == 1 + 3)
        let saved = try #require(try await db.title(show.id))
        #expect(saved.logo == "/logo.png")
        #expect(saved.imdbId == "tt0000007")
        #expect(saved.cover == "/plain.jpg")
        #expect(!saved.isEnded)
        #expect(try await db.feed(Catalog.similarFeed(for: show.id)).titles.map(\.name) == ["Similar"])
    }

    @Test func opensAtTheRequestedSeason() async throws {
        let tmdb = FakeTMDB(seasons: 30)
        let db = try AppDatabase.inMemory()
        try await Catalog(database: db, client: tmdb.client()).open(show, season: 23)
        let first = tmdb.requests[0].queryItems?.first { $0.name == "append_to_response" }?.value
        #expect(first?.contains("season/23") == true)
        #expect(try await db.episodes(of: show.id, season: 23).count == 10)
    }

    /// The 1.x bug: adding a show early, or downloading one episode, left it with a single season forever.
    @Test func addingEarlyStillEndsWithEverySeason() async throws {
        let tmdb = FakeTMDB(seasons: 12)
        tmdb.isOffline = true
        let db = try AppDatabase.inMemory()
        let catalog = Catalog(database: db, client: tmdb.client())
        try await db.addToList(show)
        #expect(try await db.list().map(\.id) == [show.id])
        try await db.writer.write { try Episode(titleId: "tmdb_tv_7", season: 1, number: 3, name: "Downloaded").insert($0) }
        await #expect(throws: (any Error).self) { try await catalog.open(self.show) }

        tmdb.isOffline = false
        try await catalog.open(show)
        await catalog.waitUntilFilled(show.id)
        #expect(try await db.seasons(of: show.id).count == 13)
        #expect(try await db.missingSeasons(of: show.id).isEmpty)
        #expect(try await db.episodes(of: show.id, season: 1).count == 10)
    }

    @Test func fallsBackToSingleSeasonRequests() async throws {
        let tmdb = FakeTMDB(seasons: 3)
        tmdb.ignoresSeasonParts = true
        let db = try AppDatabase.inMemory()
        let catalog = Catalog(database: db, client: tmdb.client())
        try await catalog.open(show)
        await catalog.waitUntilFilled(show.id)
        #expect(try await db.missingSeasons(of: show.id).isEmpty)
    }

    @Test func newEpisodesReopenOnlyThatSeason() async throws {
        let db = try AppDatabase.inMemory()
        let list = [Season(titleId: show.id, number: 1, episodeCount: 1), Season(titleId: show.id, number: 2, episodeCount: 1)]
        let one = Episode(titleId: show.id, season: 1, number: 1), two = Episode(titleId: show.id, season: 2, number: 1)
        try await db.saveDetails(show, seasons: list, episodes: [1: [one], 2: [two]])
        #expect(try await db.missingSeasons(of: show.id).isEmpty)
        var longer = list
        longer[1].episodeCount = 2
        try await db.saveDetails(show, seasons: longer)
        #expect(try await db.missingSeasons(of: show.id) == [2])
    }

    @Test func freshDetailsAreNotFetchedAgain() async throws {
        let tmdb = FakeTMDB(seasons: 2)
        let db = try AppDatabase.inMemory()
        let catalog = Catalog(database: db, client: tmdb.client())
        try await catalog.open(show)
        await catalog.waitUntilFilled(show.id)
        let count = tmdb.requests.count
        try await catalog.open(show)
        await catalog.waitUntilFilled(show.id)
        #expect(tmdb.requests.count == count)
    }

    @Test func feedsAreSavedAndReused() async throws {
        let tmdb = FakeTMDB(seasons: 1)
        let db = try AppDatabase.inMemory()
        let catalog = Catalog(database: db, client: tmdb.client())
        try await catalog.refreshFeeds([.trending])
        let row = try await db.feed("trending")
        #expect(row.titles.map(\.id) == ["tmdb_tv_7", "tmdb_movie_5"])
        #expect(row.titles[1].genres == ["Action", "Sci-Fi"])
        #expect(row.titles[1].year == "2024")
        try await catalog.refreshFeeds([.trending])
        #expect(tmdb.requests.count == 1)
    }

    @Test func keyCheck() async {
        let tmdb = FakeTMDB(seasons: 1)
        #expect(await tmdb.client().check("k") == .works)
        #expect(await tmdb.client().check("wrong") == .rejected)
        tmdb.isOffline = true
        #expect(await tmdb.client().check("k") == .unknown)
    }

    @Test func hiddenTitlesComeBackWhenWatched() async throws {
        let db = try AppDatabase.inMemory()
        try await db.saveDetails(show, seasons: [Season(titleId: show.id, number: 1, episodeCount: 2)], episodes: [1: (1...2).map { Episode(titleId: show.id, season: 1, number: $0) }])
        #expect(try await db.upNext(in: show.id)?.number == 1)
        let ref = MediaRef(titleId: show.id, season: 1, episode: 1)
        try await db.saveProgress(Progress(ref: ref, position: 5, duration: 10, watchedAt: Date(timeIntervalSince1970: 1000)))
        #expect(try await db.continueWatching().count == 1)
        try await db.hideFromContinueWatching(show.id, now: Date(timeIntervalSince1970: 2000))
        #expect(try await db.continueWatching().isEmpty)
        #expect(try await db.progress(for: ref)?.position == 5)
        try await db.saveProgress(Progress(ref: ref, position: 6, duration: 10, watchedAt: Date(timeIntervalSince1970: 3000)))
        #expect(try await db.continueWatching().count == 1)
        try await db.setFinished(true, for: ref)
        #expect(try await db.upNext(in: show.id)?.number == 2)
    }

    @Test func nextEpisodeCrossesSeasons() async throws {
        let db = try AppDatabase.inMemory()
        let seasons = (0...2).map { Season(titleId: show.id, number: $0, episodeCount: 2) }
        let episodes = Dictionary(uniqueKeysWithValues: (0...2).map { s in (s, (1...2).map { Episode(titleId: show.id, season: s, number: $0) }) })
        try await db.saveDetails(show, seasons: seasons, episodes: episodes)
        #expect(try await db.nextEpisode(after: MediaRef(titleId: show.id, season: 1, episode: 1))?.ref.episodeLabel == "S1 E2")
        #expect(try await db.nextEpisode(after: MediaRef(titleId: show.id, season: 1, episode: 2))?.ref.episodeLabel == "S2 E1")
        #expect(try await db.nextEpisode(after: MediaRef(titleId: show.id, season: 2, episode: 2)) == nil)
        // Specials never run on into season 1.
        #expect(try await db.nextEpisode(after: MediaRef(titleId: show.id, season: 0, episode: 2)) == nil)

        try await db.saveProgress(Progress(ref: MediaRef(titleId: show.id, season: 1, episode: 2), position: 90, duration: 100, isFinished: true))
        #expect(try await db.continueWatching().first?.episode?.ref.episodeLabel == "S2 E1")
    }
}
