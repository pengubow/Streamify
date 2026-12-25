import Foundation

/// Asks for the streams of a movie or episode and opens the best one that works.
public actor StreamFinder {
    private let database: AppDatabase
    private let catalog: Catalog
    private let torrentio: Torrentio
    private let languages: @Sendable () -> [String]
    private var recent: [String: (date: Date, options: [StreamOption])] = [:]
    private var running: [String: Task<[StreamOption], Error>] = [:]

    /// Lists stay useful for the length of a visit to a title, so Play doesn't ask twice.
    private static let listAge: TimeInterval = 10 * 60

    /// `languages` gives two-letter codes, the most wanted one first.
    public init(database: AppDatabase, catalog: Catalog, torrentio: Torrentio, languages: @escaping @Sendable () -> [String] = { [] }) {
        self.database = database
        self.catalog = catalog
        self.torrentio = torrentio
        self.languages = languages
    }

    /// Every stream, the best one first.
    public func options(for ref: MediaRef, fresh: Bool = false) async throws -> [StreamOption] {
        StreamOption.sorted(try await list(for: ref, fresh: fresh), languages: languages())
    }

    private func list(for ref: MediaRef, fresh: Bool) async throws -> [StreamOption] {
        if !fresh, let saved = recent[ref.key], Date().timeIntervalSince(saved.date) < Self.listAge { return saved.options }
        if let task = running[ref.key] { return try await task.value }
        let task = Task {
            guard let imdbId = try await catalog.imdbId(for: ref.titleId) else { throw StreamError.noIMDbNumber }
            return try await torrentio.streams(imdbId: imdbId, season: ref.season, episode: ref.episode)
        }
        running[ref.key] = task
        defer { running[ref.key] = nil }
        let options = try await task.value
        recent[ref.key] = (Date(), options)
        return options
    }

    /// Order to try streams in: the one used last time, then others of the wanted quality,
    /// then everything else that is ready.
    static func ranked(_ options: [StreamOption], last: StreamIdentity?, quality: String?) -> [StreamOption] {
        let ready = options.filter(\.isReady)
        var result: [StreamOption] = []
        func add(_ matches: [StreamOption]) { for option in matches where !result.contains(option) { result.append(option) } }
        if let last { add(options.filter { $0.identity.isSameFile(as: last) }) }
        if let wanted = quality { add(ready.filter { $0.quality == wanted }) }
        add(ready)
        return result
    }

    /// The stream that Play would start with.
    public func best(for ref: MediaRef, preferredQuality: String? = nil) async throws -> StreamOption {
        guard let first = try await candidates(for: ref, preferredQuality: preferredQuality).first else { throw StreamError.nothingFound }
        return first
    }

    private func candidates(for ref: MediaRef, preferredQuality: String?) async throws -> [StreamOption] {
        let last = try await database.progress(for: ref)?.stream
        // The next episode should look like the one before it.
        let usual = try await database.progress(ofTitle: ref.titleId).lazy.compactMap { $0.stream?.quality }.first
        return Self.ranked(try await options(for: ref), last: last, quality: last?.quality ?? usual ?? preferredQuality)
    }

    /// Opens a stream for playing. Tries the next one right away when one turns out not to work.
    public func open(
        _ ref: MediaRef, chosen: StreamOption? = nil, preferredQuality: String? = nil, cache: URL, options transferOptions: Transfer.Options = .init()
    ) async throws -> (stream: StreamOption, transfer: Transfer) {
        let candidates: [StreamOption]
        if let chosen {
            candidates = [chosen]
        } else {
            candidates = Array(try await self.candidates(for: ref, preferredQuality: preferredQuality).prefix(5))
        }
        guard !candidates.isEmpty else { throw StreamError.nothingFound }
        var reason = ""
        for option in candidates {
            try Task.checkCancellation()
            do {
                let file = cache.appendingPathComponent(UUID().uuidString + ".part")
                let transfer = try await Transfer.open(link(for: option.identity, ref: ref, first: option.url), to: file, options: transferOptions)
                return (option, transfer)
            } catch let error as TransferError {
                CoreLog.write("Stream: \(option.quality ?? "unknown") did not open: \(error)")
                if case .refused(let name) = error { reason = name }
            }
        }
        throw StreamError.nothingPlayable(reason)
    }

    /// Gives a transfer its first link, and later fresh ones that lead to the same file.
    /// Torrentio's own link never expires, it just leads to a new address each time.
    /// The list is only asked for again when that stops working.
    public nonisolated func link(for identity: StreamIdentity, ref: MediaRef, first: String?) -> LinkSource {
        nonisolated(unsafe) var known = first
        nonisolated(unsafe) var uses = 0
        let lock = NSLock()
        return { [self] in
            let (saved, count) = lock.withLock { () -> (String?, Int) in
                uses += 1
                return (known, uses)
            }
            // A plain link has no torrent behind it, so there is no list to find it in again.
            if let saved, let url = URL(string: saved), count % 3 != 0 || identity.infoHash == nil { return url }
            guard let match = try await options(for: ref, fresh: true).first(where: { $0.identity.isSameFile(as: identity) }),
                  let url = URL(string: match.url) else { throw StreamError.nothingFound }
            lock.withLock { known = match.url }
            return url
        }
    }

    /// Checks a debrid key by asking for a well-known movie and following one link.
    public static func check(_ account: DebridAccount, fetch: @escaping Fetch = Networking.fetch) async -> KeyCheck {
        guard let options = try? await Torrentio(account: { account }, fetch: fetch).streams(imdbId: "tt0133093") else { return .unknown }
        guard let first = options.first(where: \.isReady) else { return .rejected }
        guard let url = URL(string: first.url) else { return .unknown }
        let connection = Connection(timeout: 20)
        defer { connection.close() }
        do {
            _ = try await connection.probe(url)
            return .works
        } catch TransferError.refused(let reason) {
            return reason.contains("access") ? .rejected : .works
        } catch TransferError.http(let status, _) {
            return [401, 403].contains(status) ? .rejected : .unknown
        } catch {
            return .unknown
        }
    }
}
