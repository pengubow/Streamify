import BackgroundTasks
import StreamifyCore
import UIKit

/// Keeps the app running after it is left while something downloads. iOS shows the progress on the lock screen,
/// with a button to stop it. Needs iOS 26. Without it, or when iOS ends it early, iOS gets the downloads instead.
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

    /// `onStop` runs before the app may be put to sleep.
    init(downloads: DownloadQueue, onStop: @escaping () async -> Void) {
        self.downloads = downloads
        self.onStop = onStop
    }

    var isRunning: Bool { task != nil }

    /// Call while downloads are active. Does nothing when it is already running, or can't be started right now.
    func request() {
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
            AppLog.write("Background: iOS does not know the task \(name)")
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
            if UIApplication.shared.applicationState == .background { await downloads.willLeaveForeground() }
            await onStop()
            task.setTaskCompleted(success: false)
        }
    }
}
