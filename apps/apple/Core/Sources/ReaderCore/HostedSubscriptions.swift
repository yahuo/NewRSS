import Foundation

/// Validation and API helpers for NewRSS hosted subscription lists.
enum HostedSubscriptions {
  static let suffix = "/subscriptions.opml"

  /// Normalizes a user-entered hosted subscription URL.
  /// Empty/whitespace-only input returns `""`.
  static func normalize(_ input: String) throws -> String {
    var address = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !address.isEmpty else { return "" }
    if !address.contains("://") { address = "http://" + address }
    guard FeedFetcher.isWeb(address), !address.contains(" ") else { throw ReaderError.invalidURL }
    guard let components = URLComponents(string: address),
      components.query == nil, components.fragment == nil,
      address.hasSuffix(suffix)
    else {
      throw ReaderError.unsupportedSubscriptionURL
    }
    let base = String(address.dropLast(suffix.count))
    guard FeedFetcher.isWeb(base) else { throw ReaderError.unsupportedSubscriptionURL }
    return address
  }

  /// Strips the trailing `/subscriptions.opml` to get the server API base URL.
  static func apiBase(for normalizedURL: String) -> String {
    guard normalizedURL.hasSuffix(suffix) else { return normalizedURL }
    return String(normalizedURL.dropLast(suffix.count))
  }
}

struct HostedSubscriptionList: Sendable {
  let subscriptions: [HostedSubscription]
  /// `nil` when talking to an older server that does not return `folders`.
  let folders: [String]?
}

extension FeedFetcher {
  /// Reads the hosted subscriptions JSON from `GET <base>/api/subscriptions`.
  func hostedSubscriptions(base: String) async throws -> HostedSubscriptionList {
    let reply = try await hostedRequest("GET", "\(base)/api/subscriptions")
    return HostedSubscriptionList(subscriptions: reply.subscriptions, folders: reply.folders)
  }

  /// Adds missing subscriptions via `POST <base>/api/subscriptions`.
  func addHostedSubscriptions(_ items: [HostedSubscription], base: String) async throws -> (
    added: Int, list: HostedSubscriptionList
  ) {
    let reply = try await hostedRequest(
      "POST", "\(base)/api/subscriptions", body: HostedSubscriptionsPayload(subscriptions: items),
      requireAdded: true)
    return (reply.added ?? 0, HostedSubscriptionList(subscriptions: reply.subscriptions, folders: reply.folders))
  }

  /// Updates title and folder of existing subscriptions via `PUT <base>/api/subscriptions`.
  func updateHostedSubscriptions(_ items: [HostedSubscription], base: String) async throws -> HostedSubscriptionList {
    let reply = try await hostedRequest(
      "PUT", "\(base)/api/subscriptions", body: HostedSubscriptionsPayload(subscriptions: items))
    return HostedSubscriptionList(subscriptions: reply.subscriptions, folders: reply.folders)
  }

  /// Updates folder order via `PUT <base>/api/subscriptions/folders`.
  func updateHostedFolderOrder(_ folders: [String], base: String) async throws -> HostedSubscriptionList {
    let reply = try await hostedRequest(
      "PUT", "\(base)/api/subscriptions/folders", body: HostedFoldersPayload(folders: folders),
      requireFolders: true)
    return HostedSubscriptionList(subscriptions: reply.subscriptions, folders: reply.folders)
  }

  /// Deletes one subscription via `DELETE <base>/api/subscriptions?url=<percent-encoded>`.
  func deleteHostedSubscription(url: String, base: String) async throws -> HostedSubscriptionList {
    guard let encoded = url.addingPercentEncoding(withAllowedCharacters: Self.hostedQueryUnreserved) else {
      throw ReaderError.invalidURL
    }
    let reply = try await hostedRequest("DELETE", "\(base)/api/subscriptions?url=\(encoded)")
    return HostedSubscriptionList(subscriptions: reply.subscriptions, folders: reply.folders)
  }

  /// RFC 3986 unreserved characters only, ensuring `&`, `+`, `?`, `#`, etc. are all percent-encoded.
  private static let hostedQueryUnreserved = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

  private func hostedRequest(
    _ method: String, _ address: String, body: (any Encodable)? = nil,
    requireAdded: Bool = false, requireFolders: Bool = false
  ) async throws -> HostedSubscriptionsReply {
    guard let url = URL(string: address) else { throw ReaderError.invalidURL }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
    }

    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw ReaderError.badReply }
    guard http.statusCode == 200 else {
      if let message = Self.serverErrorMessage(from: data) {
        throw ReaderError.server(message)
      }
      throw ReaderError.http(http.statusCode)
    }
    return try Self.decodeHostedReply(from: data, requireAdded: requireAdded, requireFolders: requireFolders)
  }

  private static func serverErrorMessage(from data: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let message = object["error"] as? String
    else { return nil }
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func decodeHostedReply(
    from data: Data, requireAdded: Bool, requireFolders: Bool
  ) throws -> HostedSubscriptionsReply {
    guard let raw = try? JSONSerialization.jsonObject(with: data),
      let object = raw as? [String: Any]
    else { throw ReaderError.badReply }

    guard let okNumber = object["ok"] as? NSNumber, CFGetTypeID(okNumber) == CFBooleanGetTypeID() else {
      throw ReaderError.badReply
    }
    guard okNumber.boolValue else {
      if let message = object["error"] as? String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { throw ReaderError.server(trimmed) }
      }
      throw ReaderError.badReply
    }

    guard let rawSubscriptions = object["subscriptions"] as? [Any] else {
      throw ReaderError.badReply
    }

    var subscriptions: [HostedSubscription] = []
    subscriptions.reserveCapacity(rawSubscriptions.count)
    for element in rawSubscriptions {
      guard let item = element as? [String: Any],
        let url = item["url"] as? String, !url.isEmpty,
        let title = item["title"] as? String,
        let folder = item["folder"] as? String
      else {
        throw ReaderError.badReply
      }
      subscriptions.append(HostedSubscription(url: url, title: title, folder: folder))
    }

    var folders: [String]?
    if let rawFoldersValue = object["folders"] {
      guard let rawFolders = rawFoldersValue as? [Any] else {
        throw ReaderError.badReply
      }
      var parsed: [String] = []
      parsed.reserveCapacity(rawFolders.count)
      for element in rawFolders {
        guard let folder = element as? String,
          !folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
          throw ReaderError.badReply
        }
        parsed.append(folder)
      }
      folders = parsed
    } else if requireFolders {
      throw ReaderError.badReply
    }

    var added: Int?
    if requireAdded {
      guard let addedNumber = object["added"] as? NSNumber,
        CFGetTypeID(addedNumber) != CFBooleanGetTypeID(),
        addedNumber.doubleValue.rounded() == addedNumber.doubleValue,
        addedNumber.intValue >= 0
      else {
        throw ReaderError.badReply
      }
      added = addedNumber.intValue
    }

    return HostedSubscriptionsReply(subscriptions: subscriptions, folders: folders, added: added)
  }
}

private struct AnyEncodable: Encodable {
  private let encodeBody: (Encoder) throws -> Void
  init(_ value: any Encodable) {
    encodeBody = value.encode(to:)
  }
  func encode(to encoder: Encoder) throws {
    try encodeBody(encoder)
  }
}

private struct HostedSubscriptionsPayload: Encodable {
  let subscriptions: [HostedSubscription]
}

private struct HostedFoldersPayload: Encodable {
  let folders: [String]
}

private struct HostedSubscriptionsReply {
  let subscriptions: [HostedSubscription]
  let folders: [String]?
  let added: Int?
}
