import Foundation
internal import GRDB

enum Queries {
    static func seasons(_ db: Database, titleId: String) throws -> [Season] {
        // Specials go last, like on every streaming app.
        try Season.fetchAll(db, sql: "SELECT * FROM season WHERE titleId = ? ORDER BY number = 0, number", arguments: [titleId])
    }

    static func season(_ db: Database, titleId: String, number: Int) throws -> Season? {
        try Season.fetchOne(db, sql: "SELECT * FROM season WHERE titleId = ? AND number = ?", arguments: [titleId, number])
    }

    static func episodes(_ db: Database, titleId: String, season: Int) throws -> [Episode] {
        try Episode.fetchAll(db, sql: "SELECT * FROM episode WHERE titleId = ? AND season = ? ORDER BY number", arguments: [titleId, season])
    }

    static func episode(_ db: Database, ref: MediaRef) throws -> Episode? {
        guard let season = ref.season, let number = ref.episode else { return nil }
        return try Episode.fetchOne(
            db, sql: "SELECT * FROM episode WHERE titleId = ? AND season = ? AND number = ?",
            arguments: [ref.titleId, season, number]
        )
    }

    static func nextEpisode(_ db: Database, after ref: MediaRef) throws -> Episode? {
        guard let season = ref.season, let number = ref.episode else { return nil }
        return try Episode.fetchOne(db, sql: """
            SELECT * FROM episode WHERE titleId = ?
            AND ((season = ? AND number > ?) OR (season > ? AND ? > 0))
            ORDER BY season, number LIMIT 1
            """, arguments: [ref.titleId, season, number, season, season])
    }

    static func saveSummary(_ db: Database, _ title: Title) throws {
        guard var old = try Title.fetchOne(db, key: title.id) else {
            try title.insert(db)
            return
        }
        old.touchedAt = max(old.touchedAt, title.touchedAt)
        if old.detailsLoadedAt == nil {
            old.name = title.name.isEmpty ? old.name : title.name
            old.overview = title.overview.isEmpty ? old.overview : title.overview
            old.genres = title.genres.isEmpty ? old.genres : title.genres
        }
        old.tmdbId = title.tmdbId ?? old.tmdbId
        old.releaseDate = title.releaseDate ?? old.releaseDate
        old.poster = title.poster ?? old.poster
        old.backdrop = title.backdrop ?? old.backdrop
        try old.update(db)
    }

    static func saveSeason(_ db: Database, titleId: String, number: Int, episodes: [Episode], now: Date) throws {
        var row = try season(db, titleId: titleId, number: number) ?? Season(titleId: titleId, number: number)
        row.episodeCount = max(row.episodeCount, episodes.count)
        row.loadedAt = now
        try row.save(db)
        for episode in episodes { try episode.save(db) }
    }

    static func list(_ db: Database) throws -> [Title] {
        try Title.fetchAll(db, sql: "SELECT title.* FROM title JOIN listItem ON listItem.titleId = title.id ORDER BY listItem.addedAt DESC")
    }

    static func feed(_ db: Database, name: String) throws -> FeedRow {
        let titles = try Title.fetchAll(db, sql: """
            SELECT title.* FROM title JOIN feedItem ON feedItem.titleId = title.id
            WHERE feedItem.feed = ? ORDER BY feedItem.position
            """, arguments: [name])
        return FeedRow(name: name, titles: titles, loadedAt: try Feed.fetchOne(db, key: name)?.loadedAt)
    }

    /// One item per title: the thing watched last, or the next episode once that one is finished.
    static func continueWatching(_ db: Database, limit: Int) throws -> [ContinueItem] {
        let latest = try Progress.fetchAll(db, sql: """
            SELECT progress.* FROM progress
            JOIN (SELECT titleId, MAX(watchedAt) AS last FROM progress GROUP BY titleId) AS newest
            ON newest.titleId = progress.titleId AND newest.last = progress.watchedAt
            LEFT JOIN hidden ON hidden.titleId = progress.titleId
            WHERE hidden.hiddenAt IS NULL OR hidden.hiddenAt < progress.watchedAt
            ORDER BY progress.watchedAt DESC
            """)
        var items: [ContinueItem] = []
        var seen = Set<String>()
        for progress in latest where seen.insert(progress.titleId).inserted {
            if items.count == limit { break }
            guard let title = try Title.fetchOne(db, key: progress.titleId) else { continue }
            if !progress.isFinished {
                items.append(ContinueItem(title: title, progress: progress, episode: try episode(db, ref: progress.ref)))
                continue
            }
            guard let next = try nextEpisode(db, after: progress.ref) else { continue }
            let saved = try Progress.fetchOne(db, key: next.ref.key)
            if saved?.isFinished == true { continue }
            let start = saved ?? Progress(ref: next.ref, position: 0, duration: 0, watchedAt: progress.watchedAt)
            items.append(ContinueItem(title: title, progress: start, episode: next))
        }
        return items
    }

    static func downloads(_ db: Database) throws -> [DownloadItem] {
        try Download.order(Column("queuedAt")).fetchAll(db).compactMap { download in
            guard let title = try Title.fetchOne(db, key: download.titleId) else { return nil }
            return DownloadItem(download: download, title: title, episode: try episode(db, ref: download.ref))
        }
    }

    static func finishedVideos(_ db: Database) throws -> [FinishedItem] {
        try MediaFile.filter(Column("kind") == MediaFile.Kind.video.rawValue).order(Column("addedAt").desc).fetchAll(db).compactMap { file in
            guard let title = try Title.fetchOne(db, key: file.titleId) else { return nil }
            return FinishedItem(file: file, title: title, episode: try episode(db, ref: file.ref))
        }
    }
}
