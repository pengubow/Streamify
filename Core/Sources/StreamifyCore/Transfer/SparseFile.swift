import Foundation
#if canImport(Glibc)
import CLinux
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A file written in any order. Parts that were never written take no space on disk.
final class SparseFile: @unchecked Sendable {
    let url: URL
    private let descriptor: Int32

    init(url: URL, size: Int64) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        descriptor = open(url.path, O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else { throw TransferError.disk(errno) }
        guard ftruncate(descriptor, off_t(size)) == 0 else {
            let code = errno
            close(descriptor)
            throw TransferError.disk(code)
        }
    }

    deinit { close(descriptor) }

    func write(_ data: Data, at offset: Int64) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = pwrite(descriptor, bytes.baseAddress! + written, bytes.count - written, off_t(offset) + off_t(written))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw errno == ENOSPC ? TransferError.noSpace : TransferError.disk(errno)
                }
                written += count
            }
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) -> Int {
        while true {
            let count = pread(descriptor, buffer.baseAddress, buffer.count, off_t(offset))
            if count >= 0 || errno != EINTR { return count }
        }
    }

    /// Hands the disk space of a range back to the system.
    func erase(_ range: Range<Int64>) {
        #if canImport(Darwin)
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: range.lowerBound, fp_length: range.upperBound - range.lowerBound)
        _ = fcntl(descriptor, F_PUNCHHOLE, &hole)
        #else
        _ = punch_hole(descriptor, range.lowerBound, range.upperBound - range.lowerBound)
        #endif
    }

    func flush() { fsync(descriptor) }
}
