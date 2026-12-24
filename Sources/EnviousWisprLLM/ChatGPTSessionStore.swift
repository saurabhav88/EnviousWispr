import EnviousWisprCore
import Foundation
import Security

/// #5394: where the "Sign in with ChatGPT" record lives. Deliberately not `KeychainManager`: its
/// store path rolls a write back when the legacy-file cleanup fails, and after a refresh has
/// rotated the refresh token a rollback would restore a spent one.
protocol ChatGPTSessionStorage: Sendable {
  /// The stored record, nil when there is none. Throws when it cannot be read.
  func read() throws -> Data?
  func write(_ data: Data) throws
}

/// One saved sign-in. Release builds: one Data Protection Keychain item of its own service. Dev
/// builds: one owner-only file beside the dev API keys, never read by release.
package struct SystemSessionStorage: ChatGPTSessionStorage {
  let service: String
  let account: String
  let fileKey: String

  static let chatGPT = SystemSessionStorage(
    service: "com.enviouswispr.app.chatgpt-session", account: "registrations",
    fileKey: "chatgpt-session")
  /// #5652: the Notion sign-in, for meeting notes.
  package static let notion = SystemSessionStorage(
    service: "com.enviouswispr.app.notion-session", account: "registrations",
    fileKey: "notion-session")

  package func read() throws -> Data? {
    do {
      let value =
        KeychainManager.usesLegacyFilesForDefaultRuntime
        ? try FileLegacyKeyStore().retrieve(key: fileKey)
        : try SecurityKeychainItemStore().retrieve(service: service, account: account)
      return Data(value.utf8)
    } catch KeyStoreError.retrieveFailed(let status) where status == errSecItemNotFound {
      return nil
    }
  }

  package func write(_ data: Data) throws {
    let value = String(decoding: data, as: UTF8.self)
    if KeychainManager.usesLegacyFilesForDefaultRuntime {
      try FileLegacyKeyStore().store(key: fileKey, value: value)
    } else {
      try SecurityKeychainItemStore().store(service: service, account: account, value: value)
    }
  }
}

/// #5394: what Settings and readiness may say about the ChatGPT sign-in. Never carries a token.
public enum ChatGPTSessionStatus: Sendable, Equatable {
  /// The record could not be read. Unknown, never signed out.
  case unknown
  /// No usable session. `returning` is the account "Continue with ChatGPT" signs back in.
  case signedOut(returning: ChatGPTReturningAccount?)
  /// OpenAI ended the session (a terminal refresh error).
  case signedOutByServer(ChatGPTReturningAccount)
  case signedIn(email: String?, planUse: Bool, block: ChatGPTPlanBlock?)
}

/// #5394: OpenAI's own "do not send this again" answers. Plan requests stop until the person acts.
public enum ChatGPTPlanBlock: String, Codable, Sendable, Equatable {
  case limitReached = "limit_reached"
  case notEligible = "not_eligible"
}

/// #5394: a saved registration that can sign in again with its own client id.
public struct ChatGPTReturningAccount: Sendable, Equatable {
  public let sub: String
  public let clientID: String
  public let email: String?
}

/// #5394: why a sign-in stopped after the browser came back.
public enum ChatGPTSignInFailure: String, Error, Sendable, Equatable {
  case exchangeFailed = "exchange_failed"
  case identityRefused = "id_token_invalid"
  case accountMismatch = "account_mismatch"
  case storageUnreadable = "storage_unreadable"
}

public enum ChatGPTSessionError: Error, Sendable, Equatable {
  case signedOut
  case signedOutByServer
  /// Signed in, but the account did not grant plan use.
  case planUseOff
  case storageUnreadable
  /// OpenAI refused our client registration. Ours to fix, never a sign-out.
  case clientConfiguration
  case serverError
}

/// #5394: whether OpenAI confirmed ending the session.
public enum ChatGPTRevocation: String, Sendable, Equatable {
  case confirmed, unconfirmed
  case notAttempted = "not_attempted"
}

/// #5394: an access token and the account it belongs to, so a request that started on one account
/// is never finished on another.
public struct ChatGPTPlanToken: Sendable, Equatable {
  public let value: String
  let account: String
}

/// #5394: the one owner of the ChatGPT tokens. The connector, model discovery, readiness and
/// Settings all read this actor, so a refresh happens once no matter who needs a token, and the
/// rotated set is saved before anyone uses it.
public actor ChatGPTSessionStore {
  public static let shared = ChatGPTSessionStore()

  typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  struct Tokens: Codable, Equatable, Sendable {
    var accessToken: String
    var expiresAt: Date
    var refreshToken: String?
  }

  struct Registration: Codable, Equatable, Sendable {
    let sub: String
    var clientID: String
    var email: String?
    var scopes: Set<String>
    var tokens: Tokens?
    var signedOutByServer = false
    var block: ChatGPTPlanBlock?
  }

  struct Record: Codable, Equatable, Sendable {
    /// The account the app uses, or, after a sign-out, the one it offers to sign back in.
    var currentSub: String?
    var registrations: [String: Registration] = [:]

    var current: Registration? { currentSub.flatMap { registrations[$0] } }
  }

  /// Refresh this long before the access token expires, so a request never starts with a token
  /// that dies on the way.
  static let expiryMargin: TimeInterval = 60
  /// OpenAI's terminal refresh errors (errors-and-recovery guide, read 2026-12-14). Only these
  /// sign the person out.
  static let terminalRefreshErrors: Set<String> = [
    "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
    "refresh_token_invalidated", "refresh_token_reused",
  ]
  static let revocationAttempts = 3

  private let storage: any ChatGPTSessionStorage
  private let send: Send
  private let now: @Sendable () -> Date
  private let revocationDelay: Duration
  private var record: Record?
  /// A rotated set that storage refused. Retried before the next read is trusted.
  private var unsaved = false
  /// The refresh under way per account, so one account never waits for another's answer.
  private var refreshTasks: [String: Task<ChatGPTPlanToken, any Error>] = [:]
  private var observers: [UUID: AsyncStream<ChatGPTSessionStatus>.Continuation] = [:]

  public init() {
    self.init(storage: SystemSessionStorage.chatGPT)
  }

  init(
    storage: any ChatGPTSessionStorage,
    send: @escaping Send = { try await LLMNetworkSession.shared.session.data(for: $0) },
    now: @escaping @Sendable () -> Date = { Date() },
    revocationDelay: Duration = .milliseconds(500)
  ) {
    self.storage = storage
    self.send = send
    self.now = now
    self.revocationDelay = revocationDelay
  }

  // MARK: - Status

  public func status() -> ChatGPTSessionStatus {
    guard let record = try? load() else { return .unknown }
    guard let current = record.current else { return .signedOut(returning: nil) }
    let account = ChatGPTReturningAccount(
      sub: current.sub, clientID: current.clientID, email: current.email)
    guard current.tokens != nil else {
      return current.signedOutByServer
        ? .signedOutByServer(account) : .signedOut(returning: account)
    }
    return .signedIn(
      email: current.email, planUse: current.scopes.contains(ChatGPTAuth.planScope),
      block: current.block)
  }

  /// The current status, then every change, for the one app-level owner that shows it.
  public func statusUpdates() -> AsyncStream<ChatGPTSessionStatus> {
    let id = UUID()
    let (stream, continuation) = AsyncStream.makeStream(
      of: ChatGPTSessionStatus.self, bufferingPolicy: .bufferingNewest(1))
    continuation.onTermination = { [weak self] _ in
      Task { await self?.removeObserver(id) }
    }
    observers[id] = continuation
    continuation.yield(status())
    return stream
  }

  private func removeObserver(_ id: UUID) { observers[id] = nil }

  private func publish() {
    let current = status()
    for continuation in observers.values { continuation.yield(current) }
  }

  // MARK: - Tokens

  /// A usable access token, refreshed first when it is about to expire.
  public func accessToken() async throws -> ChatGPTPlanToken {
    let current = try usable()
    if let tokens = current.tokens, tokens.expiresAt.timeIntervalSince(now()) > Self.expiryMargin {
      return ChatGPTPlanToken(value: tokens.accessToken, account: current.sub)
    }
    return try await refresh(current)
  }

  /// After a 401 on `token`: a new token even when the saved one has time left. When `token` is no
  /// longer the one in use (another request already refreshed it), the token in use now is the
  /// answer. After a change of account there is none.
  public func tokenAfterRejection(of token: ChatGPTPlanToken) async throws -> ChatGPTPlanToken {
    let current = try usable(by: token.account)
    guard current.tokens?.accessToken == token.value else { return try await accessToken() }
    return try await refresh(current)
  }

  /// OpenAI refused the plan request sent with `token`. No plan request is sent until the block is
  /// cleared. A refusal of a request from before a sign-out or a change of account says nothing
  /// about the session in use now.
  public func planRefused(_ block: ChatGPTPlanBlock, token: ChatGPTPlanToken) {
    updateCurrent { if $0.tokens?.accessToken == token.value { $0.block = block } }
  }
  /// The person asked to try the plan again.
  public func clearBlock() { updateCurrent { $0.block = nil } }
  /// The registration a sign-in reuses, signed in or not.
  public func savedAccount() -> ChatGPTReturningAccount? {
    (try? load())?.current.map {
      ChatGPTReturningAccount(sub: $0.sub, clientID: $0.clientID, email: $0.email)
    }
  }
  public func planBlock() -> ChatGPTPlanBlock? {
    (try? load())?.current?.block
  }

  /// `account`: the one a request started on. Its text must not go out on another account.
  private func usable(by account: String? = nil) throws -> Registration {
    guard let current = try load().current, account == nil || account == current.sub else {
      throw ChatGPTSessionError.signedOut
    }
    guard current.tokens != nil else {
      throw current.signedOutByServer
        ? ChatGPTSessionError.signedOutByServer : ChatGPTSessionError.signedOut
    }
    guard current.scopes.contains(ChatGPTAuth.planScope) else {
      throw ChatGPTSessionError.planUseOff
    }
    return current
  }

  /// One refresh at a time per account. The task is not a child of the caller: a polish that times out must
  /// not cancel a refresh after OpenAI has already rotated the token.
  private func refresh(_ current: Registration) async throws -> ChatGPTPlanToken {
    if let running = refreshTasks[current.sub] { return try await running.value }
    let task = Task { try await self.performRefresh(current) }
    refreshTasks[current.sub] = task
    defer { refreshTasks[current.sub] = nil }
    return try await task.value
  }

  private func performRefresh(_ current: Registration) async throws -> ChatGPTPlanToken {
    guard let refreshToken = current.tokens?.refreshToken else {
      endSession(sub: current.sub)
      throw ChatGPTSessionError.signedOutByServer
    }
    let (data, response) = try await send(
      ChatGPTAuth.refreshRequest(clientID: current.clientID, refreshToken: refreshToken))
    // The person may have signed out, or signed in again, while OpenAI answered.
    guard let latest = try load().registrations[current.sub],
      latest.tokens?.refreshToken == refreshToken
    else {
      guard let token = try usable(by: current.sub).tokens?.accessToken else {
        throw ChatGPTSessionError.signedOut
      }
      return ChatGPTPlanToken(value: token, account: current.sub)
    }
    guard let http = response as? HTTPURLResponse else { throw ChatGPTSessionError.serverError }
    guard http.statusCode == 200 else {
      let code = ChatGPTAuth.errorCode(fromTokenErrorBody: data)
      let isFinal = code.map(Self.terminalRefreshErrors.contains) ?? false
      // Before the log's `await`: a sign-in that lands during it must not be ended.
      if isFinal { endSession(sub: current.sub) }
      await AppLogger.shared.log(
        "ChatGPT refresh refused status=\(http.statusCode) code=\(code ?? "none")",
        level: .info, category: "LLM")
      if isFinal { throw ChatGPTSessionError.signedOutByServer }
      if code == "invalid_client" { throw ChatGPTSessionError.clientConfiguration }
      throw ChatGPTSessionError.serverError
    }
    let set = try ChatGPTAuth.parseTokenResponse(data, now: now())
    update(current.sub) { registration in
      registration.tokens = Tokens(
        accessToken: set.accessToken, expiresAt: set.expiresAt,
        refreshToken: set.refreshToken ?? refreshToken)
      registration.scopes = set.scopes
    }
    return ChatGPTPlanToken(value: set.accessToken, account: current.sub)
  }

  private func endSession(sub: String) {
    update(sub) {
      $0.tokens = nil
      $0.signedOutByServer = true
    }
  }

  // MARK: - Sign-in and sign-out

  /// Turns a checked browser callback into a session: exchange the code, verify who signed in,
  /// then save. Nothing changes on any failure, a refused save included, so a failed retry keeps
  /// the account in use and a sign-in that succeeded is still there after a relaunch.
  public func completeSignIn(
    attempt: ChatGPTAuthorizationAttempt, code: String, clientID: String
  ) async throws(ChatGPTSignInFailure) -> Bool {
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await send(
        ChatGPTAuth.exchangeRequest(
          code: code, clientID: clientID, verifier: attempt.pkce.verifier,
          redirectURI: attempt.redirectURI))
    } catch { throw .exchangeFailed }
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let tokens = try? ChatGPTAuth.parseTokenResponse(data, now: now()),
      let idToken = tokens.idToken
    else {
      let tokenError = ChatGPTAuth.errorCode(fromTokenErrorBody: data) ?? "none"
      await AppLogger.shared.log(
        "ChatGPT exchange refused code=\(tokenError)", level: .info, category: "LLM")
      throw .exchangeFailed
    }
    let identity: ChatGPTIdentity
    do {
      // Never a cached key set: OpenAI may have signed with a key newer than the cache.
      let (keyData, _) = try await send(
        URLRequest(url: ChatGPTAuth.jwksURL, cachePolicy: .reloadIgnoringLocalCacheData))
      identity = try ChatGPTIDTokenVerifier.verify(
        idToken: idToken, keys: ChatGPTJWKS(data: keyData), audience: clientID,
        nonce: attempt.nonce, now: now())
    } catch {
      await AppLogger.shared.log(
        "ChatGPT identity refused: \((error as? ChatGPTIDTokenError).map { "\($0)" } ?? "network")",
        level: .info, category: "LLM")
      throw .identityRefused
    }
    if case .reauthorize(_, let sub, _, _) = attempt.kind, sub != identity.sub {
      throw .accountMismatch
    }
    do {
      try activate(identity: identity, clientID: clientID, tokens: tokens)
    } catch { throw .storageUnreadable }
    return tokens.planUseGranted
  }

  /// A verified sign-in. Kept registrations of other accounts stay as they were.
  func activate(
    identity: ChatGPTIdentity, clientID: String, tokens: ChatGPTTokenSet
  ) throws {
    let before = try load()
    var record = before
    let previous = record.registrations[identity.sub]
    record.registrations[identity.sub] = Registration(
      sub: identity.sub, clientID: clientID, email: identity.email ?? previous?.email,
      scopes: tokens.scopes,
      tokens: Tokens(
        accessToken: tokens.accessToken, expiresAt: tokens.expiresAt,
        refreshToken: tokens.refreshToken))
    record.currentSub = identity.sub
    self.record = record
    guard save() else {
      self.record = before
      throw ChatGPTSessionError.storageUnreadable
    }
    publish()
  }

  /// Ends the session on this Mac at once, then asks OpenAI to end it too. The registration
  /// stays, so "Continue with ChatGPT" signs the same account back in.
  public func signOut() async -> ChatGPTRevocation {
    guard let loaded = try? load() else { return .unconfirmed }
    // `unsaved` here is an earlier sign-out the disk still refuses.
    guard let current = loaded.current, let tokens = current.tokens else {
      return unsaved ? .unconfirmed : .notAttempted
    }
    update(current.sub) {
      $0.tokens = nil
      $0.signedOutByServer = false
      $0.block = nil
    }
    guard let refreshToken = tokens.refreshToken else {
      return unsaved ? .unconfirmed : .notAttempted
    }
    let request = ChatGPTAuth.revokeRequest(clientID: current.clientID, refreshToken: refreshToken)
    for attempt in 1...Self.revocationAttempts {
      if attempt > 1 { try? await Task.sleep(for: revocationDelay) }
      guard let (_, response) = try? await send(request),
        let http = response as? HTTPURLResponse
      else { continue }
      // A sign-out this Mac could not save would come back after a relaunch, so it is not done.
      if http.statusCode == 200 {
        _ = try? load()
        return unsaved ? .unconfirmed : .confirmed
      }
      if http.statusCode < 500 { return .unconfirmed }
    }
    return .unconfirmed
  }

  #if DEBUG
    /// Dev door: makes the next request refresh, without waiting an hour.
    public func expireAccessTokenForTesting() {
      updateCurrent { $0.tokens?.expiresAt = .distantPast }
    }

    /// Dev door: shapes only, never a token, email or id.
    public func diagnosticsForTesting() -> [String: String] {
      guard let record = try? load() else { return ["record": "unreadable"] }
      let current = record.current
      return [
        "registrations": String(record.registrations.count),
        "signed_in": String(current?.tokens != nil),
        "plan_use": String(current?.scopes.contains(ChatGPTAuth.planScope) ?? false),
        "email_present": String(current?.email != nil),
        "block": current?.block?.rawValue ?? "none",
        "signed_out_by_server": String(current?.signedOutByServer ?? false),
        "minutes_to_expiry": current?.tokens.map {
          String(Int($0.expiresAt.timeIntervalSince(now()) / 60))
        } ?? "none",
        "unsaved": String(unsaved),
      ]
    }
  #endif

  // MARK: - Record

  private func load() throws -> Record {
    if let record {
      if unsaved { save() }
      return record
    }
    let data: Data?
    do { data = try storage.read() } catch { throw ChatGPTSessionError.storageUnreadable }
    // A record we cannot decode is our own older or damaged shape: start again rather than
    // locking the person out of signing in.
    let loaded = data.flatMap { try? JSONDecoder().decode(Record.self, from: $0) } ?? Record()
    record = loaded
    return loaded
  }

  private func updateCurrent(_ change: (inout Registration) -> Void) {
    guard let sub = (try? load())?.currentSub else { return }
    update(sub, change)
  }

  private func update(_ sub: String, _ change: (inout Registration) -> Void) {
    guard var next = try? load(), var registration = next.registrations[sub] else { return }
    change(&registration)
    guard next.registrations[sub] != registration else { return }
    next.registrations[sub] = registration
    record = next
    save()
    publish()
  }

  /// A failed write keeps the new set in memory and is tried again on the next access, so a
  /// rotated refresh token is never replaced by the spent one on disk.
  @discardableResult
  private func save() -> Bool {
    guard let record else { return true }
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      try storage.write(encoder.encode(record))
      unsaved = false
      return true
    } catch {
      unsaved = true
      Task {
        await AppLogger.shared.log(
          "ChatGPT session not saved, will retry: \(type(of: error))", level: .info,
          category: "LLM")
      }
      return false
    }
  }
}
