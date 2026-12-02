import CUINet
import Foundation

// Placeholder signatures; implemented after the tests.

public struct HTTPHeader: Sendable, Equatable {
    public var name: String
    public var value: String
    public init(name: String, value: String) { self.name = name; self.value = value }
}

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [HTTPHeader] = []
    public var body: Data?
    public var timeout: TimeInterval = 60
    public var maxRedirects: Int = 10
    public init(method: String = "GET", url: URL, body: Data? = nil) { self.method = method; self.url = url; self.body = body }
}

public struct HTTPResponse: Sendable {
    public var status = 0
    public var httpVersion = 0
    public var url: URL?
    public var headers: [HTTPHeader] = []
    public func value(forHeader name: String) -> String? { nil }
    public func values(forHeader name: String) -> [String] { [] }
}

public struct HTTPMetrics: Sendable { public var total: TimeInterval = 0 }

public struct HTTPResult: Sendable {
    public var response: HTTPResponse
    public var body: Data
    public var metrics: HTTPMetrics
}

public struct NetworkError: Error, Sendable {
    public enum Code: Sendable { case timeout, connect }
    public var code: Code
    public var message: String
}

public final class HTTPClient: Sendable {
    public static var version: String { "" }
    public init() {}
    public func data(for request: HTTPRequest) async throws -> HTTPResult { throw NetworkError(code: .connect, message: "") }
    public func stream(for request: HTTPRequest) async throws -> (HTTPResponse, AsyncThrowingStream<Data, Error>) {
        throw NetworkError(code: .connect, message: "")
    }
}
