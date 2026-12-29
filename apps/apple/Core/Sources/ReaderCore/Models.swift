import Foundation

public struct Feed: Identifiable, Hashable, Sendable {
  public let id: Int64
  public var url: String
  public var title: String
  public var siteURL: String?
  /// Empty string means the feed sits at the top level.
  public var folder: String
  public var lastError: String?
  public var unreadCount: Int

  public var isYouTube: Bool { YouTube.isFeedURL(url) }
}

public struct Entry: Identifiable, Hashable, Sendable {
  public let id: Int64
  public let feedID: Int64
  public var feedTitle: String
  public var title: String
  public var url: String?
  public var author: String?
  public var summary: String
  public var imageURL: String?
  public var videoID: String?
  public var publishedAt: Date
  public var isRead: Bool

  /// The entry's address when it is a web page. Feeds are free to put any
  /// scheme there, and those must not be handed to the system to open.
  public var webURL: URL? {
    guard let url = url.flatMap(URL.init(string:)), let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else { return nil }
    return url
  }
}

/// What the entry list is showing.
public enum Scope: Hashable, Sendable {
  case all
  case folder(String)
  case feed(Int64)
}

public struct ParsedFeed: Sendable, Equatable {
  public var title: String = ""
  public var siteURL: String?
  public var items: [ParsedItem] = []
}

public struct ParsedItem: Sendable, Equatable {
  public var guid: String = ""
  public var title: String = ""
  public var url: String?
  public var author: String?
  public var contentHTML: String = ""
  public var summary: String = ""
  public var imageURL: String?
  public var videoID: String?
  public var publishedAt: Date?
}

public enum ReaderError: LocalizedError, Equatable {
  case invalidURL
  case http(Int)
  case notAFeed
  case noFeedFound
  case alreadySubscribed

  public var errorDescription: String? {
    switch self {
    case .invalidURL: "地址无效"
    case .http(let code): "服务器返回 \(code)"
    case .notAFeed: "内容不是 RSS 或 Atom"
    case .noFeedFound: "这个地址上没有找到订阅源"
    case .alreadySubscribed: "已经订阅过了"
    }
  }
}
