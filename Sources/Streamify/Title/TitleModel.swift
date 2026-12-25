import Combine
import Foundation
import StreamifyCore

@MainActor
final class TitleModel: ObservableObject {
    enum Streams: Equatable {
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var title: Title
    @Published private(set) var seasons: [Season] = []
    @Published private(set) var season: Int?
    @Published private(set) var episodes: [Episode] = []
    @Published private(set) var progress: [String: WatchProgress] = [:]
    @Published private(set) var isInList = false
    @Published private(set) var similar: [Title] = []
    @Published private(set) var next: Episode?
    @Published private(set) var options: [StreamOption] = []
    @Published private(set) var stream: StreamOption?
    @Published private(set) var streams = Streams.loading
    @Published private(set) var problem: String?

    /// The episode the card was opened from.
    let start: MediaRef?
    private let services: AppServices
    private var tasks: [Task<Void, Never>] = []
    private var seasonTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?

    init(title: Title, start: MediaRef?, services: AppServices) {
        self.title = title
        self.start = start
        self.services = services
    }

    /// What the big Play button starts.
    var target: MediaRef? {
        if title.kind == .movie { return MediaRef(titleId: title.id) }
        return start?.isEpisode == true ? start : next?.ref
    }

    var targetProgress: WatchProgress? { target.flatMap { progress[$0.key] }.flatMap { $0.isFinished || $0.position < 5 ? nil : $0 } }

    func appear() {
        guard tasks.isEmpty else { return }
        let database = services.database, id = title.id
        follow(database.observeTitle(id)) { model, title in if let title { model.title = title } }
        follow(database.observeIsInList(id)) { $0.isInList = $1 }
        follow(database.observeProgress(ofTitle: id)) { model, rows in
            model.progress = Dictionary(rows.map { ($0.key, $0) }) { first, _ in first }
            model.findNext()
        }
        follow(database.observeFeed(Catalog.similarFeed(for: id))) { $0.similar = $1.titles }
        if title.kind == .show {
            follow(database.observeSeasons(of: id)) { model, seasons in
                model.seasons = seasons
                if model.season == nil, let first = model.start?.season { model.show(season: first) }
                model.findNext()
            }
        }
        tasks.append(Task { [weak self] in await self?.load() })
        if title.kind == .movie { findStreams() }
    }

    func disappear() {
        (tasks + [seasonTask, streamTask].compactMap { $0 }).forEach { $0.cancel() }
        tasks = []
    }

    private func follow<Value>(_ stream: AsyncThrowingStream<Value, Error>, _ update: @escaping (TitleModel, Value) -> Void) {
        tasks.append(Task { [weak self] in
            do {
                for try await value in stream {
                    guard let self, !Task.isCancelled else { return }
                    update(self, value)
                }
            } catch { AppLog.write("Title: \(error)") }
        })
    }

    func load() async {
        problem = nil
        do {
            var first = start?.season
            if first == nil, title.kind == .show { first = try await services.database.upNext(in: title.id)?.season }
            try await services.catalog.open(title, season: first)
            findNext()
        } catch {
            guard !Task.isCancelled else { return }
            if title.detailsLoadedAt == nil { problem = PlayerSession.text(for: error) }
        }
    }

    private func findNext() {
        guard title.kind == .show else { return }
        Task {
            guard let episode = try? await services.database.upNext(in: title.id), episode != next else { return }
            next = episode
            if season == nil { show(season: start?.season ?? episode.season) }
            findStreams()
        }
    }

    func show(season number: Int) {
        guard season != number else { return }
        season = number
        seasonTask?.cancel()
        let database = services.database, catalog = services.catalog, id = title.id
        seasonTask = Task { [weak self] in
            // Shows what is saved at once, and the rest as soon as it arrives.
            async let loading: Void = { try? await catalog.loadSeason(number, of: id) }()
            do {
                for try await list in database.observeEpisodes(of: id, season: number) {
                    guard let self, !Task.isCancelled else { return }
                    self.episodes = list
                }
            } catch {}
            _ = await loading
        }
    }

    // Streams

    /// Looked up as soon as the card opens, so Play can start right away.
    private func findStreams() {
        guard let target, services.settings.debrid != nil, foundFor != target.key else { return }
        streamTask?.cancel()
        foundFor = nil
        picked = nil
        streams = .loading
        options = []
        stream = nil
        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                let best = try await self.services.streams.best(for: target, preferredQuality: self.services.settings.quality)
                let options = try await self.services.streams.options(for: target)
                guard !Task.isCancelled else { return }
                self.stream = best
                self.options = options
                self.streams = .ready
                self.foundFor = target.key
            } catch {
                guard !Task.isCancelled else { return }
                self.streams = .failed(PlayerSession.text(for: error))
            }
        }
    }

    /// What `options` belongs to.
    private var foundFor: String?

    /// Set only after picking one by hand. Otherwise the player chooses, and can move on if it fails.
    private(set) var picked: StreamOption?

    func pick(_ option: StreamOption) {
        stream = option
        picked = option
    }

    func setFinished(_ isFinished: Bool, _ ref: MediaRef) {
        Task { try? await services.database.setFinished(isFinished, for: ref) }
    }
}
