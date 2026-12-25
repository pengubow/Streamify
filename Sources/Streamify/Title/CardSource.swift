import StreamifyCore
import SwiftUI

/// Where a poster is on screen, asked for only when a card opens or closes.
@MainActor
final class CardPlace {
    private static let all = NSMapTable<NSString, CardPlace>.strongToWeakObjects()

    fileprivate var proxy: GeometryProxy?
    fileprivate(set) var radius: CGFloat = 0
    /// A copy of the view with its texts and buttons, for the card to turn into.
    fileprivate(set) var cover: () -> AnyView = { AnyView(EmptyView()) }

    static func named(_ id: String) -> CardPlace? { all.object(forKey: id as NSString) }

    /// In the coordinates of the window. Nil when it is no longer visible.
    func frame(in bounds: CGRect) -> CGRect? {
        guard let frame = proxy?.frame(in: .global), frame.width > 1, frame.height > 1, bounds.intersects(frame) else { return nil }
        return frame
    }

    /// Runs whenever the view is drawn, so a poster that gets another title is found under its new name.
    fileprivate func remember(_ id: String, _ proxy: GeometryProxy, _ radius: CGFloat, _ cover: @escaping () -> AnyView) -> Color {
        (self.proxy, self.radius, self.cover) = (proxy, radius, cover)
        Self.all.setObject(self, forKey: id as NSString)
        return .clear
    }
}

private struct CardSource: ViewModifier {
    let id: String
    let radius: CGFloat
    let cover: () -> AnyView
    @State private var place = CardPlace()
    @EnvironmentObject private var router: Router

    func body(content: Content) -> some View {
        content
            // The card takes the place of the poster while it is open.
            .opacity(router.hiddenSource == id ? 0 : 1)
            .background(GeometryReader { place.remember(id, $0, radius, cover) })
    }
}

extension View {
    /// The card opened with the same id grows out of this view and goes back into it. `cover` has to look the same as the view.
    func cardSource(_ id: String, radius: CGFloat = Metrics.posterRadius, @ViewBuilder cover: @escaping () -> some View) -> some View {
        modifier(CardSource(id: id, radius: radius) { AnyView(cover()) })
    }
}
