import Foundation
import Testing
@testable import StreamifyCore

@Suite struct PieceMapTests {
    let mb = PieceMap.pieceSize

    @Test func survivesSaving() {
        var map = PieceMap(size: 20 * mb + 5)
        _ = map.claim(in: 0..<map.size, maxLength: { _ in 100 * mb })
        map.record(3 * mb..<5 * mb)
        map.record(20 * mb..<20 * mb + 5)
        let copy = PieceMap(size: map.size, bitmap: map.bitmap)
        #expect(copy.doneBytes == 2 * mb + 5)
        #expect(copy.available(from: 3 * mb, limit: 100 * mb) == 2 * mb)
        // A bitmap for another size is ignored instead of trusted.
        #expect(PieceMap(size: 90 * mb, bitmap: map.bitmap).doneBytes == 0)
    }

    @Test func partialPiecesContinueWhereTheyStopped() {
        var map = PieceMap(size: 4 * mb)
        let run = map.claim(in: 0..<4 * mb, maxLength: { _ in 4 * mb })!
        map.record(0..<mb + 100)
        map.release(run)
        #expect(map.available(from: 0, limit: 4 * mb) == mb + 100)
        #expect(map.claim(in: 0..<4 * mb, maxLength: { _ in 2 * mb }) == mb + 100..<3 * mb)
    }

    @Test func eviction() {
        var map = PieceMap(size: 10 * mb)
        _ = map.claim(in: 0..<10 * mb, maxLength: { _ in 10 * mb })
        map.record(0..<10 * mb)
        #expect(map.isComplete)
        let erased = map.evict(downTo: 6 * mb, keeping: [0..<mb])
        #expect(erased.first == mb..<2 * mb)
        #expect(map.doneBytes == 6 * mb)
        #expect(map.available(from: 0, limit: 10 * mb) == mb)
    }
}

@Suite(.serialized) struct TransferTests {
    func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("transfer-\(UUID().uuidString)/video.part")
    }

    func contents(_ url: URL, _ size: Int) throws -> Data { try Data(contentsOf: url).prefix(size) }

    @Test func downloadsCorrectlyAndMuchFaster() async throws {
        let server = try TestServer(size: 24 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 4 << 20 }
        var times: [TimeInterval] = []
        for connections in [1, 8] {
            let url = temporaryFile()
            var options = Transfer.Options(keepsWholeFile: true)
            options.connections = connections
            let start = Date()
            let transfer = try await Transfer.open({ server.link }, to: url, options: options)
            try await transfer.waitUntilComplete()
            times.append(Date().timeIntervalSince(start))
            #expect(try contents(url, server.body.count) == server.body)
            #expect(transfer.status.isComplete)
        }
        print("one connection \(times[0])s, eight connections \(times[1])s")
        #expect(times[0] / times[1] > 4)
    }

    @Test func continuesAfterBeingKilled() async throws {
        let server = try TestServer(size: 40 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 8 << 20 }
        let url = temporaryFile()
        let first = try await Transfer.open({ server.link }, to: url, options: .init(keepsWholeFile: true))
        while first.checkpoint.pieces.allSatisfy({ $0 == 0 }) { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 150_000_000)
        let checkpoint = first.checkpoint
        first.stop()
        await #expect(throws: TransferError.stopped) { try await first.waitUntilComplete() }

        let before = server.sentBytes
        let second = try await Transfer.open({ server.link }, to: url, checkpoint: checkpoint, options: .init(keepsWholeFile: true))
        #expect(second.status.receivedBytes > 0)
        let saved = second.status.receivedBytes
        try await second.waitUntilComplete()
        #expect(try contents(url, server.body.count) == server.body)
        #expect(server.sentBytes - before < server.body.count - Int(saved) + (2 << 20))
    }

    @Test func getsANewLinkWhenTheOldOneExpires() async throws {
        let server = try TestServer(size: 30 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 6 << 20 }
        let url = temporaryFile()
        nonisolated(unsafe) var asked = 0
        let lock = NSLock()
        let transfer = try await Transfer.open({ lock.withLock { asked += 1 }; return server.link }, to: url, options: .init(keepsWholeFile: true))
        try await Task.sleep(nanoseconds: 200_000_000)
        server.expireLinks()
        // Forces every connection to come back with the old address.
        server.change { $0.dropAfter = 2 << 20 }
        try await transfer.waitUntilComplete()
        #expect(try contents(url, server.body.count) == server.body)
        // One new link for all connections, not one each.
        #expect(asked == 2)
    }

    @Test func refusesADifferentFile() async throws {
        let server = try TestServer(size: 3 << 20)
        defer { server.stop() }
        let checkpoint = Transfer.Checkpoint(size: 5 << 20, pieces: Data([1]), validator: nil)
        await #expect(throws: TransferError.fileChanged) {
            _ = try await Transfer.open({ server.link }, to: self.temporaryFile(), checkpoint: checkpoint, options: .init(keepsWholeFile: true))
        }
    }

    @Test func noticesDebridErrorVideos() async throws {
        let server = try TestServer(size: 1 << 20)
        defer { server.stop() }
        await #expect(throws: TransferError.refused("failed_access_v2")) {
            _ = try await Transfer.open({ server.brokenLink }, to: self.temporaryFile(), options: .init())
        }
    }

    @Test func usesFewerConnectionsWhenAsked() async throws {
        let server = try TestServer(size: 24 << 20)
        defer { server.stop() }
        server.change { $0.connectionLimit = 3; $0.bytesPerSecond = 20 << 20 }
        let url = temporaryFile()
        let transfer = try await Transfer.open({ server.link }, to: url, options: .init(keepsWholeFile: true))
        try await transfer.waitUntilComplete()
        #expect(try contents(url, server.body.count) == server.body)
        let refused = server.requests.filter { $0.status == 429 }.count
        #expect(refused > 0 && refused < 30)
    }

    @Test func survivesDroppedConnections() async throws {
        let server = try TestServer(size: 12 << 20)
        defer { server.stop() }
        server.change { $0.dropAfter = 700_000 }
        let url = temporaryFile()
        let transfer = try await Transfer.open({ server.link }, to: url, options: .init(keepsWholeFile: true))
        try await transfer.waitUntilComplete()
        #expect(try contents(url, server.body.count) == server.body)
    }

    @Test func worksWithoutRanges() async throws {
        let server = try TestServer(size: 9 << 20)
        defer { server.stop() }
        server.change { $0.supportsRanges = false }
        let url = temporaryFile()
        let transfer = try await Transfer.open({ server.link }, to: url, options: .init(keepsWholeFile: true))
        try await transfer.waitUntilComplete()
        #expect(try contents(url, server.body.count) == server.body)
        #expect(server.peakConnections <= 2)
    }

    @Test func givesUpWhenTheServerIsGone() async throws {
        let server = try TestServer(size: 20 << 20)
        server.change { $0.bytesPerSecond = 2 << 20 }
        var options = Transfer.Options(keepsWholeFile: true)
        options.patience = 1
        let transfer = try await Transfer.open({ server.link }, to: temporaryFile(), options: options)
        server.change { $0.status = 500 }
        await #expect(throws: TransferError.http(500, retryAfter: nil)) { try await transfer.waitUntilComplete() }
    }

    // Streaming

    func read(_ reader: MediaReader, _ count: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < count {
            let got = buffer.withUnsafeMutableBytes { reader.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[..<min(65_536, count - data.count)])) }
            if got <= 0 { break }
            data.append(contentsOf: buffer[..<got])
        }
        return data
    }

    @Test func streamsAndSeeks() async throws {
        let server = try TestServer(size: 200 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 3 << 20 }
        var options = Transfer.Options()
        options.readAhead = 24 << 20
        let transfer = try await Transfer.open({ server.link }, to: temporaryFile(), options: options)
        defer { transfer.stop() }
        let reader = MediaReader(transfer)
        #expect(read(reader, 500_000) == server.body[0..<500_000])

        for place in [150 << 20, (200 << 20) - 300_000, 40_000_001, 100] {
            let start = Date()
            #expect(reader.seek(to: Int64(place)))
            #expect(read(reader, 200_000) == server.body[place..<place + 200_000])
            let time = Date().timeIntervalSince(start)
            print("seek to \(place >> 20) MB took \(time)s")
            #expect(time < 1)
        }
        #expect(reader.seek(to: transfer.size))
        #expect(read(reader, 10).isEmpty)
        #expect(!reader.seek(to: transfer.size + 1))
        // It reads ahead a set distance, never the whole file.
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(server.sentBytes < 120 << 20)
    }

    @Test func keepsTheCacheSmall() async throws {
        let server = try TestServer(size: 120 << 20)
        defer { server.stop() }
        var options = Transfer.Options()
        options.readAhead = 32 << 20
        options.keepBehind = 4 << 20
        options.cacheLimit = 48 << 20
        let url = temporaryFile()
        let transfer = try await Transfer.open({ server.link }, to: url, options: options)
        defer { transfer.stop() }
        let reader = MediaReader(transfer)
        #expect(read(reader, 120 << 20) == server.body)
        #expect(transfer.status.receivedBytes < 64 << 20)
        // Erased parts really leave the disk.
        var info = stat()
        stat(url.path, &info)
        #expect(Int64(info.st_blocks) * 512 < 72 << 20)
        #expect(reader.seek(to: 30 << 20))
        #expect(read(reader, 100_000) == server.body[(30 << 20)..<(30 << 20) + 100_000])
        // A fast connection gets big requests, not one for each of the 240 pieces.
        print("requests for 120 MB: \(server.requests.count)")
        #expect(server.requests.count < 100)
    }

    @Test func cancellingWakesAWaitingRead() async throws {
        let server = try TestServer(size: 50 << 20)
        defer { server.stop() }
        let transfer = try await Transfer.open({ server.link }, to: temporaryFile(), options: .init())
        defer { transfer.stop() }
        server.change { $0.status = 500 }
        let reader = MediaReader(transfer)
        #expect(reader.seek(to: 45 << 20))
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { reader.cancel() }
        #expect(read(reader, 10).isEmpty)
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func playsWhileDownloading() async throws {
        let server = try TestServer(size: 60 << 20)
        defer { server.stop() }
        server.change { $0.bytesPerSecond = 3 << 20 }
        let url = temporaryFile()
        let transfer = try await Transfer.open({ server.link }, to: url, options: .init(keepsWholeFile: true))
        let reader = MediaReader(transfer)
        let start = Date()
        #expect(reader.seek(to: 50 << 20))
        #expect(read(reader, 100_000) == server.body[(50 << 20)..<(50 << 20) + 100_000])
        #expect(Date().timeIntervalSince(start) < 1)
        reader.close()
        server.change { $0.bytesPerSecond = nil }
        try await transfer.waitUntilComplete()
        #expect(try contents(url, server.body.count) == server.body)
    }
}
