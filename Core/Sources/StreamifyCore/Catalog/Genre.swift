import Foundation

/// The genres people can pick for Home. Raw values match what 1.x saved in settings.
public enum Genre: String, CaseIterable, Codable, Sendable, Identifiable {
    case action = "Action"
    case comedy = "Comedy"
    case drama = "Drama"
    case sciFi = "Sci-Fi"
    case horror = "Horror"
    case thriller = "Thriller"
    case romance = "Romance"
    case animation = "Animation"
    case documentary = "Documentary"

    public var id: String { rawValue }

    /// TMDB uses different numbers for shows, and has no show genre for some of these.
    func tmdbId(for kind: TitleKind) -> Int? {
        switch (self, kind) {
        case (.action, .movie): return 28
        case (.action, .show): return 10759
        case (.comedy, _): return 35
        case (.drama, _): return 18
        case (.sciFi, .movie): return 878
        case (.sciFi, .show): return 10765
        case (.horror, .movie): return 27
        case (.thriller, .movie): return 53
        case (.thriller, .show): return 9648
        case (.romance, .movie): return 10749
        case (.animation, _): return 16
        case (.documentary, _): return 99
        case (.horror, .show), (.romance, .show): return nil
        }
    }

    private static let names: [Int: String] = [
        28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy", 80: "Crime", 99: "Documentary", 18: "Drama",
        10751: "Family", 14: "Fantasy", 36: "History", 27: "Horror", 10402: "Music", 9648: "Mystery", 10749: "Romance",
        878: "Sci-Fi", 53: "Thriller", 10752: "War", 37: "Western", 10759: "Action", 10762: "Kids", 10764: "Reality",
        10765: "Sci-Fi", 10766: "Soap", 10767: "Talk", 10768: "War"
    ]

    static func name(_ id: Int) -> String? { names[id] }
}
