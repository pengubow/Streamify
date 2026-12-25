import StreamifyCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var router: Router
    @StateObject private var home: HomeModel

    init(services: AppServices) {
        _router = StateObject(wrappedValue: Router(services: services))
        _home = StateObject(wrappedValue: HomeModel(services: services))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Every tab stays alive, so going back finds it where it was.
            page(.home) { HomeScreen(model: home) }
            page(.downloads) { DownloadsScreen() }
            page(.settings) { SettingsScreen() }
            TabBar(router: router).leavesForCard(.bottom, isAway: router.areBarsAway)
        }
        // The keyboard must never move anything here. That was the 1.x search bug.
        .ignoresSafeArea(.keyboard)
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .fullScreenCover(isPresented: Binding(get: { !settings.isSetUp }, set: { _ in })) {
            SetupScreen().environmentObject(settings).preferredColorScheme(.dark)
        }
        .modifier(Prompts(isCard: false))
        .environmentObject(router)
        .environmentObject(router.downloads)
    }

    /// The new tab slides in from its side of the bar while the old one leaves the other way.
    private func page(_ tab: AppTab, @ViewBuilder content: () -> some View) -> some View {
        let side = CGFloat((tab.rawValue - router.tab.rawValue).signum())
        return content()
            .offset(x: UIAccessibility.isReduceMotionEnabled ? 0 : side * 110)
            .opacity(router.tab == tab ? 1 : 0)
            .animation(.tab, value: router.tab)
            .allowsHitTesting(router.tab == tab)
            .accessibilityHidden(router.tab != tab)
    }
}

/// The version list and alerts. The main screen and the open card both have this, and only the one in front shows them.
struct Prompts: ViewModifier {
    let isCard: Bool
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var downloads: DownloadsModel

    private var isInFront: Bool { router.isCardOpen == isCard }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { isInFront ? router.picking : nil }, set: { router.picking = $0 })) { request in
                VersionPicker(request: request).foregroundStyle(.white).tint(.white).preferredColorScheme(.dark).sheetStyle()
            }
            .alert(downloads.problem ?? router.problem ?? "", isPresented: Binding(
                get: { isInFront && (downloads.problem != nil || router.problem != nil) },
                set: { if !$0 { downloads.problem = nil; router.problem = nil } }
            )) { Button("OK", role: .cancel) {} }
    }
}

private struct TabBar: View {
    @ObservedObject var router: Router
    @Namespace private var space
    private var selection: AppTab { router.tab }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { tab in
                Button {
                    guard selection == tab else {
                        Haptic.tap()
                        return withAnimation(.stretch) { router.tab = tab }
                    }
                    // Tapped again: first leaves search, then goes to the top.
                    if tab == .home, router.isSearching {
                        withAnimation(.stretch) { router.isSearching = false }
                    } else {
                        NotificationCenter.default.post(name: .scrollToTop, object: tab)
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.icon).font(.system(size: 20, weight: .medium)).frame(height: 24)
                        Text(tab.name).font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(selection == tab ? .white : .white.opacity(0.68))
                    .frame(width: 98, height: 54)
                    .background {
                        if selection == tab { Capsule().fill(.white.opacity(0.15)).matchedGeometryEffect(id: "tab", in: space) }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(PressStyle(hasHaptic: false))
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(5)
        .glass(darkness: GlassTone.bar)
        .padding(.bottom, 6)
    }
}

extension Notification.Name {
    /// Sent when the tab that is already open is tapped again.
    static let scrollToTop = Notification.Name("scrollToTop")
}
