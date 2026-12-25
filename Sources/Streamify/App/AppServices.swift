import Combine
import Foundation
import Network
import StreamifyCore
import UIKit

/// Everything behind the screens, created once at launch.
@MainActor
final class AppServices: ObservableObject {
    /// Where videos and saved pictures are. Finished downloads are stored relative to this.
    nonisolated static let contentFolder = documents.appendingPathComponent("Content")
    /// The library is next to the videos, so copying this one folder copies everything.
    private nonisolated static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    let settings: AppSettings
    let database: AppDatabase
    let catalog: Catalog
    let streams: StreamFinder
    let intros: IntroDB
    let downloads: DownloadQueue
    let background: BackgroundFetcher
    let keepAlive: KeepAlive
    let content: URL
    /// Streams are kept here while they play, and removed afterwards.
    let streamCache: URL
    private let network = NWPathMonitor()

    init() throws {
        let files = FileManager.default
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Streamify")
        CoreLog.write = { AppLog.write($0) }

        settings = AppSettings()
        let content = Self.contentFolder
        self.content = content
        streamCache = files.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Streams")
        try? files.removeItem(at: streamCache)
        try files.createDirectory(at: content, withIntermediateDirectories: true)

        let database = try AppDatabase.open(
            at: Self.documents.appendingPathComponent("library.sqlite"), movingFrom: support.appendingPathComponent("library.sqlite")
        )
        self.database = database
        let keys = AppSettings.shared
        let catalog = Catalog(database: database, client: TMDBClient(key: { keys.value.tmdbKey }))
        self.catalog = catalog
        let streams = StreamFinder(database: database, catalog: catalog, torrentio: Torrentio(account: { keys.value.debrid }), languages: { keys.value.languages })
        self.streams = streams
        intros = IntroDB(database: database, catalog: catalog)
        let background = BackgroundFetcher(content: content)
        self.background = background
        let downloads = DownloadQueue(
            database: database, content: content,
            link: { streams.link(for: $0.stream, ref: $0.ref, first: $0.url) },
            options: {
                var options = Transfer.Options(keepsWholeFile: true)
                options.connections = keys.value.connections
                return options
            },
            background: background
        )
        self.downloads = downloads
        keepAlive = KeepAlive(downloads: downloads) { await database.settle() }
        background.whenPartEnds { await downloads.partEnded($0, isOnDisk: $1) }

        network.pathUpdateHandler = { path in
            let isOnline = path.status == .satisfied
            Task { await downloads.connectionChanged(isOnline: isOnline) }
        }
    }

    var streamOptions: Transfer.Options {
        var options = Transfer.Options()
        options.connections = settings.connections
        return options
    }

    /// Downloads go on by themselves while the app is away. They have to be handed over before it leaves.
    func willLeaveForeground() {
        let work = UIApplication.shared.beginBackgroundTask()
        Task {
            // While the app is kept running, its own downloader goes on and is faster.
            if !keepAlive.isRunning { await downloads.willLeaveForeground() }
            await database.settle()
            UIApplication.shared.endBackgroundTask(work)
        }
    }

    func didReturnToForeground() {
        Task { await downloads.didReturnToForeground() }
    }

    /// Imports a 1.x library when there is one, then picks up unfinished downloads.
    func start() async {
        do {
            let importer = OldDataImporter(documents: Self.documents, database: database)
            if let report = try await importer.run() {
                AppLog.write("Import: \(report.titles) titles, \(report.progress) progress, \(report.files) files, \(report.downloads) downloads")
                report.skipped.forEach { AppLog.write("Import skipped: \($0)") }
            }
        } catch {
            AppLog.write("Import failed, nothing was changed: \(error)")
        }
        do {
            try await downloads.removeLeftovers()
            try await downloads.start(isInFront: UIApplication.shared.applicationState != .background)
            try await database.removeUnusedTitles(olderThan: Date().addingTimeInterval(-60 * 24 * 3600))
        } catch {
            AppLog.write("Start: \(error)")
        }
        network.start(queue: .global(qos: .utility))
    }
}
