import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Finding and shrinking the logo shown next to a feed.
enum SiteIcon {
  /// The page whose icon stands for the feed: the channel or playlist page on
  /// YouTube, otherwise the front page of the site the feed belongs to.
  static func page(feedURL: String, siteURL: String?) -> URL? {
    if let page = YouTube.pageURL(forFeedURL: feedURL) { return page }
    for candidate in [siteURL, feedURL] {
      guard let candidate, var components = URLComponents(string: candidate), isWeb(components.scheme),
        components.host?.isEmpty == false
      else { continue }
      components.path = "/"
      components.query = nil
      components.fragment = nil
      return components.url
    }
    return nil
  }

  /// Icon addresses to try, best first.
  static func candidates(html: String, page: URL) -> [URL] {
    if YouTube.isHost(page.host) {
      // The channel picture: the site icon would be the same for every channel.
      for match in html.matches(of: /<meta\b[^>]*>/.ignoresCase()) {
        let tag = String(match.output)
        guard HTMLText.attribute("property", in: tag) == "og:image",
          let url = HTMLText.attribute("content", in: tag).flatMap(URL.init(string:)), isWeb(url.scheme)
        else { continue }
        return [url]
      }
      return []
    }

    var declared: [(url: URL, size: Int)] = []
    for match in html.matches(of: /<link\b[^>]*>/.ignoresCase()) {
      let tag = String(match.output)
      guard let rel = HTMLText.attribute("rel", in: tag)?.lowercased().split(separator: " "),
        let href = HTMLText.attribute("href", in: tag),
        let url = URL(string: href, relativeTo: page)?.absoluteURL, isWeb(url.scheme),
        url.pathExtension.lowercased() != "svg"
      else { continue }
      let touch = rel.contains { $0.hasPrefix("apple-touch-icon") }
      guard touch || rel.contains("icon") else { continue }
      let size = HTMLText.attribute("sizes", in: tag).flatMap { Int($0.prefix(while: \.isNumber)) }
      declared.append((url, size ?? (touch ? 180 : 32)))
    }
    var urls = declared.sorted { $0.size > $1.size }.prefix(3).map(\.url)
    if let conventional = URL(string: "/favicon.ico", relativeTo: page) {
      urls.append(conventional.absoluteURL)
    }
    return urls
  }

  /// Any image the system can read (ICO, PNG, JPEG, WebP…) as a PNG at most
  /// `size` pixels wide.
  static func thumbnail(_ data: Data, size: Int = 64) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    // An .ico holds several sizes; take the largest. Anything bigger than an
    // icon has reason to be is skipped rather than decoded.
    let widths = (0..<min(CGImageSourceGetCount(source), 16)).map { index -> Int in
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
      let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
      let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
      return max(width, height) <= 4096 ? min(width, height) : 0
    }
    guard let index = widths.indices.max(by: { widths[$0] < widths[$1] }), widths[index] > 0 else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size,
    ]
    let output = NSMutableData()
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
      let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? output as Data : nil
  }

  private static func isWeb(_ scheme: String?) -> Bool {
    let scheme = scheme?.lowercased()
    return scheme == "http" || scheme == "https"
  }
}
