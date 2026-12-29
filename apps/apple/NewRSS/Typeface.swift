import CoreText
import ReaderCore
import SwiftUI
import WebKit

/// The app's two typefaces: JetBrains Mono for Latin text, with LXGW WenKai
/// behind it for Chinese. The files come from `apps/fonts/fetch.sh`; a build
/// without them uses the system fonts.
enum Typeface {
  enum Weight {
    case regular, semibold, bold
  }

  static let files = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []

  /// Registers the bundled files with this process the first time it is read.
  static let isAvailable: Bool = {
    for file in files { CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil) }
    return !files.isEmpty
  }()

  static func font(size: CGFloat, weight: Weight = .regular) -> CTFont {
    let latin: String
    switch weight {
    case .regular: latin = "JetBrainsMono-Regular"
    case .semibold: latin = "JetBrainsMono-SemiBold"
    case .bold: latin = "JetBrainsMono-Bold"
    }
    // WenKai has no weight heavier than medium.
    let chinese = CTFontDescriptorCreateWithAttributes(
      [kCTFontNameAttribute: weight == .regular ? "LXGWWenKai-Regular" : "LXGWWenKai-Medium"] as CFDictionary)
    let descriptor = CTFontDescriptorCreateWithAttributes(
      [kCTFontNameAttribute: latin, kCTFontCascadeListAttribute: [chinese]] as CFDictionary)
    return CTFontCreateWithFontDescriptor(descriptor, size, nil)
  }

  /// The system's size for a text style at the default text size setting.
  fileprivate static func size(_ style: Font.TextStyle) -> CGFloat {
    #if os(macOS)
      switch style {
      case .title2: 17
      case .subheadline: 11
      case .caption: 10
      default: 13
      }
    #else
      switch style {
      case .title2: 22
      case .subheadline: 15
      case .caption: 12
      default: 17
      }
    #endif
  }
}

extension Font {
  static func typeface(size: CGFloat, weight: Typeface.Weight = .regular) -> Font {
    guard Typeface.isAvailable else {
      return .system(size: size, weight: weight == .regular ? .regular : weight == .semibold ? .semibold : .bold)
    }
    return Font(Typeface.font(size: size, weight: weight))
  }
}

extension View {
  /// Sets the text of this view in the app's typefaces, at the size of a
  /// system text style and following the text size setting like it.
  func typeface(_ style: Font.TextStyle = .body, weight: Typeface.Weight = .regular) -> some View {
    modifier(TypefaceModifier(style: style, weight: weight))
  }

  /// A count badge in the app's typefaces, hidden at zero like the system's.
  func badge(count: Int) -> some View {
    badge(count > 0 ? Text(count, format: .number).font(.typeface(size: Typeface.size(.body))) : nil)
  }
}

private struct TypefaceModifier: ViewModifier {
  @ScaledMetric private var size: CGFloat
  private let weight: Typeface.Weight

  init(style: Font.TextStyle, weight: Typeface.Weight) {
    _size = ScaledMetric(wrappedValue: Typeface.size(style), relativeTo: style)
    self.weight = weight
  }

  func body(content: Content) -> some View {
    content.font(.typeface(size: size, weight: weight))
  }
}

/// Serves the bundled font files to article pages: web content runs in its own
/// process and does not see fonts registered with the app's.
final class FontSchemeHandler: NSObject, WKURLSchemeHandler {
  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    guard let url = task.request.url,
      let file = Typeface.files.first(where: { $0.lastPathComponent == url.lastPathComponent }),
      let data = try? Data(contentsOf: file, options: .mappedIfSafe),
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "font/ttf", "Access-Control-Allow-Origin": "*"])
    else {
      task.didFailWithError(URLError(.fileDoesNotExist))
      return
    }
    task.didReceive(response)
    task.didReceive(data)
    task.didFinish()
  }

  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
