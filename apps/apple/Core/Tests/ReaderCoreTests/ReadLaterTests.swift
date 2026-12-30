import Foundation
import Testing

@testable import ReaderCore

/// The Read Later of a NewRSS server, answered by `StubProtocol`.
private struct Server {
  let address: String

  struct Item {
    var id: Int
    var url: String
    var title = ""
    var published: String? = "2026-12-20T08:00:00.000Z"
    var saved = "2026-12-01T08:00:00.000Z"
  }

  var jobs: String { "\(address)/api/read-later/jobs" }

  func item(_ id: Int) -> String { "\(address)/api/read-later/items/\(id)" }

  func page(_ offset: Int) -> String { "\(address)/api/read-later/items?limit=100&offset=\(offset)" }

  /// Lists `items`, newest first as the server does, `size` at a time, and
  /// carries the first `cap` of them in the feed called `name`.
  func hold(_ items: [Item], cap: Int = 50, size: Int = 100, name: String = "read later") {
    for offset in stride(from: 0, through: items.count, by: size) {
      let rows = items.dropFirst(offset).prefix(size).map { item -> [String: Any] in
        [
          "id": item.id, "title": item.title, "sourceUrl": item.url, "articleUrl": "\(address)/articles/\(item.id)",
          "sourcePublishedAt": item.published ?? NSNull(), "refreshedAt": item.saved, "translated": false,
        ]
      }
      let reply: [String: Any] = ["ok": true, "items": rows, "total": items.count, "limit": 100, "offset": offset]
      StubProtocol.set(page(offset), .init(data: try! JSONSerialization.data(withJSONObject: reply)))
    }
    StubProtocol.set(
      "\(address)/api/feeds",
      .init(
        body: """
          {"ok": true, "feeds": [{"name": "plain", "isManaged": false}, {"name": "\(name)", "isManaged": true}]}
          """))
    let entries = items.prefix(cap).map { item in
      """
      <item><title>feed title \(item.id)</title><link>\(address)/articles/\(item.id)</link>
        <guid isPermaLink="false">read-later:\(item.id)</guid><pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
        <description>saved summary</description>
        <content:encoded>&lt;p&gt;saved text \(item.id)&lt;/p&gt;</content:encoded>
        <source>\(HTMLText.escape(item.url))</source></item>
      """
    }
    StubProtocol.set(
      feed(name),
      .init(
        // Like the real one, it changes with every item, also those the feed does not carry.
        headers: ["ETag": "\"\(items.map { String($0.id) }.joined(separator: "-"))\""],
        body: """
          <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel>
          <title>Read Later</title><link>\(address)/</link>\(entries.joined())</channel></rss>
          """))
  }

  func feed(_ name: String = "read later") -> String {
    "\(address)/feeds/\(name.replacingOccurrences(of: " ", with: "%20")).xml"
  }

  func answer(job: String, _ status: String, error: String? = nil) {
    let reply: [String: Any] = ["jobId": job, "status": status, "error": error ?? NSNull()]
    let data = try! JSONSerialization.data(withJSONObject: reply)
    StubProtocol.set(jobs, .init(status: 202, data: data))
    StubProtocol.set("\(jobs)/\(job.replacingOccurrences(of: " ", with: "%20"))", .init(data: data))
  }
}

@Suite @MainActor struct ReadLaterTests {
  /// A store subscribed to the feed fixture, which is served by the server's host.
  private func store(_ server: Server) async throws -> ReaderStore {
    StubProtocol.set("\(server.address)/feed.xml", .init(body: Fixtures.rss))
    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    store.pollInterval = .milliseconds(5)
    try await store.addFeed("\(server.address)/feed.xml")
    return store
  }

  private func wait(for condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
      try #require(Date() < deadline, "timed out")
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test func savedRowsGoByNegativeIDs() throws {
    let db = try Database(path: ":memory:")
    func saved(_ id: Int64, daysAgo: Double) -> SavedItem {
      SavedItem(
        id: id, url: "https://e.example/\(id)", site: "e.example", title: "saved \(id)", summary: "",
        contentHTML: "<p>\(id)</p>", publishedAt: Date().addingTimeInterval(-86_400 * daysAgo))
    }
    try db.replaceSaved([saved(7, daysAgo: 2), saved(9, daysAgo: 1)])
    let rows = try db.entries(scope: .starred, unreadOnly: true)
    #expect(rows.map(\.id) == [-9, -7])
    #expect(rows.allSatisfy { $0.isSaved && $0.isRead && $0.feedTitle == "e.example" })
    #expect(try db.contentHTML(entryID: -7) == "<p>7</p>")
    #expect(try db.saved() == ["https://e.example/7": 7, "https://e.example/9": 9])
    #expect(try db.entries(scope: .all, unreadOnly: false).isEmpty)

    // Every reading of the server replaces what was there.
    try db.replaceSaved([saved(9, daysAgo: 1)])
    #expect(try db.entries(scope: .starred, unreadOnly: false).map(\.id) == [-9])
    try db.forgetSaved(id: 9)
    #expect(try db.saved().isEmpty)
  }

  @Test func starringNeedsAServer() async throws {
    let store = try await store(Server(address: "http://none.test:8787"))
    await store.star(store.entries[0])
    #expect(store.errorMessage == "先在设置里填写 NewRSS 服务器地址")
    #expect(!store.isStarred(store.entries[0]))
    await store.syncSaved()
    #expect(store.syncError == nil)
  }

  @Test func readLaterIsTakenOver() async throws {
    let server = Server(address: "http://taken.test:8787")
    server.hold(
      [
        .init(id: 5, url: "https://example.com/first", title: "listed title"),
        .init(id: 4, url: "https://other.example/a?x=1&y=2", published: nil),
        .init(id: 3, url: "https://old.example/beyond", title: "beyond the feed", published: "2026-11-01T00:00:00Z"),
        .init(id: 2, url: "mailto:someone@example.com", title: "not a page"),
      ], cap: 2, size: 3)
    let store = try await store(server)
    try await store.setServer(" taken.test:8787/ ")
    #expect(store.server == server.address)
    #expect(store.syncError == nil)
    #expect(store.starredCount == 3)

    // The entry of the feed is marked through its address.
    #expect(store.entries.map(store.isStarred) == [true, false])

    store.show(.starred)
    #expect(store.scopeTitle == "收藏")
    #expect(store.entries.map(\.id) == [-5, -4, -3])
    #expect(store.entries.map(\.title) == ["listed title", "feed title 4", "beyond the feed"])
    #expect(store.entries.map(\.feedTitle) == ["example.com", "other.example", "old.example"])
    #expect(store.entries[0].summary == "saved summary")
    // An article without a date of its own goes by the day it was saved.
    #expect(store.entries[1].publishedAt == FeedParser.date(from: "2026-12-01T08:00:00.000Z"))
    #expect(store.contentHTML(for: store.entries[1]) == "<p>saved text 4</p>")
    #expect(
      store.contentHTML(for: store.entries[2])
        == "<p><a href=\"http://taken.test:8787/articles/3\">在 NewRSS 上阅读全文</a></p>")

    // The list survives a relaunch and is not filtered by the unread switch.
    store.setRead(-5, false)
    store.markAllRead()
    #expect(store.entries.count == 3)
    #expect(store.totalUnread == 2)
  }

  @Test func starringSavesToReadLater() async throws {
    let server = Server(address: "http://saving.test:8787")
    server.hold([])
    server.answer(job: "job 1", "running")
    let store = try await store(server)
    try await store.setServer(server.address)
    let entry = store.entries[0]

    let starring = Task { await store.star(entry) }
    try await wait { !StubProtocol.requests(to: "\(server.jobs)/job%201").isEmpty }
    #expect(store.isStarred(entry))
    #expect(store.starredCount == 0)
    let request = try #require(StubProtocol.requests(to: server.jobs).last)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(try JSONDecoder().decode([String: String].self, from: #require(request.httpBody)) == ["url": "https://example.com/first"])

    server.hold([.init(id: 8, url: "https://example.com/first")])
    server.answer(job: "job 1", "done")
    await starring.value
    #expect(store.errorMessage == nil)
    #expect(store.starredCount == 1)
    #expect(store.isStarred(entry))

    // Asking again changes nothing.
    await store.star(entry)
    #expect(StubProtocol.requests(to: server.jobs).count == 1)
  }

  @Test func anArticleTheServerCannotFetch() async throws {
    let server = Server(address: "http://failing.test:8787")
    server.hold([])
    server.answer(job: "j", "failed", error: "readability failed to extract article content")
    let store = try await store(server)
    try await store.setServer(server.address)
    await store.star(store.entries[0])
    #expect(store.errorMessage == "收藏失败：readability failed to extract article content")
    #expect(!store.isStarred(store.entries[0]))

    // A server that refuses the request.
    store.errorMessage = nil
    StubProtocol.set(server.jobs, .init(status: 429))
    await store.star(store.entries[1])
    #expect(store.errorMessage == "收藏失败：服务器返回 429")
    #expect(!store.isStarred(store.entries[1]))
  }

  @Test func unstarringDeletesFromReadLater() async throws {
    let server = Server(address: "http://deleting.test:8787")
    server.hold([.init(id: 8, url: "https://example.com/first"), .init(id: 6, url: "https://example.com/second")])
    let store = try await store(server)
    try await store.setServer(server.address)
    let first = store.entries[0]

    StubProtocol.set(server.item(8), .init(status: 500))
    await store.unstar(first)
    #expect(store.errorMessage == "服务器返回 500")
    #expect(store.isStarred(first))

    store.errorMessage = nil
    StubProtocol.set(server.item(8), .init(body: #"{"ok": true, "deleted": true}"#))
    await store.unstar(first)
    #expect(StubProtocol.requests(to: server.item(8)).last?.httpMethod == "DELETE")
    #expect(store.errorMessage == nil)
    #expect(!store.isStarred(first))

    // Another device deleted the second one already: the server answers 404.
    store.show(.starred)
    #expect(store.entries.map(\.id) == [-6])
    await store.unstar(store.entries[0])
    #expect(store.errorMessage == nil)
    #expect(store.entries.isEmpty)
    #expect(store.starredCount == 0)
  }

  @Test func aServerThatCannotBeRead() async throws {
    let server = Server(address: "http://down.test:8787")
    server.hold([.init(id: 1, url: "https://example.com/first")])
    let store = try await store(server)
    try await store.setServer(server.address)
    #expect(store.starredCount == 1)

    // What was read before stays.
    server.hold([.init(id: 2, url: "https://example.com/second"), .init(id: 1, url: "https://example.com/first")])
    StubProtocol.set(server.page(0), .init(status: 502))
    await store.refreshAll()
    #expect(store.syncError == "读不到 Read Later：服务器返回 502")
    #expect(store.starredCount == 1)

    StubProtocol.set(server.page(0), .init(body: "<html>"))
    await store.syncSaved()
    #expect(store.syncError == "读不到 Read Later：服务器的回复无效")

    server.hold([])
    await store.syncSaved()
    #expect(store.syncError == nil)
    #expect(store.starredCount == 0)
  }

  @Test func readOnlyWhenItChanged() async throws {
    let server = Server(address: "http://etag.test:8787")
    let one = Server.Item(id: 1, url: "https://example.com/first")
    let two = Server.Item(id: 2, url: "https://example.com/elsewhere")
    server.hold([one])
    let store = try await store(server)
    try await store.setServer(server.address)
    func counts() -> [Int] {
      [server.feed(), server.page(0), "\(server.address)/api/feeds"].map { StubProtocol.requests(to: $0).count }
    }
    #expect(counts() == [1, 1, 1])
    await store.syncSaved()
    #expect(counts() == [2, 1, 1])
    #expect(store.starredCount == 1)

    // A list that could not be read is asked for again.
    server.hold([two, one])
    StubProtocol.set(server.page(0), .init(status: 502))
    await store.syncSaved()
    #expect(store.syncError != nil)
    server.hold([two, one])
    await store.syncSaved()
    #expect(store.starredCount == 2)
    #expect(counts() == [4, 3, 1])

    // An unchanged feed also ends an error.
    StubProtocol.set(server.feed(), .init(status: 502))
    await store.syncSaved()
    #expect(store.syncError != nil)
    server.hold([two, one])
    await store.syncSaved()
    #expect(store.syncError == nil)
    #expect(counts() == [6, 3, 1])

    // The feed was given another name.
    StubProtocol.set(server.feed(), .init(status: 404))
    server.hold([two, one], name: "later")
    await store.syncSaved()
    #expect(counts() == [7, 4, 2])
    await store.syncSaved()
    #expect(counts() == [7, 4, 2])
    #expect(StubProtocol.requests(to: server.feed("later")).count == 2)

    // The same server set anew after none has to be read in full.
    try await store.setServer("")
    try await store.setServer(server.address)
    #expect(store.starredCount == 2)
  }

  @Test func serverAddress() async throws {
    let server = Server(address: "http://first.test:8787")
    server.hold([.init(id: 1, url: "https://example.com/first")])
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let store = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })

    for invalid in ["ftp://first.test", "first test"] {
      await #expect(throws: ReaderError.invalidURL) { try await store.setServer(invalid) }
    }
    #expect(store.server.isEmpty)

    try await store.setServer("http://first.test:8787//")
    #expect(store.server == "http://first.test:8787")
    #expect(store.starredCount == 1)

    // The address and the list are kept across launches.
    let reopened = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(reopened.server == "http://first.test:8787")
    #expect(reopened.starredCount == 1)

    // Another server has another list; none has none.
    try await reopened.setServer("https://second.test")
    #expect(reopened.server == "https://second.test")
    #expect(reopened.starredCount == 0)
    #expect(reopened.syncError == "读不到 Read Later：服务器返回 404")
    try await reopened.setServer("")
    #expect(reopened.server.isEmpty)
    #expect(reopened.syncError == nil)
  }
}
