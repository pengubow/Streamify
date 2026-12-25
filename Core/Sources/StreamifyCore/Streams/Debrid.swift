import Foundation

public enum DebridService: String, CaseIterable, Codable, Sendable, Identifiable {
    case torbox
    case realdebrid
    case premiumize
    case alldebrid
    case debridlink
    case easydebrid
    case offcloud
    case putio

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .torbox: return "TorBox"
        case .realdebrid: return "Real-Debrid"
        case .premiumize: return "Premiumize"
        case .alldebrid: return "AllDebrid"
        case .debridlink: return "Debrid-Link"
        case .easydebrid: return "EasyDebrid"
        case .offcloud: return "Offcloud"
        case .putio: return "put.io"
        }
    }

    /// Where the service shows its key.
    public var keyPage: URL {
        switch self {
        case .torbox: return URL(string: "https://torbox.app/settings")!
        case .realdebrid: return URL(string: "https://real-debrid.com/apitoken")!
        case .premiumize: return URL(string: "https://www.premiumize.me/account")!
        case .alldebrid: return URL(string: "https://alldebrid.com/apikeys")!
        case .debridlink: return URL(string: "https://debrid-link.com/webapp/apikey")!
        case .easydebrid: return URL(string: "https://paradise-cloud.com/products/easydebrid")!
        case .offcloud: return URL(string: "https://offcloud.com/#/account")!
        case .putio: return URL(string: "https://app.put.io/settings/account/oauth/apps")!
        }
    }
}

public struct DebridAccount: Hashable, Codable, Sendable {
    public var service: DebridService
    /// For put.io this is `clientId@token`.
    public var key: String

    public init(service: DebridService, key: String) {
        self.service = service
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
