import Foundation
internal import GRDB

public struct ContinueItem: Hashable, Sendable, Identifiable {
    public let title: Title
    public let progress: Progress
    public let episode: Episode?
    public var id: String { title.id }
}

public struct FeedRow: Hashable, Sendable {
    public let name: String
    public let titles: [Title]
    public let loadedAt: Date?
}

// Titles, seasons and episodes.
extension AppDatabase {
    public func title(_ id: String) async throws -> Title? {
        try await writer.read { try Title.fetchOne($0, key: id) }
    }

    public func seasons(of titleId: String) async throws -> [Season] {
        try await writer.read { try Queries.seasons($0, titleId: titleId) }
    }

    public func episodes(of titleId: String, season: Int) async throws -> [Episode] {
        try await writer.read { try Queries.episodes($0, titleId: titleId, season: season) }
    }

    /// Saves what a list or search result knows, without losing details fetched earlier.
    public func saveSummaries(_ titles: [Title]) async throws {
        try await writer.write { db in
            for title in titles { try Queries.saveSummary(db, title) }
        }
    }

    /// Saves the full details of a title together with its season list.
    /// Seasons that were already loaded stay loaded unless their episode count changed.
    public func saveDetails(_ title: Title, seasons: [Season], episodes: [Int: [Episode]] = [:], now: Date = Date()) async throws {
        try await writer.write { db in
            var updated = title
            if let old = try Title.fetchOne(db, key: title.id) {
                updated.folder = old.folder
                updated.logo = title.logo ?? old.logo
                updated.cover = title.cover ?? old.cover
                updated.imdbId = title.imdbId ?? old.imdbId
            }
            updated.detailsLoadedAt = now
            updated.touchedAt = now
            try updated.save(db)

            for season in seasons {
                var row = season
                if let old = try Queries.season(db, titleId: title.id, number: season.number),
                   old.episodeCount == season.episodeCount {
                    row.loadedAt = old.loadedAt
                }
                try row.save(db)
            }
            for (number, list) in episodes {
                try Queries.saveSeason(db, titleId: title.id, number: number, episodes: list, now: now)
            }
        }
    }

    public func saveSeasons(_ episodes: [Int: [Episode]], of titleId: String, now: Date = Date()) async throws {
        try await writer.write { db in
            for (number, list) in episodes {
                try Queries.saveSeason(db, titleId: titleId, number: number, episodes: list, now: now)
            }
        }
    }

    /// Seasons whose episodes have not all been fetched yet.
    public func missingSeasons(of titleId: String) async throws -> [Int] {
        try await writer.read { db in
            try Int.fetchAll(db, sql: "SELECT number FROM season WHERE titleId = ? AND loadedAt IS NULL ORDER BY number", arguments: [titleId])
        }
    }

    /// The episode the Play button should start: the one being watched, the one after it, or the first.
    public func upNext(in titleId: String) async throws -> Episode? {
        try await writer.read { db in
            let last = try Progress.filter(Column("titleId") == titleId).order(Column("watchedAt").desc).fetchOne(db)
            if let last {
                if !last.isFinished, let episode = try Queries.episode(db, ref: last.ref) { return episode }
                if let next = try Queries.nextEpisode(db, after: last.ref) { return next }
            }
            return try Episode.fetchOne(db, sql: "SELECT * FROM episode WHERE titleId = ? AND season > 0 ORDER BY season, number LIMIT 1", arguments: [titleId])
        }
    }

    public func nextEpisode(after ref: MediaRef) async throws -> Episode? {
        try await writer.read { try Queries.nextEpisode($0, after: ref) }
    }

    /// Forgets titles that only passed through a list and have not been seen for a while.
    public func removeUnusedTitles(olderThan date: Date) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                DELETE FROM title WHERE touchedAt < ?
                AND id NOT IN (SELECT titleId FROM listItem)
                AND id NOT IN (SELECT titleId FROM progress)
                AND id NOT IN (SELECT titleId FROM file)
                AND id NOT IN (SELECT titleId FROM download)
                AND id NOT IN (SELECT titleId FROM feedItem)
                """, arguments: [date])
        }
    }
}

// My List, progress and saved Home rows.
extension AppDatabase {
    public func addToList(_ title: Title, at date: Date = Date()) async throws {
        try await writer.write { db in
            try Queries.saveSummary(db, title)
            if try !ListItem.exists(db, key: title.id) {
                try ListItem(titleId: title.id, addedAt: date).insert(db)
            }
        }
    }

    public func removeFromList(_ titleId: String) async throws {
        _ = try await writer.write { try ListItem.deleteOne($0, key: titleId) }
    }

    public func list() async throws -> [Title] {
        try await writer.read { try Queries.list($0) }
    }

    public func progress(for ref: MediaRef) async throws -> Progress? {
        try await writer.read { try Progress.fetchOne($0, key: ref.key) }
    }

    public func progress(ofTitle titleId: String) async throws -> [Progress] {
        try await writer.read { try Progress.filter(Column("titleId") == titleId).order(Column("watchedAt").desc).fetchAll($0) }
    }

    public func saveProgress(_ progress: Progress) async throws {
        try await writer.write { db in
            var row = progress
            if row.stream == nil {
                row.stream = try Progress.fetchOne(db, key: progress.key)?.stream
            }
            try row.save(db)
        }
    }

    public func clearProgress(ofTitle titleId: String) async throws {
        _ = try await writer.write { try Progress.filter(Column("titleId") == titleId).deleteAll($0) }
    }

    /// Takes a title off Continue Watching without forgetting what was watched.
    public func hideFromContinueWatching(_ titleId: String, now: Date = Date()) async throws {
        try await writer.write { try Hidden(titleId: titleId, hiddenAt: now).save($0) }
    }

    public func setFinished(_ isFinished: Bool, for ref: MediaRef, now: Date = Date()) async throws {
        try await writer.write { db in
            var row = try Progress.fetchOne(db, key: ref.key) ?? Progress(ref: ref, position: 0, duration: 0, watchedAt: now)
            row.isFinished = isFinished
            row.position = isFinished ? row.duration : 0
            try row.save(db)
        }
    }

    public func continueWatching(limit: Int = 20) async throws -> [ContinueItem] {
        try await writer.read { try Queries.continueWatching($0, limit: limit) }
    }

    public func saveFeed(_ name: String, titles: [Title], now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM feedItem WHERE feed = ?", arguments: [name])
            var seen = Set<String>()
            for title in titles where seen.insert(title.id).inserted {
                try Queries.saveSummary(db, title)
                try FeedItem(feed: name, position: seen.count, titleId: title.id).insert(db)
            }
            try Feed(name: name, loadedAt: now).save(db)
        }
    }

    public func feed(_ name: String) async throws -> FeedRow {
        try await writer.read { try Queries.feed($0, name: name) }
    }

    public func timing(for ref: MediaRef) async throws -> Timing? {
        try await writer.read { try Timing.fetchOne($0, key: ref.key) }
    }

    public func saveTiming(_ timing: Timing) async throws {
        try await writer.write { try timing.save($0) }
    }
}

// Live values. Each stream sends a new value only when the rows it reads have changed.
extension AppDatabase {
    public func observeList() -> AsyncThrowingStream<[Title], Error> {
        observe { try Queries.list($0) }
    }

    public func observeContinueWatching(limit: Int = 20) -> AsyncThrowingStream<[ContinueItem], Error> {
        observe { try Queries.continueWatching($0, limit: limit) }
    }

    public func observeFeed(_ name: String) -> AsyncThrowingStream<FeedRow, Error> {
        observe { try Queries.feed($0, name: name) }
    }

    public func observeTitle(_ id: String) -> AsyncThrowingStream<Title?, Error> {
        observe { try Title.fetchOne($0, key: id) }
    }

    public func observeSeasons(of titleId: String) -> AsyncThrowingStream<[Season], Error> {
        observe { try Queries.seasons($0, titleId: titleId) }
    }

    public func observeEpisodes(of titleId: String, season: Int) -> AsyncThrowingStream<[Episode], Error> {
        observe { try Queries.episodes($0, titleId: titleId, season: season) }
    }

    public func observeProgress(ofTitle titleId: String) -> AsyncThrowingStream<[Progress], Error> {
        observe { try Progress.filter(Column("titleId") == titleId).order(Column("watchedAt").desc).fetchAll($0) }
    }

    public func observeIsInList(_ titleId: String) -> AsyncThrowingStream<Bool, Error> {
        observe { try ListItem.exists($0, key: titleId) }
    }

    public func observeFiles(ofTitle titleId: String) -> AsyncThrowingStream<[MediaFile], Error> {
        observe { try MediaFile.filter(Column("titleId") == titleId).order(Column("addedAt").desc).fetchAll($0) }
    }

    public func observeDownloads() -> AsyncThrowingStream<[DownloadItem], Error> {
        observe { try Queries.downloads($0) }
    }

    func observe<Value: Equatable & Sendable>(_ fetch: @escaping @Sendable (Database) throws -> Value) -> AsyncThrowingStream<Value, Error> {
        let values = ValueObservation.tracking(fetch).removeDuplicates().values(in: writer)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in values { continuation.yield(value) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
