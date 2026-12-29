import Foundation

/// An article in the Read Later of a NewRSS server.
struct SavedItem: Sendable {
  /// The server's id of the article.
  var id: Int64
  /// Where the article was published.
  var url: String
  var site: String
  var title: String
  var author: String?
  var summary: String
  var contentHTML: String
  var imageURL: String?
  var publishedAt: Date
}

/// What a server's Read Later held when it was read.
struct SavedList: Sendable {
  var items: [SavedItem]
  /// The address of its feed, and the ETag that came with it; empty for none.
  var feed: String
  var etag: String
}

/// The Read Later of a NewRSS server. The starred articles live there, so
/// every device sees the same list.
extension FeedFetcher {
  /// What the server's Read Later holds, or nil when its feed did not change
  /// since `etag`. The list names every item; their text is in the feed, which
  /// carries only the newest ones. The feed is read first: what is saved in
  /// between changes its ETag and is seen the next time.
  func readLater(server: String, feed known: String, etag: String) async throws -> SavedList? {
    var address = known
    var fetched: FetchedFeed?
    if !known.isEmpty {
      do {
        fetched = try await refresh(url: known, etag: etag.isEmpty ? nil : etag, lastModified: nil)
        if fetched == nil { return nil }
      } catch ReaderError.http(404) {
        // The feed goes by another name now.
      }
    }
    if fetched == nil {
      address = ""
      let feeds: FeedList = try await call("GET", "\(server)/api/feeds")
      if let name = feeds.feeds.first(where: { $0.isManaged == true })?.name,
        let path = name.addingPercentEncoding(withAllowedCharacters: Self.unreserved)
      {
        address = "\(server)/feeds/\(path).xml"
        fetched = try await refresh(url: address, etag: nil, lastModified: nil)
      }
    }
    var texts: [String: ParsedItem] = [:]
    for item in fetched?.feed.items ?? [] {
      if let url = item.url, texts[url] == nil { texts[url] = item }
    }

    var listed: [Listing.Item] = []
    while true {
      let page: Listing = try await call("GET", "\(server)/api/read-later/items?limit=100&offset=\(listed.count)")
      listed += page.items
      if page.items.isEmpty || listed.count >= page.total { break }
    }

    let items = listed.compactMap { item -> SavedItem? in
      guard item.id > 0, let url = item.sourceUrl, Self.isWeb(url) else { return nil }
      let text = texts[url]
      let title = [item.title, text?.title].compactMap { $0 }.first { !$0.isEmpty }
      let date = [item.sourcePublishedAt, item.refreshedAt].compactMap { $0 }.first { !$0.isEmpty }
      // An item the feed no longer carries is read on the server.
      let link = "<p><a href=\"\(HTMLText.escape(server))/articles/\(item.id)\">在 NewRSS 上阅读全文</a></p>"
      return SavedItem(
        id: item.id, url: url, site: URL(string: url)?.host ?? "", title: title ?? url, author: text?.author,
        summary: text?.summary ?? "", contentHTML: text.map(\.contentHTML).flatMap { $0.isEmpty ? nil : $0 } ?? link,
        imageURL: text?.imageURL, publishedAt: date.flatMap(FeedParser.date(from:)) ?? Date())
    }
    return SavedList(items: items, feed: address, etag: fetched?.etag ?? "")
  }

  /// Asks the server to fetch an article into its Read Later and returns the
  /// job that does it.
  func save(_ url: String, server: String) async throws -> String {
    let job: Job = try await call("POST", "\(server)/api/read-later/jobs", body: ["url": url])
    guard let id = job.jobId else { throw ReaderError.badReply }
    return id
  }

  /// How a job is doing: nil while it runs, then what it failed with, or an
  /// empty text when the article is saved.
  func outcome(ofJob id: String, server: String) async throws -> String? {
    guard let path = id.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else {
      throw ReaderError.badReply
    }
    let job: Job = try await call("GET", "\(server)/api/read-later/jobs/\(path)")
    switch job.status {
    case "done": return ""
    case "failed": return job.error.flatMap { $0.isEmpty ? nil : $0 } ?? "服务器没有说明原因"
    default: return nil
    }
  }

  /// Deletes an article from the server's Read Later.
  func forget(_ id: Int64, server: String) async throws {
    do {
      let _: Empty = try await call("DELETE", "\(server)/api/read-later/items/\(id)")
    } catch ReaderError.http(404) {
      // Another device deleted it already.
    }
  }

  private static let unreserved = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

  private func call<Reply: Decodable>(_ method: String, _ address: String, body: [String: String]? = nil) async throws
    -> Reply
  {
    guard let url = URL(string: address) else { throw ReaderError.invalidURL }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(body)
    }
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw ReaderError.badReply }
    guard (200..<300).contains(http.statusCode) else { throw ReaderError.http(http.statusCode) }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw ReaderError.badReply }
    return reply
  }
}

private struct Listing: Decodable {
  struct Item: Decodable {
    let id: Int64
    let title: String?
    let sourceUrl: String?
    let sourcePublishedAt: String?
    let refreshedAt: String?
  }

  let items: [Item]
  let total: Int
}

private struct FeedList: Decodable {
  struct Feed: Decodable {
    let name: String
    let isManaged: Bool?
  }

  let feeds: [Feed]
}

private struct Job: Decodable {
  let jobId: String?
  let status: String?
  let error: String?
}

private struct Empty: Decodable {}
