import ReaderCore
import SwiftUI

/// The subscriptions as a file, the NewRSS server the starred articles are kept
/// on, the model that translates video subtitles and, on the Mac, the keyboard
/// shortcuts.
struct SettingsView: View {
  @Environment(ReaderStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @Environment(\.locale) private var locale

  @State private var subscriptionURL = ""
  @State private var isSyncingSubscriptions = false
  @State private var subscriptionError: String?
  @State private var address = ""
  @State private var isWorking = false
  @State private var error: String?
  @State private var importing = false
  @State private var exporting = false
  @State private var ai = AIModel()
  @State private var isTryingAI = false
  @State private var aiError: String?
  @State private var models: [String] = []
  @State private var subtitleLanguage: SubtitleLanguage?
  @State private var bilingual = false
  @State private var languageError: String?
  @FocusState private var editing: Field?

  private enum Field { case baseURL, apiKey }

  #if os(macOS)
    private static let shortcuts: [(id: String, name: LocalizedStringKey, keys: String)] = [
      ("add", "添加订阅", "⌘N"),
      ("refresh", "刷新", "⌘R"),
      ("markAllRead", "全部标为已读", "⇧⌘K"),
      ("unread", "仅显示未读 / 显示全部", "⇧⌘U"),
      ("star", "收藏 / 取消收藏", "⌘D"),
      ("settings", "设置", "⌘,"),
    ]
  #endif

  var body: some View {
    Form {
      Section {
        Picker(
          "界面语言",
          selection: Binding(
            get: { store.language },
            set: { language in
              languageError = nil
              do {
                try store.setLanguage(language)
              } catch {
                languageError = store.localizedDescription(for: error)
              }
            })
        ) {
          Text("跟随系统").tag(InterfaceLanguage.system)
          Text(verbatim: "简体中文").tag(InterfaceLanguage.simplifiedChinese)
          Text(verbatim: "English").tag(InterfaceLanguage.english)
        }
      } footer: {
        if let languageError {
          Text(languageError).foregroundStyle(.red)
        }
      }
      Section {
        #if os(iOS)
          VStack(alignment: .leading, spacing: 6) {
            Text("在线订阅地址")
              .font(.subheadline)
              .foregroundStyle(.secondary)
            TextField(
              "在线订阅地址",
              text: $subscriptionURL,
              prompt: Text(verbatim: "http://192.168.1.10:8787/subscriptions.opml"),
              axis: .vertical
            )
            .labelsHidden()
            .lineLimit(1...3)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            .disabled(isSyncingSubscriptions)
            .onChange(of: subscriptionURL) { _, newValue in
              let cleaned = newValue
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
              if cleaned != newValue { subscriptionURL = cleaned }
            }
          }
        #else
          TextField(
            "在线订阅地址",
            text: $subscriptionURL,
            prompt: Text(verbatim: "http://192.168.1.10:8787/subscriptions.opml")
          )
          .autocorrectionDisabled()
          .disabled(isSyncingSubscriptions)
        #endif
        Button("导入 OPML…") { importing = true }
        Button("导出 OPML…") { exporting = true }
          .disabled(store.feeds.isEmpty)
      } header: {
        Text("settings.subscriptions")
      } footer: {
        subscriptionsStatus
      }
      Section {
        TextField("地址", text: $address, prompt: Text("例如 192.168.1.10:8787"))
          .autocorrectionDisabled()
          #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
          #endif
      } header: {
        Text("NewRSS 服务器")
      } footer: {
        status
      }
      Section {
        // A phone's form shows no label for a bare text field.
        LabeledContent("Base URL") {
          TextField("Base URL", text: $ai.baseURL, prompt: Text(verbatim: "https://api.example.com/v1"))
            .labelsHidden()
            .focused($editing, equals: .baseURL)
            #if os(iOS)
              .keyboardType(.URL)
              .modifier(Sideways())
            #endif
        }
        LabeledContent("API Key") {
          SecureField("API Key", text: $ai.apiKey, prompt: Text("不需要时留空"))
            .labelsHidden()
            .focused($editing, equals: .apiKey)
        }
        LabeledContent("模型") {
          HStack {
            TextField("模型", text: $ai.name, prompt: Text("模型名"))
              .labelsHidden()
            if !models.isEmpty {
              Menu {
                Picker("模型", selection: $ai.name) {
                  ForEach(models, id: \.self) { Text($0) }
                }
                .pickerStyle(.inline)
              } label: {
                Label("选择模型", systemImage: "chevron.up.chevron.down").labelStyle(.iconOnly)
              }
              .menuIndicator(.hidden)
              .fixedSize()
            }
          }
        }
      } header: {
        Text("AI 模型")
      } footer: {
        aiStatus.multilineTextAlignment(.leading)
      }
      .multilineTextAlignment(.trailing)
      .autocorrectionDisabled()
      #if os(iOS)
        .textInputAutocapitalization(.never)
        .labeledContentStyle(OneLine())
      #endif
      Section {
        Picker(
          "目标语言",
          selection: Binding(
            get: { subtitleLanguage ?? store.effectiveSubtitleLanguage },
            set: { if $0 != (subtitleLanguage ?? store.effectiveSubtitleLanguage) { subtitleLanguage = $0 } }
          )
        ) {
          ForEach(SubtitleLanguage.allCases) { language in
            Text(verbatim: language.nativeName).tag(language)
          }
        }
        Picker("字幕样式", selection: $bilingual) {
          Text("仅译文").tag(false)
          Text("双语").tag(true)
        }
      } header: {
        Text("字幕")
      } footer: {
        Text("选仅译文时，还没有译文的字幕先显示原文。")
      }
      #if os(macOS)
        Section("快捷键") {
          ForEach(Self.shortcuts, id: \.id) { shortcut in
            LabeledContent(shortcut.name, value: shortcut.keys)
          }
        }
        Section {
        } footer: {
          Button("完成", action: finish)
            .keyboardShortcut(.defaultAction)
            .disabled(isWorking || isTryingAI || isSyncingSubscriptions)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
      #endif
    }
    .formStyle(.grouped)
    .opmlPanels(importing: $importing, exporting: $exporting)
    .onAppear {
      subscriptionURL = store.subscriptionURL
      address = store.server
      ai = store.ai
      subtitleLanguage = store.subtitleLanguage
      bilingual = store.bilingual
    }
    .onChange(of: ai.baseURL) {
      // The saved key and model belong to the saved address: no other may get the key.
      guard ai.baseURL != store.ai.baseURL else { return }
      if ai.apiKey == store.ai.apiKey { ai.apiKey = "" }
      if ai.name == store.ai.name { ai.name = "" }
    }
    .task(id: editing == nil ? [ai.baseURL, ai.apiKey] : nil) {
      // Not while typing: the key must not go to half an address. The list is a convenience: without
      // one the name is typed.
      guard editing == nil else { return }
      let found = ai.baseURL.isEmpty ? [] : (try? await store.models(of: ai)) ?? []
      if !Task.isCancelled { models = found }
    }
    #if os(macOS)
      .frame(width: 460)
      .fixedSize(horizontal: false, vertical: true)
    #else
      .navigationTitle(AppStrings.string("设置", locale: locale))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("完成", action: finish)
            .disabled(isWorking || isTryingAI || isSyncingSubscriptions)
        }
      }
    #endif
  }

  @ViewBuilder private var subscriptionsStatus: some View {
    if let subscriptionError {
      Text(subscriptionError).foregroundStyle(.red)
    } else if isSyncingSubscriptions {
      Text("正在读取在线订阅列表…")
    } else if let error = store.subscriptionsSyncError {
      Text(error).foregroundStyle(.red)
    } else {
      Text("填写后，本机订阅与该列表保持一致，本机多出的订阅会被删除。")
    }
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
      Text(AppStrings.string("已连接，Read Later 里有 \(store.starredCount) 篇。", locale: locale))
    }
  }

  @ViewBuilder private var aiStatus: some View {
    if let aiError {
      Text(aiError).foregroundStyle(.red)
    } else if isTryingAI {
      Text("正在试译…")
    } else if store.ai.baseURL.isEmpty {
      Text("填好后，看 YouTube 视频时自动翻译字幕。使用 OpenAI 兼容接口。")
    } else {
      Text("看 YouTube 视频时自动翻译字幕，用播放器的字幕按钮开关。")
    }
  }

  /// Saves what was changed and closes. An error keeps the page open; what was
  /// saved in spite of it counts as unchanged the next time.
  private func finish() {
    Task {
      do {
        if let subtitleLanguage, subtitleLanguage != store.subtitleLanguage {
          try store.setSubtitleLanguage(subtitleLanguage)
        }
        if bilingual != store.bilingual { try store.setBilingual(bilingual) }
      } catch {
        aiError = store.localizedDescription(for: error)
        return
      }
      async let subscriptions = saveSubscriptions()
      async let server = saveServer()
      async let model = saveAI()
      if await (subscriptions, server, model) == (true, true, true) { dismiss() }
    }
  }

  private func saveSubscriptions() async -> Bool {
    subscriptionError = nil
    let submitted = subscriptionURL
    guard submitted != store.subscriptionURL else { return true }
    isSyncingSubscriptions = true
    defer { isSyncingSubscriptions = false }
    do {
      try await store.setSubscriptionURL(submitted)
      if subscriptionURL == submitted {
        subscriptionURL = store.subscriptionURL
      }
      return true
    } catch {
      subscriptionError = store.localizedDescription(for: error)
      return false
    }
  }

  private func saveServer() async -> Bool {
    error = nil
    guard address != store.server else { return true }
    isWorking = true
    defer { isWorking = false }
    do {
      try await store.setServer(address)
      address = store.server
      return store.syncError == nil
    } catch {
      self.error = store.localizedDescription(for: error)
      return false
    }
  }

  private func saveAI() async -> Bool {
    aiError = nil
    let old = store.ai
    guard ai != old else { return true }
    isTryingAI = true
    defer { isTryingAI = false }
    do {
      try await store.setAI(ai)
      return true
    } catch {
      if store.ai != old { ai = store.ai }
      aiError = store.localizedDescription(for: error)
      return false
    }
  }
}

#if os(iOS)
  /// Lets a finger slide a text field that is longer than its place.
  private struct Sideways: ViewModifier {
    func body(content: Content) -> some View {
      ScrollView(.horizontal, showsIndicators: false) {
        content.fixedSize()
      }
      .defaultScrollAnchor(.trailing)
    }
  }

  /// The form's own style puts a long value on a line below its label.
  private struct OneLine: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
      HStack {
        configuration.label
        configuration.content
      }
    }
  }
#endif
