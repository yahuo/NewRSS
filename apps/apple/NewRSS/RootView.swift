import ReaderCore
import SwiftUI
import UniformTypeIdentifiers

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
  @State private var notice: String?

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
    .onChange(of: entryID) { _, new in
      presentation.browser = nil
      if let new { store.setRead(new, true) }
    }
    .sheet(isPresented: $presentation.addingFeed) {
      AddFeedSheet()
    }
    #if os(iOS)
      .sheet(isPresented: $presentation.showingSettings) {
        NavigationStack { SettingsView() }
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
    .fileImporter(isPresented: $presentation.importing, allowedContentTypes: [.opml, .xml]) { result in
      importOPML(result)
    }
    .fileExporter(
      isPresented: $presentation.exporting, document: OPMLDocument(data: store.exportOPML()), contentType: .opml,
      defaultFilename: "NewRSS"
    ) { result in
      if case .failure(let error) = result { store.errorMessage = error.localizedDescription }
    }
    .alert("出错了", isPresented: .init(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
      Button("好") {}
    } message: {
      Text(store.errorMessage ?? "")
    }
    .alert(notice ?? "", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
      Button("好") {}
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

  private func importOPML(_ result: Result<URL, any Error>) {
    do {
      let url = try result.get()
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let added = try store.importOPML(Data(contentsOf: url))
      notice = added == 0 ? "没有新的订阅" : "已导入 \(added) 个订阅"
      Task { await refresh() }
    } catch {
      store.errorMessage = error.localizedDescription
    }
  }
}

extension UTType {
  static let opml = UTType(filenameExtension: "opml", conformingTo: .xml) ?? .xml
}

struct OPMLDocument: FileDocument {
  static let readableContentTypes: [UTType] = [.opml]
  var data: Data

  init(data: Data) {
    self.data = data
  }

  init(configuration: ReadConfiguration) throws {
    data = configuration.file.regularFileContents ?? Data()
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}
