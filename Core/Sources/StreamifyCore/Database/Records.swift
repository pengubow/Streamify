import Foundation
internal import GRDB

protocol Record: Codable, FetchableRecord, PersistableRecord, Sendable {}

public struct Title: Record, Identifiable, Hashable {
    public var id: String
    public var kind: TitleKind
    public var tmdbId: Int?
    public var imdbId: String?
    public var name: String
    public var overview: String
    public var releaseDate: String?
    public var runtime: Int?
    public var genres: [String]
    public var poster: String?
    public var cover: String?
    public var backdrop: String?
    public var logo: String?
    public var isEnded: Bool
    public var folder: String
    public var touchedAt: Date
    public var detailsLoadedAt: Date?

    public init(
        id: String, kind: TitleKind, tmdbId: Int? = nil, imdbId: String? = nil, name: String,
        overview: String = "", releaseDate: String? = nil, runtime: Int? = nil, genres: [String] = [],
        poster: String? = nil, cover: String? = nil, backdrop: String? = nil, logo: String? = nil, isEnded: Bool = true,
        folder: String? = nil, touchedAt: Date = Date(), detailsLoadedAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.tmdbId = tmdbId
        self.imdbId = imdbId
        self.name = name
        self.overview = overview
        self.releaseDate = releaseDate
        self.runtime = runtime
        self.genres = genres
        self.poster = poster
        self.cover = cover
        self.backdrop = backdrop
        self.logo = logo
        self.isEnded = isEnded
        self.folder = folder ?? Title.folderName(for: id)
        self.touchedAt = touchedAt
        self.detailsLoadedAt = detailsLoadedAt
    }

    /// Same naming as 1.x, so files that are already on the phone keep working.
    public static func folderName(for id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
    }

    public var year: String? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return String(releaseDate.prefix(4))
    }
}

public struct Season: Record, Identifiable, Hashable {
    public var titleId: String
    public var number: Int
    public var name: String?
    public var poster: String?
    public var episodeCount: Int
    public var loadedAt: Date?

    public var id: String { "\(titleId)/s\(number)" }
    public var displayName: String {
        guard let name, !name.isEmpty else { return number == 0 ? "Specials" : "Season \(number)" }
        return name
    }

    public init(titleId: String, number: Int, name: String? = nil, poster: String? = nil, episodeCount: Int = 0, loadedAt: Date? = nil) {
        self.titleId = titleId
        self.number = number
        self.name = name
        self.poster = poster
        self.episodeCount = episodeCount
        self.loadedAt = loadedAt
    }
}

public struct Episode: Record, Identifiable, Hashable {
    public var titleId: String
    public var season: Int
    public var number: Int
    public var name: String
    public var overview: String
    public var still: String?
    public var runtime: Int?
    public var airDate: String?

    public var ref: MediaRef { MediaRef(titleId: titleId, season: season, episode: number) }
    public var id: String { ref.key }

    public init(titleId: String, season: Int, number: Int, name: String = "", overview: String = "", still: String? = nil, runtime: Int? = nil, airDate: String? = nil) {
        self.titleId = titleId
        self.season = season
        self.number = number
        self.name = name
        self.overview = overview
        self.still = still
        self.runtime = runtime
        self.airDate = airDate
    }
}

public struct Timing: Record, Hashable {
    public var key: String
    public var titleId: String
    public var introStart: Double?
    public var introEnd: Double?
    public var creditsStart: Double?
    public var loadedAt: Date?

    public init(ref: MediaRef, introStart: Double? = nil, introEnd: Double? = nil, creditsStart: Double? = nil, loadedAt: Date? = nil) {
        key = ref.key
        titleId = ref.titleId
        self.introStart = introStart
        self.introEnd = introEnd
        self.creditsStart = creditsStart
        self.loadedAt = loadedAt
    }
}

struct ListItem: Record {
    var titleId: String
    var addedAt: Date
}

public struct Progress: Record, Identifiable, Hashable {
    public var key: String
    public var titleId: String
    public var season: Int?
    public var episode: Int?
    public var position: Double
    public var duration: Double
    public var isFinished: Bool
    public var watchedAt: Date
    public var stream: StreamIdentity?

    public var id: String { key }
    public var ref: MediaRef { MediaRef(titleId: titleId, season: season, episode: episode) }
    public var fraction: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }

    public init(ref: MediaRef, position: Double, duration: Double, isFinished: Bool = false, watchedAt: Date = Date(), stream: StreamIdentity? = nil) {
        key = ref.key
        titleId = ref.titleId
        season = ref.season
        episode = ref.episode
        self.position = position
        self.duration = duration
        self.isFinished = isFinished
        self.watchedAt = watchedAt
        self.stream = stream
    }
}

public struct MediaFile: Record, Identifiable, Hashable, VideoVersion {
    public enum Kind: String, Codable, Sendable {
        case video, audio, subtitle
    }

    public static let databaseTableName = "file"

    public var id: String
    public var key: String
    public var titleId: String
    public var season: Int?
    public var episode: Int?
    public var kind: Kind
    /// Relative to the Content folder.
    public var path: String
    public var name: String?
    public var language: String?
    public var languageCode: String?
    public var resolution: String?
    public var isHDR: Bool
    /// Nil when it isn't known.
    public var isDolbyVision: Bool?
    public var isSpatial: Bool
    public var size: Int64?
    public var addedAt: Date
    /// The version that was downloaded, or nil for files from before 2.0.2.
    public var stream: StreamIdentity?

    public var ref: MediaRef { MediaRef(titleId: titleId, season: season, episode: episode) }
    /// Like `1080p`. Names from 1.x can say more than that.
    public var quality: String? { name.map { Quality.find(in: $0)?.name ?? $0 } }
    public var range: String? { VideoRange.name(isHDR: isHDR, isDolbyVision: isDolbyVision == true) }

    public init(
        id: String = UUID().uuidString, ref: MediaRef, kind: Kind, path: String, name: String? = nil,
        language: String? = nil, languageCode: String? = nil, resolution: String? = nil,
        isHDR: Bool = false, isDolbyVision: Bool? = nil, isSpatial: Bool = false, size: Int64? = nil, addedAt: Date = Date(),
        stream: StreamIdentity? = nil
    ) {
        self.id = id
        key = ref.key
        titleId = ref.titleId
        season = ref.season
        episode = ref.episode
        self.kind = kind
        self.path = path
        self.name = name
        self.language = language
        self.languageCode = languageCode
        self.resolution = resolution
        self.isHDR = isHDR
        self.isDolbyVision = isDolbyVision
        self.isSpatial = isSpatial
        self.size = size
        self.addedAt = addedAt
        self.stream = stream
    }

    /// Which of several versions to play: the one watched last, or else the one with the best quality.
    public static func best(of files: [MediaFile], last: StreamIdentity?) -> MediaFile? {
        if let last, let same = files.first(where: { $0.stream?.isSameFile(as: last) == true }) { return same }
        func lines(_ file: MediaFile) -> Int { file.quality.flatMap { Int($0.dropLast()) } ?? 0 }
        return files.max { (lines($0), $0.addedAt) < (lines($1), $1.addedAt) }
    }
}

public struct Download: Record, Identifiable, Hashable, VideoVersion {
    public enum State: String, Codable, Sendable {
        case queued, running, paused, failed
    }

    public var id: String
    public var key: String
    public var titleId: String
    public var season: Int?
    public var episode: Int?
    public var state: State
    public var error: String?
    /// Nil when a fresh link has to be found before starting.
    public var url: String?
    public var stream: StreamIdentity
    public var resolution: String?
    public var isHDR: Bool
    /// Nil for downloads from before 2.0.2.
    public var isDolbyVision: Bool?
    /// Where the finished file goes, relative to the Content folder.
    public var path: String
    public var totalBytes: Int64?
    public var chunkSize: Int64
    public var doneChunks: Data?
    public var receivedBytes: Int64
    /// The server's ETag or date, to notice when the file behind the link has changed.
    public var validator: String?
    public var queuedAt: Date

    public var ref: MediaRef { MediaRef(titleId: titleId, season: season, episode: episode) }
    public var quality: String? { stream.quality }
    public var range: String? {
        VideoRange.name(isHDR: isHDR, isDolbyVision: isDolbyVision ?? HDRText.isDolbyVision(stream.fileName ?? ""))
    }
    public var fraction: Double {
        guard let totalBytes, totalBytes > 0 else { return 0 }
        return min(Double(receivedBytes) / Double(totalBytes), 1)
    }

    public init(
        id: String = UUID().uuidString, ref: MediaRef, state: State = .queued, url: String?, stream: StreamIdentity,
        resolution: String? = nil, isHDR: Bool = false, isDolbyVision: Bool? = nil, path: String, queuedAt: Date = Date()
    ) {
        self.id = id
        key = ref.key
        titleId = ref.titleId
        season = ref.season
        episode = ref.episode
        self.state = state
        self.url = url
        self.stream = stream
        self.resolution = resolution
        self.isHDR = isHDR
        self.isDolbyVision = isDolbyVision
        self.path = path
        chunkSize = 0
        receivedBytes = 0
        self.queuedAt = queuedAt
    }
}

struct Hidden: Record {
    var titleId: String
    var hiddenAt: Date
}

struct FeedItem: Record {
    var feed: String
    var position: Int
    var titleId: String
}

struct Feed: Record {
    var name: String
    var loadedAt: Date
}

struct Note: Record {
    var name: String
    var value: String
}
