import Foundation

/// The target language for translated video subtitles.
public enum SubtitleLanguage: String, CaseIterable, Identifiable, Sendable {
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

  /// Native display name of the language, independent of the interface language.
  public var nativeName: String {
    switch self {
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

  /// Resolves the device's first preferred language to a supported subtitle language.
  /// Chinese resolves to Traditional when scripted `Hant` or unscripted in
  /// TW/HK/MO, otherwise Simplified; other languages match by primary code and
  /// unsupported or empty values fall back to English.
  public static func systemDefault(preferredLanguages: [String] = Locale.preferredLanguages) -> SubtitleLanguage {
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
    return SubtitleLanguage(rawValue: primary) ?? .english
  }
}
