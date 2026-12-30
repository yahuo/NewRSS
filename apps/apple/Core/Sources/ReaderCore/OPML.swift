import Foundation

public struct OPMLFeed: Equatable, Sendable {
  public var title: String
  public var url: String
  public var folder: String
}

public enum OPML {
  public static func parse(_ data: Data) -> [OPMLFeed] {
    let delegate = OPMLDelegate()
    let parser = XMLParser(data: data)
    parser.delegate = delegate
    parser.parse()
    return delegate.feeds
  }

  public static func export(_ feeds: [Feed], folderOrder: [String]? = nil) -> Data {
    func outline(_ feed: Feed, indent: String) -> String {
      var line = "\(indent)<outline type=\"rss\" text=\"\(HTMLText.escape(feed.title))\""
      line += " title=\"\(HTMLText.escape(feed.title))\" xmlUrl=\"\(HTMLText.escape(feed.url))\""
      if let site = feed.siteURL { line += " htmlUrl=\"\(HTMLText.escape(site))\"" }
      return line + "/>\n"
    }

    var body = ""
    for feed in feeds where feed.folder.isEmpty {
      body += outline(feed, indent: "    ")
    }
    for folder in FolderOrder.ordered(from: feeds, saved: folderOrder) {
      let name = HTMLText.escape(folder)
      body += "    <outline text=\"\(name)\" title=\"\(name)\">\n"
      for feed in feeds where feed.folder == folder {
        body += outline(feed, indent: "      ")
      }
      body += "    </outline>\n"
    }
    let document = """
      <?xml version="1.0" encoding="UTF-8"?>
      <opml version="2.0">
        <head>
          <title>NewRSS</title>
        </head>
        <body>
      \(body)  </body>
      </opml>

      """
    return Data(document.utf8)
  }
}

private final class OPMLDelegate: NSObject, XMLParserDelegate {
  var feeds: [OPMLFeed] = []
  /// One entry per open <outline>: the folder name, or nil for a feed outline.
  private var open: [String?] = []

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String]
  ) {
    guard name == "outline" else { return }
    let title = attributes["title"] ?? attributes["text"] ?? ""
    if let url = attributes["xmlUrl"], !url.isEmpty {
      // Nested folders are flattened to the closest one.
      let folder = open.reversed().compactMap { $0 }.first ?? ""
      feeds.append(OPMLFeed(title: title.isEmpty ? url : title, url: url, folder: folder))
      open.append(nil)
    } else {
      open.append(title)
    }
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    if name == "outline" { open.removeLast() }
  }
}
