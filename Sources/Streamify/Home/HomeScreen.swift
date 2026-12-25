import Combine
import StreamifyCore
import SwiftUI

/// The screen holds this without observing it, so scrolling only redraws the gradient.
@MainActor
private final class ScrollPosition: ObservableObject {
    @Published var offset: CGFloat = 0
}

struct HomeScreen: View {
    @ObservedObject var model: HomeModel
    @EnvironmentObject private var services: AppServices
    @EnvironmentObject private var router: Router
    @StateObject private var tint = ArtworkTint()
    @State private var scroll = ScrollPosition()
    @State private var isCompact = false
    @Environment(\.scenePhase) private var phase
    private let space = "home"

    var body: some View {
        ZStack(alignment: .top) {
            Backdrop(scroll: scroll, tint: tint)
            feed
                .opacity(router.isSearching ? 0 : 1)
                .allowsHitTesting(!router.isSearching)
                .accessibilityHidden(router.isSearching)
            HomeBarAndSearch(services: services, trending: model.trending, isCompact: isCompact, tint: tint.color)
        }
        .task(id: model.featured?.title.id) {
            let title = model.featured?.title
            await tint.load([title?.cover, title?.poster, title?.backdrop])
        }
        .task(id: isCycling) {
            while isCycling {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard !Task.isCancelled else { return }
                // Further down the change would only be seen as a flicker of the background.
                if scroll.offset < 300, !AppDelegate.isPlayerOpen { await model.showAnother() }
            }
        }
    }

    /// The main card only changes while someone can see it.
    private var isCycling: Bool { phase == .active && router.tab == .home && !router.isCardOpen && !router.isSearching && router.picking == nil }

    private var feed: some View {
        ScrollViewReader { reader in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 30) {
                    if let featured = model.featured {
                        FeaturedCard(featured: featured, isInList: isInList(featured.title)).id("top")
                    } else if !model.trending.isEmpty {
                        RoundedRectangle(cornerRadius: 26, style: .continuous).fill(Color.row)
                            .aspectRatio(HomeModel.Featured.ratio, contentMode: .fit).padding(.horizontal, Metrics.edge)
                    } else if let problem = model.problem {
                        Message(icon: "wifi.slash", text: problem, button: ("Try again", { Task { await model.refresh(force: true) } })).padding(.top, 140)
                    }
                    if !model.watching.isEmpty {
                        Shelf(name: "Continue Watching") {
                            ForEach(model.watching) { WatchingCard(item: $0, isInList: isInList($0.title)) }
                        }
                    }
                    PosterShelf(name: "My List", titles: model.list, isInList: isInList)
                    PosterShelf(name: "Trending", titles: model.trending, isInList: isInList)
                    ForEach(model.genres) { PosterShelf(name: $0.id, titles: $0.titles, isInList: isInList) }
                }
                .padding(.top, Metrics.barHeight + 8)
                .padding(.bottom, Metrics.bottomRoom)
                .scrollMarker(in: space)
            }
            .onScroll(in: space) { offset in
                if abs(scroll.offset - offset) > 0.5, offset < 1200 || scroll.offset < 1200 { scroll.offset = max(0, offset) }
                // The bar changes as one animation of its own, however fast the finger moves.
                if (offset > 22) != isCompact { withAnimation(.bar) { isCompact = offset > 22 } }
            }
            .refreshable { await model.refresh(force: true) }
            .onReceive(NotificationCenter.default.publisher(for: .scrollToTop)) { note in
                if note.object as? AppTab == .home { withAnimation(.easeInOut(duration: 0.4)) { reader.scrollTo("top", anchor: .bottom) } }
            }
        }
    }

    private func isInList(_ title: Title) -> Bool { model.list.contains { $0.id == title.id } }
}

private struct Backdrop: View {
    @ObservedObject var scroll: ScrollPosition
    @ObservedObject var tint: ArtworkTint

    var body: some View {
        Color.black
            .overlay(alignment: .top) {
                ArtworkGradient(color: tint.color).offset(y: -scroll.offset).opacity(fade)
            }
            .clipped()
            .ignoresSafeArea()
    }

    /// Fades out between 240 and 940 points, slowly at both ends.
    private var fade: Double {
        let x = min(max((scroll.offset - 240) / 700, 0), 1)
        return 1 - x * x * x * (x * (x * 6 - 15) + 10)
    }
}

// Search

private struct HomeBarAndSearch: View {
    let trending: [Title]
    let isCompact: Bool
    let tint: UIColor?
    @EnvironmentObject private var router: Router
    @StateObject private var search: SearchModel
    @FocusState private var isTyping: Bool
    @State private var isScrolled = false
    private let space = "search"

    init(services: AppServices, trending: [Title], isCompact: Bool, tint: UIColor?) {
        self.trending = trending
        self.isCompact = isCompact
        self.tint = tint
        _search = StateObject(wrappedValue: SearchModel(services: services))
    }

    private var isOpen: Bool { router.isSearching }
    /// Opened from the shrunk bar, search stays exactly where that bar was.
    private var hasBlur: Bool { isCompact || (isOpen && isScrolled) }

    var body: some View {
        ZStack(alignment: .top) {
            if isOpen { results.transition(.opacity) }
            bar
        }
        .onChange(of: isOpen) { isOpen in
            guard !isOpen else { return }
            isTyping = false
            isScrolled = false
            search.query = ""
        }
    }

    private var bar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .trailing) {
                Text("Home")
                    .font(.system(size: 34, weight: .bold))
                    // The H starts a little inside its own space. This lines it up with the cards below.
                    .padding(.leading, -2.5)
                    .scaleEffect(isCompact ? 0.62 : 1, anchor: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(isOpen ? 0 : 1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHidden(isOpen)
                HStack(spacing: 14) {
                    // One shape that is both the button and the search bar.
                    field.frame(width: isOpen ? proxy.size.width - 40 - 72 : 46, height: 46)
                    if isOpen {
                        Button("Cancel") { withAnimation(.stretch) { router.isSearching = false } }
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 58, height: 44)
                            .transition(.opacity)
                    }
                }
            }
            .frame(height: 46)
            .padding(.horizontal, Metrics.edge)
            // Scrolled, the space above the button up to the status bar matches the space below it.
            .padding(.top, isCompact ? 0 : 6)
            .padding(.bottom, isCompact ? 10 : 6)
            .background(GrayBar(tint: tint).opacity(hasBlur ? 1 : 0))
        }
        .frame(height: Metrics.barHeight)
    }

    private var field: some View {
        HStack(spacing: 0) {
            Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .semibold)).frame(width: 46, height: 46)
            TextField("", text: $search.query, prompt: Text("Search").foregroundColor(.white.opacity(0.5)))
                .focused($isTyping)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .opacity(isOpen ? 1 : 0)
                .allowsHitTesting(isOpen)
            if isOpen, !search.query.isEmpty {
                Button { search.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.55)).frame(width: 44, height: 46)
                }
                .accessibilityLabel("Clear")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .glass(isInteractive: true)
        .onTapGesture { open() }
        .accessibilityElement(children: isOpen ? .contain : .ignore)
        .accessibilityLabel("Search")
        .accessibilityAddTraits(isOpen ? [] : .isButton)
        .accessibilityAction { open() }
    }

    private func open() {
        guard !isOpen else { return isTyping = true }
        Haptic.tap()
        withAnimation(.stretch) { router.isSearching = true }
        isTyping = true
    }

    private var results: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                if let message = search.message {
                    Message(icon: "magnifyingglass", text: message).padding(.top, 80)
                } else {
                    if search.isEmpty { Text("Trending").font(.system(size: 20, weight: .bold)) }
                    PosterGrid(titles: search.isEmpty ? Array(trending.prefix(18)) : search.results, source: "search") { title in
                        // Otherwise the keyboard comes back up when the card closes.
                        isTyping = false
                        router.open(title, from: "search/\(title.id)")
                    }
                }
            }
            .padding(.horizontal, Metrics.edge)
            .padding(.top, Metrics.barHeight + 12)
            .padding(.bottom, 360)
            .scrollMarker(in: space)
        }
        .onScroll(in: space) { offset in
            if (offset > 4) != isScrolled { withAnimation(.quick) { isScrolled = offset > 4 } }
        }
        .hidesKeyboardOnScroll()
    }
}

/// Blurred gray with a hint of the artwork's colour.
private struct GrayBar: View {
    let tint: UIColor?

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .overlay(color.opacity(0.58))
            .overlay(alignment: .bottom) { Color.white.opacity(0.08).frame(height: 1) }
            .ignoresSafeArea(edges: .top)
    }

    private var color: Color {
        var red: CGFloat = 0.16, green: CGFloat = 0.16, blue: CGFloat = 0.16, alpha: CGFloat = 1
        tint?.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func mix(_ value: CGFloat) -> Double { 0.16 + (value - 0.16) * 0.16 }
        return Color(red: mix(red), green: mix(green), blue: mix(blue))
    }
}
