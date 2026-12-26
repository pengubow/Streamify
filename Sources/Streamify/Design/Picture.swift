import ImageIO
import StreamifyCore
import SwiftUI
import UIKit

/// Loads pictures at the size they are shown, so a row of posters doesn't hold full-size images.
final class ImageStore: @unchecked Sendable {
    static let shared = ImageStore()

    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var running: [String: Task<UIImage?, Never>] = [:]
    private let session: URLSession

    private init() {
        memory.totalCostLimit = 96 << 20
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 400 << 20, directory: nil)
        // TMDB never changes a picture behind the same address.
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration)
    }

    private func key(_ url: URL, _ pixels: Int) -> String { "\(pixels) \(url.absoluteString)" }

    func cached(_ url: URL, pixels: Int) -> UIImage? {
        memory.object(forKey: key(url, pixels) as NSString)
    }

    @MainActor
    func cached(_ artwork: String, size: Artwork.Size, length: CGFloat) -> UIImage? {
        Artwork.url(for: artwork, size: size, contentDirectory: AppServices.contentFolder).flatMap { cached($0, pixels: Int(length * UIScreen.main.scale)) }
    }

    @MainActor
    func image(_ artwork: String, size: Artwork.Size, length: CGFloat) async -> UIImage? {
        guard let url = Artwork.url(for: artwork, size: size, contentDirectory: AppServices.contentFolder) else { return nil }
        let image = await image(url, pixels: Int(length * UIScreen.main.scale))
        if image == nil { AppLog.write("Picture: \(url.lastPathComponent) (\(size.rawValue)) did not load") }
        return image
    }

    func image(_ url: URL, pixels: Int) async -> UIImage? {
        if let image = cached(url, pixels: pixels) { return image }
        let key = key(url, pixels)
        let task = lock.withLock { () -> Task<UIImage?, Never> in
            if let task = running[key] { return task }
            let task = Task.detached(priority: .userInitiated) { [self] in
                let image = await load(url, pixels: pixels)
                if let image { memory.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4)) }
                lock.withLock { running[key] = nil }
                return image
            }
            running[key] = task
            return task
        }
        return await task.value
    }

    // iOS may empty the normal cache at any time, so pictures of downloads are kept in a folder of their own.
    private static let keptFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Streamify/Pictures", isDirectory: true)

    private static func keptFile(_ url: URL) -> URL {
        keptFolder.appendingPathComponent(url.pathComponents.suffix(2).joined(separator: "_"))
    }

    /// Saves these pictures for offline use and removes ones that were kept before and aren't needed any more.
    func keep(only urls: [URL]) async {
        let files = FileManager.default
        try? files.createDirectory(at: Self.keptFolder, withIntermediateDirectories: true)
        let wanted = Dictionary(urls.filter { !$0.isFileURL }.map { (Self.keptFile($0).lastPathComponent, $0) }) { first, _ in first }
        for name in (try? files.contentsOfDirectory(atPath: Self.keptFolder.path)) ?? [] where wanted[name] == nil {
            try? files.removeItem(at: Self.keptFolder.appendingPathComponent(name))
        }
        for (name, url) in wanted {
            let file = Self.keptFolder.appendingPathComponent(name)
            guard !Task.isCancelled else { return }
            guard !files.fileExists(atPath: file.path), let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            try? data.write(to: file, options: .atomic)
        }
    }

    private func load(_ url: URL, pixels: Int) async -> UIImage? {
        let source: CGImageSource?
        if !url.isFileURL, let kept = CGImageSourceCreateWithURL(Self.keptFile(url) as CFURL, nil), CGImageSourceGetCount(kept) > 0 {
            source = kept
        } else if url.isFileURL {
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        } else {
            guard let data = await download(url) else { return nil }
            source = CGImageSourceCreateWithData(data as CFData, nil)
        }
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// Tries once more after a hiccup of the connection, but not when the picture doesn't exist.
    private func download(_ url: URL) async -> Data? {
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            guard let (data, response) = try? await session.data(from: url) else { continue }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return data }
            if status < 500, status != 429 { return nil }
        }
        return nil
    }
}

/// A picture that fills its frame. Shows nothing until it has loaded, or `missing` when there is none.
/// With several, the first one that loads is used.
struct Picture<Missing: View>: View {
    let artworks: [String]
    let size: Artwork.Size
    /// The longest side in points.
    let length: CGFloat
    var fits = false
    @ViewBuilder let missing: Missing
    @State private var image: UIImage?
    @State private var hasFailed = false

    init(artworks: [String?], size: Artwork.Size, length: CGFloat, fits: Bool = false, @ViewBuilder missing: () -> Missing) {
        self.artworks = artworks.compactMap { $0 }.filter { !$0.isEmpty }
        self.size = size
        self.length = length
        self.fits = fits
        self.missing = missing()
    }

    init(artwork: String?, size: Artwork.Size, length: CGFloat, fits: Bool = false, @ViewBuilder missing: () -> Missing) {
        self.init(artworks: [artwork], size: size, length: length, fits: fits, missing: missing)
    }

    var body: some View {
        // A picture that is in memory is there from the first frame on.
        let shown = image ?? artworks.first.flatMap { ImageStore.shared.cached($0, size: size, length: length) }
        ZStack {
            if let shown {
                Image(uiImage: shown).resizable().aspectRatio(contentMode: fits ? .fit : .fill).transition(.opacity)
            } else if artworks.isEmpty || hasFailed {
                missing
            }
        }
        .task(id: artworks) {
            hasFailed = false
            if artworks.isEmpty { image = nil }
            // Stored even though `body` looks there too: it may have been loaded for someone else since this was drawn.
            if let ready = artworks.first.flatMap({ ImageStore.shared.cached($0, size: size, length: length) }) { return image = ready }
            // An earlier picture of the same title stays until a better one is here.
            for artwork in artworks {
                let loaded = await ImageStore.shared.image(artwork, size: size, length: length)
                guard !Task.isCancelled else { return }
                if let loaded { return withAnimation(.quick) { image = loaded } }
            }
            hasFailed = image == nil
        }
        .accessibilityHidden(true)
    }
}

extension Picture where Missing == EmptyView {
    init(artwork: String?, size: Artwork.Size, length: CGFloat, fits: Bool = false) {
        self.init(artworks: [artwork], size: size, length: length, fits: fits) { EmptyView() }
    }

    init(artworks: [String?], size: Artwork.Size, length: CGFloat) {
        self.init(artworks: artworks, size: size, length: length) { EmptyView() }
    }
}

/// A 2:3 poster. The name only shows when there is no picture.
struct Poster: View {
    /// The same everywhere, so every place shares one picture in memory.
    static let length: CGFloat = 195
    let title: Title
    var width: CGFloat? = Metrics.posterWidth

    var body: some View {
        Color.row
            .aspectRatio(2 / 3, contentMode: .fit)
            .frame(width: width)
            .overlay {
                Picture(artwork: title.poster, size: .poster, length: Self.length) {
                    Text(title.name).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.center).padding(10)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Metrics.posterRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.posterRadius, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1))
            .accessibilityElement()
            .accessibilityLabel(title.name)
    }
}

/// The title's own lettering from TMDB, or its name when there is none.
struct TitleLogo: View {
    static let length: CGFloat = 320
    static let height: CGFloat = 92
    let title: Title
    var fontSize: CGFloat = 34
    /// Tells how large the lettering itself is, inside of its frame.
    var onSize: (CGSize) -> Void = { _ in }

    var body: some View {
        Picture(artwork: title.logo, size: .logo, length: Self.length, fits: true) {
            Text(title.name)
                .font(.system(size: fontSize, weight: .heavy))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.6)
        }
        .background(GeometryReader { proxy in
            Color.clear.onAppear { onSize(proxy.size) }.onChange(of: proxy.size) { onSize($0) }
        })
        .frame(maxWidth: 290)
        .frame(height: Self.height, alignment: .bottom)
        .shadow(color: .black.opacity(0.35), radius: 10)
        .accessibilityElement()
        .accessibilityLabel(title.name)
        .accessibilityAddTraits(.isHeader)
    }
}

extension Title {
    /// Year, length or number of seasons, and genre in one line.
    func summary(seasons: Int? = nil) -> String {
        var parts: [String] = []
        if let year { parts.append(year) }
        if kind == .movie, let runtime, runtime > 0 { parts.append(Format.minutes(runtime)) }
        if let seasons, seasons > 0 { parts.append(seasons == 1 ? "1 season" : "\(seasons) seasons") }
        if let genre = genres.first { parts.append(genre) }
        return parts.joined(separator: " · ")
    }
}

enum Format {
    static func minutes(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) min" : minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// Like `1:02:09` or `4:31`.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(max(0, seconds))
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    static func left(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds))) s left" }
        return minutes(Int((seconds / 60).rounded(.up))) + " left"
    }

    static func language(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code)?.capitalized ?? code.uppercased()
    }
}
