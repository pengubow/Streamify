import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPReply: Sendable {
    public let status: Int
    public let data: Data
    public let url: URL?

    public init(status: Int, data: Data, url: URL? = nil) {
        self.status = status
        self.data = data
        self.url = url
    }

    public var isOK: Bool { (200..<300).contains(status) }
}

/// Fetches a request. Swapped out in tests.
public typealias Fetch = @Sendable (URLRequest) async throws -> HTTPReply

public enum Networking {
    public static let fetch: Fetch = { request in
        let (data, response) = try await session.data(for: request)
        return HTTPReply(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data, url: response.url)
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }()
}

/// Writes to the app's log. Set once at launch.
public enum CoreLog {
    nonisolated(unsafe) public static var write: @Sendable (String) -> Void = { _ in }
}
