import Foundation

public enum TitleKind: String, Codable, Sendable, CaseIterable {
    case movie
    case show
}

/// Points at something playable: a movie, or one episode of a show.
public struct MediaRef: Hashable, Codable, Sendable, Identifiable {
    public let titleId: String
    public let season: Int?
    public let episode: Int?

    public init(titleId: String, season: Int? = nil, episode: Int? = nil) {
        self.titleId = titleId
        self.season = season
        self.episode = episode
    }

    /// Stable key used in the database, like `tmdb_tv_1396/s2e4`.
    public var key: String {
        guard let season, let episode else { return titleId }
        return "\(titleId)/s\(season)e\(episode)"
    }

    public var id: String { key }
    public var isEpisode: Bool { season != nil && episode != nil }

    /// Short label like `S2 E4`, or nil for movies.
    public var episodeLabel: String? {
        guard let season, let episode else { return nil }
        return "S\(season) E\(episode)"
    }
}

public enum TitleID {
    public static func tmdb(_ id: Int, kind: TitleKind) -> String {
        kind == .movie ? "tmdb_movie_\(id)" : "tmdb_tv_\(id)"
    }

    public static func parse(_ id: String) -> (tmdbId: Int, kind: TitleKind)? {
        if id.hasPrefix("tmdb_movie_"), let value = Int(id.dropFirst("tmdb_movie_".count)) {
            return (value, .movie)
        }
        if id.hasPrefix("tmdb_tv_"), let value = Int(id.dropFirst("tmdb_tv_".count)) {
            return (value, .show)
        }
        return nil
    }
}

/// Where a picture comes from. Stored as one string so old and new data look the same.
public enum Artwork {
    public enum Size: String, Sendable {
        case poster = "w342"
        case largePoster = "w780"
        case backdrop = "w1280"
        case still = "w300"
        case logo = "w500"
        case original
    }

    private static let host = "https://image.tmdb.org/t/p/"

    /// `/abc.jpg` is a TMDB picture, `https://...` is used as is, anything else is a file in Content.
    public static func url(for value: String?, size: Size, contentDirectory: URL) -> URL? {
        guard let value, !value.isEmpty else { return nil }
        if value.hasPrefix("/") { return URL(string: host + size.rawValue + value) }
        if value.hasPrefix("http") { return URL(string: value) }
        return contentDirectory.appendingPathComponent(value)
    }

    /// Turns a full TMDB address back into its short path.
    public static func shortened(_ value: String) -> String {
        guard value.hasPrefix(host) else { return value }
        let rest = value.dropFirst(host.count)
        guard let slash = rest.firstIndex(of: "/") else { return value }
        return String(rest[slash...])
    }
}

/// Identifies the exact file behind a stream, so it can be found again when its link expires.
public struct StreamIdentity: Hashable, Codable, Sendable {
    public var infoHash: String?
    public var fileIndex: Int?
    public var fileName: String?
    public var quality: String?

    public init(infoHash: String? = nil, fileIndex: Int? = nil, fileName: String? = nil, quality: String? = nil) {
        self.infoHash = infoHash
        self.fileIndex = fileIndex
        self.fileName = fileName
        self.quality = quality
    }

    public func isSameFile(as other: StreamIdentity) -> Bool {
        if let a = infoHash, let b = other.infoHash {
            guard a.lowercased() == b.lowercased() else { return false }
            if let x = fileIndex, let y = other.fileIndex { return x == y }
            guard let x = fileName, let y = other.fileName else { return true }
            return x == y
        }
        guard let x = fileName, let y = other.fileName else { return false }
        return x == y
    }
}
