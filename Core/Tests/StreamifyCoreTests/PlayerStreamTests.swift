#if canImport(CMPV)
import CMPV
import Foundation
import Testing
@testable import StreamifyCore

/// Plays a real video with the real mpv, reading through the transfer engine.
/// Set STREAMIFY_TEST_MEDIA to a folder with clip.mkv and clip.mp4 to run these.
private let media = ProcessInfo.processInfo.environment["STREAMIFY_TEST_MEDIA"]

@Suite(.serialized, .enabled(if: media != nil)) struct PlayerStreamTests {
    final class Player {
        let handle: OpaquePointer
        init() {
            handle = mpv_create()
            for (name, value) in ["vo": "null", "ao": "null", "cache": "yes", "demuxer-max-bytes": "32MiB", "terminal": "no", "config": "no"] {
                mpv_set_option_string(handle, name, value)
            }
            mpv_initialize(handle)
            let open = unsafeBitCast(PlayerStream.open, to: mpv_stream_cb_open_ro_fn.self)
            #expect(mpv_stream_cb_add_ro(handle, PlayerStream.scheme, nil, open) == 0)
        }
        deinit { mpv_terminate_destroy(handle) }

        func command(_ parts: String...) {
            var arguments: [UnsafePointer<CChar>?] = parts.map { UnsafePointer(strdup($0)) } + [nil]
            mpv_command(handle, &arguments)
            arguments.forEach { free(UnsafeMutablePointer(mutating: $0)) }
        }

        func text(_ property: String) -> String? {
            guard let value = mpv_get_property_string(handle, property) else { return nil }
            defer { mpv_free(value) }
            return String(cString: value)
        }

        func number(_ property: String) -> Double { text(property).flatMap(Double.init) ?? -1 }

        /// Handles events until one of the given kind arrives.
        func wait(for wanted: mpv_event_id, seconds: Double = 10) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                let event = mpv_wait_event(handle, 0.05).pointee
                if event.event_id == wanted { return true }
                if event.event_id == MPV_EVENT_END_FILE { return false }
            }
            return false
        }
    }

    func open(_ server: TestServer) async throws -> Transfer {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("play-\(UUID().uuidString)/v.part")
        return try await Transfer.open({ server.link }, to: url, options: .init())
    }

    @Test(arguments: ["clip.mkv", "clip.mp4"])
    func playsAndSeeks(_ name: String) async throws {
        let server = try TestServer(body: Data(contentsOf: URL(fileURLWithPath: media!).appendingPathComponent(name)))
        defer { server.stop() }
        // One connection is slower than the video plays, so only several together keep up.
        server.change { $0.bytesPerSecond = 1_000_000 }
        let transfer = try await open(server)
        defer { transfer.stop() }
        let address = PlayerStream.register(transfer, name: name)
        defer { PlayerStream.unregister(address) }

        let player = Player()
        var start = Date()
        player.command("loadfile", address)
        #expect(player.wait(for: MPV_EVENT_PLAYBACK_RESTART))
        print("\(name): first picture after \(Date().timeIntervalSince(start))s")
        #expect(abs(player.number("duration") - 120) < 1)
        #expect(player.text("seekable") == "yes")

        for target in [90.0, 20.0, 115.0] {
            start = Date()
            player.command("seek", String(target), "absolute+exact")
            #expect(player.wait(for: MPV_EVENT_PLAYBACK_RESTART))
            print("\(name): seek to \(target)s took \(Date().timeIntervalSince(start))s")
            #expect(abs(player.number("time-pos") - target) < 0.5)
        }
        // Keeps playing in real time after a seek.
        let before = player.number("time-pos")
        _ = player.wait(for: MPV_EVENT_SHUTDOWN, seconds: 2)
        #expect(player.number("time-pos") - before > 1.5)
        #expect(player.text("paused-for-cache") == "no")
    }

    @Test func separateAudioSharesOneClock() async throws {
        let folder = URL(fileURLWithPath: media!)
        let server = try TestServer(body: Data(contentsOf: folder.appendingPathComponent("clip.mkv")))
        defer { server.stop() }
        let transfer = try await open(server)
        defer { transfer.stop() }
        let address = PlayerStream.register(transfer)
        let player = Player()
        player.command("loadfile", address)
        #expect(player.wait(for: MPV_EVENT_PLAYBACK_RESTART))
        player.command("audio-add", folder.appendingPathComponent("clip.mp4").path, "select")
        player.command("seek", "60", "absolute+exact")
        #expect(player.wait(for: MPV_EVENT_PLAYBACK_RESTART))
        _ = player.wait(for: MPV_EVENT_SHUTDOWN, seconds: 1.5)
        #expect(abs(player.number("avsync")) < 0.05)
        #expect(player.number("time-pos") > 60.9)
    }

    @Test func closingWhileWaitingForDataDoesNotHang() async throws {
        let server = try TestServer(body: Data(contentsOf: URL(fileURLWithPath: media!).appendingPathComponent("clip.mkv")))
        defer { server.stop() }
        let transfer = try await open(server)
        defer { transfer.stop() }
        server.change { $0.status = 500 }
        let address = PlayerStream.register(transfer)
        var player: Player? = Player()
        player?.command("loadfile", address)
        _ = player?.wait(for: MPV_EVENT_PLAYBACK_RESTART, seconds: 0.5)
        let start = Date()
        player = nil
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func unknownAddressFailsCleanly() {
        let player = Player()
        player.command("loadfile", "\(PlayerStream.scheme)://nothing")
        #expect(!player.wait(for: MPV_EVENT_FILE_LOADED, seconds: 3))
    }
}
#endif
