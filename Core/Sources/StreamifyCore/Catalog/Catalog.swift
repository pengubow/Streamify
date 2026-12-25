import Foundation

/// Keeps titles, seasons and Home rows in the database up to date.
/// Screens watch the database, so nothing here returns data to them directly.
public actor Catalog {
    private let database: AppDatabase
    private let client: TMDBClient
    private var filling: [String: Task<Void, Never>] = [:]
    private var opening: [String: Task<Void, Error>] = [:]

    public init(database: AppDatabase, client: TMDBClient) {
        self.database = database
        self.client = client
    }

    private static let feedAge: TimeInterval = 6 * 3600
    private static let airingAge: TimeInterval = 24 * 3600
    private static let endedAge: TimeInterval = 30 * 24 * 3600

    /// Refreshes the rows that are old. Saved rows stay on screen until the new ones arrive.
    public func refreshFeeds(_ kinds: [FeedKind], force: Bool = false) async throws {
        guard client.hasKey else { throw CatalogError.noKey }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for kind in kinds {
                group.addTask { [database, client] in
                    let saved = try await database.feed(kind.name).loadedAt
                    if !force, let saved, Date().timeIntervalSince(saved) < Self.feedAge { return }
                    let titles = try await client.feed(kind)
                    if !titles.isEmpty { try await database.saveFeed(kind.name, titles: titles) }
                }
            }
            try await group.waitForAll()
        }
    }

    public func search(_ text: String) async throws -> [Title] {
        try await client.search(text)
    }

    public static func similarFeed(for titleId: String) -> String { "similar_\(titleId)" }

    /// Makes sure a title is complete. `season` is the one about to be shown, so it comes first;
    /// the rest of a long show fills in afterwards without anyone waiting for it.
    public func open(_ title: Title, season: Int? = nil) async throws {
        if let running = opening[title.id] { return try await running.value }
        let task = Task { try await self.load(title, season: season) }
        opening[title.id] = task
        defer { opening[title.id] = nil }
        try await task.value
    }

    private func load(_ title: Title, season: Int?) async throws {
        try await loadDetails(of: title, season: season)
        guard let tmdbId = title.tmdbId else { return }
        if let season { try await loadSeason(season, of: title.id) }
        fillMissingSeasons(of: title.id, tmdbId: tmdbId)
    }

    /// Gets the logo, pictures and texts without the rest of a show's episodes. Does nothing when they are still fresh.
    public func loadDetails(of title: Title, season: Int? = nil) async throws {
        try await database.saveSummaries([title])
        guard let tmdbId = title.tmdbId, let saved = try await database.title(title.id) else { return }
        let age = saved.detailsLoadedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if age > (saved.isEnded ? Self.endedAge : Self.airingAge) {
            do {
                let details = try await client.details(of: tmdbId, kind: title.kind, season: season)
                try await database.saveDetails(details.title, seasons: details.seasons, episodes: details.episodes)
                if !details.similar.isEmpty {
                    try await database.saveFeed(Self.similarFeed(for: title.id), titles: details.similar)
                }
            } catch {
                // Old details are still useful when offline.
                if saved.detailsLoadedAt == nil { throw error }
            }
        }
    }

    /// Loads one season now, for when it is picked before the background filling got to it.
    public func loadSeason(_ number: Int, of titleId: String) async throws {
        guard let tmdbId = TitleID.parse(titleId)?.tmdbId,
              try await database.missingSeasons(of: titleId).contains(number) else { return }
        let episodes = try await client.episodes(of: tmdbId, seasons: [number])
        try await database.saveSeasons(episodes, of: titleId)
    }

    private func fillMissingSeasons(of titleId: String, tmdbId: Int) {
        guard filling[titleId] == nil else { return }
        filling[titleId] = Task(priority: .utility) {
            defer { filling[titleId] = nil }
            do {
                let missing = try await database.missingSeasons(of: titleId)
                guard !missing.isEmpty else { return }
                let episodes = try await client.episodes(of: tmdbId, seasons: missing)
                try await database.saveSeasons(episodes, of: titleId)
            } catch {
                // What's missing stays marked as missing and is tried again next time.
                CoreLog.write("Catalog: could not fill seasons of \(titleId): \(error)")
            }
        }
    }

    /// Waits for background filling. Playing the next episode needs it, and so do the tests.
    public func waitUntilFilled(_ titleId: String) async {
        await filling[titleId]?.value
    }

    /// Saving the title is all this needs, so it works before anything else has loaded.
    public func addToList(_ title: Title) async throws {
        try await database.addToList(title)
        Task(priority: .utility) { try? await self.open(title) }
    }

    /// The IMDb number that stream services ask for.
    public func imdbId(for titleId: String) async throws -> String? {
        if let saved = try await database.title(titleId)?.imdbId { return saved }
        guard let parsed = TitleID.parse(titleId) else { return nil }
        let details = try await client.details(of: parsed.tmdbId, kind: parsed.kind)
        try await database.saveDetails(details.title, seasons: details.seasons, episodes: details.episodes)
        return details.title.imdbId
    }
}
