import SwiftUI
import WebKit

/// The built-in browser: web pages open here instead of leaving the app for
/// the system browser.
@MainActor
@Observable
final class Browser: NSObject, WKNavigationDelegate, WKUIDelegate {
  let webView: WKWebView
  private(set) var address: URL?
  /// Where the page on screen comes from, which is what the bar shows. The web
  /// view's own address already names the next page while the old one is still
  /// up, and a page picks its own title, so neither is used for that.
  private(set) var site: String
  private(set) var canGoBack = false
  private(set) var canGoForward = false
  private(set) var isLoading = false
  private(set) var progress = 0.0
  private(set) var failure: String?
  @ObservationIgnored private var observations: [NSKeyValueObservation] = []

  init(url: URL) {
    let configuration = WKWebViewConfiguration()
    configuration.preferences.isElementFullscreenEnabled = true
    #if os(iOS)
      configuration.allowsInlineMediaPlayback = true
    #endif
    webView = WKWebView(frame: .zero, configuration: configuration)
    address = url
    site = Self.origin(of: url)
    super.init()
    webView.allowsBackForwardNavigationGestures = true
    webView.navigationDelegate = self
    webView.uiDelegate = self
    track(\.url)
    track(\.canGoBack)
    track(\.canGoForward)
    track(\.isLoading)
    track(\.estimatedProgress)
    load(url)
  }

  func load(_ url: URL) {
    webView.load(URLRequest(url: url))
  }

  func reloadOrStop() {
    if isLoading {
      webView.stopLoading()
    } else if webView.url == nil, let address {
      load(address)
    } else {
      webView.reload()
    }
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    site = webView.url.map(Self.origin) ?? ""
  }

  private static func origin(of url: URL) -> String {
    guard let host = url.host() else { return "" }
    let name = url.port.map { "\(host):\($0)" } ?? host
    return url.scheme == "https" ? name : "\(url.scheme ?? "")://\(name)"
  }

  private func track<Value>(_ keyPath: KeyPath<WKWebView, Value>) {
    observations.append(
      webView.observe(keyPath) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.sync() }
      })
  }

  private func sync() {
    address = webView.url ?? address
    canGoBack = webView.canGoBack
    canGoForward = webView.canGoForward
    isLoading = webView.isLoading
    progress = webView.estimatedProgress
  }

  /// Pages stay on the web: links to other apps (mail, phone, app stores) are
  /// not followed.
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    let scheme = action.request.url?.scheme?.lowercased() ?? ""
    return ["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    failure = nil
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
    // Not a failure: the load was stopped, or replaced by another one.
    if (error as? URLError)?.code == .cancelled || (error as NSError).domain == "WebKitErrorDomain" { return }
    failure = error.localizedDescription
  }

  /// Links meant for a new window open in this one.
  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if action.targetFrame == nil { webView.load(action.request) }
    return nil
  }
}

struct BrowserView: View {
  @Environment(Presentation.self) private var presentation
  let browser: Browser

  var body: some View {
    BrowserPage(webView: browser.webView)
      #if os(iOS)
        .ignoresSafeArea(edges: .bottom)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .overlay {
        if let failure = browser.failure {
          ContentUnavailableView("无法打开页面", systemImage: "wifi.exclamationmark", description: Text(failure))
            .background()
        }
      }
      .overlay(alignment: .top) {
        if browser.isLoading {
          ProgressView(value: browser.progress).progressViewStyle(.linear)
        }
      }
      .navigationTitle(browser.site)
      .toolbar {
        #if os(macOS)
          ToolbarItemGroup(placement: .navigation) {
            close
            back
            forward
          }
          ToolbarItemGroup {
            reload
            share
          }
        #else
          ToolbarItem(placement: .cancellationAction) { close }
          ToolbarItemGroup(placement: .bottomBar) {
            back
            Spacer()
            forward
            Spacer()
            share
            Spacer()
            reload
          }
        #endif
      }
  }

  private var close: some View {
    Button("关闭", systemImage: "xmark") { presentation.browser = nil }
  }

  private var back: some View {
    Button("后退", systemImage: "chevron.backward") { browser.webView.goBack() }
      .disabled(!browser.canGoBack)
  }

  private var forward: some View {
    Button("前进", systemImage: "chevron.forward") { browser.webView.goForward() }
      .disabled(!browser.canGoForward)
  }

  private var reload: some View {
    Button(
      LocalizedStringKey(browser.isLoading ? "停止" : "重新载入"),
      systemImage: browser.isLoading ? "xmark.circle" : "arrow.clockwise"
    ) {
      browser.reloadOrStop()
    }
  }

  @ViewBuilder private var share: some View {
    if let address = browser.address {
      ShareLink(item: address)
    }
  }
}

#if os(macOS)
  private struct BrowserPage: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
  }
#else
  private struct BrowserPage: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
  }
#endif

extension Browser: Identifiable {}
