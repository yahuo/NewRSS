import Foundation
import Testing

@testable import ReaderCore

@Suite struct LocalizationTests {
  @Test(arguments: [
    (["zh-Hans"], InterfaceLanguage.simplifiedChinese),
    (["zh-Hans-CN"], InterfaceLanguage.simplifiedChinese),
    (["zh-Hant"], InterfaceLanguage.simplifiedChinese),
    (["zh-Hant-TW"], InterfaceLanguage.simplifiedChinese),
    (["zh-HK"], InterfaceLanguage.simplifiedChinese),
    (["zh"], InterfaceLanguage.simplifiedChinese),
    (["en"], InterfaceLanguage.english),
    (["en-US"], InterfaceLanguage.english),
    (["fr"], InterfaceLanguage.english),
    (["fr-FR", "zh-Hans-CN"], InterfaceLanguage.english),
    ([""], InterfaceLanguage.english),
    ([], InterfaceLanguage.english),
  ])
  func resolvesSystemLanguage(preferred: [String], expected: InterfaceLanguage) {
    #expect(InterfaceLanguage.system.resolved(preferredLanguages: preferred) == expected)
    #expect(InterfaceLanguage.system.locale(preferredLanguages: preferred).identifier == expected.rawValue)
    #expect(InterfaceLanguage.simplifiedChinese.resolved(preferredLanguages: preferred) == .simplifiedChinese)
    #expect(InterfaceLanguage.english.resolved(preferredLanguages: preferred) == .english)
  }

  @Test @MainActor func defaultDoesNotPersistAndFollowsSystemChanges() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    var system = ["zh-Hans-CN"]
    let store = try ReaderStore(databasePath: path, preferredLanguages: { system })
    #expect(store.language == .system)
    #expect(store.effectiveLocale.identifier == "zh-Hans")
    #expect(store.scopeTitle == "全部")

    // Default `.system` must not write a resolved language into the settings table.
    let db = try Database(path: path)
    #expect(try !db.hasSetting("ui.language"))

    // When the system language later changes, `.system` follows it.
    system = ["en-US"]
    #expect(store.effectiveLocale.identifier == "en")
    #expect(store.scopeTitle == "All")

    system = ["fr-FR"]
    #expect(store.effectiveLocale.identifier == "en")

    // Reopening still resolves dynamically against the current system language.
    let reopened = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    #expect(reopened.language == .system)
    #expect(reopened.effectiveLocale.identifier == "en")
  }

  @Test @MainActor func chosenLanguagePersistsAndClearingRestoresSystem() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    try store.setLanguage(.simplifiedChinese)
    #expect(store.language == .simplifiedChinese)
    #expect(store.effectiveLocale.identifier == "zh-Hans")
    #expect(store.title(for: .all) == "全部")
    #expect(store.title(for: .starred) == "收藏")

    let reopenedZH = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    #expect(reopenedZH.language == .simplifiedChinese)
    #expect(reopenedZH.effectiveLocale.identifier == "zh-Hans")

    try reopenedZH.setLanguage(.english)
    let reopenedEN = try ReaderStore(databasePath: path, preferredLanguages: { ["zh-Hans-CN"] })
    #expect(reopenedEN.language == .english)
    #expect(reopenedEN.effectiveLocale.identifier == "en")
    #expect(reopenedEN.title(for: .all) == "All")
    #expect(reopenedEN.title(for: .starred) == "Starred")

    // Choosing `.system` again removes the persisted override.
    try reopenedEN.setLanguage(.system)
    let db = try Database(path: path)
    #expect(try !db.hasSetting("ui.language"))
    let reopenedSystem = try ReaderStore(databasePath: path, preferredLanguages: { ["zh-Hant-TW"] })
    #expect(reopenedSystem.language == .system)
    #expect(reopenedSystem.effectiveLocale.identifier == "zh-Hans")
  }

  @Test func readerErrorsInBothLanguages() {
    let zh = Locale(identifier: "zh-Hans")
    let en = Locale(identifier: "en")
    let cases: [(ReaderError, String, String)] = [
      (.invalidURL, "地址无效", "Invalid URL"),
      (
        .unsupportedSubscriptionURL,
        "只支持 NewRSS 的在线订阅地址（需以 /subscriptions.opml 结尾）",
        "Only NewRSS hosted subscription URLs (ending in /subscriptions.opml) are supported"
      ),
      (.http(502), "服务器返回 502", "Server returned 502"),
      (.server("custom server error"), "custom server error", "custom server error"),
      (.notAFeed, "内容不是 RSS 或 Atom", "Not an RSS or Atom feed"),
      (.noFeedFound, "这个地址上没有找到订阅源", "No feed found at this address"),
      (.alreadySubscribed, "已经订阅过了", "Already subscribed"),
      (.noServer, "先在设置里填写 NewRSS 服务器地址", "Set the NewRSS server address in Settings first"),
      (.stillSaving, "还在收藏中，稍后再试", "Still saving. Try again shortly"),
      (.badReply, "服务器的回复无效", "Invalid response from server"),
      (.noModel, "还没有填写模型名", "Enter a model name"),
    ]
    for (error, expectedZH, expectedEN) in cases {
      #expect(error.localizedDescription(in: zh) == expectedZH)
      #expect(error.localizedDescription(in: en) == expectedEN)
    }
  }

  @Test @MainActor func storeComposedErrorsInBothLanguages() async throws {
    let address = "http://l10n-errors.test:8787"
    StubProtocol.set("\(address)/feed.xml", .init(body: Fixtures.rss))
    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["en-US"] })
    store.pollInterval = .milliseconds(5)
    try await store.addFeed("\(address)/feed.xml")

    // English: no server
    await store.star(store.entries[0])
    #expect(store.errorMessage == "Set the NewRSS server address in Settings first")

    // English: sync failure
    StubProtocol.set("\(address)/api/feeds", .init(status: 502))
    try await store.setServer(address)
    #expect(store.syncError == "Couldn't load Read Later: Server returned 502")

    // English: save failure without server reason
    let emptyReasonReply = try JSONSerialization.data(withJSONObject: ["jobId": "job-en", "status": "failed", "error": ""])
    StubProtocol.set("\(address)/api/read-later/jobs", .init(status: 202, data: emptyReasonReply))
    StubProtocol.set("\(address)/api/read-later/jobs/job-en", .init(data: emptyReasonReply))
    await store.star(store.entries[0])
    #expect(store.errorMessage == "Couldn't save: No reason given by server")

    // English: save failure with raw server reason preserved
    let rawReasonReply = try JSONSerialization.data(
      withJSONObject: ["jobId": "job-raw", "status": "failed", "error": "readability failed"])
    StubProtocol.set("\(address)/api/read-later/jobs", .init(status: 202, data: rawReasonReply))
    StubProtocol.set("\(address)/api/read-later/jobs/job-raw", .init(data: rawReasonReply))
    await store.star(store.entries[0])
    #expect(store.errorMessage == "Couldn't save: readability failed")

    // Switch to Chinese and verify composed errors switch too
    try store.setLanguage(.simplifiedChinese)
    await store.syncSaved()
    #expect(store.syncError == "读不到 Read Later：服务器返回 502")

    StubProtocol.set("\(address)/api/read-later/jobs", .init(status: 202, data: emptyReasonReply))
    StubProtocol.set("\(address)/api/read-later/jobs/job-en", .init(data: emptyReasonReply))
    await store.star(store.entries[0])
    #expect(store.errorMessage == "收藏失败：服务器没有说明原因")
  }

  @Test @MainActor func readLaterPlaceholderStorageIsLanguageIndependentAndDisplayLocalizes() async throws {
    let address = "http://l10n-placeholder.test:8787"
    let feedURL = "\(address)/feeds/read%20later.xml"
    StubProtocol.set(
      "\(address)/api/feeds",
      .init(body: #"{"ok": true, "feeds": [{"name": "read later", "isManaged": true}]}"#))
    StubProtocol.set(
      feedURL,
      .init(
        headers: ["ETag": "\"e1\""],
        body: "<rss version=\"2.0\"><channel><title>Read Later</title></channel></rss>"))
    let listing: [String: Any] = [
      "ok": true,
      "items": [[
        "id": 42, "title": "Old Saved", "sourceUrl": "https://example.com/old",
        "articleUrl": "\(address)/articles/42", "sourcePublishedAt": "2026-11-01T00:00:00Z",
        "refreshedAt": "2026-11-01T00:00:00Z", "translated": false,
      ]],
      "total": 1, "limit": 100, "offset": 0,
    ]
    StubProtocol.set(
      "\(address)/api/read-later/items?limit=100&offset=0",
      .init(data: try JSONSerialization.data(withJSONObject: listing)))

    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    // Sync while interface language is English.
    let store = try ReaderStore(
      databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { ["en-US"] })
    try await store.setServer(address)
    store.show(.starred)
    let entry = try #require(store.entries.first)
    let expectedStored = "<p><a href=\"\(address)/articles/42\">在 NewRSS 上阅读全文</a></p>"
    #expect(store.contentHTML(for: entry) == expectedStored)

    // Switch to Chinese and re-sync: stored HTML stays identical and no duplicate row appears.
    try store.setLanguage(.simplifiedChinese)
    await store.syncSaved()
    #expect(store.entries.count == 1)
    #expect(store.contentHTML(for: entry) == expectedStored)

    // Display rendering localizes the placeholder without touching stored data.
    let enPage = ArticleHTML.page(
      entry: entry, contentHTML: store.contentHTML(for: entry), dateText: "Nov 1", locale: Locale(identifier: "en"))
    #expect(enPage.contains("<p><a href=\"\(address)/articles/42\">Read full article on NewRSS</a></p>"))
    #expect(!enPage.contains("在 NewRSS 上阅读全文"))

    let zhPage = ArticleHTML.page(
      entry: entry, contentHTML: store.contentHTML(for: entry), dateText: "11月1日", locale: Locale(identifier: "zh-Hans"))
    #expect(zhPage.contains(expectedStored))

    // Non-saved entries with matching markup are left untouched.
    let regularEntry = Entry(
      id: 42, feedID: 1, feedTitle: "Feed", title: "Regular", url: "https://example.com/old", author: nil,
      summary: "", imageURL: nil, videoID: nil, publishedAt: Date(), isRead: false)
    let regularPage = ArticleHTML.page(
      entry: regularEntry, contentHTML: expectedStored, dateText: "Nov 1", locale: Locale(identifier: "en"))
    #expect(regularPage.contains(expectedStored))
  }
}
