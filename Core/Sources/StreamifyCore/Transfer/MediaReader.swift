import Foundation

/// Reads a file that is still arriving, like a normal file. Reads wait until the bytes are there.
/// Used from the player's own thread, one reader per open stream.
public final class MediaReader: @unchecked Sendable {
    private let transfer: Transfer
    private let id: Int
    private var offset: Int64 = 0

    public init(_ transfer: Transfer) {
        self.transfer = transfer
        id = transfer.addReader()
    }

    public var size: Int64 { transfer.size }

    /// Returns the number of bytes read, 0 at the end, or -1 on failure.
    public func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let count = transfer.read(into: buffer, at: offset, reader: id)
        if count > 0 { offset += Int64(count) }
        return count
    }

    public func seek(to position: Int64) -> Bool {
        guard (0...size).contains(position) else { return false }
        offset = position
        return true
    }

    /// Wakes a waiting read from another thread. Nothing can be read afterwards.
    public func cancel() { transfer.cancelReader(id) }

    public func close() { transfer.removeReader(id) }
}
