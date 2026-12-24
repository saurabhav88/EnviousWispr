import Foundation
import Testing
import os

@testable import EnviousWisprLLM

/// The saved record in memory, with switches for a disk that refuses.
final class MemoryChatGPTStorage: ChatGPTSessionStorage {
  struct Refused: Error {}
  private struct State {
    var data: Data?
    var refusesReads = false
    var refusesWrites = false
  }
  private let state = OSAllocatedUnfairLock(initialState: State())

  var data: Data? { state.withLock { $0.data } }
  func refuse(reads: Bool = false, writes: Bool = false) {
    state.withLock {
      $0.refusesReads = reads
      $0.refusesWrites = writes
    }
  }
  func read() throws -> Data? {
    try state.withLock {
      if $0.refusesReads { throw Refused() }
      return $0.data
    }
  }
  func write(_ data: Data) throws {
    try state.withLock {
      if $0.refusesWrites { throw Refused() }
      $0.data = data
    }
  }
}

func chatGPTReply(_ status: Int) -> HTTPURLResponse {
  HTTPURLResponse(
    url: ChatGPTAuth.tokenURL, statusCode: status, httpVersion: nil, headerFields: nil)!
}

/// #5394: the ChatGPT session. When it is wrong, the person is signed out for no reason, or stays
/// signed in after they signed out.
@Suite("ChatGPT session store (#5394)", .tags(.productOutcome))
struct ChatGPTSessionStoreTests {
  private static let now = Date(timeIntervalSince1970: 1_800_000_000)

  /// Answers token and revoke calls in order (the last answer repeats) and keeps their bodies.
  final class Server: Sendable {
    private let state: OSAllocatedUnfairLock<(answers: [(Int, String)], bodies: [String])>
    init(_ answers: [(Int, String)]) { state = .init(initialState: (answers, [])) }
    var bodies: [String] { state.withLock { $0.bodies } }
    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
      // Lets every waiting caller arrive before the answer does.
      for _ in 0..<20 { await Task.yield() }
      let answer = state.withLock { state in
        state.bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        return state.answers.count > 1 ? state.answers.removeFirst() : state.answers[0]
      }
      if answer.0 == 0 { throw URLError(.notConnectedToInternet) }
      return (Data(answer.1.utf8), chatGPTReply(answer.0))
    }
  }

  private static let rotated = (
    200,
    #"{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600,"scope":"openid chatgpt.tokens.use.direct"}"#
  )

  private static func store(
    _ server: Server, storage: MemoryChatGPTStorage = .init(), expiresIn: TimeInterval = 3600,
    scopes: Set<String> = [ChatGPTAuth.planScope]
  ) async throws -> ChatGPTSessionStore {
    let store = ChatGPTSessionStore(
      storage: storage, send: { try await server.send($0) }, now: { now }, revocationDelay: .zero)
    try await store.activate(
      identity: ChatGPTIdentity(sub: "user-1", email: "person@example.com"), clientID: "client-1",
      tokens: ChatGPTTokenSet(
        accessToken: "access-1", refreshToken: "refresh-1", idToken: nil,
        expiresAt: now.addingTimeInterval(expiresIn), scopes: scopes))
    return store
  }

  // Another name here signs everyone out with the next update.
  @Test("each saved sign-in keeps its own name in the Keychain and in the dev folder")
  func savedNames() {
    let chatGPT = SystemSessionStorage.chatGPT
    #expect(chatGPT.service == "com.enviouswispr.app.chatgpt-session")
    #expect(chatGPT.account == "registrations")
    #expect(chatGPT.fileKey == "chatgpt-session")
    let notion = SystemSessionStorage.notion
    #expect(notion.service == "com.enviouswispr.app.notion-session")
    #expect(notion.account == "registrations")
    #expect(notion.fileKey == "notion-session")
  }

  private static let account = ChatGPTReturningAccount(
    sub: "user-1", clientID: "client-1", email: "person@example.com")

  @Test("a token with time left is used as it is")
  func cachedToken() async throws {
    let server = Server([Self.rotated])
    let store = try await Self.store(server)
    #expect(try await store.accessToken().value == "access-1")
    #expect(server.bodies.isEmpty)
  }

  @Test("callers that meet an expired token share one refresh, saved for the next launch")
  func oneRefresh() async throws {
    let server = Server([Self.rotated])
    let storage = MemoryChatGPTStorage()
    let store = try await Self.store(server, storage: storage, expiresIn: 30)
    let tokens = try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 0..<5 { group.addTask { try await store.accessToken().value } }
      return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(tokens == Array(repeating: "access-2", count: 5))
    #expect(server.bodies.count == 1)
    #expect(server.bodies.first?.contains("refresh_token=refresh-1") == true)

    let relaunched = ChatGPTSessionStore(
      storage: storage, send: { try await server.send($0) }, now: { Self.now })
    #expect(try await relaunched.accessToken().value == "access-2")
  }

  @Test(
    "each final answer from OpenAI signs the person out and remembers the account",
    arguments: [
      "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
      "refresh_token_invalidated", "refresh_token_reused",
    ])
  func terminalRefresh(code: String) async throws {
    let store = try await Self.store(Server([(400, #"{"error":"\#(code)"}"#)]), expiresIn: 0)
    await #expect(throws: ChatGPTSessionError.signedOutByServer) { try await store.accessToken() }
    #expect(await store.status() == .signedOutByServer(Self.account))
  }

  @Test("trouble that is not the person's sign-in keeps them signed in")
  func keepsSession() async throws {
    let signedIn = ChatGPTSessionStatus.signedIn(
      email: "person@example.com", planUse: true, block: nil)
    for answer in [(401, #"{"error":"invalid_client"}"#), (503, ""), (0, "")] {
      let store = try await Self.store(Server([answer, Self.rotated]), expiresIn: 0)
      await #expect(throws: (any Error).self) { try await store.accessToken() }
      #expect(await store.status() == signedIn)
      #expect(try await store.accessToken().value == "access-2")
    }
  }

  @Test("a new token the disk refused is used now and saved later")
  func refusedWrite() async throws {
    let server = Server([Self.rotated])
    let storage = MemoryChatGPTStorage()
    let store = try await Self.store(server, storage: storage, expiresIn: 0)
    storage.refuse(writes: true)
    #expect(try await store.accessToken().value == "access-2")
    storage.refuse()
    #expect(try await store.accessToken().value == "access-2")
    let saved = try #require(storage.data)
    #expect(String(decoding: saved, as: UTF8.self).contains("refresh-2"))
  }

  // The app would say "signed in", and the person would be signed out again after a relaunch.
  @Test("a sign-in or sign-out this Mac could not save is never reported as done")
  func unsavedChangesAreNotDone() async throws {
    let storage = MemoryChatGPTStorage()
    let store = try await Self.store(Server([(200, "")]), storage: storage)
    let before = await store.status()
    storage.refuse(writes: true)
    let other = ChatGPTIdentity(sub: "person-2", email: "other@example.com")
    let tokens = try ChatGPTAuth.parseTokenResponse(Data(Self.rotated.1.utf8), now: Date())
    await #expect(throws: ChatGPTSessionError.storageUnreadable) {
      try await store.activate(identity: other, clientID: "client-2", tokens: tokens)
    }
    #expect(await store.status() == before)
    #expect(await store.signOut() == .unconfirmed)
    #expect(await store.signOut() == .unconfirmed, "a second try must not hide the first")
    storage.refuse()
    #expect(await store.signOut() == .notAttempted)
  }

  @Test("a record that cannot be read is unknown, not signed out")
  func unreadable() async {
    let storage = MemoryChatGPTStorage()
    storage.refuse(reads: true)
    let store = ChatGPTSessionStore(storage: storage)
    #expect(await store.status() == .unknown)
    await #expect(throws: ChatGPTSessionError.storageUnreadable) { try await store.accessToken() }
  }

  @Test("an account that did not allow plan use is never asked for a plan token")
  func planUseOff() async throws {
    let store = try await Self.store(Server([Self.rotated]), scopes: ["openid"])
    await #expect(throws: ChatGPTSessionError.planUseOff) { try await store.accessToken() }
  }

  @Test("a refused token is replaced once; one no longer in use costs no refresh")
  func rejectedToken() async throws {
    let server = Server([Self.rotated])
    let store = try await Self.store(server)
    let older = ChatGPTPlanToken(value: "an-older-token", account: "user-1")
    let first = ChatGPTPlanToken(value: "access-1", account: "user-1")
    #expect(try await store.tokenAfterRejection(of: older) == first)
    #expect(server.bodies.isEmpty)
    #expect(try await store.tokenAfterRejection(of: first).value == "access-2")
    #expect(try await store.tokenAfterRejection(of: first).value == "access-2")
    #expect(server.bodies.count == 1)
  }

  // A long summary can still be on its way when the person changes to another account.
  @Test("a request from one account never gets another account's token")
  func accountChange() async throws {
    let (asked, askedNow) = AsyncStream.makeStream(of: Void.self)
    let (answer, answerNow) = AsyncStream.makeStream(of: Void.self)
    let store = ChatGPTSessionStore(
      storage: MemoryChatGPTStorage(),
      send: { request in
        if String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("grant_type") {
          askedNow.yield()
          for await _ in answer { break }
          return (Data(Self.rotated.1.utf8), chatGPTReply(200))
        }
        return (Data(), chatGPTReply(200))
      }, now: { Self.now }, revocationDelay: .zero)
    func signIn(_ sub: String, expiresIn: TimeInterval) async throws {
      try await store.activate(
        identity: ChatGPTIdentity(sub: sub, email: nil), clientID: "client-\(sub)",
        tokens: ChatGPTTokenSet(
          accessToken: "access-\(sub)", refreshToken: "refresh-\(sub)", idToken: nil,
          expiresAt: Self.now.addingTimeInterval(expiresIn), scopes: [ChatGPTAuth.planScope]))
    }
    try await signIn("a", expiresIn: 0)
    let request = Task { try await store.accessToken() }
    for await _ in asked { break }
    _ = await store.signOut()
    try await signIn("b", expiresIn: 3600)
    answerNow.yield()
    await #expect(throws: ChatGPTSessionError.signedOut) { try await request.value }
    await #expect(throws: ChatGPTSessionError.signedOut) {
      try await store.tokenAfterRejection(of: ChatGPTPlanToken(value: "access-a", account: "a"))
    }
    #expect(try await store.accessToken().value == "access-b")
  }

  @Test("sign-out removes the tokens, tells OpenAI, and retries while OpenAI has trouble")
  func signOut() async throws {
    let server = Server([(500, ""), (0, ""), (200, "")])
    let storage = MemoryChatGPTStorage()
    let store = try await Self.store(server, storage: storage)
    #expect(await store.signOut() == .confirmed)
    #expect(
      server.bodies
        == Array(
          repeating: "token=refresh-1&token_type_hint=refresh_token&client_id=client-1", count: 3))
    #expect(await store.status() == .signedOut(returning: Self.account))
    let saved = String(decoding: try #require(storage.data), as: UTF8.self)
    #expect(saved.contains("refresh-1") == false)
    #expect(saved.contains("access-1") == false)

    let refusing = try await Self.store(Server([(500, "")]))
    #expect(await refusing.signOut() == .unconfirmed)
    #expect(await refusing.status() == .signedOut(returning: Self.account))
  }
}
