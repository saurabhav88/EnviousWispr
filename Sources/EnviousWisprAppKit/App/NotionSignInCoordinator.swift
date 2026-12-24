import AppKit
import EnviousWisprCore
import EnviousWisprNoteApps
import Observation

/// One browser sign-in to Notion at a time, from the button press to a saved sign-in (#5652).
/// `NotionSession` holds the tokens; this owns the wait, the browser and what the settings show
/// meanwhile.
@MainActor @Observable
final class NotionSignInCoordinator {
  enum Phase: Equatable {
    case idle
    case waitingForBrowser
    case finishing
    case signedIn(NotionWorkspace)
    /// Notion's page answered no.
    case notAllowed
    /// `signInNeeded` stands for every sign-in that ended without an answer we can use.
    case failed(NoteSendFailure)
  }

  struct Dependencies {
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Brings the window forward, on the page that started the sign-in, once it is done.
    var showSettings: @MainActor () -> Void
    /// Runs after each sign-in, so that the notes that waited for it can go.
    var signedIn: @MainActor (NotionWorkspace) -> Void = { _ in }
    var timeLimit: Duration = .seconds(600)
  }

  private(set) var phase: Phase = .idle
  /// Notion did not confirm a sign-out, so the user can remove the connection there. True until
  /// the next sign-in starts.
  private(set) var signOutUnconfirmed = false

  @ObservationIgnored private let session: NotionSession
  @ObservationIgnored private let http: NotionHTTP
  @ObservationIgnored private let dependencies: Dependencies
  @ObservationIgnored private var running: Task<Void, Never>?
  @ObservationIgnored private var attempt = 0
  @ObservationIgnored private var page: URL?
  /// What to show after this sign-in. Nil: the settings.
  @ObservationIgnored private var showsWhenDone: (@MainActor () -> Void)?
  /// Our registration from a sign-in that is not finished. A finished one is in the session.
  @ObservationIgnored private var newClientID: String?
  /// The registration that Notion did not know. It is replaced one time only.
  @ObservationIgnored private var unknownClientID: String?

  init(session: NotionSession, http: @escaping NotionHTTP, dependencies: Dependencies) {
    self.session = session
    self.http = http
    self.dependencies = dependencies
  }

  var isBusy: Bool { phase == .waitingForBrowser || phase == .finishing }

  /// `showing` brings back the window that asked for the sign-in. Nil: the settings.
  func start(showing: (@MainActor () -> Void)? = nil) {
    begin(signingOutFirst: false, showing: showing)
  }

  /// Signs out here and at Notion, then opens Notion's page again.
  func useAnotherWorkspace() { begin(signingOutFirst: true, showing: nil) }

  func openBrowserAgain() {
    guard phase == .waitingForBrowser, let page else { return }
    dependencies.openURL(page)
  }

  /// Only the wait for the browser can be cancelled; after that the answer is already here.
  func cancel() {
    guard phase == .waitingForBrowser else { return }
    running?.cancel()
    finish(.idle, attempt: attempt)
  }

  func signOut() async {
    // A sign-in that is being saved would undo the sign-out a moment later.
    guard phase != .finishing else { return }
    cancel()
    let current = attempt
    do throws(NoteSendFailure) {
      let isConfirmed = try await session.signOut()
      // A sign-in that started meanwhile is what the settings show now.
      guard attempt == current else { return }
      if !isConfirmed { signOutUnconfirmed = true }
      phase = .idle
    } catch {
      guard attempt == current else { return }
      phase = .failed(error)
    }
  }

  // MARK: - One attempt

  private func begin(signingOutFirst: Bool, showing: (@MainActor () -> Void)?) {
    guard !isBusy else { return }
    showsWhenDone = showing
    attempt += 1
    let current = attempt
    phase = .waitingForBrowser
    page = nil
    signOutUnconfirmed = false
    running = Task { [weak self] in
      guard let self else { return }
      let end: Phase
      do throws(NoteSendFailure) {
        end = try await self.run(signingOutFirst: signingOutFirst, attempt: current)
      } catch {
        end = .failed(error)
      }
      self.finish(end, attempt: current)
    }
  }

  /// `finish` drops what a cancelled attempt returns, so `.idle` here changes nothing.
  private func run(
    signingOutFirst: Bool, attempt current: Int
  ) async throws(NoteSendFailure) -> Phase {
    if signingOutFirst {
      let isConfirmed = try await session.signOut()
      // Cancel stops the new sign-in and not this sign-out, so Notion's no is shown after a
      // Cancel too, until the next sign-in starts.
      if !isConfirmed, attempt == current { signOutUnconfirmed = true }
      guard isWaiting(current) else { return .idle }
    }

    let listener = LoopbackListener<NotionCallbackVerdict>(
      callbackPath: NotionSignInRequest.callbackPath,
      queueLabel: "com.enviouswispr.notion-sign-in"
    ) { verdict in
      switch verdict {
      case .exchange: LoopbackPageText.finished
      case .notAllowed, .failed: LoopbackPageText.notFinished
      case .ignore: nil
      }
    }
    defer { listener.stop() }
    guard let redirectURI = try? await listener.start() else { throw .signInNeeded }
    let clientID = try await clientID(redirectURI: redirectURI, attempt: current)
    guard isWaiting(current) else { return .idle }
    guard
      let request = try? NotionSignInRequest(clientID: clientID, redirectURI: redirectURI)
    else { throw .signInNeeded }
    page = request.authorizeURL
    dependencies.openURL(request.authorizeURL)

    let timeLimit = Task { [timeLimit = dependencies.timeLimit] in
      try await Task.sleep(for: timeLimit)
      listener.stop()
    }
    defer { timeLimit.cancel() }
    let verdict = await listener.answer(evaluate: { request.evaluate(queryItems: $0) })
    guard isWaiting(current) else { return .idle }
    switch verdict {
    case .exchange(let code):
      phase = .finishing
      return try await save(code: code, of: request)
    case .notAllowed: return .notAllowed
    case .failed(let reason): throw reason
    case .ignore, nil: throw .signInNeeded
    }
  }

  private func save(
    code: String, of request: NotionSignInRequest
  ) async throws(NoteSendFailure) -> Phase {
    switch await request.exchange(code: code, http: http) {
    case .tokenReply(let reply):
      try await session.signIn(clientID: request.clientID, tokenReply: reply)
    case .unknownClient:
      if unknownClientID == nil {
        unknownClientID = request.clientID
        newClientID = nil
      }
      throw .signInNeeded
    case .failed(let reason): throw reason
    }
    newClientID = nil
    unknownClientID = nil
    guard case .signedIn(let workspace, _) = await session.status() else { throw .signInNeeded }
    return .signedIn(workspace)
  }

  /// The registration of an earlier sign-in, or a new one when there is none that Notion knows.
  private func clientID(
    redirectURI: String, attempt current: Int
  ) async throws(NoteSendFailure) -> String {
    if let newClientID { return newClientID }
    if let saved = try await session.clientID(), saved != unknownClientID { return saved }
    let made = try await NotionSignInRequest.register(redirectURI: redirectURI, http: http)
    if isWaiting(current) { newClientID = made }
    return made
  }

  private func isWaiting(_ current: Int) -> Bool {
    attempt == current && phase == .waitingForBrowser
  }

  /// The first end of an attempt counts; a cancelled one's late answer does not.
  private func finish(_ end: Phase, attempt current: Int) {
    guard attempt == current, isBusy else { return }
    phase = end
    Task {
      await AppLogger.shared.log(
        "Notion sign-in: \(end.logWord)", level: .info, category: "Meetings")
    }
    if case .signedIn(let workspace) = end {
      dependencies.signedIn(workspace)
      (showsWhenDone ?? dependencies.showSettings)()
    }
    showsWhenDone = nil
  }
}

extension NotionSignInCoordinator.Phase {
  /// Closed words only: never the name of the workspace.
  fileprivate var logWord: String {
    switch self {
    case .idle: "cancelled"
    case .waitingForBrowser: "waiting"
    case .finishing: "finishing"
    case .signedIn: "signed in"
    case .notAllowed: "not allowed"
    case .failed(let reason): "failed \(reason.rawValue)"
    }
  }
}
