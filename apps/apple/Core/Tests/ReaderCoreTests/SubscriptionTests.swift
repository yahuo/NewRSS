import Foundation
import Testing

@testable import ReaderCore

@Suite struct SubscriptionTests {
  @Test func youtubeURLs() {
    let feed = "https://www.youtube.com/feeds/videos.xml"
    #expect(YouTube.isFeedURL("\(feed)?channel_id=UCabcdefghijklmnopqrstuv"))
    #expect(!YouTube.isFeedURL("https://example.com/feeds/videos.xml"))
    #expect(
      YouTube.feedURL(for: URL(string: "https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv/videos")!)?
        .absoluteString == "\(feed)?channel_id=UCabcdefghijklmnopqrstuv")
    #expect(
      YouTube.feedURL(for: URL(string: "https://youtube.com/playlist?list=PL123abc")!)?.absoluteString
        == "\(feed)?playlist_id=PL123abc")
    #expect(YouTube.feedURL(for: URL(string: "https://www.youtube.com/@handle")!) == nil)
    #expect(YouTube.feedURL(for: URL(string: "https://example.com/channel/UCabcdefghijklmnopqrstuv")!) == nil)
    #expect(
      YouTube.feedURL(inChannelPage: Fixtures.channelPage)?.absoluteString
        == "\(feed)?channel_id=UCabcdefghijklmnopqrstuv")
    #expect(
      YouTube.feedURL(inChannelPage: "{\"channelId\":\"UCzzzzzzzzzzzzzzzzzzzzzz\",\"externalId\":\"UCabcdefghijklmnopqrstuv\"}")?
        .absoluteString == "\(feed)?channel_id=UCabcdefghijklmnopqrstuv")
    #expect(YouTube.videoID(fromWatchURL: "https://www.youtube.com/watch?v=abc123&t=5") == "abc123")
    #expect(YouTube.videoID(fromWatchURL: "https://example.com/watch?v=abc123") == nil)
  }

  @Test func normalize() throws {
    #expect(try FeedFetcher.normalize(" example.com/feed ").absoluteString == "https://example.com/feed")
    #expect(try FeedFetcher.normalize("@handle").absoluteString == "https://www.youtube.com/@handle")
    #expect(try FeedFetcher.normalize("feed://example.com/rss").absoluteString == "http://example.com/rss")
    #expect(try FeedFetcher.normalize("feed:https://example.com/rss").absoluteString == "https://example.com/rss")
    #expect(try FeedFetcher.normalize("http://example.com/rss").absoluteString == "http://example.com/rss")
    #expect(throws: ReaderError.invalidURL) { try FeedFetcher.normalize("ftp://example.com/rss") }
    #expect(throws: ReaderError.invalidURL) { try FeedFetcher.normalize("  ") }
  }

  @Test func discovery() {
    let html = """
      <html><head>
      <link rel="stylesheet" href="/a.css">
      <link rel="alternate" type="application/json" href="/feed.json">
      <LINK href='/blog/atom.xml' type='application/atom+xml' rel='alternate'>
      </head></html>
      """
    #expect(
      FeedFetcher.discoverFeedURL(html: html, base: URL(string: "https://site.example/blog/post")!)?.absoluteString
        == "https://site.example/blog/atom.xml")
    #expect(FeedFetcher.discoverFeedURL(html: "<html></html>", base: URL(string: "https://site.example/")!) == nil)
  }

  @Test func subscribeBySiteURL() async throws {
    StubProtocol.set(
      "https://discover.test/", .init(body: "<html><head><link rel=\"alternate\" type=\"application/rss+xml\" href=\"/feed.xml\"></head></html>"))
    StubProtocol.set("https://discover.test/feed.xml", .init(headers: ["ETag": "\"v1\""], body: Fixtures.rss))

    let fetched = try await feed("discover.test/")
    #expect(fetched.url == "https://discover.test/feed.xml")
    #expect(fetched.etag == "\"v1\"")
    #expect(fetched.feed.items.count == 2)
    #expect(
      StubProtocol.requests(to: "https://discover.test/feed.xml").first?.value(forHTTPHeaderField: "User-Agent")
        == "NewRSS/1.0")
  }

  @Test func subscribeByYouTubeHandle() async throws {
    StubProtocol.set("https://www.youtube.com/@handle", .init(body: Fixtures.channelPage))
    StubProtocol.set(
      "https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv", .init(body: Fixtures.youtube))

    let fetched = try await feed("@handle")
    #expect(fetched.url == "https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv")
    #expect(fetched.feed.title == "Some Channel")
  }

  @Test func subscribeToOPMLAddress() async throws {
    StubProtocol.set("https://list.test/opml.xml", .init(body: Fixtures.opml))
    guard case .list(let list) = try await StubProtocol.fetcher().subscribe("list.test/opml.xml") else {
      Issue.record("expected a list")
      return
    }
    #expect(list == OPML.parse(Data(Fixtures.opml.utf8)))
  }

  private func feed(_ input: String) async throws -> FetchedFeed {
    guard case .feed(let fetched) = try await StubProtocol.fetcher().subscribe(input) else { throw ReaderError.notAFeed }
    return fetched
  }

  @Test func subscribeFailures() async {
    StubProtocol.set("https://nofeed.test/", .init(body: "<html><head></head></html>"))
    await #expect(throws: ReaderError.noFeedFound) { try await StubProtocol.fetcher().subscribe("https://nofeed.test/") }
    await #expect(throws: ReaderError.http(404)) { try await StubProtocol.fetcher().subscribe("https://missing.test/") }
  }

  @Test func opml() {
    let feeds = OPML.parse(Data(Fixtures.opml.utf8))
    #expect(
      feeds == [
        OPMLFeed(title: "Top", url: "https://top.example/feed", folder: ""),
        OPMLFeed(title: "Inner", url: "https://inner.example/rss", folder: "Tech & News"),
        OPMLFeed(
          title: "Channel", url: "https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv",
          folder: "Videos"),
      ])

    let exported = OPML.export([
      Feed(id: 1, url: "https://a.example/feed?x=1&y=2", title: "A \"quoted\"", siteURL: "https://a.example/", folder: "", lastError: nil, unreadCount: 0),
      Feed(id: 2, url: "https://b.example/rss", title: "B", siteURL: nil, folder: "Tech & News", lastError: nil, unreadCount: 0),
    ])
    #expect(
      OPML.parse(exported) == [
        OPMLFeed(title: "A \"quoted\"", url: "https://a.example/feed?x=1&y=2", folder: ""),
        OPMLFeed(title: "B", url: "https://b.example/rss", folder: "Tech & News"),
      ])
  }
}
