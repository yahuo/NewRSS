import Foundation

@testable import ReaderCore

/// Answers requests from a table keyed by absolute URL, or an optional per-host handler.
/// Tests use distinct hosts so they can run in parallel.
final class StubProtocol: URLProtocol, @unchecked Sendable {
  struct Response: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = ""
    /// Used instead of `body` for binary answers.
    var data: Data?
    /// Used to simulate transport errors such as connection failure.
    var error: (any Error)?
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var responses: [String: Response] = [:]
  nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) -> Response] = [:]
  nonisolated(unsafe) private static var seen: [URLRequest] = []

  static func set(_ url: String, _ response: Response) {
    lock.withLock { responses[url] = response }
  }

  static func handle(host: String, _ handler: @escaping @Sendable (URLRequest) -> Response) {
    lock.withLock { handlers[host] = handler }
  }

  static func requests(to url: String) -> [URLRequest] {
    lock.withLock { seen.filter { $0.url?.absoluteString == url } }
  }

  static func requests(host: String) -> [URLRequest] {
    lock.withLock { seen.filter { $0.url?.host == host } }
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

    let handler: (@Sendable (URLRequest) -> Response)? = Self.lock.withLock {
      Self.seen.append(request)
      return url.host.flatMap { Self.handlers[$0] }
    }

    let deliver: @Sendable (Response) -> Void = { [weak self] response in
      guard let self else { return }
      if let error = response.error {
        self.client?.urlProtocol(self, didFailWithError: error)
        return
      }
      let http = HTTPURLResponse(
        url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)!
      self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
      self.client?.urlProtocol(self, didLoad: response.data ?? Data(response.body.utf8))
      self.client?.urlProtocolDidFinishLoading(self)
    }

    if let handler {
      let capturedRequest = request
      DispatchQueue.global().async {
        deliver(handler(capturedRequest))
      }
    } else {
      let response = Self.lock.withLock {
        let response = Self.responses[url.absoluteString] ?? Response(status: 404)
        if let etag = response.headers["ETag"], request.value(forHTTPHeaderField: "If-None-Match") == etag {
          return Response(status: 304, headers: response.headers)
        }
        return response
      }
      deliver(response)
    }
  }
}
