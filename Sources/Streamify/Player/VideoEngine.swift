import AVFoundation
import AVKit
import Combine
import UIKit

/// Plays one video with mpv, including HDR, picture in picture and going to the background.
@MainActor
final class VideoEngine: NSObject {
    struct State: Equatable {
        /// What the person wants, not whether the picture is moving right now.
        var isPlaying = false
        var isLoading = true
        var hasEnded = false
        var position = 0.0
        var duration = 0.0
        var bufferedTo = 0.0
    }

    var onState: ((State) -> Void)?
    var onReady: (() -> Void)?
    var onTracks: (([MediaTrack]) -> Void)?
    var onSubtitle: ((String) -> Void)?
    var onRange: ((_ isHDR: Bool, _ isDolbyVision: Bool) -> Void)?
    /// Width and height of the picture, once it is known.
    var onSize: ((Double, Double) -> Void)?
    var onPiP: ((Bool) -> Void)?
    var onError: ((String) -> Void)?

    let surface = VideoSurface()
    private(set) var state = State() { didSet { if state != oldValue { onState?(state) } } }

    private var mpv: MPVHandle?
    private var pending: (address: String, start: Double, languages: [String])?
    private var acceptsAnyShape = false
    private var isIdle = true
    private var isSeeking = false
    /// Where the last seek goes. Until it arrives, positions from an earlier one are ignored, so quick skips add up.
    private var seekTarget: (position: Double, deadline: Date)?
    private var isWaitingForData = false
    private var hasSoundRunDry = false
    private var hasStarted = false
    private var gamma = "", primaries = "", peak = 0.0, dolbyProfile = 0.0
    private var range: (isHDR: Bool, isDolbyVision: Bool)?
    private var width = 0.0, height = 0.0
    private var pip: AVPictureInPictureController?
    private var isPiPBusy = false
    private var observers: [NSObjectProtocol] = []

    /// Where things stand while the app is in the background without PiP.
    private enum Absence {
        case none
        case away(wasPlaying: Bool)
        case returning(wasPlaying: Bool)
    }
    private var absence = Absence.none
    /// The place to come back to. Without video, mpv takes the time from the sound, and while that is paused
    /// in the background, it runs ahead by what the device still has.
    private var heldPosition: Double?
    private var returnCheck: Task<Void, Never>?
    /// iOS switches the sound of a sleeping app off without telling it. mpv would go on with a dead output,
    /// and the picture waits for the sound, so nothing would move.
    private var mayHaveLostSound = false
    private var movementCheck: Task<Void, Never>?

    var isPiPActive: Bool { pip?.isPictureInPictureActive ?? false }
    var canUsePiP: Bool { pip != nil }

    override init() {
        super.init()
        surface.onLayout = { [weak self] in self?.loadIfPossible() }
        setUpPiP()
        let center = NotificationCenter.default
        for (name, action) in [
            // Picture in picture may start by itself now, and its window gets the shape of the last frame.
            (UIApplication.willResignActiveNotification, { (engine: VideoEngine) in if engine.state.isPlaying { engine.surface.cropper.isOn = true } }),
            (UIApplication.didEnterBackgroundNotification, { $0.leave() }),
            (UIApplication.willEnterForegroundNotification, { $0.comeBack() }),
            (UIApplication.didBecomeActiveNotification, { engine in
                if !engine.isPiPActive, !engine.isPiPBusy { engine.surface.cropper.isOn = false }
                engine.comeBack()
                // Everything is ready before play is pressed. Only music from another app may go on until then.
                if engine.state.isPlaying || !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    _ = engine.renewSound(thenPlay: engine.state.isPlaying)
                }
            })
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }
    }

    // Loading

    /// `languages` are the wanted ones for the sound, the most wanted one first.
    func load(_ address: String, start: Double, languages: [String]) {
        pending = (address, start, languages)
        hasStarted = false
        hasSoundRunDry = false
        heldPosition = nil
        (gamma, primaries, peak, dolbyProfile, range) = ("", "", 0, 0, nil)
        (width, height) = (0, 0)
        seekTarget = nil
        state = State(isPlaying: true, position: start)
        loadIfPossible()
        // Normally the screen turns to landscape within a moment. Don't wait forever if it can't.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.acceptsAnyShape = true
            self?.loadIfPossible()
        }
    }

    /// Lets go of the current video, so its stream can be closed.
    func unload() {
        pending = nil
        hasStarted = false
        mpv?.command("stop")
    }

    private func loadIfPossible() {
        guard let pending, surface.isReady || (acceptsAnyShape && surface.window != nil),
              isPiPActive || UIApplication.shared.applicationState != .background else { return }
        if mpv == nil { mpv = makeMPV() }
        self.pending = nil
        guard let mpv else {
            onError?("mpv did not start")
            return
        }
        mpv.set("pause", state.isPlaying ? "no" : "yes")
        // Picked before the start, so no other language is heard first.
        mpv.set("alang", pending.languages.joined(separator: ","))
        mpv.command("loadfile", pending.address, "replace", "-1", "start=\(String(format: "%.3f", max(0, pending.start)))")
    }

    private func makeMPV() -> MPVHandle? {
        let options = [
            ("vo", "avfoundation"), ("avfoundation-composite-osd", "no"), ("ao", "avfoundation"),
            ("hwdec", "videotoolbox"), ("hwdec-codecs", "all"), ("hwdec-software-fallback", "yes"),
            ("target-colorspace-hint", "auto"), ("target-colorspace-hint-mode", "source"),
            ("video-rotate", "no"), ("video-sync", "audio"), ("interpolation", "no"), ("audio-display", "no"),
            ("audio-channels", "auto"), ("audio-normalize-downmix", "no"),
            // Subtitles are drawn by the app, on top of the video.
            ("sid", "no"), ("sub-auto", "no"), ("sub-visibility", "no"), ("subs-fallback", "no"),
            // The transfer engine keeps the big cache on disk, so mpv only needs a comfortable amount in memory.
            ("cache", "yes"), ("demuxer-readahead-secs", "60"), ("demuxer-max-bytes", "100663296"), ("demuxer-max-back-bytes", "33554432"),
            // Stops to fill up instead of stuttering when the data runs dry.
            ("cache-pause", "yes"), ("cache-pause-wait", "2"),
            // The same before the start and after seeking, so sound and picture begin together.
            ("cache-pause-initial", "yes"),
            ("keep-open", "yes"), ("pause", "yes"), ("config", "no"), ("input-default-bindings", "no")
        ]
        let handle = MPVHandle(window: surface.videoLayer, options: options) { [weak self] events in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(events) } }
        }
        handle?.observe(
            flags: ["pause", "paused-for-cache", "core-idle", "eof-reached", "seeking"],
            numbers: ["duration", "time-pos", "demuxer-cache-time", "track-list/count", "video-params/aspect", "video-params/w", "video-params/h", "video-params/sig-peak", "current-tracks/video/dolby-vision-profile"],
            texts: ["sub-text", "video-params/gamma", "video-params/primaries", "aid", "sid"]
        )
        return handle
    }

    func close(then completion: @escaping @Sendable () -> Void) {
        returnCheck?.cancel()
        movementCheck?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        pending = nil
        onState = nil; onReady = nil; onTracks = nil; onSubtitle = nil; onRange = nil; onSize = nil; onPiP = nil; onError = nil
        surface.onLayout = nil
        if isPiPActive { pip?.stopPictureInPicture() }
        pip?.delegate = nil
        pip = nil
        surface.setHDR(false)
        guard let mpv else { return completion() }
        self.mpv = nil
        // mpv draws into this layer until it has fully stopped.
        nonisolated(unsafe) let layer = surface.videoLayer
        mpv.close {
            withExtendedLifetime(layer) {}
            completion()
        }
    }

    // Controls

    func play() {
        if case .away = absence {
            absence = .away(wasPlaying: true)
            heldPosition = nil
        }
        if case .returning = absence {
            absence = .returning(wasPlaying: true)
        } else if !renewSound(thenPlay: true) {
            mpv?.set("pause", "no")
        }
        if state.hasEnded { seek(to: 0) }
        state.isPlaying = true
        checkMovement()
        pip?.invalidatePlaybackState()
    }

    func pause() {
        if case .away = absence {
            absence = .away(wasPlaying: false)
            heldPosition = state.position
        }
        if case .returning = absence { absence = .returning(wasPlaying: false) }
        mpv?.set("pause", "yes")
        state.isPlaying = false
        // Without sound, iOS soon puts the app to sleep.
        if UIApplication.shared.applicationState == .background { mayHaveLostSound = true }
        pip?.invalidatePlaybackState()
    }

    func seek(to seconds: Double) {
        let end = state.duration > 1 ? state.duration - 0.5 : .infinity
        let target = min(max(0, seconds), end)
        movementCheck?.cancel()
        isSeeking = true
        state.hasEnded = false
        state.position = target
        seekTarget = (target, Date().addingTimeInterval(4))
        mpv?.command("seek", String(format: "%.3f", target), "absolute+exact")
        updateLoading()
        pip?.invalidatePlaybackState()
    }

    func select(audio id: Int) { mpv?.set("aid", String(id)) }
    func select(subtitle id: Int?) {
        mpv?.set("sid", id.map(String.init) ?? "no")
        if id == nil { onSubtitle?("") }
    }

    func add(_ kind: MediaTrack.Kind, _ address: String, title: String, language: String) {
        // Loaded into the same mpv, so it runs on the same clock as the picture.
        mpv?.command(kind == .audio ? "audio-add" : "sub-add", address, "auto", title, language)
    }

    // Events

    private func handle(_ events: [MPVEvent]) {
        guard mpv != nil else { return }
        var next = state
        var hasNewTracks = false, hasNewColors = false, hasNewSize = false
        for event in events {
            switch event {
            case .flag("pause", let isPaused):
                if case .none = absence, pending == nil { next.isPlaying = !isPaused }
            case .flag("paused-for-cache", let value):
                isWaitingForData = value
                if value { clearOldSound() }
            case .soundRanDry:
                hasSoundRunDry = true
                if isWaitingForData { clearOldSound() }
            case .flag("core-idle", let value): isIdle = value
            case .flag("seeking", let value): isSeeking = value
            case .flag("eof-reached", let value): next.hasEnded = value && hasStarted
            case .number("duration", let value): next.duration = max(0, value)
            case .number("time-pos", let value): if !isSeeking, heldPosition == nil, hasArrived(value) { next.position = max(0, value) }
            case .number("demuxer-cache-time", let value): next.bufferedTo = max(0, value)
            case .number("track-list/count", _), .text("aid", _), .text("sid", _): hasNewTracks = true
            case .number("video-params/aspect", let value): surface.aspect = value
            case .number("video-params/w", let value): width = value; hasNewSize = true
            case .number("video-params/h", let value): height = value; hasNewSize = true
            case .number("video-params/sig-peak", let value): peak = value; hasNewColors = true
            case .number("current-tracks/video/dolby-vision-profile", let value): dolbyProfile = value; hasNewColors = true
            case .text("video-params/gamma", let value): gamma = value; hasNewColors = true
            case .text("video-params/primaries", let value): primaries = value; hasNewColors = true
            case .text("sub-text", let value): onSubtitle?(value)
            case .loaded: hasNewTracks = true
            case .restarted:
                isSeeking = false
                hasSoundRunDry = false
                state = next
                started()
                next = state
            case .failed(let reason):
                AppLog.write("Player: \(reason)")
                onError?(reason)
            default: break
            }
        }
        state = next
        updateLoading()
        if hasNewColors { updateHDR() }
        if hasNewSize, pending == nil, width > 0, height > 0 { onSize?(width, height) }
        if hasNewTracks { Task { [weak self] in if let tracks = await self?.mpv?.tracks() { self?.onTracks?(tracks) } } }
    }

    private func hasArrived(_ position: Double) -> Bool {
        guard let seekTarget else { return true }
        guard abs(position - seekTarget.position) < 1.5 || Date() > seekTarget.deadline else { return false }
        self.seekTarget = nil
        return true
    }

    private func updateLoading() {
        state.isLoading = !hasStarted || isSeeking || isWaitingForData || (isIdle && state.isPlaying && !state.hasEnded)
    }

    private func updateHDR() {
        let isWide = primaries.contains("2020") || gamma == "pq" || gamma == "hlg"
        let isDolbyVision = dolbyProfile > 0, isHDR = isDolbyVision || peak > 1 || isWide
        guard range?.isHDR != isHDR || range?.isDolbyVision != isDolbyVision else { return }
        if range?.isHDR != isHDR { surface.setHDR(isHDR) }
        range = (isHDR, isDolbyVision)
        onRange?(isHDR, isDolbyVision)
    }

    private func started() {
        if !hasStarted {
            hasStarted = true
            onReady?()
        }
        if case .returning = absence { finishReturn() }
        pip?.invalidatePlaybackState()
    }

    // Sound

    /// After waiting for data, mpv puts new sound on top of what the device still has, and it runs ahead of the picture.
    /// Seeking to the same spot clears the device. It costs no time, because the data is missing anyway.
    private func clearOldSound() {
        guard hasSoundRunDry, hasStarted, !isSeeking else { return }
        hasSoundRunDry = false
        mpv?.command("seek", "0", "relative+exact")
    }

    /// Call when iOS gives the sound to something else, like a call or another app.
    func soundWasTaken() { mayHaveLostSound = true }

    /// Makes a new sound output when the old one may be dead. Returns true when it did, and then playing goes on by itself.
    private func renewSound(thenPlay: Bool) -> Bool {
        guard mayHaveLostSound, let mpv else { return false }
        guard UIApplication.shared.applicationState != .background else {
            // A new output would let go of the sound first, and iOS might not give it back in the background.
            do { try AVAudioSession.sharedInstance().setActive(true) } catch { AppLog.write("Player: no sound in the background: \(error.localizedDescription)") }
            return false
        }
        mayHaveLostSound = false
        AppLog.write("Player: new sound output")
        // mpv switches the sound of the app on again when it makes the new one.
        mpv.command("ao-reload")
        // That drops the sound it had read ahead, so it has to be read again.
        prepare(at: state.position, thenPlay: thenPlay)
        return true
    }

    /// Notices when nothing moves after pressing play, and tries a new sound output.
    private func checkMovement() {
        movementCheck?.cancel()
        let start = state.position
        movementCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, case .none = self.absence, self.hasStarted, self.state.isPlaying, !self.state.hasEnded,
                  !self.isSeeking, !self.isWaitingForData, abs(self.state.position - start) < 1 else { return }
            AppLog.write("Player: nothing moves after pressing play")
            self.mayHaveLostSound = true
            _ = self.renewSound(thenPlay: true)
        }
    }

    // Background

    /// iOS takes the video decoder away in the background, so video is switched off and only sound could go on.
    private func leave() {
        if !(isPiPActive || isPiPBusy) || !state.isPlaying { mayHaveLostSound = true }
        guard mpv != nil, !isPiPActive, !isPiPBusy else { return }
        if case .away = absence { return }
        returnCheck?.cancel()
        let wasPlaying: Bool
        if case .returning(let value) = absence { wasPlaying = value } else { wasPlaying = state.isPlaying }
        absence = .away(wasPlaying: wasPlaying)
        heldPosition = state.position
        mpv?.set("pause", "yes")
        mpv?.set("vid", "no")
    }

    /// Comes back to the exact same spot: picture first, then sound and picture together.
    private func comeBack() {
        loadIfPossible()
        guard let mpv, case .away(let wasPlaying) = absence else { return }
        if surface.needsFlush { surface.videoLayer.flush() }
        mpv.set("pause", "yes")
        mpv.set("vid", "auto")
        prepare(at: heldPosition ?? state.position, thenPlay: wasPlaying)
        heldPosition = nil
    }

    /// Gets picture and sound ready at one spot while paused, so that they start together and without a jump.
    private func prepare(at position: Double, thenPlay: Bool) {
        returnCheck?.cancel()
        absence = .returning(wasPlaying: thenPlay)
        isSeeking = true
        mpv?.set("pause", "yes")
        // An exact seek decodes from the previous keyframe, so the first frame shown is the right one.
        mpv?.command("seek", String(format: "%.3f", position), "absolute+exact")
        updateLoading()
        returnCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            AppLog.write("Player: no picture after coming back, going on anyway")
            self?.resumeAfterReturn()
        }
    }

    private func finishReturn() {
        returnCheck?.cancel()
        returnCheck = Task { [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.surface.needsFlush { self.surface.videoLayer.flush() }
                if !self.isSeeking, self.surface.showsPicture { break }
            }
            guard !Task.isCancelled else { return }
            self?.resumeAfterReturn()
        }
    }

    private func resumeAfterReturn() {
        guard case .returning(let wasPlaying) = absence else { return }
        absence = .none
        isSeeking = false
        if wasPlaying { play() }
        updateLoading()
    }

    // Picture in picture

    private func setUpPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let controller = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: surface.videoLayer, playbackDelegate: self))
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pip = controller
    }

    func startPiP() {
        guard let pip else { return }
        guard pip.isPictureInPicturePossible else { return AppLog.write("Player: PiP is not possible right now") }
        let cropper = surface.cropper!
        cropper.isOn = true
        if cropper.isWaiting, !state.isPlaying, !state.hasEnded, case .none = absence { seek(to: state.position) }
        Task { [weak self] in
            for _ in 0..<40 where cropper.isWaiting { try? await Task.sleep(nanoseconds: 25_000_000) }
            // Nil when the player was closed in the meantime.
            self?.pip?.startPictureInPicture()
        }
    }
}

extension VideoEngine: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isPiPBusy = true
        // It goes on playing, so the app won't be asleep.
        if state.isPlaying { mayHaveLostSound = false }
        AppLog.write("Player: PiP starts, \(surface.cropper.summary)")
        surface.isInPiP = true
        surface.cropper.isOn = true
        onPiP?(true)
        // iOS may have announced the background first.
        comeBack()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isPiPBusy = false
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        AppLog.write("Player: PiP failed: \(error.localizedDescription)")
        pipEnded()
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isPiPBusy = true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        pipEnded()
    }

    private func pipEnded() {
        isPiPBusy = false
        surface.isInPiP = false
        surface.cropper.isOn = false
        onPiP?(false)
        if UIApplication.shared.applicationState == .background {
            leave()
        } else if surface.needsFlush {
            surface.videoLayer.flush()
            seek(to: state.position)
        }
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void
    ) {
        // The player screen stays open during PiP, so there is nothing to rebuild.
        done(true)
    }
}

extension VideoEngine: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing { play() } else { pause() }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: max(state.duration, 1), preferredTimescale: 1000))
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { !state.isPlaying }

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {
        AppLog.write("Player: PiP window is \(size.width)×\(size.height)")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime, completion done: @escaping () -> Void) {
        seek(to: state.position + interval.seconds)
        done()
    }
}
