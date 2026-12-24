import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprNoteApps

/// When these fail, the user must sign in to Notion again for no reason, or stays signed in after
/// a sign-out.
@Suite("Notion sign-in (#5652)", .tags(.productOutcome))
struct NotionSessionTests {
  /// The saved sign-in in memory, with switches for a store that refuses.
  final class Store: Sendable {
    struct Refused: Error {}
    struct State {
      var data: Data?
      var refusesReads = false
      var refusesWrites = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var text: String { state.withLock { String(decoding: $0.data ?? Data(), as: UTF8.self) } }
    func set(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }

    var live: NotionSessionStore {
      NotionSessionStore(
        read: { [state] in
          try state.withLock {
            if $0.refusesReads { throw Refused() }
            return $0.data
          }
        },
        write: { [state] data in
          try state.withLock {
            if $0.refusesWrites { throw Refused() }
            $0.data = data
          }
        })
    }
  }

  /// Notion's token address: gives its answers in order and keeps what it was sent.
  final class Server: Sendable {
    enum Answer: Sendable {
      case reply(Int, String)
      case lost(URLError.Code)
    }
    private let state: OSAllocatedUnfairLock<(answers: [Answer], bodies: [String])>
    private let beforeAnswer: @Sendable (String) async -> Void

    init(
      _ answers: [Answer] = [], beforeAnswer: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
      state = .init(initialState: (answers, []))
      self.beforeAnswer = beforeAnswer
    }

    var bodies: [String] { state.withLock { $0.bodies } }

    func http(_ request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      #expect(url.absoluteString == "https://mcp.notion.com/token")
      let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
      let answer = state.withLock {
        $0.bodies.append(body)
        return $0.answers.isEmpty ? Answer.reply(500, "") : $0.answers.removeFirst()
      }
      await beforeAnswer(body)
      switch answer {
      case .lost(let code): throw URLError(code)
      case .reply(let status, let text):
        let response = HTTPURLResponse(
          url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        return (Data(text.utf8), try #require(response))
      }
    }
  }

  private static let now = Date(timeIntervalSince1970: 1_798_000_000)
  private static let later = now.addingTimeInterval(28_800)
  private static let refreshBody =
    "grant_type=refresh_token&refresh_token=refresh%2B1%2F%3D&client_id=client-1"

  /// The keys of Notion's real reply.
  private static func tokens(_ access: String, _ refresh: String) -> String {
    """
    {"access_token":"\(access)","token_type":"bearer","expires_in":28800,"scope":"",\
    "resource":"https://mcp.notion.com","refresh_token":"\(refresh)","email_domain":"acme.com",\
    "bot_id":"b","workspace_id":"w","workspace_name":"Acme","workspace_icon":null,"user_id":"u"}
    """
  }
  private static let rotated = Server.Answer.reply(200, tokens("access-2", "refresh-2"))

  /// Signed in at `now`. The clock then shows `at`.
  private func signedIn(
    _ server: Server, store: Store = Store(), at date: Date = later,
    onRefreshJoined: @escaping @Sendable () -> Void = {}
  ) async throws -> NotionSession {
    let before = NotionSession(
      store: store.live, http: { try await server.http($0) }, now: { Self.now })
    try await before.signIn(
      clientID: "client-1", tokenReply: Data(Self.tokens("access-1", "refresh+1/=").utf8))
    return relaunched(server, store: store, at: date, onRefreshJoined: onRefreshJoined)
  }

  private func relaunched(
    _ server: Server, store: Store, at date: Date = later,
    onRefreshJoined: @escaping @Sendable () -> Void = {}
  ) -> NotionSession {
    NotionSession(
      store: store.live, http: { try await server.http($0) }, now: { date },
      onRefreshJoined: onRefreshJoined)
  }

  private func value(_ result: Result<NotionToken, NoteSendFailure>) throws -> String {
    try result.get().secret.value
  }

  private static let acme = NotionWorkspace(id: "w", name: "Acme")
  private var signedInStatus: NotionSessionStatus { .signedIn(Self.acme, since: Self.now) }

  // MARK: - Tokens

  @Test("a token with time left is used as it is")
  func freshToken() async throws {
    let server = Server()
    let session = try await signedIn(server, at: Self.now.addingTimeInterval(28_000))
    #expect(try value(await session.token()) == "access-1")
    #expect(server.bodies.isEmpty)
    #expect(await session.status() == signedInStatus)
  }

  @Test("a new token is saved before it is used, with the date of the sign-in kept")
  func rotation() async throws {
    let server = Server([Self.rotated])
    let store = Store()
    let session = try await signedIn(server, store: store)

    #expect(try value(await session.token()) == "access-2")
    #expect(server.bodies == [Self.refreshBody])

    let next = relaunched(server, store: store)
    #expect(try value(await next.token()) == "access-2")
    #expect(await next.status() == signedInStatus)
    #expect(server.bodies.count == 1)
  }

  @Test("callers at the same time share one refresh, and one that gives up does not stop it")
  func oneRefresh() async throws {
    let asked = AsyncGate()
    let mayAnswer = AsyncGate()
    let server = Server([Self.rotated]) { _ in
      await asked.open()
      await mayAnswer.wait()
    }
    let joined = OSAllocatedUnfairLock(initialState: 0)
    let allJoined = AsyncGate()
    let session = try await signedIn(
      server,
      onRefreshJoined: {
        let count = joined.withLock {
          $0 += 1
          return $0
        }
        if count == 5 { Task { await allJoined.open() } }
      })

    let first = Task { await session.token() }
    await asked.wait()
    first.cancel()
    let others = (0..<4).map { _ in Task { await session.token() } }
    // One that came after the answer would find the new token and prove nothing.
    await allJoined.wait()
    await mayAnswer.open()

    for caller in [first] + others { #expect(try value(await caller.value) == "access-2") }
    #expect(server.bodies.count == 1)
  }

  @Test("a token that Notion rejected is replaced once for everyone who used it")
  func rejectedToken() async throws {
    let server = Server([Self.rotated])
    let session = try await signedIn(server, at: Self.now)
    let old = try await session.token().get()

    #expect(try value(await session.token(replacing: old)) == "access-2")
    #expect(try value(await session.token(replacing: old)) == "access-2")
    #expect(server.bodies.count == 1)
  }

  @Test("work from before a new sign-in is not finished in the new workspace")
  func otherWorkspace() async throws {
    let server = Server()
    let session = try await signedIn(server, at: Self.now)
    let old = try await session.token().get()
    try await session.signIn(
      clientID: "client-1", tokenReply: Data(Self.tokens("access-9", "refresh-9").utf8))

    #expect(await session.token(replacing: old) == .failure(.serverUnavailable))
    #expect(try value(await session.token()) == "access-9")
  }

  // MARK: - Trouble

  @Test("after a lost reply the same token is sent once more")
  func lostReply() async throws {
    let server = Server([.lost(.networkConnectionLost), Self.rotated])
    let session = try await signedIn(server)
    #expect(try value(await session.token()) == "access-2")
    #expect(server.bodies == [Self.refreshBody, Self.refreshBody])
  }

  @Test(
    "trouble that does not end the sign-in keeps the user signed in",
    arguments: [
      ([Server.Answer.lost(.timedOut), .lost(.timedOut)], NoteSendFailure.serverUnavailable),
      ([.lost(.networkConnectionLost), .lost(.networkConnectionLost)], .offline),
      ([.lost(.notConnectedToInternet)], .offline),
      ([.reply(503, "")], .serverUnavailable),
      ([.reply(429, "")], .serverUnavailable),
      ([.reply(200, "<html>"), .reply(200, "<html>")], .serverUnavailable),
      ([.reply(400, #"{"error":"invalid_request"}"#)], .signInNeeded),
    ])
  func staysSignedIn(answers: [Server.Answer], reason: NoteSendFailure) async throws {
    let server = Server(answers)
    let store = Store()
    let session = try await signedIn(server, store: store)

    #expect(await session.token() == .failure(reason))
    #expect(server.bodies.count == answers.count)
    #expect(await session.status() == signedInStatus)
    #expect(store.text.contains("access-1"))
  }

  @Test("invalid_grant is final: the user signs in again, and we do not ask any more")
  func invalidGrant() async throws {
    let server = Server([.reply(400, #"{"error":"invalid_grant"}"#)])
    let store = Store()
    let session = try await signedIn(server, store: store)

    #expect(await session.token() == .failure(.signInNeeded))
    #expect(await session.token() == .failure(.signInNeeded))
    #expect(server.bodies.count == 1)
    #expect(await session.status() == .ended(Self.acme))

    let next = relaunched(server, store: store)
    #expect(await next.status() == .ended(Self.acme))
    #expect(try await next.clientID() == "client-1")
  }

  @Test("a store that cannot be read never means signed out")
  func unreadableStore() async throws {
    let server = Server()
    let store = Store()
    _ = try await signedIn(server, store: store)
    let session = relaunched(server, store: store, at: Self.now)

    store.set { $0.refusesReads = true }
    #expect(await session.token() == .failure(.signInUnreadable))
    #expect(await session.status() == .unreadable)
    await #expect(throws: NoteSendFailure.signInUnreadable) { try await session.signOut() }
    #expect(store.text.contains("access-1"))

    store.set { $0.refusesReads = false }
    #expect(try value(await session.token()) == "access-1")
    #expect(server.bodies.isEmpty)

    store.set { $0.data = Data("damaged".utf8) }
    #expect(await relaunched(server, store: store).status() == .unreadable)
  }

  @Test("a new token that cannot be saved waits, and is not lost")
  func refusedWrite() async throws {
    let server = Server([Self.rotated])
    let store = Store()
    let session = try await signedIn(server, store: store)

    store.set { $0.refusesWrites = true }
    #expect(await session.token() == .failure(.signInUnreadable))
    #expect(await session.token() == .failure(.signInUnreadable))
    #expect(await session.status() == signedInStatus)

    store.set { $0.refusesWrites = false }
    #expect(try value(await session.token()) == "access-2")
    #expect(store.text.contains("refresh-2"))
    #expect(server.bodies.count == 1)
  }

  // MARK: - Sign-in and sign-out

  @Test("a sign-in that cannot be saved or read changes nothing")
  func failedSignIn() async throws {
    let store = Store()
    let session = try await signedIn(Server(), store: store)
    await #expect(throws: NoteSendFailure.appChanged) {
      try await session.signIn(clientID: "client-2", tokenReply: Data("{}".utf8))
    }
    store.set { $0.refusesWrites = true }
    await #expect(throws: NoteSendFailure.signInUnreadable) {
      try await session.signIn(
        clientID: "client-2", tokenReply: Data(Self.tokens("access-9", "refresh-9").utf8))
    }
    #expect(try await session.clientID() == "client-1")
    #expect(await session.status() == signedInStatus)
  }

  @Test("sign out removes the tokens here, then at Notion, and says when Notion did not confirm")
  func signOut() async throws {
    for (answer, isConfirmed) in [
      (Server.Answer.reply(200, "{}"), true), (.reply(500, ""), false), (.lost(.timedOut), false),
    ] {
      let server = Server([answer])
      let store = Store()
      let session = try await signedIn(server, store: store)

      #expect(try await session.signOut() == isConfirmed)
      #expect(
        server.bodies == [
          "token=refresh%2B1%2F%3D&token_type_hint=refresh_token&client_id=client-1"
        ])
      #expect(store.text.contains("access-1") == false)
      #expect(store.text.contains("refresh") == false)
      #expect(await session.status() == .signedOut)
      #expect(await session.token() == .failure(.signInNeeded))
      #expect(try await session.clientID() == "client-1")
    }
  }

  @Test("a refresh that ends after the user signed out does not sign in again")
  func signOutDuringRefresh() async throws {
    let asked = AsyncGate()
    let mayAnswer = AsyncGate()
    let server = Server([Self.rotated, .reply(200, "{}")]) { body in
      guard body.hasPrefix("grant_type=refresh_token") else { return }
      await asked.open()
      await mayAnswer.wait()
    }
    let store = Store()
    let session = try await signedIn(server, store: store)

    let caller = Task { await session.token() }
    await asked.wait()
    #expect(try await session.signOut())
    await mayAnswer.open()

    #expect(await caller.value == .failure(.signInNeeded))
    #expect(await session.status() == .signedOut)
    #expect(store.text.contains("access-2") == false)
  }

  @Test("a token never prints itself")
  func noSecretInText() async throws {
    let session = try await signedIn(Server(), at: Self.now)
    let token = try await session.token().get()
    var dumped = ""
    dump(token, to: &dumped)
    for text in ["\(token)", String(reflecting: token), "\(token.secret)", dumped] {
      #expect(text.contains("access-1") == false)
    }
  }
}
