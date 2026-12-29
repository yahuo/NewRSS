import ReaderCore
import SwiftUI

/// Sheets and file panels that both toolbar buttons and menu commands open.
@MainActor
@Observable
final class Presentation {
  var addingFeed = false
  var importing = false
  var exporting = false
}

@main
struct NewRSSApp: App {
  private let store: Result<ReaderStore, any Error>
  @State private var presentation = Presentation()

  init() {
    store = Result { try ReaderStore(databasePath: ReaderStore.defaultDatabasePath()) }
  }

  var body: some Scene {
    #if os(macOS)
      Window("NewRSS", id: "main") { root }
        .defaultSize(width: 1180, height: 760)
        .commands { ReaderCommands(store: try? store.get(), presentation: presentation) }
    #else
      WindowGroup { root }
    #endif
  }

  @ViewBuilder private var root: some View {
    switch store {
    case .success(let store):
      RootView().environment(store).environment(presentation)
    case .failure(let error):
      ContentUnavailableView(
        "无法打开数据库", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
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
