import ReaderCore
import SwiftUI

/// The NewRSS server the starred articles are kept on and, on the Mac, the
/// keyboard shortcuts.
struct SettingsView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(\.dismiss) private var dismiss

  @State private var address = ""
  @State private var isWorking = false
  @State private var error: String?

  #if os(macOS)
    private static let shortcuts = [
      ("添加订阅", "⌘N"), ("刷新", "⌘R"), ("全部标为已读", "⇧⌘K"), ("仅显示未读 / 显示全部", "⇧⌘U"),
      ("收藏 / 取消收藏", "⌘D"), ("设置", "⌘,"),
    ]
  #endif

  var body: some View {
    Form {
      Section {
        TextField("地址", text: $address, prompt: Text("例如 192.168.1.10:8787"))
          .autocorrectionDisabled()
          #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
          #endif
          .onSubmit(save)
        Button("保存", action: save)
          .disabled(isWorking)
      } header: {
        Text("NewRSS 服务器")
      } footer: {
        status
      }
      #if os(macOS)
        Section("快捷键") {
          ForEach(Self.shortcuts, id: \.0) { name, keys in
            LabeledContent(name, value: keys)
          }
        }
      #endif
    }
    .formStyle(.grouped)
    .onAppear { address = store.server }
    #if os(macOS)
      .frame(width: 460)
      .fixedSize(horizontal: false, vertical: true)
    #else
      .navigationTitle("设置")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("完成") { dismiss() }
        }
      }
    #endif
  }

  @ViewBuilder private var status: some View {
    if let error {
      Text(error).foregroundStyle(.red)
    } else if isWorking {
      Text("正在读取 Read Later…")
    } else if store.server.isEmpty {
      Text("收藏的文章存进这台 NewRSS 的 Read Later，所有设备看到的是同一份。")
    } else if let error = store.syncError {
      Text(error).foregroundStyle(.red)
    } else {
      Text("已连接，Read Later 里有 \(store.starredCount) 篇。")
    }
  }

  private func save() {
    guard !isWorking else { return }
    isWorking = true
    error = nil
    Task {
      do {
        try await store.setServer(address)
        address = store.server
      } catch {
        self.error = error.localizedDescription
      }
      isWorking = false
    }
  }
}
