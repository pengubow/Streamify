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
    @Published private(set) var isCardOpen = false
    /// The poster that the open card came from.
    @Published private(set) var hiddenSource: String?
    @Published var picking: VersionRequest?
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
        guard !isCardOpen, let top = PlayerPresenter.topController else { return }
        isCardOpen = true
        let state = CardState()
        let page = TitleCard(title: title, start: ref, state: state)
            .modifier(Prompts(isCard: true))
            .environmentObject(self)
            .environmentObject(downloads)
            .environmentObject(services)
            .environmentObject(services.settings)
            .foregroundStyle(.white)
            .tint(.white)
        let card = CardController(source: source, state: state, page: AnyView(page)) { [weak self] in
            self?.hiddenSource = source
        } onLand: { [weak self] in
            self?.hiddenSource = nil
        } onClose: { [weak self] in
            self?.isCardOpen = false
        }
        top.present(card, animated: false)
    }

    /// Shows the versions of a movie or episode and downloads the picked one.
    func download(_ ref: MediaRef, name: String) {
        picking = VersionRequest(ref: ref, name: name) { [downloads] in downloads.start(ref, stream: $0) }
    }

    func play(_ title: Title, _ ref: MediaRef? = nil, stream: StreamOption? = nil) {
        if let ref = ref ?? (title.kind == .movie ? MediaRef(titleId: title.id) : nil) {
            player.present(PlayerSession(title: title, ref: ref, chosen: stream, services: services))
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
                player.present(PlayerSession(title: title, ref: episode.ref, chosen: stream, services: services))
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
