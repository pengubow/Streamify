import Combine
import StreamifyCore
import SwiftUI

struct PlayerScreen: View {
    @ObservedObject var session: PlayerSession
    /// Not observed here, only passed on to the seek bar.
    let clock: PlayerClock
    let close: () -> Void

    @State private var isShowingControls = true
    @State private var isPanelOpen = false
    @State private var hiding: Task<Void, Never>?
    @State private var skipped = 0
    @State private var skipReset: Task<Void, Never>?
    @State private var brightness: Double?
    @State private var brightnessAtStart: Double?
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver

    var body: some View {
        ZStack {
            touchArea
            subtitles
            if case .failed(let text) = session.phase {
                failure(text)
            } else {
                controls.opacity(isShowingControls && !isPanelOpen ? 1 : 0).allowsHitTesting(isShowingControls && !isPanelOpen)
                if session.isLoading, !isShowingControls || isPanelOpen { ProgressView().controlSize(.large).tint(.white).allowsHitTesting(false) }
                offer
                panel
            }
            if let brightness { BrightnessBar(value: brightness).transition(.opacity) }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .statusBarHidden()
        .onAppear { showControls() }
        .onDisappear { hiding?.cancel() }
        .onChange(of: session.isPlaying) { _ in showControls() }
        .onChange(of: session.episode) { _ in showControls() }
    }

    // Touches

    /// Tap for the controls, double tap a side to skip, slide on the left for brightness, pinch to fill the screen.
    private var touchArea: some View {
        HStack(spacing: 0) {
            side(-10).gesture(brightnessDrag)
            side(10)
        }
        .ignoresSafeArea()
        .simultaneousGesture(MagnificationGesture().onEnded { scale in
            if abs(scale - 1) > 0.08 { session.engine.surface.fillsScreen = scale > 1 }
        })
        .accessibilityHidden(true)
    }

    private func side(_ seconds: Double) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { skip(seconds) }
            .onTapGesture {
                if isPanelOpen { closePanel() } else if isShowingControls { hideControls() } else { showControls() }
            }
    }

    private var brightnessDrag: some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                if brightnessAtStart == nil {
                    guard abs(value.translation.height) > abs(value.translation.width) else { return }
                    brightnessAtStart = UIScreen.main.brightness
                }
                let level = min(max((brightnessAtStart ?? 0.5) - value.translation.height / 260, 0), 1)
                UIScreen.main.brightness = level
                withAnimation(.quick) { brightness = level }
            }
            .onEnded { _ in
                brightnessAtStart = nil
                withAnimation(.easeOut(duration: 0.3).delay(0.5)) { brightness = nil }
            }
    }

    private func skip(_ seconds: Double) {
        Haptic.tap()
        session.skip(seconds)
        // Quick taps add up: 10, 20, 30.
        skipped = skipped.signum() == Int(seconds).signum() ? skipped + Int(seconds) : Int(seconds)
        skipReset?.cancel()
        skipReset = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled { skipped = 0 }
        }
        showControls()
    }

    private func showControls() {
        withAnimation(.quick) { isShowingControls = true }
        hiding?.cancel()
        guard session.isPlaying, !hasVoiceOver else { return }
        hiding = Task {
            try? await Task.sleep(nanoseconds: 3_800_000_000)
            if !Task.isCancelled, session.isPlaying { hideControls() }
        }
    }

    private func hideControls() {
        hiding?.cancel()
        withAnimation(.easeInOut(duration: 0.25)) { isShowingControls = false }
    }

    private func closePanel() {
        withAnimation(.stretch) { isPanelOpen = false }
        showControls()
    }

    // Controls

    private var controls: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color: .black.opacity(0.55), location: 0), .init(color: .black.opacity(0.12), location: 0.35),
                .init(color: .black.opacity(0.12), location: 0.55), .init(color: .black.opacity(0.65), location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            middle
            VStack {
                top
                Spacer()
                SeekBar(clock: clock, isDragging: { if $0 { hiding?.cancel() } else { showControls() } }) { session.seek(to: $0) }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 4)
        }
    }

    private var top: some View {
        HStack(spacing: 10) {
            CircleButton(icon: "xmark", label: "Close player", action: close)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.title.name).font(.system(size: 17, weight: .semibold))
                if let episode = session.episode, let label = episode.ref.episodeLabel {
                    Text(episode.name.isEmpty ? label : "\(label) · \(episode.name)").font(.system(size: 14)).foregroundStyle(.white.opacity(0.75))
                }
            }
            .lineLimit(1)
            .padding(.leading, 6)
            .shadow(color: .black.opacity(0.4), radius: 4)
            Spacer(minLength: 16)
            if session.isHDR { Text("HDR").font(.system(size: 13, weight: .bold)).padding(.horizontal, 6).accessibilityLabel("HDR") }
            if session.engine.canUsePiP {
                CircleButton(icon: session.isPiPActive ? "pip.exit" : "pip.enter", label: "Picture in picture") { session.engine.togglePiP() }
            }
            CircleButton(icon: "slider.horizontal.3", label: "Audio, subtitles and quality") {
                hiding?.cancel()
                withAnimation(.stretch) { isPanelOpen = true }
            }
        }
    }

    private var middle: some View {
        HStack(spacing: 44) {
            skipButton(-10, icon: "gobackward.10")
            Button {
                session.togglePlay()
                showControls()
            } label: {
                ZStack {
                    if session.isLoading { ProgressView().controlSize(.large).tint(.white) } else {
                        Image(systemName: session.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 34)).offset(x: session.isPlaying ? 0 : 3)
                    }
                }
                .frame(width: 80, height: 80)
                .contentShape(Circle())
                .glass(in: Circle())
            }
            .buttonStyle(PressStyle(scale: 0.92))
            .accessibilityLabel(session.isPlaying ? "Pause" : "Play")
            skipButton(10, icon: "goforward.10")
        }
    }

    private func skipButton(_ seconds: Double, icon: String) -> some View {
        let isCounting = skipped.signum() == Int(seconds).signum() && abs(skipped) > 10
        return Button { skip(seconds) } label: {
            ZStack {
                if isCounting { Text(skipped > 0 ? "+\(skipped)" : "\(skipped)").font(.system(size: 18, weight: .bold)).monospacedDigit() } else {
                    Image(systemName: icon).font(.system(size: 25, weight: .semibold))
                }
            }
            .frame(width: 60, height: 60)
            .contentShape(Circle())
            .glass(in: Circle())
        }
        .buttonStyle(PressStyle(scale: 0.9, hasHaptic: false))
        .accessibilityLabel(seconds < 0 ? "Back 10 seconds" : "Forward 10 seconds")
    }

    /// Skip intro and Next episode stay visible while the other controls are hidden.
    private var offer: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if let offer = session.offer {
                    Button { session.accept(offer) } label: {
                        HStack(spacing: 8) {
                            if offer.kind == .nextEpisode { Image(systemName: "forward.end.fill").font(.system(size: 14)) }
                            Text(offer.title).font(.system(size: 16, weight: .semibold))
                        }
                        .foregroundStyle(offer.kind == .nextEpisode ? .black : .white)
                        .padding(.horizontal, 20)
                        .frame(height: 46)
                        .contentShape(Capsule())
                        .modifier(OfferFill(isSolid: offer.kind == .nextEpisode))
                    }
                    .buttonStyle(PressStyle())
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, isShowingControls ? 74 : 26)
        .opacity(isPanelOpen ? 0 : 1)
        .animation(.quick, value: session.offer)
    }

    private var subtitles: some View {
        VStack {
            Spacer()
            if !session.subtitle.isEmpty {
                Text(session.subtitle)
                    .font(.system(size: 21, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .shadow(color: .black, radius: 1).shadow(color: .black.opacity(0.9), radius: 3)
                    .padding(.horizontal, 60)
                    .padding(.bottom, isShowingControls && !isPanelOpen ? 78 : 22)
            }
        }
        .allowsHitTesting(false)
        .animation(.quick, value: isShowingControls)
    }

    private var panel: some View {
        HStack {
            Spacer()
            if isPanelOpen { PlayerPanel(session: session).transition(.move(edge: .trailing).combined(with: .opacity)) }
        }
        .padding(.vertical, 12)
        .padding(.trailing, 8)
    }

    private func failure(_ text: String) -> some View {
        VStack(spacing: 0) {
            HStack { CircleButton(icon: "xmark", label: "Close player", action: close); Spacer() }.padding(14)
            Spacer()
            Message(icon: "exclamationmark.triangle", text: text, button: ("Try again", { session.retry() }))
            Spacer()
        }
        .background(Color.black.ignoresSafeArea())
    }
}

private struct OfferFill: ViewModifier {
    let isSolid: Bool
    func body(content: Content) -> some View {
        if isSolid { content.background(.white, in: Capsule()) } else { content.glass() }
    }
}

private struct BrightnessBar: View {
    let value: Double

    var body: some View {
        HStack {
            VStack(spacing: 10) {
                Image(systemName: "sun.max.fill").font(.system(size: 15))
                Capsule().fill(.white.opacity(0.25)).frame(width: 6, height: 130)
                    .overlay(alignment: .bottom) { Capsule().fill(.white).frame(width: 6, height: max(6, 130 * value)) }
            }
            .padding(.vertical, 14)
            .frame(width: 44)
            .glass()
            Spacer()
        }
        .padding(.leading, 20)
        .allowsHitTesting(false)
    }
}

private struct SeekBar: View {
    @ObservedObject var clock: PlayerClock
    let isDragging: (Bool) -> Void
    let seek: (Double) -> Void
    @State private var target: Double?

    var body: some View {
        let shown = target ?? clock.position
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let width = proxy.size.width, height: CGFloat = target == nil ? 6 : 11
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.26))
                    Rectangle().fill(.white.opacity(0.34)).frame(width: width * part(clock.buffered))
                    Rectangle().fill(Color.progress).frame(width: width * part(shown))
                }
                .clipShape(Capsule())
                .frame(height: height)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .animation(.quick, value: target == nil)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard clock.duration > 0 else { return }
                            if target == nil { isDragging(true) }
                            target = min(max(value.location.x / width, 0), 1) * clock.duration
                        }
                        .onEnded { _ in
                            if let target { seek(target) }
                            target = nil
                            isDragging(false)
                        }
                )
            }
            .frame(height: 34)
            HStack {
                Text(Format.clock(shown))
                Spacer()
                Text("-" + Format.clock(clock.duration - shown))
            }
            .font(.system(size: 14, weight: .medium)).monospacedDigit()
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(Format.clock(shown))
        .accessibilityAdjustableAction { seek(clock.position + ($0 == .increment ? 30 : -30)) }
    }

    private func part(_ seconds: Double) -> Double { clock.duration > 0 ? min(max(seconds / clock.duration, 0), 1) : 0 }
}

private struct PlayerPanel: View {
    private enum Tab: Hashable { case audio, subtitles, quality }
    @ObservedObject var session: PlayerSession
    @State private var tab = Tab.audio

    var body: some View {
        VStack(spacing: 10) {
            Segments(options: [(.audio, "Audio"), (.subtitles, "Subtitles"), (.quality, "Quality")], selection: $tab)
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    switch tab {
                    case .audio:
                        ForEach(session.audio) { track in row(track.name, track.details, isOn: track.isSelected) { session.select(audio: track) } }
                    case .subtitles:
                        row("Off", isOn: !session.subtitles.contains(where: \.isSelected)) { session.select(subtitle: nil) }
                        ForEach(session.subtitles) { track in row(track.name, track.details, isOn: track.isSelected) { session.select(subtitle: track) } }
                    case .quality:
                        if session.isDownloaded { row("Downloaded", isOn: true) {} }
                        ForEach(session.options.filter(\.isReady)) { option in
                            row(option.label, option.releaseName, isOn: option.url == session.stream?.url) { session.choose(option) }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .frame(maxHeight: .infinity)
        .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous), darkness: 0.68)
    }

    private func row(_ name: String, _ details: String = "", isOn: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptic.tap()
            action()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 16, weight: .medium))
                    if !details.isEmpty { Text(details).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7)).lineLimit(2) }
                }
                Spacer(minLength: 0)
                if isOn { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)) }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
