import Foundation
internal import GRDB

public struct OldImportReport: Equatable, Sendable {
    public var titles = 0
    public var progress = 0
    public var files = 0
    public var downloads = 0
    /// Things that could not be carried over, in plain words for the log.
    public var skipped: [String] = []
    /// True when the library index was damaged and the list was rebuilt from the folders.
    public var rebuiltFromFolders = false
}

/// Moves a 1.x library into the database. The old files are only read, never changed.
/// Downloads in the old HLS segment format are left out, since v2 only plays real video files.
public struct OldDataImporter {
    private let documents: URL
    private let database: AppDatabase
    private let files = FileManager.default
    private static let noteName = "importedFrom1x"

    public init(documents: URL, database: AppDatabase) {
        self.documents = documents
        self.database = database
    }

    private var content: URL { documents.appendingPathComponent("Content") }

    /// Returns nil when there is nothing to import or it was already done.
    /// Everything is written in one transaction, so a failure leaves the database as it was.
    public func run(now: Date = Date()) async throws -> OldImportReport? {
        if try await database.writer.read({ try Note.exists($0, key: Self.noteName) }) { return nil }
        var rows = Rows()
        let found = try collect(into: &rows, now: now)
        let result = rows
        try await database.writer.write { db in
            if found { try result.save(to: db) }
            try Note(name: Self.noteName, value: ISO8601DateFormatter().string(from: now)).insert(db)
        }
        guard found else { return nil }
        var report = result.report
        report.titles = result.list.count
        report.progress = result.progress.count
        report.files = result.files.count
        report.downloads = result.downloads.count
        return report
    }

    private struct Rows: Sendable {
        var titles: [String: Title] = [:]
        var seasons: [String: Season] = [:]
        var episodes: [String: Episode] = [:]
        var timings: [String: Timing] = [:]
        var list: [String: ListItem] = [:]
        var progress: [String: Progress] = [:]
        var files: [String: MediaFile] = [:]
        var downloads: [String: Download] = [:]
        var report = OldImportReport()
        /// 1.x id to v2 id, for titles that came from a custom source but have a TMDB match.
        var newIds: [String: String] = [:]

        func save(to db: Database) throws {
            for row in titles.values where try !Title.exists(db, key: row.id) { try row.insert(db) }
            for row in seasons.values where try Queries.season(db, titleId: row.titleId, number: row.number) == nil { try row.insert(db) }
            for row in episodes.values where try Queries.episode(db, ref: row.ref) == nil { try row.insert(db) }
            for row in timings.values where try !Timing.exists(db, key: row.key) { try row.insert(db) }
            for row in list.values where try !ListItem.exists(db, key: row.titleId) { try row.insert(db) }
            for row in progress.values where try !Progress.exists(db, key: row.key) { try row.insert(db) }
            for row in files.values where try MediaFile.filter(Column("path") == row.path).fetchCount(db) == 0 { try row.insert(db) }
            for row in downloads.values where try !Download.exists(db, key: row.id) { try row.insert(db) }

            for id in list.keys where try !ListItem.exists(db, key: id) { throw OldImportError.countMismatch("list") }
            for key in progress.keys where try !Progress.exists(db, key: key) { throw OldImportError.countMismatch("progress") }
            for path in files.keys where try MediaFile.filter(Column("path") == path).fetchCount(db) != 1 {
                throw OldImportError.countMismatch("files")
            }
        }
    }

    private func collect(into rows: inout Rows, now: Date) throws -> Bool {
        var entries: [(id: String, folder: String, added: Date)] = []
        var indexFailed = false
        do {
            guard let index = try OldFile.read(documents.appendingPathComponent("library")) else {
                guard files.fileExists(atPath: content.path) else { return false }
                collectProgress(into: &rows, now: now)
                return !rows.progress.isEmpty
            }
            entries = JSONObject.list(index).compactMap { entry in
                guard let id = entry.string("i", "id") else { return nil }
                return (id, entry.string("fp", "folderPath") ?? Title.folderName(for: id), entry.date("da", "dateAdded") ?? now)
            }
        } catch {
            indexFailed = true
            entries = contentFolders().compactMap { folder in
                guard let id = metadata(in: folder)?.string("i", "id") else { return nil }
                let changed = try? files.attributesOfItem(atPath: content.appendingPathComponent(folder).path)[.modificationDate] as? Date
                return (id, folder, changed ?? now)
            }
            if entries.isEmpty { throw error }
        }
        rows.report.rebuiltFromFolders = indexFailed

        let sources = readSources()
        for entry in entries {
            let old = metadata(in: entry.folder) ?? sources[entry.id]
            guard let title = addTitle(old, oldId: entry.id, folder: entry.folder, now: now, to: &rows) else {
                rows.report.skipped.append("\(entry.id): no details saved for this title")
                continue
            }
            let earlier = rows.list[title]?.addedAt ?? entry.added
            rows.list[title] = ListItem(titleId: title, addedAt: min(earlier, entry.added))
        }
        collectProgress(into: &rows, now: now)
        collectDownloads(into: &rows, now: now)
        return true
    }

    private func contentFolders() -> [String] {
        ((try? files.contentsOfDirectory(atPath: content.path)) ?? []).sorted()
    }

    private func metadata(in folder: String) -> JSONObject? {
        guard !folder.isEmpty else { return nil }
        let base = content.appendingPathComponent(folder).appendingPathComponent("metadata")
        return JSONObject((try? OldFile.read(base)) ?? nil)
    }

    private func readSources() -> [String: JSONObject] {
        let folder = documents.appendingPathComponent("Sources")
        let names = Set(((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap { name -> String? in
            guard let range = name.range(of: ".json") else { return nil }
            return String(name[..<range.lowerBound])
        })
        var result: [String: JSONObject] = [:]
        for name in names {
            guard let source = JSONObject((try? OldFile.read(folder.appendingPathComponent(name))) ?? nil) else { continue }
            for item in source.objects("m", "movies") {
                if let id = item.string("i", "id") { result[id] = item }
            }
        }
        return result
    }

    /// Adds a title with its seasons, episodes and downloaded files. Returns its v2 id.
    private func addTitle(_ old: JSONObject?, oldId: String, folder: String, now: Date, to rows: inout Rows) -> String? {
        guard let old else {
            guard let parsed = TitleID.parse(oldId) else { return nil }
            // Known to TMDB, so the app can fetch the details again.
            if rows.titles[oldId] == nil {
                rows.titles[oldId] = Title(id: oldId, kind: parsed.kind, tmdbId: parsed.tmdbId, name: "", folder: folder, touchedAt: now)
            }
            rows.newIds[oldId] = oldId
            return oldId
        }

        let kind: TitleKind = old.string("tp", "type") == "series" ? .show : .movie
        let tmdbId = old.int("tm", "tmdb_id") ?? TitleID.parse(oldId)?.tmdbId
        let id = tmdbId.map { TitleID.tmdb($0, kind: kind) } ?? oldId
        rows.newIds[oldId] = id

        var genres = old.strings("g", "genres")
        if genres.isEmpty, let single = old.string("ge", "genre") { genres = [single] }
        let title = Title(
            id: id, kind: kind, tmdbId: tmdbId, name: old.string("t", "title") ?? "",
            overview: old.string("d", "description") ?? "", genres: genres,
            poster: artwork(old.string("pt", "poster_thumbnail", "poster_thumbnail_url"), folder: folder),
            backdrop: artwork(old.string("th", "thumbnail", "thumbnail_url"), folder: folder),
            folder: folder, touchedAt: now,
            // Titles TMDB doesn't know have nothing more to load.
            detailsLoadedAt: tmdbId == nil ? now : nil
        )
        if rows.titles[id] == nil { rows.titles[id] = title }

        let isCustom = tmdbId == nil
        let introStart = old.number("in", "intro")
        let introLength = old.number("ir", "intro_duration")
        let credits = old.number("e", "end")

        if kind == .movie {
            let ref = MediaRef(titleId: id)
            addTiming(ref, start: introStart, length: introLength, credits: credits, to: &rows)
            addFiles(old, ref: ref, folders: [folder], localKeys: ["f", "file", "hu", "hls_url"], now: now, to: &rows)
            addLooseMovieFile(ref: ref, folder: folder, now: now, to: &rows)
            return id
        }

        var episodes: [(season: Int, item: JSONObject)] = []
        for season in old.objects("ss", "seasons") {
            guard let number = season.int("s", "season") else { continue }
            let items = season.objects("ep", "episodes")
            let row = Season(
                titleId: id, number: number, name: season.string("t", "title"),
                poster: artwork(season.string("th", "thumbnail_url"), folder: folder),
                episodeCount: items.count, loadedAt: isCustom ? now : nil
            )
            if rows.seasons[row.id] == nil { rows.seasons[row.id] = row }
            episodes += items.map { (number, $0) }
        }
        episodes += old.objects("ep", "episodes").map { ($0.int("s", "season") ?? 1, $0) }

        for (season, item) in episodes {
            guard let number = item.int("e", "episode") else { continue }
            let ref = MediaRef(titleId: id, season: season, episode: number)
            let name = item.string("t", "title") ?? ""
            if rows.episodes[ref.key] == nil || (rows.episodes[ref.key]?.name.isEmpty == true && !name.isEmpty) {
                rows.episodes[ref.key] = Episode(
                    titleId: id, season: season, number: number, name: name,
                    overview: item.string("d", "description") ?? "",
                    still: artwork(item.string("th", "thumbnail_url"), folder: folder)
                )
            }
            let seasonRow = Season(titleId: id, number: season, episodeCount: 0, loadedAt: isCustom ? now : nil)
            if rows.seasons[seasonRow.id] == nil { rows.seasons[seasonRow.id] = seasonRow }
            addTiming(
                ref, start: item.number("in", "intro") ?? introStart, length: item.number("ir", "intro_duration") ?? introLength,
                credits: item.number("en", "end") ?? credits, to: &rows
            )
            addFiles(
                item, ref: ref, folders: ["\(folder)/season_\(season)_episode_\(number)", folder],
                localKeys: ["lf", "local_file", "f", "file", "hu", "hls_url"], now: now, to: &rows
            )
        }
        return id
    }

    private func artwork(_ value: String?, folder: String) -> String? {
        guard let value, !value.isEmpty else { return nil }
        if value.hasPrefix("http") { return Artwork.shortened(value) }
        let path = "\(folder)/\(value)"
        return exists(path) ? path : nil
    }

    private func addTiming(_ ref: MediaRef, start: Double?, length: Double?, credits: Double?, to rows: inout Rows) {
        guard start != nil || credits != nil, rows.timings[ref.key] == nil else { return }
        let end = start.flatMap { start in length.map { start + $0 } }
        rows.timings[ref.key] = Timing(ref: ref, introStart: end == nil ? nil : start, introEnd: end, creditsStart: credits)
    }

    private func addFiles(_ old: JSONObject, ref: MediaRef, folders: [String], localKeys: [String], now: Date, to rows: inout Rows) {
        for quality in old.objects("vq", "downloaded_video_qualities") {
            guard let source = quality.string("ls", "local_source") else { continue }
            let name = quality.string("n", "name")
            guard VideoFormat.isVideoFile(source) else {
                rows.report.skipped.append("\(ref.key): \(name ?? source) is in the old segment format")
                continue
            }
            guard let path = locate(source, in: folders) else {
                rows.report.skipped.append("\(ref.key): \(source) is missing")
                continue
            }
            add(MediaFile(
                ref: ref, kind: .video, path: path, name: name, resolution: quality.string("r", "resolution"),
                isHDR: quality.bool("hd", "is_hdr") || HDRText.matches([name, source].compactMap { $0 }.joined(separator: " ")),
                size: size(path), addedAt: now
            ), to: &rows)
        }
        for key in localKeys {
            guard let source = old.string(key), !source.hasPrefix("http"), VideoFormat.isVideoFile(source),
                  let path = locate(source, in: folders) else { continue }
            let name = old.string("qn", "quality_name", "dq", "downloaded_quality")
            add(MediaFile(ref: ref, kind: .video, path: path, name: name, isHDR: HDRText.matches(name ?? ""), size: size(path), addedAt: now), to: &rows)
        }
        guard rows.files.values.contains(where: { $0.key == ref.key && $0.kind == .video }) else { return }
        let tracks = old.objects("at", "audio_tracks").map { ($0, MediaFile.Kind.audio) } + old.objects("st", "subtitles").map { ($0, .subtitle) }
        for (track, kind) in tracks {
            guard let source = track.string("s", "source"), !source.isEmpty, !source.hasPrefix("http"), !source.hasSuffix(".m3u8"),
                  let path = locate(source, in: folders) else { continue }
            add(MediaFile(
                ref: ref, kind: kind, path: path, name: track.string("n", "name"), language: track.string("l", "language"),
                languageCode: track.string("li", "language_id"), isSpatial: track.bool("sp", "is_spatial"), size: size(path), addedAt: now
            ), to: &rows)
        }
    }

    /// 1.x also played any video it found in a movie's folder, even without a record of it.
    private func addLooseMovieFile(ref: MediaRef, folder: String, now: Date, to rows: inout Rows) {
        guard !rows.files.values.contains(where: { $0.key == ref.key && $0.kind == .video }) else { return }
        let names = ((try? files.contentsOfDirectory(atPath: content.appendingPathComponent(folder).path)) ?? []).sorted()
        guard let match = names.first(where: VideoFormat.isVideoFile) else { return }
        let path = "\(folder)/\(match)"
        add(MediaFile(ref: ref, kind: .video, path: path, isHDR: HDRText.matches(match), size: size(path), addedAt: now), to: &rows)
    }

    private func add(_ file: MediaFile, to rows: inout Rows) {
        if rows.files[file.path] == nil { rows.files[file.path] = file }
    }

    private func exists(_ path: String) -> Bool {
        files.fileExists(atPath: content.appendingPathComponent(path).path)
    }

    private func locate(_ source: String, in folders: [String]) -> String? {
        folders.map { "\($0)/\(source)" }.first(where: exists)
    }

    private func size(_ path: String) -> Int64? {
        let attributes = try? files.attributesOfItem(atPath: content.appendingPathComponent(path).path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    private func collectProgress(into rows: inout Rows, now: Date) {
        for folder in contentFolders() {
            let base = content.appendingPathComponent(folder).appendingPathComponent("progress")
            let saved: [JSONObject]
            do {
                guard let value = try OldFile.read(base) else { continue }
                saved = JSONObject.list(value)
            } catch {
                rows.report.skipped.append("\(folder): progress file is damaged")
                continue
            }
            guard !saved.isEmpty else { continue }
            let oldId = folder.removingPercentEncoding ?? folder
            guard let id = rows.newIds[oldId] ?? addTitle(metadata(in: folder), oldId: oldId, folder: folder, now: now, to: &rows) else {
                rows.report.skipped.append("\(oldId): progress for an unknown title")
                continue
            }
            for item in saved {
                let episode = item.int("ei", "episodeIndex")
                let season = episode == nil ? nil : (item.int("si", "seasonIndex") ?? 1)
                let row = Progress(
                    ref: MediaRef(titleId: id, season: season, episode: episode),
                    position: item.number("ts", "timestamp") ?? 0, duration: item.number("du", "duration") ?? 0,
                    isFinished: item.bool("iw", "isWatched"), watchedAt: item.date("lw", "lastWatched") ?? now
                )
                if let other = rows.progress[row.key], other.watchedAt >= row.watchedAt { continue }
                rows.progress[row.key] = row
            }
        }
    }

    /// Unfinished downloads keep their place in the list, but start over with a fresh link.
    private func collectDownloads(into rows: inout Rows, now: Date) {
        let saved: Any?
        do {
            saved = try OldFile.read(documents.appendingPathComponent("downloads"))
        } catch {
            rows.report.skipped.append("the list of unfinished downloads is damaged")
            return
        }
        for item in JSONObject.list(saved) {
            guard let id = item.string("i", "id"), let contentId = item.string("ci", "contentId"),
                  let link = item.string("vu", "videoUrl"),
                  !["completed", "cancelled"].contains((item.string("s", "status") ?? "").lowercased()) else { continue }
            let episode = item.int("ei", "episodeIndex")
            let oldId = episode == nil ? contentId : (contentId.components(separatedBy: "_ep").first ?? contentId)
            let folder = Title.folderName(for: oldId)
            guard let titleId = rows.newIds[oldId] ?? addTitle(metadata(in: folder), oldId: oldId, folder: folder, now: now, to: &rows),
                  let title = rows.titles[titleId] else {
                rows.report.skipped.append("\(contentId): download for an unknown title")
                continue
            }
            let isPlaylist = item.bool("hs") || link.lowercased().contains(".m3u8")
            let isCustomFile = !isPlaylist && !["VidLove", "Torrentio"].contains(item.string("sn") ?? "")
            guard isCustomFile || title.tmdbId != nil else {
                rows.report.skipped.append("\(contentId): this download can't be continued without its source")
                continue
            }
            let ref = MediaRef(titleId: titleId, season: episode == nil ? nil : (item.int("si", "seasonIndex") ?? 1), episode: episode)
            let quality = item.string("qn", "qualityName")
            var stream = StreamLink.identity(from: link)
            stream.quality = quality
            rows.downloads[id] = Download(
                id: id, ref: ref, state: .paused, url: isCustomFile ? link : nil, stream: stream,
                resolution: item.string("sr"), isHDR: HDRText.matches([quality, item.string("svr")].compactMap { $0 }.joined(separator: " ")),
                path: DownloadPath.make(folder: title.folder, ref: ref, quality: quality, id: id, link: isCustomFile ? link : nil),
                queuedAt: item.date("da", "dateAdded") ?? now
            )
        }
    }
}
