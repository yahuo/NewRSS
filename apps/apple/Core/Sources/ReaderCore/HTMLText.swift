import Foundation

/// Small HTML helpers. Feed content is rendered by a web view; these only
/// derive plain text and attributes for the list.
public enum HTMLText {
  private static let entities: [String: String] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
    "hellip": "…", "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’",
    "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "trade": "™",
  ]

  public static func decodeEntities(_ text: String) -> String {
    guard text.contains("&") else { return text }
    var result = ""
    var rest = Substring(text)
    while let amp = rest.firstIndex(of: "&") {
      result += rest[..<amp]
      let after = rest[rest.index(after: amp)...]
      guard let semi = after.firstIndex(of: ";"), after.distance(from: after.startIndex, to: semi) <= 10 else {
        result += "&"
        rest = after
        continue
      }
      let name = String(after[..<semi])
      var decoded: String?
      if name.hasPrefix("#x") || name.hasPrefix("#X") {
        decoded = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map(String.init)
      } else if name.hasPrefix("#") {
        decoded = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map(String.init)
      } else {
        decoded = entities[name]
      }
      if let decoded {
        result += decoded
        rest = after[after.index(after: semi)...]
      } else {
        result += "&"
        rest = after
      }
    }
    result += rest
    return result
  }

  public static func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }

  /// Tags stripped, entities decoded, whitespace collapsed.
  public static func plainText(_ html: String, limit: Int? = nil) -> String {
    var text = html
    if text.contains("<") {
      text = text.replacingOccurrences(
        of: "(?s)<(script|style)[^>]*>.*?</\\1>", with: " ", options: [.regularExpression, .caseInsensitive])
      text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }
    text = decodeEntities(text)
    text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if let limit, text.count > limit {
      text = String(text.prefix(limit))
    }
    return text
  }

  public static func firstImageURL(_ html: String) -> String? {
    guard let tag = html.firstMatch(of: /<img\b[^>]*>/.ignoresCase()) else { return nil }
    return attribute("src", in: String(tag.output))
  }

  /// Value of `name` in a single start tag.
  public static func attribute(_ name: String, in tag: String) -> String? {
    let pattern = "\\b\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
      let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
    else { return nil }
    for group in 1...3 {
      if let range = Range(match.range(at: group), in: tag) {
        return decodeEntities(String(tag[range]))
      }
    }
    return nil
  }

  /// Plain text (a YouTube description) as HTML, with bare links made clickable.
  public static func htmlFromPlainText(_ text: String) -> String {
    let escaped = escape(text)
    let linked = escaped.replacingOccurrences(
      of: "https?://[^\\s<]+", with: "<a href=\"$0\">$0</a>", options: .regularExpression)
    return linked.replacingOccurrences(of: "\n", with: "<br>")
  }
}
