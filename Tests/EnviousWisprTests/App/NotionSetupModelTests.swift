import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

/// #5652: when these fail, Notion is set up with a page that the window does not show, or a page is
/// made that nobody asked for.
@MainActor
@Suite("Notion setup window (#5652)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct NotionSetupModelTests {
  private typealias World = NotionSignInCoordinatorTests.World

  private let directory = TestTemporaryDirectory.url
    .appending(path: "NotionSetupModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var store: NoteAppsStore { NoteAppsStore(directory: directory) }
  private let sessionStore = NotionSessionTests.Store()
  private let world: World
  private let pages = FakePages()

  private static let projects = NotionPageChoice(id: FakeNotion.id(1), title: "Projects")
  private static let acme = NotionPageChoice(id: FakeNotion.id(2), title: "Acme")
  /// The page of a setup that is on already.
  private static let saved = NotePlace.notion(
    pageID: FakeNotion.id(9), name: "Meetings", workspaceID: "w")

  init() { world = World(store: sessionStore) }

  /// The real sign-in, and the pages of `FakePages`.
  private var access: NotionAccess {
    var access = NotionAccess(
      signIn: world.coordinator, session: world.session,
      destination: NotionDestination(
        session: world.session, http: { _ in throw URLError(.unsupportedURL) }, appVersion: "1"))
    access.pages = { [pages] in await pages.list($0) }
    access.makeRoot = { [pages] in await pages.make($0, under: $1) }
    return access
  }

  private func wait(until done: () -> Bool) async { while !done() { await Task.yield() } }

  /// Gives an answer that must change nothing the time to change something.
  private func settle() async { for _ in 0..<1_000 { await Task.yield() } }

  private func window(
    _ noteApps: NoteAppsModel, typingPause: @escaping @Sendable () async -> Void = {}
  ) async -> NotionSetupModel {
    NotionSetupModel(
      noteApps: noteApps, access: access, status: await world.session.status(),
      typingPause: typingPause)
  }

  /// There is a sign-in to the workspace "Acme".
  private func signIn() async throws {
    try await world.session.signIn(
      clientID: "client-1", tokenReply: Data(NotionRig.tokens(1).utf8))
  }

  /// A window of a user who is signed in and has no page yet, with its page list.
  private func listing(_ noteApps: NoteAppsModel) async throws -> NotionSetupModel {
    try await signIn()
    pages.lists[""] = .success([Self.projects, Self.acme])
    let model = await window(noteApps)
    model.opened()
    #expect(model.account == .ready(workspace: "Acme"))
    #expect(world.opened.isEmpty)
    model.showPages()
    await wait { model.pages != nil }
    return model
  }

  /// Notion is on with the saved page, and there is one client.
  private func turnedOn() -> NoteAppsModel {
    let noteApps = NoteAppsModel(store: store)
    #expect(
      noteApps.save {
        $0[.notion] = .init(isOn: true, parts: NoteParts(), meetings: Self.saved)
        $0.clients = [
          .init(
            id: UUID(), name: "Acme", domains: ["acme.com"],
            place: .notion(pageID: FakeNotion.id(8), name: "Acme"))
        ]
      })
    return noteApps
  }

  private var onDisk: NoteAppsSetup { NoteAppsModel(store: store).setup }

  // MARK: - First setup

  @Test("first setup: the browser, the page list, our page in Notion, Turn on, and it is on disk")
  func firstSetup() async throws {
    let notion = FakeNotion()
    notion.add(1, "Projects")
    let address = "https://app.notion.com/p/" + Self.projects.id.filter { $0 != "-" }
    notion.change {
      $0.pageLists = [
        "recent": #"{"results":[{"type":"page","url":"\#(address)","title":"Projects"}]}"#
      ]
    }
    let access = NotionAccess(
      signIn: world.coordinator, session: world.session,
      destination: NotionDestination(
        session: world.session, http: { try await notion.http($0) }, appVersion: "1"))
    let model = await NotionSetupModel.open(
      noteApps: NoteAppsModel(store: store), access: access)
    #expect(model.isChange == false)
    #expect(model.account == .signedOut)

    let browser = try await world.open { _ in model.opened() }
    #expect(model.account == .waiting)
    #expect(model.canPickPage == false)
    #expect(model.canSave == false)
    try await world.allow(browser)
    #expect(model.account == .ready(workspace: "Space 1"))
    await wait { model.pages != nil }
    #expect(model.isPicking)
    #expect(model.workspaceName == "Space 1")
    #expect(model.pages == [Self.projects])
    #expect(model.canSave == false)
    #expect(notion.children(of: Self.projects.id).isEmpty)

    await model.choose(Self.projects)
    let place = NotePlace.notion(
      pageID: FakeNotion.id(1_001), name: "Meetings", workspaceID: "space-1")
    #expect(model.isPicking == false)
    #expect(model.page == .init(place: place, parent: "Projects"))
    #expect(model.page.map(NotionSetupCopy.pageLine) == "Under Projects in your Notion")
    #expect(notion.children(of: Self.projects.id).map(\.title) == ["Meetings"])
    #expect(onDisk[.notion] == nil)

    model.parts.transcript = true
    #expect(model.save())
    #expect(
      onDisk[.notion]
        == .init(
          isOn: true, parts: NoteParts(summary: true, ownNotes: true, transcript: true),
          meetings: place))
  }

  @Test("Turn on needs a page and one part, and a setup that cannot be saved says so")
  func turnOn() async throws {
    let noteApps = NoteAppsModel(store: store)
    let model = try await listing(noteApps)
    #expect(model.canSave == false)
    await model.choose(Self.projects)
    #expect(model.canSave)
    model.parts = NoteParts(summary: false, ownNotes: false, transcript: false)
    #expect(model.canSave == false)
    #expect(model.save() == false)
    model.parts = NoteParts()

    try makeUnwritable()
    #expect(model.save() == false)
    #expect(model.problem == NoteAppsCopy.saveFailed)
    #expect(noteApps.setup.appsOn.isEmpty)
  }

  /// A newer build wrote the setup file after our first read.
  private func makeUnwritable() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"{"formatVersion": 99}"#.utf8)
      .write(to: directory.appending(path: "note-apps.json"))
  }

  // MARK: - The sign-in

  @Test("Cancel, No and a failed sign-in each say so, and one click starts again")
  func endsOfTheSignIn() async throws {
    let noteApps = NoteAppsModel(store: store)
    let model = await window(noteApps)
    let first = try await world.open { _ in model.opened() }
    model.openBrowserAgain()
    #expect(world.opened == [first, first])
    model.cancelSignIn()
    #expect(model.account == .signedOut)
    #expect(String(localized: NotionSetupCopy.signedOut) == "You are not signed in to Notion.")

    let second = try await world.open { _ in model.startSignIn() }
    #expect(model.account == .waiting)
    try await world.refuse(second)
    #expect(model.account == .notAllowed)
    #expect(
      String(localized: NotionSetupCopy.notAllowed) == "You did not allow EnviousWispr in Notion.")

    world.notion.set { $0.unknownClients = ["client-1"] }
    let third = try await world.open { _ in Task { await model.tryAgain() } }
    #expect(model.account == .waiting)
    try await world.allow(third)
    #expect(model.account == .failed(.signInNeeded))
    #expect(NotionSetupCopy.signInFailed(.signInNeeded) == "The sign-in did not finish.")
    #expect(NotionSetupCopy.signInFailed(.offline) == "Notion could not be reached.")

    let fourth = try await world.open { _ in Task { await model.tryAgain() } }
    #expect(model.account == .waiting)
    #expect(model.isPicking == false)
    #expect(onDisk[.notion] == nil)
    try await world.allow(fourth)
    #expect(model.account == .ready(workspace: "Space 2"))
  }

  @Test("closing the window while the browser is open ends the wait, and nothing is set up")
  func closedWhileWaiting() async throws {
    let model = await window(NoteAppsModel(store: store))
    _ = try await world.open { _ in model.opened() }
    model.close()
    #expect(world.phase == .idle)

    // A sign-in from another window is not this one's.
    try await world.allow(try await world.open())
    await settle()
    #expect(model.isPicking == false)
    #expect(pages.asked.isEmpty)
    #expect(onDisk[.notion] == nil)
  }

  @Test("a new window shows the sign-in that is there, and not how an older try ended")
  func olderEnd() async throws {
    try await signIn()
    try await world.refuse(try await world.open())
    let model = await window(turnedOn())
    model.opened()
    #expect(model.account == .ready(workspace: "Acme"))
    #expect(world.opened.count == 1)
  }

  @Test("Sign in from the tab asks again although there is a sign-in, and keeps the page")
  func signInAgain() async throws {
    try await signIn()
    let model = await NotionSetupModel.open(noteApps: turnedOn(), access: access, signsIn: true)
    #expect(model.account == .ready(workspace: "Acme"))
    let browser = try await world.open { _ in model.opened() }
    model.cancelSignIn()
    #expect(world.opened == [browser])
    await wait { model.canPickPage }
    #expect(model.account == .ready(workspace: "Acme"))
    #expect(model.page == .init(place: Self.saved, parent: nil))
    #expect(model.page.map(NotionSetupCopy.pageLine) == "A page in your Notion")
  }

  /// The model that the app has, which hears of each sign-in.
  private func turnedOnInTheApp() -> NoteAppsModel {
    let noteApps = turnedOn()
    world.onSignIn = { noteApps.signedInToNotion(workspaceID: $0.id) }
    return noteApps
  }

  @Test(
    "another workspace takes no page of the old one along, and Notion is off until a page is chosen",
    arguments: [true, false])
  func otherWorkspaceInTheBrowser(closesAfterSignIn: Bool) async throws {
    try await signIn()
    let noteApps = turnedOnInTheApp()
    var model = await NotionSetupModel.open(noteApps: noteApps, access: access, signsIn: true)
    pages.lists[""] = .success([Self.projects])
    try await world.allow(try await world.open { _ in model.opened() })
    #expect(onDisk.appsOn.isEmpty)
    if closesAfterSignIn {
      model.close()
      model = await window(noteApps)
      model.opened()
      model.showPages()
    }
    await wait { model.isPicking && model.pages != nil }
    #expect(model.account == .ready(workspace: "Space 1"))
    #expect(model.page == nil)
    #expect(model.isChange == false)
    #expect(model.canSave == false)
    #expect(onDisk[.notion]?.meetings == Self.saved)

    await model.choose(Self.projects)
    #expect(model.save())
    #expect(onDisk.appsOn == [.notion])
    #expect(onDisk[.notion]?.meetings == FakePages.meetings(under: Self.projects))
  }

  @Test("a new sign-in to the same workspace changes nothing")
  func sameWorkspace() {
    let noteApps = turnedOn()
    let before = onDisk
    noteApps.signedInToNotion(workspaceID: "w")
    noteApps.signedInToNotion(workspaceID: nil)
    #expect(onDisk == before)
  }

  @Test("back in the first workspace Notion is on again, but not after the user turned it off")
  func firstWorkspaceAgain() {
    let noteApps = turnedOn()
    let before = onDisk
    noteApps.signedInToNotion(workspaceID: "other")
    #expect(onDisk.appsOn.isEmpty)
    noteApps.signedInToNotion(workspaceID: "w")
    #expect(onDisk == before)

    noteApps.signedInToNotion(workspaceID: "other")
    noteApps.save { $0[.notion]?.isOn = false }
    noteApps.signedInToNotion(workspaceID: "w")
    #expect(onDisk.appsOn.isEmpty)
  }

  @Test("after Sign out and a sign-in to another workspace the old page is not offered")
  func signOutThenAnotherWorkspace() async throws {
    try await signIn()
    let noteApps = turnedOnInTheApp()
    let first = await window(noteApps)
    first.opened()
    await first.signOut()
    first.close()

    let model = await window(noteApps)
    #expect(model.page?.place == Self.saved)
    #expect(model.canSave == false)
    try await world.allow(try await world.open { _ in model.opened() })
    await wait { model.isPicking }
    #expect(model.page == nil)
    #expect(model.canSave == false)
  }

  @Test("Use a different workspace forgets the page, and saves nothing before a new one is chosen")
  func useAnotherWorkspace() async throws {
    try await signIn()
    let noteApps = turnedOn()
    let before = onDisk
    let model = await window(noteApps)
    model.opened()
    #expect(model.canSave)

    let browser = try await world.open { _ in model.useAnotherWorkspace() }
    #expect(model.page == nil)
    #expect(model.save() == false)
    pages.lists[""] = .success([Self.projects])
    try await world.allow(browser)
    await wait { model.pages != nil }
    #expect(model.account == .ready(workspace: "Space 1"))
    model.cancelPicking()
    #expect(model.isPicking == false)
    #expect(model.save() == false)
    #expect(onDisk == before)

    model.showPages()
    await wait { model.pages != nil }
    await model.choose(Self.projects)
    #expect(model.save())
    #expect(onDisk[.notion]?.meetings == FakePages.meetings(under: Self.projects))
    #expect(onDisk.clients == before.clients)
  }

  @Test("Sign out turns Notion off, and keeps the page and the clients", arguments: [true, false])
  func signOut(isConfirmed: Bool) async throws {
    try await signIn()
    world.notion.set { $0.confirmsSignOut = isConfirmed }
    let noteApps = turnedOn()
    let before = onDisk
    let model = await window(noteApps)
    model.opened()
    await model.signOut()
    #expect(model.account == .signedOut)
    #expect(await world.session.status() == .signedOut)
    #expect(model.signOutUnconfirmed == !isConfirmed)
    #expect(model.isChange == false)
    #expect(model.canSave == false)
    #expect(world.opened.isEmpty)

    let after = onDisk
    #expect(after.appsOn.isEmpty)
    #expect(after[.notion]?.meetings == Self.saved)
    #expect(after[.notion]?.parts == before[.notion]?.parts)
    #expect(after.clients == before.clients)
  }

  @Test("when Notion cannot be turned off, Sign out changes nothing and says so")
  func signOutNotSaved() async throws {
    try await signIn()
    let model = await window(turnedOn())
    model.opened()
    try makeUnwritable()
    await model.signOut()
    #expect(model.problem == NoteAppsCopy.saveFailed)
    #expect(model.account == .ready(workspace: "Acme"))
    #expect(world.notion.now.revoked.isEmpty)
  }

  @Test(
    "without a sign-in the ticks can be changed and Notion turned off", arguments: [true, false])
  func changeWithoutSignIn(isUnreadable: Bool) async throws {
    let noteApps = turnedOn()
    let clients = onDisk.clients
    sessionStore.set { $0.refusesReads = isUnreadable }
    let model = await window(noteApps)
    if isUnreadable {
      model.opened()
      #expect(model.account == .failed(.signInUnreadable))
      #expect(
        NotionSetupCopy.signInFailed(.signInUnreadable)
          == "We cannot read your Notion sign-in right now.")
    } else {
      model.opened()
      #expect(model.account == .signedOut)
    }
    #expect(world.opened.isEmpty)
    #expect(model.isChange)
    model.parts.transcript = true
    #expect(model.save())
    #expect(onDisk[.notion]?.parts.transcript == true)
    #expect(onDisk[.notion]?.isOn == true)

    #expect(model.turnOff())
    #expect(onDisk.appsOn.isEmpty)
    #expect(onDisk[.notion]?.meetings == Self.saved)
    #expect(onDisk.clients == clients)
    #expect(pages.made.isEmpty)
  }

  @Test(
    "a sign-in that could not be read is read again, and the browser stays closed when it is there")
  func readableAgain() async throws {
    try await signIn()
    // Another launch, so that nothing is remembered.
    let next = World(world.notion, store: sessionStore)
    sessionStore.set { $0.refusesReads = true }
    let access = NotionAccess(
      signIn: next.coordinator, session: next.session,
      destination: NotionDestination(
        session: next.session, http: { _ in throw URLError(.unsupportedURL) }, appVersion: "1"))
    let model = await NotionSetupModel.open(noteApps: turnedOn(), access: access)
    model.opened()
    #expect(model.account == .failed(.signInUnreadable))
    sessionStore.set { $0.refusesReads = false }
    await model.tryAgain()
    #expect(model.account == .ready(workspace: "Acme"))
    #expect(next.opened.isEmpty)
  }

  @Test("Turn off keeps the sign-in, the page and the clients")
  func turnOff() async throws {
    try await signIn()
    let noteApps = turnedOn()
    let clients = onDisk.clients
    let model = await window(noteApps)
    model.opened()
    #expect(model.turnOff())
    #expect(onDisk.appsOn.isEmpty)
    #expect(onDisk[.notion]?.meetings == Self.saved)
    #expect(onDisk.clients == clients)
    #expect(model.account == .ready(workspace: "Acme"))
    #expect(world.notion.now.revoked.isEmpty)
  }

  // MARK: - The page list

  @Test("two quick clicks make one page, and nothing else is possible meanwhile")
  func twoClicks() async throws {
    let model = try await listing(NoteAppsModel(store: store))
    pages.holds = true
    let first = Task { await model.choose(Self.projects) }
    await wait { !pages.made.isEmpty }
    #expect(model.makingPageID == Self.projects.id)
    await model.choose(Self.projects)
    await model.choose(Self.acme)
    model.search("acme")
    model.cancelPicking()
    #expect(model.isPicking)
    #expect(model.words.isEmpty)
    pages.answer("Projects")
    await first.value
    #expect(pages.made == ["Projects/Meetings"])
    #expect(pages.asked == [""])
    #expect(model.makingPageID == nil)
    #expect(model.isPicking == false)
    #expect(model.page?.place == FakePages.meetings(under: Self.projects))
  }

  @Test("a page that is made after the window was closed is not taken")
  func closedWhileMaking() async throws {
    let model = try await listing(NoteAppsModel(store: store))
    pages.holds = true
    let click = Task { await model.choose(Self.projects) }
    await wait { !pages.made.isEmpty }
    model.close()
    pages.answer("Projects")
    await click.value
    #expect(model.page == nil)
    #expect(onDisk[.notion] == nil)
  }

  @Test("a page that is read only keeps the list, and its row stays off")
  func readOnly() async throws {
    let model = try await listing(NoteAppsModel(store: store))
    pages.refusal = .placeReadOnly
    await model.choose(Self.projects)
    #expect(model.isPicking)
    #expect(model.pageProblem == "Choose a page you can add notes to.")
    #expect(model.readOnlyPageIDs == [Self.projects.id])
    #expect(model.pages == [Self.projects, Self.acme])
    #expect(model.page == nil)

    pages.refusal = nil
    await model.choose(Self.projects)
    #expect(pages.made == ["Projects/Meetings"])
    #expect(model.isPicking)
    // It stays off for as long as the window is open.
    model.cancelPicking()
    model.showPages()
    await wait { model.pages != nil }
    #expect(model.pageProblem == nil)
    #expect(model.readOnlyPageIDs == [Self.projects.id])
    await model.choose(Self.acme)
    #expect(model.page == .init(place: FakePages.meetings(under: Self.acme), parent: "Acme"))
  }

  @Test(
    "a page that was not made, or perhaps, keeps the list, and the click can be tried again",
    arguments: [
      (.unclear, "We could not confirm the new page. Try again."),
      (.offline, "Notion could not be reached."),
      (.writeFailed, "We could not make this page."),
    ] as [(NoteSendFailure, String)])
  func notMade(reason: NoteSendFailure, words: String) async throws {
    let model = try await listing(NoteAppsModel(store: store))
    pages.refusal = reason
    await model.choose(Self.projects)
    #expect(model.isPicking)
    #expect(model.pageProblem == words)
    #expect(model.readOnlyPageIDs.isEmpty)
    #expect(model.pages == [Self.projects, Self.acme])
    #expect(model.page == nil)

    pages.refusal = nil
    await model.choose(Self.projects)
    #expect(model.page?.place == FakePages.meetings(under: Self.projects))
  }

  @Test("the answers of older searches are dropped, whenever they come")
  func lateAnswers() async throws {
    let model = try await listing(NoteAppsModel(store: store))
    pages.holds = true
    pages.lists["pro"] = .success([Self.projects])
    pages.lists["acme"] = .success([Self.acme])
    model.search("pro")
    await wait { pages.asked.count == 2 }
    // The old list stays while the user types.
    #expect(model.pages == [Self.projects, Self.acme])
    #expect(model.isReading)
    model.search("acme")
    await wait { pages.asked.count == 3 }
    pages.answer("acme")
    await wait { !model.isReading }
    #expect(model.pages == [Self.acme])
    pages.answer("pro")
    await settle()
    #expect(model.pages == [Self.acme])
    // The same words ask nothing.
    model.search("acme ")
    #expect(model.isReading == false)

    // A stopped question can still answer, with a part of the pages.
    model.search("")
    await wait { pages.asked.count == 4 }
    model.cancelPicking()
    pages.answer("")
    await settle()
    #expect(model.isPicking == false)
    #expect(model.pages == [Self.acme])
    #expect(pages.asked == ["", "pro", "acme", ""])
  }

  @Test("only the words after the last key are asked for")
  func typing() async throws {
    try await signIn()
    let clock = FakePages()
    clock.holds = true
    let model = await window(
      NoteAppsModel(store: store), typingPause: { _ = await clock.list(nil) })
    model.opened()
    model.showPages()
    // The first list does not wait.
    await wait { model.pages != nil }
    for words in ["a", "ac", "acme"] { model.search(words) }
    await wait { clock.asked.count == 3 }
    #expect(pages.asked == [""])
    clock.answer("")
    await wait { !model.isReading }
    #expect(pages.asked == ["", "acme"])
  }

  @Test("a list that fails says why, and Try again reads it; no page is said as such")
  func failedList() async throws {
    try await signIn()
    pages.lists[""] = .failure(.serverUnavailable)
    let model = await window(NoteAppsModel(store: store))
    model.opened()
    model.showPages()
    await wait { !model.isReading }
    #expect(model.pages == nil)
    #expect(model.listProblem == "Notion could not be reached.")

    pages.lists[""] = .success([])
    model.readAgain()
    await wait { !model.isReading }
    #expect(model.listProblem == nil)
    #expect(model.pages == [])
    #expect(String(localized: NotionSetupCopy.nothingFound) == "No page was found.")
  }

  @Test("the page that is saved now is not in the list, and Cancel keeps it")
  func savedPageIsLeftOut() async throws {
    try await signIn()
    pages.lists[""] = .success([
      Self.projects, NotionPageChoice(id: FakeNotion.id(9), title: "Meetings"),
    ])
    let model = await window(turnedOn())
    model.opened()
    model.showPages()
    await wait { model.pages != nil }
    #expect(model.pages == [Self.projects])
    model.cancelPicking()
    #expect(model.page == .init(place: Self.saved, parent: nil))
  }

  @Test("a page without a title is called Untitled, and a workspace without a name Notion")
  func missingNames() {
    #expect(NotionSetupCopy.title("") == "Untitled")
    #expect(
      NotionSetupCopy.pageLine(.init(place: Self.saved, parent: ""))
        == "Under Untitled in your Notion")
    #expect(
      NotionSetupCopy.underPage(in: "") == "Meeting notes go under this page in Notion.")
  }

  @Test("the sample shows tasks with tick boxes")
  func sample() async throws {
    let model = await window(NoteAppsModel(store: store))
    let blocks = try #require(model.sample?.blocks)
    #expect(blocks.contains { if case .task = $0 { true } else { false } })
  }
}

/// The pages of a workspace, in memory.
@MainActor
private final class FakePages {
  /// The pages for the words of a search. "" is the list without words.
  var lists: [String: Result<[NotionPageChoice], NoteSendFailure>] = [:]
  /// Why no page can be made.
  var refusal: NoteSendFailure?
  /// Each question waits for `answer`.
  var holds = false
  private(set) var asked: [String] = []
  private(set) var made: [String] = []
  private var waiting: [(name: String, question: CheckedContinuation<Void, Never>)] = []

  static func meetings(under page: NotionPageChoice) -> NotePlace {
    .notion(pageID: "meetings-" + page.id, name: "Meetings")
  }

  func list(_ words: String?) async -> Result<[NotionPageChoice], NoteSendFailure> {
    let words = words ?? ""
    asked.append(words)
    await hold(words)
    return lists[words] ?? .success([])
  }

  func make(_ name: String, under page: NotionPageChoice) async -> Result<
    NotePlace, NoteSendFailure
  > {
    made.append("\(page.title)/\(name)")
    await hold(page.title)
    if let refusal { return .failure(refusal) }
    return .success(Self.meetings(under: page))
  }

  /// Lets every question with these words, or for the page of this name, have its answer.
  func answer(_ name: String) {
    let ready = waiting.filter { $0.name == name }
    waiting.removeAll { $0.name == name }
    for entry in ready { entry.question.resume() }
  }

  private func hold(_ name: String) async {
    guard holds else { return }
    await withCheckedContinuation { waiting.append((name, $0)) }
  }
}
