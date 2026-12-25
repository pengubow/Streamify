import Foundation

/// A JSON object read field by field, so one odd value never spoils the rest.
/// Several names can be given per field: 1.x used long names at first and short ones later.
struct JSONObject: @unchecked Sendable {
    let raw: [String: Any]

    init?(_ value: Any?) {
        guard let raw = value as? [String: Any] else { return nil }
        self.raw = raw
    }

    static func list(_ value: Any?) -> [JSONObject] {
        (value as? [Any] ?? []).compactMap(JSONObject.init)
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

    func objects(_ keys: String...) -> [JSONObject] {
        for key in keys where raw[key] is [Any] { return JSONObject.list(raw[key]) }
        return []
    }

    func strings(_ keys: String...) -> [String] {
        for key in keys { if let value = raw[key] as? [Any] { return value.compactMap { $0 as? String } } }
        return []
    }
}
