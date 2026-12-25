import Foundation

enum HDRText {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(^|[^A-Za-z0-9])(HDR10\+?|HDR|HLG|PQ|DV|DOVI|Dolby[\s.]+Vision)([^A-Za-z0-9]|$)"#, options: .caseInsensitive
    )

    static func matches(_ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let dolbyVision = try! NSRegularExpression(
        pattern: #"(^|[^A-Za-z0-9])(DV|DOVI|Dolby[\s.]+Vision)([^A-Za-z0-9]|$)"#, options: .caseInsensitive
    )

    static func isDolbyVision(_ text: String) -> Bool {
        dolbyVision.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// A stream, a download or a file, as far as the picture goes.
public protocol VideoVersion: Sendable {
    /// Like `1080p`, or nil when it isn't known.
    var quality: String? { get }
    /// `HDR` or `Dolby Vision`, or nil for a normal picture.
    var range: String? { get }
}

public enum VideoRange {
    /// The one name for it everywhere in the app, or nil for a normal picture.
    public static func name(isHDR: Bool, isDolbyVision: Bool) -> String? { isDolbyVision ? "Dolby Vision" : isHDR ? "HDR" : nil }
}

enum StreamLink {
    /// Reads the torrent hash, file number and file name out of a Torrentio link.
    static func identity(from link: String) -> StreamIdentity {
        guard let url = URL(string: link) else { return StreamIdentity() }
        let parts = url.pathComponents.filter { $0 != "/" }.map { $0.removingPercentEncoding ?? $0 }
        let hash = parts.first { $0.count == 40 && $0.allSatisfy(\.isHexDigit) }?.lowercased()
        guard let hash else { return StreamIdentity(fileName: parts.last) }
        let after = parts.drop { $0.lowercased() != hash }.dropFirst()
        return StreamIdentity(infoHash: hash, fileIndex: after.compactMap(Int.init).first, fileName: parts.last)
    }

    /// Torrentio answers with a short error video when the debrid service can't deliver the file.
    /// Returns that video's name, like `failed_access_v2`, or nil for a real file.
    static func refusal(_ url: URL) -> String? {
        let isErrorVideo = url.host?.hasSuffix("strem.fun") == true && url.path.hasPrefix("/videos/")
        guard isErrorVideo || url.path.lowercased().contains("/failed_") else { return nil }
        return url.deletingPathExtension().lastPathComponent
    }
}

enum VideoFormat {
    static let all: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm", "avi"]

    static func isVideoFile(_ name: String) -> Bool {
        all.contains((name as NSString).pathExtension.lowercased())
    }
}

enum DownloadPath {
    /// Keeps the 1.x layout: `<title>/season_1_episode_2/1080p_ab12cd34.mkv`.
    static func make(folder: String, ref: MediaRef, quality: String?, id: String, link: String?) -> String {
        let short = id.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let label = (quality ?? "video").lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        let ending = link.flatMap { URL(string: $0)?.pathExtension.lowercased() } ?? ""
        let container = VideoFormat.all.contains(ending) ? ending : "mkv"
        var parts = [folder]
        if let season = ref.season, let episode = ref.episode { parts.append("season_\(season)_episode_\(episode)") }
        parts.append("\(label)_\(short).\(container)")
        return parts.joined(separator: "/")
    }
}
