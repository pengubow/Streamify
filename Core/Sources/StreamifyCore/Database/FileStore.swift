import Foundation
internal import GRDB

public struct DownloadItem: Hashable, Sendable, Identifiable {
    public let download: Download
    public let title: Title
    public let episode: Episode?
    public var id: String { download.id }
}

public struct FinishedItem: Hashable, Sendable, Identifiable {
    public let file: MediaFile
    public let title: Title
    public let episode: Episode?
    /// The file has the same ID as the download it came from. In a list with both, that would confuse SwiftUI.
    public var id: String { "file/\(file.id)" }
}

/// Everything on the Downloads screen, read at one moment. So a download is never in both lists, or in none.
public struct DownloadLibrary: Equatable, Sendable {
    public let waiting: [DownloadItem]
    public let finished: [FinishedItem]

    public init(waiting: [DownloadItem] = [], finished: [FinishedItem] = []) {
        self.waiting = waiting
        self.finished = finished
    }

    public var ids: [String] { waiting.map(\.id) + finished.map(\.id) }
}

extension AppDatabase {
    public func files(for ref: MediaRef) async throws -> [MediaFile] {
        try await writer.read { try MediaFile.filter(Column("key") == ref.key).order(Column("addedAt").desc).fetchAll($0) }
    }

    public func addFile(_ file: MediaFile) async throws {
        try await writer.write { try file.save($0) }
    }

    public func removeFile(_ id: String) async throws {
        _ = try await writer.write { try MediaFile.deleteOne($0, key: id) }
    }

    public func finishedVideos() async throws -> [FinishedItem] {
        try await writer.read { try Queries.finishedVideos($0) }
    }

    public func observeDownloadLibrary() -> AsyncThrowingStream<DownloadLibrary, Error> {
        observe { DownloadLibrary(waiting: try Queries.downloads($0), finished: try Queries.finishedVideos($0)) }
    }

    /// For files from before 2.0.2, once the player has seen what they are.
    public func markDolbyVision(_ fileId: String) async throws {
        try await writer.write { try $0.execute(sql: "UPDATE file SET isHDR = 1, isDolbyVision = 1 WHERE id = ?", arguments: [fileId]) }
    }

    public func downloads() async throws -> [DownloadItem] {
        try await writer.read { try Queries.downloads($0) }
    }

    public func download(_ id: String) async throws -> Download? {
        try await writer.read { try Download.fetchOne($0, key: id) }
    }

    /// Adds a download unless the same file is already waiting for the same movie or episode.
    @discardableResult
    public func enqueue(_ download: Download) async throws -> Download {
        try await writer.write { db in
            let waiting = try Download.filter(Column("key") == download.key).fetchAll(db)
            if let same = waiting.first(where: { $0.stream == download.stream || $0.stream.isSameFile(as: download.stream) }) {
                return same
            }
            try download.insert(db)
            return download
        }
    }

    public func updateDownload(_ id: String, _ change: @escaping @Sendable (inout Download) -> Void) async throws {
        try await writer.write { db in
            guard var row = try Download.fetchOne(db, key: id) else { return }
            change(&row)
            try row.update(db)
        }
    }

    public func removeDownload(_ id: String) async throws {
        _ = try await writer.write { try Download.deleteOne($0, key: id) }
    }

    /// Swaps a download for the finished file in one step, so neither can be lost.
    public func finishDownload(_ id: String, size: Int64, now: Date = Date()) async throws -> MediaFile? {
        try await writer.write { db in
            guard let row = try Download.fetchOne(db, key: id) else { return nil }
            let file = MediaFile(
                id: row.id, ref: row.ref, kind: .video, path: row.path, name: row.stream.quality,
                resolution: row.resolution, isHDR: row.isHDR,
                isDolbyVision: row.isDolbyVision ?? (HDRText.isDolbyVision(row.stream.fileName ?? "") ? true : nil),
                size: size, addedAt: now, stream: row.stream
            )
            try MediaFile.filter(Column("path") == row.path).deleteAll(db)
            try file.insert(db)
            try row.delete(db)
            return file
        }
    }

    public func nextQueuedDownload() async throws -> Download? {
        try await writer.read { db in
            try Download.filter(Column("state") == Download.State.queued.rawValue).order(Column("queuedAt")).fetchOne(db)
        }
    }

    /// Marks a waiting download as running. Returns false when it was paused or removed meanwhile.
    func startDownload(_ id: String) async throws -> Bool {
        try await writer.write { db in
            try db.execute(sql: "UPDATE download SET state = 'running', error = NULL WHERE id = ? AND state = 'queued'", arguments: [id])
            return db.changesCount == 1
        }
    }

    /// Called at launch: nothing can still be running from last time.
    public func requeueInterruptedDownloads() async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE download SET state = 'queued' WHERE state = 'running'")
        }
    }
}
