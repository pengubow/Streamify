import Foundation

public struct DownloadActivity: Equatable, Sendable {
    public var receivedBytes: Int64
    public var totalBytes: Int64
    public var bytesPerSecond: Double
    public var connections: Int

    public var secondsLeft: Double? {
        guard bytesPerSecond > 1000 else { return nil }
        return Double(totalBytes - receivedBytes) / bytesPerSecond
    }
}

/// Runs downloads one after another and keeps their records in the database.
public actor DownloadQueue {
    private struct Job {
        var task: Task<Void, Never>
        var transfer: Transfer?
    }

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

    /// Call once at launch.
    public func start() async throws {
        try await database.requeueInterruptedDownloads()
        await fill()
    }

    /// Adds a stream to the queue. Returns the existing one when it is already there.
    @discardableResult
    public func add(_ stream: StreamOption, for ref: MediaRef) async throws -> Download? {
        guard let title = try await database.title(ref.titleId) else { return nil }
        let id = UUID().uuidString
        let download = Download(
            id: id, ref: ref, url: stream.identity.infoHash == nil ? stream.url : nil, stream: stream.identity, resolution: stream.resolution, isHDR: stream.isHDR,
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

    /// The running transfer of a movie or episode, so it can be played before it is finished.
    public func transfer(for ref: MediaRef) async throws -> Transfer? {
        for (id, job) in jobs {
            if let transfer = job.transfer, try await database.download(id)?.key == ref.key { return transfer }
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

    /// Gives the rest of every running download to iOS. Has to happen while the app is still in front,
    /// because iOS puts off work that is started from the background.
    public func willLeaveForeground() async {
        guard let background else { return }
        for (id, job) in jobs {
            guard let transfer = job.transfer, let download = try? await database.download(id),
                  let (url, ranges) = await transfer.lend(parts: 64) else { continue }
            await save(transfer, id)
            background.start(ranges.map {
                BackgroundPart(downloadId: id, path: download.path + ".part", fileSize: transfer.size, start: $0.lowerBound, end: $0.upperBound)
            }, url: url)
        }
    }

    public func didReturnToForeground() async {
        guard let background else { return }
        await background.cancelUnstarted()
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
        }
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
        while isOnline, jobs.count + starting.count < limit {
            guard let next = try? await database.nextQueuedDownload() else { return }
            // Other calls may have got here while the database was busy, so check again.
            guard jobs.count + starting.count < limit, jobs[next.id] == nil, starting.insert(next.id).inserted else { return }
            let isStarted = (try? await database.startDownload(next.id)) ?? false
            starting.remove(next.id)
            guard isStarted else { continue }
            jobs[next.id] = Job(task: Task { await self.run(next) })
        }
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
            var source = download
            source.url = download.url ?? links[id]
            let transfer = try await Transfer.open(link(source), to: part, checkpoint: checkpoint, options: makeOptions())
            opened = transfer
            jobs[id]?.transfer = transfer
            try Task.checkCancellation()
            for part in await background?.running() ?? [] where part.downloadId == id { transfer.reserve(part.range) }
            guard hasSpace(for: transfer) else {
                transfer.stop()
                throw TransferError.noSpace
            }
            await save(transfer, id)
            watcher = Task { await self.watch(transfer, id) }
            try await transfer.waitUntilComplete()
            watcher?.cancel()
            await watcher?.value
            let final = content.appendingPathComponent(download.path)
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: part, to: final)
            links[id] = nil
            _ = try await database.finishDownload(id, size: transfer.size)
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

    private func hasSpace(for transfer: Transfer) -> Bool {
        let needed = transfer.size - transfer.status.receivedBytes
        let folder = transfer.fileURL.deletingLastPathComponent()
        #if canImport(Darwin)
        let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        #else
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize].flatMap { ($0 as? NSNumber)?.int64Value }
        #endif
        // Leaves some room, because iOS gets into trouble on a completely full disk.
        return free.map { $0 > needed + 200_000_000 } ?? true
    }
}
