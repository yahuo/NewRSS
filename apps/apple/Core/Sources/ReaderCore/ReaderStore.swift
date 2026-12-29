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
  /// Set when an action fails; the UI shows and clears it.
  public var errorMessage: String?

  private let database: Database
  private let fetcher: FeedFetcher
  private var isLoadingIcons = false

  public init(databasePath: String, fetcher: FeedFetcher = FeedFetcher()) throws {
    database = try Database(path: databasePath)
    self.fetcher = fetcher
    feeds = try database.feeds()
    entries = try database.entries(scope: scope, unreadOnly: unreadOnly)
    icons = try database.icons()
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

  public var scopeTitle: String {
    switch scope {
    case .all: "全部"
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
    guard let index = entries.firstIndex(where: { $0.id == entryID }), entries[index].isRead != read else { return }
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
    await refresh(feedID: nil)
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
      case .failure(let error): try database.recordError(feedID: feedID, message: error.localizedDescription)
      }
    } catch {
      errorMessage = error.localizedDescription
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
      errorMessage = error.localizedDescription
    }
  }
}
