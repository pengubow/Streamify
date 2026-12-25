import AVFoundation
import Combine
import Foundation
import MediaPlayer
import StreamifyCore
import UIKit

/// The time of the video, kept apart so only the seek bar redraws as it moves.
@MainActor
final class PlayerClock: ObservableObject {
    @Published fileprivate(set) var position = 0.0
    @Published fileprivate(set) var duration = 0.0
    @Published fileprivate(set) var buffered = 0.0
}

/// Everything about what is playing: finding the stream, resuming, tracks, saving progress and the next episode.
@MainActor
final class PlayerSession: ObservableObject {
    enum Phase: Equatable {
        case finding
        case playing
        case failed(String)
    }

    struct Offer: Equatable {
        enum Kind { case skipIntro, nextEpisode }
        let kind: Kind
        let title: String
    }

    @Published private(set) var phase = Phase.finding
    @Published private(set) var title: Title
    @Published private(set) var episode: Episode?
    @Published private(set) var next: Episode?
    @Published private(set) var isPlaying = true
    @Published private(set) var isLoading = true
    @Published private(set) var audio: [MediaTrack] = []
    @Published private(set) var subtitles: [MediaTrack] = []
    @Published private(set) var subtitle = ""
    @Published private(set) var options: [StreamOption] = []
    @Published private(set) var stream: StreamOption?
    /// The downloaded versions, and which of them is playing.
    @Published private(set) var files: [MediaFile] = []
    @Published private(set) var file: MediaFile?
    /// The stream, download or file that is opened. Says what the picture should be like.
    @Published private var promised: (any VideoVersion)?
    /// Like `1080p`, measured from the picture itself.
    @Published private var measuredQuality: String?
    @Published private var measuredRange: String?
    @Published private(set) var isPiPActive = false
    @Published private(set) var offer: Offer?

    /// What the release promises until the picture is there, and then what it really is.
    var quality: String? { measuredQuality ?? promised?.quality }
    /// `HDR` or `Dolby Vision`. While the picture is HDR, this says the same as the list of versions.
    var range: String? {
        guard measuredQuality != nil else { return promised?.range }
        // Files from before 2.0.2 don't know if they are Dolby Vision.
        guard measuredRange != nil, file == nil || file?.isDolbyVision != nil else { return measuredRange }
        return promised?.range ?? measuredRange
    }
    var isQualityConfirmed: Bool { measuredQuality != nil }

    let clock = PlayerClock()
    let engine = VideoEngine()
    var onClose: (() -> Void)?

    private let services: AppServices
    private(set) var ref: MediaRef
    private var identity: StreamIdentity?
    private var address: String?
    private var transfer: Transfer?
    private var ownsTransfer = false
    private var timing: Timing?
    private var work: Task<Void, Never>?
    private var extras: Task<Void, Never>?
    private var lastSave = Date.distantPast
    private var hasPickedAudio = false
    private var hasPickedSubtitle = false
    private var wasInterrupted = false
    private var failedStreams = Set<String>()
    private var commands: [(MPRemoteCommand, Any)] = []
    private var observers: [NSObjectProtocol] = []
    private var isClosed = false

    private var settings: AppSettings { services.settings }

    init(title: Title, ref: MediaRef, chosen: StreamOption?, saved: String? = nil, services: AppServices) {
        self.title = title
        self.ref = ref
        self.services = services
        connectEngine()
        setUpSystem()
        open(ref, chosen: chosen, saved: saved)
    }

    // Opening

    /// Starts a movie or episode. Used for the first one, the next one and for switching quality.
    /// `saved` is the ID of a certain download.
    private func open(_ ref: MediaRef, chosen: StreamOption? = nil, saved: String? = nil, at position: Double? = nil) {
        work?.cancel()
        extras?.cancel()
        engine.unload()
        measuredQuality = nil
        self.ref = ref
        phase = .finding
        isLoading = true
        offer = nil
        subtitle = ""
        hasPickedAudio = false
        hasPickedSubtitle = false
        work = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.prepare(ref)
                let start: Double
                if let position { start = position } else { start = await self.resumePoint(ref) }
                try await self.connect(ref, chosen: chosen, saved: saved)
                try Task.checkCancellation()
                guard let address = self.address else { return }
                self.clock.position = start
                self.engine.load(address, start: start)
                self.phase = .playing
                self.updateNowPlaying()
                self.loadExtras(ref)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.write("Player: could not open: \(error)")
                self.phase = .failed(Self.text(for: error))
            }
        }
    }

    private func prepare(_ ref: MediaRef) async throws {
        if let fresh = try await services.database.title(ref.titleId) { title = fresh }
        guard let season = ref.season, let number = ref.episode else {
            episode = nil
            next = nil
            return
        }
        episode = try await services.database.episodes(of: ref.titleId, season: season).first { $0.number == number }
            ?? Episode(titleId: ref.titleId, season: season, number: number)
        next = try await services.database.nextEpisode(after: ref)
    }

    private func resumePoint(_ ref: MediaRef) async -> Double {
        guard let saved = try? await services.database.progress(for: ref), !saved.isFinished, saved.position > 5 else { return 0 }
        // A few seconds back makes it easier to get into the scene again.
        return max(0, saved.position - 2)
    }

    /// Finds what to play: a finished download, one that is still running, or a stream.
    private func connect(_ ref: MediaRef, chosen: StreamOption?, saved: String?) async throws {
        let old = (address, transfer, ownsTransfer)
        (address, transfer, ownsTransfer) = (nil, nil, false)
        release(old)

        files = try await services.database.files(for: ref).filter {
            $0.kind == .video && FileManager.default.fileExists(atPath: services.content.appendingPathComponent($0.path).path)
        }
        // A download that was finished after it was picked has a file with the same ID. And a stream that was
        // downloaded before is played from the phone.
        var pick = files.first { file in file.id == saved || chosen.map { file.stream?.isSameFile(as: $0.identity) == true } == true }
        var running: (download: Download, transfer: Transfer)?
        if chosen == nil, pick == nil {
            if let saved { running = try await services.downloads.running(for: ref, id: saved) }
            if running == nil { pick = MediaFile.best(of: files, last: try await services.database.progress(for: ref)?.stream) }
            if running == nil, pick == nil { running = try await services.downloads.running(for: ref) }
        }
        file = pick
        if let pick {
            stream = nil
            identity = pick.stream
            promised = pick
            address = services.content.appendingPathComponent(pick.path).path
            return
        }
        if let running {
            stream = nil
            identity = running.download.stream
            promised = running.download
            transfer = running.transfer
            address = PlayerStream.register(running.transfer)
            return
        }
        let opened = try await services.streams.open(ref, chosen: chosen, preferredQuality: settings.quality, cache: services.streamCache, options: services.streamOptions)
        guard !Task.isCancelled, !isClosed else {
            opened.transfer.stop()
            throw CancellationError()
        }
        stream = opened.stream
        promised = opened.stream
        identity = opened.stream.identity
        transfer = opened.transfer
        ownsTransfer = true
        address = PlayerStream.register(opened.transfer, name: opened.stream.identity.fileName ?? "video")
    }

    private func release(_ old: (address: String?, transfer: Transfer?, isOwned: Bool)) {
        if let address = old.address { PlayerStream.unregister(address) }
        guard old.isOwned, let transfer = old.transfer else { return }
        transfer.stop()
        try? FileManager.default.removeItem(at: transfer.fileURL)
    }

    /// Things that may arrive after the video has started.
    private func loadExtras(_ ref: MediaRef) {
        extras = Task { [weak self] in
            guard let self else { return }
            self.timing = await self.services.intros.timing(for: ref)
            if let list = try? await self.services.streams.options(for: ref), !Task.isCancelled { self.options = list }
        }
    }

    private func addSeparateTracks() {
        let ref = ref, stream = stream
        Task { [weak self] in
            guard let self else { return }
            let files = (try? await self.services.database.files(for: ref)) ?? []
            guard self.ref == ref else { return }
            for file in files where file.kind != .video {
                let path = self.services.content.appendingPathComponent(file.path).path
                self.engine.add(file.kind == .audio ? .audio : .sub, path, title: file.name ?? "", language: file.languageCode ?? file.language ?? "")
            }
            for subtitle in stream?.subtitles ?? [] { self.engine.add(.sub, subtitle.url, title: "", language: subtitle.language) }
        }
    }

    // Engine

    private func connectEngine() {
        engine.onState = { [weak self] state in self?.update(state) }
        engine.onReady = { [weak self] in self?.addSeparateTracks() }
        engine.onTracks = { [weak self] tracks in self?.update(tracks) }
        engine.onSubtitle = { [weak self] text in if self?.subtitle != text { self?.subtitle = text } }
        engine.onRange = { [weak self] isHDR, isDolbyVision in
            guard let self else { return }
            self.measuredRange = VideoRange.name(isHDR: isHDR, isDolbyVision: isDolbyVision)
            if isDolbyVision, self.phase == .playing, let file = self.file, file.isDolbyVision == nil {
                let database = self.services.database
                Task { try? await database.markDolbyVision(file.id) }
            }
        }
        engine.onSize = { [weak self] width, height in
            guard let self, self.phase == .playing else { return }
            let name = Self.qualityName(width: width, height: height)
            if self.measuredQuality != name { self.measuredQuality = name }
        }
        engine.onPiP = { [weak self] in self?.isPiPActive = $0 }
        engine.onError = { [weak self] _ in self?.tryAnotherStream() }
    }

    private func update(_ state: VideoEngine.State) {
        guard phase == .playing else { return }
        if isPlaying != state.isPlaying {
            isPlaying = state.isPlaying
            if !state.isPlaying { save() }
            updateNowPlaying()
        }
        if isLoading != state.isLoading { isLoading = state.isLoading }
        if clock.duration != state.duration {
            clock.duration = state.duration
            updateNowPlaying()
        }
        // Four times a second is enough for a seek bar.
        if abs(clock.position - state.position) >= 0.25 { clock.position = state.position }
        if abs(clock.buffered - state.bufferedTo) >= 1 { clock.buffered = state.bufferedTo }
        updateOffer(state)
        if Date().timeIntervalSince(lastSave) > 8, state.isPlaying, !state.isLoading { save() }
        if state.hasEnded { ended() }
    }

    private func updateOffer(_ state: VideoEngine.State) {
        var value: Offer?
        if let start = timing?.introStart, let end = timing?.introEnd, timing?.key == ref.key, state.position >= start, state.position < end - 1 {
            value = Offer(kind: .skipIntro, title: "Skip intro")
        } else if next != nil, let credits = creditsStart, state.position >= credits {
            value = Offer(kind: .nextEpisode, title: "Next episode")
        }
        if value != offer { offer = value }
    }

    /// From IntroDB, or the last 30 seconds when it doesn't know this episode.
    private var creditsStart: Double? {
        guard clock.duration > 120 else { return nil }
        if timing?.key == ref.key, let start = timing?.creditsStart, start < clock.duration { return start }
        return clock.duration - 30
    }

    private var isFinished: Bool {
        guard clock.duration > 60 else { return false }
        return clock.position >= min(creditsStart ?? .infinity, clock.duration * 0.95)
    }

    private func ended() {
        guard phase == .playing else { return }
        save()
        if next != nil { playNext() } else { onClose?() }
    }

    private func tryAnotherStream() {
        // Errors of a video that is already being replaced don't matter any more.
        guard phase == .playing else { return }
        let position = clock.position, ref = ref
        guard file == nil, let failed = stream, failedStreams.count < 3 else {
            phase = .failed("This video can't be played.")
            return
        }
        failedStreams.insert(failed.url)
        phase = .finding
        isLoading = true
        Task {
            let others = ((try? await services.streams.options(for: ref)) ?? []).filter { $0.isReady && !failedStreams.contains($0.url) }
            guard self.ref == ref, phase == .finding, !isClosed else { return }
            if let other = others.first(where: { $0.quality == failed.quality }) ?? others.first {
                open(ref, chosen: other, at: position > 5 ? position : nil)
            } else {
                phase = .failed("This video can't be played.")
            }
        }
    }

    // Controls

    func togglePlay() { engine.state.isPlaying ? engine.pause() : engine.play() }

    func seek(to seconds: Double) {
        engine.seek(to: seconds)
        // The engine keeps it inside the video.
        clock.position = engine.state.position
        updateNowPlaying()
    }

    func skip(_ seconds: Double) { seek(to: engine.state.position + seconds) }

    func accept(_ offer: Offer) {
        switch offer.kind {
        case .skipIntro: if let end = timing?.introEnd { seek(to: end) }
        case .nextEpisode: playNext()
        }
    }

    func playNext() {
        guard let next else { return }
        save()
        failedStreams = []
        options = []
        stream = nil
        promised = nil
        timing = nil
        clock.position = 0
        clock.duration = 0
        clock.buffered = 0
        open(next.ref)
    }

    func choose(_ option: StreamOption) {
        guard option.url != stream?.url, file?.stream?.isSameFile(as: option.identity) != true else { return }
        let position = clock.position
        save()
        // Shown right away. Opening it takes a moment.
        stream = option
        promised = option
        file = nil
        open(ref, chosen: option, at: position)
    }

    func choose(_ file: MediaFile) {
        guard file.id != self.file?.id else { return }
        let position = clock.position
        save()
        stream = nil
        promised = file
        self.file = file
        open(ref, saved: file.id, at: position)
    }

    /// Wide movies have fewer lines than their name says, so the width counts too.
    private static func qualityName(width: Double, height: Double) -> String {
        let size = max(width, height * 16 / 9)
        let names: [(from: Double, name: String)] = [(7000, "4320p"), (3000, "2160p"), (2300, "1440p"), (1700, "1080p"), (1100, "720p"), (900, "576p"), (700, "480p")]
        return names.first { size >= $0.from }?.name ?? "\(Int(height))p"
    }

    func retry() {
        failedStreams = []
        open(ref, saved: file?.id, at: clock.position > 5 ? clock.position : nil)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        save()
        work?.cancel()
        extras?.cancel()
        tearDownSystem()
        let old = (address, transfer, ownsTransfer)
        // The stream may only go away once mpv has stopped reading it.
        engine.close { DispatchQueue.main.async { MainActor.assumeIsolated { self.release(old) } } }
    }

    // Tracks

    private func update(_ tracks: [MediaTrack]) {
        audio = tracks.filter { $0.kind == .audio }
        subtitles = tracks.filter { $0.kind == .sub }
        if !hasPickedAudio, let first = audio.first {
            hasPickedAudio = true
            let wanted = Self.best(audio, for: settings.audioLanguages)
            // Audio from a separate file doesn't start by itself.
            if let track = wanted ?? (audio.contains(where: \.isSelected) ? nil : first), !track.isSelected { engine.select(audio: track.id) }
        }
        // Separate subtitles arrive one by one, so this keeps looking until there is a match.
        if !hasPickedSubtitle, settings.showsSubtitles, let wanted = Self.best(subtitles, for: settings.subtitleLanguages) {
            hasPickedSubtitle = true
            engine.select(subtitle: wanted.id)
        }
    }

    /// The first track in the most wanted language, leaving commentary for people who pick it.
    private static func best(_ tracks: [MediaTrack], for languages: [String]) -> MediaTrack? {
        let normal = tracks.filter { !$0.title.localizedCaseInsensitiveContains("commentary") }
        for language in languages {
            if let match = normal.first(where: { $0.languageCode == language }) { return match }
        }
        return nil
    }

    func select(audio track: MediaTrack) {
        hasPickedAudio = true
        engine.select(audio: track.id)
        if let code = track.languageCode { settings.audioLanguages = [code] + settings.audioLanguages.filter { $0 != code } }
    }

    func select(subtitle track: MediaTrack?) {
        hasPickedSubtitle = true
        engine.select(subtitle: track?.id)
        settings.showsSubtitles = track != nil
        if let code = track?.languageCode { settings.subtitleLanguages = [code] + settings.subtitleLanguages.filter { $0 != code } }
    }

    // Progress

    private func save() {
        guard clock.duration > 0, clock.position > 1 else { return }
        lastSave = Date()
        let progress = WatchProgress(ref: ref, position: clock.position, duration: clock.duration, isFinished: isFinished, stream: identity)
        let database = services.database
        Task.detached { try? await database.saveProgress(progress) }
    }

    // Lock screen, headphones and calls

    private func setUpSystem() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playback, mode: .moviePlayback)
            try audioSession.setActive(true)
        } catch {
            AppLog.write("Player: audio session: \(error.localizedDescription)")
        }
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        func add(_ command: MPRemoteCommand, _ action: @escaping (PlayerSession, MPRemoteCommandEvent) -> Void) {
            command.isEnabled = true
            commands.append((command, command.addTarget { [weak self] event in
                MainActor.assumeIsolated { if let self { action(self, event) } }
                return .success
            }))
        }
        add(center.playCommand) { session, _ in session.engine.play() }
        add(center.pauseCommand) { session, _ in session.engine.pause() }
        add(center.togglePlayPauseCommand) { session, _ in session.togglePlay() }
        add(center.skipForwardCommand) { session, _ in session.skip(10) }
        add(center.skipBackwardCommand) { session, _ in session.skip(-10) }
        add(center.changePlaybackPositionCommand) { session, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { session.seek(to: event.positionTime) }
        }

        let notifications = NotificationCenter.default
        observers.append(notifications.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            // A call or an alarm. Goes on afterwards when iOS says that is fine.
            let hasBegun = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                guard let self else { return }
                if hasBegun {
                    self.wasInterrupted = self.engine.state.isPlaying
                    self.engine.pause()
                } else if self.wasInterrupted {
                    self.wasInterrupted = false
                    if options.contains(.shouldResume) { self.engine.play() }
                }
            }
        })
        observers.append(notifications.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            // Headphones were pulled out.
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { MainActor.assumeIsolated { self?.engine.pause() } }
        })
        observers.append(notifications.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.save() }
        })
    }

    private func tearDownSystem() {
        commands.forEach { $0.0.removeTarget($0.1) }
        commands = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.map { $0.name.isEmpty ? title.name : $0.name } ?? title.name,
            MPMediaItemPropertyPlaybackDuration: clock.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: engine.state.position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let label = ref.episodeLabel { info[MPMediaItemPropertyArtist] = "\(title.name) · \(label)" }
        if let image = title.poster.flatMap({ ImageStore.shared.cached($0, size: .poster, length: Poster.length) }) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    static func text(for error: Error) -> String {
        switch error {
        case StreamError.noAccount: return "Add a debrid key in Settings."
        case StreamError.nothingFound, StreamError.noIMDbNumber: return "No streams found."
        case StreamError.nothingPlayable(let reason) where reason.contains("access"): return "Your debrid service did not accept the key."
        case StreamError.nothingPlayable: return "None of the streams could be opened."
        case StreamError.http: return "Torrentio is not answering."
        case CatalogError.noKey, CatalogError.badKey: return "Check your TMDB key in Settings."
        case is URLError, TransferError.network: return "No connection."
        default: return "This video can't be played."
        }
    }
}

extension MediaTrack {
    /// Two letters where possible, so `eng`, `en` and `en-US` are the same.
    var languageCode: String? {
        guard !language.isEmpty, language != "und" else { return nil }
        let code = Locale.canonicalLanguageIdentifier(from: language)
        return String(code.prefix { $0 != "-" && $0 != "_" })
    }

    var name: String {
        if let languageCode { return Format.language(languageCode) }
        return title.isEmpty ? "Track \(id)" : title
    }

    var details: String {
        var parts: [String] = []
        if languageCode != nil, !title.isEmpty, title.lowercased() != name.lowercased() { parts.append(title) }
        if kind == .audio {
            let names = ["eac3": "Dolby Digital Plus", "ac3": "Dolby Digital", "truehd": "Dolby TrueHD", "dts": "DTS", "aac": "AAC", "flac": "FLAC", "opus": "Opus", "mp3": "MP3"]
            parts.append(names[codec] ?? codec.uppercased())
            let layouts = [1: "Mono", 2: "Stereo", 6: "5.1", 8: "7.1"]
            if let layout = layouts[channels] { parts.append(layout) }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
