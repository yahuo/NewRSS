import ReaderCore
import SwiftUI
import WebKit

struct ArticleView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(Presentation.self) private var presentation
  let entry: Entry

  private static let appOrigin = URL(string: "http://app.newrss.reader/")

  /// The address the page is given. Videos are embedded, so theirs is an
  /// origin the player accepts as a referrer; articles use their own so
  /// relative links resolve. Both are http ones: WebKit keeps a page with an
  /// https address from loading the fonts, which come from the app's own scheme.
  private var pageURL: URL? {
    guard entry.videoID == nil, let url = entry.webURL,
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return Self.appOrigin }
    parts.scheme = "http"
    return parts.url
  }

  var body: some View {
    WebView(entryID: entry.id, baseURL: pageURL, open: presentation.open) {
      ArticleHTML.page(
        entry: entry, contentHTML: store.contentHTML(for: entry),
        dateText: entry.publishedAt.formatted(date: .abbreviated, time: .shortened))
    }
    #if os(iOS)
      .ignoresSafeArea(edges: .bottom)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      // On the Mac the browser covers this view and brings its own buttons.
      if presentation.browser == nil {
        ToolbarItemGroup {
          Button(entry.isRead ? "标为未读" : "标为已读", systemImage: entry.isRead ? "circle" : "circle.fill") {
            store.setRead(entry.id, !entry.isRead)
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

private struct WebView: PlatformViewRepresentable {
  let entryID: Int64
  let baseURL: URL?
  let open: (URL) -> Void
  let page: () -> String

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  private func makeView(_ context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.preferences.isElementFullscreenEnabled = true
    configuration.setURLSchemeHandler(FontSchemeHandler(), forURLScheme: ArticleHTML.fontScheme)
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
    guard context.coordinator.loadedID != entryID else { return }
    context.coordinator.loadedID = entryID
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

  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    var loadedID: Int64?
    /// Shows a page in the built-in browser.
    var open: (URL) -> Void = { _ in }
    /// Loads the app started that the policy below has not let through yet.
    var pendingLoads = 0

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
