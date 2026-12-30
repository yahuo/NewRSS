import ReaderCore
import SwiftUI
import WebKit

struct ArticleView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(Presentation.self) private var presentation
  @Environment(\.locale) private var locale
  let entry: Entry

  /// The address the page is given. It is an http one because WebKit keeps a
  /// page with an https address from loading the fonts, which come from the
  /// app's own scheme, and one the video player accepts as a referrer. Links
  /// in the page resolve against the entry's address instead.
  private static let appOrigin = URL(string: "http://app.newrss.reader/")

  var body: some View {
    WebView(entryID: entry.id, locale: locale, baseURL: Self.appOrigin, open: presentation.open, store: store) {
      ArticleHTML.page(
        entry: entry, contentHTML: store.contentHTML(for: entry),
        dateText: entry.publishedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)),
        locale: locale)
    }
    #if os(iOS)
      .ignoresSafeArea(edges: .bottom)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      // On the Mac the browser covers this view and brings its own buttons.
      if presentation.browser == nil {
        ToolbarItemGroup {
          if !entry.isSaved {
            Button(
              LocalizedStringKey(entry.isRead ? "标为未读" : "标为已读"),
              systemImage: entry.isRead ? "circle" : "circle.fill"
            ) {
              store.setRead(entry.id, !entry.isRead)
            }
          }
          // Read Later keeps articles; it cannot hold a video.
          if entry.videoID == nil, entry.webURL != nil {
            Button(
              LocalizedStringKey(store.isStarred(entry) ? "取消收藏" : "收藏"),
              systemImage: store.isStarred(entry) ? "star.fill" : "star"
            ) {
              presentation.toggleStar(entry, in: store)
            }
            #if os(macOS)
              .keyboardShortcut("d")
            #endif
          }
          if let link = entry.webURL {
            ShareLink(item: link)
            Button("在浏览器中打开", systemImage: "safari") { presentation.open(link) }
          }
        }
      }
    }
  }
}

#if os(macOS)
  private typealias PlatformViewRepresentable = NSViewRepresentable
#else
  private typealias PlatformViewRepresentable = UIViewRepresentable
#endif

/// The scripts that put translated subtitles into the YouTube player of an
/// article.
@MainActor
private enum Subtitles {
  static let world = WKContentWorld.world(name: "subtitles")
  static let handler = "translate"

  static func scripts(bilingual: Bool, targetLanguage: SubtitleLanguage, locale: Locale) -> [WKUserScript] {
    let code = targetLanguage.resolved().rawValue
    let failureFormat = AppStrings.string("字幕翻译失败：{error}，点击重试", locale: locale)
    let encodedCode = jsonString(code)
    let encodedFailure = jsonString(failureFormat)
    let hookLang = WKUserScript(
      source: "globalThis.__newrssSubtitleLang = \(encodedCode);",
      injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    let start =
      "newrssSubtitles.start((items) => webkit.messageHandlers.\(handler).postMessage({ items, language: \(encodedCode) }), \(bilingual), \(encodedCode), \(encodedFailure));"
    return [hookLang, script("SubtitleHook", in: .page), script("Subtitles", in: world, then: start)]
  }

  private static func script(_ name: String, in world: WKContentWorld, then call: String = "") -> WKUserScript {
    let source = Bundle.main.url(forResource: name, withExtension: "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    return WKUserScript(source: (source ?? "") + call, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
  }

  private static func jsonString(_ value: String) -> String {
    guard let data = try? JSONEncoder().encode(value) else { return "\"\"" }
    return String(decoding: data, as: UTF8.self)
  }
}

private struct WebView: PlatformViewRepresentable {
  let entryID: Int64
  let locale: Locale
  let baseURL: URL?
  let open: (URL) -> Void
  let store: ReaderStore
  let page: () -> String

  func makeCoordinator() -> Coordinator {
    Coordinator(store: store)
  }

  private func makeView(_ context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    // Feed markup must not ride on what the built-in browser is signed in to.
    configuration.websiteDataStore = .nonPersistent()
    configuration.preferences.isElementFullscreenEnabled = true
    configuration.setURLSchemeHandler(FontSchemeHandler(), forURLScheme: ArticleHTML.fontScheme)
    configuration.userContentController.addScriptMessageHandler(
      context.coordinator, contentWorld: Subtitles.world, name: Subtitles.handler)
    #if os(iOS)
      configuration.allowsInlineMediaPlayback = true
    #endif
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.navigationDelegate = context.coordinator
    view.uiDelegate = context.coordinator
    #if os(iOS)
      view.isOpaque = false
      view.backgroundColor = .systemBackground
    #endif
    return view
  }

  private func update(_ view: WKWebView, _ context: Context) {
    context.coordinator.open = open
    // The subtitle settings take effect on the video that is open.
    let coordinator = context.coordinator
    let subtitleLanguage = store.effectiveSubtitleLanguage
    guard coordinator.loadedID != entryID || coordinator.loadedLocale != locale || coordinator.loadedAI != store.ai
      || coordinator.loadedBilingual != store.bilingual
      || coordinator.loadedSubtitleLanguage != subtitleLanguage
    else { return }
    context.coordinator.loadedID = entryID
    context.coordinator.loadedLocale = locale
    context.coordinator.loadedAI = store.ai
    context.coordinator.loadedBilingual = store.bilingual
    context.coordinator.loadedSubtitleLanguage = subtitleLanguage
    let scripts = view.configuration.userContentController
    scripts.removeAllUserScripts()
    if !store.ai.baseURL.isEmpty {
      Subtitles.scripts(bilingual: store.bilingual, targetLanguage: subtitleLanguage, locale: locale)
        .forEach(scripts.addUserScript)
    }
    context.coordinator.pendingLoads += 1
    view.loadHTMLString(page(), baseURL: baseURL)
  }

  #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeView(context) }
    func updateNSView(_ view: WKWebView, context: Context) { update(view, context) }
  #else
    func makeUIView(context: Context) -> WKWebView { makeView(context) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, context) }
  #endif

  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
    let store: ReaderStore
    var loadedID: Int64?
    var loadedLocale: Locale?
    var loadedAI: AIModel?
    var loadedBilingual: Bool?
    var loadedSubtitleLanguage: SubtitleLanguage?
    /// Shows a page in the built-in browser.
    var open: (URL) -> Void = { _ in }
    /// Loads the app started that the policy below has not let through yet.
    var pendingLoads = 0

    init(store: ReaderStore) {
      self.store = store
    }

    /// Translates the lines `Subtitles.js` asks for, using the target language
    /// the page was loaded with.
    func userContentController(
      _ controller: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
      let payload = message.body as? [String: Any]
      let rawItems = (payload?["items"] as? [[String: String]]) ?? (message.body as? [[String: String]] ?? [])
      let lines = rawItems.compactMap { item in
        item["id"].flatMap { id in item["text"].map { SubtitleLine(id: id, text: $0) } }
      }
      let targetLanguage =
        (payload?["language"] as? String)
        .flatMap(SubtitleLanguage.init(rawValue:))
        .flatMap { $0 == .system ? nil : $0 }
        ?? loadedSubtitleLanguage ?? store.effectiveSubtitleLanguage
      do {
        return (try await store.translate(lines, to: targetLanguage), nil)
      } catch {
        return (nil, store.localizedDescription(for: error))
      }
    }

    /// The main frame only ever shows the page the app loaded: links open in
    /// the built-in browser and anything else the feed's markup tries (a
    /// refresh, a form) is refused. Embedded players navigate inside their own
    /// frames.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
      guard let frame = action.targetFrame else {
        if let url = action.request.url { open(url) }
        return .cancel
      }
      guard frame.isMainFrame else { return .allow }
      if action.navigationType == .linkActivated {
        if let url = action.request.url { open(url) }
        return .cancel
      }
      guard pendingLoads > 0 else { return .cancel }
      pendingLoads -= 1
      return .allow
    }

    /// Windows a player opens from script, such as "watch on YouTube".
    func webView(
      _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
      windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      if let url = action.request.url { open(url) }
      return nil
    }
  }
}
