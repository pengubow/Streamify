import Foundation
import Glibc

/// A small web server that behaves like a debrid host: ranges, a speed limit per connection,
/// redirects, links that expire, connection limits and dropped connections.
final class TestServer: @unchecked Sendable {
    struct Behaviour {
        var bytesPerSecond: Int?
        var supportsRanges = true
        var connectionLimit: Int?
        /// Closes a connection after this many bytes of a body.
        var dropAfter: Int?
        var status: Int?
        var retryAfter: Int?
    }

    let body: Data
    private let listener: Int32
    private(set) var port: UInt16 = 0
    private let lock = NSLock()
    private var behaviour = Behaviour()
    private var token = 1
    private var active = 0
    private var log: [(start: Int, status: Int)] = []
    private var peak = 0
    private var sent = 0

    init(size: Int, seed: UInt64 = 7) throws {
        var state = seed
        var bytes = [UInt8](repeating: 0, count: size)
        bytes.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for index in words.indices {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                words[index] = state ^ (state >> 29)
            }
        }
        body = Data(bytes)
        listener = try TestServer.listen(&port)
        start()
    }

    init(body: Data) throws {
        self.body = body
        listener = try TestServer.listen(&port)
        start()
    }

    private static func listen(_ port: inout UInt16) throws -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let file = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address -> Int32 in
                guard Glibc.bind(file, address, length) == 0, Glibc.listen(file, 64) == 0 else { return -1 }
                return getsockname(file, address, &length)
            }
        }
        guard result == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        return file
    }

    private func start() {
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    func stop() { shutdown(listener, Int32(SHUT_RDWR)); close(listener) }

    func change(_ update: (inout Behaviour) -> Void) { lock.withLock { update(&behaviour) } }
    var requests: [(start: Int, status: Int)] { lock.withLock { log } }
    var peakConnections: Int { lock.withLock { peak } }
    var sentBytes: Int { lock.withLock { sent } }

    /// Like a Torrentio link: it redirects to the current real address of the file.
    var link: URL { URL(string: "http://127.0.0.1:\(port)/resolve/video.mkv")! }
    var brokenLink: URL { URL(string: "http://127.0.0.1:\(port)/refused/video.mkv")! }
    /// Makes every address handed out so far answer 403.
    func expireLinks() { lock.withLock { token += 1 } }

    private func serve(_ client: Int32) {
        defer { close(client) }
        while let request = readRequest(client) {
            if !answer(request, on: client) { return }
        }
    }

    private func readRequest(_ client: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 16_384 {
            guard recv(client, &byte, 1, 0) == 1 else { return nil }
            bytes.append(byte)
            if bytes.suffix(4) == [13, 10, 13, 10] { return String(decoding: bytes, as: UTF8.self) }
        }
        return nil
    }

    private func send(_ text: String, to client: Int32) -> Bool {
        let bytes = Array(text.utf8)
        return Glibc.send(client, bytes, bytes.count, 0) == bytes.count
    }

    private func answer(_ request: String, on client: Int32) -> Bool {
        let path = request.split(separator: " ")[1]
        let (behaviour, token) = lock.withLock { (self.behaviour, self.token) }
        if path.hasPrefix("/resolve/") {
            return send("HTTP/1.1 302 Found\r\nLocation: /file/\(token)/video.mkv\r\nContent-Length: 0\r\n\r\n", to: client)
        }
        if path.hasPrefix("/refused/") {
            return send("HTTP/1.1 302 Found\r\nLocation: /videos/failed_access_v2.mp4\r\nContent-Length: 0\r\n\r\n", to: client)
        }
        if path.hasPrefix("/videos/") {
            return send("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/900\r\nContent-Length: 1\r\n\r\nx", to: client)
        }

        var range = 0..<body.count
        var isPartial = false
        if behaviour.supportsRanges, let line = request.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
            let ends = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            range = min(ends[0] ?? 0, body.count)..<min((ends[1] ?? body.count - 1) + 1, body.count)
            isPartial = true
        }
        let now = lock.withLock { () -> Int in
            active += 1
            peak = max(peak, active)
            return active
        }
        defer { lock.withLock { active -= 1 } }

        var status = behaviour.status ?? (isPartial ? 206 : 200)
        if path != "/file/\(token)/video.mkv" { status = 403 }
        if let limit = behaviour.connectionLimit, now > limit { status = 429 }
        lock.withLock { log.append((range.lowerBound, status)) }
        guard status < 300 else {
            let retry = behaviour.retryAfter.map { "Retry-After: \($0)\r\n" } ?? ""
            return send("HTTP/1.1 \(status) Nope\r\n\(retry)Content-Length: 0\r\n\r\n", to: client)
        }

        var head = "HTTP/1.1 \(status) OK\r\nContent-Length: \(range.count)\r\nETag: \"abc\"\r\nContent-Type: video/x-matroska\r\n"
        if isPartial { head += "Accept-Ranges: bytes\r\nContent-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(body.count)\r\n" }
        guard send(head + "\r\n", to: client) else { return false }

        let step = 16_384
        var position = range.lowerBound
        let start = Date()
        while position < range.upperBound {
            let end = min(position + step, range.upperBound)
            let count = body.withUnsafeBytes { Glibc.send(client, $0.baseAddress! + position, end - position, 0) }
            guard count > 0 else { return false }
            position += count
            lock.withLock { sent += count }
            let done = position - range.lowerBound
            if let limit = lock.withLock({ self.behaviour.dropAfter }), done >= limit, position < range.upperBound { return false }
            if let speed = behaviour.bytesPerSecond {
                let ahead = Double(done) / Double(speed) - Date().timeIntervalSince(start)
                if ahead > 0 { usleep(UInt32(ahead * 1_000_000)) }
            }
        }
        return true
    }
}
