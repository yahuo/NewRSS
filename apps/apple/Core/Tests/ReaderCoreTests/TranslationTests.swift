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
