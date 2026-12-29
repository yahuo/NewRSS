import Foundation

@testable import ReaderCore

/// Answers requests from a table keyed by absolute URL. Tests use distinct
/// hosts so they can run in parallel.
final class StubProtocol: URLProtocol, @unchecked Sendable {
  struct Response {
    var status = 200
    var headers: [String: String] = [:]
    var body = ""
    /// Used instead of `body` for binary answers.
    var data: Data?
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var responses: [String: Response] = [:]
  nonisolated(unsafe) private static var seen: [URLRequest] = []

  static func set(_ url: String, _ response: Response) {
    lock.withLock { responses[url] = response }
  }

  static func requests(to url: String) -> [URLRequest] {
    lock.withLock { seen.filter { $0.url?.absoluteString == url } }
  }

  static func fetcher() -> FeedFetcher {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return FeedFetcher(session: URLSession(configuration: configuration))
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    // A body reaches a protocol as a stream; it is put back for the tests to read.
    var request = request
    if let stream = request.httpBodyStream {
      var body = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      stream.open()
      while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
        body.append(buffer, count: count)
      }
      stream.close()
      request.httpBody = body
    }
    let response = Self.lock.withLock {
      Self.seen.append(request)
      let response = Self.responses[url.absoluteString] ?? Response(status: 404)
      if let etag = response.headers["ETag"], request.value(forHTTPHeaderField: "If-None-Match") == etag {
        return Response(status: 304, headers: response.headers)
      }
      return response
    }
    let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)!
    client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: response.data ?? Data(response.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
