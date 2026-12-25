import Foundation

/// One stretch of a download that iOS fetches by itself while the app is not running.
public struct BackgroundPart: Codable, Hashable, Sendable {
    public let downloadId: String
    /// The unfinished file, relative to the Content folder.
    public let path: String
    public let fileSize: Int64
    public let start: Int64
    public let end: Int64

    var range: Range<Int64> { start..<end }
}

public protocol BackgroundWorker: Sendable {
    func start(_ parts: [BackgroundPart], url: URL)
    /// Parts that iOS is still working on, also from before the app was last closed.
    func running() async -> [BackgroundPart]
    /// Drops parts that have not received anything yet. The rest is left to finish.
    func cancelUnstarted() async
    func cancel(downloadId: String) async
}

#if os(iOS)
/// Hands parts to an iOS background session.
public final class BackgroundFetcher: NSObject, BackgroundWorker, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let identifier = "com.pengubow.streamify.downloads"

    private let content: URL
    private let lock = NSLock()
    private var session: URLSession!
    private var systemHandler: (() -> Void)?
    private var reported = 0
    /// Finished parts that are still being written down.
    private let saving = DispatchGroup()
    private var onFinish: @Sendable (BackgroundPart, Bool) async -> Void = { _, _ in }

    public init(content: URL) {
        self.content = content
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// Called with each part and whether it is now on disk.
    public func whenPartEnds(_ action: @escaping @Sendable (BackgroundPart, Bool) async -> Void) {
        lock.withLock { onFinish = action }
    }

    /// Pass on what the app delegate gets in `handleEventsForBackgroundURLSession`.
    public func setSystemHandler(_ handler: @escaping () -> Void) {
        lock.withLock { systemHandler = handler }
    }

    public func start(_ parts: [BackgroundPart], url: URL) {
        lock.withLock { reported = 0 }
        CoreLog.write("iOS gets \(parts.count) parts")
        for part in parts {
            var request = URLRequest(url: url)
            request.setValue("bytes=\(part.start)-\(part.end - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.downloadTask(with: request)
            task.taskDescription = (try? JSONEncoder().encode(part)).map { String(decoding: $0, as: UTF8.self) }
            task.resume()
        }
    }

    public func running() async -> [BackgroundPart] {
        await session.allTasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(part)
    }

    public func cancelUnstarted() async {
        for task in await session.allTasks where task.countOfBytesReceived == 0 { task.cancel() }
    }

    public func cancel(downloadId: String) async {
        for task in await session.allTasks where part(task)?.downloadId == downloadId { task.cancel() }
    }

    private func part(_ task: URLSessionTask) -> BackgroundPart? {
        task.taskDescription.flatMap { try? JSONDecoder().decode(BackgroundPart.self, from: Data($0.utf8)) }
    }

    private func finished(_ part: BackgroundPart, isOnDisk: Bool) {
        let action = lock.withLock { onFinish }
        saving.enter()
        Task {
            await action(part, isOnDisk)
            saving.leave()
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let part = part(downloadTask) else { return }
        // iOS deletes the file as soon as this returns, so it is copied over right here.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        var isCopied = false
        do {
            guard status == 206 else { throw TransferError.http(status, retryAfter: nil) }
            try copy(location, into: part)
            isCopied = true
        } catch {
            report("could not be used: \(error)")
        }
        finished(part, isOnDisk: isCopied)
    }

    private func copy(_ location: URL, into part: BackgroundPart) throws {
        let source = try FileHandle(forReadingFrom: location)
        defer { try? source.close() }
        guard try source.seekToEnd() == UInt64(part.end - part.start) else { throw TransferError.network("wrong length") }
        try source.seek(toOffset: 0)
        let file = try SparseFile(url: content.appendingPathComponent(part.path), size: part.fileSize)
        var offset = part.start
        while let data = try source.read(upToCount: 4 << 20), !data.isEmpty {
            try file.write(data, at: offset)
            offset += Int64(data.count)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error as NSError?, let part = part(task) else { return }
        if error.code != NSURLErrorCancelled { report("failed: \(error.domain) \(error.code)") }
        finished(part, isOnDisk: false)
    }

    /// There can be hundreds of parts, and the first few tell enough.
    private func report(_ problem: String) {
        let isWorthIt = lock.withLock { () -> Bool in
            reported += 1
            return reported <= 5
        }
        if isWorthIt { CoreLog.write("iOS download part \(problem)") }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Once this is answered, iOS may put the app back to sleep. So everything has to be saved first.
        saving.notify(queue: .main) { [self] in
            let handler = lock.withLock { () -> (() -> Void)? in
                defer { systemHandler = nil }
                return systemHandler
            }
            handler?()
        }
    }
}
#endif
