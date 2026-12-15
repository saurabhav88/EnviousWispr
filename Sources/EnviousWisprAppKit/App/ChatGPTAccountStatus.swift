import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Observation

/// #5394: the ChatGPT plan half of OpenAI's setup facts. Present only while the OpenAI card is on
/// "ChatGPT plan"; the API key facts never mix with it.
struct ChatGPTPlanFact: Equatable {
  /// `.present` only for a session that may use the plan: without that permission every request
  /// is refused, so to the setup policies it is the same as no sign-in.
  let session: SavedKeyState
  let signedOutByServer: Bool
  /// Which sign-in this is. Never equal to an API key revision, so an answer about one
  /// credential can never be read as an answer about the other.
  let revision: UInt64
}

/// #5394: whether a screen that uses OpenAI on the plan has a model to polish with.
enum ChatGPTModelChoice: Equatable {
  case chosen
  /// The plan's list is on its way and fills the empty choice.
  case asking
  /// The list did not arrive, so there is nothing to polish with yet.
  case missing
}

/// #5394: what Settings, the setup warnings and the import gate know about the ChatGPT account.
/// The session store owns the tokens; this is its main-actor picture, and it never holds one.
@MainActor @Observable
final class ChatGPTAccountStatus {
  private static let revisionBase: UInt64 = 1 << 63

  private(set) var session: ChatGPTSessionStatus = .unknown
  private(set) var revision = ChatGPTAccountStatus.revisionBase
  /// The models the plan offers, in the plan's order; empty until the first answer.
  private(set) var models: [LLMModelInfo] = []
  private var modelRequests = 0
  var isRefreshingModels: Bool { modelRequests > 0 }

  /// Told synchronously after every change, as `SavedKeyPresence.onChange` is.
  @ObservationIgnored var onChange: (@MainActor () -> Void)?
  @ObservationIgnored private let settings: SettingsManager
  @ObservationIgnored private let signedOutByServer: @MainActor () -> Void
  @ObservationIgnored private let fetchModels: @MainActor () async throws -> [LLMModelInfo]
  @ObservationIgnored private var updates: Task<Void, Never>?

  init(
    settings: SettingsManager,
    fetchModels: @escaping @MainActor () async throws -> [LLMModelInfo],
    signedOutByServer: @escaping @MainActor () -> Void = {
      TelemetryService.shared.chatGPTSignedOut(cause: "server", revocation: "not_attempted")
    }
  ) {
    self.settings = settings
    self.fetchModels = fetchModels
    self.signedOutByServer = signedOutByServer
  }

  func follow(_ store: ChatGPTSessionStore) {
    updates?.cancel()
    updates = Task { [weak self] in
      for await status in await store.statusUpdates() {
        guard let self else { return }
        self.apply(status)
      }
    }
  }

  func apply(_ new: ChatGPTSessionStatus) {
    let old = session
    guard new != old else { return }
    if startsAnotherSession(old, new) {
      revision &+= 1
      models = []
    }
    session = new
    if case .signedIn = old, case .signedOutByServer = new { signedOutByServer() }
    onChange?()
    if models.isEmpty { Task { await refreshModels() } }
  }

  /// Asks the plan for its models. Each screen that uses OpenAI and has no model yet starts on the
  /// default; a model the person already chose is never replaced.
  func refreshModels() async {
    guard settings.openAIAuthMode == .chatGPTPlan, case .signedIn(_, true, _) = session else {
      return
    }
    fillEmptyChoices()
    let asked = revision
    modelRequests += 1
    defer { modelRequests -= 1 }
    guard let answer = try? await fetchModels(), !answer.isEmpty else { return }
    // The person may have changed the account or gone back to "API key" while the list loaded.
    guard asked == revision, settings.openAIAuthMode == .chatGPTPlan,
      case .signedIn(_, true, _) = session
    else { return }
    models = answer
    fillEmptyChoices()
  }

  private func fillEmptyChoices() {
    guard let model = ChatGPTPlanModels.defaultModel(in: models) else { return }
    settings.isApplyingSystemWrite = true
    defer { settings.isApplyingSystemWrite = false }
    // Dictation is first, so files that follow dictation already have its model and keep following.
    for surface in [ProviderSetupSurface.dictation, .fileImport, .meetingSummary]
    where modelChoice(on: surface) != .chosen {
      PolishSettings.setCloudModel(model, on: surface, in: settings)
    }
  }

  /// `.chosen` also for a screen that does not use OpenAI: the plan owes it no model.
  func modelChoice(on surface: ProviderSetupSurface) -> ChatGPTModelChoice {
    guard settings.openAIAuthMode == .chatGPTPlan,
      PolishSettings.provider(on: surface, in: settings) == .openAI,
      PolishSettings.cloudModel(on: surface, in: settings).isEmpty
    else { return .chosen }
    return isRefreshingModels ? .asking : .missing
  }

  /// The fact the setup policies read, or nil while the card is on "API key".
  var planFact: ChatGPTPlanFact? {
    guard settings.openAIAuthMode == .chatGPTPlan else { return nil }
    let state: SavedKeyState
    var endedByServer = false
    switch session {
    case .unknown: state = .unknown
    case .signedOut: state = .absent
    case .signedOutByServer:
      state = .absent
      endedByServer = true
    case .signedIn(_, let planUse, _): state = planUse ? .present : .absent
    }
    return ChatGPTPlanFact(session: state, signedOutByServer: endedByServer, revision: revision)
  }

  /// A sign-in or a sign-out is a new credential. The server ending the session is an answer
  /// about the SAME one, as a rejected API key is, so the take that met it still counts.
  private func startsAnotherSession(
    _ old: ChatGPTSessionStatus, _ new: ChatGPTSessionStatus
  ) -> Bool {
    switch (old, new) {
    case (.unknown, _), (_, .unknown), (_, .signedOutByServer): return false
    case (.signedIn(let oldEmail, let oldPlanUse, _), .signedIn(let email, let planUse, _)):
      return oldEmail != email || oldPlanUse != planUse
    case (_, .signedIn), (_, .signedOut): return true
    }
  }
}
