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

  /// An article of the server's Read Later rather than of a feed. These have
  /// negative ids and no read state.
  public var isSaved: Bool { id < 0 }
}

/// What the entry list is showing.
public enum Scope: Hashable, Sendable {
  case all
  /// What the NewRSS server's Read Later holds.
  case starred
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

public struct HostedSubscription: Codable, Equatable, Hashable, Sendable {
  public var url: String
  public var title: String
  public var folder: String

  public init(url: String, title: String, folder: String) {
    self.url = url
    self.title = title
    self.folder = folder
  }
}

public enum ReaderError: LocalizedError, Equatable {
  case invalidURL
  case unsupportedSubscriptionURL
  case http(Int)
  case server(String)
  case notAFeed
  case noFeedFound
  case alreadySubscribed
  case noServer
  case stillSaving
  case badReply
  case noModel

  public var errorDescription: String? {
    localizedDescription(in: InterfaceLanguage.system.locale())
  }

  public func localizedDescription(in locale: Locale) -> String {
    switch self {
    case .invalidURL: CoreStrings.string("地址无效", locale: locale)
    case .unsupportedSubscriptionURL:
      CoreStrings.string("只支持 NewRSS 的在线订阅地址（需以 /subscriptions.opml 结尾）", locale: locale)
    case .http(let code): CoreStrings.string("服务器返回 \(code)", locale: locale)
    case .server(let message): message
    case .notAFeed: CoreStrings.string("内容不是 RSS 或 Atom", locale: locale)
    case .noFeedFound: CoreStrings.string("这个地址上没有找到订阅源", locale: locale)
    case .alreadySubscribed: CoreStrings.string("已经订阅过了", locale: locale)
    case .noServer: CoreStrings.string("先在设置里填写 NewRSS 服务器地址", locale: locale)
    case .stillSaving: CoreStrings.string("还在收藏中，稍后再试", locale: locale)
    case .badReply: CoreStrings.string("服务器的回复无效", locale: locale)
    case .noModel: CoreStrings.string("还没有填写模型名", locale: locale)
    }
  }
}
