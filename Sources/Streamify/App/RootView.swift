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
            .asksForSource(Binding(get: { isInFront ? router.choosing : nil }, set: { router.choosing = $0 }))
            .alert(downloads.problem ?? router.problem ?? "", isPresented: Binding(
                get: { isInFront && (downloads.problem != nil || router.problem != nil) },
                set: { if !$0 { downloads.problem = nil; router.problem = nil } }
            )) { Button("OK", role: .cancel) {} }
    }
}

private struct TabBar: View {
    private static let size = CGSize(width: 98, height: 54)

    @ObservedObject var router: Router
    /// How far along the bar a sliding finger is.
    @GestureState(resetTransaction: Transaction(animation: .stretch)) private var finger: CGFloat?

    /// The tab below the finger, or else the open one.
    private var selection: AppTab { finger.map(tab) ?? router.tab }

    private func tab(at place: CGFloat) -> AppTab {
        let index = Int((place / Self.size.width).rounded(.down))
        return AppTab(rawValue: min(max(index, 0), AppTab.allCases.count - 1)) ?? .home
    }

    private var highlight: CGFloat {
        guard let finger else { return CGFloat(router.tab.rawValue) * Self.size.width }
        return min(max(finger - Self.size.width / 2, 0), CGFloat(AppTab.allCases.count - 1) * Self.size.width)
    }

    /// Slides the highlight along with the finger and opens the tab where it is let go, like the bar of iOS.
    private var slide: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($finger) { value, finger, transaction in
                transaction.animation = .interactiveSpring(response: 0.26, dampingFraction: 0.84)
                finger = value.location.x
            }
            .onEnded { value in
                withAnimation(.stretch) { router.tab = tab(at: value.location.x) }
            }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { tab in
                Button {
                    guard router.tab == tab else {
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
                    .frame(width: Self.size.width, height: Self.size.height)
                    .contentShape(Capsule())
                }
                .buttonStyle(PressStyle(hasHaptic: false))
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            Capsule()
                .fill(.white.opacity(finger == nil ? 0.15 : 0.22))
                .frame(width: Self.size.width, height: Self.size.height)
                .scaleEffect(finger == nil ? 1 : 1.07)
                .offset(x: highlight)
        }
        // Takes over from the buttons as soon as the finger moves.
        .highPriorityGesture(slide)
        .onChange(of: selection) { _ in if finger != nil { Haptic.tap() } }
        .padding(5)
        .glass(darkness: GlassTone.bar)
        .padding(.bottom, 6)
    }
}

extension Notification.Name {
    /// Sent when the tab that is already open is tapped again.
    static let scrollToTop = Notification.Name("scrollToTop")
}
