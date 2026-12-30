import Foundation
import SQLite3

struct DatabaseError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

struct FeedSite: Sendable {
  let id: Int64
  let url: String
  let siteURL: String?
}

struct FeedFetchState: Sendable {
  let id: Int64
  let url: String
  let etag: String?
  let lastModified: String?
}

/// Thin wrapper over the SQLite C API. Used from one actor at a time.
final class Database {
  private let handle: OpaquePointer
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(path: String, locale: Locale = InterfaceLanguage.system.locale()) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
      let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? CoreStrings.string("无法打开数据库", locale: locale)
      sqlite3_close(db)
      throw DatabaseError(message: message)
    }
    handle = db
    try execute(
      """
      PRAGMA foreign_keys = ON;
      PRAGMA journal_mode = WAL;
      CREATE TABLE IF NOT EXISTS feeds (
        id INTEGER PRIMARY KEY,
        url TEXT NOT NULL UNIQUE,
        title TEXT NOT NULL,
        site_url TEXT,
        folder TEXT NOT NULL DEFAULT '',
        etag TEXT,
        last_modified TEXT,
        last_error TEXT,
        last_fetched_at REAL,
        created_at REAL NOT NULL,
        icon BLOB
      );
      CREATE TABLE IF NOT EXISTS entries (
        id INTEGER PRIMARY KEY,
        feed_id INTEGER NOT NULL REFERENCES feeds(id) ON DELETE CASCADE,
        guid TEXT NOT NULL,
        url TEXT,
        title TEXT NOT NULL,
        author TEXT,
        summary TEXT NOT NULL DEFAULT '',
        content_html TEXT NOT NULL DEFAULT '',
        image_url TEXT,
        video_id TEXT,
        published_at REAL NOT NULL,
        fetched_at REAL NOT NULL,
        read INTEGER NOT NULL DEFAULT 0,
        UNIQUE(feed_id, guid)
      );
      CREATE TABLE IF NOT EXISTS saved (
        id INTEGER PRIMARY KEY,
        url TEXT NOT NULL,
        site TEXT NOT NULL,
        title TEXT NOT NULL,
        author TEXT,
        summary TEXT NOT NULL,
        content_html TEXT NOT NULL,
        image_url TEXT,
        published_at REAL NOT NULL
      );
      CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS entries_published ON entries(published_at DESC);
      CREATE INDEX IF NOT EXISTS entries_feed_read ON entries(feed_id, read);
      """)
    // Databases created before feeds had icons.
    if try query("SELECT 1 FROM pragma_table_info('feeds') WHERE name = 'icon'", [], { _ in 1 }).isEmpty {
      try execute("ALTER TABLE feeds ADD COLUMN icon BLOB")
    }
  }

  deinit {
    sqlite3_close(handle)
  }

  // MARK: Feeds

  func feeds() throws -> [Feed] {
    try query(
      """
      SELECT f.id, f.url, f.title, f.site_url, f.folder, f.last_error,
        (SELECT COUNT(*) FROM entries e WHERE e.feed_id = f.id AND e.read = 0)
      FROM feeds f ORDER BY f.title COLLATE NOCASE
      """
    ) { row in
      Feed(
        id: row.int(0), url: row.string(1) ?? "", title: row.string(2) ?? "", siteURL: row.string(3),
        folder: row.string(4) ?? "", lastError: row.string(5), unreadCount: Int(row.int(6)))
    }
  }

  func fetchStates(feedID: Int64? = nil) throws -> [FeedFetchState] {
    try query(
      "SELECT id, url, etag, last_modified FROM feeds WHERE ?1 IS NULL OR id = ?1", [feedID]
    ) { row in
      FeedFetchState(id: row.int(0), url: row.string(1) ?? "", etag: row.string(2), lastModified: row.string(3))
    }
  }

  func fetchStates(feedIDs: [Int64]) throws -> [FeedFetchState] {
    guard !feedIDs.isEmpty else { return [] }
    let placeholders = Array(repeating: "?", count: feedIDs.count).joined(separator: ", ")
    return try query(
      "SELECT id, url, etag, last_modified FROM feeds WHERE id IN (\(placeholders))",
      feedIDs.map { $0 as Any? }
    ) { row in
      FeedFetchState(id: row.int(0), url: row.string(1) ?? "", etag: row.string(2), lastModified: row.string(3))
    }
  }

  func feedMatches(id: Int64, url: String) throws -> Bool {
    try !query("SELECT 1 FROM feeds WHERE id = ? AND url = ?", [id, url]) { _ in 1 }.isEmpty
  }

  /// Synchronizes local feeds with the hosted subscription list in a single transaction.
  /// Feeds with matching URLs keep their id, entries, read state, fetch state and icon;
  /// new feeds store the server's exact URL string without rewriting.
  func syncHostedSubscriptions(
    _ items: [HostedSubscription], settingURL: String? = nil
  ) throws -> (insertedIDs: [Int64], deletedIDs: [Int64]) {
    let now = Date().timeIntervalSince1970
    try execute("BEGIN")
    do {
      if let settingURL {
        try run("INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", ["subscriptions.url", settingURL])
      }
      let existingRows = try query("SELECT id, url, title, folder FROM feeds") { row in
        (id: row.int(0), url: row.string(1) ?? "", title: row.string(2) ?? "", folder: row.string(3) ?? "")
      }
      var existingByURL: [String: (id: Int64, title: String, folder: String)] = [:]
      existingByURL.reserveCapacity(existingRows.count)
      for row in existingRows {
        existingByURL[row.url] = (row.id, row.title, row.folder)
      }

      var targetURLs = Set<String>()
      targetURLs.reserveCapacity(items.count)
      var insertedIDs: [Int64] = []

      for item in items {
        guard targetURLs.insert(item.url).inserted else { continue }
        let title = item.title.isEmpty ? item.url : item.title
        if let existing = existingByURL[item.url] {
          if existing.title != title || existing.folder != item.folder {
            try run("UPDATE feeds SET title = ?, folder = ? WHERE id = ?", [title, item.folder, existing.id])
          }
        } else {
          try run(
            "INSERT INTO feeds (url, title, site_url, folder, created_at) VALUES (?, ?, NULL, ?, ?)",
            [item.url, title, item.folder, now])
          insertedIDs.append(sqlite3_last_insert_rowid(handle))
        }
      }

      var deletedIDs: [Int64] = []
      for row in existingRows where !targetURLs.contains(row.url) {
        try run("DELETE FROM feeds WHERE id = ?", [row.id])
        deletedIDs.append(row.id)
      }

      try execute("COMMIT")
      return (insertedIDs, deletedIDs)
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  /// Returns nil when the URL is already subscribed.
  func insertFeed(url: String, title: String, siteURL: String?, folder: String) throws -> Int64? {
    try run(
      "INSERT OR IGNORE INTO feeds (url, title, site_url, folder, created_at) VALUES (?, ?, ?, ?, ?)",
      [url, title, siteURL, folder, Date().timeIntervalSince1970])
    return sqlite3_changes(handle) == 0 ? nil : sqlite3_last_insert_rowid(handle)
  }

  func recordFetch(feedID: Int64, etag: String?, lastModified: String?, siteURL: String?) throws {
    try run(
      """
      UPDATE feeds SET etag = ?, last_modified = ?, site_url = COALESCE(?, site_url), last_error = NULL,
        last_fetched_at = ? WHERE id = ?
      """, [etag, lastModified, siteURL, Date().timeIntervalSince1970, feedID])
  }

  func recordNotModified(feedID: Int64) throws {
    try run(
      "UPDATE feeds SET last_error = NULL, last_fetched_at = ? WHERE id = ?",
      [Date().timeIntervalSince1970, feedID])
  }

  func recordError(feedID: Int64, message: String) throws {
    try run("UPDATE feeds SET last_error = ? WHERE id = ?", [message, feedID])
  }

  func renameFeed(id: Int64, title: String) throws {
    try run("UPDATE feeds SET title = ? WHERE id = ?", [title, id])
  }

  func moveFeed(id: Int64, folder: String) throws {
    try run("UPDATE feeds SET folder = ? WHERE id = ?", [folder, id])
  }

  func renameFolder(_ old: String, to new: String) throws {
    try run("UPDATE feeds SET folder = ? WHERE folder = ?", [new, old])
  }

  func deleteFeed(id: Int64) throws {
    try run("DELETE FROM feeds WHERE id = ?", [id])
  }

  // MARK: Icons

  /// `icon` is NULL until it was looked up, then the PNG or an empty blob for
  /// a site that has none.
  func icons() throws -> [Int64: Data] {
    let rows = try query("SELECT id, icon FROM feeds WHERE length(icon) > 0") { ($0.int(0), $0.data(1) ?? Data()) }
    return Dictionary(uniqueKeysWithValues: rows)
  }

  /// Feeds that were fetched at least once (so their site is known) and whose
  /// icon was not looked up yet.
  func feedsWithoutIcon() throws -> [FeedSite] {
    try query("SELECT id, url, site_url FROM feeds WHERE icon IS NULL AND last_fetched_at IS NOT NULL") { row in
      FeedSite(id: row.int(0), url: row.string(1) ?? "", siteURL: row.string(2))
    }
  }

  func setIcon(feedID: Int64, _ icon: Data) throws {
    try run("UPDATE feeds SET icon = ? WHERE id = ?", [icon, feedID])
  }

  // MARK: Entries

  /// Inserts new items and refreshes the content of known ones. Read state and
  /// the original date of a known item are kept.
  func upsert(_ items: [ParsedItem], feedID: Int64) throws {
    let now = Date().timeIntervalSince1970
    try execute("BEGIN")
    do {
      for item in items {
        let published = min(item.publishedAt?.timeIntervalSince1970 ?? now, now)
        try run(
          """
          INSERT INTO entries
            (feed_id, guid, url, title, author, summary, content_html, image_url, video_id, published_at, fetched_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(feed_id, guid) DO UPDATE SET
            url = excluded.url, title = excluded.title, author = excluded.author, summary = excluded.summary,
            content_html = excluded.content_html, image_url = excluded.image_url, video_id = excluded.video_id
          """,
          [
            feedID, item.guid, item.url, item.title, item.author, item.summary, item.contentHTML, item.imageURL,
            item.videoID, published, now,
          ])
      }
      try execute("COMMIT")
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  /// The saved articles come as entries with negative ids, all of them read.
  func entries(scope: Scope, unreadOnly: Bool, limit: Int = 500) throws -> [Entry] {
    if scope == .starred {
      return try query(
        """
        SELECT id, site, title, url, author, summary, image_url, published_at FROM saved
        ORDER BY published_at DESC, id DESC LIMIT \(limit)
        """
      ) { row in
        Entry(
          id: -row.int(0), feedID: 0, feedTitle: row.string(1) ?? "", title: row.string(2) ?? "",
          url: row.string(3), author: row.string(4), summary: row.string(5) ?? "", imageURL: row.string(6),
          videoID: nil, publishedAt: Date(timeIntervalSince1970: row.double(7)), isRead: true)
      }
    }
    let (condition, parameter) = Self.filter(scope)
    return try query(
      """
      SELECT e.id, e.feed_id, f.title, e.title, e.url, e.author, e.summary, e.image_url, e.video_id,
        e.published_at, e.read
      FROM entries e JOIN feeds f ON f.id = e.feed_id
      WHERE \(condition) \(unreadOnly ? "AND e.read = 0" : "")
      ORDER BY e.published_at DESC, e.id DESC LIMIT \(limit)
      """, parameter.map { [$0] } ?? []
    ) { row in
      Entry(
        id: row.int(0), feedID: row.int(1), feedTitle: row.string(2) ?? "", title: row.string(3) ?? "",
        url: row.string(4), author: row.string(5), summary: row.string(6) ?? "", imageURL: row.string(7),
        videoID: row.string(8), publishedAt: Date(timeIntervalSince1970: row.double(9)), isRead: row.int(10) != 0)
    }
  }

  func contentHTML(entryID: Int64) throws -> String {
    let table = entryID < 0 ? "saved" : "entries"
    return try query("SELECT content_html FROM \(table) WHERE id = ?", [abs(entryID)]) { $0.string(0) ?? "" }
      .first ?? ""
  }

  func setRead(entryID: Int64, read: Bool) throws {
    try run("UPDATE entries SET read = ? WHERE id = ?", [read ? 1 : 0, entryID])
  }

  func markAllRead(scope: Scope) throws {
    let (condition, parameter) = Self.filter(scope)
    try run(
      """
      UPDATE entries SET read = 1 WHERE read = 0 AND id IN (
        SELECT e.id FROM entries e JOIN feeds f ON f.id = e.feed_id WHERE \(condition))
      """, parameter.map { [$0] } ?? [])
  }

  private static func filter(_ scope: Scope) -> (String, Any?) {
    switch scope {
    case .all: ("1", nil)
    case .starred: ("0", nil)
    case .folder(let name): ("f.folder = ?", name)
    case .feed(let id): ("e.feed_id = ?", id)
    }
  }

  // MARK: Read Later

  /// The server's Read Later as it was last read: every sync replaces it.
  func replaceSaved(_ items: [SavedItem]) throws {
    try execute("BEGIN")
    do {
      try run("DELETE FROM saved")
      for item in items {
        try run(
          """
          INSERT OR REPLACE INTO saved (id, url, site, title, author, summary, content_html, image_url, published_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
          [
            item.id, item.url, item.site, item.title, item.author, item.summary, item.contentHTML, item.imageURL,
            item.publishedAt.timeIntervalSince1970,
          ])
      }
      try execute("COMMIT")
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  /// The server's ids of the saved articles, by their address.
  func saved() throws -> [String: Int64] {
    let rows = try query("SELECT url, id FROM saved") { ($0.string(0) ?? "", $0.int(1)) }
    return Dictionary(rows, uniquingKeysWith: { first, _ in first })
  }

  func forgetSaved(id: Int64) throws {
    try run("DELETE FROM saved WHERE id = ?", [id])
  }

  // MARK: Settings

  func setting(_ key: String) throws -> String {
    try query("SELECT value FROM settings WHERE key = ?", [key]) { $0.string(0) ?? "" }.first ?? ""
  }

  func hasSetting(_ key: String) throws -> Bool {
    try !query("SELECT 1 FROM settings WHERE key = ?", [key]) { _ in 1 }.isEmpty
  }

  func setSetting(_ key: String, _ value: String) throws {
    try run("INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", [key, value])
  }

  func removeSetting(_ key: String) throws {
    try run("DELETE FROM settings WHERE key = ?", [key])
  }

  // MARK: SQLite

  struct Row {
    fileprivate let statement: OpaquePointer

    func int(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
    func double(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
    func string(_ index: Int32) -> String? {
      sqlite3_column_text(statement, index).map { String(cString: $0) }
    }
    func data(_ index: Int32) -> Data? {
      sqlite3_column_blob(statement, index).map {
        Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, index)))
      }
    }
  }

  private func execute(_ sql: String) throws {
    guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
  }

  private func run(_ sql: String, _ parameters: [Any?] = []) throws {
    _ = try query(sql, parameters) { _ in () }
  }

  private func query<T>(_ sql: String, _ parameters: [Any?] = [], _ map: (Row) -> T) throws -> [T] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw lastError()
    }
    defer { sqlite3_finalize(statement) }

    for (offset, parameter) in parameters.enumerated() {
      let index = Int32(offset + 1)
      switch parameter {
      case let value as String: sqlite3_bind_text(statement, index, value, -1, Self.transient)
      case let value as Int64: sqlite3_bind_int64(statement, index, value)
      case let value as Int: sqlite3_bind_int64(statement, index, Int64(value))
      case let value as Double: sqlite3_bind_double(statement, index, value)
      // An empty blob is bound by size: a nil pointer would store NULL.
      case let value as Data where value.isEmpty: sqlite3_bind_zeroblob(statement, index, 0)
      case let value as Data:
        _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient) }
      default: sqlite3_bind_null(statement, index)
      }
    }

    var rows: [T] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW: rows.append(map(Row(statement: statement)))
      case SQLITE_DONE: return rows
      default: throw lastError()
      }
    }
  }

  private func lastError() -> DatabaseError {
    DatabaseError(message: String(cString: sqlite3_errmsg(handle)))
  }
}
