import Foundation

extension StreamOption {
    /// Best quality first, then the smallest file. Between files of about the same size, a wanted language wins.
    /// Files the debrid service doesn't have yet come last in their quality.
    static func sorted(_ options: [StreamOption], languages: [String]) -> [StreamOption] {
        func place(_ option: StreamOption) -> [Int64] {
            let size = option.size.flatMap { $0 > 0 ? $0 : nil }
            return [
                -Int64(option.quality.flatMap { Int($0.dropLast()) } ?? 0),
                option.isReady ? 0 : 1,
                // Steps of 15 %, so a few megabytes don't outweigh the language.
                size.map { Int64((log(Double($0)) / log(1.15)).rounded(.down)) } ?? .max,
                Int64(option.languages.compactMap(languages.firstIndex).min() ?? languages.count),
                size ?? .max
            ]
        }
        return options.map { (place($0), $0) }.enumerated().sorted { first, second in
            for (left, right) in zip(first.element.0, second.element.0) where left != right { return left < right }
            return first.offset < second.offset
        }.map(\.element.1)
    }

    /// One group for each quality, in the order of the list.
    public static func groups(_ options: [StreamOption]) -> [(quality: String?, options: [StreamOption])] {
        var groups: [(quality: String?, options: [StreamOption])] = []
        for option in options {
            if let index = groups.firstIndex(where: { $0.quality == option.quality }) {
                groups[index].options.append(option)
            } else {
                groups.append((option.quality, [option]))
            }
        }
        return groups
    }
}

/// Finds the languages of a release in its name and in the flags Torrentio adds.
enum ReleaseLanguage {
    static func find(in text: String) -> [String] {
        var found: [String] = []
        func add(_ code: String?) { if let code, !found.contains(code) { found.append(code) } }
        for character in text { add(flag(character).flatMap { regions[$0] }) }
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) { add(words[String(word)]) }
        // English releases usually don't mention it.
        return found.isEmpty ? ["en"] : found
    }

    /// Turns a flag into its two letters, like `DE`.
    private static func flag(_ character: Character) -> String? {
        let letters = character.unicodeScalars.compactMap { scalar -> Character? in
            guard (0x1F1E6...0x1F1FF).contains(scalar.value) else { return nil }
            return UnicodeScalar(scalar.value - 0x1F1E6 + 65).map(Character.init)
        }
        return letters.count == 2 ? String(letters) : nil
    }

    private static let regions = [
        "GB": "en", "US": "en", "DE": "de", "FR": "fr", "ES": "es", "MX": "es", "IT": "it", "PT": "pt", "BR": "pt", "NL": "nl",
        "SE": "sv", "NO": "no", "DK": "da", "FI": "fi", "EE": "et", "LV": "lv", "LT": "lt", "PL": "pl", "CZ": "cs", "SK": "sk",
        "HU": "hu", "RO": "ro", "BG": "bg", "GR": "el", "TR": "tr", "UA": "uk", "RU": "ru", "HR": "hr", "RS": "sr", "SI": "sl",
        "SA": "ar", "IL": "he", "IR": "fa", "IN": "hi", "ID": "id", "MY": "ms", "TH": "th", "VN": "vi", "PH": "tl", "CN": "zh",
        "TW": "zh", "JP": "ja", "KR": "ko"
    ]

    private static let words = [
        "eng": "en", "english": "en", "ger": "de", "deu": "de", "german": "de", "fre": "fr", "fra": "fr", "french": "fr", "truefrench": "fr",
        "vff": "fr", "vostfr": "fr", "spa": "es", "esp": "es", "spanish": "es", "castellano": "es", "latino": "es", "ita": "it", "italian": "it",
        "por": "pt", "portuguese": "pt", "dublado": "pt", "dutch": "nl", "swedish": "sv", "norwegian": "no", "danish": "da", "nordic": "sv",
        "finnish": "fi", "estonian": "et", "latvian": "lv", "lithuanian": "lt", "polish": "pl", "lektor": "pl", "czech": "cs", "slovak": "sk",
        "hungarian": "hu", "romanian": "ro", "bulgarian": "bg", "greek": "el", "turkish": "tr", "ukr": "uk", "ukrainian": "uk", "rus": "ru",
        "russian": "ru", "croatian": "hr", "serbian": "sr", "arabic": "ar", "hebrew": "he", "persian": "fa", "hindi": "hi", "tamil": "ta",
        "telugu": "te", "bengali": "bn", "urdu": "ur", "indonesian": "id", "malay": "ms", "thai": "th", "vietnamese": "vi", "chinese": "zh",
        "mandarin": "zh", "jpn": "ja", "japanese": "ja", "kor": "ko", "korean": "ko"
    ]
}
