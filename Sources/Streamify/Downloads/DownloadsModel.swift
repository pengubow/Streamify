import Combine
import Foundation
import StreamifyCore

/// Speed and progress, apart from the list so only the moving parts redraw.
@MainActor
final class LiveDownloads: ObservableObject {
    @Published fileprivate(set) var activity: [String: DownloadActivity] = [:]
}

/// What the app is downloading and has downloaded.
@MainActor
final class DownloadsModel: ObservableObject {
    enum Status: Equatable {
        case none
        case waiting(Download)
        case done(MediaFile)
    }

    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var finished: [FinishedItem] = []
    @Published private(set) var hasLoaded = false
    /// Movies and episodes whose stream is being looked up before their download can start.
    @Published private(set) var looking = Set<String>()
    @Published var problem: String?
    let live = LiveDownloads()

    private let services: AppServices
    private var seasonTask: Task<Void, Never>?
    private var pictureTask: Task<Void, Never>?

    init(services: AppServices) {
        self.services = services
        let database = services.database, queue = services.downloads
        Task { [weak self] in
            do {
                for try await items in database.observeDownloads() {
                    let hasChanged = self?.items.map(\.id) != items.map(\.id)
                    self?.items = items
                    if hasChanged { self?.keepPictures() }
                }
            } catch { AppLog.write("Downloads: \(error)") }
        }
        Task { [weak self] in
            do {
                for try await finished in database.observeFinishedVideos() {
                    self?.finished = finished
                    self?.hasLoaded = true
                    self?.keepPictures()
                }
            } catch { AppLog.write("Downloads: \(error)") }
        }
        Task { [weak live] in
            for await activity in await queue.activityUpdates() { live?.activity = activity }
        }
    }

    /// The picture in a row on the Downloads screen.
    static func picture(_ title: Title, _ episode: Episode?) -> String? { episode?.still ?? title.backdrop ?? title.poster }

    private func keepPictures() {
        guard hasLoaded else { return }
        let names = items.map { Self.picture($0.title, $0.episode) } + finished.map { Self.picture($0.title, $0.episode) }
        let urls = names.compactMap { Artwork.url(for: $0, size: .still, contentDirectory: AppServices.contentFolder) }
        pictureTask?.cancel()
        pictureTask = Task.detached(priority: .utility) { await ImageStore.shared.keep(only: urls) }
    }

    func status(of ref: MediaRef) -> Status {
        if let item = items.first(where: { $0.download.key == ref.key }) { return .waiting(item.download) }
        if let item = finished.first(where: { $0.file.key == ref.key }) { return .done(item.file) }
        return .none
    }

    /// Downloads the given stream, or the one Play would pick.
    func start(_ ref: MediaRef, stream: StreamOption? = nil) {
        guard looking.insert(ref.key).inserted else { return }
        Haptic.tap()
        Task {
            defer { looking.remove(ref.key) }
            do { try await add(ref, stream) } catch { problem = PlayerSession.text(for: error) }
        }
    }

    private func add(_ ref: MediaRef, _ stream: StreamOption?) async throws {
        let picked: StreamOption
        if let stream { picked = stream } else { picked = try await services.streams.best(for: ref, preferredQuality: services.settings.quality) }
        try await services.downloads.add(picked, for: ref)
    }

    /// Looks up one episode after the other, to be easy on Torrentio.
    func start(_ episodes: [Episode]) {
        let wanted = episodes.map(\.ref).filter { status(of: $0) == .none }
        guard !wanted.isEmpty else { return }
        Haptic.tap()
        looking.formUnion(wanted.map(\.key))
        let earlier = seasonTask
        seasonTask = Task {
            await earlier?.value
            var missing = 0
            for ref in wanted {
                do { try await add(ref, nil) } catch { missing += 1 }
                looking.remove(ref.key)
            }
            if missing > 0 { problem = missing == wanted.count ? "No streams found." : "\(missing) episodes have no stream yet." }
        }
    }

    func pause(_ id: String) { run { try await $0.pause(id) } }
    func resume(_ id: String) { run { try await $0.resume(id) } }
    func cancel(_ id: String) { run { try await $0.cancel(id) } }
    func delete(_ file: MediaFile) { run { try await $0.delete(file) } }

    private func run(_ action: @escaping (DownloadQueue) async throws -> Void) {
        let queue = services.downloads
        Task {
            do { try await action(queue) } catch {
                AppLog.write("Downloads: \(error)")
                problem = "That did not work. Try again."
            }
        }
    }

    static func text(forError code: String?) -> String {
        switch code {
        case "network": return "Waiting for a connection"
        case "noSpace": return "Not enough space"
        case "badKey", "noAccount": return "Debrid key not accepted"
        case "notFound": return "No longer available"
        case "refused": return "Not ready at your debrid service"
        case "fileChanged": return "The file changed. Start again"
        default: return "Failed"
        }
    }
}
