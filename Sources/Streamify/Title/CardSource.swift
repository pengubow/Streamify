import StreamifyCore
import SwiftUI

/// Where a poster is on screen, asked for only when a card opens or closes.
@MainActor
final class CardPlace {
    private static let all = NSMapTable<NSString, CardPlace>.strongToWeakObjects()

    fileprivate var proxy: GeometryProxy?
    fileprivate(set) var radius: CGFloat = 0
    fileprivate(set) var picture: (() -> UIImage?) = { nil }

    static func named(_ id: String) -> CardPlace? { all.object(forKey: id as NSString) }

    /// In the coordinates of the window. Nil when it is no longer visible.
    func frame(in bounds: CGRect) -> CGRect? {
        guard let frame = proxy?.frame(in: .global), frame.width > 1, frame.height > 1, bounds.intersects(frame) else { return nil }
        return frame
    }

    /// Runs whenever the view is drawn, so a poster that gets another title is found under its new name.
    fileprivate func remember(_ id: String, _ proxy: GeometryProxy, _ radius: CGFloat, _ picture: @escaping () -> UIImage?) -> Color {
        (self.proxy, self.radius, self.picture) = (proxy, radius, picture)
        Self.all.setObject(self, forKey: id as NSString)
        return .clear
    }
}

private struct CardSource: ViewModifier {
    let id: String
    let radius: CGFloat
    let picture: () -> UIImage?
    @State private var place = CardPlace()
    @EnvironmentObject private var router: Router

    func body(content: Content) -> some View {
        content
            // The card takes the place of the poster while it is open.
            .opacity(router.hiddenSource == id ? 0 : 1)
            .background(GeometryReader { place.remember(id, $0, radius, picture) })
    }
}

extension View {
    /// The card opened with the same id grows out of this view and goes back into it.
    func cardSource(
        _ id: String, radius: CGFloat = Metrics.posterRadius, artwork: String?, size: Artwork.Size = .poster, length: CGFloat = Metrics.posterWidth * 1.5
    ) -> some View {
        modifier(CardSource(id: id, radius: radius) { ImageStore.shared.shown(artwork, size: size, length: length) })
    }
}
