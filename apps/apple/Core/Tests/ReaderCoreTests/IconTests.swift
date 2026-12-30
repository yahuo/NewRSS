import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import ReaderCore

@Suite struct IconTests {
  /// A square image in the given format, as a site would serve it.
  private func image(side: Int, type: String = "public.png") throws -> Data {
    let context = try #require(
      CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 1, green: 0.4, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, type as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
  }

  private func width(_ png: Data) throws -> Int {
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    #expect(CGImageSourceGetType(source) as String? == "public.png")
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return try #require(properties?[kCGImagePropertyPixelWidth] as? Int)
  }

  @Test func pageOfAFeed() {
    let youtube = "https://www.youtube.com/feeds/videos.xml"
    #expect(
      SiteIcon.page(feedURL: "\(youtube)?channel_id=UCabcdefghijklmnopqrstuv", siteURL: nil)?.absoluteString
        == "https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv")
    #expect(
      SiteIcon.page(feedURL: "\(youtube)?playlist_id=PL123", siteURL: nil)?.absoluteString
        == "https://www.youtube.com/playlist?list=PL123")
    // The site wins over the host that serves the feed, and only its front page is used.
    #expect(
      SiteIcon.page(feedURL: "http://reader.test:8787/feeds/a.xml", siteURL: "https://blog.example/rss.xml?x=1")?
        .absoluteString == "https://blog.example/")
    #expect(
      SiteIcon.page(feedURL: "http://reader.test:8787/feeds/a.xml", siteURL: "app://read-later")?.absoluteString
        == "http://reader.test:8787/")
    #expect(SiteIcon.page(feedURL: "nonsense", siteURL: nil) == nil)
  }

  @Test func candidatesPreferLargeIcons() {
    let page = URL(string: "https://blog.example/")!
    let html = """
      <link rel="alternate" type="application/rss+xml" href="/feed">
      <link rel="icon" sizes="16x16" href="/small.png">
      <link rel="mask-icon" href="/mask.svg">
      <link rel="icon" href="/vector.svg" type="image/svg+xml">
      <link rel="shortcut icon" href="/plain.ico">
      <link rel="apple-touch-icon" href="https://cdn.example/touch.png">
      <link rel="icon" sizes="192x192" href="big.png">
      <link rel="icon" href="javascript:alert(1)">
      """
    #expect(
      SiteIcon.candidates(html: html, page: page).map(\.absoluteString) == [
        "https://blog.example/big.png", "https://cdn.example/touch.png", "https://blog.example/plain.ico",
        "https://blog.example/favicon.ico",
      ])
    #expect(SiteIcon.candidates(html: "", page: page).map(\.absoluteString) == ["https://blog.example/favicon.ico"])
  }

  @Test func channelPictureStandsForAYouTubeFeed() {
    let page = URL(string: "https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv")!
    let html = """
      <link rel="icon" href="https://www.youtube.com/s/desktop/favicon.ico">
      <meta property="og:title" content="Channel">
      <meta property="og:image" content="https://yt3.example/avatar=s900">
      """
    #expect(SiteIcon.candidates(html: html, page: page).map(\.absoluteString) == ["https://yt3.example/avatar=s900"])
    #expect(SiteIcon.candidates(html: "", page: page).isEmpty)
  }

  @Test func thumbnailsAreSmallPNGs() throws {
    #expect(try width(try #require(SiteIcon.thumbnail(try image(side: 300, type: "public.jpeg")))) == 64)
    #expect(try width(try #require(SiteIcon.thumbnail(try image(side: 32)))) == 32)
    #expect(SiteIcon.thumbnail(Data("<html>not found</html>".utf8)) == nil)
  }

  @Test func iconIsFetchedFromTheSite() async throws {
    StubProtocol.set(
      "https://icon.test/", .init(body: "<link rel=\"icon\" href=\"/missing.png\"><link rel=icon href=/logo.png sizes=96x96>"))
    StubProtocol.set("https://icon.test/logo.png", .init(data: try image(side: 96)))
    let icon = try await StubProtocol.fetcher().icon(
      feedURL: "https://feeds.icon.test/rss", siteURL: "https://icon.test/blog/")
    #expect(try width(try #require(icon)) == 64)

    // No front page for feed readers, but the conventional address answers.
    StubProtocol.set("https://blocked.test/", .init(status: 403))
    StubProtocol.set("https://blocked.test/favicon.ico", .init(data: try image(side: 48)))
    let fallback = try await StubProtocol.fetcher().icon(feedURL: "https://blocked.test/rss", siteURL: nil)
    #expect(try width(try #require(fallback)) == 48)

    // Reachable, and nothing there is an image.
    StubProtocol.set("https://bare.test/", .init(body: "<html></html>"))
    StubProtocol.set("https://bare.test/favicon.ico", .init(body: "<html>404</html>"))
    #expect(try await StubProtocol.fetcher().icon(feedURL: "https://bare.test/rss", siteURL: nil) == nil)
  }

  @Test @MainActor func storeKeepsIconsAcrossLaunches() async throws {
    let url = "https://iconstore.test/feed.xml"
    StubProtocol.set(url, .init(body: Fixtures.rss.replacingOccurrences(of: "https://example.com", with: "https://iconsite.test")))
    StubProtocol.set("https://iconsite.test/favicon.ico", .init(data: try image(side: 64)))
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher())
    try await store.addFeed(url)
    let id = try #require(store.feeds.first?.id)
    // The logo is looked up after the subscription itself.
    for _ in 0..<300 where store.icons[id] == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.icons[id] != nil)

    let relaunched = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher())
    #expect(relaunched.icons[id] == store.icons[id])
    await relaunched.delete(try #require(relaunched.feeds.first))
    #expect(relaunched.icons.isEmpty)
  }
}
