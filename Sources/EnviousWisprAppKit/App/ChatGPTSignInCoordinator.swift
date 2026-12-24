import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Observation

/// #5394: one browser sign-in at a time, from the button press to a saved session. The session
/// store decides whether the answer is genuine; this owns the wait, the browser and what
/// Settings shows meanwhile.
@MainActor @Observable
final class ChatGPTSignInCoordinator {
  enum Phase: Equatable {
    case idle
    case waitingForBrowser
    case finishing
    /// The sign-in did not finish; "Try again" starts over.
    case failed
  }

  enum Purpose {
    /// "Continue with ChatGPT" and "Sign in again".
    case signIn
    case useAnotherAccount
    case turnOnPlanUse
  }

  /// The `outcome` values of `chatgpt.sign_in_completed`.
  enum Outcome: String {
    case signedIn = "signed_in"
    case planUseOff = "plan_use_off"
    case cancelled
    case notFinished = "not_finished"
    case exchangeFailed = "exchange_failed"
    case identityRefused = "id_token_invalid"
    case accountMismatch = "account_mismatch"
  }

  struct Dependencies {
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Brings the window forward, on the page that started the sign-in, once it is done.
    var showSettings: @MainActor () -> Void
    var hostID: @MainActor () -> String = ChatGPTSignInCoordinator.savedHostID
    var timeout: Duration = .seconds(600)
    var report: @MainActor (Outcome, _ kind: String, _ seconds: Double) -> Void = {
      TelemetryService.shared.chatGPTSignInCompleted(
        outcome: $0.rawValue, kind: $1, durationSeconds: $2)
    }
    var reportSignOut: @MainActor (ChatGPTRevocation) -> Void = {
      TelemetryService.shared.chatGPTSignedOut(cause: "user", revocation: $0.rawValue)
    }
  }

  let account: ChatGPTAccountStatus
  private(set) var phase: Phase = .idle
  /// OpenAI did not confirm the last sign-out, so Settings says where to disconnect by hand.
  private(set) var revocationUnconfirmed = false

  @ObservationIgnored private let store: ChatGPTSessionStore
  @ObservationIgnored private let dependencies: Dependencies
  @ObservationIgnored private var running: Task<Void, Never>?
  @ObservationIgnored private var attempt = 0
  @ObservationIgnored private var page: URL?
  @ObservationIgnored private var startedAt = ContinuousClock.now
  @ObservationIgnored private var kind = "new"
  @ObservationIgnored private var purpose = Purpose.signIn
  /// A sign-in with the saved registration did not finish. OpenAI may no longer know that
  /// registration (the person disconnected the app there), or the person chose another account,
  /// which needs its own registration. So the next try asks for a new one.
  @ObservationIgnored private var savedRegistrationFailed = false

  init(
    account: ChatGPTAccountStatus, store: ChatGPTSessionStore = .shared,
    dependencies: Dependencies
  ) {
    self.account = account
    self.store = store
    self.dependencies = dependencies
  }

  var isBusy: Bool { phase == .waitingForBrowser || phase == .finishing }

  func start(_ purpose: Purpose) {
    guard !isBusy else { return }
    attempt += 1
    let current = attempt
    self.purpose = purpose
    phase = .waitingForBrowser
    page = nil
    kind = "new"
    revocationUnconfirmed = false
    startedAt = .now
    running = Task { [weak self] in
      guard let self else { return }
      let outcome = await self.run(purpose, attempt: current)
      self.finish(outcome, attempt: current)
    }
  }

  /// "Try again": the same request that did not finish.
  func retry() { start(purpose) }

  func openBrowserAgain() {
    guard phase == .waitingForBrowser, let page else { return }
    dependencies.openURL(page)
  }

  /// Only the wait for the browser can be cancelled; after that the answer is already here.
  func cancel() {
    guard phase == .waitingForBrowser else { return }
    let current = attempt
    running?.cancel()
    finish(.cancelled, attempt: current)
  }

  /// False while a sign-in is being saved: it would undo the sign-out a moment later.
  @discardableResult
  func signOut() async -> Bool {
    guard phase != .finishing else { return false }
    cancel()
    if phase == .failed { phase = .idle }
    let current = attempt
    let result = await store.signOut()
    // A sign-in that started meanwhile is what Settings shows now.
    if attempt == current { revocationUnconfirmed = result == .unconfirmed }
    dependencies.reportSignOut(result)
    return true
  }

  /// "Try plan again" after a usage limit: the next polish asks the plan once more.
  func tryPlanAgain() async { await store.clearBlock() }

  private func run(_ purpose: Purpose, attempt current: Int) async -> Outcome {
    if case .useAnotherAccount = purpose {
      let result = await store.signOut()
      if result != .notAttempted { dependencies.reportSignOut(result) }
    }
    let attemptKind = await attemptKind(for: purpose)
    guard attempt == current else { return .cancelled }
    if case .reauthorize = attemptKind { kind = "reauth" }

    let listener = LoopbackListener<ChatGPTCallbackVerdict>(
      callbackPath: ChatGPTAuth.callbackPath, queueLabel: "com.enviouswispr.chatgpt-sign-in"
    ) { verdict in
      switch verdict {
      case .exchange: LoopbackPageText.finished
      case .failed: LoopbackPageText.notFinished
      case .ignore: nil
      }
    }
    defer { listener.stop() }
    guard let redirectURI = try? await listener.start(),
      let state = try? oauthRandomToken(), let nonce = try? oauthRandomToken(),
      let pkce = try? OAuthPKCE.make()
    else { return .notFinished }
    let request = ChatGPTAuthorizationAttempt(
      kind: attemptKind, state: state, nonce: nonce, pkce: pkce, redirectURI: redirectURI,
      hostID: dependencies.hostID())
    guard !Task.isCancelled, attempt == current else { return .cancelled }
    page = request.authorizeURL
    dependencies.openURL(request.authorizeURL)

    let timeout = Task { [timeout = dependencies.timeout] in
      try await Task.sleep(for: timeout)
      listener.stop()
    }
    defer { timeout.cancel() }
    guard
      case .exchange(let code, let clientID)? = await listener.answer(
        evaluate: { request.evaluate(queryItems: $0) })
    else { return .notFinished }
    guard !Task.isCancelled, attempt == current else { return .cancelled }
    phase = .finishing
    do {
      let planUse = try await store.completeSignIn(
        attempt: request, code: code, clientID: clientID)
      return planUse ? .signedIn : .planUseOff
    } catch {
      switch error {
      case .exchangeFailed, .storageUnreadable: return .exchangeFailed
      case .identityRefused: return .identityRefused
      case .accountMismatch: return .accountMismatch
      }
    }
  }

  private func attemptKind(for purpose: Purpose) async -> ChatGPTAttemptKind {
    switch purpose {
    case .useAnotherAccount: return .newRegistration
    case .signIn, .turnOnPlanUse:
      guard !savedRegistrationFailed, let saved = await store.savedAccount() else {
        return .newRegistration
      }
      var forceConsent = false
      if case .turnOnPlanUse = purpose { forceConsent = true }
      return .reauthorize(
        clientID: saved.clientID, sub: saved.sub, loginHint: saved.email,
        forceConsent: forceConsent)
    }
  }

  /// The first outcome of an attempt counts; a cancelled one's late answer does not.
  private func finish(_ outcome: Outcome, attempt current: Int) {
    guard attempt == current, isBusy else { return }
    let elapsed = startedAt.duration(to: .now).components
    dependencies.report(outcome, kind, Double(elapsed.seconds))
    switch outcome {
    case .signedIn, .planUseOff:
      savedRegistrationFailed = false
      phase = .idle
      dependencies.showSettings()
    case .cancelled, .notFinished, .exchangeFailed, .identityRefused, .accountMismatch:
      // "Turn on plan use" is about the account in use, so its next try never asks for another.
      savedRegistrationFailed = purpose == .signIn && kind == "reauth"
      phase = outcome == .cancelled ? .idle : .failed
    }
  }

  /// OpenAI asks each Mac to name itself with one random id that stays the same.
  private static func savedHostID() -> String {
    let key = "chatGPTAgentHostID"
    if let saved = UserDefaults.standard.string(forKey: key) { return saved }
    let made = "urn:uuid:\(UUID().uuidString.lowercased())"
    UserDefaults.standard.set(made, forKey: key)
    return made
  }
}
