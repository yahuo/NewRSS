import ReaderCore
import SwiftUI

/// Sheets and file panels that both toolbar buttons and menu commands open.
@MainActor
@Observable
final class Presentation {
  var addingFeed = false
  var importing = false
  var exporting = false
  var showingSettings = false
  /// The starred entry the user is asked about before it is deleted.
  var unstarring: Entry?
  /// The built-in browser, while a page is open in it.
  var browser: Browser?

  /// Shows a web page in the built-in browser.
  func open(_ url: URL) {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
    if let browser {
      browser.load(url)
    } else {
      browser = Browser(url: url)
    }
  }

  /// Stars an entry, or asks before deleting it from the server's Read Later.
  /// Without a server it shows where to set one.
  func toggleStar(_ entry: Entry, in store: ReaderStore) {
    if store.server.isEmpty {
      showingSettings = true
    } else if store.isStarred(entry) {
      unstarring = entry
    } else {
      Task { await store.star(entry) }
    }
  }
}

@main
struct NewRSSApp: App {
  private let store: Result<ReaderStore, any Error>
  @State private var presentation = Presentation()

  init() {
    store = Result { try ReaderStore(databasePath: ReaderStore.defaultDatabasePath()) }
    #if os(iOS)
      // Bar titles are drawn by UIKit, outside the reach of the font set on the views.
      if Typeface.isAvailable {
        let bar = UINavigationBar.appearance()
        bar.titleTextAttributes = [.font: Typeface.font(size: 17, weight: .semibold)]
        bar.largeTitleTextAttributes = [.font: Typeface.font(size: 34, weight: .bold)]
      }
    #endif
  }

  var body: some Scene {
    #if os(macOS)
      Window("NewRSS", id: "main") { root }
        .defaultSize(width: 1180, height: 760)
        .commands { ReaderCommands(store: try? store.get(), presentation: presentation) }
      Settings {
        if case .success(let store) = store {
          SettingsView().environment(store).typeface()
        }
      }
    #else
      WindowGroup { root }
    #endif
  }

  @ViewBuilder private var root: some View {
    switch store {
    case .success(let store):
      RootView().environment(store).environment(presentation).typeface()
    case .failure(let error):
      ContentUnavailableView(
        "无法打开数据库", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription)
      )
      .typeface()
    }
  }
}

#if os(macOS)
  struct ReaderCommands: Commands {
    let store: ReaderStore?
    let presentation: Presentation

    var body: some Commands {
      CommandGroup(replacing: .newItem) {
        Button("添加订阅…") { presentation.addingFeed = true }
          .keyboardShortcut("n")
        Divider()
        Button("导入 OPML…") { presentation.importing = true }
        Button("导出 OPML…") { presentation.exporting = true }
      }
      CommandMenu("阅读") {
        Button("刷新") {
          Task { await store?.refreshAll() }
        }
        .keyboardShortcut("r")
        Button("全部标为已读") { store?.markAllRead() }
          .keyboardShortcut("k", modifiers: [.command, .shift])
        Button(store?.unreadOnly == false ? "仅显示未读" : "显示全部") {
          if let store { store.setUnreadOnly(!store.unreadOnly) }
        }
        .keyboardShortcut("u", modifiers: [.command, .shift])
      }
    }
  }
#endif
