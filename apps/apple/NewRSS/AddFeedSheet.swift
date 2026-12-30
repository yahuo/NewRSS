import ReaderCore
import SwiftUI

struct AddFeedSheet: View {
  @Environment(ReaderStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @Environment(\.locale) private var locale

  @State private var address = ""
  @State private var folder = ""
  @State private var newFolder = ""
  @State private var isWorking = false
  @State private var error: String?

  /// Picker tag for "type a new folder name".
  private static let newFolderTag = "\u{0}new"

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("地址", text: $address, prompt: Text("RSS、网站或 YouTube 频道地址"))
            .autocorrectionDisabled()
            #if os(iOS)
              .textInputAutocapitalization(.never)
              .keyboardType(.URL)
            #endif
            .onSubmit(subscribe)
        } footer: {
          Text("YouTube 支持频道地址、@handle 和播放列表地址。填 OPML 地址会订阅其中全部订阅源。")
        }
        Section {
          Picker("文件夹", selection: $folder) {
            Text("无").tag("")
            ForEach(store.folders, id: \.self) { Text($0).tag($0) }
            Text("新建…").tag(Self.newFolderTag)
          }
          if folder == Self.newFolderTag {
            TextField("文件夹名称", text: $newFolder)
          }
        }
        if let error {
          Section {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
          }
        }
      }
      .formStyle(.grouped)
      .navigationTitle(AppStrings.string("添加订阅", locale: locale))
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          if isWorking {
            ProgressView().controlSize(.small)
          } else {
            Button("订阅", action: subscribe)
              .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
          }
        }
      }
    }
    #if os(macOS)
      .frame(width: 440)
    #endif
  }

  private func subscribe() {
    guard !isWorking, !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
    isWorking = true
    error = nil
    Task {
      do {
        try await store.addFeed(address, folder: folder == Self.newFolderTag ? newFolder : folder)
        dismiss()
      } catch {
        self.error = store.localizedDescription(for: error)
      }
      isWorking = false
    }
  }
}
