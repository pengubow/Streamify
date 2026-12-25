import StreamifyCore
import SwiftUI
import UIKit

@main
struct StreamifyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @State private var isInFront = false

    var body: some Scene {
        WindowGroup {
            if let services = delegate.services {
                RootView(services: services)
                    .environmentObject(services)
                    .environmentObject(services.settings)
                    .preferredColorScheme(.dark)
                    .tint(.white)
            } else {
                Message(icon: "externaldrive.badge.xmark", text: "The library could not be opened. Free up some space and start the app again.")
                    .frame(maxHeight: .infinity)
                    .background(Color.black.ignoresSafeArea())
                    .preferredColorScheme(.dark)
            }
        }
        .onChange(of: phase) { phase in
            switch phase {
            case .inactive:
                // Also comes on the way back, and when the app starts.
                guard isInFront else { return }
                isInFront = false
                delegate.services?.willLeaveForeground()
            case .active:
                isInFront = true
                delegate.services?.didReturnToForeground()
            default: break
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    private(set) var services: AppServices?
    /// Only the player turns to landscape.
    static var isPlayerOpen = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppLog.begin()
        do {
            services = try AppServices()
        } catch {
            AppLog.write("Could not open the library: \(error)")
        }
        if let services { Task { await services.start() } }
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.isPlayerOpen ? .landscape : .portrait
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if let services { services.background.setSystemHandler(completionHandler) } else { completionHandler() }
    }
}
