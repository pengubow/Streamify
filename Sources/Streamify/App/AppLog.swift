import Foundation

/// Writes `streamify.log` in the app's folder. Addresses are cut down to the host,
/// because the rest of a Torrentio or debrid link contains the person's key.
enum AppLog {
    private static let queue = DispatchQueue(label: "streamify.log", qos: .utility)
    private static let address = try! NSRegularExpression(pattern: #"([a-z][a-z0-9+.-]*://[^/\s"']+)[^\s"']*"#, options: .caseInsensitive)
    private static let format = ISO8601DateFormatter()

    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("streamify.log")

    /// Keeps what led up to the last crash, but never lets the file grow for ever.
    static func begin() {
        queue.async {
            guard let data = try? Data(contentsOf: url), data.count > 300_000 else { return }
            try? Data(data.suffix(150_000)).write(to: url)
        }
        write("Started")
    }

    static func clear() { queue.async { try? Data().write(to: url) } }

    static func write(_ message: String) {
        let time = Date()
        queue.async {
            let range = NSRange(message.startIndex..., in: message)
            let safe = address.stringByReplacingMatches(in: message, range: range, withTemplate: "$1/…")
            let line = Data("[\(format.string(from: time))] \(safe)\n".utf8)
            guard let file = try? FileHandle(forWritingTo: url) else {
                try? line.write(to: url)
                return
            }
            defer { try? file.close() }
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: line)
        }
    }
}
