import Foundation
import GRDB
import Testing
@testable import StreamifyCore

struct LibraryMoveTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var old: URL { folder.appendingPathComponent("Support/library.sqlite") }
    var new: URL { folder.appendingPathComponent("Documents/library.sqlite") }
    let ref = MediaRef(titleId: "tmdb_movie_603")
    let key = "SECRET-DEBRID-KEY"

    private func fill(_ database: AppDatabase) async throws {
        try await database.addToList(Title(id: ref.titleId, kind: .movie, tmdbId: 603, name: "The Matrix"))
        try await database.saveProgress(Progress(ref: ref, position: 100, duration: 8000))
        for number in 0..<3 {
            var stream = StreamIdentity(fileName: "\(number).mkv")
            stream.infoHash = number == 2 ? nil : String(repeating: "\(number)", count: 40)
            let link = number == 2 ? "https://example.com/own.mkv" : "https://torrentio.strem.fun/resolve/torbox/\(key)/\(number)"
            try await database.enqueue(Download(id: "\(number)", ref: ref, url: link, stream: stream, path: "a/\(number).mkv"))
        }
    }

    private func isInFile(_ text: String, _ url: URL) throws -> Bool { try Data(contentsOf: url).range(of: Data(text.utf8)) != nil }

    @Test func movesEverythingAndLeavesTheKeyBehind() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = FileManager.default
        let running = folder.appendingPathComponent("running.sqlite")
        let earlier = try AppDatabase.open(at: running)
        try await fill(earlier)
        // As the version before this one left it: links still stored, and stopped without merging its changes.
        try await earlier.writer.write { try $0.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v2.0 links'") }
        try files.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        for ending in ["", "-wal"] { try files.copyItem(atPath: running.path + ending, toPath: old.path + ending) }
        #expect(try files.attributesOfItem(atPath: old.path + "-wal")[.size] as? Int ?? 0 > 0)

        let database = try AppDatabase.open(at: new, movingFrom: old)
        #expect(try await database.list().map(\.name) == ["The Matrix"])
        #expect(try await database.progress(for: ref)?.position == 100)
        #expect(!files.fileExists(atPath: old.path) && !files.fileExists(atPath: old.path + "-wal"))

        // One copied file is the whole library, and there is no key in it.
        await database.settle()
        let copy = folder.appendingPathComponent("copy.sqlite")
        try files.copyItem(at: new, to: copy)
        #expect(try !isInFile(key, copy))
        #expect(try isInFile("https://example.com/own.mkv", copy))
        let copied = try AppDatabase.open(at: copy)
        #expect(try await copied.progress(for: ref)?.position == 100)
        #expect(try await copied.downloads().count == 3)
    }

    @Test func neverReplacesALibraryThatIsAlreadyThere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await fill(try AppDatabase.open(at: old))
        do { _ = try AppDatabase.open(at: new) }
        let database = try AppDatabase.open(at: new, movingFrom: old)
        #expect(try await database.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: old.path))
    }
}
