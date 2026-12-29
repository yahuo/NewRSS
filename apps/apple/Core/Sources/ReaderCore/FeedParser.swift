import Foundation

/// RSS 2.0, RSS 1.0 (RDF) and Atom, including the `media:` and `yt:` elements
/// YouTube channel feeds use.
public enum FeedParser {
  public static func parse(_ data: Data) throws -> ParsedFeed {
    let delegate = ParserDelegate()
    let parser = XMLParser(data: data)
    parser.delegate = delegate
    parser.parse()
    guard delegate.isFeed else { throw ReaderError.notAFeed }
    return delegate.finish()
  }

  public static func date(from text: String) -> Date? {
    DateReader().date(from: text)
  }
}

/// RFC 822 and ISO 8601 dates in the variants feeds actually publish.
struct DateReader {
  private let formatters: [DateFormatter] = [
    "EEE, d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm:ss Z",
    "d MMM yyyy HH:mm:ss zzz", "EEE, d MMM yyyy HH:mm Z", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss",
    "yyyy-MM-dd",
  ].map { format in
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = format
    return formatter
  }

  func date(from text: String) -> Date? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    if let date = try? Date.ISO8601FormatStyle().parse(value) { return date }
    if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
    for formatter in formatters {
      if let date = formatter.date(from: value) { return date }
    }
    return nil
  }
}

private final class ParserDelegate: NSObject, XMLParserDelegate {
  private(set) var isFeed = false
  private var feed = ParsedFeed()
  private var item: ParsedItem?
  private var stack: [String] = []
  private var text = ""
  private let dates = DateReader()

  // Item fields that need a preference order are kept apart until the item ends.
  private var content = ""
  private var excerpt = ""
  private var mediaDescription = ""
  private var published: Date?
  private var updated: Date?
  private var origin: String?

  // Atom `type="xhtml"` content arrives as child elements; it is re-serialised.
  private static let voidElements: Set = ["br", "img", "hr", "wbr", "source", "col", "area", "embed", "track"]
  private var xhtmlDepth = 0
  private var xhtml = ""

  func finish() -> ParsedFeed {
    feed.title = HTMLText.plainText(feed.title)
    return feed
  }

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String]
  ) {
    if xhtmlDepth > 0 {
      xhtmlDepth += 1
      let attrs = attributes.map { " \($0.key)=\"\(HTMLText.escape($0.value))\"" }.joined()
      xhtml += "<\(name)\(attrs)>"
      return
    }
    let element = name.hasPrefix("atom:") ? String(name.dropFirst(5)) : name
    stack.append(element)
    text = ""

    if stack.count == 1 {
      isFeed = ["rss", "feed", "rdf:RDF"].contains(element)
      return
    }
    switch element {
    case "item", "entry":
      item = ParsedItem()
      content = ""
      excerpt = ""
      mediaDescription = ""
      published = nil
      updated = nil
      origin = nil
    case "link":
      guard let href = attributes["href"] else { break }
      let rel = attributes["rel"] ?? "alternate"
      if item != nil {
        if rel == "alternate" {
          item?.url = href
        } else if rel == "enclosure", attributes["type"]?.hasPrefix("image/") == true, item?.imageURL == nil {
          item?.imageURL = href
        }
      } else if rel == "alternate", stack.count == 2 {
        feed.siteURL = href
      }
    case "enclosure":
      if attributes["type"]?.hasPrefix("image/") == true, item?.imageURL == nil {
        item?.imageURL = attributes["url"]
      }
    case "media:thumbnail":
      if item != nil, item?.imageURL == nil { item?.imageURL = attributes["url"] }
    case "media:content":
      let isImage = attributes["medium"] == "image" || attributes["type"]?.hasPrefix("image/") == true
      if isImage, item != nil, item?.imageURL == nil { item?.imageURL = attributes["url"] }
    case "content", "summary":
      if attributes["type"] == "xhtml" {
        xhtmlDepth = 1
        xhtml = ""
      }
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    if xhtmlDepth > 0 {
      xhtml += HTMLText.escape(string)
    } else {
      text += string
    }
  }

  func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
    let string = String(decoding: CDATABlock, as: UTF8.self)
    if xhtmlDepth > 0 {
      xhtml += HTMLText.escape(string)
    } else {
      text += string
    }
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    if xhtmlDepth > 1 {
      xhtmlDepth -= 1
      if !Self.voidElements.contains(name.lowercased()) { xhtml += "</\(name)>" }
      return
    }
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if xhtmlDepth == 1 {
      xhtmlDepth = 0
      value = xhtml
    }
    let element = stack.popLast() ?? ""
    let parent = stack.last ?? ""
    text = ""

    if item == nil {
      // Feed-level fields sit directly under <channel> or <feed>.
      guard parent == "channel" || (parent == "feed" && stack.count == 1) else { return }
      switch element {
      case "title": feed.title = value
      case "link": if !value.isEmpty { feed.siteURL = value }
      default: break
      }
      return
    }

    switch element {
    case "item", "entry":
      finishItem()
    case "title":
      if parent == "item" || parent == "entry" { item?.title = HTMLText.plainText(value) }
    case "link":
      if !value.isEmpty, parent == "item" { item?.url = value }
    case "guid", "id":
      if parent == "item" || parent == "entry" { item?.guid = value }
    case "source":
      // NewRSS republishes an article under an address of its own and names
      // the original here: that is the one to open, share and save.
      if parent == "item", FeedFetcher.isWeb(value) { origin = value }
    case "description":
      excerpt = value
    case "summary":
      if excerpt.isEmpty { excerpt = value }
    case "content", "content:encoded":
      content = value
    case "media:description":
      mediaDescription = value
    case "yt:videoId":
      item?.videoID = value
    case "name":
      if parent == "author", item?.author == nil { item?.author = value }
    case "author":
      // RSS puts text here; Atom nests <name>, already handled above.
      if !value.isEmpty, item?.author == nil { item?.author = value }
    case "dc:creator":
      if !value.isEmpty { item?.author = value }
    case "pubDate", "dc:date", "published":
      published = dates.date(from: value) ?? published
    case "updated":
      updated = dates.date(from: value)
    default:
      break
    }
  }

  private func finishItem() {
    guard var done = item else { return }
    item = nil

    if let origin { done.url = origin }
    if done.videoID == nil, let url = done.url {
      done.videoID = YouTube.videoID(fromWatchURL: url)
    }
    if !content.isEmpty {
      done.contentHTML = content
    } else if !excerpt.isEmpty {
      done.contentHTML = excerpt
    } else {
      done.contentHTML = HTMLText.htmlFromPlainText(mediaDescription)
    }
    done.summary = HTMLText.plainText(
      excerpt.isEmpty ? (content.isEmpty ? mediaDescription : content) : excerpt, limit: 300)
    if done.imageURL == nil {
      done.imageURL = HTMLText.firstImageURL(done.contentHTML)
    }
    done.publishedAt = published ?? updated
    if done.url == nil, done.guid.hasPrefix("http") {
      done.url = done.guid
    }
    if done.guid.isEmpty {
      done.guid = done.url ?? "\(done.title)|\(done.publishedAt?.timeIntervalSince1970 ?? 0)"
    }
    if done.title.isEmpty {
      done.title = String(done.summary.prefix(80))
    }
    guard !done.guid.isEmpty, !(done.title.isEmpty && done.url == nil) else { return }
    feed.items.append(done)
  }
}
