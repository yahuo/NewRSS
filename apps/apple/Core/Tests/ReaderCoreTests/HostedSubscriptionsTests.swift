import Foundation
import Testing

@testable import ReaderCore

/// In-memory fake of the NewRSS `/api/subscriptions` endpoint for isolated host tests.
private final class HostedMockServer: @unchecked Sendable {
  let host: String
  var base: String { "http://\(host):8787" }
  var opmlURL: String { "\(base)/subscriptions.opml" }

  private let lock = NSLock()
  private var items: [HostedSubscription] = []
  private var nextOverride: (@Sendable (URLRequest) -> StubProtocol.Response?)?
  private var feedBodies: [String: StubProtocol.Response] = [:]

  init(host: String, initial: [HostedSubscription] = []) {
    self.host = host
    self.items = initial
    StubProtocol.handle(host: host) { [weak self] request in
      guard let self else { return StubProtocol.Response(status: 500) }
      return self.respond(to: request)
    }
  }

  func setItems(_ list: [HostedSubscription]) {
    lock.withLock { items = list }
  }

  func currentItems() -> [HostedSubscription] {
    lock.withLock { items }
  }

  func setOverride(_ block: (@Sendable (URLRequest) -> StubProtocol.Response?)?) {
    lock.withLock { nextOverride = block }
  }

  func setFeed(_ path: String, _ response: StubProtocol.Response) {
    lock.withLock { feedBodies[path] = response }
  }

  private func respond(to request: URLRequest) -> StubProtocol.Response {
    if let override = lock.withLock({ nextOverride }), let custom = override(request) {
      return custom
    }

    guard let url = request.url else { return .init(status: 400) }
    if url.path != "/api/subscriptions" {
      let key = url.query.map { "\(url.path)?\($0)" } ?? url.path
      if let feed = lock.withLock({ feedBodies[key] ?? feedBodies[url.path] }) {
        return feed
      }
      return .init(status: 404)
    }

    switch request.httpMethod {
    case "GET":
      let list = lock.withLock { items }
      return Self.jsonReply(["ok": true, "subscriptions": Self.encode(list)])

    case "POST":
      guard let body = request.httpBody,
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let incoming = payload["subscriptions"] as? [[String: Any]]
      else {
        return Self.jsonReply(["ok": false, "error": "invalid payload"], status: 400)
      }
      let (added, list) = lock.withLock { () -> (Int, [HostedSubscription]) in
        var added = 0
        for raw in incoming {
          guard let subURL = raw["url"] as? String else { continue }
          let title = (raw["title"] as? String) ?? subURL
          let folder = (raw["folder"] as? String) ?? ""
          if !items.contains(where: { $0.url == subURL }) {
            items.append(HostedSubscription(url: subURL, title: title.isEmpty ? subURL : title, folder: folder))
            added += 1
          }
        }
        return (added, items)
      }
      return Self.jsonReply(["ok": true, "added": added, "subscriptions": Self.encode(list)])

    case "PUT":
      guard let body = request.httpBody,
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let incoming = payload["subscriptions"] as? [[String: Any]]
      else {
        return Self.jsonReply(["ok": false, "error": "invalid payload"], status: 400)
      }
      let (updated, list) = lock.withLock { () -> (Int, [HostedSubscription]) in
        var updated = 0
        for raw in incoming {
          guard let subURL = raw["url"] as? String,
            let title = raw["title"] as? String,
            let folder = raw["folder"] as? String
          else { continue }
          if let idx = items.firstIndex(where: { $0.url == subURL }) {
            items[idx].title = title.isEmpty ? subURL : title
            items[idx].folder = folder
            updated += 1
          }
        }
        return (updated, items)
      }
      return Self.jsonReply(["ok": true, "updated": updated, "subscriptions": Self.encode(list)])

    case "DELETE":
      guard let rawQuery = url.query, rawQuery.hasPrefix("url=") else {
        return Self.jsonReply(["ok": false, "error": "url is required"], status: 400)
      }
      let encoded = String(rawQuery.dropFirst(4))
      // Match Express query decoding (`+` becomes space when unencoded, `%2B` becomes `+`).
      let decoded = encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
      let (deleted, list) = lock.withLock { () -> (Int, [HostedSubscription]) in
        let before = items.count
        items.removeAll { $0.url == decoded }
        return (before - items.count, items)
      }
      return Self.jsonReply(["ok": true, "deleted": deleted, "subscriptions": Self.encode(list)])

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
}
