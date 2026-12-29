import Foundation
import Testing

@testable import ReaderCore

@Suite struct ParserTests {
  @Test func rss() throws {
    let feed = try FeedParser.parse(Data(Fixtures.rss.utf8))
    #expect(feed.title == "Example & Blog")
    #expect(feed.siteURL == "https://example.com/")
    #expect(feed.items.count == 2)

    let first = feed.items[0]
    #expect(first.guid == "post-1")
    #expect(first.title == "First post")
    #expect(first.url == "https://example.com/first")
    #expect(first.author == "Ada")
    #expect(first.contentHTML.contains("<em>text</em>"))
    #expect(first.summary == "Short & sweet")
    #expect(first.imageURL == "https://example.com/a.png")
    #expect(first.publishedAt == Date(timeIntervalSince1970: 1_797_813_000))

    let second = feed.items[1]
    #expect(second.url == "https://example.com/second")
    #expect(second.contentHTML == "<p>Only a description</p>")
    #expect(second.summary == "Only a description")
    #expect(second.imageURL == "https://example.com/cover.jpg")
  }

  @Test func newrssNamesTheOriginalInSource() throws {
    let feed = try FeedParser.parse(
      Data(
        """
        <rss version="2.0"><channel><title>Republished</title>
        <item><title>One</title><link>http://reader.test:8787/articles/1</link>
          <guid isPermaLink="false">a</guid><source>https://example.com/one?a=1&amp;b=2</source></item>
        <item><title>Two</title><link>https://example.com/two</link><guid isPermaLink="false">b</guid>
          <source url="https://other.example/feed.xml">Other feed</source></item>
        </channel></rss>
        """.utf8))
    #expect(feed.items.map(\.url) == ["https://example.com/one?a=1&b=2", "https://example.com/two"])
  }

  @Test func atom() throws {
    let feed = try FeedParser.parse(Data(Fixtures.atom.utf8))
    #expect(feed.title == "Atom Site")
    #expect(feed.siteURL == "https://atom.example/")
    #expect(feed.items.count == 2)

    let first = feed.items[0]
    #expect(first.guid == "tag:atom.example,2026:1")
    #expect(first.title == "Hello & welcome")
    #expect(first.url == "https://atom.example/hello")
    #expect(first.author == "Grace")
    #expect(first.contentHTML.contains("<p>Line one<br>Line &lt;two&gt;</p>"))
    #expect(first.publishedAt == Date(timeIntervalSince1970: 1_797_814_800.5))

    let second = feed.items[1]
    #expect(second.contentHTML == "Plain summary")
    #expect(second.author == nil)
    #expect(second.publishedAt == Date(timeIntervalSince1970: 1_797_757_200))
  }

  @Test func youtube() throws {
    let feed = try FeedParser.parse(Data(Fixtures.youtube.utf8))
    #expect(feed.title == "Some Channel")
    #expect(feed.siteURL == "https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv")
    #expect(feed.items.count == 2)

    let video = feed.items[0]
    #expect(video.guid == "yt:video:dQw4w9WgXcQ")
    #expect(video.videoID == "dQw4w9WgXcQ")
    #expect(video.title == "A video title")
    #expect(video.url == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
    #expect(video.author == "Some Channel")
    #expect(video.imageURL == "https://i1.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
    #expect(video.contentHTML.contains("First line<br>"))
    #expect(video.contentHTML.contains("<a href=\"https://example.com/x\">https://example.com/x</a> &amp; elsewhere"))
    #expect(video.summary.hasPrefix("First line More at"))
    #expect(video.publishedAt == Date(timeIntervalSince1970: 1_797_778_807))

    #expect(feed.items[1].videoID == "short000001")
  }

  @Test func rdf() throws {
    let feed = try FeedParser.parse(Data(Fixtures.rdf.utf8))
    #expect(feed.title == "RDF Site")
    #expect(feed.items.count == 1)
    #expect(feed.items[0].guid == "https://rdf.example/a")
    #expect(feed.items[0].contentHTML == "RDF text")
    #expect(feed.items[0].publishedAt == Date(timeIntervalSince1970: 1_797_552_000))
  }

  @Test func htmlIsNotAFeed() {
    #expect(throws: ReaderError.notAFeed) {
      try FeedParser.parse(Data("<!doctype html><html><head><title>x</title></head><body></body></html>".utf8))
    }
  }

  @Test(arguments: [
    ("Mon, 21 Dec 2026 08:30:00 +0800", 1_797_813_000.0),
    ("Sun, 20 Dec 2026 10:00:00 GMT", 1_797_760_800.0),
    ("20 Dec 2026 10:00:00 +0000", 1_797_760_800.0),
    ("2026-12-20T10:00:00Z", 1_797_760_800.0),
    ("2026-12-20T10:00:00+00:00", 1_797_760_800.0),
    ("2026-12-20T10:00:00.250Z", 1_797_760_800.25),
    ("2026-12-20", 1_797_724_800.0),
  ])
  func dates(text: String, seconds: Double) {
    #expect(FeedParser.date(from: text) == Date(timeIntervalSince1970: seconds))
  }

  @Test func htmlHelpers() {
    #expect(HTMLText.plainText("<p>a&nbsp;&amp; b</p>\n<script>\nx()\n</script><b>c</b> &#x4e2d;&#25991;") == "a & b c 中文")
    #expect(HTMLText.plainText("0123456789", limit: 4) == "0123")
    #expect(HTMLText.firstImageURL("<p><IMG alt='x' src='/a.png?x=1&amp;y=2'></p>") == "/a.png?x=1&y=2")
    #expect(HTMLText.escape("<a href=\"x\">&") == "&lt;a href=&quot;x&quot;&gt;&amp;")
  }

  @Test func articlePage() {
    let entry = Entry(
      id: 1, feedID: 1, feedTitle: "Feed <1>", title: "T \"q\" <x>", url: "https://e.example/a?b=1&c=2", author: nil,
      summary: "", imageURL: nil, videoID: "dQw4w9WgXcQ", publishedAt: Date(), isRead: false)
    let page = ArticleHTML.page(entry: entry, contentHTML: "<p>body</p>", dateText: "今天")
    #expect(page.contains("Content-Security-Policy"))
    #expect(page.contains("default-src 'none'"))
    #expect(page.contains("<base href=\"https://e.example/a?b=1&amp;c=2\">"))
    #expect(page.contains("<a href=\"https://e.example/a?b=1&amp;c=2\">T &quot;q&quot; &lt;x&gt;</a>"))
    #expect(page.contains("Feed &lt;1&gt; · 今天"))
    #expect(page.contains("https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ?playsinline=1"))
    #expect(page.contains("<article><p>body</p></article>"))
  }
}
