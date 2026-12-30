import ReaderCore
import SwiftUI

struct SidebarView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(Presentation.self) private var presentation
  @Binding var selection: Scope?

  @State private var collapsed: Set<String> = []
  @State private var editing: Edit?
  @State private var text = ""
  @State private var deleting: Feed?
  @State private var pendingFolderOrder: [String]?
  @State private var reorderTicket: UInt64 = 0
  @State private var listSyncToken = 0

  private enum FolderSectionItem: Identifiable, Hashable {
    case folder(String)
    case feed(Feed)

    var id: Scope {
      switch self {
      case .folder(let name): .folder(name)
      case .feed(let feed): .feed(feed.id)
      }
    }
  }

  /// What the name prompt is editing.
  private enum Edit {
    case feedTitle(Feed)
    case folderName(String)
    case newFolder(Feed)

    var title: LocalizedStringKey {
      switch self {
      case .feedTitle: "重命名订阅"
      case .folderName: "重命名文件夹"
      case .newFolder: "新建文件夹"
      }
    }
  }

  private var displayedFolders: [String] {
    guard let pending = pendingFolderOrder,
      pending.count == store.folders.count,
      Set(pending) == Set(store.folders)
    else {
      return store.folders
    }
    return pending
  }

  private var folderSectionItems: [FolderSectionItem] {
    var items: [FolderSectionItem] = []
    for folder in displayedFolders {
      items.append(.folder(folder))
      if !collapsed.contains(folder) {
        for feed in store.feeds(inFolder: folder) {
          items.append(.feed(feed))
        }
      }
    }
    return items
  }

  var body: some View {
    let items = folderSectionItems
    List(selection: $selection) {
      Label {
        HStack(spacing: 4) {
          Text(store.title(for: .all))
          if let error = store.subscriptionsSyncError {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .help(error)
          }
        }
      } icon: {
        Image(systemName: "tray.full")
      }
      .badge(count: store.totalUnread)
      .tag(Scope.all)
      Label {
        HStack(spacing: 4) {
          Text(store.title(for: .starred))
          if let error = store.syncError {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .help(error)
          }
        }
      } icon: {
        Image(systemName: "star")
      }
      .badge(count: store.starredCount)
      .tag(Scope.starred)

      ForEach(items) { item in
        switch item {
        case .folder(let folder):
          folderRow(folder)
        case .feed(let feed):
          feedRow(feed)
            .padding(.leading, 18)
            .moveDisabled(true)
        }
      }
      .onMove { source, destination in
        moveFolder(in: items, from: source, to: destination)
      }
      .id(listSyncToken)
      ForEach(store.feeds(inFolder: "")) { feed in
        feedRow(feed)
      }
    }
    .navigationTitle(Text(verbatim: "NewRSS"))
    #if os(macOS)
      .navigationSplitViewColumnWidth(min: 200, ideal: 240)
    #endif
    .toolbar {
      #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
          Button("设置", systemImage: "gearshape") { presentation.showingSettings = true }
        }
      #endif
      ToolbarItemGroup {
        if store.isRefreshing {
          ProgressView().controlSize(.small)
        } else {
          Button("刷新", systemImage: "arrow.clockwise") {
            Task { await store.refreshAll() }
          }
        }
        #if os(macOS)
          Menu("更多", systemImage: "ellipsis.circle") {
            Button("导入 OPML…", systemImage: "square.and.arrow.down") { presentation.importing = true }
            Button("导出 OPML…", systemImage: "square.and.arrow.up") { presentation.exporting = true }
          }
        #endif
        Button("添加订阅", systemImage: "plus") { presentation.addingFeed = true }
      }
    }
    .alert(editing?.title ?? LocalizedStringKey(""), isPresented: .init(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
      TextField("名称", text: $text)
      Button("取消", role: .cancel) {}
      Button("好") { commitEdit() }
    }
    .confirmationDialog(
      LocalizedStringKey("取消订阅“\(deleting?.title ?? "")”？"),
      isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      titleVisibility: .visible
    ) {
      Button("取消订阅", role: .destructive) {
        if let deleting {
          Task { await store.delete(deleting) }
        }
      }
    } message: {
      Text("它的文章和已读记录会一并删除。")
    }
  }

  private func moveFolder(in items: [FolderSectionItem], from source: IndexSet, to destination: Int) {
    guard let fromIndex = source.first, items.indices.contains(fromIndex),
      case .folder(let movedFolder) = items[fromIndex]
    else { return }
    let clampedDestination = min(max(destination, 0), items.count)
    let foldersBefore = items.prefix(clampedDestination).reduce(into: 0) { count, item in
      if case .folder(let name) = item, name != movedFolder {
        count += 1
      }
    }
    let current = displayedFolders
    var next = current
    guard next.contains(movedFolder) else { return }
    next.removeAll { $0 == movedFolder }
    next.insert(movedFolder, at: min(foldersBefore, next.count))
    guard next != current else {
      // If UIKit visually moved an expanded folder row among its own child feeds without
      // changing folder order, resync the ForEach so the row returns above its children.
      if clampedDestination != fromIndex && clampedDestination != fromIndex + 1 {
        listSyncToken &+= 1
      }
      return
    }
    pendingFolderOrder = next
    reorderTicket &+= 1
    let ticket = reorderTicket
    Task {
      await store.reorderFolders(next)
      if reorderTicket == ticket {
        pendingFolderOrder = nil
      }
    }
  }

  private func folderRow(_ folder: String) -> some View {
    HStack(spacing: 6) {
      Button {
        collapsed.formSymmetricDifference([folder])
      } label: {
        Image(systemName: collapsed.contains(folder) ? "chevron.right" : "chevron.down")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .frame(width: 14, height: 22)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityLabel(LocalizedStringKey(collapsed.contains(folder) ? "展开文件夹" : "折叠文件夹"))
      Label(folder, systemImage: "folder")
      Spacer(minLength: 0)
    }
    .contentShape(Rectangle())
    .badge(count: store.unreadCount(inFolder: folder))
    .tag(Scope.folder(folder))
    #if os(iOS)
      .onDrag {
        NSItemProvider(object: folder as NSString)
      }
    #endif
    .contextMenu {
      Button("重命名…") {
        text = folder
        editing = .folderName(folder)
      }
    }
  }

  private func feedRow(_ feed: Feed) -> some View {
    Label {
      HStack(spacing: 4) {
        Text(feed.title).lineLimit(1)
        if let error = feed.lastError {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
            .help(error)
        }
      }
    } icon: {
      if let logo = store.icons[feed.id].flatMap(Image.init(data:)) {
        logo.resizable().scaledToFit()
          .frame(width: Self.logoSize, height: Self.logoSize)
          .clipShape(RoundedRectangle(cornerRadius: 4))
      } else {
        Image(systemName: feed.isYouTube ? "play.rectangle.fill" : "dot.radiowaves.up.forward")
          .foregroundStyle(feed.isYouTube ? Color.red : Color.accentColor)
      }
    }
    .badge(count: feed.unreadCount)
    .tag(Scope.feed(feed.id))
    .contextMenu {
      Button("刷新") {
        Task { await store.refresh(feed) }
      }
      Button("重命名…") {
        text = feed.title
        editing = .feedTitle(feed)
      }
      Menu("移动到") {
        Button("不放入文件夹") { Task { await store.move(feed, toFolder: "") } }
          .disabled(feed.folder.isEmpty)
        ForEach(store.folders, id: \.self) { folder in
          Button(folder) { Task { await store.move(feed, toFolder: folder) } }
            .disabled(feed.folder == folder)
        }
        Divider()
        Button("新建文件夹…") {
          text = ""
          editing = .newFolder(feed)
        }
      }
      if let error = feed.lastError {
        Divider()
        Text("上次刷新失败：\(error)")
      }
      Divider()
      Button("取消订阅…", role: .destructive) { deleting = feed }
    }
  }

  #if os(macOS)
    private static let logoSize: CGFloat = 16
  #else
    private static let logoSize: CGFloat = 22
  #endif

  private func commitEdit() {
    let current = editing
    let value = text
    editing = nil
    Task {
      switch current {
      case .feedTitle(let feed): await store.rename(feed, to: value)
      case .folderName(let folder): await store.renameFolder(folder, to: value)
      case .newFolder(let feed): await store.move(feed, toFolder: value)
      case nil: break
      }
    }
  }
}

extension Image {
  fileprivate init?(data: Data) {
    #if os(macOS)
      guard let image = NSImage(data: data) else { return nil }
      self.init(nsImage: image)
    #else
      guard let image = UIImage(data: data) else { return nil }
      self.init(uiImage: image)
    #endif
  }
}
