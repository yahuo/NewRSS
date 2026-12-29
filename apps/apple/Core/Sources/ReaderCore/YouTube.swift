import Foundation

public enum YouTube {
  private static let feedBase = "https://www.youtube.com/feeds/videos.xml"

  public static func isHost(_ host: String?) -> Bool {
    guard let host = host?.lowercased() else { return false }
    return host == "youtube.com" || host.hasSuffix(".youtube.com")
  }

  public static func isFeedURL(_ url: String) -> Bool {
    guard let components = URLComponents(string: url) else { return false }
    return isHost(components.host) && components.path == "/feeds/videos.xml"
  }

  /// Feed address for YouTube URLs whose channel or playlist id is in the URL
  /// itself. Handle pages (`/@name`) return nil and go through autodiscovery.
  public static func feedURL(for url: URL) -> URL? {
    guard isHost(url.host), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return nil
    }
    let parts = components.path.split(separator: "/").map(String.init)
    if parts.count >= 2, parts[0] == "channel", parts[1].hasPrefix("UC") {
      return URL(string: "\(feedBase)?channel_id=\(parts[1])")
    }
    if parts.first == "playlist",
      let list = components.queryItems?.first(where: { $0.name == "list" })?.value, !list.isEmpty
    {
      return URL(string: "\(feedBase)?playlist_id=\(list)")
    }
    return nil
  }

  /// Channel feed address found in a channel page's HTML.
  public static func feedURL(inChannelPage html: String) -> URL? {
    let patterns = [
      "feeds/videos\\.xml\\?channel_id=(UC[\\w-]{22})",
      "<link rel=\"canonical\" href=\"https://www\\.youtube\\.com/channel/(UC[\\w-]{22})\"",
      "\"externalId\":\"(UC[\\w-]{22})\"",
    ]
    for pattern in patterns {
      guard let regex = try? NSRegularExpression(pattern: pattern),
        let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
        let range = Range(match.range(at: 1), in: html)
      else { continue }
      return URL(string: "\(feedBase)?channel_id=\(html[range])")
    }
    return nil
  }

  /// The channel or playlist page a YouTube feed belongs to.
  static func pageURL(forFeedURL url: String) -> URL? {
    guard isFeedURL(url), let items = URLComponents(string: url)?.queryItems else { return nil }
    if let id = items.first(where: { $0.name == "channel_id" })?.value {
      return URL(string: "https://www.youtube.com/channel/\(id)")
    }
    if let id = items.first(where: { $0.name == "playlist_id" })?.value {
      return URL(string: "https://www.youtube.com/playlist?list=\(id)")
    }
    return nil
  }

  public static func videoID(fromWatchURL url: String) -> String? {
    guard let components = URLComponents(string: url), isHost(components.host) else { return nil }
    if components.path == "/watch" {
      return components.queryItems?.first(where: { $0.name == "v" })?.value
    }
    let parts = components.path.split(separator: "/").map(String.init)
    if parts.count == 2, parts[0] == "shorts" || parts[0] == "live" {
      return parts[1]
    }
    return nil
  }
}
