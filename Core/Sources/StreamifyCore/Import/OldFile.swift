import Foundation
#if canImport(Compression)
import Compression
#elseif canImport(CZlib)
import CZlib
#endif

/// Reads the JSON files 1.x wrote: plain `.json`, or compressed as `.json.gz` or `.json.zlib`.
enum OldFile {
    /// `base` is the path without extensions, like `Documents/library`.
    /// Returns nil when no version exists, and throws when none of them can be read.
    static func read(_ base: URL) throws -> Any? {
        let candidates = ["json.zlib", "json.gz", "json"].map { base.appendingPathExtension($0) }
        let existing = candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return nil }
        for url in existing {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            for bytes in [unpack(data), data].compactMap({ $0 }) {
                if let value = try? JSONSerialization.jsonObject(with: bytes) { return value }
            }
        }
        throw OldImportError.unreadable(base.lastPathComponent)
    }

    static func unpack(_ data: Data) -> Data? {
        let bytes = [UInt8](data.prefix(10))
        guard bytes.count > 2 else { return nil }
        if bytes[0] == 0x78 { return inflate(data.dropFirst(2)) }
        if bytes[0] == 0x1f, bytes[1] == 0x8b { return inflate(data.dropFirst(gzipHeaderLength(data))) }
        // The first versions wrote an 8-byte size, then raw deflate data.
        return data.count > 8 ? inflate(data.dropFirst(8)) : nil
    }

    private static func gzipHeaderLength(_ data: Data) -> Int {
        let bytes = [UInt8](data)
        guard bytes.count > 10 else { return bytes.count }
        let flags = bytes[3]
        var index = 10
        if flags & 4 != 0, bytes.count > index + 2 {
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        for flag: UInt8 in [8, 16] where flags & flag != 0 {
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 2 != 0 { index += 2 }
        return min(index, bytes.count)
    }

    private static let sizeLimit = 100_000_000

    #if canImport(Compression)
    private static func inflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let source = [UInt8](data)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let status: compression_status = source.withUnsafeBufferPointer { input in
            buffer.withUnsafeMutableBufferPointer { output in
                var stream = compression_stream(
                    dst_ptr: output.baseAddress!, dst_size: output.count,
                    src_ptr: input.baseAddress!, src_size: input.count, state: nil
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    return COMPRESSION_STATUS_ERROR
                }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = input.baseAddress!
                stream.src_size = input.count
                var status = COMPRESSION_STATUS_OK
                while status == COMPRESSION_STATUS_OK, result.count < sizeLimit {
                    stream.dst_ptr = output.baseAddress!
                    stream.dst_size = output.count
                    status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    result.append(output.baseAddress!, count: output.count - stream.dst_size)
                }
                return status
            }
        }
        return status == COMPRESSION_STATUS_END ? result : nil
    }
    #elseif canImport(CZlib)
    private static func inflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var source = [UInt8](data)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var status = Z_OK
        source.withUnsafeMutableBufferPointer { input in
            stream.next_in = input.baseAddress!
            stream.avail_in = UInt32(input.count)
            while status == Z_OK, result.count < sizeLimit {
                buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress!
                    stream.avail_out = UInt32(output.count)
                    status = CZlib.inflate(&stream, Z_NO_FLUSH)
                    result.append(output.baseAddress!, count: output.count - Int(stream.avail_out))
                }
            }
        }
        return status == Z_STREAM_END ? result : nil
    }
    #endif
}

public enum OldImportError: Error, Equatable {
    case unreadable(String)
    case countMismatch(String)
}

/// One JSON object from 1.x. Fields had long names at first and short ones later, so both are tried.
struct OldObject {
    let raw: [String: Any]

    init?(_ value: Any?) {
        guard let raw = value as? [String: Any] else { return nil }
        self.raw = raw
    }

    static func list(_ value: Any?) -> [OldObject] {
        (value as? [Any] ?? []).compactMap(OldObject.init)
    }

    func string(_ keys: String...) -> String? {
        for key in keys { if let value = raw[key] as? String { return value } }
        return nil
    }

    func number(_ keys: String...) -> Double? {
        for key in keys {
            if let value = raw[key] as? NSNumber { return value.doubleValue }
            if let value = raw[key] as? Double { return value }
        }
        return nil
    }

    func int(_ keys: String...) -> Int? {
        for key in keys {
            if let value = raw[key] as? NSNumber { return value.intValue }
            if let value = raw[key] as? Int { return value }
        }
        return nil
    }

    func bool(_ keys: String...) -> Bool {
        for key in keys { if let value = raw[key] as? Bool { return value } }
        return false
    }

    func date(_ keys: String...) -> Date? {
        for key in keys {
            if let value = (raw[key] as? NSNumber)?.doubleValue ?? raw[key] as? Double {
                return Date(timeIntervalSinceReferenceDate: value)
            }
        }
        return nil
    }

    func objects(_ keys: String...) -> [OldObject] {
        for key in keys where raw[key] is [Any] { return OldObject.list(raw[key]) }
        return []
    }

    func strings(_ keys: String...) -> [String] {
        for key in keys { if let value = raw[key] as? [Any] { return value.compactMap { $0 as? String } } }
        return []
    }
}
