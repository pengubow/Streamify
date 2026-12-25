import Foundation
@testable import StreamifyCore
#if canImport(CLinux)
import CLinux
#endif

/// Builds a fake 1.x Documents folder on disk.
final class OldData {
    enum Format { case json, zlib, gz, sizePrefixed }

    let documents: URL
    var content: URL { documents.appendingPathComponent("Content") }

    init() throws {
        documents = FileManager.default.temporaryDirectory.appendingPathComponent("old-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: documents) }

    func write(_ value: Any, to path: String, as format: Format = .zlib) throws {
        let json = try JSONSerialization.data(withJSONObject: value)
        switch format {
        case .json: try write(json, to: path + ".json")
        case .zlib: try write(OldData.compress(json, header: .zlib), to: path + ".json.zlib")
        case .gz: try write(OldData.compress(json, header: .gzip), to: path + ".json.gz")
        case .sizePrefixed:
            var data = withUnsafeBytes(of: UInt64(json.count).littleEndian) { Data($0) }
            data.append(OldData.compress(json, header: .none))
            try write(data, to: path + ".json.gz")
        }
    }

    func write(_ data: Data, to path: String) throws {
        let url = documents.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func touch(_ path: String, bytes: Int = 10) throws {
        try write(Data(repeating: 1, count: bytes), to: path)
    }

    /// Every file with its size, to prove the importer changed nothing.
    func snapshot() -> [String: Int] {
        var result: [String: Int] = [:]
        let walker = FileManager.default.enumerator(atPath: documents.path)
        while let path = walker?.nextObject() as? String {
            let attributes = try? FileManager.default.attributesOfItem(atPath: documents.appendingPathComponent(path).path)
            result[path] = (attributes?[.size] as? NSNumber)?.intValue
        }
        return result
    }

    enum Header { case zlib, gzip, none }

    static func compress(_ data: Data, header: Header) -> Data {
        var source = [UInt8](data)
        var output = [UInt8](repeating: 0, count: data.count + 1024)
        var stream = z_stream()
        let bits: Int32 = header == .zlib ? 15 : header == .gzip ? 31 : -15
        deflateInit2_(&stream, 9, Z_DEFLATED, bits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        let size = source.withUnsafeMutableBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                stream.next_in = input.baseAddress!
                stream.avail_in = UInt32(input.count)
                stream.next_out = out.baseAddress!
                stream.avail_out = UInt32(out.count)
                deflate(&stream, Z_FINISH)
                return out.count - Int(stream.avail_out)
            }
        }
        deflateEnd(&stream)
        return Data(output.prefix(size))
    }
}
