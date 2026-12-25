import Foundation
import StreamifyCore

// libmpv's C functions, declared by hand because MPVKit doesn't export a Swift module for them.
// The structs and numbers match mpv/client.h.

private struct RawEvent {
    var id: CInt
    var error: CInt
    var userdata: UInt64
    var data: UnsafeMutableRawPointer?
}

private struct RawProperty {
    var name: UnsafePointer<CChar>?
    var format: CInt
    var data: UnsafeMutableRawPointer?
}

private struct RawEndFile {
    var reason: CInt
    var error: CInt
}

private struct RawLog {
    var prefix: UnsafePointer<CChar>?
    var level: UnsafePointer<CChar>?
    var text: UnsafePointer<CChar>?
}

private enum RawFormat {
    static let string: CInt = 1, flag: CInt = 3, int: CInt = 4, double: CInt = 5
}

private enum EventID {
    static let none: CInt = 0, log: CInt = 2, endFile: CInt = 7, fileLoaded: CInt = 8, playbackRestart: CInt = 21, property: CInt = 22
}

@_silgen_name("mpv_create") private func mpv_create() -> OpaquePointer?
@_silgen_name("mpv_initialize") private func mpv_initialize(_ mpv: OpaquePointer) -> CInt
@_silgen_name("mpv_terminate_destroy") private func mpv_terminate_destroy(_ mpv: OpaquePointer)
@_silgen_name("mpv_request_log_messages") private func mpv_request_log_messages(_ mpv: OpaquePointer, _ level: UnsafePointer<CChar>) -> CInt
@_silgen_name("mpv_set_option") private func mpv_set_option(_ mpv: OpaquePointer, _ name: UnsafePointer<CChar>, _ format: CInt, _ data: UnsafeRawPointer) -> CInt
@_silgen_name("mpv_set_option_string") private func mpv_set_option_string(_ mpv: OpaquePointer, _ name: UnsafePointer<CChar>, _ value: UnsafePointer<CChar>) -> CInt
@_silgen_name("mpv_get_property_string") private func mpv_get_property_string(_ mpv: OpaquePointer, _ name: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
@_silgen_name("mpv_command_async") private func mpv_command_async(_ mpv: OpaquePointer, _ userdata: UInt64, _ arguments: UnsafeMutablePointer<UnsafePointer<CChar>?>) -> CInt
@_silgen_name("mpv_observe_property") private func mpv_observe_property(_ mpv: OpaquePointer, _ userdata: UInt64, _ name: UnsafePointer<CChar>, _ format: CInt) -> CInt
@_silgen_name("mpv_set_wakeup_callback") private func mpv_set_wakeup_callback(_ mpv: OpaquePointer, _ callback: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _ data: UnsafeMutableRawPointer?)
@_silgen_name("mpv_wait_event") private func mpv_wait_event(_ mpv: OpaquePointer, _ timeout: Double) -> UnsafeMutablePointer<RawEvent>?
@_silgen_name("mpv_error_string") private func mpv_error_string(_ error: CInt) -> UnsafePointer<CChar>
@_silgen_name("mpv_free") private func mpv_free(_ data: UnsafeMutableRawPointer?)
@_silgen_name("mpv_stream_cb_add_ro") private func mpv_stream_cb_add_ro(_ mpv: OpaquePointer, _ scheme: UnsafePointer<CChar>, _ data: UnsafeMutableRawPointer?, _ open: PlayerStream.Open) -> CInt

enum MPVEvent: Sendable {
    case flag(String, Bool)
    case number(String, Double)
    case text(String, String)
    case loaded
    /// Playback has started or picked up again after a seek, with a picture ready.
    case restarted
    /// There was no sound left to give to the device.
    case soundRanDry
    case failed(String)
}

struct MediaTrack: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case audio, sub, video }
    let id: Int
    let kind: Kind
    let title: String
    let language: String
    let codec: String
    let channels: Int
    let isExternal: Bool
    let isSelected: Bool
}

/// One running mpv. Events are read on its own queue and handed over in batches on the main thread.
final class MPVHandle: @unchecked Sendable {
    private let mpv: OpaquePointer
    private let queue = DispatchQueue(label: "streamify.mpv", qos: .userInitiated)
    private let lock = NSLock()
    private var isClosed = false
    private let onEvents: @Sendable ([MPVEvent]) -> Void

    /// `options` are set before mpv starts. Options this build doesn't know are logged and skipped.
    init?(window: AnyObject, options: [(String, String)], onEvents: @escaping @Sendable ([MPVEvent]) -> Void) {
        guard let mpv = mpv_create() else { return nil }
        self.mpv = mpv
        self.onEvents = onEvents
        _ = mpv_request_log_messages(mpv, "warn")
        var address = Int64(Int(bitPattern: Unmanaged.passUnretained(window).toOpaque()))
        _ = mpv_set_option(mpv, "wid", RawFormat.int, &address)
        for (name, value) in options {
            let status = mpv_set_option_string(mpv, name, value)
            if status < 0 { AppLog.write("mpv: option \(name): \(String(cString: mpv_error_string(status)))") }
        }
        let status = mpv_initialize(mpv)
        guard status >= 0 else {
            AppLog.write("mpv: could not start: \(String(cString: mpv_error_string(status)))")
            mpv_terminate_destroy(mpv)
            return nil
        }
        _ = mpv_stream_cb_add_ro(mpv, PlayerStream.scheme, nil, PlayerStream.open)
        // Balanced in `close`, after mpv has promised not to call back any more.
        let context = Unmanaged.passRetained(self).toOpaque()
        mpv_set_wakeup_callback(mpv, { context in
            guard let context else { return }
            let handle = Unmanaged<MPVHandle>.fromOpaque(context).takeUnretainedValue()
            handle.queue.async { handle.readEvents() }
        }, context)
    }

    func observe(flags: [String], numbers: [String], texts: [String]) {
        for name in flags { _ = mpv_observe_property(mpv, 0, name, RawFormat.flag) }
        for name in numbers { _ = mpv_observe_property(mpv, 0, name, RawFormat.double) }
        for name in texts { _ = mpv_observe_property(mpv, 0, name, RawFormat.string) }
    }

    func command(_ parts: String...) {
        lock.withLock {
            guard !isClosed else { return }
            var arguments: [UnsafePointer<CChar>?] = parts.map { UnsafePointer(strdup($0)) } + [nil]
            let status = mpv_command_async(mpv, 0, &arguments)
            arguments.forEach { free(UnsafeMutablePointer(mutating: $0)) }
            if status < 0 { AppLog.write("mpv: \(parts.first ?? "") failed: \(String(cString: mpv_error_string(status)))") }
        }
    }

    func set(_ name: String, _ value: String) { command("set", name, value) }

    func tracks() async -> [MediaTrack] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readTracks()) }
        }
    }

    /// Ends playback in the background. mpv can take a moment to let go of the network and the decoder.
    func close(then completion: @escaping @Sendable () -> Void) {
        let wasClosed = lock.withLock { () -> Bool in
            defer { isClosed = true }
            return isClosed
        }
        guard !wasClosed else { return }
        queue.async { [self] in
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
            Unmanaged.passUnretained(self).release()
            completion()
        }
    }

    // Only called on `queue`, which also runs the teardown, so mpv is always alive here.

    private func readEvents() {
        guard !lock.withLock({ isClosed }) else { return }
        var events: [MPVEvent] = []
        while let event = mpv_wait_event(mpv, 0), event.pointee.id != EventID.none {
            switch event.pointee.id {
            case EventID.property:
                if let data = event.pointee.data, let change = property(data.assumingMemoryBound(to: RawProperty.self).pointee) { events.append(change) }
            case EventID.fileLoaded:
                events.append(.loaded)
            case EventID.playbackRestart:
                events.append(.restarted)
            case EventID.endFile:
                // Reason 4 is an error. The normal end is reported by `eof-reached`.
                if let end = event.pointee.data?.assumingMemoryBound(to: RawEndFile.self).pointee, end.reason == 4 {
                    events.append(.failed(String(cString: mpv_error_string(end.error))))
                }
            case EventID.log:
                if let log = event.pointee.data?.assumingMemoryBound(to: RawLog.self).pointee, let prefix = log.prefix, let text = log.text {
                    let message = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
                    AppLog.write("mpv/\(String(cString: prefix)): \(message)")
                    // mpv only says this in its log.
                    if message.hasPrefix("Audio device underrun") { events.append(.soundRanDry) }
                }
            default:
                break
            }
        }
        if !events.isEmpty { onEvents(events) }
    }

    private func property(_ raw: RawProperty) -> MPVEvent? {
        guard let name = raw.name.map({ String(cString: $0) }) else { return nil }
        guard let data = raw.data else { return nil }
        switch raw.format {
        case RawFormat.flag: return .flag(name, data.load(as: Int32.self) != 0)
        case RawFormat.double: return .number(name, data.load(as: Double.self))
        case RawFormat.string: return .text(name, data.load(as: UnsafePointer<CChar>?.self).map { String(cString: $0) } ?? "")
        default: return nil
        }
    }

    private func text(_ name: String) -> String {
        guard let value = mpv_get_property_string(mpv, name) else { return "" }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    private func readTracks() -> [MediaTrack] {
        guard !lock.withLock({ isClosed }) else { return [] }
        return (0..<(Int(text("track-list/count")) ?? 0)).compactMap { index in
            func value(_ name: String) -> String { text("track-list/\(index)/\(name)") }
            guard let id = Int(value("id")), let kind = MediaTrack.Kind(rawValue: value("type")) else { return nil }
            return MediaTrack(
                id: id, kind: kind, title: value("title"), language: value("lang"), codec: value("codec"),
                channels: Int(value("demux-channel-count")) ?? 0, isExternal: value("external") == "yes", isSelected: value("selected") == "yes"
            )
        }
    }
}
