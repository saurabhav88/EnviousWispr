import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprNoteApps

/// Notion in memory, behind the HTTP closure. Its replies have the shape and the words of the real
/// ones that the live check kept, unless a comment says that nobody has seen that one.
final class FakeNotion: Sendable {
  struct Page: Sendable {
    var title: String
    var text = ""
    var parent: String?
    var isInTrash = false
    var isDatabase = false
    /// Notion leaves a part of this page out of its reply.
    var isCut = false
  }

  /// What the next call of one method or tool meets. Used once.
  enum Fault: Sendable {
    case works
    case status(Int, retryAfter: String? = nil)
    /// The request fails. `didWork`: Notion did the work, and only its reply was lost.
    case lost(URLError.Code, didWork: Bool = false)
    /// The tool's own error, as JSON text.
    case toolError(String)
    /// This in place of the reply's body.
    case body(String)
    /// Notion's rate limit, as its docs describe it. `structured`: also as structured content.
    case rateLimited(seconds: Int?, structured: Bool)
  }

  struct Call: Sendable, Equatable {
    /// The method, or the tool for `tools/call`.
    let name: String
    let token: String?
    let sessionID: String?
  }

  struct State: Sendable {
    var pages: [(id: String, page: Page)] = []
    var calls: [Call] = []
    /// The arguments of each tool call, as JSON with sorted keys.
    var arguments: [String] = []
    var faults: [String: [Fault]] = [:]
    var tools = [
      "notion-search", "notion-fetch", "notion-create-pages", "notion-update-page",
      "notion-delete-pages", "notion-list-pages",
    ]
    /// The reply of a list by its source, and of the search as "search", each as JSON. Nobody has
    /// seen a search reply with entries.
    var pageLists: [String: String] = [:]
    var cutReplies = false
    /// In place of the text of every fetched page.
    var fetchText: String?
    var usesEvents = false
    var leavesOutStructuredContent = false
    var badTokens: Set<String> = []
    var refreshes = 0
    var sessions = 0
    var clock = 0
  }

  static let inTrash = """
    {"code":"validation_error","message":"This page is in the trash. It must be restored before \
    it can be updated.","additional_data":{"tool_error_code":"object_in_trash",\
    "tool_error_class":"conflict","tool_error_retryable":"false"},"request_id":"r"}
    """
  static let notFound = """
    {"code":"object_not_found","message":"Could not find page with ID: 1. Check that you have \
    access and that you're authenticated to the correct workspace.",\
    "additional_data":{"integration_id":"i"},"request_id":"r"}
    """

  private let state = OSAllocatedUnfairLock(uncheckedState: State())
  private let beforeAnswer: @Sendable (String) async -> Void

  /// `beforeAnswer` gets the method or the tool.
  init(beforeAnswer: @escaping @Sendable (String) async -> Void = { _ in }) {
    self.beforeAnswer = beforeAnswer
  }

  func change(_ body: @Sendable (inout State) -> Void) { state.withLockUnchecked { body(&$0) } }
  func fail(_ name: String, _ faults: Fault...) { change { $0.faults[name] = faults } }

  var calls: [Call] { state.withLockUnchecked { $0.calls } }
  /// Only the tools, in order.
  var toolCalls: [String] { calls.map(\.name).filter { $0.hasPrefix("notion-") } }
  var arguments: [String] { state.withLockUnchecked { $0.arguments } }
  var refreshes: Int { state.withLockUnchecked { $0.refreshes } }
  func page(_ id: String) -> Page? {
    state.withLockUnchecked { $0.pages.first { $0.id == id }?.page }
  }
  func children(of id: String) -> [Page] {
    state.withLockUnchecked { $0.pages.filter { $0.page.parent == id }.map(\.page) }
  }

  /// `number` makes an id such as Notion's own.
  static func id(_ number: Int) -> String {
    "4403be21-b388-8138-a096-" + String(format: "%012x", number)
  }

  func add(_ number: Int, _ title: String, _ text: String = "", under parent: String? = nil) {
    change { $0.pages.append((Self.id(number), Page(title: title, text: text, parent: parent))) }
  }
  func edit(_ id: String, _ body: @Sendable (inout Page) -> Void) {
    change { state in
      for index in state.pages.indices where state.pages[index].id == id {
        body(&state.pages[index].page)
      }
    }
  }

  // MARK: - HTTP

  func http(_ request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    if url.path == "/token" { return try refreshed(url) }
    #expect(url.absoluteString == "https://mcp.notion.com/mcp")
    let sent = try #require(request.httpBody)
    let message = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
    let method = try #require(message["method"] as? String)
    let params = message["params"] as? [String: Any] ?? [:]
    let name = params["name"] as? String ?? method
    let token = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst(7)) }
    let arguments = params["arguments"] as? [String: Any] ?? [:]
    let argumentText = String(
      decoding: try JSONSerialization.data(
        withJSONObject: arguments, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)

    let (fault, isRejected) = state.withLockUnchecked { state -> (Fault?, Bool) in
      state.calls.append(
        Call(
          name: name, token: token,
          sessionID: request.value(forHTTPHeaderField: "Mcp-Session-Id")))
      if method == "tools/call" { state.arguments.append(argumentText) }
      if token.map(state.badTokens.contains) ?? true { return (nil, true) }
      guard var faults = state.faults[name], !faults.isEmpty else { return (nil, false) }
      let next = faults.removeFirst()
      state.faults[name] = faults
      return (next, false)
    }
    await beforeAnswer(name)
    if isRejected { return try reply(url, 401, "") }

    var toolError: String?
    switch fault {
    case .status(let status, let retryAfter):
      return try reply(url, status, "", retryAfter.map { ["Retry-After": $0] } ?? [:])
    case .body(let text): return try reply(url, 200, text)
    case .lost(let code, let didWork):
      if didWork { _ = run(name, arguments) }
      throw URLError(code)
    case .toolError(let text): toolError = text
    case .rateLimited(let seconds, let structured):
      var error: [String: Any] = ["code": "rate_limited", "rate_limit_reason": "requests"]
      error["retry_after_seconds"] = seconds
      let content: [String: Any] = ["error": error]
      var result: [String: Any] = [
        "content": [["type": "text", "text": try json(content)]], "isError": true,
      ]
      if structured { result["structuredContent"] = content }
      return try reply(
        url, 200, try json(["jsonrpc": "2.0", "id": message["id"] ?? 0, "result": result]))
    case .works, nil: break
    }

    guard let id = message["id"] as? Int else { return try reply(url, 202, "") }
    var headers: [String: String] = [:]
    let result: [String: Any]
    switch method {
    case "initialize":
      let session = state.withLockUnchecked { state -> Int in
        state.sessions += 1
        return state.sessions
      }
      headers["mcp-session-id"] = "session-\(session)"
      result = ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any]]
    case "tools/list":
      // In two parts, so that a client which reads only the first one fails.
      let tools = state.withLockUnchecked { $0.tools }.map { ["name": $0] }
      result =
        params["cursor"] == nil
        ? ["tools": Array(tools.prefix(2)), "nextCursor": "2"]
        : ["tools": Array(tools.dropFirst(2))]
    default:
      result = toolResult(toolError.map { .failure(ToolError(text: $0)) } ?? run(name, arguments))
    }
    let body = try json(["jsonrpc": "2.0", "id": id, "result": result])
    guard state.withLockUnchecked({ $0.usesEvents }) else {
      return try reply(url, 200, body, headers)
    }
    headers["Content-Type"] = "text/event-stream; charset=utf-8"
    let notice = #"{"jsonrpc":"2.0","method":"notifications/message","params":{}}"#
    return try reply(
      url, 200, "event: message\r\ndata: \(notice)\r\n\r\nevent: message\ndata: \(body)\n\n",
      headers)
  }

  private func refreshed(_ url: URL) throws -> (Data, URLResponse) {
    let count = state.withLockUnchecked { state -> Int in
      state.refreshes += 1
      return state.refreshes + 1
    }
    return try reply(url, 200, NotionRig.tokens(count))
  }

  private func reply(
    _ url: URL, _ status: Int, _ body: String, _ headers: [String: String] = [:]
  ) throws -> (Data, URLResponse) {
    let all = ["Content-Type": "application/json"].merging(headers) { _, last in last }
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil, headerFields: all)
    return (Data(body.utf8), try #require(response))
  }

  private func json(_ value: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
  }

  // MARK: - Tools

  private struct ToolError: Error { let text: String }

  private func toolResult(_ result: Result<[String: Any], ToolError>) -> [String: Any] {
    switch result {
    case .failure(let error):
      return ["content": [["type": "text", "text": error.text]], "isError": true]
    case .success(let value):
      var result: [String: Any] = ["content": [["type": "text", "text": (try? json(value)) ?? ""]]]
      if !state.withLockUnchecked({ $0.leavesOutStructuredContent }) {
        result["structuredContent"] = value
      }
      return result
    }
  }

  private func run(_ tool: String, _ arguments: [String: Any]) -> Result<[String: Any], ToolError> {
    state.withLockUnchecked { state in
      func index(_ id: Any?) -> Int? { state.pages.firstIndex { $0.id == id as? String } }
      switch tool {
      case "notion-fetch":
        guard let index = index(arguments["id"]) else {
          return .failure(.init(text: Self.notFound))
        }
        state.clock += 1
        let text =
          state.fetchText
          ?? Self.shown(state.pages[index], in: state.pages, second: state.clock)
        var reply: [String: Any] = ["metadata": ["type": "page"], "text": text]
        reply["title"] = state.pages[index].page.title
        if state.cutReplies || state.pages[index].page.isCut {
          reply["truncated"] = true
          reply["unknown_block_count"] = 1
          reply["unknown_block_ids"] = [Self.id(999)]
        }
        return .success(reply)

      case "notion-create-pages":
        let parent = (arguments["parent"] as? [String: Any])?["page_id"]
        guard let index = index(parent) else { return .failure(.init(text: Self.notFound)) }
        if state.pages[index].page.isInTrash { return .failure(.init(text: Self.inTrash)) }
        let new = (arguments["pages"] as? [[String: Any]])?.first ?? [:]
        let title = (new["properties"] as? [String: Any])?["title"] as? String ?? ""
        let id = Self.id(1_000 + state.pages.count)
        state.pages.append(
          (id, Page(title: title, text: new["content"] as? String ?? "", parent: parent as? String))
        )
        let url = "https://app.notion.com/p/\(Self.hex(id))?pvs=204"
        return .success(["pages": [["id": id, "url": url, "properties": ["title": title]]]])

      case "notion-update-page":
        guard let index = index(arguments["page_id"]) else {
          return .failure(.init(text: Self.notFound))
        }
        let id = state.pages[index].id
        if state.pages[index].page.isInTrash { return .failure(.init(text: Self.inTrash)) }
        if arguments["command"] as? String == "replace_content" {
          // Notion documents this refusal. Its words here are ours.
          if state.pages.contains(where: { $0.page.parent == id && !$0.page.isInTrash }) {
            let text = #"{"code":"validation_error","message":"This would delete child pages."}"#
            return .failure(.init(text: text))
          }
          state.pages[index].page.text = arguments["new_str"] as? String ?? ""
        } else {
          let title = (arguments["properties"] as? [String: Any])?["title"] as? String
          state.pages[index].page.title = title ?? ""
        }
        return .success(["page_id": id])

      case "notion-delete-pages":
        guard arguments["user_confirmed"] as? Bool == true,
          let index = index((arguments["page_ids"] as? [String])?.first)
        else { return .failure(.init(text: Self.notFound)) }
        state.pages[index].page.isInTrash = true
        let (id, page) = state.pages[index]
        let url = "https://app.notion.com/p/\(Self.hex(id))"
        return .success([
          "results": [["id": id, "url": url, "title": page.title]],
          "note": "These items are in Trash.",
        ])

      case "notion-list-pages", "notion-search":
        let key = arguments["source"] as? String ?? "search"
        let text = Data((state.pageLists[key] ?? #"{"results":[]}"#).utf8)
        let reply = try? JSONSerialization.jsonObject(with: text) as? [String: Any]
        return .success(reply ?? [:])

      default: return .failure(.init(text: "unexpected tool"))
      }
    }
  }

  private static func hex(_ id: String) -> String { id.filter { $0 != "-" } }

  private static func shown(
    _ entry: (id: String, page: Page), in pages: [(id: String, page: Page)], second: Int
  ) -> String {
    let url = "https://app.notion.com/p/\(hex(entry.id))"
    let children = pages.filter { $0.page.parent == entry.id && !$0.page.isInTrash }.map {
      let tag = $0.page.isDatabase ? "database" : "page"
      return "<\(tag) url=\"https://app.notion.com/p/\(hex($0.id))\">\n\($0.page.title)\n</\(tag)>"
    }
    let blocks = ([entry.page.text] + children).filter { !$0.isEmpty }.joined(separator: "\n\n")
    let content =
      blocks.isEmpty || entry.page.isInTrash
      ? "<blank-page>This page is blank and has no content.</blank-page>"
      : "<content>\n\(blocks)\n</content>"
    let title = entry.page.title.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
    return """
      Here is the result of "fetch" for the Page with URL \(url) as of 2026-12-24T02:18:\(second)Z:
      <page url="\(url)"\(entry.page.isInTrash ? " deleted" : "")>
      <ancestor-path></ancestor-path>
      <properties>
      {"title":"\(title)"}
      </properties>
      <iconMetadata>null</iconMetadata>
      \(content)
      </page>
      """
  }
}

/// The real client, session and adapter over `FakeNotion`, signed in.
struct NotionRig {
  static let now = Date(timeIntervalSince1970: 1_798_000_000)

  /// Time that never ends by itself.
  static let noLimit: @Sendable () -> NotionTimeLimit = {
    NotionTimeLimit(signal: { for await _ in (AsyncStream<Never> { _ in }) {} })
  }

  static func tokens(_ number: Int) -> String {
    """
    {"access_token":"access-\(number)","token_type":"bearer","expires_in":28800,\
    "refresh_token":"refresh-\(number)","workspace_id":"w","workspace_name":"Acme"}
    """
  }

  let notion: FakeNotion
  let session: NotionSession
  let client: NotionMCPClient
  let destination: NotionDestination

  init(
    _ notion: FakeNotion = FakeNotion(), now: @escaping @Sendable () -> Date = { Self.now },
    limit: @escaping @Sendable () -> NotionTimeLimit = NotionRig.noLimit
  ) async throws {
    self.notion = notion
    session = NotionSession(
      store: NotionSessionTests.Store().live, http: { try await notion.http($0) }, now: now)
    try await session.signIn(clientID: "client-1", tokenReply: Data(Self.tokens(1).utf8))
    client = NotionMCPClient(
      http: { try await notion.http($0) }, session: session, appVersion: "2.6.0", now: now)
    destination = NotionDestination(
      client: client, locale: Locale(identifier: "en_US"), timeZone: .gmt, limit: limit)
  }
}

/// When these fail, a note does not reach Notion, or the page tells the user the wrong reason.
@Suite("Talking to Notion (#5652)", .tags(.productOutcome))
struct NotionMCPClientTests {
  private struct Fetched: Decodable, Sendable, Equatable { let title: String }

  private func fetch(
    _ rig: NotionRig, within limit: NotionTimeLimit = NotionRig.noLimit()
  ) async -> Result<Fetched, NotionFailure> {
    do throws(NotionFailure) {
      return .success(
        try await rig.client.call(.fetch, ["id": .text(FakeNotion.id(1))], within: limit))
    } catch {
      return .failure(error)
    }
  }

  private func rig(
    _ notion: FakeNotion = FakeNotion(), now: @escaping @Sendable () -> Date = { NotionRig.now }
  ) async throws -> NotionRig {
    notion.add(1, "Clients")
    return try await NotionRig(notion, now: now)
  }

  private let answer = Result<Fetched, NotionFailure>.success(Fetched(title: "Clients"))

  // MARK: - Connecting

  @Test("connects once, then sends every request with that session")
  func connection() async throws {
    let rig = try await rig()
    #expect(await fetch(rig) == answer)
    #expect(await fetch(rig) == answer)

    #expect(
      rig.notion.calls.map(\.name) == [
        "initialize", "notifications/initialized", "tools/list", "tools/list", "notion-fetch",
        "notion-fetch",
      ])
    #expect(rig.notion.calls.map(\.sessionID) == [nil] + Array(repeating: "session-1", count: 5))
    #expect(rig.notion.calls.allSatisfy { $0.token == "access-1" })
  }

  @Test("reads an event stream, and a reply that has only the text")
  func replyForms() async throws {
    let events = try await rig()
    events.notion.change { $0.usesEvents = true }
    #expect(await fetch(events) == answer)

    let text = try await rig()
    text.notion.change { $0.leavesOutStructuredContent = true }
    #expect(await fetch(text) == answer)
  }

  @Test("a tool that Notion no longer has is not called, and is found when it is back")
  func missingTool() async throws {
    let rig = try await rig()
    rig.notion.change { $0.tools.removeAll { $0 == "notion-fetch" } }
    #expect(await fetch(rig) == .failure(.refused(.appChanged)))
    #expect(rig.notion.toolCalls.isEmpty)

    rig.notion.change { $0.tools.append("notion-fetch") }
    #expect(await fetch(rig) == answer)
  }

  @Test("an ended session is opened again once")
  func endedSession() async throws {
    let rig = try await rig()
    rig.notion.fail("notion-fetch", .status(404))
    #expect(await fetch(rig) == answer)
    #expect(rig.notion.calls.last?.sessionID == "session-2")

    rig.notion.fail("notion-fetch", .status(404), .status(404))
    #expect(await fetch(rig) == .failure(.refused(.serverUnavailable)))
  }

  @Test("a rejected token is replaced once, then the user must sign in")
  func rejectedToken() async throws {
    let rig = try await rig()
    rig.notion.change { $0.badTokens = ["access-1"] }
    #expect(await fetch(rig) == answer)
    #expect(rig.notion.calls.last?.token == "access-2")

    rig.notion.change { $0.badTokens = ["access-2", "access-3"] }
    #expect(await fetch(rig) == .failure(.refused(.signInNeeded)))
    #expect(rig.notion.refreshes == 2)
  }

  @Test("after a new sign-in, the old session is not used")
  func newSignIn() async throws {
    let rig = try await rig()
    #expect(await fetch(rig) == answer)
    try await rig.session.signIn(
      clientID: "client-1", tokenReply: Data(NotionRig.tokens(7).utf8))
    #expect(await fetch(rig) == answer)
    #expect(rig.notion.calls.last?.sessionID == "session-2")
    #expect(rig.notion.calls.last?.token == "access-7")
  }

  // MARK: - Waiting

  @Test("nothing is sent before the time that Notion asked for")
  func retryAfter() async throws {
    let clock = OSAllocatedUnfairLock(initialState: NotionRig.now)
    let rig = try await rig(now: { clock.withLock { $0 } })
    #expect(await fetch(rig) == answer)
    rig.notion.fail("notion-fetch", .status(429, retryAfter: "120"))

    #expect(await fetch(rig) == .failure(.refused(.serverUnavailable)))
    #expect(await rig.destination.retryAfter() == NotionRig.now.addingTimeInterval(120))
    let sent = rig.notion.calls.count
    clock.withLock { $0 = NotionRig.now.addingTimeInterval(119) }
    #expect(await fetch(rig) == .failure(.refused(.serverUnavailable)))
    #expect(rig.notion.calls.count == sent)

    clock.withLock { $0 = NotionRig.now.addingTimeInterval(120) }
    #expect(await fetch(rig) == answer)
  }

  @Test(
    "a rate limit from a tool is kept like Retry-After",
    arguments: [(90, true), (90, false), (nil, true), (nil, false)] as [(Int?, Bool)])
  func rateLimit(seconds: Int?, structured: Bool) async throws {
    let rig = try await rig()
    #expect(await fetch(rig) == answer)
    rig.notion.fail("notion-fetch", .rateLimited(seconds: seconds, structured: structured))
    #expect(await fetch(rig) == .failure(.refused(.serverUnavailable)))
    #expect(
      await rig.destination.retryAfter()
        == seconds.map { NotionRig.now.addingTimeInterval(TimeInterval($0)) })

    let sent = rig.notion.calls.count
    #expect(await fetch(rig) == (seconds == nil ? answer : .failure(.refused(.serverUnavailable))))
    #expect(rig.notion.calls.count == sent + (seconds == nil ? 1 : 0))
  }

  @Test("when the time is over, only a tool that was called may have worked")
  func timeLimit() async throws {
    for (slow, expected) in [
      ("initialize", NotionFailure.refused(.serverUnavailable)),
      ("notion-fetch", .noAnswer(.serverUnavailable)),
    ] {
      let reached = AsyncGate()
      let end = AsyncGate()
      let rig = try await rig(
        FakeNotion { name in
          guard name == slow else { return }
          await reached.open()
          await end.wait()
        })
      let limit = NotionTimeLimit(signal: { await reached.wait() })
      #expect(await fetch(rig, within: limit) == .failure(expected))
      await end.open()
    }
  }

  // MARK: - Failures

  @Test(
    "each failure keeps its reason, and says whether Notion may have done the work",
    arguments: [
      (FakeNotion.Fault.status(403), NotionFailure.refused(.blockedByAdmin)),
      (.status(413), .refused(.tooLarge)),
      (.status(429), .refused(.serverUnavailable)),
      (.status(400), .refused(.appChanged)),
      (.status(502), .noAnswer(.serverUnavailable)),
      (.lost(.notConnectedToInternet), .refused(.offline)),
      (.lost(.cannotFindHost), .refused(.offline)),
      (.lost(.networkConnectionLost), .noAnswer(.offline)),
      (.lost(.timedOut), .noAnswer(.serverUnavailable)),
      (.body("<html>"), .noAnswer(.serverUnavailable)),
      (.body(#"{"id":5,"result":{"content":[]}}"#), .noAnswer(.appChanged)),
      (.body(#"{"id":5,"error":{"code":-32602,"message":"m"}}"#), .refused(.appChanged)),
      (.body(#"{"id":5,"error":{"code":-32603,"message":"m"}}"#), .noAnswer(.serverUnavailable)),
      (.toolError(FakeNotion.inTrash), .missing),
      (.toolError(FakeNotion.notFound), .missing),
      // Notion documents these codes for its web API. The live check did not meet them.
      (.toolError(#"{"code":"restricted_resource"}"#), .refused(.placeReadOnly)),
      (.toolError(#"{"code":"unauthorized"}"#), .refused(.signInNeeded)),
      (.toolError(#"{"code":"rate_limited"}"#), .refused(.serverUnavailable)),
      (.toolError(#"{"code":"service_unavailable"}"#), .noAnswer(.serverUnavailable)),
      (.toolError(#"{"code":"validation_error","message":"Too large."}"#), .refused(.tooLarge)),
      (.toolError(#"{"code":"validation_error","message":"No."}"#), .refused(.appChanged)),
      (.toolError("MCP error -32602: Tool x not found"), .refused(.appChanged)),
      (.toolError("something new"), .noAnswer(.unclear)),
    ])
  func failures(fault: FakeNotion.Fault, expected: NotionFailure) async throws {
    let rig = try await rig()
    // The first call takes the ids 1 to 4, so the second one has the id 5.
    #expect(await fetch(rig) == answer)
    rig.notion.fail("notion-fetch", fault)
    #expect(await fetch(rig) == .failure(expected))
  }

  @Test("what goes wrong before a tool is called has changed nothing")
  func failuresWhileConnecting() async throws {
    for (fault, reason) in [
      (FakeNotion.Fault.status(503), NoteSendFailure.serverUnavailable),
      (.lost(.networkConnectionLost), .offline), (.body("<html>"), .serverUnavailable),
    ] {
      for step in ["initialize", "notifications/initialized", "tools/list"] {
        if step == "notifications/initialized", case .body = fault { continue }
        let rig = try await rig()
        rig.notion.fail(step, fault)
        #expect(await fetch(rig) == .failure(.refused(reason)), "\(step)")
        #expect(rig.notion.toolCalls.isEmpty)
      }
    }
  }

  @Test("an error holds nothing that Notion wrote")
  func noTextInErrors() async throws {
    let rig = try await rig()
    rig.notion.fail("notion-fetch", .toolError(#"{"code":"x","message":"Acme access-1"}"#))
    guard case .failure(let error) = await fetch(rig) else {
      Issue.record("The call must fail")
      return
    }
    for text in ["\(error)", String(reflecting: error), error.localizedDescription] {
      #expect(text.contains("Acme") == false)
      #expect(text.contains("access-1") == false)
    }
  }
}
