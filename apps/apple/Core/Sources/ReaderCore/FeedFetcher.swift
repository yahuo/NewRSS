import Foundation

public struct FetchedFeed: Sendable {
  public var url: String
  public var feed: ParsedFeed
  public var etag: String?
  public var lastModified: String?
}

/// What an address the user typed turned out to be.
public enum Subscription: Sendable {
  case feed(FetchedFeed)
  /// An OPML subscription list instead of a single feed.
  case list([OPMLFeed])
}

public struct FeedFetcher: Sendable {
  public static let userAgent = "NewRSS/1.0"

  let session: URLSession

  public init(session: URLSession? = nil) {
    if let session {
      self.session = session
    } else {
      let configuration = URLSessionConfiguration.default
      configuration.timeoutIntervalForRequest = 30
      // Conditional requests are made by hand so a 304 reaches the caller.
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.urlCache = nil
      self.session = URLSession(configuration: configuration)
    }
  }

  /// Resolves what the user typed (feed URL, site URL, YouTube channel, handle,
  /// playlist or the address of an OPML list) and downloads it.
  public func subscribe(_ input: String) async throws -> Subscription {
    var url = try Self.normalize(input)
    if let direct = YouTube.feedURL(for: url) { url = direct }

    let (data, response) = try await get(url)
    if let feed = try? FeedParser.parse(data) {
      return .feed(Self.fetched(url, feed, response))
    }
    let list = OPML.parse(data)
    if !list.isEmpty { return .list(list) }
    let html = String(decoding: data, as: UTF8.self)
    guard let found = Self.discoverFeedURL(html: html, base: response.url ?? url) else {
      throw ReaderError.noFeedFound
    }
    let (feedData, feedResponse) = try await get(found)
    return .feed(Self.fetched(found, try FeedParser.parse(feedData), feedResponse))
  }

  /// Returns nil when the server answers 304.
  public func refresh(url: String, etag: String?, lastModified: String?) async throws -> FetchedFeed? {
    guard let target = URL(string: url) else { throw ReaderError.invalidURL }
    var request = Self.request(target)
    if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
    if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw ReaderError.notAFeed }
    if http.statusCode == 304 { return nil }
    guard (200..<300).contains(http.statusCode) else { throw ReaderError.http(http.statusCode) }
    return Self.fetched(target, try FeedParser.parse(data), http)
  }

  /// The feed's logo as a small PNG: the channel picture for YouTube, otherwise
  /// the icon of the site the feed belongs to. Returns nil when there is none
  /// and throws when the site could not be reached, so it can be tried again.
  public func icon(feedURL: String, siteURL: String?) async throws -> Data? {
    guard let page = SiteIcon.page(feedURL: feedURL, siteURL: siteURL) else { return nil }
    var unreachable: URLError?
    // A site that refuses its front page to feed readers may still serve /favicon.ico.
    var html = ""
    var base = page
    do {
      let (data, response) = try await get(page)
      html = String(decoding: data, as: UTF8.self)
      base = response.url ?? page
    } catch let error as URLError {
      unreachable = error
    } catch {}
    for url in SiteIcon.candidates(html: html, page: base) {
      do {
        if let icon = SiteIcon.thumbnail(try await get(url).0) { return icon }
      } catch let error as URLError {
        unreachable = error
      } catch {}
    }
    if let unreachable { throw unreachable }
    return nil
  }

  static func normalize(_ input: String) throws -> URL {
    var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("@") {
      text = "https://www.youtube.com/" + text
    } else if text.lowercased().hasPrefix("feed://") {
      text = "http://" + text.dropFirst(7)
    } else if text.lowercased().hasPrefix("feed:") {
      text = String(text.dropFirst(5))
    }
    if !text.contains("://") { text = "https://" + text }
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      url.host?.isEmpty == false
    else { throw ReaderError.invalidURL }
    return url
  }

  /// Whether the text is an http or https address.
  static func isWeb(_ text: String) -> Bool {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
    return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
  }

  static func discoverFeedURL(html: String, base: URL) -> URL? {
    if YouTube.isHost(base.host), let url = YouTube.feedURL(inChannelPage: html) {
      return url
    }
    for match in html.matches(of: /<link\b[^>]*>/.ignoresCase()) {
      let tag = String(match.output)
      guard let rel = HTMLText.attribute("rel", in: tag)?.lowercased(),
        rel.split(separator: " ").contains("alternate"),
        let type = HTMLText.attribute("type", in: tag)?.lowercased(),
        type.contains("rss") || type.contains("atom"),
        let href = HTMLText.attribute("href", in: tag),
        let url = URL(string: href, relativeTo: base)
      else { continue }
      return url.absoluteURL
    }
    return nil
  }

  private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await session.data(for: Self.request(url))
    guard let http = response as? HTTPURLResponse else { throw ReaderError.notAFeed }
    guard (200..<300).contains(http.statusCode) else { throw ReaderError.http(http.statusCode) }
    return (data, http)
  }

  private static func request(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(
      "application/atom+xml, application/rss+xml, application/xml;q=0.9, text/html;q=0.8, */*;q=0.5",
      forHTTPHeaderField: "Accept")
    return request
  }

  private static func fetched(_ url: URL, _ feed: ParsedFeed, _ response: HTTPURLResponse) -> FetchedFeed {
    FetchedFeed(
      url: url.absoluteString, feed: feed, etag: response.value(forHTTPHeaderField: "ETag"),
      lastModified: response.value(forHTTPHeaderField: "Last-Modified"))
  }
}
