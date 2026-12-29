import ReaderCore
import SwiftUI

struct EntryListView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(Presentation.self) private var presentation
  @Environment(\.openURL) private var openURL
  @Binding var selection: Int64?

  var body: some View {
    List(store.entries, selection: $selection) { entry in
      EntryRow(entry: entry, showsFeed: showsFeed)
        .swipeActions(edge: .leading) {
          Button(entry.isRead ? "未读" : "已读", systemImage: entry.isRead ? "circle.fill" : "checkmark.circle") {
            store.setRead(entry.id, !entry.isRead)
          }
          .tint(.accentColor)
        }
        .contextMenu {
          Button(entry.isRead ? "标为未读" : "标为已读") { store.setRead(entry.id, !entry.isRead) }
          if let link = entry.url.flatMap(URL.init(string:)) {
            Button("在浏览器中打开") { openURL(link) }
          }
        }
    }
    .listStyle(.plain)
    .navigationTitle(store.scopeTitle)
    #if os(macOS)
      .navigationSplitViewColumnWidth(min: 300, ideal: 380)
    #else
      .navigationBarTitleDisplayMode(.inline)
      .refreshable { await store.refreshAll() }
    #endif
    .overlay {
      if store.feeds.isEmpty {
        ContentUnavailableView {
          Label("还没有订阅", systemImage: "dot.radiowaves.up.forward")
        } description: {
          Text("添加 RSS 地址、网站地址或 YouTube 频道")
        } actions: {
          Button("添加订阅") { presentation.addingFeed = true }
        }
      } else if store.entries.isEmpty {
        ContentUnavailableView(
          store.unreadOnly ? "没有未读" : "没有文章", systemImage: store.unreadOnly ? "checkmark.circle" : "tray")
      }
    }
    .toolbar {
      ToolbarItemGroup {
        Button(
          store.unreadOnly ? "显示全部" : "仅显示未读",
          systemImage: store.unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        ) {
          store.setUnreadOnly(!store.unreadOnly)
        }
        Button("全部标为已读", systemImage: "checkmark.circle") { store.markAllRead() }
          .disabled(!store.entries.contains { !$0.isRead })
      }
    }
  }

  private var showsFeed: Bool {
    if case .feed = store.scope { false } else { true }
  }
}

private struct EntryRow: View {
  let entry: Entry
  let showsFeed: Bool

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Circle()
        .fill(Color.accentColor)
        .frame(width: 8, height: 8)
        .opacity(entry.isRead ? 0 : 1)
        .padding(.top, 6)

      VStack(alignment: .leading, spacing: 3) {
        Text(entry.title)
          .font(.headline)
          .foregroundStyle(entry.isRead ? .secondary : .primary)
          .lineLimit(2)
        if !entry.summary.isEmpty, entry.videoID == nil {
          Text(entry.summary)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Text(caption)
          .font(.caption)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)

      if let image = entry.imageURL.flatMap(URL.init(string:)) {
        AsyncImage(url: image) { phase in
          if let image = phase.image {
            image.resizable().aspectRatio(contentMode: .fill)
          } else {
            Rectangle().fill(.quaternary)
          }
        }
        .frame(width: entry.videoID == nil ? 60 : 96, height: entry.videoID == nil ? 60 : 54)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay {
          if entry.videoID != nil {
            Image(systemName: "play.fill").foregroundStyle(.white)
          }
        }
      }
    }
    .padding(.vertical, 4)
  }

  private var caption: String {
    let time = entry.publishedAt.formatted(.relative(presentation: .named))
    return showsFeed ? "\(entry.feedTitle) · \(time)" : time
  }
}
