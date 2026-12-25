import BackgroundTasks
import StreamifyCore
import UIKit

/// Keeps the app running after it is left while something downloads. iOS shows the progress on the lock screen,
/// with a button to stop it. Needs iOS 26. Without it, or when iOS ends it early, iOS gets the downloads instead.
@MainActor
final class KeepAlive {
    /// iOS ends a task whose progress stands still, so even a small step has to count.
    private static let steps = 1_000_000
    /// Holds the prefix that is being registered, to notice when that made the app crash.
    private static let trialKey = "backgroundTrial"
    private static let crashedKey = "backgroundCrashed"

    private let downloads: DownloadQueue
    private let onStop: () async -> Void
    private var task: BGTask?
    private var follower: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    /// The name that is being tried, and what iOS had to say about it.
    private var trial: (name: String, problem: NSError?)?
    private var workingPrefix: String?
    private var nextTry = Date.distantPast
    private var isRefused = false
    private var isAway = false
    /// What was there when the app was left, for the log.
    private var before: (date: Date, bytes: [String: Int64])?

    /// `onStop` runs before the app may be put to sleep.
    init(downloads: DownloadQueue, onStop: @escaping () async -> Void) {
        self.downloads = downloads
        self.onStop = onStop
        let defaults = UserDefaults.standard
        if let prefix = defaults.string(forKey: Self.trialKey) {
            defaults.removeObject(forKey: Self.trialKey)
            defaults.set((defaults.stringArray(forKey: Self.crashedKey) ?? []) + [prefix], forKey: Self.crashedKey)
            AppLog.write("Background: \(prefix)* made the app stop, it is not used any more")
        }
    }

    /// Call whenever the list of downloads changes.
    func update(hasDownloads: Bool) {
        if hasDownloads { request() }
    }

    // Leaving and coming back

    /// Call when the app is about to be left, while it is still in front.
    func leave() async {
        isAway = true
        guard let progress = try? await downloads.progress(), !progress.waiting.isEmpty, isAway else { return }
        before = (Date(), Dictionary(progress.waiting.map { ($0.id, $0.download.receivedBytes) }) { first, _ in first })
        guard task == nil else { return }
        await downloads.willLeaveForeground()
    }

    func comeBack() async {
        isAway = false
        let way = task != nil ? "task" : "iOS"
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

    // Starting the task

    /// Does nothing when it is already running, or can't be started right now.
    private func request() {
        guard #available(iOS 26.0, *), task == nil, starting == nil, !isRefused, Date() > nextTry,
              UIApplication.shared.applicationState == .active else { return }
        starting = Task {
            await start()
            starting = nil
        }
    }

    /// iOS drops a task without a word when its name doesn't fit the signature. So each name has to prove itself.
    @available(iOS 26.0, *)
    private func start() async {
        let crashed = UserDefaults.standard.stringArray(forKey: Self.crashedKey) ?? []
        if workingPrefix == nil {
            AppLog.write("Background: signed as \(AppSignature.appID ?? "unknown"), bundle ID \(Bundle.main.bundleIdentifier ?? "unknown")")
        }
        for prefix in workingPrefix.map({ [$0] }) ?? PermittedTasks.prefixes.filter({ !crashed.contains($0) }) {
            guard task == nil, UIApplication.shared.applicationState == .active else { return }
            let name = prefix + UUID().uuidString
            guard register(name, prefix: prefix) else {
                AppLog.write("Background: \(prefix)* could not be registered")
                continue
            }
            submit(name)
            // It starts within a tenth of a second when everything is fine.
            for _ in 0..<30 where task == nil && trial?.problem == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard task == nil else {
                if workingPrefix == nil { AppLog.write("Background: \(prefix)* works") }
                workingPrefix = prefix
                return
            }
            let problem = trial?.problem
            trial = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: name)
            AppLog.write("Background: \(prefix)* did not start: \(problem.map { "\($0.domain) \($0.code) \($0.localizedDescription)" } ?? "no reason given")")
            let code = problem.flatMap { BGTaskScheduler.Error.Code(rawValue: $0.code) }
            if code == .immediateRunIneligible || code == .tooManyPendingTaskRequests {
                // The phone is busy. That says nothing about the name.
                nextTry = Date().addingTimeInterval(60)
                return
            }
        }
        if workingPrefix == nil { isRefused = true } else { nextTry = Date().addingTimeInterval(60) }
    }

    @available(iOS 26.0, *)
    private func register(_ name: String, prefix: String) -> Bool {
        PermittedTasks.allow(name, prefix: prefix)
        UserDefaults.standard.set(prefix, forKey: Self.trialKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.trialKey) }
        return BGTaskScheduler.shared.register(forTaskWithIdentifier: name, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                self.begin(task)
            }
        }
    }

    @available(iOS 26.0, *)
    private func submit(_ name: String) {
        trial = (name, nil)
        let request = BGContinuedProcessingTaskRequest(identifier: name, title: "Downloading", subtitle: "Starting")
        // Now or not at all. A waiting request would not start any more once the app is left.
        request.strategy = .fail
        let scheduler = BGTaskScheduler.shared
        // iOS 27 has a new call that also reports problems found later. Called by name, because older SDKs don't have it.
        let selector = NSSelectorFromString("submitTaskRequest:completionHandler:")
        if scheduler.responds(to: selector) {
            let done: @convention(block) (NSError?) -> Void = { [weak self] error in
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.trial?.name == name { self?.trial?.problem = error } } }
            }
            _ = scheduler.perform(selector, with: request, with: unsafeBitCast(done, to: AnyObject.self))
        } else {
            do { try scheduler.submit(request) } catch { trial?.problem = error as NSError }
        }
    }

    @available(iOS 26.0, *)
    private func begin(_ task: BGContinuedProcessingTask) {
        guard self.task == nil else { return task.setTaskCompleted(success: false) }
        AppLog.write("Background: started")
        self.task = task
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
