import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Gets the times of the intro and the credits of an episode.
public struct IntroDB: Sendable {
    private let database: AppDatabase
    private let catalog: Catalog
    private let fetch: Fetch
    private static let retryAge: TimeInterval = 7 * 24 * 3600

    public init(database: AppDatabase, catalog: Catalog, fetch: @escaping Fetch = Networking.fetch) {
        self.database = database
        self.catalog = catalog
        self.fetch = fetch
    }

    /// Returns what is known, asking the service only for what is missing.
    public func timing(for ref: MediaRef) async -> Timing? {
        let saved = try? await database.timing(for: ref)
        let isComplete = saved?.introEnd != nil && saved?.creditsStart != nil
        let isRecent = saved?.loadedAt.map { Date().timeIntervalSince($0) < Self.retryAge } ?? false
        guard !isComplete, !isRecent, let season = ref.season, let episode = ref.episode,
              let imdbId = try? await catalog.imdbId(for: ref.titleId) else { return saved }

        var address = URLComponents(string: "https://api.introdb.app/segments")!
        address.queryItems = [
            URLQueryItem(name: "imdb_id", value: imdbId), URLQueryItem(name: "season", value: String(season)),
            URLQueryItem(name: "episode", value: String(episode))
        ]
        var request = URLRequest(url: address.url!)
        request.timeoutInterval = 10
        guard let reply = try? await fetch(request), reply.isOK || reply.status == 404 else { return saved }
        var timing = Self.parse(reply.data, ref: ref)
        timing.introStart = saved?.introStart ?? timing.introStart
        timing.introEnd = saved?.introEnd ?? timing.introEnd
        timing.creditsStart = saved?.creditsStart ?? timing.creditsStart
        timing.loadedAt = Date()
        try? await database.saveTiming(timing)
        return timing
    }

    static func parse(_ data: Data, ref: MediaRef) -> Timing {
        let json = JSONObject(try? JSONSerialization.jsonObject(with: data))
        func seconds(_ part: String, _ edge: String) -> Double? {
            let segment = JSONObject(json?.raw[part])
            let value = segment?.number("\(edge)_ms").map { $0 / 1000 } ?? segment?.number("\(edge)_sec")
            return value.flatMap { $0 >= 0 ? $0 : nil }
        }
        var timing = Timing(ref: ref, creditsStart: seconds("outro", "start"))
        if let start = seconds("intro", "start"), let end = seconds("intro", "end"), end > start {
            timing.introStart = start
            timing.introEnd = end
        }
        return timing
    }
}
