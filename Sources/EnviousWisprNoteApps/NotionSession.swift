import EnviousWisprCore
import Foundation

/// Where the Notion sign-in is kept. The app shell gives the live one.
public struct NotionSessionStore: Sendable {
  /// Nil when nothing was saved. Throws when we cannot tell.
  let read: @Sendable () throws -> Data?
  let write: @Sendable (Data) throws -> Void

  public init(
    read: @escaping @Sendable () throws -> Data?, write: @escaping @Sendable (Data) throws -> Void
  ) {
    self.read = read
    self.write = write
  }
}

public struct NotionWorkspace: Codable, Sendable, Equatable {
  /// Nil: Notion did not say.
  public let id: String?
  public let name: String

  public init(id: String?, name: String) {
    self.id = id
    self.name = name
  }
}

/// What the settings may show about the Notion sign-in. Never a token.
public enum NotionSessionStatus: Sendable, Equatable {
  /// The saved sign-in cannot be read now. This never means signed out.
  case unreadable
  case signedOut
  /// Notion ended the sign-in.
  case ended(NotionWorkspace)
  /// `since`: when the user allowed it. A refresh does not change it, and Notion ends the
  /// sign-in at most 180 days after it.
  case signedIn(NotionWorkspace, since: Date)
}

/// A token that never prints itself.
struct NotionSecret: Codable, Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  let value: String

  init(_ value: String) { self.value = value }
  init(from decoder: any Decoder) throws {
    value = try decoder.singleValueContainer().decode(String.self)
  }
  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }

  var description: String { "(secret)" }
  var debugDescription: String { description }
  var customMirror: Mirror { Mirror(self, children: []) }
}

/// An access token and the sign-in it belongs to, so that work which started in one workspace
/// is never finished in another.
struct NotionToken: Sendable, Equatable {
  let secret: NotionSecret
  let grant: UUID
}

/// The one holder of the Notion tokens (#5652). Notion gives a new refresh token each time, so
/// only one refresh runs at a time, and the new tokens are saved before anyone uses them.
public actor NotionSession {
  private struct Grant: Codable, Sendable {
    let id: UUID
    var accessToken: NotionSecret
    var expiresAt: Date
    var refreshToken: NotionSecret
    let grantedAt: Date
    let workspace: NotionWorkspace
  }

  private struct Record: Codable, Sendable {
    /// Our registration at Notion. It stays after a sign-out, for the next sign-in.
    var clientID: String?
    var grant: Grant?
    /// The workspace of a sign-in that Notion ended.
    var endedWorkspace: NotionWorkspace?
  }

  private enum Answer {
    case tokens(TokenReply)
    /// Notion's final no.
    case ended
    case failed(NoteSendFailure)
    /// Notion may have changed the tokens, and we did not hear it.
    case lost(NoteSendFailure)
  }

  /// A request never starts with a token that ends on the way.
  private static let expiryMargin: TimeInterval = 60

  private let store: NotionSessionStore
  private let http: NotionHTTP
  private let now: @Sendable () -> Date
  private let onRefreshJoined: @Sendable () -> Void
  private var saved: Record?
  /// What the store refused to take. It must be saved before anything else happens.
  private var unsaved: Record?
  private var refreshing: Task<Result<NotionToken, NoteSendFailure>, Never>?

  public init(store: NotionSessionStore, http: @escaping NotionHTTP) {
    self.init(store: store, http: http, now: { Date() })
  }

  /// `onRefreshJoined`: a test hears of each caller that is about to wait for a refresh.
  init(
    store: NotionSessionStore, http: @escaping NotionHTTP, now: @escaping @Sendable () -> Date,
    onRefreshJoined: @escaping @Sendable () -> Void = {}
  ) {
    self.store = store
    self.http = http
    self.now = now
    self.onRefreshJoined = onRefreshJoined
  }

  // MARK: - Sign-in

  /// The latest end of a sign-in that the user allowed at `since`. Notion can end it sooner.
  public static func signInEnds(since: Date) -> Date {
    since.addingTimeInterval(180 * 86_400)
  }

  /// True in the last 14 days before that end, and after it.
  public static func asksAgainSoon(since: Date, now: Date) -> Bool {
    now >= signInEnds(since: since).addingTimeInterval(-14 * 86_400)
  }

  public func status() -> NotionSessionStatus {
    guard let record = unsaved ?? (try? load()) else { return .unreadable }
    if let grant = record.grant {
      return .signedIn(grant.workspace, since: grant.grantedAt)
    }
    return record.endedWorkspace.map { .ended($0) } ?? .signedOut
  }

  /// Our registration, so that a new sign-in does not make a second one.
  public func clientID() throws(NoteSendFailure) -> String? { try load().clientID }

  /// Takes the token endpoint's reply to a finished sign-in. When it cannot be saved, nothing
  /// changes.
  public func signIn(clientID: String, tokenReply: Data) throws(NoteSendFailure) {
    guard let reply = try? JSONDecoder().decode(TokenReply.self, from: tokenReply),
      let refreshToken = reply.refresh_token
    else { throw .appChanged }
    let grant = Grant(
      id: UUID(), accessToken: NotionSecret(reply.access_token),
      expiresAt: now().addingTimeInterval(reply.lifetime),
      refreshToken: NotionSecret(refreshToken), grantedAt: now(),
      workspace: NotionWorkspace(id: reply.workspace_id, name: reply.workspace_name ?? ""))
    try save(Record(clientID: clientID, grant: grant))
  }

  /// Signs out on this Mac, then asks Notion to end the sign-in too. False: Notion did not
  /// confirm it, so the user can remove the connection there.
  public func signOut() async throws(NoteSendFailure) -> Bool {
    var record = try load()
    let grant = record.grant
    record.grant = nil
    record.endedWorkspace = nil
    try save(record)
    guard let grant, let clientID = record.clientID else { return true }
    let request = NotionAuth.tokenRequest([
      ("token", grant.refreshToken.value), ("token_type_hint", "refresh_token"),
      ("client_id", clientID),
    ])
    // Not a child of the caller: one that gives up must not stop this. The token is gone here, so
    // nobody can ask Notion again.
    let isConfirmed = Task { [http] in
      guard let (_, response) = try? await http(request) else { return false }
      return (response as? HTTPURLResponse)?.statusCode == 200
    }
    return await isConfirmed.value
  }

  // MARK: - Tokens

  /// A token with time left. `rejected`: Notion said no to this one, so it gives another.
  func token(replacing rejected: NotionToken? = nil) async -> Result<NotionToken, NoteSendFailure> {
    let record: Record
    do throws(NoteSendFailure) { record = try load() } catch { return .failure(error) }
    guard let grant = record.grant, let clientID = record.clientID else {
      return .failure(.signInNeeded)
    }
    // The user signed in again meanwhile, perhaps to another workspace.
    if let rejected, rejected.grant != grant.id { return .failure(.serverUnavailable) }
    if grant.expiresAt.timeIntervalSince(now()) > Self.expiryMargin,
      grant.accessToken != rejected?.secret
    {
      return .success(NotionToken(secret: grant.accessToken, grant: grant.id))
    }
    // Not a child of the caller: one that gives up must not stop a refresh which Notion may
    // have answered already.
    let task = refreshing ?? Task { await self.refresh(grant, clientID: clientID) }
    refreshing = task
    onRefreshJoined()
    return await task.value
  }

  private func refresh(
    _ grant: Grant, clientID: String
  ) async -> Result<NotionToken, NoteSendFailure> {
    defer { refreshing = nil }
    let request = NotionAuth.tokenRequest([
      ("grant_type", "refresh_token"), ("refresh_token", grant.refreshToken.value),
      ("client_id", clientID),
    ])
    var answer = await ask(request)
    // Notion takes the same token one more time, so a lost reply does not end the sign-in.
    if case .lost = answer { answer = await ask(request) }

    // The user may have signed out, or in again, while Notion answered.
    guard var record = saved, let current = record.grant else { return .failure(.signInNeeded) }
    guard current.id == grant.id else { return .failure(.serverUnavailable) }

    switch answer {
    case .tokens(let reply):
      var renewed = current
      renewed.accessToken = NotionSecret(reply.access_token)
      renewed.expiresAt = now().addingTimeInterval(reply.lifetime)
      if let next = reply.refresh_token { renewed.refreshToken = NotionSecret(next) }
      record.grant = renewed
      guard keep(record) else { return .failure(.signInUnreadable) }
      return .success(NotionToken(secret: renewed.accessToken, grant: renewed.id))
    case .ended:
      record.grant = nil
      record.endedWorkspace = current.workspace
      _ = keep(record)
      return .failure(.signInNeeded)
    case .failed(let reason), .lost(let reason):
      return .failure(reason)
    }
  }

  private func ask(_ request: URLRequest) async -> Answer {
    let data: Data
    let status: Int
    do {
      let (body, response) = try await http(request)
      data = body
      status = (response as? HTTPURLResponse)?.statusCode ?? 0
    } catch {
      switch NotionFailure(noReply: error) {
      case .noAnswer(let reason): return .lost(reason)
      case let failure: return .failed(failure.reason)
      }
    }
    switch status {
    case 200:
      return (try? JSONDecoder().decode(TokenReply.self, from: data)).map(Answer.tokens)
        ?? .lost(.serverUnavailable)
    case 400, 401:
      // Any other refusal keeps the tokens: it may be our fault and not the end of the sign-in.
      return NotionAuth.errorCode(in: data) == "invalid_grant" ? .ended : .failed(.signInNeeded)
    default: return .failed(.serverUnavailable)
    }
  }

  // MARK: - Store

  private func load() throws(NoteSendFailure) -> Record {
    if let unsaved { try save(unsaved) }
    if let saved { return saved }
    let record: Record
    do {
      record = try store.read().map { try JSONDecoder().decode(Record.self, from: $0) } ?? Record()
    } catch {
      throw .signInUnreadable
    }
    saved = record
    return record
  }

  private func save(_ record: Record) throws(NoteSendFailure) {
    do {
      try store.write(try JSONEncoder().encode(record))
    } catch {
      throw .signInUnreadable
    }
    saved = record
    unsaved = nil
  }

  /// For what cannot be asked for again: when the store refuses it, it waits here.
  private func keep(_ record: Record) -> Bool {
    do throws(NoteSendFailure) {
      try save(record)
      return true
    } catch {
      unsaved = record
      return false
    }
  }

  // MARK: - Messages

  private struct TokenReply: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Double?
    let workspace_id: String?
    let workspace_name: String?

    /// An hour when Notion does not say.
    var lifetime: TimeInterval { expires_in ?? 3_600 }
  }
}
