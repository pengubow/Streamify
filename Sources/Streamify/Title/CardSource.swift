import StreamifyCore
import SwiftUI

/// Where a poster is on screen, asked for only when a card opens or closes.
@MainActor
final class CardPlace {
    private static let all = NSMapTable<NSString, CardPlace>.strongToWeakObjects()

    fileprivate var proxy: GeometryProxy?
    fileprivate(set) var radius: CGFloat = 0
    fileprivate(set) var hasShadow = false
    /// A copy of the view with its texts and buttons, for the card to turn into.
    fileprivate(set) var cover: () -> AnyView = { AnyView(EmptyView()) }

    static func named(_ id: String) -> CardPlace? { all.object(forKey: id as NSString) }

    /// In the coordinates of `view`. Nil when the poster is not on screen any more.
    func frame(in view: UIView) -> CGRect? {
        guard let frame = proxy?.frame(in: .global), frame.width > 1, frame.height > 1 else { return nil }
        let place = view.convert(frame, from: nil)
        return view.bounds.intersects(place) ? place : nil
    }

    /// Runs whenever the view is drawn, so a poster that gets another title is found under its new name.
    fileprivate func remember(_ source: CardSource, _ proxy: GeometryProxy) -> Color {
        (self.proxy, radius, hasShadow, cover) = (proxy, source.radius, source.hasShadow, source.cover)
        Self.all.setObject(self, forKey: source.id as NSString)
        return .clear
    }
}

private struct CardSource: ViewModifier {
    let id: String
    let radius: CGFloat
    let hasShadow: Bool
    let cover: () -> AnyView
    @State private var place = CardPlace()
    @EnvironmentObject private var router: Router

    func body(content: Content) -> some View {
        content
            .background { if hasShadow { CardShadow(radius: radius) } }
            // The card takes the place of the poster while it is open.
            .opacity(router.hiddenSource == id ? 0 : 1)
            .background(GeometryReader { place.remember(self, $0) })
    }
}

extension View {
    /// The card opened with the same id grows out of this view and goes back into it. `cover` has to look the same as the view.
    func cardSource(
        _ id: String, radius: CGFloat = Metrics.posterRadius, hasShadow: Bool = false, @ViewBuilder cover: @escaping () -> some View
    ) -> some View {
        modifier(CardSource(id: id, radius: radius, hasShadow: hasShadow) { AnyView(cover()) })
    }
}

/// The soft shadow below the main card. The card on its way back carries the same one.
final class CardShadowView: UIView {
    private let radius: CGFloat

    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 22
        layer.shadowOffset = CGSize(width: 0, height: 12)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }

    func resize(_ size: CGSize) {
        guard bounds.size != size else { return }
        bounds = CGRect(origin: .zero, size: size)
        layoutIfNeeded()
    }

    /// Stretches the shadow to lie below `frame`.
    func cover(_ frame: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        center = CGPoint(x: frame.midX, y: frame.midY)
        transform = CGAffineTransform(scaleX: frame.width / bounds.width, y: frame.height / bounds.height)
    }
}

private struct CardShadow: UIViewRepresentable {
    let radius: CGFloat
    func makeUIView(context: Context) -> CardShadowView { CardShadowView(radius: radius) }
    func updateUIView(_ view: CardShadowView, context: Context) {}
}
