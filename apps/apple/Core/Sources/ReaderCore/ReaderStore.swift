import Foundation
import Observation

/// App state: subscriptions, the visible entry list and every action on them.
@MainActor
@Observable
public final class ReaderStore {
  public private(set) var feeds: [Feed] = []
  /// A snapshot: entries read while it is shown stay in it until the scope or
  /// the unread filter changes.
  public private(set) var entries: [Entry] = []
  public private(set) var scope: Scope = .all
  public private(set) var unreadOnly = true
  public private(set) var isRefreshing = false
  /// Feed logos as PNG data, by feed id. Feeds without one are absent.
  public private(set) var icons: [Int64: Data] = [:]
  /// The NewRSS server whose Read Later holds the starred articles; empty
  /// when none is set.
  public private(set) var server = ""
  /// Why Read Later could not be read the last time.
  public private(set) var syncError: String?
  /// The hosted subscriptions OPML URL on a NewRSS server; empty when none is set.
  public private(set) var subscriptionURL = ""
  /// Why the hosted subscriptions list could not be read the last time.
  public private(set) var subscriptionsSyncError: String?
  /// What translates video subtitles.
  public private(set) var ai = AIModel()
  /// Whether subtitles show the original line above the translated one.
  public private(set) var bilingual = false
  /// The explicitly chosen subtitle target language; `nil` uses the OS language.
  public private(set) var subtitleLanguage: SubtitleLanguage?
  /// The chosen interface language; `.system` follows the OS.
  public private(set) var language: InterfaceLanguage = .system
  /// Set when an action fails; the UI shows and clears it.
  public var errorMessage: String?

  private let database: Database
  private let fetcher: FeedFetcher
  private let preferredLanguages: () -> [String]
  private var isLoadingIcons = false
  /// The server's ids of the saved articles, by their address.
  private var saved: [String: Int64] = [:]
  /// Addresses the server is fetching into its Read Later right now.
  private var saving: Set<String> = []
  private var sync: Task<Void, Never>?
  private var syncWanted = false
  /// Incremented whenever the hosted subscription URL changes or is cleared, invalidating in-flight requests.
  private var subscriptionEpoch: UInt64 = 0
  /// Incremented whenever a new `setSubscriptionURL` call starts so superseded connect calls are discarded.
  private var subscriptionConfigTicket: UInt64 = 0
  /// Incremented whenever a hosted subscription mutation is applied locally.
  private var subscriptionMutationGen: UInt64 = 0
  /// Number of hosted subscription write operations currently queued or running.
  private var activeHostedMutations = 0
  /// Serializes hosted subscription syncs and mutations so earlier GETs cannot overwrite later edits.
  private var subscriptionQueueTail: Task<Void, Never>?
  /// Persisted custom/hosted folder order; `nil` means default name order.
  private var savedFolderOrder: [String]?
  /// Newly added feed ids waiting to be fetched if a refresh was already running.
  private var pendingFetchIDs: Set<Int64> = []
  /// How often a save is looked at, and how many times before giving up.
  var pollInterval = Duration.seconds(2)
  private static let patience = 150

  public convenience init(databasePath: String, fetcher: FeedFetcher = FeedFetcher()) throws {
    try self.init(databasePath: databasePath, fetcher: fetcher, preferredLanguages: { Locale.preferredLanguages })
  }

  init(
    databasePath: String, fetcher: FeedFetcher = FeedFetcher(),
    preferredLanguages: @escaping () -> [String]
  ) throws {
    self.preferredLanguages = preferredLanguages
    database = try Database(
      path: databasePath, locale: InterfaceLanguage.system.locale(preferredLanguages: preferredLanguages()))
    self.fetcher = fetcher
    feeds = try database.feeds()
    savedFolderOrder = try database.folderOrder()
    entries = try database.entries(scope: scope, unreadOnly: unreadOnly)
    icons = try database.icons()
    server = try database.setting("server")
    subscriptionURL = try database.setting("subscriptions.url")
    ai = AIModel(
      baseURL: try database.setting("ai.base-url"), apiKey: try database.setting("ai.api-key"),
      name: try database.setting("ai.model"))
    bilingual = try database.setting("subtitles.bilingual") == "1"
    subtitleLanguage = SubtitleLanguage(rawValue: try database.setting("subtitles.language"))
    language = InterfaceLanguage(rawValue: try database.setting("ui.language")) ?? .system
    saved = try database.saved()
  }

  public static func defaultDatabasePath() throws -> String {
    let directory = try FileManager.default
      .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("NewRSS", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("reader.sqlite").path
  }

  // MARK: Derived

  public var folders: [String] {
    FolderOrder.ordered(from: feeds, saved: savedFolderOrder)
  }

  public var totalUnread: Int { feeds.reduce(0) { $0 + $1.unreadCount } }

  public func feeds(inFolder folder: String) -> [Feed] {
    feeds.filter { $0.folder == folder }
  }

  public func unreadCount(inFolder folder: String) -> Int {
    feeds(inFolder: folder).reduce(0) { $0 + $1.unreadCount }
  }

  /// The concrete locale currently in effect (`zh-Hans` or `en`).
  public var effectiveLocale: Locale {
    language.locale(preferredLanguages: preferredLanguages())
  }

  /// Persists the interface language choice. Choosing `.system` clears any
  /// stored override instead of persisting the resolved system language.
  public func setLanguage(_ value: InterfaceLanguage) throws {
    if value == .system {
      try database.removeSetting("ui.language")
    } else {
      try database.setSetting("ui.language", value.rawValue)
    }
    language = value
  }

  /// Formats `error` in the active interface language when it is a `ReaderError`.
  public func localizedDescription(for error: any Error) -> String {
    if let readerError = error as? ReaderError {
      return readerError.localizedDescription(in: effectiveLocale)
    }
    return error.localizedDescription
  }

  public var scopeTitle: String {
    title(for: scope)
  }

  public func title(for scope: Scope) -> String {
    switch scope {
    case .all: CoreStrings.string("全部", locale: effectiveLocale)
    case .starred: CoreStrings.string("收藏", locale: effectiveLocale)
    case .folder(let name): name
    case .feed(let id): feeds.first { $0.id == id }?.title ?? ""
    }
  }

  // MARK: Browsing

  public func show(_ scope: Scope) {
    self.scope = scope
    reloadEntries()
  }

  public func setUnreadOnly(_ value: Bool) {
    guard value != unreadOnly else { return }
    unreadOnly = value
    reloadEntries()
  }

  public func contentHTML(for entry: Entry) -> String {
    (try? database.contentHTML(entryID: entry.id)) ?? ""
  }

  public func setRead(_ entryID: Int64, _ read: Bool) {
    guard let index = entries.firstIndex(where: { $0.id == entryID }), entries[index].isRead != read,
      !entries[index].isSaved
    else { return }
    attempt {
      try database.setRead(entryID: entryID, read: read)
      entries[index].isRead = read
      feeds = try database.feeds()
    }
  }

  public func markAllRead() {
    attempt {
      try database.markAllRead(scope: scope)
      for index in entries.indices { entries[index].isRead = true }
      feeds = try database.feeds()
    }
  }

  // MARK: Read Later

  public var starredCount: Int { saved.count }

  /// Whether the server's Read Later has the entry, or is fetching it.
  public func isStarred(_ entry: Entry) -> Bool {
    guard let address = Self.address(entry) else { return false }
    return saved[address] != nil || saving.contains(address)
  }

  /// Sets the address of the NewRSS server, empty for none, and reads its
  /// Read Later.
  public func setServer(_ input: String) async throws {
    var address = input.trimmingCharacters(in: .whitespacesAndNewlines)
    while address.hasSuffix("/") { address.removeLast() }
    if !address.isEmpty {
      if !address.contains("://") { address = "http://" + address }
      guard FeedFetcher.isWeb(address), !address.contains(" ") else { throw ReaderError.invalidURL }
    }
    if address != server {
      try database.setSetting("server", address)
      // Another server has another list.
      try store(SavedList(items: [], feed: "", etag: ""))
      server = address
      saved = [:]
      if scope == .starred { reloadEntries() }
    }
    syncError = nil
    await syncSaved()
  }

  /// Sets what translates video subtitles, an empty address for nothing, and
  /// tries it out. A service that does not answer now is kept all the same.
  public func setAI(_ input: AIModel) async throws {
    let model = input.tidied
    if !model.baseURL.isEmpty {
      guard FeedFetcher.isWeb(model.baseURL) else { throw ReaderError.invalidURL }
      guard !model.name.isEmpty else { throw ReaderError.noModel }
    }
    try database.setSetting("ai.base-url", model.baseURL)
    try database.setSetting("ai.api-key", model.apiKey)
    try database.setSetting("ai.model", model.name)
    ai = model
    if !model.baseURL.isEmpty { _ = try await translate([SubtitleLine(id: "s1", text: "Hello.")]) }
  }

  /// The models the service offers, for the settings to choose from.
  public func models(of input: AIModel) async throws -> [String] {
    try await fetcher.models(of: input.tidied)
  }

  /// The concrete subtitle target language currently in effect.
  public var effectiveSubtitleLanguage: SubtitleLanguage {
    subtitleLanguage ?? SubtitleLanguage.systemDefault(preferredLanguages: preferredLanguages())
  }

  /// Persists the chosen subtitle target language.
  public func setSubtitleLanguage(_ value: SubtitleLanguage) throws {
    try database.setSetting("subtitles.language", value.rawValue)
    subtitleLanguage = value
  }

  public func setBilingual(_ value: Bool) throws {
    try database.setSetting("subtitles.bilingual", value ? "1" : "")
    bilingual = value
  }

  /// Translates subtitles into the given target language (or the active one),
  /// by the ids of the lines.
  public func translate(_ lines: [SubtitleLine], to language: SubtitleLanguage? = nil) async throws -> [String: String] {
    let target = language ?? effectiveSubtitleLanguage
    return try await fetcher.translate(lines, with: ai, to: target)
  }

  /// Takes over the server's Read Later. A request that arrives while one
  /// runs makes it run once more.
  public func syncSaved() async {
    syncWanted = true
    if sync == nil {
      sync = Task {
        while syncWanted {
          syncWanted = false
          await readSaved()
        }
        sync = nil
      }
    }
    await sync?.value
  }

  private func readSaved() async {
    let server = server
    guard !server.isEmpty else { return }
    do {
      let list = try await fetcher.readLater(
        server: server, feed: database.setting("saved_feed"), etag: database.setting("saved_etag"))
      guard server == self.server else { return }
      if let list {
        try store(list)
        saved = try database.saved()
      }
      syncError = nil
    } catch {
      guard server == self.server else { return }
      syncError = CoreStrings.string("读不到 Read Later：\(localizedDescription(for: error))", locale: effectiveLocale)
    }
    if scope == .starred { reloadEntries() }
  }

  /// The ETag goes last: one without its list would hide the list for good.
  private func store(_ list: SavedList) throws {
    try database.replaceSaved(list.items)
    try database.setSetting("saved_feed", list.feed)
    try database.setSetting("saved_etag", list.etag)
  }

  /// Saves an entry to the server's Read Later. The server fetches the
  /// article itself, which takes a while: until then the entry counts as
  /// starred.
  public func star(_ entry: Entry) async {
    guard !server.isEmpty else { return fail(ReaderError.noServer) }
    guard entry.videoID == nil, let address = Self.address(entry) else { return fail(ReaderError.invalidURL) }
    guard saved[address] == nil, !saving.contains(address) else { return }
    let server = server
    saving.insert(address)
    enum Failure {
      case reason(String)
      case noReason
      case error(any Error)
    }
    var failure: Failure?
    do {
      let job = try await fetcher.save(address, server: server)
      for _ in 0..<Self.patience {
        try await Task.sleep(for: pollInterval)
        if let outcome = try await fetcher.outcome(ofJob: job, server: server) {
          switch outcome {
          case .done: failure = nil
          case .failed(let reason): failure = reason.map(Failure.reason) ?? .noReason
          }
          break
        }
      }
    } catch {
      failure = .error(error)
    }
    await syncSaved()
    saving.remove(address)
    if let failure {
      let detail =
        switch failure {
        case .reason(let text): text
        case .noReason: CoreStrings.string("服务器没有说明原因", locale: effectiveLocale)
        case .error(let error): localizedDescription(for: error)
        }
      errorMessage = CoreStrings.string("收藏失败：\(detail)", locale: effectiveLocale)
    }
  }

  /// Deletes an entry from the server's Read Later, for every device.
  public func unstar(_ entry: Entry) async {
    guard !server.isEmpty else { return fail(ReaderError.noServer) }
    guard let address = Self.address(entry), let id = saved[address] else {
      if isStarred(entry) { fail(ReaderError.stillSaving) }
      return
    }
    do {
      try await fetcher.forget(id, server: server)
      try database.forgetSaved(id: id)
      saved[address] = nil
      if scope == .starred { reloadEntries() }
    } catch {
      fail(error)
    }
  }

  /// The address an entry is saved under: its page without the fragment.
  private static func address(_ entry: Entry) -> String? {
    guard let url = entry.url, FeedFetcher.isWeb(url) else { return nil }
    return String(url.prefix { $0 != "#" })
  }

  // MARK: Hosted Subscriptions

  /// Sets or clears the hosted subscription URL. When changed to a non-empty URL,
  /// fetches the remote list first; only on success is the URL saved and synced locally.
  public func setSubscriptionURL(_ input: String) async throws {
    let normalized = try HostedSubscriptions.normalize(input)
    guard normalized != subscriptionURL else { return }

    subscriptionConfigTicket &+= 1
    let ticket = subscriptionConfigTicket

    if normalized.isEmpty {
      subscriptionEpoch &+= 1
      try database.setSetting("subscriptions.url", "")
      subscriptionURL = ""
      subscriptionsSyncError = nil
      return
    }

    let base = HostedSubscriptions.apiBase(for: normalized)
    let startEpoch = subscriptionEpoch
    let startMutationGen = subscriptionMutationGen
    let items = try await fetcher.hostedSubscriptions(base: base)
    guard ticket == subscriptionConfigTicket, subscriptionEpoch == startEpoch else { return }

    if activeHostedMutations > 0 || subscriptionMutationGen != startMutationGen {
      let insertedIDs: [Int64]? = try await runSerializedSubscription {
        guard ticket == self.subscriptionConfigTicket, self.subscriptionEpoch == startEpoch else { return nil }
        let latest = try await self.fetcher.hostedSubscriptions(base: base)
        guard ticket == self.subscriptionConfigTicket, self.subscriptionEpoch == startEpoch else { return nil }
        self.subscriptionEpoch &+= 1
        let (insertedIDs, _) = try self.applyHostedList(latest, settingURL: normalized)
        self.subscriptionURL = normalized
        self.subscriptionsSyncError = nil
        return insertedIDs
      }
      if let insertedIDs, !insertedIDs.isEmpty {
        Task { await self.refreshFeeds(ids: insertedIDs) }
      }
      return
    }

    subscriptionEpoch &+= 1
    let (insertedIDs, _) = try applyHostedList(items, settingURL: normalized)
    subscriptionURL = normalized
    subscriptionsSyncError = nil
    if !insertedIDs.isEmpty {
      Task { await self.refreshFeeds(ids: insertedIDs) }
    }
  }

  /// Runs a hosted subscription write operation in FIFO order while tracking active writes.
  private func runSerializedMutation<T: Sendable>(
    _ operation: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    activeHostedMutations += 1
    defer { activeHostedMutations -= 1 }
    return try await runSerializedSubscription(operation)
  }

  /// Runs a hosted subscription operation in FIFO order without blocking the main thread during network I/O.
  private func runSerializedSubscription<T: Sendable>(
    _ operation: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    let previous = subscriptionQueueTail
    let task = Task<Result<T, any Error>, Never> { @MainActor in
      await previous?.value
      do {
        return .success(try await operation())
      } catch {
        return .failure(error)
      }
    }
    subscriptionQueueTail = Task { @MainActor in
      _ = await task.value
    }
    return try await task.value.get()
  }

  private func syncHostedSubscriptions() async {
    do {
      try await runSerializedSubscription {
        let url = self.subscriptionURL
        guard !url.isEmpty else { return }
        let epoch = self.subscriptionEpoch
        let mutationGen = self.subscriptionMutationGen
        let base = HostedSubscriptions.apiBase(for: url)
        do {
          let items = try await self.fetcher.hostedSubscriptions(base: base)
          guard epoch == self.subscriptionEpoch, url == self.subscriptionURL,
            mutationGen == self.subscriptionMutationGen
          else { return }
          let (insertedIDs, _) = try self.applyHostedList(items)
          if self.isRefreshing, !insertedIDs.isEmpty {
            self.pendingFetchIDs.formUnion(insertedIDs)
          }
          self.subscriptionsSyncError = nil
        } catch {
          guard epoch == self.subscriptionEpoch, url == self.subscriptionURL else { return }
          let message = CoreStrings.string(
            "读不到在线订阅列表：\(self.localizedDescription(for: error))", locale: self.effectiveLocale)
          self.subscriptionsSyncError = message
          self.errorMessage = message
        }
      }
    } catch {
      // Errors are handled inside the serialized block.
    }
  }

  @discardableResult
  private func applyHostedList(
    _ list: HostedSubscriptionList, settingURL: String? = nil, preferredScope: Scope? = nil,
    keepingRead: Bool = true
  ) throws -> (insertedIDs: [Int64], deletedIDs: [Int64]) {
    let previousFeeds = feeds
    let previousScope = scope

    let (insertedIDs, deletedIDs, nextOrder) = try database.syncHostedSubscriptions(
      list.subscriptions, folders: list.folders, settingURL: settingURL)
    for id in deletedIDs { icons[id] = nil }
    feeds = try database.feeds()
    savedFolderOrder = nextOrder

    let nextScope: Scope
    if let preferredScope, isScopeValid(preferredScope) {
      nextScope = preferredScope
    } else {
      nextScope = resolvedScope(from: previousScope, previousFeeds: previousFeeds)
    }
    let scopeChanged = nextScope != previousScope
    scope = nextScope
    reloadEntries(keepingRead: keepingRead && !scopeChanged)
    return (insertedIDs, deletedIDs)
  }

  private func isScopeValid(_ candidate: Scope) -> Bool {
    switch candidate {
    case .all, .starred: true
    case .feed(let id): feeds.contains { $0.id == id }
    case .folder(let name): folders.contains(name)
    }
  }

  private func resolvedScope(from previousScope: Scope, previousFeeds: [Feed]) -> Scope {
    switch previousScope {
    case .all, .starred:
      return previousScope
    case .feed(let id):
      return feeds.contains { $0.id == id } ? previousScope : .all
    case .folder(let name):
      if folders.contains(name) { return previousScope }
      let previousInFolder = previousFeeds.filter { $0.folder == name }
      guard !previousInFolder.isEmpty else { return .all }
      let currentByURL = Dictionary(uniqueKeysWithValues: feeds.map { ($0.url, $0) })
      let matched = previousInFolder.compactMap { currentByURL[$0.url] }
      guard matched.count == previousInFolder.count else { return .all }
      let targetFolders = Set(matched.map(\.folder))
      if targetFolders.count == 1, let renamed = targetFolders.first, !renamed.isEmpty {
        return .folder(renamed)
      }
      return .all
    }
  }

  // MARK: Subscriptions

  /// Subscribes to one feed, or to every feed of the OPML list at that address.
  public func addFeed(_ input: String, folder: String = "") async throws {
    let startEpoch = subscriptionEpoch
    let hostedAtStart = !subscriptionURL.isEmpty
    let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)

    let subscribed = try await fetcher.subscribe(input)
    guard subscriptionEpoch == startEpoch else { return }

    if !hostedAtStart {
      switch subscribed {
      case .feed(let fetched):
        let host = URL(string: fetched.url)?.host ?? fetched.url
        guard
          let id = try database.insertFeed(
            url: fetched.url, title: fetched.feed.title.isEmpty ? host : fetched.feed.title,
            siteURL: fetched.feed.siteURL, folder: trimmedFolder)
        else { throw ReaderError.alreadySubscribed }
        try store(fetched, feedID: id)
        feeds = try database.feeds()
        savedFolderOrder = try database.folderOrder()
        scope = .feed(id)
        reloadEntries()
        Task { await loadMissingIcons() }
      case .list(let list):
        guard try add(list, defaultFolder: trimmedFolder) > 0 else { throw ReaderError.alreadySubscribed }
        scope = .all
        reloadEntries()
        Task { await refreshAll() }
      }
      return
    }

    switch subscribed {
    case .feed(let fetched):
      let host = URL(string: fetched.url)?.host ?? fetched.url
      let title = fetched.feed.title.isEmpty ? host : fetched.feed.title
      let item = HostedSubscription(url: fetched.url, title: title, folder: trimmedFolder)
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let reply = try await self.fetcher.addHostedSubscriptions([item], base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        let (insertedIDs, _) = try self.applyHostedList(reply.list)
        guard reply.added > 0 else { throw ReaderError.alreadySubscribed }
        let targetID = self.feeds.first { $0.url == fetched.url }?.id ?? insertedIDs.first
        if let id = targetID {
          try self.store(fetched, feedID: id)
          self.feeds = try self.database.feeds()
          self.scope = .feed(id)
          self.reloadEntries()
          Task { await self.loadMissingIcons() }
          let extraIDs = insertedIDs.filter { $0 != id }
          if !extraIDs.isEmpty {
            Task { await self.refreshFeeds(ids: extraIDs) }
          }
        }
      }
    case .list(let list):
      let items = Self.hostedItems(from: list, defaultFolder: trimmedFolder)
      guard !items.isEmpty else { throw ReaderError.alreadySubscribed }
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let reply = try await self.fetcher.addHostedSubscriptions(items, base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        let (insertedIDs, _) = try self.applyHostedList(
          reply.list, preferredScope: reply.added > 0 ? .all : nil)
        guard reply.added > 0 else { throw ReaderError.alreadySubscribed }
        self.scope = .all
        self.reloadEntries()
        if !insertedIDs.isEmpty {
          Task { await self.refreshFeeds(ids: insertedIDs) }
        }
      }
    }
  }

  public func rename(_ feed: Feed, to title: String) async {
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return }
    if subscriptionURL.isEmpty {
      attempt {
        try database.renameFeed(id: feed.id, title: title)
        feeds = try database.feeds()
        reloadEntries(keepingRead: true)
      }
      return
    }
    let startEpoch = subscriptionEpoch
    do {
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        guard let current = self.feeds.first(where: { $0.id == feed.id && $0.url == feed.url }) else { return }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let updated = try await self.fetcher.updateHostedSubscriptions(
          [HostedSubscription(url: current.url, title: title, folder: current.folder)], base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        _ = try self.applyHostedList(updated)
      }
    } catch {
      if subscriptionEpoch == startEpoch { fail(error) }
    }
  }

  public func move(_ feed: Feed, toFolder folder: String) async {
    let folder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
    if subscriptionURL.isEmpty {
      attempt {
        try database.moveFeed(id: feed.id, folder: folder)
        feeds = try database.feeds()
        savedFolderOrder = try database.folderOrder()
      }
      return
    }
    let startEpoch = subscriptionEpoch
    do {
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        guard let current = self.feeds.first(where: { $0.id == feed.id && $0.url == feed.url }) else { return }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let updated = try await self.fetcher.updateHostedSubscriptions(
          [HostedSubscription(url: current.url, title: current.title, folder: folder)], base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        _ = try self.applyHostedList(updated)
      }
    } catch {
      if subscriptionEpoch == startEpoch { fail(error) }
    }
  }

  public func renameFolder(_ folder: String, to name: String) async {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name != folder else { return }
    if subscriptionURL.isEmpty {
      attempt {
        try database.renameFolder(folder, to: name)
        feeds = try database.feeds()
        savedFolderOrder = try database.folderOrder()
        if scope == .folder(folder) { scope = .folder(name) }
      }
      return
    }
    let startEpoch = subscriptionEpoch
    do {
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        let targets = self.feeds.filter { $0.folder == folder }
        guard !targets.isEmpty else { return }
        let items = targets.map { HostedSubscription(url: $0.url, title: $0.title, folder: name) }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let updated = try await self.fetcher.updateHostedSubscriptions(items, base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        let preferred: Scope? = self.scope == .folder(folder) ? .folder(name) : nil
        _ = try self.applyHostedList(updated, preferredScope: preferred)
      }
    } catch {
      if subscriptionEpoch == startEpoch { fail(error) }
    }
  }

  public func reorderFolders(_ orderedFolders: [String]) async {
    if subscriptionURL.isEmpty {
      attempt {
        savedFolderOrder = try database.setFolderOrder(orderedFolders)
      }
      return
    }
    let startEpoch = subscriptionEpoch
    do {
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        let target = FolderOrder.normalized(orderedFolders, current: self.folders)
        guard !target.isEmpty else { return }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let updated = try await self.fetcher.updateHostedFolderOrder(target, base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        _ = try self.applyHostedList(updated)
      }
    } catch {
      if subscriptionEpoch == startEpoch { fail(error) }
    }
  }

  public func delete(_ feed: Feed) async {
    if subscriptionURL.isEmpty {
      attempt {
        try database.deleteFeed(id: feed.id)
        icons[feed.id] = nil
        feeds = try database.feeds()
        savedFolderOrder = try database.folderOrder()
        if scope == .feed(feed.id) || (scope == .folder(feed.folder) && !folders.contains(feed.folder)) {
          scope = .all
        }
        reloadEntries(keepingRead: true)
      }
      return
    }
    let startEpoch = subscriptionEpoch
    do {
      try await runSerializedMutation {
        guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return }
        guard let current = self.feeds.first(where: { $0.id == feed.id && $0.url == feed.url }) else { return }
        let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
        let updated = try await self.fetcher.deleteHostedSubscription(url: current.url, base: base)
        guard self.subscriptionEpoch == startEpoch else { return }
        self.subscriptionMutationGen &+= 1
        self.subscriptionsSyncError = nil
        _ = try self.applyHostedList(updated)
      }
    } catch {
      if subscriptionEpoch == startEpoch { fail(error) }
    }
  }

  /// Adds the feeds that are not subscribed yet and returns how many were new.
  /// They have no entries until the next refresh.
  public func importOPML(_ data: Data) async throws -> Int {
    let list = OPML.parse(data)
    if subscriptionURL.isEmpty {
      return try add(list, defaultFolder: "")
    }
    let items = Self.hostedItems(from: list, defaultFolder: "")
    guard !items.isEmpty else { return 0 }
    let startEpoch = subscriptionEpoch
    return try await runSerializedMutation {
      guard self.subscriptionEpoch == startEpoch, !self.subscriptionURL.isEmpty else { return 0 }
      let base = HostedSubscriptions.apiBase(for: self.subscriptionURL)
      let reply = try await self.fetcher.addHostedSubscriptions(items, base: base)
      guard self.subscriptionEpoch == startEpoch else { return 0 }
      self.subscriptionMutationGen &+= 1
      self.subscriptionsSyncError = nil
      _ = try self.applyHostedList(reply.list)
      return reply.added
    }
  }

  private static func hostedItems(from list: [OPMLFeed], defaultFolder: String) -> [HostedSubscription] {
    list.compactMap { feed in
      let raw = feed.url.trimmingCharacters(in: .whitespacesAndNewlines)
      let urlString: String
      if raw.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }), FeedFetcher.isWeb(raw) {
        urlString = raw
      } else if let normalized = try? FeedFetcher.normalize(raw) {
        urlString = normalized.absoluteString
      } else {
        return nil
      }
      let folder = (feed.folder.isEmpty ? defaultFolder : feed.folder).trimmingCharacters(in: .whitespacesAndNewlines)
      return HostedSubscription(url: urlString, title: feed.title, folder: folder)
    }
  }

  private func add(_ list: [OPMLFeed], defaultFolder: String) throws -> Int {
    let items = list.compactMap { feed -> (url: String, title: String, siteURL: String?, folder: String)? in
      guard let url = try? FeedFetcher.normalize(feed.url) else { return nil }
      let folder = (feed.folder.isEmpty ? defaultFolder : feed.folder)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return (url.absoluteString, feed.title, nil, folder)
    }
    let added = try database.insertFeeds(items)
    feeds = try database.feeds()
    savedFolderOrder = try database.folderOrder()
    return added
  }

  public func exportOPML() -> Data {
    OPML.export(feeds, folderOrder: folders)
  }

  // MARK: Refresh

  public func refreshAll() async {
    async let saved: Void = syncSaved()
    if !subscriptionURL.isEmpty {
      await syncHostedSubscriptions()
    }
    if !isRefreshing {
      isRefreshing = true
      defer { isRefreshing = false }
      if let states = try? database.fetchStates(feedID: nil), !states.isEmpty {
        await fetchFeeds(states)
      }
      await drainPendingFetches()
    }
    await saved
  }

  public func refresh(_ feed: Feed) async {
    guard !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    if let states = try? database.fetchStates(feedID: feed.id), !states.isEmpty {
      await fetchFeeds(states)
    }
    await drainPendingFetches()
  }

  private func refreshFeeds(ids: [Int64]) async {
    guard !ids.isEmpty else { return }
    if isRefreshing {
      pendingFetchIDs.formUnion(ids)
      return
    }
    isRefreshing = true
    defer { isRefreshing = false }
    if let states = try? database.fetchStates(feedIDs: ids), !states.isEmpty {
      await fetchFeeds(states)
    }
    await drainPendingFetches()
  }

  private func drainPendingFetches() async {
    while !pendingFetchIDs.isEmpty {
      let ids = Array(pendingFetchIDs)
      pendingFetchIDs.removeAll()
      if let states = try? database.fetchStates(feedIDs: ids), !states.isEmpty {
        await fetchFeeds(states)
      }
    }
  }

  private func fetchFeeds(_ states: [FeedFetchState]) async {
    let fetcher = fetcher
    await forEach(states) { state -> Result<FetchedFeed?, any Error> in
      do {
        return .success(try await fetcher.refresh(url: state.url, etag: state.etag, lastModified: state.lastModified))
      } catch {
        return .failure(error)
      }
    } finish: { state, result in
      apply(result, feedID: state.id, feedURL: state.url)
    }
    attempt {
      feeds = try database.feeds()
      reloadEntries(keepingRead: true)
    }
    Task { await loadMissingIcons() }
  }

  /// Looks up logos for feeds that have none yet. A feed whose site cannot be
  /// reached stays without one and is tried again after the next refresh.
  private func loadMissingIcons() async {
    guard !isLoadingIcons, let missing = try? database.feedsWithoutIcon(), !missing.isEmpty else { return }
    isLoadingIcons = true
    defer { isLoadingIcons = false }

    let fetcher = fetcher
    await forEach(missing) { feed -> Result<Data?, any Error> in
      do {
        return .success(try await fetcher.icon(feedURL: feed.url, siteURL: feed.siteURL))
      } catch {
        return .failure(error)
      }
    } finish: { feed, result in
      guard case .success(let icon) = result, (try? database.feedMatches(id: feed.id, url: feed.url)) == true else {
        return
      }
      try? database.setIcon(feedID: feed.id, icon ?? Data())
      icons[feed.id] = icon
    }
  }

  /// Runs `work` for every input, six at a time, and hands each result to
  /// `finish` on the main actor.
  private func forEach<Input: Sendable, Output: Sendable>(
    _ inputs: [Input], _ work: @escaping @Sendable (Input) async -> Output, finish: (Input, Output) -> Void
  ) async {
    await withTaskGroup(of: (Input, Output).self) { group in
      var waiting = inputs.makeIterator()
      func start(_ input: Input) {
        group.addTask { (input, await work(input)) }
      }
      for _ in 0..<6 {
        if let input = waiting.next() { start(input) }
      }
      for await (input, output) in group {
        finish(input, output)
        if let input = waiting.next() { start(input) }
      }
    }
  }

  private func apply(_ result: Result<FetchedFeed?, any Error>, feedID: Int64, feedURL: String) {
    do {
      guard try database.feedMatches(id: feedID, url: feedURL) else { return }
      switch result {
      case .success(let fetched?): try store(fetched, feedID: feedID)
      case .success(nil): try database.recordNotModified(feedID: feedID)
      case .failure(let error): try database.recordError(feedID: feedID, message: localizedDescription(for: error))
      }
    } catch {
      errorMessage = localizedDescription(for: error)
    }
  }

  private func store(_ fetched: FetchedFeed, feedID: Int64) throws {
    try database.upsert(fetched.feed.items, feedID: feedID)
    try database.recordFetch(
      feedID: feedID, etag: fetched.etag, lastModified: fetched.lastModified, siteURL: fetched.feed.siteURL)
  }

  // MARK: Helpers

  /// `keepingRead` keeps entries of the current snapshot that were read while
  /// it was shown, so a background refresh does not pull them from under the reader.
  private func reloadEntries(keepingRead: Bool = false) {
    attempt {
      var fresh = try database.entries(scope: scope, unreadOnly: unreadOnly)
      if keepingRead, unreadOnly {
        let known = Set(fresh.map(\.id))
        let titles = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id, $0.title) })
        let kept = entries.compactMap { entry -> Entry? in
          guard entry.isRead, !known.contains(entry.id), let title = titles[entry.feedID] else { return nil }
          var entry = entry
          entry.feedTitle = title
          return entry
        }
        if !kept.isEmpty {
          fresh = (fresh + kept).sorted { ($0.publishedAt, $0.id) > ($1.publishedAt, $1.id) }
        }
      }
      entries = fresh
    }
  }

  private func attempt(_ work: () throws -> Void) {
    do {
      try work()
    } catch {
      fail(error)
    }
  }

  private func fail(_ error: any Error) {
    errorMessage = localizedDescription(for: error)
  }
}
