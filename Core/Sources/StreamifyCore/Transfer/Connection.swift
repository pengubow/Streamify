import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum TransferError: Error, Equatable, Sendable {
    /// The debrid service answered with an error video instead of the file.
    case refused(String)
    /// A new link points at a different file than the one already partly on disk.
    case fileChanged
    case unknownSize
    case noSpace
    case disk(Int32)
    case http(Int, retryAfter: Double?)
    case network(String)
    case stopped

    var meansLinkExpired: Bool {
        if case .http(let status, _) = self { return [401, 403, 404, 410].contains(status) }
        return false
    }

    var meansTooManyConnections: Bool {
        if case .http(let status, _) = self { return [429, 503, 509].contains(status) }
        return false
    }
}

/// The file behind a link, after following redirects.
struct RemoteFile: Sendable {
    let url: URL
    let size: Int64
    let validator: String?
    let supportsRanges: Bool
}

/// One connection to a server. Each has its own session, because HTTP/2 would otherwise
/// squeeze all requests into a single connection and nothing would get faster.
final class Connection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Job {
        let onResponse: (HTTPURLResponse) throws -> Void
        let onData: (Data) throws -> Bool
        let continuation: CheckedContinuation<Void, Error>
        var outcome: Result<Void, Error>?
    }

    private let lock = NSLock()
    private var job: Job?
    private var task: URLSessionDataTask?
    private var session: URLSession!

    init(timeout: TimeInterval) {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = timeout
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func close() { session.invalidateAndCancel() }

    /// Fetches one range. `onData` returns false to stop early, which counts as success.
    func fetch(
        _ url: URL, range: Range<Int64>,
        onResponse: @escaping (HTTPURLResponse) throws -> Void, onData: @escaping (Data) throws -> Bool
    ) async throws {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        // Compressed answers would not line up with the byte positions asked for.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    job = Job(onResponse: onResponse, onData: onData, continuation: continuation)
                    self.task = task
                }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func cancelCurrent() { lock.withLock { task }?.cancel() }

    private func settle(_ outcome: Result<Void, Error>) {
        lock.withLock { if job?.outcome == nil { job?.outcome = outcome } }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw TransferError.network("no HTTP answer") }
            guard (200..<300).contains(http.statusCode) else {
                throw TransferError.http(http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
            }
            try lock.withLock { job }?.onResponse(http)
            completionHandler(.allow)
        } catch {
            settle(.failure(error))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let job = lock.withLock({ job }), job.outcome == nil else { return }
        do {
            if try !job.onData(data) {
                settle(.success(()))
                dataTask.cancel()
            }
        } catch {
            settle(.failure(error))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let job = lock.withLock { () -> Job? in
            defer { self.job = nil; self.task = nil }
            return self.job
        }
        guard let job else { return }
        if let outcome = job.outcome {
            job.continuation.resume(with: outcome)
        } else if let error {
            let isCancelled = (error as? URLError)?.code == .cancelled
            job.continuation.resume(throwing: isCancelled ? TransferError.stopped : TransferError.network(error.localizedDescription))
        } else {
            job.continuation.resume()
        }
    }
}

extension Connection {
    /// Follows a link to its end and finds out how big the file is, by asking for its first byte.
    func probe(_ url: URL) async throws -> RemoteFile {
        nonisolated(unsafe) var found: RemoteFile?
        try await fetch(url, range: 0..<1) { response in
            let final = response.url ?? url
            if let reason = StreamLink.refusal(final) { throw TransferError.refused(reason) }
            let total: Int64?
            if response.statusCode == 206 {
                total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
            } else {
                total = response.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
            }
            guard let total, total > 0 else { throw TransferError.unknownSize }
            found = RemoteFile(
                url: final, size: total,
                validator: response.value(forHTTPHeaderField: "ETag") ?? response.value(forHTTPHeaderField: "Last-Modified"),
                supportsRanges: response.statusCode == 206
            )
        } onData: { _ in found?.supportsRanges == true }
        guard let found else { throw TransferError.unknownSize }
        return found
    }
}
