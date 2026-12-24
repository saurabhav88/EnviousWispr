import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprNoteApps

/// The browser half of the Notion sign-in, over the real local address with a scripted browser and a
/// Notion in memory. When it is wrong, the user allows EnviousWispr in the browser and the app never
/// notices, or meeting notes go to a workspace that the user left.
@MainActor
@Suite("Notion sign-in coordinator (#5652)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct NotionSignInCoordinatorTests {
  /// Notion's registration and token addresses. The n-th registration is `client-n`, and the n-th
  /// sign-in gives `access-n` and `refresh-n` in workspace `Space n`.
  final class Notion: Sendable {
    struct State {
      var registrations = 0
      var exchanges: [[String: String]] = []
      var revoked: [String] = []
      /// Sign-outs that we broke off, so Notion may never hear of them.
      var brokenOff = 0
      var unknownClients: Set<String> = []
      var confirmsSignOut = true
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let beforeRegistration: @Sendable () async -> Void
    private let beforeSignOut: @Sendable () async -> Void

    init(
      beforeRegistration: @escaping @Sendable () async -> Void = {},
      beforeSignOut: @escaping @Sendable () async -> Void = {}
    ) {
      self.beforeRegistration = beforeRegistration
      self.beforeSignOut = beforeSignOut
    }

    var now: State { state.withLock { $0 } }
    func set(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }

    func http(_ request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      let isRegistration = url.path() == "/register"
      if isRegistration { await beforeRegistration() }
      let form = isRegistration ? "" : String(decoding: request.httpBody ?? Data(), as: UTF8.self)
      let sent = NotionSignInCoordinatorTests.fields(form)
      if sent["token"] != nil {
        await beforeSignOut()
        // The live HTTP stops with the task that sent it.
        if Task.isCancelled {
          state.withLock { $0.brokenOff += 1 }
          throw URLError(.cancelled)
        }
      }
      let (status, body) = state.withLock { state -> (Int, String) in
        if isRegistration {
          state.registrations += 1
          return (201, #"{"client_id":"client-\#(state.registrations)"}"#)
        }
        if let token = sent["token"] {
          state.revoked.append(token)
          return (state.confirmsSignOut ? 200 : 500, "{}")
        }
        state.exchanges.append(sent)
        if state.unknownClients.contains(sent["client_id"] ?? "") {
          return (401, #"{"error":"invalid_client"}"#)
        }
        let count = state.exchanges.count
        return (
          200,
          """
          {"access_token":"access-\(count)","refresh_token":"refresh-\(count)",\
          "expires_in":28800,"workspace_id":"space-\(count)","workspace_name":"Space \(count)"}
          """
        )
      }
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: nil)
      return (Data(body.utf8), try #require(response))
    }
  }

  /// One launch of the app.
  @MainActor
  final class World {
    var opened: [URL] = []
    var shown = 0
    /// How often the notes that wait for a sign-in were told of one.
    var signedIn = 0
    /// What the app does with a sign-in before that.
    var onSignIn: (NotionWorkspace) -> Void = { _ in }
    let notion: Notion
    let session: NotionSession
    private(set) var coordinator: NotionSignInCoordinator!

    init(
      _ notion: Notion = Notion(), store: NotionSessionTests.Store = .init(),
      timeLimit: Duration = .seconds(600)
    ) {
      self.notion = notion
      session = NotionSession(store: store.live, http: { try await notion.http($0) })
      coordinator = NotionSignInCoordinator(
        session: session, http: { try await notion.http($0) },
        dependencies: .init(
          openURL: { [unowned self] in opened.append($0) },
          showSettings: { [unowned self] in shown += 1 },
          signedIn: { [unowned self] in
            onSignIn($0)
            signedIn += 1
          }, timeLimit: timeLimit))
    }

    var phase: NotionSignInCoordinator.Phase { coordinator.phase }

    func wait(until done: (World) -> Bool) async { while !done(self) { await Task.yield() } }

    /// Starts a sign-in and gives the page that the browser shows.
    func open(_ start: (NotionSignInCoordinator) -> Void = { $0.start() }) async throws -> URL {
      let count = opened.count
      start(coordinator)
      await wait { $0.opened.count > count }
      return try #require(opened.last)
    }

    /// The user allows it on Notion's page.
    func allow(_ page: URL) async throws {
      #expect(try await get(callback(page, ["code": "c"])) == 200)
      await wait { !$0.coordinator.isBusy }
    }

    /// The user says no on Notion's page.
    func refuse(_ page: URL) async throws {
      #expect(try await get(callback(page, ["error": "access_denied"])) == 200)
      await wait { !$0.coordinator.isBusy }
    }
  }

  static func space(_ number: Int) -> NotionWorkspace {
    NotionWorkspace(id: "space-\(number)", name: "Space \(number)")
  }

  private nonisolated static func fields(_ query: String) -> [String: String] {
    var components = URLComponents()
    components.percentEncodedQuery = query
    let pairs = (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
    return Dictionary(pairs) { first, _ in first }
  }

  private static func fields(of page: URL) -> [String: String] {
    fields(page.query(percentEncoded: true) ?? "")
  }

  private static func callback(
    _ page: URL, _ answer: [String: String], path: String = "/callback"
  ) throws -> URL {
    let sent = fields(of: page)
    let redirectURI = try #require(sent["redirect_uri"])
    var address = try #require(URLComponents(string: redirectURI))
    #expect(address.host == "127.0.0.1")
    #expect(address.path == "/callback")
    address.path = path
    address.queryItems = answer.merging(["state": sent["state"] ?? ""]) { own, _ in own }
      .map { URLQueryItem(name: $0.key, value: $0.value) }
    return try #require(address.url)
  }

  private static func get(_ url: URL) async throws -> Int? {
    let (_, response) = try await URLSession(configuration: .ephemeral).data(from: url)
    return (response as? HTTPURLResponse)?.statusCode
  }

  @Test("the first sign-in registers and saves; strangers and a second answer change nothing")
  func firstSignIn() async throws {
    let store = NotionSessionTests.Store()
    let world = World(store: store)
    let page = try await world.open()
    for stranger in [
      try Self.callback(page, ["code": "x", "state": "other"]),
      try Self.callback(page, ["error": "access_denied", "state": ""]),
      try Self.callback(page, ["code": "x", "iss": "https://elsewhere.example"]),
      try Self.callback(page, ["code": "x"], path: "/other"),
    ] {
      #expect(try await Self.get(stranger) == 404)
      #expect(world.phase == .waitingForBrowser)
    }

    try await world.allow(page)
    #expect(world.phase == .signedIn(Self.space(1)))
    #expect(world.shown == 1)
    #expect(world.signedIn == 1)
    // The address is closed now, so this one fails.
    _ = try? await Self.get(try Self.callback(page, ["code": "again"]))
    #expect(world.phase == .signedIn(Self.space(1)))
    #expect(world.notion.now.registrations == 1)
    #expect(world.notion.now.exchanges.map { $0["code"] } == ["c"])
    #expect(store.text.contains("refresh-1"))
    #expect(try await world.session.clientID() == "client-1")
  }

  @Test("after a relaunch the saved registration is used again, with the address of this sign-in")
  func secondSignIn() async throws {
    let store = NotionSessionTests.Store()
    let first = World(store: store)
    try await first.allow(try await first.open())

    // Two sign-ins that wait at the same time cannot have one port.
    let other = World(first.notion, store: store)
    let otherPage = try await other.open()
    let next = World(first.notion, store: store)
    let page = try await next.open()
    #expect(Self.fields(of: page)["redirect_uri"] != Self.fields(of: otherPage)["redirect_uri"])
    #expect(Self.fields(of: page)["client_id"] == "client-1")
    try await next.allow(page)
    #expect(next.phase == .signedIn(Self.space(2)))
    #expect(next.notion.now.registrations == 1)
    #expect(
      next.notion.now.exchanges.last?["redirect_uri"] == Self.fields(of: page)["redirect_uri"])
    other.coordinator.cancel()
  }

  @Test("a sign-in from a meeting goes back to that meeting, and the next one to the settings")
  func comesBackToWhoAsked() async throws {
    let world = World()
    var meeting = 0
    let page = try await world.open { $0.start(showing: { meeting += 1 }) }
    try await world.allow(page)
    #expect(meeting == 1)
    #expect(world.shown == 0)
    #expect(world.signedIn == 1)

    let refused = try await world.open { $0.start(showing: { meeting += 1 }) }
    try await world.refuse(refused)
    try await world.allow(try await world.open())
    #expect(meeting == 1)
    #expect(world.shown == 1)
  }

  @Test("No on Notion's page is said as such, and the next try needs no new registration")
  func notAllowed() async throws {
    let world = World()
    try await world.refuse(try await world.open())
    #expect(world.phase == .notAllowed)
    #expect(world.shown == 0)
    #expect(world.signedIn == 0)

    try await world.allow(try await world.open())
    #expect(world.phase == .signedIn(Self.space(1)))
    #expect(world.notion.now.registrations == 1)
  }

  @Test("Cancel goes back at once, and an answer after it signs nobody in")
  func cancel() async throws {
    let world = World()
    let page = try await world.open()
    world.coordinator.openBrowserAgain()
    #expect(world.opened == [page, page])
    world.coordinator.cancel()
    #expect(world.phase == .idle)
    _ = try? await Self.get(try Self.callback(page, ["code": "late"]))

    let next = try await world.open()
    #expect(try await Self.get(try Self.callback(next, ["code": "x", "state": "other"])) == 404)
    #expect(world.phase == .waitingForBrowser)
    #expect(world.notion.now.exchanges.isEmpty)
    world.coordinator.cancel()
  }

  @Test("a registration that comes after Cancel opens no page")
  func cancelDuringRegistration() async throws {
    let asked = AsyncGate()
    let mayAnswer = AsyncGate()
    let world = World(
      Notion {
        await asked.open()
        await mayAnswer.wait()
      })
    world.coordinator.start()
    await asked.wait()
    world.coordinator.cancel()
    await mayAnswer.open()
    await world.wait { $0.notion.now.registrations == 1 }
    // The next attempt does not take the late registration.
    let page = try await world.open()
    #expect(world.opened == [page])
    #expect(Self.fields(of: page)["client_id"] == "client-2")
    world.coordinator.cancel()
  }

  @Test("no answer in time ends the sign-in")
  func timeLimit() async throws {
    let world = World(timeLimit: .zero)
    world.coordinator.start()
    await world.wait { !$0.coordinator.isBusy }
    #expect(world.phase == .failed(.signInNeeded))
    #expect(world.opened.count == 1)
  }

  @Test("another workspace: the old sign-in ends at Notion, then its page opens again")
  func anotherWorkspace() async throws {
    let world = World()
    try await world.allow(try await world.open())
    let page = try await world.open { $0.useAnotherWorkspace() }
    #expect(world.notion.now.revoked == ["refresh-1"])
    #expect(await world.session.status() == .signedOut)
    #expect(world.coordinator.signOutUnconfirmed == false)
    try await world.allow(page)
    #expect(world.phase == .signedIn(Self.space(2)))
    #expect(world.notion.now.registrations == 1)
  }

  enum Stop: CaseIterable { case cancel, signOut }

  @Test(
    "Cancel or Sign out while the old sign-in ends at Notion: it still ends there, and no page opens",
    arguments: Stop.allCases)
  func stopWhileTheOldSignInEnds(_ stop: Stop) async throws {
    let asked = AsyncGate()
    let mayAnswer = AsyncGate()
    let world = World(
      Notion(beforeSignOut: {
        await asked.open()
        await mayAnswer.wait()
      }))
    let first = try await world.open()
    try await world.allow(first)
    world.notion.set { $0.confirmsSignOut = false }

    world.coordinator.useAnotherWorkspace()
    await asked.wait()
    switch stop {
    case .cancel: world.coordinator.cancel()
    case .signOut: await world.coordinator.signOut()
    }
    #expect(world.phase == .idle)
    #expect(await world.session.status() == .signedOut)
    await mayAnswer.open()
    await world.wait { $0.notion.now.revoked.count + $0.notion.now.brokenOff > 0 }
    #expect(world.notion.now.revoked == ["refresh-1"])
    // Notion did not confirm, and the user hears it although the sign-in was stopped.
    await world.wait { $0.coordinator.signOutUnconfirmed }
    #expect(world.phase == .idle)

    // A page of the stopped sign-in would stand between these two.
    let next = try await world.open()
    #expect(world.opened == [first, next])
    #expect(world.coordinator.signOutUnconfirmed == false)
    world.coordinator.cancel()
  }

  @Test("a registration that Notion removed is replaced at the next start, one time only")
  func unknownClient() async throws {
    let world = World()
    try await world.allow(try await world.open())
    world.notion.set { $0.unknownClients = ["client-1", "client-2"] }

    for client in ["client-1", "client-2", "client-2"] {
      let page = try await world.open()
      #expect(Self.fields(of: page)["client_id"] == client)
      try await world.allow(page)
      #expect(world.phase == .failed(.signInNeeded))
    }
    #expect(world.notion.now.registrations == 2)

    world.notion.set { $0.unknownClients = ["client-1"] }
    try await world.allow(try await world.open())
    #expect(world.phase == .signedIn(Self.space(5)))
    #expect(try await world.session.clientID() == "client-2")
  }

  @Test("a sign-in that this Mac cannot save fails, and leaves nothing behind")
  func refusedSave() async throws {
    let store = NotionSessionTests.Store()
    let world = World(store: store)
    store.set { $0.refusesWrites = true }
    try await world.allow(try await world.open())
    #expect(world.phase == .failed(.signInUnreadable))
    #expect(world.shown == 0)
    #expect(world.signedIn == 0)
    #expect(store.text.isEmpty)
    #expect(await world.session.status() == .signedOut)
  }

  @Test("Sign out ends a waiting sign-in and the saved one, and says when Notion did not confirm")
  func signOut() async throws {
    let world = World()
    try await world.allow(try await world.open())
    world.notion.set { $0.confirmsSignOut = false }
    _ = try await world.open()
    await world.coordinator.signOut()
    #expect(world.phase == .idle)
    #expect(world.coordinator.signOutUnconfirmed)
    #expect(await world.session.status() == .signedOut)
    #expect(world.notion.now.revoked == ["refresh-1"])
  }
}
