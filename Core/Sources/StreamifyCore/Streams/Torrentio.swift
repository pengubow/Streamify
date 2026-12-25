import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct OnlineSubtitle: Hashable, Sendable {
    public let url: String
    public let language: String
}

public struct StreamOption: Hashable, Sendable, Identifiable, VideoVersion {
    public let url: String
    public let identity: StreamIdentity
    /// Like `1080p`, or nil when the release doesn't say.
    public let quality: String?
    public let resolution: String?
    public let isHDR: Bool
    public let isDolbyVision: Bool
    public let size: Int64?
    public let seeders: Int?
    /// The debrid service already has the file, so it starts right away.
    public let isReady: Bool
    public let releaseName: String
    /// Two-letter codes of the languages that the release mentions.
    public let languages: [String]
    public let subtitles: [OnlineSubtitle]

    public var id: String { url }
    public var range: String? { VideoRange.name(isHDR: isHDR, isDolbyVision: isDolbyVision) }
}

public enum StreamError: Error, Equatable {
    case noAccount
    case noIMDbNumber
    case http(Int)
    case nothingFound
    /// Every stream that was tried failed. Carries the last reason.
    case nothingPlayable(String)
}

/// Finds streams through the Torrentio add-on, using the person's own debrid account.
public struct Torrentio: Sendable {
    private let account: @Sendable () -> DebridAccount?
    private let fetch: Fetch

    public init(account: @escaping @Sendable () -> DebridAccount?, fetch: @escaping Fetch = Networking.fetch) {
        self.account = account
        self.fetch = fetch
    }

    public func streams(imdbId: String, season: Int? = nil, episode: Int? = nil) async throws -> [StreamOption] {
        guard let account = account(), !account.key.isEmpty else { throw StreamError.noAccount }
        var request = URLRequest(url: Self.address(imdbId: imdbId, season: season, episode: episode, account: account))
        // New releases should show up right away.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Torrentio sits behind a filter that turns away unknown clients.
        request.setValue("Streamify/2.0", forHTTPHeaderField: "User-Agent")
        let reply = try await fetch(request)
        guard reply.isOK else {
            CoreLog.write("Torrentio: HTTP \(reply.status)")
            throw StreamError.http(reply.status)
        }
        let options = Self.parse(reply.data)
        CoreLog.write("Torrentio: \(options.count) streams, \(options.filter(\.isReady).count) ready")
        guard !options.isEmpty else { throw StreamError.nothingFound }
        return options
    }

    static func address(imdbId: String, season: Int?, episode: Int?, account: DebridAccount) -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/|:")
        func encode(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text }
        let configuration = "\(account.service.rawValue)=\(encode(account.key))"
        let item: String
        if let season, let episode { item = "series/" + encode("\(imdbId):\(season):\(episode)") } else { item = "movie/" + encode(imdbId) }
        return URL(string: "https://torrentio.strem.fun/\(configuration)/stream/\(item).json")!
    }

    static func parse(_ data: Data) -> [StreamOption] {
        let json = JSONObject(try? JSONSerialization.jsonObject(with: data))
        return (json?.objects("streams") ?? []).compactMap(option)
    }

    private static func option(_ stream: JSONObject) -> StreamOption? {
        guard let link = stream.string("url"), let url = URL(string: link), ["http", "https"].contains(url.scheme) else { return nil }
        let label = stream.string("name") ?? ""
        let details = stream.string("title", "description") ?? ""
        let fileName = JSONObject(stream.raw["behaviorHints"])?.string("filename") ?? StreamLink.identity(from: link).fileName
        let release = details.components(separatedBy: .newlines).first { !$0.isEmpty } ?? fileName ?? label

        var identity = StreamLink.identity(from: link)
        identity.infoHash = identity.infoHash ?? stream.string("infoHash")?.lowercased()
        identity.fileIndex = identity.fileIndex ?? stream.int("fileIdx")
        identity.fileName = fileName ?? identity.fileName
        // The file name is the most exact source. A pack's name can mention several qualities.
        let quality = [fileName, label, details].compactMap { $0 }.lazy.compactMap(Quality.find).first
        identity.quality = quality?.name

        let everything = [label, details, fileName].compactMap { $0 }.joined(separator: " ")
        let lowerLabel = label.lowercased()
        let needsCaching = lowerLabel.contains("download]") || lowerLabel.contains("download only") || StreamLink.refusal(url) != nil
        return StreamOption(
            url: link, identity: identity, quality: quality?.name, resolution: quality?.resolution,
            isHDR: HDRText.matches(everything), isDolbyVision: HDRText.isDolbyVision(everything),
            size: size(in: details), seeders: number(after: "👤", in: details), isReady: !needsCaching,
            releaseName: release.trimmingCharacters(in: .whitespaces),
            languages: ReleaseLanguage.find(in: [details, fileName].compactMap { $0 }.joined(separator: " ")),
            subtitles: stream.objects("subtitles").compactMap { subtitle in
                guard let url = subtitle.string("url"), !url.isEmpty else { return nil }
                return OnlineSubtitle(url: url, language: subtitle.string("lang", "language", "id") ?? "Unknown")
            }
        )
    }

    private static let sizePattern = try! NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(TB|GB|MB)"#, options: .caseInsensitive)

    private static func size(in text: String) -> Int64? {
        // The size follows a disk symbol. Without it, take the first thing that looks like a size.
        let part = text.range(of: "💾").map { String(text[$0.upperBound...]) } ?? text
        guard let match = sizePattern.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)),
              let number = Range(match.range(at: 1), in: part).flatMap({ Double(part[$0]) }),
              let unit = Range(match.range(at: 2), in: part).map({ part[$0].uppercased() }) else { return nil }
        let scale: [String: Double] = ["TB": 1_099_511_627_776, "GB": 1_073_741_824, "MB": 1_048_576]
        return Int64(number * scale[unit]!)
    }

    private static func number(after symbol: String, in text: String) -> Int? {
        guard let start = text.range(of: symbol)?.upperBound else { return nil }
        return Int(text[start...].drop { $0 == " " }.prefix { $0.isNumber })
    }
}

struct Quality {
    let name: String
    let resolution: String

    static func find(in text: String) -> Quality? {
        let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if !words.isDisjoint(with: ["4320p", "8k"]) { return Quality(name: "4320p", resolution: "7680x4320") }
        if !words.isDisjoint(with: ["2160p", "4k", "uhd"]) { return Quality(name: "2160p", resolution: "3840x2160") }
        if words.contains("1440p") { return Quality(name: "1440p", resolution: "2560x1440") }
        if words.contains("1080p") || words.contains("1080i") { return Quality(name: "1080p", resolution: "1920x1080") }
        if words.contains("720p") { return Quality(name: "720p", resolution: "1280x720") }
        if !words.isDisjoint(with: ["576p", "480p"]) { return Quality(name: "480p", resolution: "854x480") }
        return nil
    }
}
