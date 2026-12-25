import Combine
import Foundation
import StreamifyCore
import SwiftUI

@MainActor
final class HomeModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        let id: String
        var titles: [Title]
    }

    /// What the main card shows.
    struct Featured: Equatable {
        static let ratio: CGFloat = 3 / 4
        static let length: CGFloat = 560
        /// Large pictures of a title, the best one first.
        static func artworks(of title: Title) -> [String] { [title.cover, title.backdrop, title.poster].compactMap { $0 } }

        let title: Title
        /// Where to go on, when it comes from Continue Watching.
        var ref: MediaRef?
    }

    @Published private(set) var watching: [ContinueItem] = []
    @Published private(set) var list: [Title] = []
    @Published private(set) var trending: [Title] = []
    @Published private(set) var genres: [Row] = []
    @Published private(set) var featured: Featured?
    @Published private(set) var problem: String?

    private let services: AppServices
    private var feeds: [String: [Title]] = [:]
    private var genreTasks: [Task<Void, Never>] = []
    private var featuredTask: Task<Void, Never>?
    private var settingsWatcher: AnyCancellable?

    init(services: AppServices) {
        self.services = services
        let database = services.database
        follow(database.observeContinueWatching()) { $0.watching = $1 }
        follow(database.observeList()) { $0.list = $1 }
        follow(database.observeFeed(FeedKind.trending.name)) { model, feed in
            model.trending = feed.titles
            model.pickFeatured()
        }
        // Also runs right away with the current values.
        settingsWatcher = services.settings.$genres.combineLatest(services.settings.$tmdbKey)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] genres, _ in self?.show(Self.shown(genres)) }
    }

    private func follow<Value>(_ stream: AsyncThrowingStream<Value, Error>, _ update: @escaping (HomeModel, Value) -> Void) {
        Task { [weak self] in
            do {
                for try await value in stream {
                    guard let self else { return }
                    update(self, value)
                }
            } catch {
                AppLog.write("Home: \(error)")
            }
        }
    }

    private static func shown(_ genres: [Genre]) -> [Genre] { genres.isEmpty ? [.action, .comedy, .drama, .sciFi] : genres }

    private func show(_ chosen: [Genre]) {
        genreTasks.forEach { $0.cancel() }
        feeds = [:]
        genres = chosen.map { Row(id: $0.rawValue, titles: []) }
        genreTasks = chosen.flatMap { genre in
            TitleKind.allCases.map { kind in
                let name = FeedKind.genre(genre, kind).name
                let stream = services.database.observeFeed(name)
                return Task { [weak self] in
                    do {
                        for try await feed in stream {
                            guard let self, !Task.isCancelled else { return }
                            self.feeds[name] = feed.titles
                            self.fill(genre)
                        }
                    } catch {}
                }
            }
        }
        Task { await refresh(chosen) }
    }

    /// Movies and shows of a genre take turns in one row.
    private func fill(_ genre: Genre) {
        guard let index = genres.firstIndex(where: { $0.id == genre.rawValue }) else { return }
        let movies = feeds[FeedKind.genre(genre, .movie).name] ?? [], shows = feeds[FeedKind.genre(genre, .show).name] ?? []
        var mixed: [Title] = []
        for place in 0..<max(movies.count, shows.count) {
            if place < movies.count { mixed.append(movies[place]) }
            if place < shows.count { mixed.append(shows[place]) }
        }
        if genres[index].titles != mixed { genres[index].titles = mixed }
    }

    func refresh(force: Bool = false) async {
        await refresh(genres.compactMap { Genre(rawValue: $0.id) }, force: force)
    }

    private func refresh(_ chosen: [Genre], force: Bool = false) async {
        guard !services.settings.tmdbKey.isEmpty else { return }
        do {
            try await services.catalog.refreshFeeds([.trending] + chosen.flatMap { [.genre($0, .movie), .genre($0, .show)] }, force: force)
            problem = nil
        } catch {
            AppLog.write("Home: could not refresh: \(error)")
            problem = PlayerSession.text(for: error)
        }
    }

    // The main card

    /// Picks one title each time the app starts, and stays with it.
    private func pickFeatured() {
        guard featuredTask == nil, !trending.isEmpty else { return }
        featuredTask = Task {
            guard let pick = await randomTitle() else { return }
            // With a slow connection the card shows up with what is known, and its logo follows.
            let fallback = Task {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                show(pick)
            }
            let complete = await load(pick)
            fallback.cancel()
            show(complete)
        }
    }

    private func show(_ next: Featured) {
        withAnimation(.easeInOut(duration: 0.35)) { featured = next }
    }

    /// Anything from Home. One time in ten it is something from Continue Watching.
    private func randomTitle() async -> Featured? {
        let database = services.database
        if Double.random(in: 0..<1) < 0.1, let item = try? await database.continueWatching().randomElement() {
            return Featured(title: item.title, ref: item.progress.ref)
        }
        var titles = trending
        for genre in Self.shown(services.settings.genres) {
            for kind in TitleKind.allCases { titles += (try? await database.feed(FeedKind.genre(genre, kind).name))?.titles ?? [] }
        }
        return titles.filter { !Featured.artworks(of: $0).isEmpty }.randomElement().map { Featured(title: $0) }
    }

    /// Gets the logo and the large picture ready.
    private func load(_ pick: Featured) async -> Featured {
        try? await services.catalog.loadDetails(of: pick.title)
        let title = (try? await services.database.title(pick.title.id)) ?? pick.title
        if let logo = title.logo { _ = await ImageStore.shared.image(logo, size: .logo, length: TitleLogo.length) }
        for artwork in Featured.artworks(of: title) {
            if await ImageStore.shared.image(artwork, size: .largePoster, length: Featured.length) != nil { break }
        }
        return Featured(title: title, ref: pick.ref)
    }
}

@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { search() } } }
    @Published private(set) var results: [Title] = []
    @Published private(set) var message: String?
    private let services: AppServices
    private var task: Task<Void, Never>?

    init(services: AppServices) { self.services = services }

    var isEmpty: Bool { query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func search() {
        task?.cancel()
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            results = []
            message = nil
            return
        }
        task = Task {
            // Waits for a pause in typing.
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            do {
                let found = try await services.catalog.search(text)
                guard !Task.isCancelled else { return }
                results = found
                message = found.isEmpty ? "Nothing found" : nil
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                message = PlayerSession.text(for: error)
            }
        }
    }
}
