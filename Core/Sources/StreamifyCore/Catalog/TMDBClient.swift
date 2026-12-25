import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum FeedKind: Hashable, Sendable {
    case trending
    case popular(TitleKind)
    case genre(Genre, TitleKind)

    /// Name used to save the row in the database.
    public var name: String {
        switch self {
        case .trending: return "trending"
        case .popular(let kind): return "popular_\(kind.rawValue)"
        case .genre(let genre, let kind): return "genre_\(genre.rawValue)_\(kind.rawValue)"
        }
    }
}

public enum KeyCheck: Sendable, Equatable {
    case works
    case rejected
    /// Offline or the service is down, so nothing can be said about the key.
    case unknown
}

public struct TitleDetails: Sendable {
    public var title: Title
    public var seasons: [Season]
    /// Seasons that came along in the same request.
    public var episodes: [Int: [Episode]]
    public var similar: [Title]
}

public struct TMDBClient: Sendable {
    /// TMDB lets one request carry up to 20 extra parts.
    static let partsPerRequest = 20

    private let key: @Sendable () -> String
    private let fetch: Fetch

    public init(key: @escaping @Sendable () -> String, fetch: @escaping Fetch = Networking.fetch) {
        self.key = key
        self.fetch = fetch
    }

    public var hasKey: Bool { !key().isEmpty }

    public func check(_ candidate: String) async -> KeyCheck {
        guard let reply = try? await fetch(request("configuration", key: candidate)) else { return .unknown }
        if reply.isOK { return .works }
        return reply.status == 401 ? .rejected : .unknown
    }

    public func feed(_ kind: FeedKind) async throws -> [Title] {
        switch kind {
        case .trending:
            return try await list("trending/all/week", kind: nil)
        case .popular(let kind):
            return try await list("\(kind.path)/popular", kind: kind)
        case .genre(let genre, let kind):
            guard let id = genre.tmdbId(for: kind) else { return [] }
            return try await list("discover/\(kind.path)", kind: kind, query: ["with_genres": String(id), "sort_by": "popularity.desc"])
        }
    }

    public func search(_ text: String) async throws -> [Title] {
        try await list("search/multi", kind: nil, query: ["query": text, "include_adult": "false"])
    }

    /// Everything about a title in one request. For shows that includes the whole season list,
    /// plus the episodes of `season` so the first screen is complete.
    public func details(of tmdbId: Int, kind: TitleKind, season: Int? = nil) async throws -> TitleDetails {
        var parts = ["images", "external_ids", "recommendations"]
        let firstSeason = season ?? 1
        if kind == .show { parts.append("season/\(firstSeason)") }
        let json = try await get("\(kind.path)/\(tmdbId)", query: [
            "append_to_response": parts.joined(separator: ","), "include_image_language": "en,null"
        ])
        return try parseDetails(json, tmdbId: tmdbId, kind: kind)
    }

    /// Episodes for several seasons, 20 seasons per request.
    public func episodes(of tmdbId: Int, seasons: [Int]) async throws -> [Int: [Episode]] {
        let titleId = TitleID.tmdb(tmdbId, kind: .show)
        var result: [Int: [Episode]] = [:]
        var rest = seasons[...]
        while !rest.isEmpty {
            try Task.checkCancellation()
            let batch = Array(rest.prefix(Self.partsPerRequest))
            rest = rest.dropFirst(batch.count)
            let json = try await get("tv/\(tmdbId)", query: ["append_to_response": batch.map { "season/\($0)" }.joined(separator: ",")])
            for number in batch {
                if let part = json["season/\(number)"] as? [String: Any] {
                    result[number] = Self.parseEpisodes(part, titleId: titleId, season: number)
                } else {
                    let single = try await get("tv/\(tmdbId)/season/\(number)", query: [:])
                    result[number] = Self.parseEpisodes(single, titleId: titleId, season: number)
                }
            }
        }
        return result
    }

    private func list(_ path: String, kind: TitleKind?, query: [String: String] = [:]) async throws -> [Title] {
        let json = try await get(path, query: query)
        return Self.parseList(json["results"], kind: kind)
    }

    private func request(_ path: String, key: String, query: [String: String] = [:]) -> URLRequest {
        var parts = URLComponents(string: "https://api.themoviedb.org/3/\(path)")!
        parts.queryItems = (["api_key": key, "language": "en-US"].merging(query) { $1 })
            .sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        return URLRequest(url: parts.url!)
    }

    private func get(_ path: String, query: [String: String]) async throws -> [String: Any] {
        let key = key()
        guard !key.isEmpty else { throw CatalogError.noKey }
        let reply = try await fetch(request(path, key: key, query: query))
        guard reply.isOK else {
            CoreLog.write("TMDB: HTTP \(reply.status) for \(path)")
            throw reply.status == 401 ? CatalogError.badKey : CatalogError.http(reply.status)
        }
        guard let json = try JSONSerialization.jsonObject(with: reply.data) as? [String: Any] else { throw CatalogError.badReply }
        return json
    }
}

public enum CatalogError: Error, Equatable {
    case noKey
    case badKey
    case http(Int)
    case badReply
}

extension TitleKind {
    var path: String { self == .movie ? "movie" : "tv" }
}

extension TMDBClient {
    static func parseList(_ value: Any?, kind: TitleKind?) -> [Title] {
        JSONObject.list(value).compactMap { item in
            let mediaType = item.string("media_type")
            guard let kind = kind ?? (mediaType == "movie" ? .movie : mediaType == "tv" ? .show : nil) else { return nil }
            return parseTitle(item, kind: kind)
        }
    }

    private static func parseTitle(_ item: JSONObject, kind: TitleKind) -> Title? {
        guard let id = item.int("id"), let name = item.string("title", "name") else { return nil }
        let genreIds = (item.raw["genre_ids"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue ?? $0 as? Int }
            ?? item.objects("genres").compactMap { $0.int("id") }
        let release = item.string("release_date", "first_air_date")
        return Title(
            id: TitleID.tmdb(id, kind: kind), kind: kind, tmdbId: id, name: name, overview: item.string("overview") ?? "",
            releaseDate: release?.isEmpty == false ? release : nil, genres: genreIds.compactMap(Genre.name),
            poster: item.string("poster_path"), backdrop: item.string("backdrop_path")
        )
    }

    private func parseDetails(_ json: [String: Any], tmdbId: Int, kind: TitleKind) throws -> TitleDetails {
        guard let item = JSONObject(json), var title = Self.parseTitle(item, kind: kind) else { throw CatalogError.badReply }
        title.runtime = item.int("runtime")
        title.imdbId = JSONObject(json["external_ids"])?.string("imdb_id") ?? item.string("imdb_id")
        if title.imdbId?.hasPrefix("tt") != true { title.imdbId = nil }
        title.isEnded = kind == .movie || ["Ended", "Canceled"].contains(item.string("status") ?? "")
        let logos = JSONObject(json["images"])?.objects("logos") ?? []
        // SVG logos can't be drawn by UIImage.
        title.logo = logos.compactMap { $0.string("file_path") }.first { !$0.hasSuffix(".svg") }

        let posters = JSONObject(json["images"])?.objects("posters") ?? []
        title.cover = posters.first { $0.string("iso_639_1") == nil }?.string("file_path")

        var seasons: [Season] = []
        var episodes: [Int: [Episode]] = [:]
        for season in item.objects("seasons") {
            guard let number = season.int("season_number") else { continue }
            let count = season.int("episode_count") ?? 0
            guard count > 0 else { continue }
            seasons.append(Season(titleId: title.id, number: number, name: season.string("name"), poster: season.string("poster_path"), episodeCount: count))
            if let part = json["season/\(number)"] as? [String: Any] {
                episodes[number] = Self.parseEpisodes(part, titleId: title.id, season: number)
            }
        }
        let similar = Self.parseList(JSONObject(json["recommendations"])?.raw["results"], kind: kind)
        return TitleDetails(title: title, seasons: seasons, episodes: episodes, similar: similar)
    }

    static func parseEpisodes(_ json: [String: Any], titleId: String, season: Int) -> [Episode] {
        JSONObject.list(json["episodes"]).compactMap { item in
            guard let number = item.int("episode_number") else { return nil }
            return Episode(
                titleId: titleId, season: season, number: number, name: item.string("name") ?? "",
                overview: item.string("overview") ?? "", still: item.string("still_path"),
                runtime: item.int("runtime"), airDate: item.string("air_date")
            )
        }
    }
}
