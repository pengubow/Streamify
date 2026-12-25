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

/// Shows a page over the whole screen. It grows out of a poster, can be pulled down with a finger,
/// and goes back into the poster when let go.
final class CardController: UIViewController, UIGestureRecognizerDelegate {
    private enum Phase { case small, open, pulled, closing }

    /// Close to the corners of the screen itself, so they only show while the card moves.
    private static let edgeRadius: CGFloat = 44

    private let source: String
    private let state: CardState
    private let page: UIHostingController<AnyView>
    private let onCover: () -> Void
    private let onLand: () -> Void
    private let onClose: () -> Void

    private let dim = UIView()
    private let card = UIView()
    /// Looks like the poster and lies on top of the page while the card is small.
    private var cover: UIHostingController<AnyView>?
    private var phase = Phase.small
    private weak var scroll: UIScrollView?
    private var startedAtTop = false
    private var pullStart = CGPoint.zero
    private var pullBase = CGPoint.zero

    /// `onCover` runs once the card hides the poster, `onLand` when it is back, and `onClose` when it is gone.
    init(source: String, state: CardState, page: AnyView, onCover: @escaping () -> Void, onLand: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.source = source
        self.state = state
        self.page = UIHostingController(rootView: page)
        self.onCover = onCover
        self.onLand = onLand
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        overrideUserInterfaceStyle = .dark
        state.close = { [weak self] in self?.close() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityViewIsModal = true
        dim.backgroundColor = .black
        dim.alpha = 0
        card.backgroundColor = UIColor(white: 0.055, alpha: 1)
        card.clipsToBounds = true
        card.layer.cornerCurve = .continuous
        view.addSubview(dim)
        view.addSubview(card)
        addChild(page)
        page.view.backgroundColor = .clear
        card.addSubview(page.view)
        page.didMove(toParent: self)
        if let place = CardPlace.named(source) {
            let cover = UIHostingController(rootView: Self.cover(of: place))
            cover.view.backgroundColor = .clear
            cover.view.isUserInteractionEnabled = false
            cover.view.accessibilityElementsHidden = true
            addChild(cover)
            card.addSubview(cover.view)
            cover.didMove(toParent: self)
            self.cover = cover
        }

        let pan = UIPanGestureRecognizer(target: self, action: #selector(pulled))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        card.addGestureRecognizer(pan)
    }

    private static func cover(of place: CardPlace) -> AnyView {
        AnyView(place.cover().foregroundStyle(.white).tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea())
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        dim.frame = view.bounds
        let whole = CGRect(origin: .zero, size: view.bounds.size)
        if page.view.frame != whole { page.view.frame = whole }
        switch phase {
        case .small:
            placeSmall()
            card.alpha = 0
        case .open: placeOpen()
        case .pulled, .closing: break
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // The player turns the screen while the card waits below it.
        if view.bounds.height > view.bounds.width, state.top != view.safeAreaInsets.top { state.top = view.safeAreaInsets.top }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if phase == .small { open() }
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    // Where the card is

    private var center: CGPoint { CGPoint(x: view.bounds.midX, y: view.bounds.midY) }

    private func placeOpen() {
        card.bounds = CGRect(origin: .zero, size: view.bounds.size)
        card.center = center
        card.transform = .identity
        card.layer.cornerRadius = Self.edgeRadius
        dim.alpha = 0.75
    }

    /// Exactly over the poster. The page keeps its full size and is only scaled down, so nothing in it moves around.
    private func placeSmall() {
        dim.alpha = 0
        guard !UIAccessibility.isReduceMotionEnabled, let place = CardPlace.named(source), let frame = place.frame(in: view.bounds) else {
            card.bounds = CGRect(origin: .zero, size: view.bounds.size)
            card.center = center
            card.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
            card.alpha = 0
            card.layer.cornerRadius = Self.edgeRadius
            cover?.view.isHidden = true
            return
        }
        let scale = frame.width / view.bounds.width
        card.bounds = CGRect(x: 0, y: 0, width: view.bounds.width, height: frame.height / scale)
        card.center = CGPoint(x: frame.midX, y: frame.midY)
        card.transform = CGAffineTransform(scaleX: scale, y: scale)
        card.alpha = 1
        card.layer.cornerRadius = place.radius / scale
        // Laid out at the size of the poster and enlarged with the card, so it is sharp and in place when it lands.
        cover?.view.isHidden = false
        cover?.view.bounds = CGRect(origin: .zero, size: frame.size)
        cover?.view.transform = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        cover?.view.center = CGPoint(x: card.bounds.midX, y: card.bounds.midY)
    }

    // Opening and closing

    private func open() {
        phase = .open
        findScroll()
        UIView.animate(withDuration: 0.1) { self.card.alpha = 1 } completion: { _ in self.onCover() }
        UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.placeOpen()
        }
        UIView.animate(withDuration: 0.24, delay: 0.04, options: .allowUserInteraction) { self.cover?.view.alpha = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            if self?.phase == .open { self?.state.isOpen = true }
        }
    }

    private func close() {
        guard phase == .open || phase == .pulled else { return }
        phase = .closing
        view.isUserInteractionEnabled = false
        state.isOpen = false
        // My List or the progress may have changed since the card opened.
        if let place = CardPlace.named(source) { cover?.rootView = Self.cover(of: place) }
        UIView.animate(withDuration: 0.2, delay: 0.04) { self.cover?.view.alpha = 1 }
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: .beginFromCurrentState) {
            self.placeSmall()
        } completion: { _ in
            self.onLand()
            // Shows the real poster below, with its text and buttons.
            UIView.animate(withDuration: 0.12) { self.card.alpha = 0 } completion: { _ in
                self.dismiss(animated: false, completion: self.onClose)
            }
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
            x: target.x - center.x - scale * (pullStart.x - center.x),
            y: target.y - center.y - scale * (pullStart.y - center.y)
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
