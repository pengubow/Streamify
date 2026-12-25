import Combine
import StreamifyCore
import SwiftUI

enum AppTab: Int, CaseIterable, Identifiable {
    case home, downloads, settings

    var id: Int { rawValue }
    var name: String { ["Home", "Downloads", "Settings"][rawValue] }
    var icon: String { ["house.fill", "arrow.down.circle.fill", "gearshape.fill"][rawValue] }
}

/// Opens cards and the player from anywhere in the app.
@MainActor
final class Router: ObservableObject {
    @Published var tab = AppTab.home
    @Published private(set) var card: CardController?
    var isCardOpen: Bool { card != nil }
    /// The bars make room while a card covers the screen, and come back as soon as it starts to close.
    @Published private(set) var areBarsAway = false
    /// The poster that the open card came from.
    @Published private(set) var hiddenSource: String?
    @Published var picking: VersionRequest?
    @Published var choosing: SourceChoice?
    @Published var isSearching = false
    /// The title whose first episode is being looked up, so its Play button can show that.
    @Published private(set) var starting: String?
    @Published var problem: String?

    let downloads: DownloadsModel
    private let services: AppServices
    private let player = PlayerPresenter()

    init(services: AppServices) {
        self.services = services
        downloads = DownloadsModel(services: services)
    }

    /// `source` names the poster that the card grows out of.
    func open(_ title: Title, from source: String, at ref: MediaRef? = nil) {
        guard !isCardOpen else { return }
        let state = CardState()
        let page = TitleCard(title: title, start: ref, state: state)
            .modifier(Prompts(isCard: true))
            .environmentObject(self)
            .environmentObject(downloads)
            .environmentObject(services)
            .environmentObject(services.settings)
            .foregroundStyle(.white)
            .tint(.white)
        card = CardController(source: source, state: state, page: AnyView(page)) { [weak self] stage in
            switch stage {
            case .growing: self?.areBarsAway = true
            case .covering: self?.hiddenSource = source
            case .shrinking: self?.areBarsAway = false
            case .landed: self?.hiddenSource = nil
            case .gone: self?.card = nil
            }
        }
    }

    /// Shows the versions of a movie or episode and downloads the picked one.
    func download(_ ref: MediaRef, name: String) {
        picking = VersionRequest(ref: ref, name: name, isForDownload: true) { [downloads] in downloads.start(ref, stream: $0) }
    }

    /// `saved` is the ID of a certain download, and `stream` a version that was picked by hand.
    func play(_ title: Title, _ ref: MediaRef? = nil, stream: StreamOption? = nil, saved: String? = nil) {
        if let ref = ref ?? (title.kind == .movie ? MediaRef(titleId: title.id) : nil) {
            let start = { [player, services, downloads] (stream: StreamOption?, saved: String?) in
                player.present(PlayerSession(title: title, ref: ref, chosen: stream, saved: saved, services: services), downloads)
            }
            guard let stream, case .done(let file)? = downloads.version(stream, of: ref) else { return start(stream, saved) }
            choosing = SourceChoice(playDownload: { start(nil, file.id) }, stream: { start(stream, nil) })
            return
        }
        guard starting == nil else { return }
        starting = title.id
        Task {
            defer { starting = nil }
            do {
                if try await services.database.upNext(in: title.id) == nil { try await services.catalog.open(title) }
                guard let episode = try await services.database.upNext(in: title.id) else {
                    problem = "No episodes found."
                    return
                }
                player.present(PlayerSession(title: title, ref: episode.ref, chosen: stream, services: services), downloads)
            } catch {
                problem = PlayerSession.text(for: error)
            }
        }
    }

    func toggleList(_ title: Title, isInList: Bool) {
        Haptic.tap()
        Task {
            if isInList { try? await services.database.removeFromList(title.id) } else { try? await services.catalog.addToList(title) }
        }
    }
}

/// Foundation has a `Progress` of its own.
typealias WatchProgress = StreamifyCore.Progress
