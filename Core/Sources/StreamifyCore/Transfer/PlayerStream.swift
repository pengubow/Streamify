import Foundation

/// Lets mpv read from a `Transfer` directly, through libmpv's custom stream callbacks.
/// No server is involved, so nothing on the network can reach the video.
public enum PlayerStream {
    public static let scheme = "streamify"

    /// The same memory layout as `mpv_stream_cb_info` in mpv/stream_cb.h.
    private struct Callbacks {
        var cookie: UnsafeMutableRawPointer?
        var read: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<CChar>?, UInt64) -> Int64)?
        var seek: (@convention(c) (UnsafeMutableRawPointer?, Int64) -> Int64)?
        var size: (@convention(c) (UnsafeMutableRawPointer?) -> Int64)?
        var close: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
        var cancel: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    }

    public typealias Open = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<CChar>?, UnsafeMutableRawPointer?) -> CInt

    private static let failed: Int64 = -1
    private static let loadingFailed: CInt = -13
    private static let lock = NSLock()
    nonisolated(unsafe) private static var transfers: [String: Transfer] = [:]

    /// Makes a transfer playable and returns the address to give to mpv.
    public static func register(_ transfer: Transfer, name: String = "video") -> String {
        let address = "\(scheme)://\(UUID().uuidString)/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video")"
        lock.withLock { transfers[address] = transfer }
        return address
    }

    public static func unregister(_ address: String) {
        lock.withLock { _ = transfers.removeValue(forKey: address) }
    }

    /// Pass this to `mpv_stream_cb_add_ro` once per player.
    public static let open: Open = { _, address, callbacks in
        guard let address, let callbacks,
              let transfer = lock.withLock({ transfers[String(cString: address)] }) else { return loadingFailed }
        let reader = MediaReader(transfer)
        callbacks.assumingMemoryBound(to: Callbacks.self).pointee = Callbacks(
            cookie: Unmanaged.passRetained(reader).toOpaque(),
            read: { cookie, buffer, count in
                guard let cookie, let buffer else { return failed }
                let bytes = UnsafeMutableRawBufferPointer(start: buffer, count: Int(min(count, 1 << 30)))
                return Int64(stream(cookie).read(into: bytes))
            },
            seek: { cookie, offset in
                guard let cookie, stream(cookie).seek(to: offset) else { return failed }
                return offset
            },
            size: { cookie in cookie.map { stream($0).size } ?? failed },
            close: { cookie in
                guard let cookie else { return }
                stream(cookie).close()
                Unmanaged<MediaReader>.fromOpaque(cookie).release()
            },
            cancel: { cookie in cookie.map { stream($0).cancel() } }
        )
        return 0
    }

    private static func stream(_ cookie: UnsafeMutableRawPointer) -> MediaReader {
        Unmanaged<MediaReader>.fromOpaque(cookie).takeUnretainedValue()
    }
}
