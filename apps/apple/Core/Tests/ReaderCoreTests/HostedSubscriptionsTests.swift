import Foundation
import SQLite3
import Testing

@testable import ReaderCore

/// In-memory fake of the NewRSS `/api/subscriptions` endpoint for isolated host tests.
private final class HostedMockServer: @unchecked Sendable {
  let host: String
  var base: String { "http://\(host):8787" }
  var opmlURL: String { "\(base)/subscriptions.opml" }

  private let lock = NSLock()
  private var items: [HostedSubscription] = []
  private var savedFolders: [String]?
  private var omitFoldersField = false
  private var nextOverride: (@Sendable (URLRequest) -> StubProtocol.Response?)?
  private var feedBodies: [String: StubProtocol.Response] = [:]

  init(host: String, initial: [HostedSubscription] = [], folders: [String]? = nil, omitFolders: Bool = false) {
    self.host = host
    self.items = initial
    self.savedFolders = folders
    self.omitFoldersField = omitFolders
    StubProtocol.handle(host: host) { [weak self] request in
      guard let self else { return StubProtocol.Response(status: 500) }
      return self.respond(to: request)
    }
  }

  func setItems(_ list: [HostedSubscription]) {
    lock.withLock { items = list }
  }

  func setFolders(_ folders: [String]?) {
    lock.withLock { savedFolders = folders }
  }

  func setOmitFolders(_ omit: Bool) {
    lock.withLock { omitFoldersField = omit }
  }

  func currentItems() -> [HostedSubscription] {
    lock.withLock { items }
  }

  func currentFolders() -> [String] {
    lock.withLock { computeFoldersLocked() }
  }

  func setOverride(_ block: (@Sendable (URLRequest) -> StubProtocol.Response?)?) {
    lock.withLock { nextOverride = block }
  }

  func setFeed(_ path: String, _ response: StubProtocol.Response) {
    lock.withLock { feedBodies[path] = response }
  }

  private func computeFoldersLocked() -> [String] {
    let existing = Set(items.map(\.folder)).subtracting([""])
    return FolderOrder.ordered(existing: existing, saved: savedFolders)
  }

  private func replyWithFolders(_ base: [String: Any], folders: [String], omit: Bool) -> StubProtocol.Response {
    var payload = base
    if !omit { payload["folders"] = folders }
    return Self.jsonReply(payload)
  }

  private func respond(to request: URLRequest) -> StubProtocol.Response {
    if let override = lock.withLock({ nextOverride }), let custom = override(request) {
      return custom
    }

    guard let url = request.url else { return .init(status: 400) }
    if url.path == "/api/subscriptions/folders" {
      if lock.withLock({ omitFoldersField }) {
        return .init(status: 404, body: "Not Found")
      }
      guard request.httpMethod == "PUT" else { return .init(status: 405) }
      guard let body = request.httpBody,
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let rawFolders = payload["folders"] as? [Any]
      else {
        return Self.jsonReply(["ok": false, "error": "folders must be an array"], status: 400)
      }
      var requested: [String] = []
      for element in rawFolders {
        guard let name = element as? String else {
          return Self.jsonReply(["ok": false, "error": "folder must be a string"], status: 400)
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          return Self.jsonReply(["ok": false, "error": "folder cannot be empty"], status: 400)
        }
        requested.append(trimmed)
      }
      let (folders, list) = lock.withLock { () -> ([String], [HostedSubscription]) in
        let current = computeFoldersLocked()
        let next = FolderOrder.normalized(requested, current: current)
        savedFolders = next
        return (next, items)
      }
      return Self.jsonReply(["ok": true, "folders": folders, "subscriptions": Self.encode(list)])
    }

    if url.path != "/api/subscriptions" {
      let key = url.query.map { "\(url.path)?\($0)" } ?? url.path
      if let feed = lock.withLock({ feedBodies[key] ?? feedBodies[url.path] }) {
        return feed
      }
      return .init(status: 404)
    }

    switch request.httpMethod {
    case "GET":
      let (list, folders, omit) = lock.withLock { (items, computeFoldersLocked(), omitFoldersField) }
      return replyWithFolders(["ok": true, "subscriptions": Self.encode(list)], folders: folders, omit: omit)

    case "POST":
      guard let body = request.httpBody,
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let incoming = payload["subscriptions"] as? [[String: Any]]
      else {
        return Self.jsonReply(["ok": false, "error": "invalid payload"], status: 400)
      }
      let (added, list, folders, omit) = lock.withLock { () -> (Int, [HostedSubscription], [String], Bool) in
        var added = 0
        var addedFolders: [String] = []
        for raw in incoming {
          guard let subURL = raw["url"] as? String else { continue }
          let title = (raw["title"] as? String) ?? subURL
          let folder = (raw["folder"] as? String) ?? ""
          if !items.contains(where: { $0.url == subURL }) {
            items.append(HostedSubscription(url: subURL, title: title.isEmpty ? subURL : title, folder: folder))
            added += 1
            if !folder.isEmpty { addedFolders.append(folder) }
          }
        }
        if let saved = savedFolders, added > 0 {
          savedFolders = FolderOrder.afterInsert(
            saved: saved, addedFolders: addedFolders, existingFolders: Set(items.map(\.folder)).subtracting([""]))
        }
        return (added, items, computeFoldersLocked(), omitFoldersField)
      }
      return replyWithFolders(
        ["ok": true, "added": added, "subscriptions": Self.encode(list)], folders: folders, omit: omit)

    case "PUT":
      guard let body = request.httpBody,
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let incoming = payload["subscriptions"] as? [[String: Any]]
      else {
        return Self.jsonReply(["ok": false, "error": "invalid payload"], status: 400)
      }
      let (updated, list, folders, omit) = lock.withLock { () -> (Int, [HostedSubscription], [String], Bool) in
        let beforeByID = Dictionary(uniqueKeysWithValues: items.enumerated().map { (Int64($0.offset), $0.element.folder) })
        var updated = 0
        var movedFolders: [String] = []
        for raw in incoming {
          guard let subURL = raw["url"] as? String,
            let title = raw["title"] as? String,
            let folder = raw["folder"] as? String
          else { continue }
          if let idx = items.firstIndex(where: { $0.url == subURL }) {
            items[idx].title = title.isEmpty ? subURL : title
            items[idx].folder = folder
            updated += 1
            if !folder.isEmpty { movedFolders.append(folder) }
          }
        }
        if let saved = savedFolders, updated > 0 {
          let afterByID = Dictionary(uniqueKeysWithValues: items.enumerated().map { (Int64($0.offset), $0.element.folder) })
          savedFolders = FolderOrder.afterUpdate(
            saved: saved, beforeByID: beforeByID, afterByID: afterByID, newFoldersInOrder: movedFolders)
        }
        return (updated, items, computeFoldersLocked(), omitFoldersField)
      }
      return replyWithFolders(
        ["ok": true, "updated": updated, "subscriptions": Self.encode(list)], folders: folders, omit: omit)

    case "DELETE":
      guard let rawQuery = url.query, rawQuery.hasPrefix("url=") else {
        return Self.jsonReply(["ok": false, "error": "url is required"], status: 400)
      }
      let encoded = String(rawQuery.dropFirst(4))
      // Match Express query decoding (`+` becomes space when unencoded, `%2B` becomes `+`).
      let decoded = encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
      let (deleted, list, folders, omit) = lock.withLock { () -> (Int, [HostedSubscription], [String], Bool) in
        let before = items.count
        items.removeAll { $0.url == decoded }
        let deleted = before - items.count
        if deleted > 0, let saved = savedFolders {
          let existing = Set(items.map(\.folder)).subtracting([""])
          savedFolders = saved.filter { existing.contains($0) }
        }
        return (deleted, items, computeFoldersLocked(), omitFoldersField)
      }
      return replyWithFolders(
        ["ok": true, "deleted": deleted, "subscriptions": Self.encode(list)], folders: folders, omit: omit)

    default:
      return .init(status: 405)
    }
  }

  private static func encode(_ list: [HostedSubscription]) -> [[String: String]] {
    list.map { ["url": $0.url, "title": $0.title, "folder": $0.folder] }
  }

  static func jsonReply(_ object: [String: Any], status: Int = 200) -> StubProtocol.Response {
    let data = try! JSONSerialization.data(withJSONObject: object)
    return StubProtocol.Response(status: status, headers: ["Content-Type": "application/json"], data: data)
  }
}

@Suite @MainActor struct HostedSubscriptionsTests {
  private func wait(for condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
      try #require(Date() < deadline, "timed out")
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  @Test func urlValidationAndNormalization() throws {
    #expect(try HostedSubscriptions.normalize("   \n ") == "")
    #expect(
      try HostedSubscriptions.normalize("  192.168.1.10:8787/subscriptions.opml  ")
        == "http://192.168.1.10:8787/subscriptions.opml")
    #expect(
      try HostedSubscriptions.normalize("https://rss.example.com/sub/subscriptions.opml")
        == "https://rss.example.com/sub/subscriptions.opml")
    #expect(
      HostedSubscriptions.apiBase(for: "http://192.168.1.10:8787/subscriptions.opml") == "http://192.168.1.10:8787")
    #expect(
      HostedSubscriptions.apiBase(for: "https://rss.example.com/sub/subscriptions.opml")
        == "https://rss.example.com/sub")

    for unsupported in [
      "http://192.168.1.10:8787",
      "https://example.com/other.opml",
      "http://192.168.1.10:8787/subscriptions.opml/",
      "http://192.168.1.10:8787/subscriptions.opml?a=1",
      "http://192.168.1.10:8787/a?b=/subscriptions.opml",
      "http://192.168.1.10:8787/subscriptions.opml#x",
      "http://192.168.1.10:8787/mysubscriptions.opml",
    ] {
      #expect(throws: ReaderError.unsupportedSubscriptionURL) {
        try HostedSubscriptions.normalize(unsupported)
      }
    }

    for invalid in ["ftp://example.com/subscriptions.opml", "http://bad host/subscriptions.opml"] {
      #expect(throws: ReaderError.invalidURL) {
        try HostedSubscriptions.normalize(invalid)
      }
    }
  }

  @Test func initialConnectSyncsReplacesPreservesAndFetchesNew() async throws {
    let server = HostedMockServer(host: "hosted-initial.test")
    let keepURL = "http://hosted-initial.test:8787/keep.xml"
    let extraURL = "http://hosted-initial.test:8787/extra.xml"
    // Intentionally include raw query characters that must be preserved verbatim.
    let addedURL = "http://hosted-initial.test:8787/added.xml?x=1+2&y=3"
    server.setFeed("/keep.xml", .init(body: Fixtures.rss))
    server.setFeed("/extra.xml", .init(body: Fixtures.atom))
    server.setFeed("/added.xml?x=1+2&y=3", .init(body: Fixtures.atom))

    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed(keepURL, folder: "OldFolder")
    try await store.addFeed(extraURL, folder: "LocalOnly")

    let keepFeed = try #require(store.feeds.first { $0.url == keepURL })
    store.show(.feed(keepFeed.id))
    let keepEntry = try #require(store.entries.first { $0.feedID == keepFeed.id })
    store.setRead(keepEntry.id, true)
    let fakeIcon = Data([0x89, 0x50, 0x4E, 0x47])
    let rawDB = try Database(path: path)
    try rawDB.setIcon(feedID: keepFeed.id, fakeIcon)
    let storeWithIcon = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(storeWithIcon.icons[keepFeed.id] == fakeIcon)

    server.setItems([
      HostedSubscription(url: keepURL, title: "Renamed On Server", folder: "Tech/News"),
      HostedSubscription(url: addedURL, title: "Server Added", folder: "A/B/C"),
    ])

    try await storeWithIcon.setSubscriptionURL(" hosted-initial.test:8787/subscriptions.opml ")
    #expect(storeWithIcon.subscriptionURL == server.opmlURL)
    #expect(storeWithIcon.feeds.count == 2)
    #expect(!storeWithIcon.feeds.contains { $0.url == extraURL })

    let keptAfter = try #require(storeWithIcon.feeds.first { $0.url == keepURL })
    #expect(keptAfter.id == keepFeed.id)
    #expect(keptAfter.title == "Renamed On Server")
    #expect(keptAfter.folder == "Tech/News")
    #expect(keptAfter.unreadCount == 1)
    #expect(storeWithIcon.icons[keptAfter.id] == fakeIcon)

    let addedAfter = try #require(storeWithIcon.feeds.first { $0.url == addedURL })
    #expect(addedAfter.url == addedURL)
    #expect(addedAfter.title == "Server Added")
    #expect(addedAfter.folder == "A/B/C")

    // Newly added feed is fetched automatically after connecting.
    try await wait {
      (storeWithIcon.feeds.first { $0.url == addedURL }?.unreadCount ?? 0) > 0
    }

    // Setting the same URL again must not trigger another GET.
    let getCountBefore = StubProtocol.requests(host: server.host).filter { $0.url?.path == "/api/subscriptions" }.count
    try await storeWithIcon.setSubscriptionURL("hosted-initial.test:8787/subscriptions.opml")
    let getCountAfter = StubProtocol.requests(host: server.host).filter { $0.url?.path == "/api/subscriptions" }.count
    #expect(getCountAfter == getCountBefore)
  }

  @Test func validEmptyListClearsLocalFeeds() async throws {
    let server = HostedMockServer(host: "hosted-empty.test", initial: [])
    server.setFeed("/local.xml", .init(body: Fixtures.rss))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed("\(server.base)/local.xml")
    #expect(store.feeds.count == 1)

    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.subscriptionURL == server.opmlURL)
    #expect(store.feeds.isEmpty)
    #expect(store.entries.isEmpty)
    #expect(store.scope == .all)
  }

  @Test func invalidServerResponsesKeepLocalUnchangedAndReportError() async throws {
    let server = HostedMockServer(host: "hosted-bad.test")
    let localURL = "\(server.base)/local.xml"
    server.setFeed("/local.xml", .init(body: Fixtures.rss))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed(localURL)
    #expect(store.feeds.count == 1)

    let badResponses: [(String, StubProtocol.Response)] = [
      ("connection error", .init(error: URLError(.cannotConnectToHost))),
      ("http 500", .init(status: 500, body: "internal error")),
      ("http 204", .init(status: 204, body: "")),
      ("html instead of json", .init(status: 200, body: "<html><body>oops</body></html>")),
      ("truncated opml", .init(status: 200, body: "<opml><body><outline xmlUrl=\"https://x\"/>")),
      ("ok false", HostedMockServer.jsonReply(["ok": false, "error": "db locked"])),
      ("ok is number", HostedMockServer.jsonReply(["ok": 1, "subscriptions": []])),
      ("missing subscriptions", HostedMockServer.jsonReply(["ok": true])),
      ("subscriptions not array", HostedMockServer.jsonReply(["ok": true, "subscriptions": ["a": 1]])),
      ("item missing folder", HostedMockServer.jsonReply(["ok": true, "subscriptions": [["url": "https://a.test", "title": "A"]]])),
      ("item wrong title type", HostedMockServer.jsonReply(["ok": true, "subscriptions": [["url": "https://a.test", "title": 123, "folder": ""]]])),
      ("item empty url", HostedMockServer.jsonReply(["ok": true, "subscriptions": [["url": "", "title": "A", "folder": ""]]])),
      ("item null folder", HostedMockServer.jsonReply(["ok": true, "subscriptions": [["url": "https://a.test", "title": "A", "folder": NSNull()]]])),
      ("folders not array", HostedMockServer.jsonReply(["ok": true, "subscriptions": [], "folders": "Tech"])),
      ("folders wrong element", HostedMockServer.jsonReply(["ok": true, "subscriptions": [], "folders": [123]])),
      ("folders blank element", HostedMockServer.jsonReply(["ok": true, "subscriptions": [], "folders": ["  "]])),
    ]

    // During initial connect: fails without saving URL, local feeds unchanged.
    for (_, bad) in badResponses {
      server.setOverride { req in req.url?.path == "/api/subscriptions" ? bad : nil }
      await #expect(throws: (any Error).self) {
        try await store.setSubscriptionURL(server.opmlURL)
      }
      #expect(store.subscriptionURL.isEmpty)
      #expect(store.feeds.map(\.url) == [localURL])
    }

    // Connect successfully, then fail during refreshAll: shows error, local unchanged, still refreshes feeds.
    server.setOverride(nil)
    server.setItems([HostedSubscription(url: localURL, title: "Local", folder: "")])
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.feeds.count == 1)

    for (_, bad) in badResponses {
      store.errorMessage = nil
      server.setOverride { req in req.url?.path == "/api/subscriptions" ? bad : nil }
      await store.refreshAll()
      #expect(store.subscriptionsSyncError != nil)
      #expect(store.errorMessage != nil)
      #expect(store.feeds.map(\.url) == [localURL])
    }

    // Verify local feed was still fetched even when sync failed.
    let feedFetches = StubProtocol.requests(host: server.host).filter { $0.url?.path == "/local.xml" }.count
    #expect(feedFetches > 1)
  }

  @Test func refreshAllSyncsEvenWhenLocalHasNoFeeds() async throws {
    let server = HostedMockServer(host: "hosted-zero.test", initial: [])
    let newURL = "\(server.base)/new.xml"
    server.setFeed("/new.xml", .init(body: Fixtures.rss))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.feeds.isEmpty)

    // Another device adds a feed to the server.
    server.setItems([HostedSubscription(url: newURL, title: "From Remote", folder: "Remote")])
    await store.refreshAll()
    #expect(store.feeds.count == 1)
    #expect(store.feeds.first?.title == "From Remote")
    #expect(store.feeds.first?.unreadCount == 2)
    #expect(store.entries.count == 2)
  }

  @Test func writeBackMutationsAndRollbackOnFailure() async throws {
    let server = HostedMockServer(host: "hosted-write.test")
    let specialURL = "\(server.base)/feed.xml?a=1+2&b=3#top"
    let feed2URL = "\(server.base)/feed2.xml"
    let opmlListURL = "\(server.base)/list.opml"
    let opmlFeedURL = "\(server.base)/from-opml.xml"
    let importedFileURL = "\(server.base)/from-file.xml"

    server.setFeed("/feed.xml?a=1+2&b=3", .init(body: Fixtures.rss))
    server.setFeed("/feed2.xml", .init(body: Fixtures.atom))
    server.setFeed("/from-opml.xml", .init(body: Fixtures.rss))
    server.setFeed("/from-file.xml", .init(body: Fixtures.atom))
    server.setFeed(
      "/list.opml",
      .init(
        body: """
          <?xml version="1.0" encoding="UTF-8"?>
          <opml version="2.0"><body>
            <outline text="OPML/Folder" title="OPML/Folder">
              <outline type="rss" text="From OPML" xmlUrl="\(opmlFeedURL)"/>
            </outline>
          </body></opml>
          """))

    server.setItems([HostedSubscription(url: specialURL, title: "Special", folder: "Work/Dev")])

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.feeds.count == 1)
    #expect(store.feeds.first?.url == specialURL)
    #expect(store.feeds.first?.folder == "Work/Dev")

    // 1. Add single feed -> fetches first, then POSTs and selects the new feed.
    try await store.addFeed(feed2URL, folder: "Work/Dev")
    let addedFeed = try #require(store.feeds.first { $0.url == feed2URL })
    #expect(store.scope == .feed(addedFeed.id))
    #expect(addedFeed.unreadCount == 2)
    #expect(server.currentItems().contains { $0.url == feed2URL && $0.folder == "Work/Dev" })

    // Duplicate single feed throws alreadySubscribed.
    await #expect(throws: ReaderError.alreadySubscribed) {
      try await store.addFeed(feed2URL, folder: "Work/Dev")
    }

    // 2. Add OPML URL -> POSTs all items.
    try await store.addFeed(opmlListURL)
    #expect(store.scope == .all)
    #expect(server.currentItems().contains { $0.url == opmlFeedURL && $0.folder == "OPML/Folder" })

    // 3. Import OPML file -> POSTs all items.
    let fileOPML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <opml version="2.0"><body>
        <outline type="rss" text="From File" xmlUrl="\(importedFileURL)"/>
      </body></opml>
      """
    let importedCount = try await store.importOPML(Data(fileOPML.utf8))
    #expect(importedCount == 1)
    #expect(server.currentItems().contains { $0.url == importedFileURL && $0.title == "From File" })

    // 4. Rename -> PUT with both title and folder.
    let f2 = try #require(store.feeds.first { $0.url == feed2URL })
    await store.rename(f2, to: "Feed Two Renamed")
    #expect(store.feeds.first { $0.url == feed2URL }?.title == "Feed Two Renamed")
    #expect(server.currentItems().first { $0.url == feed2URL }?.title == "Feed Two Renamed")
    #expect(server.currentItems().first { $0.url == feed2URL }?.folder == "Work/Dev")

    // 5. Move -> PUT with both title and folder.
    await store.move(try #require(store.feeds.first { $0.url == feed2URL }), toFolder: "Reading/Later")
    #expect(store.feeds.first { $0.url == feed2URL }?.folder == "Reading/Later")
    #expect(server.currentItems().first { $0.url == feed2URL }?.folder == "Reading/Later")

    // 6. Rename folder -> single PUT submitting all feeds in that folder.
    await store.move(try #require(store.feeds.first { $0.url == importedFileURL }), toFolder: "Work/Dev")
    let putCountBefore = StubProtocol.requests(host: server.host).filter { $0.httpMethod == "PUT" }.count
    store.show(.folder("Work/Dev"))
    await store.renameFolder("Work/Dev", to: "Team/Core")
    let putRequests = StubProtocol.requests(host: server.host).filter { $0.httpMethod == "PUT" }
    #expect(putRequests.count == putCountBefore + 1)
    #expect(store.scope == .folder("Team/Core"))
    #expect(server.currentItems().filter { $0.folder == "Team/Core" }.count == 2)
    #expect(server.currentItems().filter { $0.folder == "Work/Dev" }.isEmpty)

    // 7. Failure on every write leaves local unchanged and reports error.
    func snapshot() -> [HostedSubscription] {
      store.feeds.map { HostedSubscription(url: $0.url, title: $0.title, folder: $0.folder) }
    }
    let snapshotBeforeFailures = snapshot()
    server.setOverride { req in
      req.url?.path == "/api/subscriptions"
        ? HostedMockServer.jsonReply(["ok": false, "error": "server down"], status: 503) : nil
    }

    await store.rename(try #require(store.feeds.first { $0.url == specialURL }), to: "Should Fail")
    #expect(store.errorMessage == "server down")
    #expect(snapshot() == snapshotBeforeFailures)

    store.errorMessage = nil
    await store.move(try #require(store.feeds.first { $0.url == specialURL }), toFolder: "Nope")
    #expect(store.errorMessage == "server down")
    #expect(snapshot() == snapshotBeforeFailures)

    store.errorMessage = nil
    await store.renameFolder("Team/Core", to: "Nope")
    #expect(store.errorMessage == "server down")
    #expect(snapshot() == snapshotBeforeFailures)

    store.errorMessage = nil
    await store.delete(try #require(store.feeds.first { $0.url == specialURL }))
    #expect(store.errorMessage == "server down")
    #expect(snapshot() == snapshotBeforeFailures)

    await #expect(throws: ReaderError.server("server down")) {
      try await store.addFeed("\(server.base)/feed2.xml")
    }
    #expect(snapshot() == snapshotBeforeFailures)

    await #expect(throws: ReaderError.server("server down")) {
      _ = try await store.importOPML(Data(fileOPML.utf8))
    }
    #expect(snapshot() == snapshotBeforeFailures)

    // 8. Delete with &, ?, +, # percent-encoded properly (including + -> %2B).
    server.setOverride(nil)
    let specialFeed = try #require(store.feeds.first { $0.url == specialURL })
    store.show(.feed(specialFeed.id))
    await store.delete(specialFeed)
    #expect(!store.feeds.contains { $0.url == specialURL })
    #expect(!server.currentItems().contains { $0.url == specialURL })
    #expect(store.scope == .all)

    let deleteReq = try #require(StubProtocol.requests(host: server.host).last { $0.httpMethod == "DELETE" })
    let rawQuery = try #require(deleteReq.url?.query)
    #expect(rawQuery.contains("%2B"))
    #expect(rawQuery.contains("%26"))
    #expect(rawQuery.contains("%3F"))
    #expect(rawQuery.contains("%23"))
    #expect(!rawQuery.dropFirst(4).contains("+"))
    #expect(!rawQuery.dropFirst(4).contains("&"))
  }

  @Test func earlierGetDoesNotOverwriteLaterMutation() async throws {
    let server = HostedMockServer(host: "hosted-serial.test")
    let feedURL = "\(server.base)/a.xml"
    server.setFeed("/a.xml", .init(body: Fixtures.rss))
    server.setItems([HostedSubscription(url: feedURL, title: "Original", folder: "")])

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    let feed = try #require(store.feeds.first)

    let getStarted = DispatchSemaphore(value: 0)
    let allowGetFinish = DispatchSemaphore(value: 0)
    final class Flag: @unchecked Sendable {
      private let lock = NSLock()
      private var value = false
      func take() -> Bool {
        lock.withLock {
          if !value {
            value = true
            return true
          }
          return false
        }
      }
    }
    let firstGet = Flag()

    server.setOverride { req in
      guard req.url?.path == "/api/subscriptions", req.httpMethod == "GET" else { return nil }
      if firstGet.take() {
        getStarted.signal()
        allowGetFinish.wait()
        return HostedMockServer.jsonReply([
          "ok": true,
          "subscriptions": [["url": feedURL, "title": "Original", "folder": ""]],
        ])
      }
      return nil
    }

    let refreshTask = Task { await store.refreshAll() }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        getStarted.wait()
        continuation.resume()
      }
    }

    // Start a rename while the GET from refreshAll is still in flight.
    let renameTask = Task { await store.rename(feed, to: "Edited Title") }
    // Give rename a moment to enqueue behind the GET.
    try await Task.sleep(for: .milliseconds(30))
    allowGetFinish.signal()

    await refreshTask.value
    await renameTask.value

    #expect(store.feeds.first?.title == "Edited Title")
    #expect(server.currentItems().first?.title == "Edited Title")
  }

  @Test func clearingOrChangingURLDiscardsInFlightResult() async throws {
    let serverA = HostedMockServer(host: "hosted-race-a.test")
    let feedA = "\(serverA.base)/a.xml"
    serverA.setFeed("/a.xml", .init(body: Fixtures.rss))
    serverA.setItems([HostedSubscription(url: feedA, title: "A", folder: "")])

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(serverA.opmlURL)
    #expect(store.feeds.map(\.url) == [feedA])

    let getStarted = DispatchSemaphore(value: 0)
    let allowGetFinish = DispatchSemaphore(value: 0)
    serverA.setOverride { req in
      guard req.url?.path == "/api/subscriptions", req.httpMethod == "GET" else { return nil }
      getStarted.signal()
      allowGetFinish.wait()
      // Return empty list that would wipe local feeds if not discarded!
      return HostedMockServer.jsonReply(["ok": true, "subscriptions": []])
    }

    let refreshTask = Task { await store.refreshAll() }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        getStarted.wait()
        continuation.resume()
      }
    }

    // Clear the subscription URL while the GET is in flight.
    try await store.setSubscriptionURL("")
    #expect(store.subscriptionURL.isEmpty)

    allowGetFinish.signal()
    await refreshTask.value

    // Local feed is preserved because the in-flight GET was invalidated.
    #expect(store.feeds.map(\.url) == [feedA])
    #expect(store.subscriptionsSyncError == nil)

    // Also test switching to a second server while an earlier GET to serverA is still in flight.
    serverA.setOverride(nil)
    try await store.setSubscriptionURL(serverA.opmlURL)
    let serverB = HostedMockServer(host: "hosted-race-b.test")
    let feedB = "\(serverB.base)/b.xml"
    serverB.setFeed("/b.xml", .init(body: Fixtures.atom))
    serverB.setItems([HostedSubscription(url: feedB, title: "B", folder: "")])

    let get2Started = DispatchSemaphore(value: 0)
    let allowGet2Finish = DispatchSemaphore(value: 0)
    serverA.setOverride { req in
      guard req.url?.path == "/api/subscriptions", req.httpMethod == "GET" else { return nil }
      get2Started.signal()
      allowGet2Finish.wait()
      return HostedMockServer.jsonReply([
        "ok": true,
        "subscriptions": [["url": feedA, "title": "Stale A", "folder": ""]],
      ])
    }

    let refreshTask2 = Task { await store.refreshAll() }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        get2Started.wait()
        continuation.resume()
      }
    }

    try await store.setSubscriptionURL(serverB.opmlURL)
    #expect(store.subscriptionURL == serverB.opmlURL)
    #expect(store.feeds.map(\.url) == [feedB])

    allowGet2Finish.signal()
    await refreshTask2.value

    #expect(store.subscriptionURL == serverB.opmlURL)
    #expect(store.feeds.map(\.url) == [feedB])
  }

  @Test func scopeAdjustsWhenSelectedFeedOrFolderChangesDuringSync() async throws {
    let server = HostedMockServer(host: "hosted-scope.test")
    let feed1 = "\(server.base)/1.xml"
    let feed2 = "\(server.base)/2.xml"
    server.setFeed("/1.xml", .init(body: Fixtures.rss))
    server.setFeed("/2.xml", .init(body: Fixtures.atom))
    server.setItems([
      HostedSubscription(url: feed1, title: "One", folder: "Tech"),
      HostedSubscription(url: feed2, title: "Two", folder: "Tech"),
    ])

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)

    // Selected folder renamed on server -> follows the new folder name.
    store.show(.folder("Tech"))
    server.setItems([
      HostedSubscription(url: feed1, title: "One", folder: "Engineering"),
      HostedSubscription(url: feed2, title: "Two", folder: "Engineering"),
    ])
    await store.refreshAll()
    #expect(store.scope == .folder("Engineering"))

    // Selected folder deleted (feeds moved out / deleted) -> falls back to .all.
    server.setItems([HostedSubscription(url: feed1, title: "One Renamed", folder: "")])
    await store.refreshAll()
    #expect(store.scope == .all)

    // Selected feed renamed -> keeps .feed(id) and updates scopeTitle.
    let f1 = try #require(store.feeds.first { $0.url == feed1 })
    store.show(.feed(f1.id))
    server.setItems([HostedSubscription(url: feed1, title: "One Again", folder: "")])
    await store.refreshAll()
    #expect(store.scope == .feed(f1.id))
    #expect(store.scopeTitle == "One Again")

    // Selected feed deleted -> falls back to .all.
    server.setItems([])
    await store.refreshAll()
    #expect(store.scope == .all)
    #expect(store.feeds.isEmpty)
  }

  @Test func emptyURLMakesNoHostedRequestsAndClearingKeepsLocalSubscriptions() async throws {
    let server = HostedMockServer(host: "hosted-local.test")
    let feedURL = "\(server.base)/local.xml"
    server.setFeed("/local.xml", .init(body: Fixtures.rss))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed(feedURL, folder: "Local")
    let f = try #require(store.feeds.first)
    await store.rename(f, to: "Local Renamed")
    await store.move(try #require(store.feeds.first), toFolder: "Moved")
    await store.renameFolder("Moved", to: "RenamedFolder")
    await store.refreshAll()

    let hostedReqs = StubProtocol.requests(host: server.host).filter { $0.url?.path == "/api/subscriptions" }
    #expect(hostedReqs.isEmpty)

    // Connect, then clear: local feeds stay, and subsequent edits make no hosted requests.
    server.setItems([HostedSubscription(url: feedURL, title: "Hosted", folder: "Sync")])
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.feeds.count == 1)

    try await store.setSubscriptionURL("")
    #expect(store.subscriptionURL.isEmpty)
    #expect(store.feeds.count == 1)

    let countAfterClear = StubProtocol.requests(host: server.host).filter { $0.url?.path == "/api/subscriptions" }.count
    await store.rename(try #require(store.feeds.first), to: "Offline Edit")
    await store.refreshAll()
    let countLater = StubProtocol.requests(host: server.host).filter { $0.url?.path == "/api/subscriptions" }.count
    #expect(countLater == countAfterClear)
    #expect(store.feeds.first?.title == "Offline Edit")
  }

  @Test func connectSwitchDoesNotOverwriteConcurrentMutation() async throws {
    // Two aliases (e.g. IP and hostname) pointing to the same underlying subscription list.
    let shared = HostedMockServer(host: "hosted-switch-ip.test")
    let feedURL = "\(shared.base)/a.xml"
    shared.setFeed("/a.xml", .init(body: Fixtures.rss))
    shared.setItems([HostedSubscription(url: feedURL, title: "Old Title", folder: "")])

    let aliasHost = "hosted-switch-dns.test"
    let firstGetStarted = DispatchSemaphore(value: 0)
    let allowFirstGetFinish = DispatchSemaphore(value: 0)
    final class Counter: @unchecked Sendable {
      private let lock = NSLock()
      private var n = 0
      func next() -> Int {
        lock.withLock {
          n += 1
          return n
        }
      }
    }
    let counter = Counter()

    StubProtocol.handle(host: aliasHost) { req in
      guard req.url?.path == "/api/subscriptions" else { return .init(status: 404) }
      if counter.next() == 1 {
        // Capture stale snapshot before rename happens, then pause until after rename completes.
        let stale = shared.currentItems().map { ["url": $0.url, "title": $0.title, "folder": $0.folder] }
        firstGetStarted.signal()
        allowFirstGetFinish.wait()
        return HostedMockServer.jsonReply(["ok": true, "subscriptions": stale])
      }
      let latest = shared.currentItems().map { ["url": $0.url, "title": $0.title, "folder": $0.folder] }
      return HostedMockServer.jsonReply(["ok": true, "subscriptions": latest])
    }

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(shared.opmlURL)
    let feed = try #require(store.feeds.first)

    let switchTask = Task { try await store.setSubscriptionURL("http://\(aliasHost):8787/subscriptions.opml") }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        firstGetStarted.wait()
        continuation.resume()
      }
    }

    // Rename completes via the old address while the switch GET is still in flight.
    await store.rename(feed, to: "New Title")
    #expect(store.feeds.first?.title == "New Title")

    allowFirstGetFinish.signal()
    try await switchTask.value

    // Switching must not overwrite the rename with the stale GET snapshot.
    #expect(store.subscriptionURL == "http://\(aliasHost):8787/subscriptions.opml")
    #expect(store.feeds.first?.title == "New Title")
  }

  @Test func supersededConnectCallIsDiscarded() async throws {
    let serverA = HostedMockServer(host: "hosted-ticket-a.test")
    let feedA = "\(serverA.base)/a.xml"
    serverA.setFeed("/a.xml", .init(body: Fixtures.rss))
    serverA.setItems([HostedSubscription(url: feedA, title: "A", folder: "")])

    let serverB = HostedMockServer(host: "hosted-ticket-b.test")
    let feedB = "\(serverB.base)/b.xml"
    serverB.setFeed("/b.xml", .init(body: Fixtures.atom))
    serverB.setItems([HostedSubscription(url: feedB, title: "B", folder: "")])

    let aStarted = DispatchSemaphore(value: 0)
    let allowAFinish = DispatchSemaphore(value: 0)
    serverA.setOverride { req in
      guard req.url?.path == "/api/subscriptions" else { return nil }
      aStarted.signal()
      allowAFinish.wait()
      return HostedMockServer.jsonReply([
        "ok": true, "subscriptions": [["url": feedA, "title": "A", "folder": ""]],
      ])
    }

    let bStarted = DispatchSemaphore(value: 0)
    let allowBFinish = DispatchSemaphore(value: 0)
    serverB.setOverride { req in
      guard req.url?.path == "/api/subscriptions" else { return nil }
      bStarted.signal()
      allowBFinish.wait()
      return HostedMockServer.jsonReply([
        "ok": true, "subscriptions": [["url": feedB, "title": "B", "folder": ""]],
      ])
    }

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })

    let taskA = Task { try await store.setSubscriptionURL(serverA.opmlURL) }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        aStarted.wait()
        continuation.resume()
      }
    }

    let taskB = Task { try await store.setSubscriptionURL(serverB.opmlURL) }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        bStarted.wait()
        continuation.resume()
      }
    }

    // Even if A finishes before B, A is superseded and must not be saved.
    allowAFinish.signal()
    try await taskA.value
    #expect(store.subscriptionURL.isEmpty)
    #expect(store.feeds.isEmpty)

    allowBFinish.signal()
    try await taskB.value
    #expect(store.subscriptionURL == serverB.opmlURL)
    #expect(store.feeds.map(\.url) == [feedB])
  }

  @Test func staleFeedFetchDoesNotPolluteNewFeedReusingSQLiteID() async throws {
    let server = HostedMockServer(host: "hosted-id-reuse.test")
    let feedA = "\(server.base)/a.xml"
    let feedB = "\(server.base)/b.xml"
    server.setFeed("/a.xml", .init(body: Fixtures.rss))
    server.setFeed("/b.xml", .init(body: Fixtures.atom))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed(feedA)
    let idA = try #require(store.feeds.first?.id)

    let fetchAStarted = DispatchSemaphore(value: 0)
    let allowFetchAFinish = DispatchSemaphore(value: 0)
    server.setOverride { req in
      guard req.url?.path == "/a.xml" else { return nil }
      fetchAStarted.signal()
      allowFetchAFinish.wait()
      return StubProtocol.Response(body: Fixtures.rss)
    }

    let refreshTask = Task { await store.refreshAll() }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        fetchAStarted.wait()
        continuation.resume()
      }
    }

    // Connect to empty list (deletes A), then clear and add B so SQLite reuses idA for B.
    server.setItems([])
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.feeds.isEmpty)

    try await store.setSubscriptionURL("")
    try await store.addFeed(feedB)
    let idB = try #require(store.feeds.first?.id)
    #expect(idB == idA)
    let titlesBefore = store.entries.map(\.title)

    allowFetchAFinish.signal()
    await refreshTask.value

    // Feed B must only have its own Atom entries, never A's RSS entries.
    store.show(.feed(idB))
    #expect(store.feeds.count == 1)
    #expect(store.feeds.first?.url == feedB)
    #expect(store.entries.map(\.title) == titlesBefore)
  }

  @Test func queuedDeleteRenameMoveIgnoreReusedSQLiteID() async throws {
    let server = HostedMockServer(host: "hosted-queued-id-reuse.test")
    let feedA = "\(server.base)/a.xml"
    let feedB = "\(server.base)/b.xml"
    server.setFeed("/a.xml", .init(body: Fixtures.rss))
    server.setFeed("/b.xml", .init(body: Fixtures.atom))
    server.setItems([HostedSubscription(url: feedA, title: "A", folder: "")])

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    let staleA = try #require(store.feeds.first)

    // Server deleted A remotely; block the refresh GET while queueing import(B) + delete(staleA).
    server.setItems([])
    let getStarted = DispatchSemaphore(value: 0)
    let allowGetFinish = DispatchSemaphore(value: 0)
    final class Flag: @unchecked Sendable {
      private let lock = NSLock()
      private var taken = false
      func take() -> Bool {
        lock.withLock {
          if !taken {
            taken = true
            return true
          }
          return false
        }
      }
    }
    let firstGet = Flag()
    server.setOverride { req in
      guard req.url?.path == "/api/subscriptions", req.httpMethod == "GET" else { return nil }
      if firstGet.take() {
        getStarted.signal()
        allowGetFinish.wait()
        return HostedMockServer.jsonReply(["ok": true, "subscriptions": []])
      }
      return nil
    }

    let refreshTask = Task { await store.refreshAll() }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        getStarted.wait()
        continuation.resume()
      }
    }

    let opmlB = """
      <?xml version="1.0" encoding="UTF-8"?>
      <opml version="2.0"><body>
        <outline type="rss" text="B" xmlUrl="\(feedB)"/>
      </body></opml>
      """
    let importTask = Task { try await store.importOPML(Data(opmlB.utf8)) }
    let renameTask = Task { await store.rename(staleA, to: "Wrong Rename") }
    let moveTask = Task { await store.move(staleA, toFolder: "Wrong Folder") }
    let deleteTask = Task { await store.delete(staleA) }

    try await Task.sleep(for: .milliseconds(30))
    allowGetFinish.signal()

    await refreshTask.value
    #expect(try await importTask.value == 1)
    await renameTask.value
    await moveTask.value
    await deleteTask.value

    // B reused staleA.id, yet staleA's queued rename/move/delete must NOT touch B.
    let keptB = try #require(store.feeds.first)
    #expect(keptB.id == staleA.id)
    #expect(keptB.url == feedB)
    #expect(keptB.title == "B")
    #expect(keptB.folder == "")
    #expect(server.currentItems() == [HostedSubscription(url: feedB, title: "B", folder: "")])
  }

  @Test func opmlRoundTripWithNonASCIIURLDoesNotDuplicate() async throws {
    let server = HostedMockServer(host: "hosted-unicode-opml.test")
    let unicodeURL = "https://example.com/新闻.xml"
    server.setItems([HostedSubscription(url: unicodeURL, title: "中文源", folder: "资讯/国内")])

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.feeds.map(\.url) == [unicodeURL])

    let exported = store.exportOPML()
    let added = try await store.importOPML(exported)
    #expect(added == 0)
    #expect(store.feeds.count == 1)
    #expect(store.feeds.first?.url == unicodeURL)
    #expect(server.currentItems().count == 1)
    #expect(server.currentItems().first?.url == unicodeURL)
  }

  @Test func hostedFolderOrderFollowsServerAndRollsBackOnFailure() async throws {
    let server = HostedMockServer(
      host: "hosted-folder-order.test",
      initial: [
        HostedSubscription(url: "http://hosted-folder-order.test:8787/a.xml", title: "A", folder: "Alpha"),
        HostedSubscription(url: "http://hosted-folder-order.test:8787/b.xml", title: "B", folder: "Beta"),
        HostedSubscription(url: "http://hosted-folder-order.test:8787/c.xml", title: "C", folder: "Gamma"),
        HostedSubscription(url: "http://hosted-folder-order.test:8787/u.xml", title: "Ungrouped", folder: ""),
      ],
      folders: ["Gamma", "Alpha", "Beta"]
    )
    for path in ["/a.xml", "/b.xml", "/c.xml", "/d.xml", "/u.xml"] {
      server.setFeed(path, .init(body: Fixtures.rss))
    }

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.folders == ["Gamma", "Alpha", "Beta"])

    // Reorder writes to PUT /api/subscriptions/folders and adopts server response.
    await store.reorderFolders(["Beta", "Gamma", "Alpha"])
    #expect(store.folders == ["Beta", "Gamma", "Alpha"])
    #expect(server.currentFolders() == ["Beta", "Gamma", "Alpha"])

    // Exported OPML preserves the same folder order with ungrouped feeds first.
    let exportedXML = String(decoding: store.exportOPML(), as: UTF8.self)
    let uPos = try #require(exportedXML.range(of: "xmlUrl=\"\(server.base)/u.xml\"")).lowerBound
    let betaPos = try #require(exportedXML.range(of: "title=\"Beta\"")).lowerBound
    let gammaPos = try #require(exportedXML.range(of: "title=\"Gamma\"")).lowerBound
    let alphaPos = try #require(exportedXML.range(of: "title=\"Alpha\"")).lowerBound
    #expect(uPos < betaPos)
    #expect(betaPos < gammaPos)
    #expect(gammaPos < alphaPos)

    // Subsequent add / renameFolder / delete follow server's folders response.
    try await store.addFeed("\(server.base)/d.xml", folder: "Delta")
    #expect(store.folders == ["Beta", "Gamma", "Alpha", "Delta"])

    await store.renameFolder("Gamma", to: "Gamma2")
    #expect(store.folders == ["Beta", "Gamma2", "Alpha", "Delta"])

    let deltaFeed = try #require(store.feeds.first { $0.folder == "Delta" })
    await store.delete(deltaFeed)
    #expect(store.folders == ["Beta", "Gamma2", "Alpha"])

    // Refresh follows remote reorder made by another client.
    server.setFolders(["Alpha", "Beta", "Gamma2"])
    await store.refreshAll()
    #expect(store.folders == ["Alpha", "Beta", "Gamma2"])

    // Failure on PUT /api/subscriptions/folders keeps local order unchanged and reports error.
    server.setOverride { req in
      req.url?.path == "/api/subscriptions/folders"
        ? HostedMockServer.jsonReply(["ok": false, "error": "server busy"], status: 503) : nil
    }
    store.errorMessage = nil
    await store.reorderFolders(["Gamma2", "Alpha", "Beta"])
    #expect(store.folders == ["Alpha", "Beta", "Gamma2"])
    #expect(store.errorMessage == "server busy")

    // Missing folders field on PUT /api/subscriptions/folders also fails and preserves order.
    server.setOverride { req in
      req.url?.path == "/api/subscriptions/folders"
        ? HostedMockServer.jsonReply(["ok": true, "subscriptions": []]) : nil
    }
    store.errorMessage = nil
    await store.reorderFolders(["Gamma2", "Alpha", "Beta"])
    #expect(store.folders == ["Alpha", "Beta", "Gamma2"])
    #expect(store.errorMessage != nil)
  }

  @Test func olderServerWithoutFoldersFallsBackToNameOrderAndFailsReorder() async throws {
    let server = HostedMockServer(
      host: "hosted-legacy-folders.test",
      initial: [
        HostedSubscription(url: "http://hosted-legacy-folders.test:8787/z.xml", title: "Z", folder: "Zulu"),
        HostedSubscription(url: "http://hosted-legacy-folders.test:8787/a.xml", title: "A", folder: "Alpha"),
      ],
      omitFolders: true
    )
    server.setFeed("/z.xml", .init(body: Fixtures.rss))
    server.setFeed("/a.xml", .init(body: Fixtures.rss))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    // Seed a local custom order before connecting to the older server.
    try await store.addFeed("\(server.base)/z.xml", folder: "Zulu")
    try await store.addFeed("\(server.base)/a.xml", folder: "Alpha")
    await store.reorderFolders(["Zulu", "Alpha"])
    #expect(store.folders == ["Zulu", "Alpha"])

    // Connecting to an older server without `folders` clears stale local order and sorts by name.
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.folders == ["Alpha", "Zulu"])

    // Reorder hits 404 on older server -> reports error, order stays unchanged.
    store.errorMessage = nil
    await store.reorderFolders(["Zulu", "Alpha"])
    #expect(store.folders == ["Alpha", "Zulu"])
    #expect(store.errorMessage != nil)
  }

  @Test func earlierRefreshDoesNotOverwriteFolderReorder() async throws {
    let server = HostedMockServer(
      host: "hosted-reorder-race.test",
      initial: [
        HostedSubscription(url: "http://hosted-reorder-race.test:8787/a.xml", title: "A", folder: "Alpha"),
        HostedSubscription(url: "http://hosted-reorder-race.test:8787/b.xml", title: "B", folder: "Beta"),
      ],
      folders: ["Alpha", "Beta"]
    )
    server.setFeed("/a.xml", .init(body: Fixtures.rss))
    server.setFeed("/b.xml", .init(body: Fixtures.rss))

    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.setSubscriptionURL(server.opmlURL)
    #expect(store.folders == ["Alpha", "Beta"])

    // 1. Slow refresh GET started before reorder must not overwrite the reorder.
    let getStarted = DispatchSemaphore(value: 0)
    let allowGetFinish = DispatchSemaphore(value: 0)
    final class Flag: @unchecked Sendable {
      private let lock = NSLock()
      private var taken = false
      func take() -> Bool {
        lock.withLock {
          if !taken { taken = true; return true }
          return false
        }
      }
    }
    let firstGet = Flag()
    server.setOverride { req in
      guard req.url?.path == "/api/subscriptions", req.httpMethod == "GET" else { return nil }
      if firstGet.take() {
        getStarted.signal()
        allowGetFinish.wait()
        return HostedMockServer.jsonReply([
          "ok": true,
          "subscriptions": [
            ["url": "\(server.base)/a.xml", "title": "A", "folder": "Alpha"],
            ["url": "\(server.base)/b.xml", "title": "B", "folder": "Beta"],
          ],
          "folders": ["Alpha", "Beta"],
        ])
      }
      return nil
    }

    let refreshTask = Task { await store.refreshAll() }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        getStarted.wait()
        continuation.resume()
      }
    }

    let reorderTask = Task { await store.reorderFolders(["Beta", "Alpha"]) }
    try await Task.sleep(for: .milliseconds(30))
    allowGetFinish.signal()

    await refreshTask.value
    await reorderTask.value
    #expect(store.folders == ["Beta", "Alpha"])
    #expect(server.currentFolders() == ["Beta", "Alpha"])

    // 2. Stale connect/alias switch GET arriving during reorder must also not overwrite it.
    let aliasHost = "hosted-reorder-alias.test"
    let switchGetStarted = DispatchSemaphore(value: 0)
    let allowSwitchGetFinish = DispatchSemaphore(value: 0)
    let firstAliasGet = Flag()
    StubProtocol.handle(host: aliasHost) { req in
      guard req.url?.path == "/api/subscriptions", req.httpMethod == "GET" else { return .init(status: 404) }
      if firstAliasGet.take() {
        let staleSubs = server.currentItems().map { ["url": $0.url, "title": $0.title, "folder": $0.folder] }
        let staleFolders = server.currentFolders()
        switchGetStarted.signal()
        allowSwitchGetFinish.wait()
        return HostedMockServer.jsonReply(["ok": true, "subscriptions": staleSubs, "folders": staleFolders])
      }
      let latestSubs = server.currentItems().map { ["url": $0.url, "title": $0.title, "folder": $0.folder] }
      return HostedMockServer.jsonReply(["ok": true, "subscriptions": latestSubs, "folders": server.currentFolders()])
    }

    let switchTask = Task { try await store.setSubscriptionURL("http://\(aliasHost):8787/subscriptions.opml") }
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        switchGetStarted.wait()
        continuation.resume()
      }
    }

    await store.reorderFolders(["Alpha", "Beta"])
    #expect(store.folders == ["Alpha", "Beta"])

    allowSwitchGetFinish.signal()
    try await switchTask.value
    #expect(store.folders == ["Alpha", "Beta"])
  }

  @Test func localFolderOrderRulesPersistAcrossRelaunch() async throws {
    let host = "local-folder-order.test"
    let base = "https://\(host)"
    for path in ["/a.xml", "/b.xml", "/c.xml", "/d.xml", "/e.xml", "/f.xml", "/g.xml"] {
      StubProtocol.set("\(base)\(path)", .init(body: Fixtures.rss))
    }

    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    var store = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store.addFeed("\(base)/c.xml", folder: "Charlie")
    try await store.addFeed("\(base)/a.xml", folder: "Alpha")
    try await store.addFeed("\(base)/b.xml", folder: "Bravo")
    // Before custom reorder, folders sort by name.
    #expect(store.folders == ["Alpha", "Bravo", "Charlie"])

    // Custom reorder persists across relaunch.
    await store.reorderFolders(["Charlie", "Alpha", "Bravo"])
    #expect(store.folders == ["Charlie", "Alpha", "Bravo"])
    store = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(store.folders == ["Charlie", "Alpha", "Bravo"])

    // New folder after custom reorder goes to the end; batch OPML preserves input order.
    try await store.addFeed("\(base)/d.xml", folder: "00First")
    #expect(store.folders == ["Charlie", "Alpha", "Bravo", "00First"])
    let opml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <opml version="2.0"><body>
        <outline text="Zebra" title="Zebra">
          <outline type="rss" text="E" xmlUrl="\(base)/e.xml"/>
        </outline>
        <outline text="Aardvark" title="Aardvark">
          <outline type="rss" text="F" xmlUrl="\(base)/f.xml"/>
        </outline>
      </body></opml>
      """
    #expect(try await store.importOPML(Data(opml.utf8)) == 2)
    #expect(store.folders == ["Charlie", "Alpha", "Bravo", "00First", "Zebra", "Aardvark"])

    // Rename to new name keeps original position.
    await store.renameFolder("Alpha", to: "AlphaRenamed")
    #expect(store.folders == ["Charlie", "AlphaRenamed", "Bravo", "00First", "Zebra", "Aardvark"])

    // Rename into an existing folder merges and keeps target's position.
    await store.renameFolder("Bravo", to: "Zebra")
    #expect(store.folders == ["Charlie", "AlphaRenamed", "00First", "Zebra", "Aardvark"])

    // Emptying a folder removes its slot; recreating the same name appends it to the end.
    let firstFeed = try #require(store.feeds.first { $0.folder == "00First" })
    await store.delete(firstFeed)
    #expect(store.folders == ["Charlie", "AlphaRenamed", "Zebra", "Aardvark"])
    try await store.addFeed("\(base)/g.xml", folder: "00First")
    #expect(store.folders == ["Charlie", "AlphaRenamed", "Zebra", "Aardvark", "00First"])

    // Moving the only feed in a folder to a brand-new folder preserves its position; moving to existing merges.
    let charlieFeed = try #require(store.feeds.first { $0.folder == "Charlie" })
    await store.move(charlieFeed, toFolder: "CharlieMoved")
    #expect(store.folders == ["CharlieMoved", "AlphaRenamed", "Zebra", "Aardvark", "00First"])

    // OPML export uses the same folder order.
    let exported = String(decoding: store.exportOPML(), as: UTF8.self)
    let p1 = try #require(exported.range(of: "title=\"CharlieMoved\"")).lowerBound
    let p2 = try #require(exported.range(of: "title=\"AlphaRenamed\"")).lowerBound
    let p3 = try #require(exported.range(of: "title=\"00First\"")).lowerBound
    #expect(p1 < p2)
    #expect(p2 < p3)

    // Persists across relaunch.
    store = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(store.folders == ["CharlieMoved", "AlphaRenamed", "Zebra", "Aardvark", "00First"])
  }

  @Test func clearingHostedURLPreservesOrderAndOfflineLaunchShowsLastOrder() async throws {
    let server = HostedMockServer(
      host: "hosted-offline-clear.test",
      initial: [
        HostedSubscription(url: "http://hosted-offline-clear.test:8787/1.xml", title: "One", folder: "News"),
        HostedSubscription(url: "http://hosted-offline-clear.test:8787/2.xml", title: "Two", folder: "Tech"),
        HostedSubscription(url: "http://hosted-offline-clear.test:8787/3.xml", title: "Three", folder: "Design"),
      ],
      folders: ["Tech", "Design", "News"]
    )
    for path in ["/1.xml", "/2.xml", "/3.xml"] {
      server.setFeed(path, .init(body: Fixtures.rss))
    }

    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store1 = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    try await store1.setSubscriptionURL(server.opmlURL)
    #expect(store1.folders == ["Tech", "Design", "News"])

    // Offline launch shows the last synced folder order, even after refreshAll fails.
    server.setOverride { _ in StubProtocol.Response(error: URLError(.cannotConnectToHost)) }
    let offlineStore = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(offlineStore.folders == ["Tech", "Design", "News"])
    await offlineStore.refreshAll()
    #expect(offlineStore.subscriptionsSyncError != nil)
    #expect(offlineStore.folders == ["Tech", "Design", "News"])

    // Clearing the hosted subscription URL keeps both local feeds and the current folder order.
    try await offlineStore.setSubscriptionURL("")
    #expect(offlineStore.subscriptionURL.isEmpty)
    #expect(offlineStore.feeds.count == 3)
    #expect(offlineStore.folders == ["Tech", "Design", "News"])

    // Order survives relaunch after clearing.
    let localAfterClear = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(localAfterClear.subscriptionURL.isEmpty)
    #expect(localAfterClear.folders == ["Tech", "Design", "News"])
  }

  @Test func legacyDatabaseOpensAndSupportsFolderOrderUpgrade() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    // Create a legacy database schema (before icon column and before folder.order existed).
    var handle: OpaquePointer?
    try #require(sqlite3_open(path, &handle) == SQLITE_OK)
    let legacySQL = """
      CREATE TABLE feeds (
        id INTEGER PRIMARY KEY,
        url TEXT NOT NULL UNIQUE,
        title TEXT NOT NULL,
        site_url TEXT,
        folder TEXT NOT NULL DEFAULT '',
        etag TEXT,
        last_modified TEXT,
        last_error TEXT,
        last_fetched_at REAL,
        created_at REAL NOT NULL
      );
      CREATE TABLE entries (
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
      CREATE TABLE saved (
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
      CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      INSERT INTO feeds (url, title, folder, created_at) VALUES
        ('https://legacy.test/z.xml', 'Z Feed', 'Zulu', 100),
        ('https://legacy.test/a.xml', 'A Feed', 'Alpha', 101),
        ('https://legacy.test/n.xml', 'N Feed', 'News ', 102);
      """
    try #require(sqlite3_exec(handle, legacySQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(handle)

    let store = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(store.feeds.count == 3)
    #expect(store.folders == ["Alpha", "News ", "Zulu"])

    await store.reorderFolders(["News ", "Zulu", "Alpha"])
    #expect(store.folders == ["News ", "Zulu", "Alpha"])

    let reopened = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["zh-Hans"] })
    #expect(reopened.folders == ["News ", "Zulu", "Alpha"])
  }
}
