import Foundation
import Testing

@testable import ReaderCore

@MainActor
struct TranslationTests {
  private let lines = [SubtitleLine(id: "s1", text: "Hello."), SubtitleLine(id: "s2", text: "Bye.")]

  private func answer(_ content: String) -> StubProtocol.Response {
    let reply: [String: Any] = ["choices": [["message": ["role": "assistant", "content": content]]]]
    return .init(data: try! JSONSerialization.data(withJSONObject: reply))
  }

  private func store() throws -> ReaderStore {
    try ReaderStore(databasePath: ":memory:", fetcher: StubProtocol.fetcher())
  }

  @Test func translatesLines() async throws {
    let url = "http://ai-lines.test/v1/chat/completions"
    StubProtocol.set(
      url, answer("{\"id\":\"s0\",\"text\":\"你好。\"}\n{\"id\":\"s1\",\"text\":\"你好。\"}\n{\"id\":\"s2\",\"text\":\"再见。\"}"))
    let store = try store()
    try await store.setAI(AIModel(baseURL: " http://ai-lines.test/v1/ ", apiKey: " key\n", name: "small"))
    #expect(store.ai == AIModel(baseURL: "http://ai-lines.test/v1", apiKey: "key", name: "small"))
    #expect(try await store.translate(lines) == ["s1": "你好。", "s2": "再见。"])

    let request = try #require(StubProtocol.requests(to: url).last)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key")
    let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    #expect(body["model"] as? String == "small")
    let messages = try #require(body["messages"] as? [[String: String]])
    #expect(messages.map { $0["role"] } == ["system", "user"])
    let sent = try JSONDecoder().decode([SubtitleLine].self, from: Data((messages[1]["content"] ?? "").utf8))
    #expect(sent == lines)
  }

  @Test func readsObjectsOnOneLineAndKeepsWhatIsThere() async throws {
    let fetcher = StubProtocol.fetcher()
    let model = AIModel(baseURL: "http://ai-shapes.test", name: "small")
    let url = "http://ai-shapes.test/chat/completions"
    StubProtocol.set(url, answer("[{\"id\":\"s1\",\"text\":\"你好。\"},{\"id\":\"s2\",\"text\":\"再见。\"}]"))
    #expect(try await fetcher.translate(lines, with: model) == ["s1": "你好。", "s2": "再见。"])
    #expect(StubProtocol.requests(to: url).last?.value(forHTTPHeaderField: "Authorization") == nil)
    StubProtocol.set(url, answer("```json\n{\"id\":\"s2\",\"text\":\"再见。\"},\n```"))
    #expect(try await fetcher.translate(lines, with: model) == ["s2": "再见。"])
    StubProtocol.set(url, answer("好的"))
    await #expect(throws: ReaderError.badReply) { try await fetcher.translate(lines, with: model) }
  }

  @Test func listsTheModels() async throws {
    let url = "http://ai-models.test/v1/models"
    let store = try store()
    let model = AIModel(baseURL: " http://ai-models.test/v1/", apiKey: "key ")
    StubProtocol.set(url, .init(body: "{\"object\":\"list\",\"data\":[{\"id\":\"small\"},{\"id\":\"large\"},{\"id\":\"small\"}]}"))
    #expect(try await store.models(of: model) == ["large", "small"])
    #expect(StubProtocol.requests(to: url).last?.value(forHTTPHeaderField: "Authorization") == "Bearer key")
    #expect(store.ai == AIModel())
    StubProtocol.set(url, .init(body: "<html>"))
    await #expect(throws: ReaderError.badReply) { try await store.models(of: model) }
    StubProtocol.set(url, .init(status: 404))
    await #expect(throws: ReaderError.http(404)) { try await store.models(of: model) }
  }

  @Test func keepsTheSubtitleStyle() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let store = try ReaderStore(databasePath: path)
    #expect(!store.bilingual)
    try store.setBilingual(true)
    #expect(try ReaderStore(databasePath: path).bilingual)
  }

  @Test(arguments: [
    (["zh-Hans-CN"], SubtitleLanguage.simplifiedChinese),
    (["zh-Hant-TW"], SubtitleLanguage.traditionalChinese),
    (["zh-Hant-CN"], SubtitleLanguage.traditionalChinese),
    (["zh-Hans-TW"], SubtitleLanguage.simplifiedChinese),
    (["zh-TW"], SubtitleLanguage.traditionalChinese),
    (["zh-HK"], SubtitleLanguage.traditionalChinese),
    (["zh-MO"], SubtitleLanguage.traditionalChinese),
    (["zh-CN"], SubtitleLanguage.simplifiedChinese),
    (["zh"], SubtitleLanguage.simplifiedChinese),
    (["en-US"], SubtitleLanguage.english),
    (["ja-JP"], SubtitleLanguage.japanese),
    (["ko-KR"], SubtitleLanguage.korean),
    (["fr-FR"], SubtitleLanguage.french),
    (["de-DE"], SubtitleLanguage.german),
    (["es-419"], SubtitleLanguage.spanish),
    (["pt-BR"], SubtitleLanguage.portuguese),
    (["ru-RU"], SubtitleLanguage.russian),
    (["it-IT"], SubtitleLanguage.english),
    (["it-IT", "zh-Hans-CN"], SubtitleLanguage.english),
    ([""], SubtitleLanguage.english),
    ([], SubtitleLanguage.english),
  ])
  func resolvesSystemSubtitleLanguage(preferred: [String], expected: SubtitleLanguage) {
    #expect(SubtitleLanguage.allCases.count == 10)
    #expect(SubtitleLanguage.systemDefault(preferredLanguages: preferred) == expected)
  }

  @Test func defaultSubtitleLanguageDoesNotPersistAndFollowsSystemChanges() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let url = "http://ai-default-lang.test/v1/chat/completions"
    StubProtocol.set(url, answer("{\"id\":\"s1\",\"text\":\"こんにちは。\"}"))

    var system = ["en-US"]
    let store = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher(), preferredLanguages: { system })
    #expect(store.subtitleLanguage == nil)
    #expect(store.effectiveSubtitleLanguage == .english)

    let db = try Database(path: path)
    #expect(try !db.hasSetting("subtitles.language"))

    system = ["ja-JP"]
    #expect(store.effectiveSubtitleLanguage == .japanese)

    try await store.setAI(AIModel(baseURL: "http://ai-default-lang.test/v1", apiKey: "key", name: "small"))
    let request = try #require(StubProtocol.requests(to: url).last)
    let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    let messages = try #require(body["messages"] as? [[String: String]])
    #expect(messages.first?["content"]?.contains("准确翻译成自然的 日本語。") == true)
    #expect(try !db.hasSetting("subtitles.language"))

    let reopened = try ReaderStore(databasePath: path, preferredLanguages: { ["zh-Hant-TW"] })
    #expect(reopened.subtitleLanguage == nil)
    #expect(reopened.effectiveSubtitleLanguage == .traditionalChinese)
    #expect(try !db.hasSetting("subtitles.language"))
  }

  @Test func chosenSubtitleLanguagePersists() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    try store.setSubtitleLanguage(.japanese)
    #expect(store.subtitleLanguage == .japanese)
    #expect(store.effectiveSubtitleLanguage == .japanese)

    let reopened = try ReaderStore(databasePath: path, preferredLanguages: { ["pt-BR"] })
    #expect(reopened.subtitleLanguage == .japanese)
    #expect(reopened.effectiveSubtitleLanguage == .japanese)

    // An empty stored value (e.g. from an older build) falls back to the system language.
    let db = try Database(path: path)
    try db.setSetting("subtitles.language", "")
    let reopenedEmpty = try ReaderStore(databasePath: path, preferredLanguages: { ["pt-BR"] })
    #expect(reopenedEmpty.subtitleLanguage == nil)
    #expect(reopenedEmpty.effectiveSubtitleLanguage == .portuguese)
  }

  @Test func interfaceLanguageDoesNotAffectSubtitleLanguage() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    let store = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    try store.setLanguage(.simplifiedChinese)
    #expect(store.effectiveLocale.identifier == "zh-Hans")
    #expect(store.subtitleLanguage == nil)
    #expect(store.effectiveSubtitleLanguage == .english)

    let jaStore = try ReaderStore(databasePath: ":memory:", preferredLanguages: { ["ja-JP"] })
    try jaStore.setLanguage(.simplifiedChinese)
    #expect(jaStore.effectiveLocale.identifier == "zh-Hans")
    #expect(jaStore.subtitleLanguage == nil)
    #expect(jaStore.effectiveSubtitleLanguage == .japanese)
  }

  @Test func promptIncludesChosenLanguageAndOmitsHardcodedChinese() async throws {
    let url = "http://ai-lang.test/v1/chat/completions"
    StubProtocol.set(url, answer("{\"id\":\"s1\",\"text\":\"こんにちは。\"}\n{\"id\":\"s2\",\"text\":\"さようなら。\"}"))
    let store = try ReaderStore(
      databasePath: ":memory:", fetcher: StubProtocol.fetcher(), preferredLanguages: { ["en-US"] })
    try store.setSubtitleLanguage(.japanese)
    try await store.setAI(AIModel(baseURL: "http://ai-lang.test/v1", apiKey: "key", name: "small"))

    // Test translation from setAI uses the chosen subtitle language.
    let testRequest = try #require(StubProtocol.requests(to: url).last)
    let testBody = try #require(try JSONSerialization.jsonObject(with: testRequest.httpBody ?? Data()) as? [String: Any])
    let testMessages = try #require(testBody["messages"] as? [[String: String]])
    let testPrompt = try #require(testMessages.first?["content"])
    #expect(testPrompt.contains("准确翻译成自然的 日本語。"))
    #expect(!testPrompt.contains("简体中文"))
    #expect(!testPrompt.contains("中文译文"))
    #expect(testPrompt.contains("{\"id\":\"原始id\",\"text\":\"译文\"}"))

    // Explicit target language override (e.g. a video loaded before settings changed).
    _ = try await store.translate(lines, to: .french)
    let frRequest = try #require(StubProtocol.requests(to: url).last)
    let frBody = try #require(try JSONSerialization.jsonObject(with: frRequest.httpBody ?? Data()) as? [String: Any])
    let frMessages = try #require(frBody["messages"] as? [[String: String]])
    let frPrompt = try #require(frMessages.first?["content"])
    #expect(frPrompt.contains("准确翻译成自然的 Français。"))
    #expect(!frPrompt.contains("简体中文"))
  }

  @Test func preservesExistingBilingualSettingAcrossLanguageChanges() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    // Simulate a database written by an older version with subtitles.bilingual = "1".
    let db = try Database(path: path)
    try db.setSetting("subtitles.bilingual", "1")

    let store = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    #expect(store.bilingual)
    #expect(store.subtitleLanguage == nil)

    try store.setSubtitleLanguage(.traditionalChinese)
    let reopened = try ReaderStore(databasePath: path, preferredLanguages: { ["en-US"] })
    #expect(reopened.bilingual)
    #expect(reopened.subtitleLanguage == .traditionalChinese)
    #expect(try db.setting("subtitles.bilingual") == "1")
  }

  @Test func keepsTheSettingAndReportsWhatIsWrong() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: path) }
    StubProtocol.set("http://ai-refused.test/chat/completions", .init(status: 401))
    let model = AIModel(baseURL: "http://ai-refused.test", apiKey: "key", name: "small")
    let store = try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher())
    await #expect(throws: ReaderError.invalidURL) { try await store.setAI(AIModel(baseURL: "ai.test", name: "small")) }
    await #expect(throws: ReaderError.noModel) { try await store.setAI(AIModel(baseURL: "http://ai-refused.test")) }
    #expect(store.ai == AIModel())
    await #expect(throws: ReaderError.http(401)) { try await store.setAI(model) }
    #expect(try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher()).ai == model)
    try await store.setAI(AIModel())
    #expect(try ReaderStore(databasePath: path, fetcher: StubProtocol.fetcher()).ai == AIModel())
  }
}
