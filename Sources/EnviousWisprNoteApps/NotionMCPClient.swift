import EnviousWisprCore
import Foundation
import os

/// Sends one request and gives the whole reply, or throws when no reply came. The live one must
/// not follow a redirect and must not keep cookies: the request carries the user's sign-in.
public typealias NotionHTTP = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// Why a request to Notion gave no result. Closed, so nothing that Notion wrote leaves with it.
enum NotionFailure: Error, Sendable, Equatable {
  /// Nothing was changed.
  case refused(NoteSendFailure)
  /// The page is in the trash or gone. Nothing was changed.
  case missing
  /// The request may have worked. The reason says what was in the way.
  case noAnswer(NoteSendFailure)

  var reason: NoteSendFailure {
    switch self {
    case .refused(let reason), .noAnswer(let reason): reason
    case .missing: .noteMissing
    }
  }
}

/// One limit for a whole operation, so that several requests cannot add up.
struct NotionTimeLimit: Sendable {
  static let seconds = 30.0

  private let end = ContinuousClock.now.advanced(by: .seconds(Self.seconds))
  private let signal: (@Sendable () async throws -> Void)?
  private let over = OSAllocatedUnfairLock(initialState: false)

  /// The time ran out during a `run`, so a failure after that is ours and not Notion's.
  var isOver: Bool { over.withLock { $0 } }

  /// `signal`: a test ends the time when this returns.
  init(signal: (@Sendable () async throws -> Void)? = nil) { self.signal = signal }

  /// Nil when the time was over, or the caller was canceled, before `work` was done.
  func run<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) async -> Value? {
    switch await withCancellableDeadlineImpl(
      seconds: Self.seconds, deadline: end, waitForDeadline: signal, operation: work)
    {
    case .completed(let value): return value
    case .timedOut:
      over.withLock { $0 = true }
      return nil
    case .cancelled: return nil
    }
  }
}

/// Talks to Notion's hosted MCP server (#5652): JSON-RPC over HTTP, one reply per request.
actor NotionMCPClient {
  enum Tool: String {
    case fetch = "notion-fetch"
    case createPages = "notion-create-pages"
    case updatePage = "notion-update-page"
    case deletePages = "notion-delete-pages"
    case listPages = "notion-list-pages"
    case search = "notion-search"
  }

  /// Notion told us to wait until then. Nothing is sent before it.
  private(set) var retryAfter: Date?

  private let http: NotionHTTP
  private let session: NotionSession
  private let appVersion: String
  private let now: @Sendable () -> Date
  private var connection: Connection?
  private var lastID = 0

  init(
    http: @escaping NotionHTTP, session: NotionSession, appVersion: String,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.http = http
    self.session = session
    self.appVersion = appVersion
    self.now = now
  }

  private struct Connection: Sendable {
    let sessionID: String?
    /// The sign-in that it was made with.
    let grant: UUID
    let tools: Set<String>
  }

  private enum Stop: Error {
    case failed(NotionFailure)
    case tokenRejected
    case sessionEnded
  }

  private static let endpoint = URL(string: "https://mcp.notion.com/mcp")!
  private static let protocolVersion = "2025-06-18"
  private static let longestWait = 3_600
  private static let mostToolPages = 20

  /// Calls one tool. A rejected token and an ended session are renewed once: in both cases
  /// Notion did not run the tool.
  func call<Value: Decodable & Sendable>(
    _ tool: Tool, _ arguments: NotionJSON, within limit: NotionTimeLimit
  ) async throws(NotionFailure) -> Value {
    if let retryAfter, retryAfter > now() { throw .refused(.serverUnavailable) }
    var token = try await self.token(within: limit)
    var hasNewToken = false
    var hasNewSession = false
    while true {
      do throws(Stop) {
        let connection = try await connect(with: token, within: limit)
        guard connection.tools.contains(tool.rawValue) else {
          // The next try reads the list again: the tool may be back.
          self.connection = nil
          throw .failed(.refused(.appChanged))
        }
        let reply: ToolReply<Value> = try await ask(
          "tools/call", ["name": .text(tool.rawValue), "arguments": arguments], token: token,
          sessionID: connection.sessionID, within: limit
        ).result
        if let seconds = reply.retryAfterSeconds { keepRetryAfter(seconds: seconds) }
        if let failure = reply.failure { throw .failed(failure) }
        guard let value = reply.value else { throw .failed(.noAnswer(.appChanged)) }
        return value
      } catch {
        switch error {
        case .failed(let failure): throw failure
        case .tokenRejected:
          if hasNewToken { throw .refused(.signInNeeded) }
          hasNewToken = true
          token = try await self.token(within: limit, replacing: token)
        case .sessionEnded:
          connection = nil
          if hasNewSession { throw .refused(.serverUnavailable) }
          hasNewSession = true
        }
      }
    }
  }

  /// The workspace of the sign-in. Nil without one, and when Notion did not say it.
  func workspaceID() async -> String? {
    if case .signedIn(let workspace, _) = await session.status() { workspace.id } else { nil }
  }

  private func token(
    within limit: NotionTimeLimit, replacing rejected: NotionToken? = nil
  ) async throws(NotionFailure) -> NotionToken {
    let session = session
    switch await limit.run({ await session.token(replacing: rejected) }) {
    case .success(let token): return token
    case .failure(let reason): throw .refused(reason)
    case nil: throw .refused(.serverUnavailable)
    }
  }

  // MARK: - Connection

  /// Two callers at once may both connect. Both connections work, and the last one is kept.
  private func connect(
    with token: NotionToken, within limit: NotionTimeLimit
  ) async throws(Stop) -> Connection {
    if let connection, connection.grant == token.grant { return connection }
    do throws(Stop) {
      let hello: Reply<Anything> = try await ask(
        "initialize",
        [
          "protocolVersion": .text(Self.protocolVersion), "capabilities": [:],
          "clientInfo": ["name": "EnviousWispr", "version": .text(appVersion)],
        ], token: token, sessionID: nil, within: limit)
      _ = try await send(
        ["jsonrpc": "2.0", "method": "notifications/initialized"], token: token,
        sessionID: hello.sessionID, within: limit)

      var tools: Set<String> = []
      var cursor: String?
      for _ in 0..<Self.mostToolPages {
        let page: ToolList = try await ask(
          "tools/list", cursor.map { ["cursor": .text($0)] } ?? [:], token: token,
          sessionID: hello.sessionID, within: limit
        ).result
        tools.formUnion(page.tools.map(\.name))
        cursor = page.nextCursor
        if cursor == nil { break }
      }
      let made = Connection(sessionID: hello.sessionID, grant: token.grant, tools: tools)
      connection = made
      return made
    } catch {
      // No tool was called yet, so nothing can have changed.
      if case .failed(.noAnswer(let reason)) = error { throw .failed(.refused(reason)) }
      throw error
    }
  }

  // MARK: - Requests

  private struct Reply<Value: Sendable>: Sendable {
    let result: Value
    let sessionID: String?
  }

  private func ask<Value: Decodable & Sendable>(
    _ method: String, _ params: NotionJSON, token: NotionToken, sessionID: String?,
    within limit: NotionTimeLimit
  ) async throws(Stop) -> Reply<Value> {
    lastID += 1
    let id = lastID
    let (data, response) = try await send(
      ["jsonrpc": "2.0", "id": .number(id), "method": .text(method), "params": params],
      token: token, sessionID: sessionID, within: limit)
    let ours = Self.messages(in: data, response).first {
      (try? JSONDecoder().decode(MessageID.self, from: $0))?.id == id
    }
    guard let ours else { throw .failed(.noAnswer(.serverUnavailable)) }
    guard let message = try? JSONDecoder().decode(Message<Value>.self, from: ours) else {
      throw .failed(.noAnswer(.appChanged))
    }
    if let error = message.error { throw .failed(NotionFailure(rpcCode: error.code)) }
    guard let result = message.result else { throw .failed(.noAnswer(.appChanged)) }
    return Reply(
      result: result, sessionID: response.value(forHTTPHeaderField: "Mcp-Session-Id"))
  }

  private func send(
    _ message: NotionJSON, token: NotionToken, sessionID: String?, within limit: NotionTimeLimit
  ) async throws(Stop) -> (Data, HTTPURLResponse) {
    guard let body = try? JSONEncoder().encode(message) else {
      throw .failed(.refused(.appChanged))
    }
    var building = URLRequest(
      url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: NotionTimeLimit.seconds)
    building.httpMethod = "POST"
    building.httpShouldHandleCookies = false
    building.setValue("application/json", forHTTPHeaderField: "Content-Type")
    building.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    building.setValue("Bearer \(token.secret.value)", forHTTPHeaderField: "Authorization")
    building.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
    if let sessionID { building.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
    building.httpBody = body

    let request = building
    let http = http
    let answer = await limit.run { () async -> Result<(Data, URLResponse), NotionFailure> in
      do {
        return .success(try await http(request))
      } catch {
        return .failure(NotionFailure(noReply: error))
      }
    }
    switch answer {
    case .success((let data, let response)):
      guard let response = response as? HTTPURLResponse else {
        throw .failed(.noAnswer(.serverUnavailable))
      }
      try check(response, sessionID: sessionID)
      return (data, response)
    case .failure(let failure): throw .failed(failure)
    case nil: throw .failed(.noAnswer(.serverUnavailable))
    }
  }

  private func check(_ response: HTTPURLResponse, sessionID: String?) throws(Stop) {
    switch response.statusCode {
    case 200..<300: return
    case 401: throw .tokenRejected
    case 403: throw .failed(.refused(.blockedByAdmin))
    case 404 where sessionID != nil: throw .sessionEnded
    case 413: throw .failed(.refused(.tooLarge))
    case 408, 429:
      keepRetryAfter(of: response)
      throw .failed(.refused(.serverUnavailable))
    case 500...:
      keepRetryAfter(of: response)
      throw .failed(.noAnswer(.serverUnavailable))
    default: throw .failed(.refused(.appChanged))
    }
  }

  private func keepRetryAfter(of response: HTTPURLResponse) {
    guard let value = response.value(forHTTPHeaderField: "Retry-After"),
      let seconds = Int(value.trimmingCharacters(in: .whitespaces))
    else { return }
    keepRetryAfter(seconds: Double(seconds))
  }

  private func keepRetryAfter(seconds: Double) {
    guard seconds > 0 else { return }
    retryAfter = now().addingTimeInterval(min(seconds, Double(Self.longestWait)))
  }

  /// The JSON messages of a reply: the whole body, or the `data:` lines of each event.
  private static func messages(in data: Data, _ response: HTTPURLResponse) -> [Data] {
    let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
    guard type.hasPrefix("text/event-stream") else { return [data] }
    return String(decoding: data, as: UTF8.self)
      .replacingOccurrences(of: "\r\n", with: "\n")
      .components(separatedBy: "\n\n")
      .map { event in
        let lines = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
        return Data(lines.map { $0.dropFirst(5) }.joined(separator: "\n").utf8)
      }
  }
}

// MARK: - Failures

extension NotionFailure {
  /// For a request that got no reply. Only some errors prove that it never reached Notion.
  init(noReply error: any Error) {
    switch (error as? URLError)?.code {
    case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
      .dataNotAllowed, .internationalRoamingOff, .secureConnectionFailed,
      .serverCertificateUntrusted:
      self = .refused(.offline)
    case .networkConnectionLost: self = .noAnswer(.offline)
    default: self = .noAnswer(.serverUnavailable)
    }
  }

  /// JSON-RPC's own errors. The first three mean that Notion did not know what we asked for.
  init(rpcCode: Int) {
    switch rpcCode {
    case -32600, -32601, -32602: self = .refused(.appChanged)
    default: self = .noAnswer(.serverUnavailable)
    }
  }

  /// A tool's own error: JSON with a code, and sometimes a second and more exact code.
  init(toolError text: String) {
    struct Body: Decodable {
      struct Details: Decodable { let tool_error_code: String? }
      let code: String?
      let message: String?
      let additional_data: Details?
    }
    let body = try? JSONDecoder().decode(Body.self, from: Data(text.utf8))
    for code in [body?.additional_data?.tool_error_code, body?.code].compactMap(\.self) {
      switch code {
      case "object_in_trash", "object_not_found":
        self = .missing
        return
      case "unauthorized":
        self = .refused(.signInNeeded)
        return
      case "restricted_resource":
        self = .refused(.placeReadOnly)
        return
      case "rate_limited", "conflict_error":
        self = .refused(.serverUnavailable)
        return
      case "internal_server_error", "service_unavailable", "gateway_timeout":
        self = .noAnswer(.serverUnavailable)
        return
      case "validation_error":
        self = .refused(Self.saysTooLarge(body?.message ?? "") ? .tooLarge : .appChanged)
        return
      default:
        guard Self.saysTooLarge(code) else { continue }
        self = .refused(.tooLarge)
        return
      }
    }
    // A server that checks the arguments itself puts JSON-RPC's code into the text.
    self = text.contains("MCP error -32602") ? .refused(.appChanged) : .noAnswer(.unclear)
  }

  private static func saysTooLarge(_ text: String) -> Bool {
    let words = text.lowercased().replacingOccurrences(of: "_", with: " ")
    return ["too large", "too long", "maximum size", "size limit"].contains(where: words.contains)
  }
}

// MARK: - Messages

/// A value in a request to Notion.
enum NotionJSON: Encodable, Sendable, Equatable {
  case text(String)
  case number(Int)
  case flag(Bool)
  case list([NotionJSON])
  case object([String: NotionJSON])

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .text(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .flag(let value): try container.encode(value)
    case .list(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}

extension NotionJSON: ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
  ExpressibleByDictionaryLiteral
{
  init(stringLiteral value: String) { self = .text(value) }
  init(arrayLiteral elements: NotionJSON...) { self = .list(elements) }
  init(dictionaryLiteral elements: (String, NotionJSON)...) {
    self = .object(Dictionary(elements) { _, last in last })
  }
}

/// A reply whose content does not matter.
struct Anything: Decodable, Sendable {}

private struct MessageID: Decodable { let id: Int? }

private struct Message<Value: Decodable & Sendable>: Decodable, Sendable {
  struct Failure: Decodable, Sendable { let code: Int }
  let result: Value?
  let error: Failure?
}

private struct ToolList: Decodable, Sendable {
  struct Tool: Decodable, Sendable { let name: String }
  let tools: [Tool]
  let nextCursor: String?
}

/// Notion's MCP server says it in this way when we ask too often.
private struct RateLimit: Decodable {
  struct Details: Decodable {
    let code: String
    let retry_after_seconds: Double?
  }
  let error: Details
}

private struct ToolReply<Value: Decodable & Sendable>: Decodable, Sendable {
  let value: Value?
  let failure: NotionFailure?
  /// The wait that a rate limit asks for, when it names one.
  let retryAfterSeconds: Double?

  private enum Key: String, CodingKey { case content, structuredContent, isError }
  private struct Content: Decodable { let text: String? }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    let contents = try container.decodeIfPresent([Content].self, forKey: .content) ?? []
    let text = contents.lazy.compactMap(\.text).first ?? ""
    if try container.decodeIfPresent(Bool.self, forKey: .isError) == true {
      value = nil
      let limit =
        (try? container.decode(RateLimit.self, forKey: .structuredContent))
        ?? (try? JSONDecoder().decode(RateLimit.self, from: Data(text.utf8)))
      if let limit, limit.error.code == "rate_limited" {
        failure = .refused(.serverUnavailable)
        retryAfterSeconds = limit.error.retry_after_seconds
      } else {
        failure = NotionFailure(toolError: text)
        retryAfterSeconds = nil
      }
    } else {
      // The same JSON is there two times. A server may leave the structured one out.
      value =
        (try? container.decode(Value.self, forKey: .structuredContent))
        ?? (try? JSONDecoder().decode(Value.self, from: Data(text.utf8)))
      failure = nil
      retryAfterSeconds = nil
    }
  }
}
