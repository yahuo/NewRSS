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
  /// What translates video subtitles.
  public private(set) var ai = AIModel()
  /// Whether subtitles show the original line above the translated one.
  public private(set) var bilingual = false
  /// The chosen subtitle target language; `.system` follows the OS.
  public private(set) var subtitleLanguage: SubtitleLanguage = .system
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
    entries = try database.entries(scope: scope, unreadOnly: unreadOnly)
    icons = try database.icons()
    server = try database.setting("server")
    ai = AIModel(
      baseURL: try database.setting("ai.base-url"), apiKey: try database.setting("ai.api-key"),
      name: try database.setting("ai.model"))
    bilingual = try database.setting("subtitles.bilingual") == "1"
    subtitleLanguage = SubtitleLanguage(rawValue: try database.setting("subtitles.language")) ?? .system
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
    Set(feeds.map(\.folder)).subtracting([""]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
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

  /// The concrete subtitle language resolved from the OS's preferred languages,
  /// independent of the app's interface language.
  public var systemSubtitleLanguage: SubtitleLanguage {
    SubtitleLanguage.system.resolved(preferredLanguages: preferredLanguages())
  }

  /// The concrete subtitle target language currently in effect.
  public var effectiveSubtitleLanguage: SubtitleLanguage {
    subtitleLanguage.resolved(preferredLanguages: preferredLanguages())
  }

  /// Persists the subtitle target language choice. Choosing `.system` clears
  /// any stored override instead of persisting the resolved system language.
  public func setSubtitleLanguage(_ value: SubtitleLanguage) throws {
    if value == .system {
      try database.removeSetting("subtitles.language")
    } else {
      try database.setSetting("subtitles.language", value.rawValue)
    }
    subtitleLanguage = value
  }

  public func setBilingual(_ value: Bool) throws {
    try database.setSetting("subtitles.bilingual", value ? "1" : "")
    bilingual = value
  }

  /// Translates subtitles into the given target language (or the active one),
  /// by the ids of the lines.
  public func translate(_ lines: [SubtitleLine], to language: SubtitleLanguage? = nil) async throws -> [String: String] {
    let target = (language ?? subtitleLanguage).resolved(preferredLanguages: preferredLanguages())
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

  // MARK: Subscriptions

  /// Subscribes to one feed, or to every feed of the OPML list at that address.
  public func addFeed(_ input: String, folder: String = "") async throws {
    switch try await fetcher.subscribe(input) {
    case .feed(let fetched):
      let host = URL(string: fetched.url)?.host ?? fetched.url
      guard
        let id = try database.insertFeed(
          url: fetched.url, title: fetched.feed.title.isEmpty ? host : fetched.feed.title,
          siteURL: fetched.feed.siteURL, folder: folder)
      else { throw ReaderError.alreadySubscribed }
      try store(fetched, feedID: id)
      feeds = try database.feeds()
      scope = .feed(id)
      reloadEntries()
      Task { await loadMissingIcons() }
    case .list(let list):
      guard try add(list, defaultFolder: folder) > 0 else { throw ReaderError.alreadySubscribed }
      scope = .all
      reloadEntries()
      Task { await refreshAll() }
    }
  }

  public func rename(_ feed: Feed, to title: String) {
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return }
    attempt {
      try database.renameFeed(id: feed.id, title: title)
      feeds = try database.feeds()
      reloadEntries(keepingRead: true)
    }
  }

  public func move(_ feed: Feed, toFolder folder: String) {
    attempt {
      try database.moveFeed(id: feed.id, folder: folder.trimmingCharacters(in: .whitespacesAndNewlines))
      feeds = try database.feeds()
    }
  }

  public func renameFolder(_ folder: String, to name: String) {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name != folder else { return }
    attempt {
      try database.renameFolder(folder, to: name)
      feeds = try database.feeds()
      if scope == .folder(folder) { scope = .folder(name) }
    }
  }

  public func delete(_ feed: Feed) {
    attempt {
      try database.deleteFeed(id: feed.id)
      icons[feed.id] = nil
      feeds = try database.feeds()
      if scope == .feed(feed.id) || (scope == .folder(feed.folder) && !folders.contains(feed.folder)) {
        scope = .all
      }
      reloadEntries(keepingRead: true)
    }
  }

  /// Adds the feeds that are not subscribed yet and returns how many were new.
  /// They have no entries until the next refresh.
  public func importOPML(_ data: Data) throws -> Int {
    try add(OPML.parse(data), defaultFolder: "")
  }

  private func add(_ list: [OPMLFeed], defaultFolder: String) throws -> Int {
    var added = 0
    for feed in list {
      guard let url = try? FeedFetcher.normalize(feed.url) else { continue }
      let inserted = try database.insertFeed(
        url: url.absoluteString, title: feed.title, siteURL: nil,
        folder: feed.folder.isEmpty ? defaultFolder : feed.folder)
      if inserted != nil { added += 1 }
    }
    feeds = try database.feeds()
    return added
  }

  public func exportOPML() -> Data {
    OPML.export(feeds)
  }

  // MARK: Refresh

  public func refreshAll() async {
    async let saved: Void = syncSaved()
    await refresh(feedID: nil)
    await saved
  }

  public func refresh(_ feed: Feed) async {
    await refresh(feedID: feed.id)
  }

  private func refresh(feedID: Int64?) async {
    guard !isRefreshing, let states = try? database.fetchStates(feedID: feedID), !states.isEmpty else { return }
    isRefreshing = true
    defer { isRefreshing = false }

    let fetcher = fetcher
    await forEach(states) { state -> Result<FetchedFeed?, any Error> in
      do {
        return .success(try await fetcher.refresh(url: state.url, etag: state.etag, lastModified: state.lastModified))
      } catch {
        return .failure(error)
      }
    } finish: { state, result in
      apply(result, feedID: state.id)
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
      guard case .success(let icon) = result else { return }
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

  private func apply(_ result: Result<FetchedFeed?, any Error>, feedID: Int64) {
    do {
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
