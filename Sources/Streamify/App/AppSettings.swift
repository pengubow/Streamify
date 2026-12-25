import Combine
import Foundation
import StreamifyCore

/// What the person has set up. Keys live in the Keychain, everything else in UserDefaults.
@MainActor
final class AppSettings: ObservableObject {
    private enum Name {
        static let tmdb = "tmdb"
        static let debrid = "debrid"
        static let genres = "genres"
        static let audio = "audioLanguages"
        static let subtitles = "subtitleLanguages"
        static let quality = "quality"
        static let connections = "connections"
        static let showsSubtitles = "showsSubtitles"
        static let isSetUp = "isSetUp"
        static let hasMoved = "movedSettingsFrom1x"
    }

    private let defaults = UserDefaults.standard

    @Published var tmdbKey: String {
        didSet { Keychain.write(tmdbKey, to: Name.tmdb); shareKeys() }
    }
    @Published var debrid: DebridAccount? {
        didSet {
            let text = debrid.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            Keychain.write(text, to: Name.debrid)
            shareKeys()
        }
    }
    @Published var genres: [Genre] {
        didSet { defaults.set(genres.map(\.rawValue), forKey: Name.genres) }
    }
    /// Language codes, most wanted first.
    @Published var audioLanguages: [String] {
        didSet { defaults.set(audioLanguages, forKey: Name.audio); shareKeys() }
    }
    @Published var subtitleLanguages: [String] {
        didSet { defaults.set(subtitleLanguages, forKey: Name.subtitles); shareKeys() }
    }
    /// Remembers whether subtitles were on last time.
    @Published var showsSubtitles: Bool {
        didSet { defaults.set(showsSubtitles, forKey: Name.showsSubtitles) }
    }
    /// Like `1080p`. Nil takes the best one.
    @Published var quality: String? {
        didSet { defaults.set(quality, forKey: Name.quality) }
    }
    @Published var connections: Int {
        didSet { defaults.set(connections, forKey: Name.connections); shareKeys() }
    }
    @Published var isSetUp: Bool {
        didSet { defaults.set(isSetUp, forKey: Name.isSetUp) }
    }

    init() {
        if !defaults.bool(forKey: Name.hasMoved) { Self.moveFrom1x(defaults) }
        tmdbKey = Keychain.read(Name.tmdb) ?? ""
        debrid = Keychain.read(Name.debrid).flatMap { try? JSONDecoder().decode(DebridAccount.self, from: Data($0.utf8)) }
        genres = (defaults.stringArray(forKey: Name.genres) ?? []).compactMap(Genre.init)
        audioLanguages = defaults.stringArray(forKey: Name.audio) ?? []
        subtitleLanguages = defaults.stringArray(forKey: Name.subtitles) ?? []
        showsSubtitles = defaults.bool(forKey: Name.showsSubtitles)
        quality = defaults.string(forKey: Name.quality)
        connections = defaults.object(forKey: Name.connections) as? Int ?? 8
        isSetUp = defaults.bool(forKey: Name.isSetUp)
        shareKeys()
    }

    /// The parts that background work needs, readable from any thread.
    struct Shared: Sendable {
        var tmdbKey = ""
        var debrid: DebridAccount?
        var connections = 8
        /// For sorting streams: audio languages first, then subtitles.
        var languages: [String] = []
    }

    nonisolated static let shared = Locked(Shared())

    private func shareKeys() {
        Self.shared.value = Shared(tmdbKey: tmdbKey, debrid: debrid, connections: connections, languages: audioLanguages + subtitleLanguages)
    }

    /// Copies the settings of 1.x. The old ones are left alone, so going back to 1.x still works.
    private static func moveFrom1x(_ defaults: UserDefaults) {
        func old(_ name: String) -> String {
            (defaults.string(forKey: name) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let keyNames: [DebridService: String] = [
            .realdebrid: "torrentioRealDebridApiKey", .premiumize: "torrentioPremiumizeApiKey", .alldebrid: "torrentioAllDebridApiKey",
            .debridlink: "torrentioDebridLinkApiKey", .easydebrid: "torrentioEasyDebridApiKey", .offcloud: "torrentioOffcloudApiKey",
            .torbox: "torrentioTorBoxApiKey"
        ]
        var isSafe = true
        let tmdb = old("tmdbApiKey")
        if !tmdb.isEmpty { isSafe = Keychain.write(tmdb, to: Name.tmdb) }

        // 1.x started out with Real-Debrid selected.
        let service = DebridService(rawValue: old("torrentioDebridProvider")) ?? .realdebrid
        var key = keyNames[service].map(old) ?? ""
        if service == .putio, !old("torrentioPutioClientId").isEmpty, !old("torrentioPutioToken").isEmpty {
            key = old("torrentioPutioClientId") + "@" + old("torrentioPutioToken")
        }
        if !key.isEmpty, let data = try? JSONEncoder().encode(DebridAccount(service: service, key: key)) {
            isSafe = Keychain.write(String(decoding: data, as: UTF8.self), to: Name.debrid) && isSafe
        }
        guard isSafe else { return AppLog.write("Settings: the Keychain refused the old keys, trying again next time") }

        func list(_ name: String) -> [String] {
            if let list = defaults.stringArray(forKey: name) { return list }
            let text = old(name)
            if let list = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) { return list }
            return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        defaults.set(list("preferredGenres"), forKey: Name.genres)
        // 1.x saved English names, like "German".
        let english = Locale(identifier: "en")
        let codes = Dictionary(Locale.isoLanguageCodes.compactMap { code in
            english.localizedString(forLanguageCode: code).map { ($0.lowercased(), code) }
        }) { first, second in first.count <= second.count ? first : second }
        func languages(_ name: String) -> [String] { list(name).compactMap { codes[$0.lowercased()] } }
        defaults.set(languages("preferredAudioLanguages"), forKey: Name.audio)
        defaults.set(languages("preferredSubtitleLanguages"), forKey: Name.subtitles)
        // 1.x remembered the last subtitle language, and an empty one meant off.
        defaults.set(!old("selectedSubtitleLanguage").isEmpty, forKey: Name.showsSubtitles)
        defaults.set(!tmdb.isEmpty && !key.isEmpty, forKey: Name.isSetUp)
        // The 1.x log can contain full links with a key in them.
        AppLog.clear()
        defaults.set(true, forKey: Name.hasMoved)
    }
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
