import Foundation

/// The target language for translated video subtitles.
public enum SubtitleLanguage: String, CaseIterable, Identifiable, Sendable {
  case system = ""
  case simplifiedChinese = "zh-Hans"
  case traditionalChinese = "zh-Hant"
  case english = "en"
  case japanese = "ja"
  case korean = "ko"
  case french = "fr"
  case german = "de"
  case spanish = "es"
  case portuguese = "pt"
  case russian = "ru"

  public var id: String { rawValue }

  /// All concrete target languages, in display order.
  public static let supported: [SubtitleLanguage] = [
    .simplifiedChinese, .traditionalChinese, .english, .japanese, .korean,
    .french, .german, .spanish, .portuguese, .russian,
  ]

  /// Native display name of the language, independent of the interface language.
  public var nativeName: String {
    switch self {
    case .system: resolved().nativeName
    case .simplifiedChinese: "简体中文"
    case .traditionalChinese: "繁體中文"
    case .english: "English"
    case .japanese: "日本語"
    case .korean: "한국어"
    case .french: "Français"
    case .german: "Deutsch"
    case .spanish: "Español"
    case .portuguese: "Português"
    case .russian: "Русский"
    }
  }

  /// Resolves `.system` against the device's first preferred language.
  /// Chinese resolves to Traditional when scripted `Hant` or unscripted in
  /// TW/HK/MO, otherwise Simplified; other languages match by primary code and
  /// unsupported or empty values fall back to English.
  public func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> SubtitleLanguage {
    switch self {
    case .system:
      return Self.resolveSystem(preferredLanguages: preferredLanguages)
    default:
      return self
    }
  }

  private static func resolveSystem(preferredLanguages: [String]) -> SubtitleLanguage {
    guard let first = preferredLanguages.first, !first.isEmpty else { return .english }
    let components = Locale.Language.Components(identifier: first)
    guard let primary = components.languageCode?.identifier.lowercased(), !primary.isEmpty else { return .english }
    if primary == "zh" {
      if let script = components.script?.identifier.lowercased() {
        return script == "hant" ? .traditionalChinese : .simplifiedChinese
      }
      let region = components.region?.identifier.lowercased()
      return region == "tw" || region == "hk" || region == "mo" ? .traditionalChinese : .simplifiedChinese
    }
    guard let matched = SubtitleLanguage(rawValue: primary), matched != .system else { return .english }
    return matched
  }
}
