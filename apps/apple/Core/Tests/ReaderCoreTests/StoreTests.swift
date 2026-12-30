import Foundation
import Testing

@testable import ReaderCore

@Suite struct StoreTests {
  private func item(_ guid: String, title: String = "t", daysAgo: Double = 1) -> ParsedItem {
    ParsedItem(
      guid: guid, title: title, url: "https://e.example/\(guid)", contentHTML: "<p>\(title)</p>", summary: title,
      publishedAt: Date().addingTimeInterval(-86_400 * daysAgo))
  }

  @Test func upsertKeepsReadStateAndDate() throws {
    let db = try Database(path: ":memory:")
    let id = try #require(try db.insertFeed(url: "https://a.example/feed", title: "A", siteURL: nil, folder: ""))
    #expect(try db.insertFeed(url: "https://a.example/feed", title: "A", siteURL: nil, folder: "") == nil)

    try db.upsert([item("1", daysAgo: 2), item("2", daysAgo: 1)], feedID: id)
    let before = try db.entries(scope: .all, unreadOnly: true)
    #expect(before.map(\.title) == ["t", "t"])
    #expect(before.first?.url == "https://e.example/2")
    try db.setRead(entryID: before[0].id, read: true)

    try db.upsert([item("2", title: "edited", daysAgo: 0), item("3", daysAgo: 0.5)], feedID: id)
    let after = try db.entries(scope: .feed(id), unreadOnly: false)
    #expect(after.count == 3)
    let edited = try #require(after.first { $0.id == before[0].id })
    #expect(edited.title == "edited")
    #expect(edited.isRead)
    #expect(edited.publishedAt == before[0].publishedAt)
    #expect(try db.contentHTML(entryID: edited.id) == "<p>edited</p>")
    #expect(try db.feeds().first?.unreadCount == 2)
  }

  @Test func futureDatesAreClampedAndMissingDatesUseNow() throws {
    let db = try Database(path: ":memory:")
    let id = try #require(try db.insertFeed(url: "https://a.example/feed", title: "A", siteURL: nil, folder: ""))
    var undated = item("undated")
    undated.publishedAt = nil
    try db.upsert([item("future", daysAgo: -30), undated], feedID: id)
    for entry in try db.entries(scope: .all, unreadOnly: false) {
      #expect(abs(entry.publishedAt.timeIntervalSinceNow) < 5)
    }
  }

  @Test func scopesAndCascade() throws {
    let db = try Database(path: ":memory:")
    let a = try #require(try db.insertFeed(url: "https://a.example/feed", title: "A", siteURL: nil, folder: "News"))
    let b = try #require(try db.insertFeed(url: "https://b.example/feed", title: "B", siteURL: nil, folder: ""))
    try db.upsert([item("a1"), item("a2")], feedID: a)
    try db.upsert([item("b1")], feedID: b)

    #expect(try db.entries(scope: .all, unreadOnly: true).count == 3)
    #expect(try db.entries(scope: .folder("News"), unreadOnly: true).count == 2)
    #expect(try db.entries(scope: .feed(b), unreadOnly: true).first?.feedTitle == "B")

    try db.markAllRead(scope: .folder("News"))
    #expect(try db.entries(scope: .all, unreadOnly: true).map(\.feedID) == [b])

    try db.renameFolder("News", to: "World")
    #expect(try db.feeds().first { $0.id == a }?.folder == "World")

    try db.deleteFeed(id: a)
    #expect(try db.entries(scope: .all, unreadOnly: false).count == 1)
  }

  @Test @MainActor func subscribeReadAndRefresh() async throws {
    let url = "https://store.test/feed.xml"
    StubProtocol.set(url, .init(headers: ["ETag": "\"v1\""], body: Fixtures.rss))
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed(url, folder: "Blogs")
    let feed = try #require(store.feeds.first)
    #expect(feed.title == "Example & Blog")
    #expect(feed.unreadCount == 2)
    #expect(store.scope == .feed(feed.id))
    #expect(store.folders == ["Blogs"])
    #expect(store.entries.map(\.title) == ["First post", "Second"])
    await #expect(throws: ReaderError.alreadySubscribed) { try await store.addFeed(url) }

    // Reading keeps the entry in the snapshot, also across a refresh.
    let first = store.entries[0]
    store.setRead(first.id, true)
    #expect(store.totalUnread == 1)
    #expect(store.contentHTML(for: first).contains("<em>text</em>"))

    StubProtocol.set(url, .init(status: 304))
    await store.refreshAll()
    #expect(StubProtocol.requests(to: url).last?.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
    #expect(store.entries.map(\.isRead) == [true, false])
    #expect(store.feeds.first?.lastError == nil)

    StubProtocol.set(url, .init(status: 500))
    await store.refreshAll()
    #expect(store.feeds.first?.lastError == "服务器返回 500")
    #expect(store.entries.count == 2)

    // Leaving and re-entering the scope drops read entries from the unread list.
    store.show(.all)
    #expect(store.entries.map(\.title) == ["Second"])
    store.setUnreadOnly(false)
    #expect(store.entries.count == 2)

    // Read state survives a relaunch.
    let reopened = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher())
    #expect(reopened.totalUnread == 1)
    #expect(reopened.entries.map(\.title) == ["Second"])

    reopened.markAllRead()
    #expect(reopened.totalUnread == 0)
    await reopened.delete(try #require(reopened.feeds.first))
    #expect(reopened.feeds.isEmpty)
    #expect(reopened.entries.isEmpty)
  }

  @Test @MainActor func opmlImportThenRefresh() async throws {
    StubProtocol.set("https://top.example/feed", .init(body: Fixtures.atom))
    StubProtocol.set("https://inner.example/rss", .init(body: Fixtures.rss))
    StubProtocol.set(
      "https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv", .init(body: Fixtures.youtube))

    let store = try ReaderStore(databasePath: ":memory:", fetcher: StubProtocol.fetcher())
    #expect(try await store.importOPML(Data(Fixtures.opml.utf8)) == 3)
    #expect(try await store.importOPML(Data(Fixtures.opml.utf8)) == 0)
    #expect(store.folders == ["Tech & News", "Videos"])

    await store.refreshAll()
    #expect(store.totalUnread == 6)
    #expect(store.unreadCount(inFolder: "Videos") == 2)
    #expect(store.feeds.first { $0.folder == "Videos" }?.isYouTube == true)
    // Titles from the OPML file are kept.
    #expect(store.feeds.map(\.title).sorted() == ["Channel", "Inner", "Top"])

    store.show(.folder("Videos"))
    #expect(store.entries.first?.videoID == "dQw4w9WgXcQ")
    #expect(OPML.parse(store.exportOPML()).count == 3)
  }

  @Test @MainActor func addingAnOPMLAddressSubscribesToItsFeeds() async throws {
    StubProtocol.set("https://lists.example/opml.xml", .init(body: Fixtures.opml))
    StubProtocol.set("https://top.example/feed", .init(body: Fixtures.atom))
    StubProtocol.set("https://inner.example/rss", .init(body: Fixtures.rss))
    StubProtocol.set(
      "https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv", .init(body: Fixtures.youtube))

    let store = try ReaderStore(databasePath: ":memory:", fetcher: StubProtocol.fetcher())
    try await store.addFeed("lists.example/opml.xml", folder: "Imported")
    // Folders of the list win; feeds outside any folder go to the chosen one.
    #expect(store.folders == ["Imported", "Tech & News", "Videos"])
    #expect(store.scope == .all)

    while store.totalUnread < 6 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.entries.count == 6)
    await #expect(throws: ReaderError.alreadySubscribed) { try await store.addFeed("lists.example/opml.xml") }
  }
}
