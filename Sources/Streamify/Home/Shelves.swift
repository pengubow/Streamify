import StreamifyCore
import SwiftUI

struct Shelf<Content: View>: View {
    let name: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(name).font(.system(size: 20, weight: .bold)).padding(.horizontal, Metrics.edge).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Metrics.gap) { content }.padding(.horizontal, Metrics.edge)
            }
        }
    }
}

struct PosterShelf: View {
    let name: String
    let titles: [Title]
    let isInList: (Title) -> Bool

    var body: some View {
        if !titles.isEmpty {
            Shelf(name: name) {
                ForEach(titles) { PosterButton(title: $0, source: "\(name)/\($0.id)", isInList: isInList($0)) }
            }
            .frame(height: Metrics.posterWidth * 1.5 + 36)
        }
    }
}

struct PosterGrid: View {
    let titles: [Title]
    let source: String
    var onPick: ((Title) -> Void)?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: Metrics.gap)], spacing: Metrics.gap) {
            ForEach(titles) { PosterButton(title: $0, source: "\(source)/\($0.id)", width: nil, isInList: nil, onPick: onPick) }
        }
    }
}

struct PosterButton: View {
    let title: Title
    let source: String
    var width: CGFloat? = Metrics.posterWidth
    /// Nil leaves My List out of the menu, for places that don't know.
    let isInList: Bool?
    var onPick: ((Title) -> Void)?
    @EnvironmentObject private var router: Router

    var body: some View {
        Button(action: open) { Poster(title: title, width: width) }
        .buttonStyle(PressStyle())
        .cardSource(source) { Poster(title: title, width: width) }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Metrics.posterRadius, style: .continuous))
        .contextMenu { TitleMenu(title: title, isInList: isInList, onInfo: open) }
    }

    private func open() {
        if let onPick { onPick(title) } else { router.open(title, from: source) }
    }
}

/// What a long press on any poster offers.
struct TitleMenu: View {
    let title: Title
    let isInList: Bool?
    var ref: MediaRef?
    let onInfo: () -> Void
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        Button { router.play(title, ref) } label: { Label("Play", systemImage: "play.fill") }
        Button(action: onInfo) { Label("Info", systemImage: "info.circle") }
        if let isInList {
            Button { router.toggleList(title, isInList: isInList) } label: {
                Label(isInList ? "Remove from My List" : "Add to My List", systemImage: isInList ? "checkmark" : "plus")
            }
        }
        if let ref = ref ?? (title.kind == .movie ? MediaRef(titleId: title.id) : nil) {
            Button { router.download(ref, name: ref.episodeLabel ?? title.name) } label: {
                Label(downloads.versions(of: ref).isEmpty ? "Download" : "Download another version", systemImage: "arrow.down.to.line")
            }
        }
    }
}

/// A poster with a play button, how far it was watched, and which episode is next.
struct WatchingCard: View {
    let item: ContinueItem
    let isInList: Bool
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var services: AppServices

    private var source: String { "watching/\(item.id)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { router.play(item.title, item.progress.ref) } label: { WatchingPoster(item: item) }
            .buttonStyle(PressStyle())
            .cardSource(source) { WatchingPoster(item: item) }
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Metrics.posterRadius, style: .continuous))
            .contextMenu {
                TitleMenu(title: item.title, isInList: isInList, ref: item.progress.ref) { router.open(item.title, from: source, at: item.progress.ref) }
                Button(role: .destructive) {
                    Task { try? await services.database.hideFromContinueWatching(item.title.id) }
                } label: { Label("Remove from Continue Watching", systemImage: "xmark") }
            }
            .accessibilityLabel("Play \(item.title.name), \(label)")

            HStack(spacing: 0) {
                Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.8)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Button { router.open(item.title, from: source, at: item.progress.ref) } label: {
                    Image(systemName: "info.circle").font(.system(size: 18)).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .padding(.trailing, -10)
                .accessibilityLabel("About \(item.title.name)")
            }
            .padding(.leading, 4)
            .frame(width: Metrics.posterWidth)
        }
    }

    private var label: String {
        if let episode = item.progress.ref.episodeLabel { return episode }
        let left = item.progress.duration - item.progress.position
        return left > 60 ? Format.minutes(Int(left / 60)) : "Resume"
    }
}

private struct WatchingPoster: View {
    let item: ContinueItem

    var body: some View {
        Poster(title: item.title)
            .overlay(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom).clipShape(RoundedRectangle(cornerRadius: Metrics.posterRadius, style: .continuous)))
            .overlay {
                // Not glass: one blur for every card in a row would cost frames while scrolling.
                Image(systemName: "play.fill")
                    .font(.system(size: 18))
                    .frame(width: 46, height: 46)
                    .background(.black.opacity(0.55), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 1))
            }
            .overlay(alignment: .bottom) {
                if item.progress.fraction > 0 { ProgressLine(value: item.progress.fraction).padding(10) }
            }
    }
}

/// The main card on Home.
struct FeaturedCard: View {
    let featured: HomeModel.Featured
    let isInList: Bool
    @EnvironmentObject private var router: Router

    private var title: Title { featured.title }
    private var source: String { "featured/\(title.id)" }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 26, style: .continuous) }

    var body: some View {
        Button(action: open) { FeaturedArtwork(title: title).contentShape(shape) }
            .buttonStyle(PressStyle(scale: 0.98))
            .accessibilityLabel(title.name)
            .contentShape(.contextMenuPreview, shape)
            .contextMenu { TitleMenu(title: title, isInList: isInList, ref: featured.ref, onInfo: open) }
            .overlay(alignment: .bottom) {
                FeaturedDetails(featured: featured, isInList: isInList, isBusy: router.starting == title.id) {
                    router.play(title, featured.ref)
                } toggleList: {
                    router.toggleList(title, isInList: isInList)
                }
            }
            .cardSource(source, radius: 26, hasShadow: true) {
                FeaturedArtwork(title: title).overlay(alignment: .bottom) {
                    FeaturedDetails(featured: featured, isInList: isInList, isBusy: false, play: {}, toggleList: {})
                }
            }
            .padding(.horizontal, Metrics.edge)
    }

    private func open() { router.open(title, from: source) }
}

/// The large picture of a title. Cropped the same way everywhere, so the main card and the page that grows out of it match.
struct LargeArtwork: View {
    let title: Title

    var body: some View {
        Color.clear
            .aspectRatio(HomeModel.Featured.ratio, contentMode: .fit)
            // The small poster is usually in memory and fills in until the large picture is there.
            .overlay(alignment: .top) { Picture(artwork: title.poster, size: .poster, length: Poster.length) }
            .overlay(alignment: .top) { Picture(artworks: HomeModel.Featured.artworks(of: title), size: .largePoster, length: HomeModel.Featured.length) }
            .clipped()
    }
}

private struct FeaturedArtwork: View {
    let title: Title

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        LargeArtwork(title: title).id(title.id).transition(.opacity)
            .background(Color.row)
            .overlay(LinearGradient(stops: [.init(color: .clear, location: 0.42), .init(color: .black.opacity(0.5), location: 0.68), .init(color: .black.opacity(0.9), location: 1)], startPoint: .top, endPoint: .bottom))
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }
}

private struct FeaturedDetails: View {
    let featured: HomeModel.Featured
    let isInList: Bool
    let isBusy: Bool
    let play: () -> Void
    let toggleList: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 10) {
                TitleLogo(title: featured.title)
                Text(featured.title.summary()).font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.82))
            }
            .id(featured.title.id)
            .transition(.opacity)
            .allowsHitTesting(false)
            HStack(spacing: 10) {
                PillButton(title: featured.ref == nil ? "Play" : "Resume", icon: "play.fill", isSolid: true, isBusy: isBusy, action: play)
                PillButton(title: "My List", icon: isInList ? "checkmark" : "plus", action: toggleList)
            }
        }
        .padding(18)
    }
}
