import ReaderCore
import SwiftUI

struct RootView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(Presentation.self) private var presentation
  @Environment(\.scenePhase) private var scenePhase
  #if os(macOS)
    @Environment(\.openSettings) private var openSettings
  #endif

  @State private var scope: Scope? = .all
  @State private var entryID: Int64?
  @State private var lastRefresh = Date.distantPast

  private static let refreshInterval: TimeInterval = 30 * 60

  var body: some View {
    @Bindable var presentation = presentation
    @Bindable var store = store

    NavigationSplitView {
      SidebarView(selection: $scope)
    } content: {
      EntryListView(selection: $entryID)
    } detail: {
      ZStack {
        if let entry = store.entries.first(where: { $0.id == entryID }) {
          ArticleView(entry: entry)
        } else {
          ContentUnavailableView("未选择文章", systemImage: "doc.text")
        }
        #if os(macOS)
          // The browser covers the article, which keeps its place underneath.
          if let browser = presentation.browser {
            BrowserView(browser: browser)
          }
        #endif
      }
    }
    #if os(iOS)
      .fullScreenCover(item: $presentation.browser) { browser in
        NavigationStack { BrowserView(browser: browser) }
          .environment(\.locale, store.effectiveLocale)
      }
    #endif
    .onChange(of: scope) { _, new in
      guard let new else { return }
      entryID = nil
      presentation.browser = nil
      store.show(new)
    }
    .onChange(of: store.scope) { _, new in
      if scope != nil { scope = new }
    }
    .onChange(of: store.entries) { _, entries in
      if let entryID, !entries.contains(where: { $0.id == entryID }) {
        self.entryID = nil
      }
    }
    .onChange(of: entryID) { _, new in
      presentation.browser = nil
      if let new { store.setRead(new, true) }
    }
    .sheet(isPresented: $presentation.addingFeed) {
      AddFeedSheet()
        .environment(\.locale, store.effectiveLocale)
    }
    #if os(iOS)
      .sheet(isPresented: $presentation.showingSettings) {
        NavigationStack { SettingsView() }
          .environment(\.locale, store.effectiveLocale)
      }
    #else
      .onChange(of: presentation.showingSettings) { _, wanted in
        guard wanted else { return }
        presentation.showingSettings = false
        openSettings()
      }
    #endif
    .confirmationDialog(
      "从 Read Later 里删除这篇文章？",
      isPresented: .init(get: { presentation.unstarring != nil }, set: { if !$0 { presentation.unstarring = nil } }),
      titleVisibility: .visible
    ) {
      Button("删除", role: .destructive) {
        if let entry = presentation.unstarring {
          Task { await store.unstar(entry) }
        }
      }
    } message: {
      Text("收藏存在 NewRSS 服务器上，删除后所有设备都不再有这一篇。")
    }
    #if os(macOS)
      .opmlPanels(importing: $presentation.importing, exporting: $presentation.exporting)
    #endif
    .alert("出错了", isPresented: .init(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
      Button("好") {}
    } message: {
      Text(store.errorMessage ?? "")
    }
    .task {
      // Refresh on launch, then on a timer for as long as the window lives.
      while !Task.isCancelled {
        await refresh()
        try? await Task.sleep(for: .seconds(Self.refreshInterval))
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active, Date().timeIntervalSince(lastRefresh) > Self.refreshInterval {
        Task { await refresh() }
      }
    }
  }

  private func refresh() async {
    lastRefresh = Date()
    await store.refreshAll()
  }
}
