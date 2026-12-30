import Foundation

/// The app's interface language setting.
public enum InterfaceLanguage: String, CaseIterable, Identifiable, Sendable {
  case system = ""
  case simplifiedChinese = "zh-Hans"
  case english = "en"

  public var id: String { rawValue }

  /// Resolves `.system` against the system's preferred languages. Any Chinese
  /// variant resolves to Simplified Chinese; everything else resolves to English.
  public func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> InterfaceLanguage {
    switch self {
    case .simplifiedChinese, .english:
      return self
    case .system:
      return Self.resolveSystem(preferredLanguages: preferredLanguages)
    }
  }

  public func locale(preferredLanguages: [String] = Locale.preferredLanguages) -> Locale {
    Locale(identifier: resolved(preferredLanguages: preferredLanguages).rawValue)
  }

  private static func resolveSystem(preferredLanguages: [String]) -> InterfaceLanguage {
    guard let first = preferredLanguages.first, !first.isEmpty else { return .english }
    let language = Locale.Language(identifier: first)
    return language.languageCode?.identifier.lowercased() == "zh" ? .simplifiedChinese : .english
  }
}

enum CoreStrings {
  static func string(_ key: String.LocalizationValue, locale: Locale) -> String {
    let target = localizedBundle(for: locale)
    return String(localized: key, bundle: target, locale: locale)
  }

  private static func localizedBundle(for locale: Locale) -> Bundle {
    guard let path = Bundle.module.path(forResource: locale.identifier, ofType: "lproj"),
      let bundle = Bundle(path: path),
      bundle.path(forResource: "Localizable", ofType: "strings") != nil
    else { return .module }
    return bundle
  }
}
