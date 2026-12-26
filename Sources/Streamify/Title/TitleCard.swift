import StreamifyCore
import SwiftUI

/// What the card for a movie or show contains. Picking something under More Like This swaps it.
struct TitleCard: View {
    let title: Title
    let start: MediaRef?
    let state: CardState
    @EnvironmentObject private var services: AppServices
    @State private var replacement: Title?

    var body: some View {
        let shown = replacement ?? title
        TitlePage(title: shown, start: replacement == nil ? start : nil, state: state, services: services) { other in
            withAnimation(.easeInOut(duration: 0.3)) { replacement = other }
        }
        .id(shown.id)
        .transition(.opacity)
    }
}

private struct TitlePage: View {
    private enum Tab: Hashable { case episodes, similar }

    @ObservedObject private var state: CardState
    @StateObject private var model: TitleModel
    @StateObject private var tint = ArtworkTint()
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var downloads: DownloadsModel
    @EnvironmentObject private var settings: AppSettings
    @State private var tab = Tab.episodes
    @State private var isDescriptionOpen = false
    @State private var hasScrolled = false
    @State private var scroll = ScrollPosition()
    @State private var logoSize = CGSize(width: 290, height: TitleLogo.height)
    /// While it moves into the bar and stays there, the bar draws the logo.
    @State private var isLogoInBar = false
    private let onPick: (Title) -> Void
    private let space = "title"

    init(title: Title, start: MediaRef?, state: CardState, services: AppServices, onPick: @escaping (Title) -> Void) {
        self.state = state
        _model = StateObject(wrappedValue: TitleModel(title: title, start: start, services: services))
        self.onPick = onPick
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    artwork
                    details.padding(.horizontal, Metrics.edge).padding(.top, -CardBar.overlap)
                    lists.padding(.top, 22).modifier(Appearing(isShown: state.isOpen, delay: 0.14))
                }
                .padding(.bottom, 90)
                .background(alignment: .top) { ArtworkGradient(color: tint.color) }
                .scrollMarker(in: space)
            }
            .onScroll(in: space) { scroll.move(to: $0) }
            .onChange(of: model.episodes) { list in scrollToStart(list, reader) }
        }
        .overlay {
            GeometryReader { proxy in
                CardBar(
                    scroll: scroll, title: model.title, tint: tint.color, isOpen: state.isOpen, top: max(state.top, 20),
                    logoEnd: proxy.size.width * CardBar.artworkHeight - CardBar.overlap + TitleLogo.height, logoSize: logoSize, isLogoInBar: $isLogoInBar
                )
            }
        }
        .overlay(alignment: .topTrailing) {
            CircleButton(icon: "xmark", label: "Close", size: CardBar.buttonSize, iconSize: 16) { state.close() }
                .padding(.trailing, Metrics.edge)
                .padding(.top, max(state.top, 20) + 4)
                .modifier(Appearing(isShown: state.isOpen))
        }
        .background(Color(white: 0.055))
        // The card is as large as the screen. Its distance to the edges changes while it moves, and nothing in it may react to that.
        .ignoresSafeArea()
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
        .task(id: model.title.cover ?? model.title.poster) { await tint.load([model.title.cover, model.title.poster, model.title.backdrop]) }
    }

    private var artwork: some View {
        Color.clear
            .aspectRatio(1 / CardBar.artworkHeight, contentMode: .fit)
            .overlay(alignment: .top) {
                GeometryReader { LargeArtwork(title: model.title).frame(width: $0.size.width, height: $0.size.width / HomeModel.Featured.ratio) }
            }
            .clipped()
            .mask(LinearGradient(stops: [.init(color: .black, location: 0.5), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
    }

    private var details: some View {
        VStack(spacing: 14) {
            TitleLogo(title: model.title, fontSize: 32) { logoSize = $0 }
                .opacity(isLogoInBar ? 0 : 1)
                .modifier(Appearing(isShown: state.isOpen))
            Text(model.title.summary(seasons: model.seasons.filter { $0.number > 0 }.count))
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.82)).frame(height: 20)
                .modifier(Appearing(isShown: state.isOpen))
            VStack(spacing: 14) {
                buttons
                if let progress = model.targetProgress {
                    HStack(spacing: 12) {
                        ProgressLine(value: progress.fraction)
                        Text(Format.left(progress.duration - progress.position)).font(.system(size: 14)).foregroundStyle(.white.opacity(0.7))
                    }
                }
                // Episodes offer their versions when downloading. Play picks one by itself.
                if settings.debrid != nil, model.title.kind == .movie { version }
            }
            .modifier(Appearing(isShown: state.isOpen, delay: 0.05))
            if !model.title.overview.isEmpty {
                Button { withAnimation(.easeInOut(duration: 0.25)) { isDescriptionOpen.toggle() } } label: {
                    Text(model.title.overview)
                        .font(.system(size: 15)).lineSpacing(3).lineLimit(isDescriptionOpen ? nil : 3)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .modifier(Appearing(isShown: state.isOpen, delay: 0.1))
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            PillButton(title: playTitle, icon: "play.fill", isSolid: true, height: 50, isBusy: router.starting == model.title.id) {
                router.play(model.title, model.target, stream: model.picked)
            }
            CircleButton(icon: model.isInList ? "checkmark" : "plus", label: model.isInList ? "Remove from My List" : "Add to My List", size: 50, iconSize: 20) {
                router.toggleList(model.title, isInList: model.isInList)
            }
            if model.title.kind == .movie, let target = model.target {
                DownloadButton(ref: target, name: "Versions", hasGlass: true) { downloads.start(target, stream: model.stream) }
            }
        }
    }

    private var playTitle: String {
        guard model.title.kind == .show else { return model.targetProgress == nil ? "Play" : "Resume" }
        return ["Play", model.target?.episodeLabel].compactMap { $0 }.joined(separator: " ")
    }

    @ViewBuilder
    private var version: some View {
        switch model.streams {
        case .loading:
            ProgressView().tint(.white).frame(height: 44)
        case .failed(let text):
            Text(text).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.dim).frame(height: 44)
        case .ready:
            Button {
                guard let target = model.target else { return }
                router.picking = VersionRequest(ref: target, name: "Versions", current: model.stream) { model.pick($0) }
            } label: {
                HStack(spacing: 6) {
                    if let stream = model.stream {
                        BadgeText(stream)
                        if let size = stream.size { Text(Format.size(size)) }
                    } else {
                        Text("Choose a version")
                    }
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                }
                .font(.system(size: 14, weight: .medium)).padding(.horizontal, 16).frame(height: 40).contentShape(Capsule()).glass()
            }
            .buttonStyle(PressStyle())
            .frame(height: 44)
        }
    }

    @ViewBuilder
    private var lists: some View {
        if let problem = model.problem {
            Message(icon: "wifi.slash", text: problem, button: ("Try again", { Task { await model.load() } }))
        }
        if model.title.kind == .show {
            Segments(options: [(.episodes, "Episodes"), (.similar, "More Like This")], selection: $tab).padding(.horizontal, Metrics.edge)
        } else if !model.similar.isEmpty {
            Text("More Like This").font(.system(size: 20, weight: .bold)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Metrics.edge)
        }
        if model.title.kind == .show, tab == .episodes {
            EpisodeList(model: model)
        } else {
            PosterGrid(titles: model.similar, source: "similar", onPick: onPick).padding(.horizontal, Metrics.edge).padding(.top, 16)
        }
    }

    /// Opened from an episode, the card goes to it once, as soon as it is in the list.
    private func scrollToStart(_ list: [Episode], _ reader: ScrollViewProxy) {
        guard !hasScrolled, let start = model.start, start.isEpisode, list.contains(where: { $0.ref == start }) else { return }
        hasScrolled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            withAnimation(.easeInOut(duration: 0.45)) { reader.scrollTo(start.key, anchor: .center) }
        }
    }
}

/// The bar next to the close button. The logo moves up with the page, gets smaller on the way and stays here.
private struct CardBar: View {
    /// The height of the artwork for a width of 1, and how far the logo reaches up into it.
    static let artworkHeight: CGFloat = 1.2, overlap: CGFloat = 120
    static let buttonSize: CGFloat = 44
    /// How far below its place in the bar the logo starts to shrink.
    private static let way: CGFloat = 140

    @ObservedObject var scroll: ScrollPosition
    let title: Title
    let tint: UIColor?
    let isOpen: Bool
    /// The height of the status bar.
    let top: CGFloat
    /// The lower edge of the logo on the page before scrolling.
    let logoEnd: CGFloat
    let logoSize: CGSize
    @Binding var isLogoInBar: Bool
    @State private var isFilled = false

    var body: some View {
        let small = min(1, 200 / max(logoSize.width, 1), 32 / max(logoSize.height, 1))
        let place = top + 4 + Self.buttonSize / 2 + logoSize.height * small / 2
        let end = logoEnd - scroll.offset
        // A name without a logo is too long to shrink, so a smaller one fades in.
        let isMoving = title.logo != nil && !UIAccessibility.isReduceMotionEnabled
        ZStack(alignment: .top) {
            GrayBar(tint: tint).frame(height: top + Self.buttonSize + 12).opacity(isFilled ? 1 : 0).allowsHitTesting(isFilled)
            if title.logo == nil {
                Text(title.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    .padding(.horizontal, Metrics.edge + Self.buttonSize + 10)
                    .frame(height: Self.buttonSize).padding(.top, top + 4)
                    .opacity(isFilled ? 1 : 0)
            } else {
                TitleLogo(title: title, fontSize: 32)
                    .scaleEffect(isMoving ? 1 + (small - 1) * eased((place + Self.way - end) / Self.way) : small, anchor: .bottom)
                    .offset(y: (isMoving ? max(end, place) : place) - TitleLogo.height)
                    .opacity((isMoving ? isLogoInBar : isFilled) ? 1 : 0)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .opacity(isOpen ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: isOpen)
        .onChange(of: isMoving && end < place + Self.way) { isLogoInBar = $0 }
        // Like on Home, the bar fades as one animation of its own, however fast the finger moves.
        .onChange(of: end < top + Self.buttonSize + 36) { isBelow in withAnimation(.bar) { isFilled = isBelow } }
    }
}

private struct EpisodeList: View {
    @ObservedObject var model: TitleModel
    @State private var range: Int?
    private static let rangeSize = 50

    var body: some View {
        let ranges = stride(from: 0, to: model.episodes.count, by: Self.rangeSize).map { $0 }
        let shown = ranges.count > 1 ? Array(model.episodes.dropFirst(selected(ranges) * Self.rangeSize).prefix(Self.rangeSize)) : model.episodes
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if !model.seasons.isEmpty { seasonMenu }
                if ranges.count > 1 {
                    ForEach(ranges.indices, id: \.self) { index in
                        let part = model.episodes.dropFirst(ranges[index]).prefix(Self.rangeSize)
                        chip("\(part.first?.number ?? 0)–\(part.last?.number ?? 0)", isOn: selected(ranges) == index) { range = index }
                    }
                }
            }
            .padding(.horizontal, Metrics.edge)
        }
        .padding(.vertical, 14)
        .onChange(of: model.season) { _ in range = nil }
        if model.episodes.isEmpty, model.problem == nil { ProgressView().tint(.white).padding(40) }
        ForEach(shown) { EpisodeRow(episode: $0, model: model).id($0.ref.key) }
    }

    private func selected(_ ranges: [Int]) -> Int {
        if let range { return min(range, ranges.count - 1) }
        let current = model.target?.season == model.season ? model.target?.episode : nil
        let place = model.episodes.firstIndex { $0.number == current } ?? 0
        return place / Self.rangeSize
    }

    private var seasonMenu: some View {
        Menu {
            ForEach(model.seasons) { season in
                Button { model.show(season: season.number) } label: {
                    if season.number == model.season { Label(season.displayName, systemImage: "checkmark") } else { Text(season.displayName) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(model.seasons.first { $0.number == model.season }?.displayName ?? "Season")
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
            }
            .font(.system(size: 15, weight: .semibold)).padding(.horizontal, 16).frame(height: 44).background(.white.opacity(0.12), in: Capsule())
        }
    }

    private func chip(_ text: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(isOn ? .black : .white)
                .padding(.horizontal, 16).frame(height: 44).background(isOn ? .white : .white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

private struct EpisodeRow: View {
    let episode: Episode
    @ObservedObject var model: TitleModel
    @EnvironmentObject private var router: Router

    var body: some View {
        let progress = model.progress[episode.ref.key]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button { router.play(model.title, episode.ref) } label: {
                    HStack(spacing: 12) {
                        Color.row
                            .frame(width: 136, height: 76.5)
                            .overlay { Picture(artwork: episode.still, size: .still, length: 136) { Image(systemName: "play.fill").foregroundStyle(Color.dim) } }
                            .overlay(alignment: .bottom) {
                                if let progress, progress.isFinished || progress.fraction > 0.01 { ProgressLine(value: progress.isFinished ? 1 : progress.fraction).padding(8) }
                            }
                            .clipShape(shape)
                            .overlay(shape.strokeBorder(.white.opacity(model.target == episode.ref ? 1 : 0.08), lineWidth: model.target == episode.ref ? 2 : 1))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.name.isEmpty ? "Episode \(episode.number)" : "\(episode.number). \(episode.name)").font(.system(size: 15, weight: .semibold)).lineLimit(2)
                            Text(info).font(.system(size: 14)).foregroundStyle(.white.opacity(0.7))
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle(scale: 0.98))
                let name = episode.ref.episodeLabel ?? episode.name
                DownloadButton(ref: episode.ref, name: name) { router.download(episode.ref, name: name) }
            }
            if !episode.overview.isEmpty {
                Text(episode.overview).font(.system(size: 14)).lineSpacing(2).lineLimit(2).foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.horizontal, Metrics.edge)
        .padding(.vertical, 11)
        .contextMenu {
            Button { router.play(model.title, episode.ref) } label: { Label("Play", systemImage: "play.fill") }
            Button { model.setFinished(progress?.isFinished != true, episode.ref) } label: {
                Label(progress?.isFinished == true ? "Mark as not watched" : "Mark as watched", systemImage: progress?.isFinished == true ? "eye.slash" : "eye")
            }
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    private var info: String {
        if let runtime = episode.runtime, runtime > 0 { return Format.minutes(runtime) }
        return episode.airDate ?? ""
    }
}

/// Fades in and moves up a little once the card has grown.
private struct Appearing: ViewModifier {
    let isShown: Bool
    var delay = 0.0

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .offset(y: isShown || UIAccessibility.isReduceMotionEnabled ? 0 : 18)
            .animation(isShown ? .easeOut(duration: 0.34).delay(delay) : .easeOut(duration: 0.12), value: isShown)
    }
}
