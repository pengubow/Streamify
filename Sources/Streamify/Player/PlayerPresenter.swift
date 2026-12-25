import Combine
import SwiftUI
import UIKit

/// Puts the player over whatever is open and turns the screen.
@MainActor
final class PlayerPresenter {
    private weak var current: PlayerController?

    func present(_ session: PlayerSession, _ downloads: DownloadsModel) {
        guard current == nil, let top = Self.topController else { return session.close() }
        // A question that was just answered has to be gone first, or the player would leave together with it.
        guard !(top is UIAlertController), top.presentedViewController == nil else {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.present(session, downloads) }
        }
        let controller = PlayerController(session: session, downloads: downloads)
        current = controller
        AppDelegate.isPlayerOpen = true
        top.present(controller, animated: true) { Self.turn(to: .landscapeRight, controller) }
    }

    private static var topController: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var top = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    fileprivate static func turn(to orientation: UIInterfaceOrientationMask, _ controller: UIViewController?) {
        if #available(iOS 16.0, *) {
            controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientation == .portrait ? .portrait : .landscape))
        } else {
            let device: UIInterfaceOrientation = orientation == .portrait ? .portrait : .landscapeRight
            UIDevice.current.setValue(device.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

final class PlayerController: UIViewController {
    private let session: PlayerSession
    private let downloads: DownloadsModel
    private var watcher: AnyCancellable?
    private var isClosing = false

    init(session: PlayerSession, downloads: DownloadsModel) {
        self.session = session
        self.downloads = downloads
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // Has to agree with the app delegate at all times, or UIKit stops the app.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { isClosing ? .portrait : .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let surface = session.engine.surface
        let screen = PlayerScreen(session: session, clock: session.clock) { [weak self] in self?.close() }
        let controls = UIHostingController(rootView: screen.environmentObject(downloads).preferredColorScheme(.dark))
        controls.view.backgroundColor = .clear
        addChild(controls)
        for child in [surface, controls.view!] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: view.topAnchor), child.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: view.leadingAnchor), child.trailingAnchor.constraint(equalTo: view.trailingAnchor)
            ])
        }
        controls.didMove(toParent: self)
        session.onClose = { [weak self] in self?.close() }
        // The screen stays on while something plays.
        watcher = session.$isPlaying.sink { UIApplication.shared.isIdleTimerDisabled = $0 }
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        watcher = nil
        UIApplication.shared.isIdleTimerDisabled = false
        session.close()
        AppDelegate.isPlayerOpen = false
        let below = presentingViewController
        dismiss(animated: true) { PlayerPresenter.turn(to: .portrait, below) }
    }
}
