import Foundation
internal import GRDB

public final class AppDatabase: Sendable {
    let writer: any DatabaseWriter

    init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        try Schema.migrator.migrate(writer)
    }

    /// Opens the library. When an earlier version kept it at `old`, it is moved here first.
    public static func open(at url: URL, movingFrom old: URL? = nil) throws -> AppDatabase {
        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let old, files.fileExists(atPath: old.path), !files.fileExists(atPath: url.path) else {
            return try AppDatabase(DatabasePool(path: url.path))
        }
        do {
            try move(old, to: url)
        } catch {
            // Never starts an empty library while there is a full one.
            CoreLog.write("Library: could not be moved, staying in the old place: \(error)")
            return try AppDatabase(DatabasePool(path: old.path))
        }
        let database = try AppDatabase(DatabasePool(path: url.path))
        // Deleted rows stay in the file until it is written anew, and old ones could contain a debrid key.
        try? database.writer.vacuum()
        return database
    }

    /// SQLite keeps new changes in a second file. They are merged first, so that moving one file moves everything at once.
    private static func move(_ old: URL, to url: URL) throws {
        let pool = try DatabasePool(path: old.path)
        do {
            try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        } catch {
            try? pool.close()
            throw error
        }
        try pool.close()
        try FileManager.default.moveItem(at: old, to: url)
        for ending in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: old.path + ending) }
    }

    /// Writes everything into the one library file, so a copy of it is complete.
    public func settle() async {
        do {
            try await writer.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        } catch {
            CoreLog.write("Library: changes stay in the second file for now: \(error)")
        }
    }

    public static func inMemory() throws -> AppDatabase {
        try AppDatabase(DatabaseQueue())
    }
}
