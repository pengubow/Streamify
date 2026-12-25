import Foundation

/// Returns a link to the file. Called again when the last one has expired.
public typealias LinkSource = @Sendable () async throws -> URL

/// Fetches one remote file over several connections at once, into a file on disk.
///
/// The same engine is used for downloading and for streaming. Readers always come first:
/// what they are about to need is fetched before anything else. A download also fetches
/// the rest, while a stream stops at a set distance ahead and erases what was watched.
public final class Transfer: @unchecked Sendable {
    public struct Options: Sendable {
        /// Fetch everything and keep it, instead of only what is about to be played.
        public var keepsWholeFile = false
        public var connections = 8
        public var readAhead: Int64 = 256 << 20
        public var keepBehind: Int64 = 64 << 20
        public var cacheLimit: Int64 = 512 << 20
        public var timeout: TimeInterval = 12
        /// Gives up when nothing has arrived for this many seconds despite trying again.
        public var patience: TimeInterval = 40

        public init(keepsWholeFile: Bool = false) { self.keepsWholeFile = keepsWholeFile }
    }

    public struct Status: Equatable, Sendable {
        public var receivedBytes: Int64
        public var size: Int64
        public var activeConnections: Int
        public var isComplete: Bool
        public var error: TransferError?
    }

    /// What has to be saved to continue after the app was closed.
    public struct Checkpoint: Equatable, Sendable {
        public var size: Int64
        public var pieces: Data
        public var validator: String?

        public init(size: Int64, pieces: Data, validator: String?) {
            self.size = size
            self.pieces = pieces
            self.validator = validator
        }
    }

    private struct Reader {
        var position: Int64
        /// Fetching goes up to here. It moves in big steps, so a full buffer isn't topped up in crumbs.
        var limit: Int64 = 0
        var isCancelled = false
        /// Higher means it moved more recently, so it is served first.
        var order: Int
    }

    private struct Run {
        var next: Int64
        var end: Int64
        let connection: Connection
        /// Kept so a failed or cancelled run can be given back whole.
        let start: Int64
        let began = Date()
    }

    private enum Step {
        case fetch(Range<Int64>, URL)
        /// Carries the wake-up count, so a wake-up just before falling asleep isn't missed.
        case wait(Int)
        case stop
    }

    public let size: Int64
    public let fileURL: URL
    private let source: LinkSource
    private let options: Options
    private let file: SparseFile

    // Everything below is guarded by `state`, which readers also sleep on.
    private let state = NSCondition()
    private var remote: RemoteFile
    private var pieces: PieceMap
    private var readers: [Int: Reader] = [:]
    private var readerCounter = 0
    private var runs: [Int: Run] = [:]
    private var idle: [Int: CheckedContinuation<Void, Never>] = [:]
    private var workers: [Task<Void, Never>] = []
    private var finishing: [CheckedContinuation<Void, Error>] = []
    private var connectionLimit: Int
    private var smoothRuns = 0
    /// Bytes per second of one connection, averaged over the last few requests.
    private var speed = 0.0
    private var lastSlowdown = Date.distantPast
    private var troubleSince: Date?
    private var wakeups = 0
    private var error: TransferError?
    private var linkRefresh: Task<Void, Error>?
    private var isLent = false

    public static func open(_ source: @escaping LinkSource, to fileURL: URL, checkpoint: Checkpoint? = nil, options: Options) async throws -> Transfer {
        let remote = try await find(source, options: options)
        if let checkpoint, checkpoint.size != remote.size { throw TransferError.fileChanged }
        return try Transfer(source: source, remote: remote, fileURL: fileURL, checkpoint: checkpoint, options: options)
    }

    /// Follows a link to the file behind it.
    static func find(_ source: LinkSource, options: Options) async throws -> RemoteFile {
        let connection = Connection(timeout: options.timeout)
        defer { connection.close() }
        return try await connection.probe(try await source())
    }

    private init(source: @escaping LinkSource, remote: RemoteFile, fileURL: URL, checkpoint: Checkpoint?, options: Options) throws {
        self.source = source
        self.remote = remote
        self.options = options
        self.fileURL = fileURL
        size = remote.size
        // A checkpoint is worthless without the file it describes.
        let hasFile = FileManager.default.fileExists(atPath: fileURL.path)
        pieces = PieceMap(size: remote.size, bitmap: hasFile ? checkpoint?.pieces : nil)
        file = try SparseFile(url: fileURL, size: remote.size)
        connectionLimit = remote.supportsRanges ? max(1, options.connections) : 1
        for index in 0..<connectionLimit {
            workers.append(Task(priority: .userInitiated) { await self.work(index) })
        }
    }

    // Status

    public var status: Status {
        state.withLock {
            Status(receivedBytes: pieces.receivedBytes, size: size, activeConnections: runs.count, isComplete: pieces.isComplete, error: error)
        }
    }

    public var checkpoint: Checkpoint {
        state.withLock { Checkpoint(size: size, pieces: pieces.bitmap, validator: remote.validator) }
    }

    /// Returns once the whole file is on disk.
    public func waitUntilComplete() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let result: Result<Void, Error>? = state.withLock {
                    if pieces.isComplete { return .success(()) }
                    if let error { return .failure(error) }
                    finishing.append(continuation)
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
            file.flush()
        } onCancel: {
            stop()
        }
    }

    /// Ends all work and wakes every reader. What is on disk stays there.
    public func stop() { end(with: .stopped) }

    private func end(with reason: TransferError?) {
        let (waiting, idle, connections, workers) = state.withLock {
            if error == nil { error = reason }
            defer {
                finishing = []
                self.idle = [:]
                state.broadcast()
            }
            return (finishing, self.idle, runs.values.map(\.connection), self.workers)
        }
        workers.forEach { $0.cancel() }
        connections.forEach { $0.cancelCurrent() }
        idle.values.forEach { $0.resume() }
        for continuation in waiting {
            if let reason { continuation.resume(throwing: reason) } else { continuation.resume() }
        }
    }

    // Reading

    func addReader() -> Int {
        state.withLock {
            readerCounter += 1
            readers[readerCounter] = Reader(position: 0, order: readerCounter)
            return readerCounter
        }
    }

    func removeReader(_ id: Int) {
        state.withLock {
            readers[id] = nil
            state.broadcast()
        }
    }

    func cancelReader(_ id: Int) {
        state.withLock {
            readers[id]?.isCancelled = true
            state.broadcast()
        }
    }

    /// Blocks until something can be read at `offset`. Returns 0 at the end of the file and -1 on failure.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64, reader id: Int) -> Int {
        guard offset < size else { return 0 }
        guard buffer.count > 0 else { return 0 }
        move(id, to: offset)
        state.lock()
        var count: Int64 = 0
        while true {
            guard let reader = readers[id], !reader.isCancelled else {
                state.unlock()
                return -1
            }
            count = pieces.available(from: offset, limit: Int64(buffer.count))
            if count > 0 { break }
            if error != nil {
                state.unlock()
                return -1
            }
            state.wait()
        }
        state.unlock()
        let read = file.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(count)]), at: offset)
        return read > 0 ? read : -1
    }

    /// Tells the transfer where a reader is now, so the right part is fetched next.
    func move(_ id: Int, to offset: Int64) {
        let (stale, idle) = state.withLock { () -> ([Connection], [CheckedContinuation<Void, Never>]) in
            guard var reader = readers[id] else { return ([], []) }
            let jumped = offset < reader.position || offset > reader.position + PieceMap.pieceSize
            reader.position = offset
            let needsMore = jumped || reader.limit - offset < options.readAhead * 3 / 4
            if needsMore { reader.limit = min(size, offset + options.readAhead) }
            if jumped {
                readerCounter += 1
                reader.order = readerCounter
            }
            readers[id] = reader
            guard needsMore else { return ([], []) }
            var stale: [Connection] = []
            // After a jump to a part that isn't here yet, connections busy elsewhere move over.
            if jumped, remote.supportsRanges, pieces.available(from: offset, limit: 1) == 0 {
                let windows = wantedWindows
                stale = runs.values.filter { run in !windows.contains { $0.overlaps(run.next..<max(run.end, run.next + 1)) } }.map(\.connection)
            }
            return (stale, takeIdle())
        }
        stale.forEach { $0.cancelCurrent() }
        idle.forEach { $0.resume() }
    }

    /// Parts that readers are about to need, most recent reader first.
    private var wantedWindows: [Range<Int64>] {
        readers.values.sorted { $0.order > $1.order }.map { $0.position..<max($0.position, $0.limit) }
    }

    // Fetching

    private func work(_ index: Int) async {
        let connection = Connection(timeout: options.timeout)
        defer { connection.close() }
        var attempts = 0
        while !Task.isCancelled {
            switch nextStep(index, connection) {
            case .stop:
                return
            case .wait(let wakeup):
                await sleepUntilNeeded(index, after: wakeup)
            case .fetch(let range, let url):
                do {
                    try await fetch(range, from: url, index: index, connection: connection)
                    finishRun(index, failed: false)
                    attempts = 0
                } catch {
                    finishRun(index, failed: true)
                    let problem = error as? TransferError ?? .network(error.localizedDescription)
                    if await !recover(from: problem, url: url, attempt: attempts) { return }
                    if problem != .stopped { attempts += 1 }
                }
            }
        }
    }

    private func nextStep(_ index: Int, _ connection: Connection) -> Step {
        state.withLock {
            if error != nil || (options.keepsWholeFile && pieces.isComplete) { return .stop }
            guard !isLent, index < connectionLimit, let range = nextRange() else { return .wait(wakeups) }
            runs[index] = Run(next: range.lowerBound, end: range.upperBound, connection: connection, start: range.lowerBound)
            return .fetch(range, remote.url)
        }
    }

    private func nextRange() -> Range<Int64>? {
        guard remote.supportsRanges else {
            // Without ranges the file can only be fetched from its start, in one go.
            return pieces.isComplete ? nil : pieces.claim(in: 0..<size, maxLength: { _ in self.size }).map { 0..<$0.upperBound }
        }
        if !options.keepsWholeFile { makeRoom() }
        for window in wantedWindows {
            // Requests get longer with distance. If one near the reader took long,
            // playback would wait for a single connection to get through it.
            let halfSecond = Int64(speed / 2)
            let range = pieces.claim(in: window) { start in
                min(max((start - window.lowerBound) / Int64(options.connections), halfSecond), 8 << 20)
            }
            if let range { return range }
        }
        if options.keepsWholeFile, let range = pieces.claim(in: 0..<size, maxLength: { _ in 16 << 20 }) { return range }
        return splitLargestRun()
    }

    /// Near the end, a free connection takes over half of what the slowest one still has to do.
    private func splitLargestRun() -> Range<Int64>? {
        guard let (index, run) = runs.max(by: { $0.value.end - $0.value.next < $1.value.end - $1.value.next }),
              let middle = pieces.splitPoint(of: run.next..<run.end), middle < run.end else { return nil }
        runs[index]?.end = middle
        return middle..<run.end
    }

    private func makeRoom() {
        var keep = readers.values.map { max(0, $0.position - options.keepBehind)..<min(size, $0.position + options.readAhead) }
        // Players keep coming back to the start and the end, where the index of the video is.
        keep.append(0..<min(size, 2 << 20))
        keep.append(max(0, size - (8 << 20))..<size)
        for range in pieces.evict(downTo: options.cacheLimit, keeping: keep) { file.erase(range) }
    }

    private func fetch(_ range: Range<Int64>, from url: URL, index: Int, connection: Connection) async throws {
        nonisolated(unsafe) var offset = range.lowerBound
        let hasRanges = state.withLock { remote.supportsRanges }
        try await connection.fetch(url, range: range) { response in
            if hasRanges {
                guard response.statusCode == 206,
                      let answer = response.value(forHTTPHeaderField: "Content-Range"),
                      answer.contains("\(range.lowerBound)-") else { throw TransferError.http(416, retryAfter: nil) }
            }
        } onData: { data in
            try self.file.write(data, at: offset)
            let end = offset + Int64(data.count)
            defer { offset = end }
            return self.received(offset..<end, index: index)
        }
        let isShort = state.withLock { () -> Bool in
            guard let run = runs[index] else { return false }
            return run.next < run.end
        }
        if isShort { throw TransferError.network("the connection closed early") }
    }

    /// Returns false when this run has reached its end, which may have been moved closer meanwhile.
    private func received(_ range: Range<Int64>, index: Int) -> Bool {
        let (goesOn, isComplete) = state.withLock { () -> (Bool, Bool) in
            guard var run = runs[index] else { return (false, false) }
            troubleSince = nil
            pieces.record(range.lowerBound..<min(range.upperBound, run.end))
            run.next = min(range.upperBound, run.end)
            runs[index] = run
            state.broadcast()
            return (run.next < run.end, pieces.isComplete)
        }
        if isComplete { completed() }
        return goesOn
    }

    private func completed() {
        guard options.keepsWholeFile else { return }
        let (waiting, idle) = state.withLock {
            defer { finishing = [] }
            return (finishing, takeIdle())
        }
        idle.forEach { $0.resume() }
        waiting.forEach { $0.resume() }
    }

    private func finishRun(_ index: Int, failed: Bool) {
        let idle = state.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard let run = runs.removeValue(forKey: index) else { return [] }
            pieces.release(run.start..<run.end)
            if !failed {
                let measured = Double(run.next - run.start) / max(Date().timeIntervalSince(run.began), 0.001)
                speed = speed == 0 ? measured : speed * 0.7 + measured * 0.3
                smoothRuns += 1
                // After a slow-down, try one more connection every now and then.
                if smoothRuns >= 24, remote.supportsRanges, connectionLimit < options.connections {
                    smoothRuns = 0
                    connectionLimit += 1
                    return takeIdle()
                }
            }
            return failed ? takeIdle() : []
        }
        idle.forEach { $0.resume() }
    }

    // Lending parts to iOS, which fetches them while the app is not running

    /// Stops fetching and returns everything that is still missing, cut into at most `count` parts.
    func lend(parts count: Int) async -> (url: URL, ranges: [Range<Int64>])? {
        let connections = state.withLock { () -> [Connection]? in
            // Someone watching the file needs it to keep coming.
            guard error == nil, readers.isEmpty, remote.supportsRanges, !pieces.isComplete else { return nil }
            isLent = true
            return runs.values.map(\.connection)
        }
        guard let connections else { return nil }
        connections.forEach { $0.cancelCurrent() }
        // The cancelled connections give their parts back in a moment.
        for _ in 0..<100 where state.withLock({ !runs.isEmpty }) { try? await Task.sleep(nanoseconds: 10_000_000) }
        return state.withLock {
            let length = max(16 << 20, (size - pieces.doneBytes) / Int64(count) + PieceMap.pieceSize)
            var ranges: [Range<Int64>] = []
            while let range = pieces.claim(in: 0..<size, maxLength: { _ in length }) { ranges.append(range) }
            return (remote.url, ranges)
        }
    }

    /// Goes on fetching. Parts that are still lent out stay reserved until they are settled.
    func takeBack() {
        let idle = state.withLock { () -> [CheckedContinuation<Void, Never>] in
            isLent = false
            return takeIdle()
        }
        idle.forEach { $0.resume() }
    }

    func reserve(_ range: Range<Int64>) { state.withLock { pieces.reserve(range) } }

    /// Settles a lent part: either it is on disk now, or it goes back to be fetched here.
    func settle(_ range: Range<Int64>, isOnDisk: Bool) {
        change { if isOnDisk { $0.record(range) } else { $0.release(range) } }
    }

    /// Takes over what iOS has finished since the checkpoint was read.
    func adopt(_ bitmap: Data) { change { $0.merge(bitmap) } }

    private func change(_ action: (inout PieceMap) -> Void) {
        let (isComplete, idle) = state.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
            action(&pieces)
            state.broadcast()
            return (pieces.isComplete, takeIdle())
        }
        idle.forEach { $0.resume() }
        if isComplete { completed() }
    }

    // Problems

    /// Returns false when the transfer has to end.
    private func recover(from problem: TransferError, url: URL, attempt: Int) async -> Bool {
        switch problem {
        case .stopped:
            // Cancelled on purpose: either everything ends or this connection is needed elsewhere.
            return state.withLock { error == nil } && !Task.isCancelled
        case .noSpace, .disk, .refused, .fileChanged, .unknownSize:
            end(with: problem)
            return false
        case .http, .network:
            break
        }
        let now = Date()
        let isHopeless = state.withLock { () -> Bool in
            smoothRuns = 0
            // Connections often fail together, and that should count as one slow-down.
            if now.timeIntervalSince(lastSlowdown) > 1, !problem.meansLinkExpired {
                lastSlowdown = now
                connectionLimit = max(1, problem.meansTooManyConnections ? connectionLimit / 2 : connectionLimit - 1)
            }
            if troubleSince == nil { troubleSince = now }
            return now.timeIntervalSince(troubleSince!) > options.patience
        }
        if isHopeless {
            end(with: problem)
            return false
        }
        if problem.meansLinkExpired {
            do {
                try await refreshLink(replacing: url)
                return true
            } catch let error as TransferError where error == .fileChanged {
                end(with: error)
                return false
            } catch {
                CoreLog.write("Transfer: could not get a new link: \(type(of: error))")
            }
        }
        var delay = min(pow(2, Double(attempt)) * 0.25, 10)
        if case .http(_, let retryAfter?) = problem { delay = min(max(delay, retryAfter), 60) }
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        return !Task.isCancelled
    }

    private func refreshLink(replacing old: URL) async throws {
        let task = state.withLock { () -> Task<Void, Error>? in
            // Another connection already got a new one.
            if remote.url != old { return nil }
            if let linkRefresh { return linkRefresh }
            let task = Task {
                let connection = Connection(timeout: self.options.timeout)
                defer {
                    connection.close()
                    self.state.withLock { self.linkRefresh = nil }
                }
                let fresh = try await connection.probe(try await self.source())
                guard fresh.size == self.size else { throw TransferError.fileChanged }
                self.state.withLock { self.remote = fresh }
            }
            linkRefresh = task
            return task
        }
        try await task?.value
    }

    // Idle connections

    private func takeIdle() -> [CheckedContinuation<Void, Never>] {
        wakeups += 1
        defer { idle = [:] }
        return Array(idle.values)
    }

    private func sleepUntilNeeded(_ index: Int, after wakeup: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let sleeps = state.withLock { () -> Bool in
                if error != nil || Task.isCancelled || wakeups != wakeup { return false }
                idle[index] = continuation
                return true
            }
            if !sleeps { continuation.resume() }
        }
    }
}
