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
    /// The panel opens where it was left.
    @State private var panelTab = PanelTab.audio
    @State private var hiding: Task<Void, Never>?
    @State private var backPresses = 0
    @State private var forwardPresses = 0
    @State private var showsSpinner = true
    @State private var brightness = Double(UIScreen.main.brightness)
    @State private var brightnessAtStart: Double?
    /// Goes back to false by itself, also when iOS takes the finger over because the app is left with a swipe.
    @GestureState private var isSliding = false
    @GestureState private var isPinching = false
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver

    var body: some View {
        ZStack {
            if case .failed(let text) = session.phase {
                failure(text)
            } else {
                ZStack {
                    touchArea
                    subtitles
                    controls.opacity(areControlsVisible ? 1 : 0).allowsHitTesting(areControlsVisible)
                    if showsSpinner, !isShowingControls || isPanelOpen { ProgressView().controlSize(.large).tint(.white).allowsHitTesting(false) }
                    offer
                    panel
                }
                // The window of picture in picture has its own controls.
                .opacity(session.isPiPActive ? 0 : 1)
                .allowsHitTesting(!session.isPiPActive)
                .accessibilityHidden(session.isPiPActive)
                .animation(.quick, value: session.isPiPActive)
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .statusBarHidden()
        .onAppear { showControls() }
        .onDisappear { hiding?.cancel() }
        .onChange(of: session.isPlaying) { _ in showControls() }
        .onChange(of: session.episode) { _ in showControls() }
        .onChange(of: session.isPiPActive) { _ in closePanel() }
        .onChange(of: isSliding) { isSliding in
            guard !isSliding, brightnessAtStart != nil else { return }
            brightnessAtStart = nil
            showControls()
        }
        .onChange(of: isPinching) { if !$0 { session.engine.surface.endPinch() } }
        // It can also be changed in Control Center, or while the app is away.
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { _ in readBrightness() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in readBrightness() }
        .task(id: session.isLoading) {
            // Most skips are done before anyone needs to see a spinner.
            if session.isLoading { try? await Task.sleep(nanoseconds: 400_000_000) }
            if !Task.isCancelled { showsSpinner = session.isLoading }
        }
    }

    private var areControlsVisible: Bool { isShowingControls && !isPanelOpen }

    // Touches

    /// Tap for the controls, double tap a side to skip, slide on the left for brightness, pinch to fill the screen.
    private var touchArea: some View {
        HStack(spacing: 0) {
            side(-10).gesture(brightnessDrag)
            side(10)
        }
        .ignoresSafeArea()
        .simultaneousGesture(
            MagnificationGesture()
                .updating($isPinching) { _, isPinching, _ in isPinching = true }
                .onChanged { session.engine.surface.pinch(by: $0) }
        )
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
            .updating($isSliding) { _, isSliding, _ in isSliding = true }
            .onChanged { value in
                if brightnessAtStart == nil {
                    // Swipes from the top and bottom edge belong to iOS, like the one for leaving the app.
                    let height = UIScreen.main.bounds.height, start = value.startLocation.y
                    guard !isPinching, abs(value.translation.height) > abs(value.translation.width), start > 30, start < height - 30 else { return }
                    brightnessAtStart = UIScreen.main.brightness
                    // The slider is one of the controls, so they all stay until the finger is gone.
                    if isPanelOpen { closePanel() } else { showControls() }
                    hiding?.cancel()
                }
                let level = min(max((brightnessAtStart ?? 0.5) - value.translation.height / 260, 0), 1)
                UIScreen.main.brightness = level
                withAnimation(.quick) { brightness = level }
            }
    }

    private func readBrightness() {
        guard brightnessAtStart == nil else { return }
        withAnimation(.quick) { brightness = UIScreen.main.brightness }
    }

    private func skip(_ seconds: Double) {
        Haptic.tap()
        session.skip(seconds)
        if seconds < 0 { backPresses += 1 } else { forwardPresses += 1 }
        showControls()
    }

    private func showControls() {
        withAnimation(.quick) { isShowingControls = true }
        hiding?.cancel()
        guard session.isPlaying, !hasVoiceOver else { return }
        hiding = Task {
            try? await Task.sleep(nanoseconds: 3_800_000_000)
            while session.isLoading, !Task.isCancelled { try? await Task.sleep(nanoseconds: 500_000_000) }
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
                // Dark enough in the middle for plain white symbols over a bright picture.
                .init(color: .black.opacity(0.6), location: 0), .init(color: .black.opacity(0.38), location: 0.35),
                .init(color: .black.opacity(0.38), location: 0.6), .init(color: .black.opacity(0.7), location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            BrightnessBar(value: brightness)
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
            if session.engine.canUsePiP {
                CircleButton(icon: "pip.enter", label: "Picture in picture") { session.engine.startPiP() }
            }
            PanelButton(quality: session.quality, range: session.range, isConfirmed: session.isQualityConfirmed) {
                hiding?.cancel()
                withAnimation(.stretch) { isPanelOpen = true }
            }
        }
    }

    private var middle: some View {
        HStack(spacing: 48) {
            SkipButton(seconds: -10, presses: backPresses) { skip(-10) }
            Button {
                session.togglePlay()
                showControls()
            } label: {
                ZStack {
                    if showsSpinner { ProgressView().controlSize(.large).tint(.white) } else {
                        Image(systemName: session.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 48))
                    }
                }
                .frame(width: 64, height: 64)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle(scale: 0.9))
            .accessibilityLabel(session.isPlaying ? "Pause" : "Play")
            SkipButton(seconds: 10, presses: forwardPresses) { skip(10) }
        }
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
                        .modifier(PillFill(isSolid: offer.kind == .nextEpisode))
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
            if isPanelOpen {
                // Shows the controls again, so the new quality can be seen changing.
                PlayerPanel(session: session, tab: $panelTab, onPick: closePanel)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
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

/// The seconds of quick taps add up and slide out to the side, and then the 10 comes back.
private struct SkipButton: View {
    let seconds: Int
    /// Goes up with every skip, also with ones from a double tap on the picture.
    let presses: Int
    let action: () -> Void
    @State private var total = 0
    @State private var isCounting = false
    @State private var restingOpacity = 1.0
    @State private var movingOpacity = 0.0
    @State private var movingOffset: CGFloat = 0
    @State private var motion: Task<Void, Never>?

    var body: some View {
        Button(action: action) {
            ZStack {
                Image(systemName: seconds < 0 ? "gobackward" : "goforward").font(.system(size: 36))
                Text("\(abs(seconds))").offset(y: 1).opacity(restingOpacity)
                Text("\(total)s").monospacedDigit().fixedSize().opacity(movingOpacity).offset(x: movingOffset)
            }
            .font(.system(size: 11, weight: .semibold))
            .frame(width: 56, height: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.9, hasHaptic: false))
        .accessibilityLabel(seconds < 0 ? "Back 10 seconds" : "Forward 10 seconds")
        .onChange(of: presses) { _ in animate() }
    }

    private func animate() {
        motion?.cancel()
        var atOnce = Transaction()
        atOnce.disablesAnimations = true
        withTransaction(atOnce) {
            total = (isCounting ? total : 0) + abs(seconds)
            isCounting = true
            movingOpacity = 0
            movingOffset = 0
        }
        withAnimation(.easeOut(duration: 0.1)) { restingOpacity = 0 }
        motion = Task {
            // One frame later, so it starts from the middle again and not from where the last one was.
            guard await pause(0.017) else { return }
            withAnimation(.easeOut(duration: 0.5)) { movingOffset = seconds < 0 ? -35 : 35 }
            guard await pause(0.15) else { return }
            withAnimation(.easeIn(duration: 0.1)) { movingOpacity = 1 }
            guard await pause(0.35) else { return }
            withAnimation(.easeOut(duration: 0.2)) { movingOpacity = 0 }
            guard await pause(0.2) else { return }
            isCounting = false
            withAnimation(.easeIn(duration: 0.15)) { restingOpacity = 1 }
        }
    }

    /// False when another tap came in the meantime.
    private func pause(_ seconds: Double) async -> Bool {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        return !Task.isCancelled
    }
}

/// Opens the panel, and shows the quality of the picture next to its icon. The digits roll over to the new one after switching.
private struct PanelButton: View {
    private struct Look: Equatable {
        let quality: String?
        let range: String?
        let isConfirmed: Bool
    }

    let quality: String?
    /// `HDR` or `Dolby Vision`, like in the list of versions.
    let range: String?
    /// The text is paler until the new picture is there.
    let isConfirmed: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 18, weight: .semibold))
                if let quality {
                    BadgeText(quality, range)
                        .font(.system(size: 15, weight: .semibold)).monospacedDigit().rollsDigits()
                        .opacity(isConfirmed ? 1 : 0.6)
                        .transition(.opacity)
                }
            }
            .fixedSize()
            .padding(.horizontal, 14)
            // A circle like the others until the quality is known.
            .frame(minWidth: 46)
            .frame(height: 46)
            .contentShape(Capsule())
            .glass()
            // Starts once the panel is out of the way.
            .animation(.spring(response: 0.5, dampingFraction: 0.8).delay(0.2), value: Look(quality: quality, range: range, isConfirmed: isConfirmed))
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Audio, subtitles and quality")
        .accessibilityValue([quality, range].compactMap { $0 }.joined(separator: ", "))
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

private enum PanelTab: Hashable { case audio, subtitles, quality }

private struct PlayerPanel: View {
    @ObservedObject var session: PlayerSession
    @Binding var tab: PanelTab
    let onPick: () -> Void
    @EnvironmentObject private var downloads: DownloadsModel
    @State private var choice: SourceChoice?

    var body: some View {
        VStack(spacing: 10) {
            Segments(options: [(.audio, "Audio"), (.subtitles, "Subtitles"), (.quality, "Quality")], selection: $tab)
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    switch tab {
                    case .audio:
                        ForEach(session.audio) { track in
                            row(PickLabel(title: BadgeText(track.name), details: track.details, isOn: track.isSelected)) { session.select(audio: track) }
                        }
                    case .subtitles:
                        row(PickLabel(title: BadgeText("Off"), isOn: !session.subtitles.contains(where: \.isSelected))) { session.select(subtitle: nil) }
                        ForEach(session.subtitles) { track in
                            row(PickLabel(title: BadgeText(track.name), details: track.details, isOn: track.isSelected)) { session.select(subtitle: track) }
                        }
                    case .quality:
                        ForEach(session.files) { file in
                            row(PickLabel(title: BadgeText(file), details: "Downloaded", mark: "play.fill", isOn: file.id == session.file?.id)) { play(file) }
                        }
                        VersionGroups(options: session.options.filter(\.isReady), ref: session.ref, current: session.stream?.url, inset: 10) { option in
                            if case .done(let file)? = downloads.version(option, of: session.ref) {
                                choice = SourceChoice(playDownload: { play(file) }, stream: { stream(option) })
                            } else {
                                stream(option)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .frame(maxHeight: .infinity)
        .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous), darkness: 0.68)
        .asksForSource($choice)
    }

    private func play(_ file: MediaFile) {
        onPick()
        session.choose(file)
    }

    private func stream(_ option: StreamOption) {
        onPick()
        session.choose(option)
    }

    private func row(_ label: PickLabel, action: @escaping () -> Void) -> some View {
        Button {
            Haptic.tap()
            action()
        } label: {
            label.padding(.horizontal, 10)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(label.isOn ? .isSelected : [])
    }
}
