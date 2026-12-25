import Foundation

public struct DownloadActivity: Equatable, Sendable {
    public var receivedBytes: Int64
    public var totalBytes: Int64
    public var bytesPerSecond: Double
    public var connections: Int

    public var fraction: Double { min(Double(receivedBytes) / Double(max(totalBytes, 1)), 1) }

    public var secondsLeft: Double? {
        guard bytesPerSecond > 1000 else { return nil }
        return Double(totalBytes - receivedBytes) / bytesPerSecond
    }
}

/// Everything that is being downloaded, taken together.
public struct QueueProgress: Equatable, Sendable {
    public let finished: Int
    public let failed: Int
    /// Running and waiting downloads, in their order.
    public let waiting: [DownloadItem]
    public let fraction: Double
    public let bytesPerSecond: Double
    /// Only known when a single download is left.
    public let secondsLeft: Double?

    public var count: Int { finished + failed + waiting.count }
}

/// Runs downloads one after another and keeps their records in the database.
public actor DownloadQueue {
    private struct Job {
        var task: Task<Void, Never>
        var transfer: Transfer?
    }

    /// The file behind the link of a waiting download, or nil when it could not be found.
    private struct Prepared {
        let remote: RemoteFile?
        let date = Date()
        var isFresh: Bool { Date().timeIntervalSince(date) < (remote == nil ? 60 : 3600) }
    }

    /// How many waiting downloads iOS can get on top of the running ones.
    private static let lookahead = 10

    private let database: AppDatabase
    private let content: URL
    private let link: @Sendable (Download) -> LinkSource
    private let makeOptions: @Sendable () -> Transfer.Options
    private let background: BackgroundWorker?
    private var jobs: [String: Job] = [:]
    private var starting = Set<String>()
    /// Only kept in memory, because they contain the debrid key. After a restart Torrentio is asked for a new one.
    private var links: [String: String] = [:]
    private var isOnline = true
    /// iOS is downloading while the app is asleep, so nothing new is started here.
    private var isAway = false
    private var prepared: [String: Prepared] = [:]
    private var preparing: Task<Void, Never>?
    /// Downloads whose complete file is just being moved into place.
    private var storing = Set<String>()
    private var finishedInBatch = Set<String>()
    private var failedInBatch = Set<String>()
    private var activity: [String: DownloadActivity] = [:]
    private var listeners: [UUID: AsyncStream<[String: DownloadActivity]>.Continuation] = [:]
    public private(set) var limit: Int

    /// A second download only helps when the first one can't fill the line.
    public init(
        database: AppDatabase, content: URL, limit: Int = 2, link: @escaping @Sendable (Download) -> LinkSource,
        options: @escaping @Sendable () -> Transfer.Options = { .init(keepsWholeFile: true) }, background: BackgroundWorker? = nil
    ) {
        self.background = background
        self.database = database
        self.content = content
        self.limit = limit
        self.link = link
        makeOptions = options
    }

    /// Call once at launch. iOS can also start the app in the background, only to report finished parts.
    public func start(isInFront: Bool = true) async throws {
        isAway = !isInFront
        try await database.requeueInterruptedDownloads()
        await fill()
    }

    /// Adds a stream to the queue. Returns the existing one when it is already there, and nil when it was downloaded before.
    @discardableResult
    public func add(_ stream: StreamOption, for ref: MediaRef) async throws -> Download? {
        guard let title = try await database.title(ref.titleId) else { return nil }
        let isHere = try await database.files(for: ref).contains {
            $0.stream?.isSameFile(as: stream.identity) == true && FileManager.default.fileExists(atPath: content.appendingPathComponent($0.path).path)
        }
        guard !isHere else { return nil }
        let id = UUID().uuidString
        let download = Download(
            id: id, ref: ref, url: stream.identity.infoHash == nil ? stream.url : nil, stream: stream.identity, resolution: stream.resolution,
            isHDR: stream.isHDR, isDolbyVision: stream.isDolbyVision,
            path: DownloadPath.make(folder: title.folder, ref: ref, quality: stream.quality, id: id, link: stream.identity.fileName.map { "file:///" + ($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "") })
        )
        let added = try await database.enqueue(download)
        if added.id == id { links[id] = stream.url }
        await fill()
        return added
    }

    public func pause(_ id: String) async throws {
        try await database.updateDownload(id) { $0.state = .paused; $0.error = nil }
        await background?.cancel(downloadId: id)
        await end(id)
        await fill()
    }

    public func resume(_ id: String) async throws {
        try await database.updateDownload(id) {
            if $0.error == Self.reason(for: TransferError.fileChanged) {
                $0.totalBytes = nil
                $0.doneChunks = nil
                $0.receivedBytes = 0
            }
            $0.state = .queued
            $0.error = nil
        }
        failedInBatch.remove(id)
        await fill()
    }

    public func cancel(_ id: String) async throws {
        let download = try await database.download(id)
        try await database.removeDownload(id)
        links[id] = nil
        await background?.cancel(downloadId: id)
        await end(id)
        if let download { try? FileManager.default.removeItem(at: partURL(download)) }
        await fill()
    }

    /// Removes a finished file from the disk and the library.
    public func delete(_ file: MediaFile) async throws {
        try await database.removeFile(file.id)
        try? FileManager.default.removeItem(at: content.appendingPathComponent(file.path))
    }

    /// Downloads that stopped because of the connection go on by themselves when it returns.
    public func connectionChanged(isOnline: Bool) async {
        self.isOnline = isOnline
        if isOnline { await fill() }
    }

    /// A running download of a movie or episode, so it can be played before it is finished. With `id` only that one.
    public func running(for ref: MediaRef, id: String? = nil) async throws -> (download: Download, transfer: Transfer)? {
        for download in try await database.downloads().map(\.download) where download.key == ref.key && (id == nil || download.id == id) {
            if let transfer = jobs[download.id]?.transfer { return (download, transfer) }
        }
        return nil
    }

    /// Speed and progress of running downloads, about twice a second.
    public func activityUpdates() -> AsyncStream<[String: DownloadActivity]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            listeners[id] = continuation
            continuation.yield(activity)
            continuation.onTermination = { _ in Task { await self.removeListener(id) } }
        }
    }

    private func removeListener(_ id: UUID) { listeners[id] = nil }

    private func report(_ id: String, _ value: DownloadActivity?) {
        activity[id] = value
        listeners.values.forEach { $0.yield(activity) }
    }

    /// Starts counting anew, for one stretch of work that is shown to the person as a whole.
    public func beginBatch() {
        finishedInBatch = []
        failedInBatch = []
    }

    public func progress() async throws -> QueueProgress {
        let waiting = try await database.downloads()
            .filter { $0.download.state == .running || $0.download.state == .queued }
            .sorted { ($0.download.state == .running ? 0 : 1, $0.download.queuedAt) < ($1.download.state == .running ? 0 : 1, $1.download.queuedAt) }
        // One that was just finished can still be in the list for a moment.
        let finished = finishedInBatch.subtracting(waiting.map(\.id)).count, failed = failedInBatch.subtracting(waiting.map(\.id)).count
        let parts = waiting.map { activity[$0.id]?.fraction ?? $0.download.fraction }
        let count = finished + failed + waiting.count
        return QueueProgress(
            finished: finished, failed: failed, waiting: waiting,
            fraction: count == 0 ? 1 : (Double(finished + failed) + parts.reduce(0, +)) / Double(count),
            bytesPerSecond: waiting.reduce(0) { $0 + (activity[$1.id]?.bytesPerSecond ?? 0) },
            secondsLeft: waiting.count == 1 ? activity[waiting[0].id]?.secondsLeft : nil
        )
    }

    // Working together with iOS

    /// Gives the rest of the running downloads and the next few waiting ones to iOS. Should happen while the app
    /// is still in front, because iOS puts off work that is started from the background.
    public func willLeaveForeground() async {
        guard background != nil else { return }
        isAway = true
        for id in Array(jobs.keys) { await handOver(id) }
        await handOverWaiting()
    }

    private func handOver(_ id: String) async {
        guard let background, let transfer = jobs[id]?.transfer, let download = try? await database.download(id),
              let (url, ranges) = await transfer.lend(parts: 64) else { return }
        // The app may have been opened again in the meantime.
        guard isAway else { return ranges.forEach { transfer.settle($0, isOnDisk: false) } }
        await save(transfer, id)
        background.start(ranges.map { part(of: download, size: transfer.size, $0) }, url: url)
    }

    private func handOverWaiting() async {
        guard let background, let items = try? await database.downloads() else { return }
        let running = await background.running()
        var space = Self.freeSpace(content) ?? .max
        for download in items.map(\.download).filter({ $0.state == .queued }).sorted(by: { $0.queuedAt < $1.queuedAt }) {
            guard isAway else { return }
            guard jobs[download.id] == nil, !storing.contains(download.id), let ready = prepared[download.id], ready.isFresh,
                  let remote = ready.remote, remote.supportsRanges, download.totalBytes ?? remote.size == remote.size else { continue }
            let file = partURL(download)
            var pieces = PieceMap(size: remote.size, bitmap: FileManager.default.fileExists(atPath: file.path) ? download.doneChunks : nil)
            let done = (bitmap: pieces.bitmap, bytes: pieces.doneBytes)
            for part in running where part.downloadId == download.id { pieces.reserve(part.range) }
            let missing = remote.size - done.bytes
            guard space > missing + Self.spareSpace else { return }
            space -= missing

            var ranges: [Range<Int64>] = []
            let length = max(32 << 20, missing / 16 + PieceMap.pieceSize)
            while let range = pieces.claim(in: 0..<remote.size, maxLength: { _ in length }) { ranges.append(range) }
            guard !ranges.isEmpty, (try? SparseFile(url: file, size: remote.size)) != nil else { continue }
            // Finished parts are only counted when the size is known.
            try? await database.updateDownload(download.id) {
                $0.totalBytes = remote.size
                $0.chunkSize = PieceMap.pieceSize
                $0.doneChunks = done.bitmap
                $0.receivedBytes = done.bytes
                $0.validator = remote.validator
            }
            background.start(ranges.map { part(of: download, size: remote.size, $0) }, url: remote.url)
        }
    }

    private func part(of download: Download, size: Int64, _ range: Range<Int64>) -> BackgroundPart {
        BackgroundPart(downloadId: download.id, path: download.path + ".part", fileSize: size, start: range.lowerBound, end: range.upperBound)
    }

    /// Looks up the files of the next few downloads while the app is open, because there is no time for it when it is left.
    private func prepareNext() {
        guard background != nil, preparing == nil else { return }
        preparing = Task {
            while let next = await nextUnprepared() {
                prepared[next.id] = Prepared(remote: try? await Transfer.find(link(withLink(next)), options: makeOptions()))
                // Not all at once, to be easy on the debrid service.
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            preparing = nil
        }
    }

    func isPrepared(_ id: String) -> Bool { prepared[id]?.remote != nil }

    private func nextUnprepared() async -> Download? {
        guard isOnline, !isAway, let items = try? await database.downloads() else { return nil }
        return items.map(\.download).filter { $0.state == .queued && jobs[$0.id] == nil }.sorted { $0.queuedAt < $1.queuedAt }
            .prefix(Self.lookahead).first { prepared[$0.id]?.isFresh != true }
    }

    public func didReturnToForeground() async {
        isAway = false
        await background?.cancelUnstarted()
        jobs.values.forEach { $0.transfer?.takeBack() }
        await fill()
    }

    /// Records what iOS finished, also when the app was closed and only woken up for this.
    public func partEnded(_ part: BackgroundPart, isOnDisk: Bool) async {
        if let transfer = jobs[part.downloadId]?.transfer {
            transfer.settle(part.range, isOnDisk: isOnDisk)
            if isOnDisk { await save(transfer, part.downloadId) }
        } else if isOnDisk {
            try? await database.updateDownload(part.downloadId) {
                guard $0.totalBytes == part.fileSize else { return }
                var pieces = PieceMap(size: part.fileSize, bitmap: $0.doneChunks)
                pieces.record(part.range)
                $0.doneChunks = pieces.bitmap
                $0.receivedBytes = pieces.doneBytes
            }
            await storeIfComplete(part.downloadId)
        }
    }

    /// Finishes a download that iOS has completed without the app.
    private func storeIfComplete(_ id: String) async {
        guard let download = try? await database.download(id), let size = download.totalBytes, jobs[id] == nil,
              PieceMap(size: size, bitmap: download.doneChunks).isComplete, storing.insert(id).inserted else { return }
        do {
            try await store(download, size: size)
        } catch {
            CoreLog.write("Download could not be stored: \(error)")
        }
        storing.remove(id)
    }

    private func store(_ download: Download, size: Int64) async throws {
        let final = content.appendingPathComponent(download.path)
        try? FileManager.default.removeItem(at: final)
        try FileManager.default.moveItem(at: partURL(download), to: final)
        links[download.id] = nil
        prepared[download.id] = nil
        finishedInBatch.insert(download.id)
        _ = try await database.finishDownload(download.id, size: size)
    }

    private func withLink(_ download: Download) -> Download {
        var download = download
        download.url = download.url ?? links[download.id]
        return download
    }

    /// Deletes half-finished files that no download belongs to any more.
    public func removeLeftovers() async throws {
        let kept = Set(try await database.downloads().map { partURL($0.download).standardizedFileURL.path })
        let walker = FileManager.default.enumerator(at: content, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            if url.pathExtension == "part", !kept.contains(url.standardizedFileURL.path) { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func partURL(_ download: Download) -> URL {
        content.appendingPathComponent(download.path + ".part")
    }

    private func fill() async {
        while isOnline, !isAway, jobs.count + starting.count < limit {
            guard let next = try? await database.nextQueuedDownload() else { break }
            // Other calls may have got here while the database was busy, so check again.
            guard !isAway, jobs.count + starting.count < limit, jobs[next.id] == nil, !storing.contains(next.id), starting.insert(next.id).inserted else { break }
            let isStarted = (try? await database.startDownload(next.id)) ?? false
            starting.remove(next.id)
            guard isStarted else { continue }
            jobs[next.id] = Job(task: Task { await self.run(next) })
        }
        prepareNext()
    }

    private func end(_ id: String) async {
        guard let job = jobs[id] else { return }
        job.task.cancel()
        job.transfer?.stop()
        await job.task.value
    }

    private func run(_ download: Download) async {
        let id = download.id
        var watcher: Task<Void, Never>?
        var opened: Transfer?
        do {
            var checkpoint: Transfer.Checkpoint?
            if let size = download.totalBytes, let pieces = download.doneChunks {
                checkpoint = .init(size: size, pieces: pieces, validator: download.validator)
            }
            let part = partURL(download)
            let transfer = try await Transfer.open(link(withLink(download)), to: part, checkpoint: checkpoint, options: makeOptions())
            opened = transfer
            jobs[id]?.transfer = transfer
            try Task.checkCancellation()
            if let done = try await database.download(id)?.doneChunks { transfer.adopt(done) }
            for part in await background?.running() ?? [] where part.downloadId == id { transfer.reserve(part.range) }
            guard hasSpace(for: transfer) else {
                transfer.stop()
                throw TransferError.noSpace
            }
            await save(transfer, id)
            watcher = Task { await self.watch(transfer, id) }
            // The app was left while this was still being opened.
            if isAway { await handOver(id) }
            try await transfer.waitUntilComplete()
            watcher?.cancel()
            await watcher?.value
            try await store(download, size: transfer.size)
        } catch {
            watcher?.cancel()
            await watcher?.value
            opened?.stop()
            // Pausing cancels this task, and the database ignores cancelled tasks.
            // A separate one makes sure the progress is still saved.
            await Task {
                if let opened { await self.save(opened, id) }
                await self.fail(id, error)
            }.value
        }
        jobs[id] = nil
        report(id, nil)
        await fill()
    }

    private func fail(_ id: String, _ error: Error) async {
        // Paused or cancelled on purpose. The record already says so.
        if error is CancellationError || error as? TransferError == .stopped { return }
        CoreLog.write("Download failed: \(error)")
        if case .network = error as? TransferError {
            try? await database.updateDownload(id) { $0.state = .queued; $0.error = "network" }
            // Waits instead of retrying in a tight loop. `connectionChanged` or the timer goes on.
            isOnline = false
            Task {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                await self.connectionChanged(isOnline: true)
            }
            return
        }
        let reason = Self.reason(for: error)
        failedInBatch.insert(id)
        try? await database.updateDownload(id) { $0.state = .failed; $0.error = reason }
    }

    /// Short codes, turned into text by the screens.
    static func reason(for error: Error) -> String {
        switch error {
        case TransferError.noSpace: return "noSpace"
        case TransferError.fileChanged: return "fileChanged"
        case TransferError.refused(let name): return name.contains("access") ? "badKey" : "refused"
        case StreamError.nothingFound: return "notFound"
        case StreamError.noAccount: return "noAccount"
        default: return "failed"
        }
    }

    private func watch(_ transfer: Transfer, _ id: String) async {
        var samples: [(time: Date, bytes: Int64)] = [(Date(), transfer.status.receivedBytes)]
        var ticks = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { break }
            let status = transfer.status
            samples.append((Date(), status.receivedBytes))
            if samples.count > 10 { samples.removeFirst() }
            let seconds = samples.last!.time.timeIntervalSince(samples[0].time)
            let speed = seconds > 0 ? Double(samples.last!.bytes - samples[0].bytes) / seconds : 0
            report(id, DownloadActivity(receivedBytes: status.receivedBytes, totalBytes: status.size, bytesPerSecond: max(0, speed), connections: status.activeConnections))
            ticks += 1
            if ticks % 4 == 0 { await save(transfer, id) }
        }
    }

    private func save(_ transfer: Transfer, _ id: String) async {
        let checkpoint = transfer.checkpoint
        let received = transfer.status.receivedBytes
        try? await database.updateDownload(id) {
            $0.totalBytes = checkpoint.size
            $0.chunkSize = PieceMap.pieceSize
            $0.doneChunks = checkpoint.pieces
            $0.receivedBytes = received
            $0.validator = checkpoint.validator
        }
    }

    /// iOS gets into trouble on a completely full disk.
    private static let spareSpace: Int64 = 200_000_000

    private func hasSpace(for transfer: Transfer) -> Bool {
        let needed = transfer.size - transfer.status.receivedBytes
        return Self.freeSpace(transfer.fileURL.deletingLastPathComponent()).map { $0 > needed + Self.spareSpace } ?? true
    }

    private static func freeSpace(_ folder: URL) -> Int64? {
        #if canImport(Darwin)
        return try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        #else
        return (try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize].flatMap { ($0 as? NSNumber)?.int64Value }
        #endif
    }
}
