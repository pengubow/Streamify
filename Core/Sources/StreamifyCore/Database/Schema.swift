internal import GRDB

enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v2.0") { db in
            try db.create(table: "title") { t in
                t.primaryKey("id", .text)
                t.column("kind", .text).notNull()
                t.column("tmdbId", .integer)
                t.column("imdbId", .text)
                t.column("name", .text).notNull()
                t.column("overview", .text).notNull().defaults(to: "")
                t.column("releaseDate", .text)
                t.column("runtime", .integer)
                t.column("genres", .text).notNull().defaults(to: "[]")
                t.column("poster", .text)
                // A poster without lettering, for places that show the logo on top.
                t.column("cover", .text)
                t.column("backdrop", .text)
                t.column("logo", .text)
                t.column("isEnded", .boolean).notNull().defaults(to: true)
                // Folder inside Content that holds this title's files.
                t.column("folder", .text).notNull()
                t.column("touchedAt", .datetime).notNull()
                // Nil until the full details, including the season list, have been fetched.
                t.column("detailsLoadedAt", .datetime)
            }

            try db.create(table: "season") { t in
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.column("number", .integer).notNull()
                t.column("name", .text)
                t.column("poster", .text)
                t.column("episodeCount", .integer).notNull().defaults(to: 0)
                // Nil until every episode of the season has been fetched.
                t.column("loadedAt", .datetime)
                t.primaryKey(["titleId", "number"])
            }

            try db.create(table: "episode") { t in
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.column("season", .integer).notNull()
                t.column("number", .integer).notNull()
                t.column("name", .text).notNull().defaults(to: "")
                t.column("overview", .text).notNull().defaults(to: "")
                t.column("still", .text)
                t.column("runtime", .integer)
                t.column("airDate", .text)
                t.primaryKey(["titleId", "season", "number"])
            }

            // Intro and credits times, for movies and episodes.
            try db.create(table: "timing") { t in
                t.primaryKey("key", .text)
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.column("introStart", .double)
                t.column("introEnd", .double)
                t.column("creditsStart", .double)
                t.column("loadedAt", .datetime)
            }

            try db.create(table: "listItem") { t in
                t.primaryKey("titleId", .text).references("title", onDelete: .cascade)
                t.column("addedAt", .datetime).notNull()
            }

            try db.create(table: "progress") { t in
                t.primaryKey("key", .text)
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.column("season", .integer)
                t.column("episode", .integer)
                t.column("position", .double).notNull()
                t.column("duration", .double).notNull()
                t.column("isFinished", .boolean).notNull().defaults(to: false)
                t.column("watchedAt", .datetime).notNull().indexed()
                t.column("stream", .text)
            }

            // Titles taken off Continue Watching. Watching one again brings it back.
            try db.create(table: "hidden") { t in
                t.primaryKey("titleId", .text).references("title", onDelete: .cascade)
                t.column("hiddenAt", .datetime).notNull()
            }

            // Everything downloaded: videos, and the separate audio and subtitle files 1.x made.
            try db.create(table: "file") { t in
                t.primaryKey("id", .text)
                t.column("key", .text).notNull().indexed()
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.column("season", .integer)
                t.column("episode", .integer)
                t.column("kind", .text).notNull()
                t.column("path", .text).notNull().unique()
                t.column("name", .text)
                t.column("language", .text)
                t.column("languageCode", .text)
                t.column("resolution", .text)
                t.column("isHDR", .boolean).notNull().defaults(to: false)
                t.column("isSpatial", .boolean).notNull().defaults(to: false)
                t.column("size", .integer)
                t.column("addedAt", .datetime).notNull()
            }

            try db.create(table: "download") { t in
                t.primaryKey("id", .text)
                t.column("key", .text).notNull().indexed()
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.column("season", .integer)
                t.column("episode", .integer)
                t.column("state", .text).notNull()
                t.column("error", .text)
                t.column("url", .text)
                t.column("stream", .text).notNull()
                t.column("resolution", .text)
                t.column("isHDR", .boolean).notNull().defaults(to: false)
                t.column("path", .text).notNull()
                t.column("totalBytes", .integer)
                t.column("chunkSize", .integer).notNull().defaults(to: 0)
                // One bit per chunk that is safely on disk.
                t.column("doneChunks", .blob)
                t.column("receivedBytes", .integer).notNull().defaults(to: 0)
                t.column("validator", .text)
                t.column("queuedAt", .datetime).notNull()
            }

            // Saved rows for Home, like trending or a genre.
            try db.create(table: "feedItem") { t in
                t.column("feed", .text).notNull()
                t.column("position", .integer).notNull()
                t.belongsTo("title", onDelete: .cascade).notNull()
                t.primaryKey(["feed", "position"])
            }
            try db.create(table: "feed") { t in
                t.primaryKey("name", .text)
                t.column("loadedAt", .datetime).notNull()
            }

            try db.create(table: "note") { t in
                t.primaryKey("name", .text)
                t.column("value", .text).notNull()
            }
        }
        // The library can be copied by its owner, and these links contain the debrid key.
        migrator.registerMigration("v2.0 links") { db in
            try db.execute(sql: #"UPDATE download SET url = NULL WHERE stream LIKE '%"infoHash"%'"#)
        }
        // A movie or episode can have several downloaded versions, so each file knows which one it is.
        migrator.registerMigration("v2.0.2 versions") { db in
            try db.alter(table: "file") { t in
                t.add(column: "stream", .text)
                // Nil for files from before this.
                t.add(column: "isDolbyVision", .boolean)
            }
            try db.alter(table: "download") { t in t.add(column: "isDolbyVision", .boolean) }
        }
        return migrator
    }
}
