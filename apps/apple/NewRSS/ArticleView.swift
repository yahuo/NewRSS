import ReaderCore
import SwiftUI
import WebKit

struct ArticleView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(\.openURL) private var openURL
  let entry: Entry

  /// Videos are embedded, so the page needs an origin the player accepts as a
  /// referrer; articles use their own address so relative links resolve.
  private static let appOrigin = URL(string: "https://app.newrss.reader/")

  var body: some View {
    WebView(entryID: entry.id, baseURL: entry.videoID == nil ? link : Self.appOrigin) {
      ArticleHTML.page(
        entry: entry, contentHTML: store.contentHTML(for: entry),
        dateText: entry.publishedAt.formatted(date: .abbreviated, time: .shortened))
    }
    #if os(iOS)
      .ignoresSafeArea(edges: .bottom)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      ToolbarItemGroup {
        Button(entry.isRead ? "标为未读" : "标为已读", systemImage: entry.isRead ? "circle" : "circle.fill") {
          store.setRead(entry.id, !entry.isRead)
        }
        if let link {
          ShareLink(item: link)
          Button("在浏览器中打开", systemImage: "safari") { openURL(link) }
        }
      }
    }
  }

  private var link: URL? {
    entry.url.flatMap(URL.init(string:))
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
  let page: () -> String

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  private func makeView(_ context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.preferences.isElementFullscreenEnabled = true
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
    guard context.coordinator.loadedID != entryID else { return }
    context.coordinator.loadedID = entryID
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

    /// Links leave the app; only the article itself and embedded players load here.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
      guard action.navigationType == .linkActivated, action.targetFrame?.isMainFrame != false,
        let url = action.request.url
      else { return .allow }
      open(url)
      return .cancel
    }

    /// `target="_blank"` links and the player's "watch on YouTube" button.
    func webView(
      _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
      windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      if let url = action.request.url { open(url) }
      return nil
    }

    private func open(_ url: URL) {
      guard url.scheme == "http" || url.scheme == "https" else { return }
      #if os(macOS)
        NSWorkspace.shared.open(url)
      #else
        UIApplication.shared.open(url)
      #endif
    }
  }
}
