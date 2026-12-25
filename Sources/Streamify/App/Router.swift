import Combine
import StreamifyCore
import SwiftUI

struct CardRequest: Identifiable {
    /// Also names the poster the card grows out of.
    let id: String
    let title: Title
    var ref: MediaRef?
}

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
    @Published var card: CardRequest?
    @Published var isSearching = false
    /// The title whose first episode is being looked up, so its Play button can show that.
    @Published private(set) var starting: String?
    @Published var problem: String?

    private let services: AppServices
    private let player = PlayerPresenter()

    init(services: AppServices) { self.services = services }

    func open(_ title: Title, from source: String, at ref: MediaRef? = nil) {
        card = CardRequest(id: source, title: title, ref: ref)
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
