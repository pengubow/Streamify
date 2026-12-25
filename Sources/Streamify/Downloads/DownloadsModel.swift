import Combine
import Foundation
import StreamifyCore

/// Speed and progress, apart from the list so only the moving parts redraw.
@MainActor
final class LiveDownloads: ObservableObject {
    @Published fileprivate(set) var activity: [String: DownloadActivity] = [:]

    func fraction(of download: Download) -> Double { activity[download.id]?.fraction ?? download.fraction }
}

/// What the app is downloading and has downloaded.
@MainActor
final class DownloadsModel: ObservableObject {
    /// One downloaded version of a movie or episode. There can be several.
    enum Version: Identifiable {
        case waiting(Download)
        case done(MediaFile)

        var id: String { switch self { case .waiting(let download): return download.id; case .done(let file): return "file/\(file.id)" } }
        var video: any VideoVersion { switch self { case .waiting(let download): return download; case .done(let file): return file } }
        var stream: StreamIdentity? { switch self { case .waiting(let download): return download.stream; case .done(let file): return file.stream } }
    }

    @Published private(set) var library = DownloadLibrary()
    @Published private(set) var hasLoaded = false
    /// Movies and episodes whose stream is being looked up before their download can start.
    @Published private(set) var looking = Set<String>()
    @Published var problem: String?
    let live = LiveDownloads()

    private let services: AppServices
    private var pictureTask: Task<Void, Never>?

    init(services: AppServices) {
        self.services = services
        let database = services.database, queue = services.downloads
        Task { [weak self] in
            do {
                for try await library in database.observeDownloadLibrary() {
                    let hasChanged = self?.hasLoaded != true || self?.library.ids != library.ids
                    self?.library = library
                    self?.hasLoaded = true
                    if hasChanged { self?.keepPictures() }
                    services.keepAlive.update(hasDownloads: library.waiting.contains { $0.download.state == .running || $0.download.state == .queued })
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
        let names = library.waiting.map { Self.picture($0.title, $0.episode) } + library.finished.map { Self.picture($0.title, $0.episode) }
        let urls = names.compactMap { Artwork.url(for: $0, size: .still, contentDirectory: AppServices.contentFolder) }
        pictureTask?.cancel()
        pictureTask = Task.detached(priority: .utility) { await ImageStore.shared.keep(only: urls) }
    }

    func versions(of ref: MediaRef) -> [Version] {
        library.waiting.map(\.download).filter { $0.key == ref.key }.map(Version.waiting) + library.finished.map(\.file).filter { $0.key == ref.key }.map(Version.done)
    }

    func version(_ option: StreamOption, of ref: MediaRef) -> Version? {
        versions(of: ref).first { $0.stream?.isSameFile(as: option.identity) == true }
    }

    /// Downloads the given stream, or the one Play would pick.
    func start(_ ref: MediaRef, stream: StreamOption? = nil) {
        guard stream != nil || looking.insert(ref.key).inserted else { return }
        Haptic.tap()
        Task {
            defer { if stream == nil { looking.remove(ref.key) } }
            do { try await add(ref, stream) } catch { problem = PlayerSession.text(for: error) }
        }
    }

    private func add(_ ref: MediaRef, _ stream: StreamOption?) async throws {
        let picked: StreamOption
        if let stream { picked = stream } else { picked = try await services.streams.best(for: ref, preferredQuality: services.settings.quality) }
        try await services.downloads.add(picked, for: ref)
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
