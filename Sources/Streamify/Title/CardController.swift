import SwiftUI
import UIKit

/// Tells the page inside the card when to show its buttons.
@MainActor
final class CardState: ObservableObject {
    @Published fileprivate(set) var isOpen = false
    /// Room for the status bar.
    @Published fileprivate(set) var top: CGFloat = 0
    fileprivate(set) var close: () -> Void = {}
}

enum CardStage {
    case growing
    /// The poster is hidden behind the card.
    case covering
    case shrinking
    /// The card lies exactly on its poster again.
    case landed
    case gone
}

/// Where an open card is drawn: above the content of its screen, and below the bars.
struct CardLayer: View {
    let tab: AppTab
    @EnvironmentObject private var router: Router

    var body: some View {
        if router.tab == tab, let card = router.card {
            Host(controller: card).id(ObjectIdentifier(card)).ignoresSafeArea().transition(.identity)
        }
    }

    private struct Host: UIViewControllerRepresentable {
        let controller: CardController
        func makeUIViewController(context: Context) -> CardController { controller }
        func updateUIViewController(_ controller: CardController, context: Context) {}
    }
}

/// Shows a page over the whole screen. It grows out of a poster, can be pulled down with a finger,
/// and goes back into the poster when let go.
final class CardController: UIViewController, UIGestureRecognizerDelegate {
    private enum Phase { case small, open, pulled, closing }

    /// The place of the poster, and how much the page has to shrink to be as wide.
    private struct Spot {
        let frame: CGRect
        let radius: CGFloat
        let scale: CGFloat
        /// The height of the poster, measured on the unscaled page.
        var height: CGFloat { frame.height / scale }
    }

    /// Close to the corners of the screen itself, so they only show while the card moves.
    private static let edgeRadius: CGFloat = 44

    private let source: String
    private let state: CardState
    private let page: UIHostingController<AnyView>
    private let onStage: (CardStage) -> Void

    private let dim = UIView()
    private let card = UIView()
    /// Looks like the poster and lies on top of the page while the card is small.
    private var cover: UIHostingController<AnyView>?
    /// Only for posters that have a shadow.
    private var shadow: CardShadowView?
    private var phase = Phase.small
    private weak var scroll: UIScrollView?
    private var startedAtTop = false
    private var pullStart = CGPoint.zero
    private var pullBase = CGPoint.zero

    init(source: String, state: CardState, page: AnyView, onStage: @escaping (CardStage) -> Void) {
        self.source = source
        self.state = state
        self.page = UIHostingController(rootView: page)
        self.onStage = onStage
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
        state.close = { [weak self] in self?.close() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        dim.backgroundColor = .black
        dim.alpha = 0
        view.addSubview(dim)

        let place = CardPlace.named(source)
        if let place, place.hasShadow {
            let shadow = CardShadowView(radius: place.radius)
            shadow.alpha = 0
            view.addSubview(shadow)
            self.shadow = shadow
        }

        card.backgroundColor = UIColor(white: 0.055, alpha: 1)
        card.clipsToBounds = true
        card.layer.cornerCurve = .continuous
        // Measured from its top edge, so the card can get shorter without the artwork in it moving.
        card.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        card.alpha = 0
        view.addSubview(card)
        add(page)
        if let place {
            let cover = UIHostingController(rootView: Self.cover(of: place))
            cover.view.isUserInteractionEnabled = false
            cover.view.accessibilityElementsHidden = true
            add(cover)
            self.cover = cover
        }

        let pan = UIPanGestureRecognizer(target: self, action: #selector(pulled))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        card.addGestureRecognizer(pan)
    }

    private func add(_ child: UIHostingController<AnyView>) {
        addChild(child)
        child.ignoreSafeArea()
        child.view.backgroundColor = .clear
        // The card changes its height while it moves. What is inside must not be squeezed along with it.
        child.view.autoresizingMask = []
        card.addSubview(child.view)
        child.didMove(toParent: self)
    }

    private static func cover(of place: CardPlace) -> AnyView {
        AnyView(
            place.cover()
                .environment(\.isCardCover, true)
                .foregroundStyle(.white)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        dim.frame = view.bounds
        let whole = CGRect(origin: .zero, size: view.bounds.size)
        if page.view.frame != whole { page.view.frame = whole }
        if phase == .open { placeOpen() }
        openWhenReady()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // The player turns the screen while the card waits below it.
        let top = view.window?.safeAreaInsets.top ?? view.safeAreaInsets.top
        if view.bounds.height > view.bounds.width, state.top != top { state.top = top }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        openWhenReady()
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    // Where the card is

    private var anchor: CGPoint { CGPoint(x: view.bounds.midX, y: 0) }

    /// Nil when the poster has left the screen, or when things should move less.
    private func findSpot() -> Spot? {
        guard !UIAccessibility.isReduceMotionEnabled, view.bounds.width > 1,
              let place = CardPlace.named(source), let frame = place.frame(in: view) else { return nil }
        return Spot(frame: frame, radius: place.radius, scale: frame.width / view.bounds.width)
    }

    private func setHeight(_ height: CGFloat) {
        card.bounds = CGRect(x: 0, y: 0, width: view.bounds.width, height: height)
    }

    private func placeOpen() {
        setHeight(view.bounds.height)
        card.center = anchor
        card.transform = .identity
        card.layer.cornerRadius = Self.edgeRadius
        dim.alpha = 0.75
        shadow?.cover(view.bounds)
    }

    /// Exactly over the poster. The page keeps its full size and is only scaled down, so nothing in it moves around.
    private func placeSmall(_ spot: Spot?) {
        dim.alpha = 0
        guard let spot else {
            card.center = CGPoint(x: anchor.x, y: view.bounds.height * 0.04)
            card.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
            card.alpha = 0
            return
        }
        card.center = CGPoint(x: spot.frame.midX, y: spot.frame.minY)
        card.transform = CGAffineTransform(scaleX: spot.scale, y: spot.scale)
        card.layer.cornerRadius = spot.radius / spot.scale
        shadow?.cover(spot.frame)
    }

    /// Laid out at the size of the poster and enlarged with the card, so it is sharp and in place when it lands.
    private func fitCover(_ spot: Spot?) {
        cover?.view.isHidden = spot == nil
        guard let spot else { return }
        cover?.view.bounds = CGRect(origin: .zero, size: spot.frame.size)
        cover?.view.transform = CGAffineTransform(scaleX: 1 / spot.scale, y: 1 / spot.scale)
        cover?.view.center = CGPoint(x: view.bounds.midX, y: spot.height / 2)
        shadow?.resize(spot.frame.size)
    }

    // Opening and closing

    private func openWhenReady() {
        guard phase == .small, view.window != nil, view.bounds.width > 1 else { return }
        phase = .open
        // Not in the middle of laying out the screen.
        DispatchQueue.main.async { self.open() }
    }

    private func open() {
        guard phase == .open else { return }
        let spot = findSpot()
        setHeight(spot?.height ?? view.bounds.height)
        placeSmall(spot)
        fitCover(spot)
        card.alpha = 0
        findScroll()
        onStage(.growing)
        UIView.animate(withDuration: spot == nil ? 0.25 : 0.1) { self.card.alpha = 1 } completion: { _ in
            if self.phase != .closing { self.onStage(.covering) }
        }
        UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.placeOpen()
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: .allowUserInteraction) { self.cover?.view.alpha = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            if self?.phase == .open { self?.state.isOpen = true }
        }
    }

    private func close() {
        guard phase == .open || phase == .pulled else { return }
        phase = .closing
        page.view.isUserInteractionEnabled = false
        state.isOpen = false
        let spot = findSpot()
        // My List or the progress may have changed since the card opened.
        if let place = CardPlace.named(source) { cover?.rootView = Self.cover(of: place) }
        fitCover(spot)
        shadow?.cover(card.frame)
        onStage(.shrinking)
        // First gets as short as the poster, then turns into it. The other way round, the page would show below the poster.
        if let spot {
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) { self.setHeight(spot.height) }
            UIView.animate(withDuration: 0.18, delay: 0.1) { self.cover?.view.alpha = 1 }
        }
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0, options: .beginFromCurrentState) {
            self.placeSmall(spot)
            self.shadow?.alpha = spot == nil ? 0 : 1
        } completion: { _ in
            // The real poster brings its own shadow. Two of them would be darker for a moment.
            self.shadow?.isHidden = true
            self.onStage(.landed)
            UIView.animate(withDuration: 0.12) { self.card.alpha = 0 } completion: { _ in self.onStage(.gone) }
        }
    }

    // Pulling

    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        let moved = pan.translation(in: view)
        switch pan.state {
        case .began:
            findScroll()
            startedAtTop = isAtTop
        case .changed where phase == .open:
            let speed = pan.velocity(in: view)
            guard startedAtTop, isAtTop, speed.y > 0, speed.y > abs(speed.x) * 1.2 else { return }
            phase = .pulled
            pullStart = pan.location(in: view)
            pullBase = moved
            // From here on the finger moves the card and not the page.
            if let scroll {
                scroll.panGestureRecognizer.isEnabled = false
                scroll.panGestureRecognizer.isEnabled = true
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
            }
        case .changed where phase == .pulled:
            follow(CGPoint(x: moved.x - pullBase.x, y: moved.y - pullBase.y))
        case .ended, .cancelled, .failed:
            guard phase == .pulled else { return }
            let isLetGo = pan.state == .ended && moved.y - pullBase.y > 40 && pan.velocity(in: view).y > -300
            if isLetGo {
                close()
            } else {
                phase = .open
                UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.placeOpen()
                }
            }
        default:
            break
        }
    }

    /// Shrinks the card towards the finger. The spot that was touched stays under it.
    private func follow(_ moved: CGPoint) {
        let down = max(0, moved.y)
        let scale = max(0.6, 1 - down / view.bounds.height * 0.62)
        // Pulling up only gives a little.
        let target = CGPoint(x: pullStart.x + moved.x, y: pullStart.y + (moved.y > 0 ? moved.y : moved.y * 0.15))
        let shift = CGPoint(
            x: target.x - anchor.x - scale * (pullStart.x - anchor.x),
            y: target.y - anchor.y - scale * (pullStart.y - anchor.y)
        )
        card.transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: shift.x, ty: shift.y)
        dim.alpha = 0.75 - 0.5 * min(1, down / (view.bounds.height * 0.5))
    }

    /// Looked up at every touch, because picking a similar title replaces the page.
    private func findScroll() {
        scroll = Self.mainScroll(in: page.view, height: view.bounds.height * 0.6)
        // Scrolling back up stops at the top. Otherwise the artwork would slide down and leave a gap above it.
        scroll?.bounces = false
    }

    private var isAtTop: Bool { scroll.map { $0.contentOffset.y <= 1 - $0.adjustedContentInset.top } ?? true }

    private static func mainScroll(in view: UIView, height: CGFloat) -> UIScrollView? {
        var waiting = [view]
        while !waiting.isEmpty {
            let next = waiting.removeFirst()
            if let scroll = next as? UIScrollView, scroll.bounds.height > height { return scroll }
            waiting += next.subviews
        }
        return nil
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer && other.view is UIScrollView
    }
}
