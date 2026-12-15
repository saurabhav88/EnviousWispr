import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM
@testable import EnviousWisprServices

/// A signed-out ChatGPT account for views that only render: no browser, no network, no saved session.
@MainActor
func chatGPTForRendering(_ settings: SettingsManager) -> ChatGPTSignInCoordinator {
  let account = ChatGPTAccountStatus(
    settings: settings, fetchModels: { [] }, signedOutByServer: {})
  account.apply(.signedOut(returning: nil))
  return ChatGPTSignInCoordinator(
    account: account, store: ChatGPTSessionStore(storage: MemoryChatGPTStorage()),
    dependencies: .init(
      openURL: { _ in }, showSettings: {}, report: { _, _, _ in }, reportSignOut: { _ in }))
}

/// #5394: the browser half of "Continue with ChatGPT", over a real local address with a scripted
/// browser. When it is wrong, the person approves in the browser and the app never notices, or a
/// second press opens a second sign-in.
@MainActor
@Suite("ChatGPT sign-in coordinator (#5394)", .tags(.productOutcome))
struct ChatGPTSignInCoordinatorTests {
  @MainActor
  private final class World {
    var opened: [URL] = []
    var reports: [String] = []
    var shown = 0
    var onOpen: ((URL) -> Void)?
    let settings: SettingsManager
    var coordinator: ChatGPTSignInCoordinator!

    init(timeout: Duration = .seconds(600)) throws {
      settings = SettingsManager(
        defaults: try #require(TestDefaults.suite("chatgpt-sign-in-\(UUID().uuidString)")))
      coordinator = ChatGPTSignInCoordinator(
        account: ChatGPTAccountStatus(
          settings: settings, fetchModels: { [] }, signedOutByServer: {}),
        // OpenAI refuses every code, so a callback that arrives ends as `exchange_failed`.
        store: ChatGPTSessionStore(
          storage: MemoryChatGPTStorage(),
          send: { _ in (Data(#"{"error":"invalid_grant"}"#.utf8), chatGPTReply(400)) }),
        dependencies: .init(
          openURL: { [unowned self] in
            opened.append($0)
            onOpen?($0)
          },
          showSettings: { [unowned self] in shown += 1 }, hostID: { "host" }, timeout: timeout,
          report: { [unowned self] outcome, kind, _ in
            reports.append("\(outcome.rawValue) \(kind)")
          }, reportSignOut: { _ in }))
    }
  }

  private static func callback(_ page: URL, _ extra: [URLQueryItem], state: String? = nil) throws
    -> URL
  {
    let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    let redirect = try #require(value("redirect_uri"))
    var answer = try #require(URLComponents(string: redirect))
    answer.queryItems = [.init(name: "state", value: state ?? value("state"))] + extra
    return try #require(answer.url)
  }

  private static func get(_ url: URL) async throws -> Int? {
    let (_, response) = try await URLSession(configuration: .ephemeral).data(from: url)
    return (response as? HTTPURLResponse)?.statusCode
  }

  private static func wait(_ world: World, until done: (World) -> Bool) async {
    while !done(world) { await Task.yield() }
  }

  @Test("the browser's answer is taken once; strangers' requests are not", .timeLimit(.minutes(1)))
  func answer() async throws {
    let world = try World()
    world.coordinator.start(.signIn)
    await Self.wait(world) { !$0.opened.isEmpty }
    world.coordinator.start(.signIn)
    let page = try #require(world.opened.first)
    let issued = [
      URLQueryItem(name: "code", value: "c"), URLQueryItem(name: "client_id", value: "client-9"),
    ]
    let good = try Self.callback(page, issued)
    #expect(good.host() == "127.0.0.1")
    let other = try #require(URL(string: "/other", relativeTo: good))
    #expect(try await Self.get(other) == 404)
    #expect(try await Self.get(try Self.callback(page, issued, state: "wrong")) == 404)
    #expect(world.coordinator.phase == .waitingForBrowser)

    #expect(try await Self.get(good) == 200)
    await Self.wait(world) { !$0.coordinator.isBusy }
    #expect(world.coordinator.phase == .failed)
    #expect(world.reports == ["exchange_failed new"])
    #expect(world.opened.count == 1)
    #expect(world.shown == 0)
  }

  @Test("No in the browser, and no answer at all, both end as not finished", .timeLimit(.minutes(1)))
  func notFinished() async throws {
    let refused = try World()
    refused.coordinator.start(.signIn)
    await Self.wait(refused) { !$0.opened.isEmpty }
    let denial = try Self.callback(
      try #require(refused.opened.first), [.init(name: "error", value: "access_denied")])
    _ = try await Self.get(denial)
    await Self.wait(refused) { !$0.coordinator.isBusy }
    #expect(refused.reports == ["not_finished new"])

    let silent = try World(timeout: .zero)
    silent.coordinator.start(.signIn)
    await Self.wait(silent) { !$0.coordinator.isBusy }
    #expect(silent.coordinator.phase == .failed)
    #expect(silent.reports == ["not_finished new"])
  }

  @Test(
    "Try again after a failed sign-in opens the browser again, at a new address",
    .timeLimit(.minutes(1)))
  func tryAgain() async throws {
    let world = try World()
    world.coordinator.start(.signIn)
    await Self.wait(world) { !$0.opened.isEmpty }
    let first = try #require(world.opened.first)
    _ = try await Self.get(try Self.callback(first, [.init(name: "error", value: "access_denied")]))
    await Self.wait(world) { !$0.coordinator.isBusy }
    #expect(world.coordinator.phase == .failed)

    world.coordinator.retry()
    #expect(world.coordinator.phase == .waitingForBrowser)
    await Self.wait(world) { $0.opened.count == 2 }
    #expect(world.opened.last != first)
    world.coordinator.cancel()
    #expect(world.reports == ["not_finished new", "cancelled new"])
  }

  @Test("signing out after a failed sign-in clears the failure", .timeLimit(.minutes(1)))
  func signOutAfterFailure() async throws {
    let world = try World(timeout: .zero)
    world.coordinator.start(.signIn)
    await Self.wait(world) { !$0.coordinator.isBusy }
    #expect(world.coordinator.phase == .failed)
    #expect(await world.coordinator.signOut())
    #expect(world.coordinator.phase == .idle)
  }

  @Test("signing out while the browser is open ends that sign-in", .timeLimit(.minutes(1)))
  func signOutWhileWaiting() async throws {
    let world = try World()
    world.coordinator.start(.signIn)
    await Self.wait(world) { !$0.opened.isEmpty }
    #expect(await world.coordinator.signOut())
    #expect(world.coordinator.phase == .idle)
    #expect(world.reports == ["cancelled new"])
  }

  @Test("Cancel goes back at once, closes the address, and lets a new try start")
  func cancel() async throws {
    let world = try World()
    world.coordinator.start(.signIn)
    await Self.wait(world) { !$0.opened.isEmpty }
    world.coordinator.openBrowserAgain()
    #expect(world.opened.count == 2)
    #expect(world.opened.first == world.opened.last)
    world.coordinator.cancel()
    #expect(world.coordinator.phase == .idle)
    world.coordinator.start(.signIn)
    await Self.wait(world) { $0.opened.count == 3 }
    #expect(world.coordinator.phase == .waitingForBrowser)
    world.coordinator.cancel()
    #expect(world.reports == ["cancelled new", "cancelled new"])
  }
}

/// #5394: what Settings, the warnings and the import gate learn about the account.
@MainActor
@Suite("ChatGPT account status (#5394)", .tags(.productOutcome))
struct ChatGPTAccountStatusTests {
  private static func settings(_ values: [String: Any] = [:]) throws -> SettingsManager {
    let defaults = try #require(TestDefaults.suite("chatgpt-account-\(UUID().uuidString)"))
    for (key, value) in values { defaults.set(value, forKey: key) }
    return SettingsManager(defaults: defaults)
  }

  @Test("any install used before stays on its API key; a saved choice is kept")
  func firstMode() throws {
    #expect(try Self.settings().openAIAuthMode == .chatGPTPlan)
    for key in [
      "llmProvider", "lastLLMProvider", "onboardingState", "hasCompletedOnboarding",
      "ew.onboarding.everCompleted",
    ] {
      #expect(try Self.settings([key: "x"]).openAIAuthMode == .apiKey, "\(key)")
    }
    #expect(
      try Self.settings(["llmProvider": "openAI", "openAIAuthMode": "chatgpt_plan"]).openAIAuthMode
        == .chatGPTPlan)
  }

  private static let signedIn = ChatGPTSessionStatus.signedIn(
    email: "a@example.com", planUse: true, block: nil)
  private static let account = ChatGPTReturningAccount(
    sub: "s", clientID: "c", email: "a@example.com")

  @Test("the fact follows the session, only in plan mode; OpenAI ending it is reported once")
  func fact() throws {
    let settings = try Self.settings(["openAIAuthMode": "chatgpt_plan"])
    var endings = 0
    let status = ChatGPTAccountStatus(
      settings: settings, fetchModels: { [] }, signedOutByServer: { endings += 1 })
    #expect(status.planFact?.session == .unknown)
    status.apply(.signedOut(returning: nil))
    #expect(status.planFact?.session == .absent)
    status.apply(Self.signedIn)
    let revision = try #require(status.planFact).revision
    #expect(status.planFact?.session == .present)
    // Signed in without plan use: every plan request is refused, so it is not ready.
    let noPlan = ChatGPTAccountStatus(
      settings: settings, fetchModels: { [] }, signedOutByServer: {})
    noPlan.apply(.signedIn(email: "a@example.com", planUse: false, block: nil))
    #expect(noPlan.planFact?.session == .absent)
    status.apply(.signedOutByServer(Self.account))
    status.apply(.signedOutByServer(Self.account))
    #expect(endings == 1)
    let ended = try #require(status.planFact)
    #expect(ended == ChatGPTPlanFact(session: .absent, signedOutByServer: true, revision: revision))
    settings.openAIAuthMode = .apiKey
    #expect(status.planFact == nil)
  }

  @Test("a model list that arrives after the person went back to API key changes nothing")
  func lateModels() async throws {
    let settings = try Self.settings(["openAIAuthMode": "chatgpt_plan"])
    settings.llmProvider = .openAI
    let status = ChatGPTAccountStatus(
      settings: settings,
      fetchModels: {
        settings.openAIAuthMode = .apiKey
        return ChatGPTPlanModels.models(
          from: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list"}]}"#.utf8), list: nil)
      }, signedOutByServer: {})
    status.apply(Self.signedIn)
    await status.refreshModels()
    #expect(status.models.isEmpty)
    #expect(settings.llmModel.isEmpty)
  }

  @Test("the plan's default model fills an empty choice and never replaces a chosen one")
  func defaultModel() async throws {
    let offered = ChatGPTPlanModels.models(
      from: Data(
        #"{"models":[{"slug":"gpt-6-luna","display_name":"Luna","visibility":"list"}]}"#.utf8),
      list: nil)
    for (chosen, expected) in [("", "gpt-6-luna"), ("gpt-6-sol", "gpt-6-sol")] {
      let settings = try Self.settings(["openAIAuthMode": "chatgpt_plan"])
      settings.llmProvider = .openAI
      settings.llmModel = chosen
      let status = ChatGPTAccountStatus(
        settings: settings, fetchModels: { offered }, signedOutByServer: {})
      status.apply(Self.signedIn)
      await status.refreshModels()
      #expect(status.models.map(\.id) == ["gpt-6-luna"])
      #expect(settings.llmModel == expected)
    }
  }

  @Test("a screen knows its model is coming, missing or chosen; a later list fills it")
  func modelChoice() async throws {
    struct Offline: Error {}
    let settings = try Self.settings(["openAIAuthMode": "chatgpt_plan"])
    settings.llmProvider = .appleIntelligence
    settings.fileImportLLMProvider = .openAI
    settings.fileImportLLMModel = ""
    var online = false
    var whileAsking: ChatGPTModelChoice?
    var status: ChatGPTAccountStatus!
    status = ChatGPTAccountStatus(
      settings: settings,
      fetchModels: {
        whileAsking = status.modelChoice(on: .fileImport)
        guard online else { throw Offline() }
        return ChatGPTPlanModels.models(
          from: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list"}]}"#.utf8), list: nil)
      }, signedOutByServer: {})
    status.apply(Self.signedIn)
    await status.refreshModels()
    while status.isRefreshingModels { await Task.yield() }
    #expect(whileAsking == .asking)
    #expect(status.modelChoice(on: .fileImport) == .missing)
    #expect(status.modelChoice(on: .dictation) == .chosen)
    online = true
    await status.refreshModels()
    #expect(status.modelChoice(on: .fileImport) == .chosen)
    // A screen that starts to use OpenAI later is filled from the list already here.
    online = false
    settings.meetingSummaryLLMProvider = .openAI
    settings.meetingSummaryLLMModel = ""
    await status.refreshModels()
    #expect(settings.meetingSummaryLLMModel == "gpt-6-luna")
  }

  @Test("files and summaries on OpenAI get the default model too; files that follow still follow")
  func defaultModelElsewhere() async throws {
    let offered = ChatGPTPlanModels.models(
      from: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list"}]}"#.utf8), list: nil)
    func refreshed(_ choose: (SettingsManager) -> Void) async throws -> SettingsManager {
      let settings = try Self.settings(["openAIAuthMode": "chatgpt_plan"])
      choose(settings)
      let status = ChatGPTAccountStatus(
        settings: settings, fetchModels: { offered }, signedOutByServer: {})
      status.apply(Self.signedIn)
      await status.refreshModels()
      return settings
    }
    let own = try await refreshed {
      $0.llmProvider = .appleIntelligence
      $0.fileImportLLMProvider = .openAI
      $0.fileImportLLMModel = ""
      $0.meetingSummaryLLMProvider = .openAI
      $0.meetingSummaryLLMModel = ""
    }
    #expect(own.fileImportLLMModel == "gpt-6-luna")
    #expect(own.meetingSummaryLLMModel == "gpt-6-luna")
    #expect(own.llmProvider == .appleIntelligence)
    let chosen = try await refreshed {
      $0.fileImportLLMProvider = .openAI
      $0.fileImportLLMModel = "gpt-6-sol"
      $0.meetingSummaryLLMProvider = .openAI
      $0.meetingSummaryLLMModel = "gpt-6-sol"
    }
    #expect(chosen.fileImportLLMModel == "gpt-6-sol")
    #expect(chosen.meetingSummaryLLMModel == "gpt-6-sol")
    let following = try await refreshed { $0.llmProvider = .openAI }
    #expect(following.llmModel == "gpt-6-luna")
    #expect(following.fileImportLLMProvider == nil)
  }
}

/// #5394: the one decision behind the OpenAI card and its status chip on "ChatGPT plan". When it is
/// wrong, the card asks a signed-in person to sign in, or says Ready while every dictation fails.
@Suite("ChatGPT setup state (#5394)", .tags(.productOutcome))
struct ChatGPTSetupStateTests {
  private static func signedIn(
    planUse: Bool = true, _ block: ChatGPTPlanBlock? = nil
  ) -> ChatGPTSessionStatus { .signedIn(email: "a@example.com", planUse: planUse, block: block) }

  @Test(
    "each state shows its own chip; only a usable plan shows models",
    arguments: [
      (ChatGPTSessionStatus.unknown, ChatGPTSignInCoordinator.Phase.idle, "Could not check", false),
      (.signedOut(returning: nil), .idle, "Sign in to finish setup", false),
      (.signedOut(returning: nil), .waitingForBrowser, "Waiting for sign-in", false),
      (.signedOut(returning: nil), .finishing, "Waiting for sign-in", false),
      (.signedOut(returning: nil), .failed, "Sign in to finish setup", false),
      (signedIn(), .idle, "Ready", true),
      (signedIn(.limitReached), .idle, "Plan limit reached", true),
      (signedIn(.notEligible), .idle, "Not available for this account", false),
      (signedIn(planUse: false), .idle, "Plan use is off", false),
      (
        .signedOutByServer(ChatGPTReturningAccount(sub: "s", clientID: "c", email: nil)), .idle,
        "Sign in again", false
      ),
    ])
  func chips(
    session: ChatGPTSessionStatus, phase: ChatGPTSignInCoordinator.Phase, label: String,
    showsModels: Bool
  ) {
    let state = ChatGPTSetupState.resolve(
      session: session, phase: phase, revocationUnconfirmed: false, hasModel: true)
    let chip = state.chip(selected: true)
    #expect(chip.label == label)
    #expect(chip.tone == (label == "Ready" ? .ready : .needsSetup))
    #expect(state.showsModels == showsModels)
  }

  @Test("a connected plan without a model is not Ready")
  func noModel() {
    let state = ChatGPTSetupState.resolve(
      session: Self.signedIn(), phase: .idle, revocationUnconfirmed: false, hasModel: false)
    #expect(state.chip(selected: true).label == "Choose a model")
    #expect(state.showsModels)
  }

  @Test("a sign-in that failed keeps Sign out while an account is still connected")
  func failedWhileSignedIn() {
    for (session, signedIn) in [
      (Self.signedIn(planUse: false), true), (.signedOut(returning: nil), false),
    ] as [(ChatGPTSessionStatus, Bool)] {
      #expect(
        ChatGPTSetupState.resolve(
          session: session, phase: .failed, revocationUnconfirmed: false, hasModel: true)
          == .didNotFinish(signedIn: signedIn))
    }
  }

  @Test("the card says how OpenAI is connected, and both ways while it is not set up")
  func cardLine() throws {
    let entry = try #require(PolishRailCatalog.entry(for: .openAI))
    let both = "ChatGPT plan or API key"
    let key = "Use your OpenAI API key for cloud polish."
    for (state, saved, line) in [
      (ChatGPTSetupState.ready(email: nil, hasModel: true), true, "Using ChatGPT plan"),
      (.signIn(revocationUnconfirmed: false), true, both), (nil, false, both), (nil, true, key),
      (nil, nil, key),
    ] as [(ChatGPTSetupState?, Bool?, String)] {
      #expect(
        PolishRailCatalog.cardLine(for: entry, chatGPT: state, openAIKeySaved: saved) == line)
    }
  }
}
