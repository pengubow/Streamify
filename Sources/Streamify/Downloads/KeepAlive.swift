import AVFoundation
import BackgroundTasks
import StreamifyCore
import UIKit

/// Keeps the app running after it is left while something downloads, in the best way that works:
/// 1. A task of iOS 26, with progress on the lock screen. iOS only allows it when the app is signed under its own ID.
/// 2. Silent sound, which works with every signature.
/// 3. Neither. Then iOS gets the downloads and fetches them by itself.
@MainActor
final class KeepAlive {
    /// iOS ends a task whose progress stands still, so even a small step has to count.
    private static let steps = 1_000_000

    private let downloads: DownloadQueue
    private let onStop: () async -> Void
    private var task: BGTask?
    private var follower: Task<Void, Never>?
    /// A name can only be registered once, so it is kept until a task has used it.
    private var spareName: String?
    private var requestedAt: Date?
    private var nextTry = Date.distantPast
    private var isRefused = false

    private let sound = SilentSound()
    private var soundWatcher: Task<Void, Never>?
    private var interruptions: NSObjectProtocol?
    private var isAway = false
    private var hasDownloads = false
    /// What was there when the app was left, for the log.
    private var before: (date: Date, bytes: [String: Int64])?

    /// `onStop` runs before the app may be put to sleep.
    init(downloads: DownloadQueue, onStop: @escaping () async -> Void) {
        self.downloads = downloads
        self.onStop = onStop
        interruptions = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let hasBegun = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated { self?.interrupted(hasBegun: hasBegun) }
        }
    }

    /// Call whenever the list of downloads changes.
    func update(hasDownloads: Bool) {
        self.hasDownloads = hasDownloads
        if hasDownloads { request() }
    }

    // Leaving and coming back

    /// Call when the app is about to be left, while it is still in front.
    func leave() async {
        isAway = true
        // Before anything that takes time, because in the background iOS may not allow it any more.
        let hasSound = hasDownloads && task == nil && sound.start()
        guard let progress = try? await downloads.progress(), !progress.waiting.isEmpty, isAway else { return stopSound() }
        before = (Date(), Dictionary(progress.waiting.map { ($0.id, $0.download.receivedBytes) }) { first, _ in first })
        guard task == nil else { return stopSound() }
        if hasSound || sound.start() {
            watchSound()
        } else {
            AppLog.write("Background: iOS gets the downloads")
            await downloads.willLeaveForeground()
        }
    }

    func comeBack() async {
        isAway = false
        let way = task != nil ? "task" : sound.isPlaying ? "sound" : "iOS"
        stopSound()
        await downloads.didReturnToForeground()
        guard let before else { return }
        self.before = nil
        let seconds = Int(Date().timeIntervalSince(before.date))
        // A look at the notifications is not worth a line.
        guard seconds >= 10, let progress = try? await downloads.progress() else { return }
        let left = Dictionary(progress.waiting.map { ($0.id, $0.download.receivedBytes) }) { first, _ in first }
        let received = before.bytes.reduce(0) { $0 + max(0, (left[$1.key] ?? $1.value) - $1.value) }
        AppLog.write("Background: away for \(seconds) s (\(way)), \(before.bytes.keys.filter { left[$0] == nil }.count) done, \(Format.size(received)) more of the others")
    }

    private func watchSound() {
        soundWatcher?.cancel()
        soundWatcher = Task {
            var last = (fraction: -1.0, date: Date())
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled, isAway, let progress = try? await downloads.progress() else { continue }
                if progress.waiting.isEmpty {
                    AppLog.write("Background: all downloads are done")
                    await onStop()
                    return stopSound()
                }
                if progress.fraction != last.fraction { last = (progress.fraction, Date()) }
                // Without a connection there is no reason to use the battery. iOS waits for one better.
                guard Date().timeIntervalSince(last.date) > 300 else { continue }
                AppLog.write("Background: nothing arrived for 5 minutes, iOS gets the downloads")
                await downloads.willLeaveForeground()
                await onStop()
                return stopSound()
            }
        }
    }

    private func stopSound() {
        soundWatcher?.cancel()
        soundWatcher = nil
        sound.stop()
    }

    /// A call or an alarm stops the sound, and then iOS may put the app to sleep.
    private func interrupted(hasBegun: Bool) {
        guard isAway, task == nil, before != nil else { return }
        if hasBegun, soundWatcher != nil {
            AppLog.write("Background: the sound was interrupted, iOS gets the downloads")
            soundWatcher?.cancel()
            soundWatcher = nil
            Task { await downloads.willLeaveForeground() }
        } else if !hasBegun, soundWatcher == nil {
            sound.stop()
            guard sound.start() else { return }
            watchSound()
            Task { await downloads.didReturnToForeground() }
        }
    }

    // The task of iOS 26

    /// Does nothing when it is already running, or can't be started right now.
    private func request() {
        guard #available(iOS 26.0, *), task == nil, !isRefused, Date() > nextTry, UIApplication.shared.applicationState == .active else { return }
        if let requestedAt, Date().timeIntervalSince(requestedAt) < 30 { return }
        guard let name = spareName ?? register() else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: name)
        let request = BGContinuedProcessingTaskRequest(identifier: name, title: "Downloading", subtitle: "Starting")
        // Now or not at all. A waiting request would not start any more once the app is left.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            requestedAt = Date()
            // Under some signatures iOS accepts it and then never starts it.
            Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard task == nil, requestedAt != nil else { return }
                isRefused = true
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: name)
                AppLog.write("Background: iOS accepted the task but did not start it. App ID: \(Bundle.main.bundleIdentifier ?? "none")")
            }
        } catch {
            requestedAt = nil
            nextTry = Date().addingTimeInterval(60)
            isRefused = (error as? BGTaskScheduler.Error)?.code == .notPermitted
            AppLog.write("Background: iOS did not start the task (\(error)). App ID: \(Bundle.main.bundleIdentifier ?? "none")")
        }
    }

    @available(iOS 26.0, *)
    private func register() -> String? {
        let patterns = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard let pattern = patterns.first(where: { $0.hasSuffix(".*") }) else { return nil }
        let name = String(pattern.dropLast()) + UUID().uuidString
        let isKnown = BGTaskScheduler.shared.register(forTaskWithIdentifier: name, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                self.begin(task)
            }
        }
        guard isKnown else {
            isRefused = true
            AppLog.write("Background: iOS does not allow the task. App ID: \(Bundle.main.bundleIdentifier ?? "none")")
            return nil
        }
        spareName = name
        return name
    }

    @available(iOS 26.0, *)
    private func begin(_ task: BGContinuedProcessingTask) {
        guard self.task == nil else { return task.setTaskCompleted(success: false) }
        AppLog.write("Background: started")
        self.task = task
        spareName = nil
        requestedAt = nil
        stopSound()
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.expire(task) } }
        }
        follower = Task {
            await downloads.beginBatch()
            // When the app was left at the same moment, iOS already has the downloads. They go on faster here.
            await downloads.didReturnToForeground()
            await follow(task)
        }
    }

    @available(iOS 26.0, *)
    private func follow(_ task: BGContinuedProcessingTask) async {
        var shown = ("", "")
        while !Task.isCancelled {
            if let progress = try? await downloads.progress(), !Task.isCancelled {
                task.progress.totalUnitCount = Int64(max(progress.count, 1) * Self.steps)
                task.progress.completedUnitCount = Int64(progress.fraction * Double(task.progress.totalUnitCount))
                guard !progress.waiting.isEmpty else { return await finish(task, isSuccess: progress.failed == 0) }
                let text = Self.text(progress)
                if text != shown {
                    shown = text
                    task.updateTitle(text.0, subtitle: text.1)
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private static func text(_ progress: QueueProgress) -> (String, String) {
        let speed = progress.bytesPerSecond > 1000 ? Format.size(Int64(progress.bytesPerSecond)) + "/s" : nil
        let left = progress.secondsLeft.map(Format.left)
        guard progress.count == 1, let only = progress.waiting.first else {
            return ("Downloading \(progress.count) videos", ["\(progress.finished) done", speed].compactMap { $0 }.joined(separator: " · "))
        }
        let details = [only.download.ref.episodeLabel, speed, left].compactMap { $0 }.joined(separator: " · ")
        return (only.title.name, details.isEmpty ? "Starting" : details)
    }

    private func finish(_ task: BGTask, isSuccess: Bool) async {
        AppLog.write("Background: all downloads are done")
        self.task = nil
        follower = nil
        await onStop()
        task.setTaskCompleted(success: isSuccess)
    }

    /// iOS needs the resources, the progress stood still, or the person stopped it. iOS doesn't say which.
    private func expire(_ task: BGTask) {
        guard self.task === task else { return }
        AppLog.write("Background: stopped by iOS or on the lock screen")
        follower?.cancel()
        follower = nil
        self.task = nil
        nextTry = Date().addingTimeInterval(10)
        Task {
            if isAway { await downloads.willLeaveForeground() }
            await onStop()
            task.setTaskCompleted(success: false)
        }
    }
}
