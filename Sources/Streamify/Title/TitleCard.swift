import StreamifyCore
import SwiftUI

/// The tall card for a movie or show. Picking something under More Like This swaps its content.
struct TitleCard: View {
    let request: CardRequest
    @EnvironmentObject private var services: AppServices
    @State private var replacement: Title?

    var body: some View {
        let title = replacement ?? request.title
        TitlePage(title: title, start: replacement == nil ? request.ref : nil, services: services) { other in
            withAnimation(.easeInOut(duration: 0.3)) { replacement = other }
        }
        .id(title.id)
        .transition(.opacity)
    }
}

private struct TitlePage: View {
    private enum Tab: Hashable { case episodes, similar }

    @StateObject private var model: TitleModel
    @StateObject private var tint = ArtworkTint()
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var downloads: DownloadsModel
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.episodes
    @State private var isDescriptionOpen = false
    @State private var isPickingStream = false
    @State private var hasScrolled = false
    private let onPick: (Title) -> Void

    init(title: Title, start: MediaRef?, services: AppServices, onPick: @escaping (Title) -> Void) {
        _model = StateObject(wrappedValue: TitleModel(title: title, start: start, services: services))
        self.onPick = onPick
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    artwork
                    details.padding(.horizontal, Metrics.edge).padding(.top, -110)
                    lists.padding(.top, 22)
                }
                .padding(.bottom, 60)
                .background(alignment: .top) { ArtworkGradient(color: tint.color) }
            }
            .onChange(of: model.episodes) { list in scrollToStart(list, reader) }
        }
        .background(Color(white: 0.055).ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            CircleButton(icon: "xmark", label: "Close", size: 44, iconSize: 16) { dismiss() }.padding(14)
        }
        .sheet(isPresented: $isPickingStream) {
            StreamList(options: model.options, current: model.stream) { model.pick($0) }.preferredColorScheme(.dark).sheetStyle(isTall: false)
        }
        .alert(downloads.problem ?? router.problem ?? "", isPresented: Binding(
            get: { downloads.problem != nil || router.problem != nil },
            set: { if !$0 { downloads.problem = nil; router.problem = nil } }
        )) { Button("OK", role: .cancel) {} }
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
        .task(id: model.title.cover ?? model.title.poster) { await tint.load(model.title.cover ?? model.title.poster ?? model.title.backdrop, size: .poster) }
    }

    private var artwork: some View {
        Color.clear
            .aspectRatio(1 / 1.02, contentMode: .fit)
            .overlay(alignment: .top) { Picture(artwork: model.title.cover ?? model.title.backdrop ?? model.title.poster, size: .largePoster, length: 600) }
            .clipped()
            .mask(LinearGradient(stops: [.init(color: .black, location: 0.45), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
    }

    private var details: some View {
        VStack(spacing: 14) {
            TitleLogo(title: model.title, fontSize: 32)
            Text(model.title.summary(seasons: model.seasons.filter { $0.number > 0 }.count))
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.82)).frame(height: 20)
            buttons
            if let progress = model.targetProgress {
                HStack(spacing: 12) {
                    ProgressLine(value: progress.fraction)
                    Text(Format.left(progress.duration - progress.position)).font(.system(size: 14)).foregroundStyle(.white.opacity(0.7))
                }
            }
            if settings.debrid != nil { version }
            if !model.title.overview.isEmpty {
                Button { withAnimation(.easeInOut(duration: 0.25)) { isDescriptionOpen.toggle() } } label: {
                    Text(model.title.overview)
                        .font(.system(size: 15)).lineSpacing(3).lineLimit(isDescriptionOpen ? nil : 3)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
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
            if let target = model.target {
                if model.title.kind == .movie {
                    DownloadButton(ref: target, stream: model.picked, hasGlass: true)
                } else {
                    Menu {
                        Button { downloads.start(target, stream: model.picked) } label: { Label("Download \(target.episodeLabel ?? "")", systemImage: "arrow.down") }
                        if let season = model.season, !model.episodes.isEmpty {
                            Button { downloads.start(model.episodes) } label: { Label("Download season \(season)", systemImage: "square.and.arrow.down.on.square") }
                        }
                    } label: {
                        CircleIcon(icon: "arrow.down.to.line", size: 50)
                    }
                    .accessibilityLabel("Download")
                }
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
            Button { isPickingStream = true } label: {
                HStack(spacing: 6) {
                    Text(model.stream.map(\.label) ?? "Choose a version")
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
                DownloadButton(ref: episode.ref)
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

/// Every version Torrentio found, with ones that start right away first.
struct StreamList: View {
    let options: [StreamOption]
    let current: StreamOption?
    let onPick: (StreamOption) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(options.filter(\.isReady) + options.filter { !$0.isReady }) { option in
                    Button {
                        onPick(option)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(option.label).font(.system(size: 16, weight: .semibold))
                                    if !option.isReady { Text("Not cached").font(.system(size: 13)).foregroundStyle(Color.dim) }
                                }
                                Text(option.releaseName).font(.system(size: 13)).foregroundStyle(Color.dim).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if option == current { Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)) }
                        }
                        .foregroundStyle(.white).padding(.horizontal, Metrics.edge).padding(.vertical, 12).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 24)
        }
        .background(Color(white: 0.055).ignoresSafeArea())
    }
}

extension StreamOption {
    /// Like `2160p Dolby Vision · 18.4 GB`.
    var label: String {
        let range = isDolbyVision ? " Dolby Vision" : isHDR ? " HDR" : ""
        return [(quality ?? "Unknown quality") + range, size.map(Format.size)].compactMap { $0 }.joined(separator: " · ")
    }
}
