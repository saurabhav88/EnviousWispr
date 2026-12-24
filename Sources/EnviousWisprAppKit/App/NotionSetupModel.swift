import EnviousWisprCore
import EnviousWisprNoteApps
import Foundation

/// What the Notion row and the Notion setup window use (#5652).
@MainActor
struct NotionAccess {
  let signIn: NotionSignInCoordinator
  var status: @Sendable () async -> NotionSessionStatus
  /// Without words: the pages to show first.
  var pages: @Sendable (_ words: String?) async -> Result<[NotionPageChoice], NoteSendFailure>
  /// Our own page, under the page that the user chose.
  var makeRoot:
    @Sendable (_ name: String, _ under: NotionPageChoice) async -> Result<
      NotePlace, NoteSendFailure
    >

  init(signIn: NotionSignInCoordinator, session: NotionSession, destination: NotionDestination) {
    self.signIn = signIn
    status = { await session.status() }
    pages = { await destination.pages(matching: $0) }
    makeRoot = { await destination.makeRoot(named: $0, under: $1) }
  }
}

/// The Notion setup window's choices (#5652). The sign-in, and our page in Notion, are made while
/// the window is open. What is sent, and to which page, is saved at Turn on or Save.
@MainActor
@Observable
final class NotionSetupModel: Identifiable {
  /// What the account row shows.
  enum Account: Equatable {
    case waiting
    case finishing
    case signedOut
    case notAllowed
    case failed(NoteSendFailure)
    case ready(workspace: String)
  }

  /// The page that gets the notes.
  struct Page: Equatable {
    let place: NotePlace
    /// The title of the page that the user clicked. Nil for a saved page: we do not know what it
    /// is under.
    let parent: String?
  }

  /// What the coordinator's last end was about.
  private enum Attempt { case signIn, signOut }

  /// The app is on already, so the window changes it instead of turning it on.
  private(set) var isChange: Bool
  var parts: NoteParts
  private(set) var page: Page?
  /// Why the last Turn on, Save, Turn off or Sign out changed nothing.
  private(set) var problem: String?

  /// The page list is shown in place of the setup.
  private(set) var isPicking = false
  private(set) var words = ""
  /// Nil until there is an answer, and after a failure.
  private(set) var pages: [NotionPageChoice]?
  private(set) var isReading = false
  /// Why there is no list.
  private(set) var listProblem: String?
  /// Why the clicked page was not taken.
  private(set) var pageProblem: String?
  /// The clicked page, while ours is made under it.
  private(set) var makingPageID: String?
  private(set) var readOnlyPageIDs: Set<String> = []

  /// The sign-in that this Mac has, whatever the browser does now.
  private var saved: Account
  /// Nil: what the coordinator shows is older than this window.
  private var attempt: Attempt?

  @ObservationIgnored private let noteApps: NoteAppsModel
  @ObservationIgnored private let access: NotionAccess
  @ObservationIgnored private let signsIn: Bool
  @ObservationIgnored private let typingPause: @Sendable () async -> Void
  @ObservationIgnored private var reading: Task<Void, Never>?
  @ObservationIgnored private var question = 0
  @ObservationIgnored private var isOpen = false
  @ObservationIgnored private var isStopped = false

  /// Reads the sign-in first, so that the window never shows a wrong one.
  static func open(
    noteApps: NoteAppsModel, access: NotionAccess, signsIn: Bool = false
  ) async -> NotionSetupModel {
    NotionSetupModel(
      noteApps: noteApps, access: access, status: await access.status(), signsIn: signsIn)
  }

  /// `signsIn`: starts a sign-in although there may be one.
  init(
    noteApps: NoteAppsModel, access: NotionAccess, status: NotionSessionStatus,
    signsIn: Bool = false,
    typingPause: @escaping @Sendable () async -> Void = {
      try? await Task.sleep(for: .milliseconds(400))
    }
  ) {
    self.noteApps = noteApps
    self.access = access
    self.signsIn = signsIn
    self.typingPause = typingPause
    let existing = noteApps.setup[.notion]
    isChange = existing?.isOn == true
    parts = existing?.parts ?? NoteParts()
    page = existing.map { Page(place: $0.meetings, parent: nil) }
    saved = Self.account(status)
    take(Self.workspace(status))
  }

  /// The window is on screen. For the first setup the browser opens at once.
  func opened() {
    guard !isOpen, !isStopped else { return }
    isOpen = true
    follow()
    if signIn.isBusy {
      attempt = .signIn
    } else if signsIn || (saved == .signedOut && !isChange) {
      startSignIn()
    }
  }

  /// Ends the wait for the browser. An answer that comes after this changes nothing here.
  func stop() {
    isStopped = true
    stopReading()
    signIn.cancel()
  }

  // MARK: - The account

  private var signIn: NotionSignInCoordinator { access.signIn }

  var account: Account {
    switch signIn.phase {
    case .waitingForBrowser: return .waiting
    case .finishing: return .finishing
    case .signedIn(let workspace) where attempt == .signIn:
      return .ready(workspace: workspace.name)
    case .notAllowed where attempt == .signIn: return .notAllowed
    case .failed(let reason) where attempt != nil: return .failed(reason)
    case .idle, .signedIn, .notAllowed, .failed: return saved
    }
  }

  private var isSignedIn: Bool {
    if case .ready = saved { true } else { false }
  }

  var signOutUnconfirmed: Bool { signIn.signOutUnconfirmed }

  func startSignIn() {
    attempt = .signIn
    signIn.start()
  }

  func openBrowserAgain() { signIn.openBrowserAgain() }

  func cancelSignIn() { signIn.cancel() }

  /// After a sign-in that did not work it starts again. After anything else the sign-in is read
  /// again, and the browser opens only when there is none.
  func tryAgain() async {
    let last = attempt
    if last == .signIn { return startSignIn() }
    attempt = nil
    await readAccount()
    if last == nil, saved == .signedOut, !signIn.isBusy, !isStopped { startSignIn() }
  }

  /// The page belongs to the old workspace, so another one must be chosen before Turn on or Save.
  func useAnotherWorkspace() {
    guard !signIn.isBusy else { return }
    attempt = .signIn
    saved = .signedOut
    page = nil
    signIn.useAnotherWorkspace()
  }

  /// Turns the app off first, so that nothing waits for a sign-in that the user ended. The page,
  /// the parts and the clients stay.
  func signOut() async {
    guard case .ready = account else { return }
    if isChange || noteApps.setup[.notion]?.isInOtherWorkspace == true {
      guard keep({ $0[.notion]?.isOn = false }) else { return }
      isChange = false
    }
    attempt = nil
    saved = .signedOut
    await signIn.signOut()
    // A sign-in that started meanwhile is what counts now.
    guard attempt == nil else { return }
    if case .failed = signIn.phase { attempt = .signOut }
    await readAccount()
  }

  /// Runs `signInChanged` after each change of the coordinator's phase.
  private func follow() {
    withObservationTracking {
      _ = signIn.phase
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.isStopped else { return }
        self.follow()
        await self.signInChanged()
      }
    }
  }

  private func signInChanged() async {
    switch signIn.phase {
    case .waitingForBrowser, .finishing:
      return
    case .signedIn(let workspace):
      attempt = nil
      saved = .ready(workspace: workspace.name)
      take(workspace)
      // Another workspace turned the app off, or the first one turned it on again.
      let setup = noteApps.setup[.notion]
      isChange = setup?.isOn == true
      if page == nil, isChange, let mine = setup?.meetings, mine.workspaceID == workspace.id {
        page = Page(place: mine, parent: nil)
      }
      if page == nil { showPages() }
    case .idle, .notAllowed, .failed:
      await readAccount()
    }
  }

  private func readAccount() async {
    let phase = signIn.phase
    let status = await access.status()
    guard signIn.phase == phase else { return }
    saved = Self.account(status)
    take(Self.workspace(status))
  }

  /// In the browser the user can choose another workspace. A page is in one workspace only.
  private func take(_ workspace: NotionWorkspace?) {
    guard let id = workspace?.id, let mine = page?.place.workspaceID, mine != id else { return }
    page = nil
  }

  private static func account(_ status: NotionSessionStatus) -> Account {
    switch status {
    case .unreadable: .failed(.signInUnreadable)
    case .signedOut, .ended: .signedOut
    case .signedIn(let workspace, _): .ready(workspace: workspace.name)
    }
  }

  private static func workspace(_ status: NotionSessionStatus) -> NotionWorkspace? {
    switch status {
    case .unreadable, .signedOut: nil
    case .ended(let workspace), .signedIn(let workspace, _): workspace
    }
  }

  // MARK: - The page list

  /// The workspace that the list is from.
  var workspaceName: String {
    if case .ready(let workspace) = saved { workspace } else { "" }
  }

  var canPickPage: Bool { isSignedIn && !signIn.isBusy }

  func showPages() {
    guard !isPicking, !isStopped else { return }
    isPicking = true
    words = ""
    pages = nil
    listProblem = nil
    pageProblem = nil
    read()
  }

  /// Back to the setup, with the page as it was.
  func cancelPicking() {
    guard makingPageID == nil else { return }
    stopReading()
    isPicking = false
  }

  func search(_ words: String) {
    guard isPicking, makingPageID == nil else { return }
    let before = Self.query(self.words)
    self.words = words
    if Self.query(words) != before { read(afterTyping: true) }
  }

  func readAgain() { read() }

  /// Makes our page under this one. Only then Notion tells whether the user may write there.
  func choose(_ choice: NotionPageChoice) async {
    guard isPicking, makingPageID == nil, !readOnlyPageIDs.contains(choice.id), !isStopped else {
      return
    }
    let wasReading = isReading
    stopReading()
    makingPageID = choice.id
    pageProblem = nil
    let answer = await access.makeRoot(NoteAppSetupModel.meetingsFolderName, choice)
    makingPageID = nil
    guard !isStopped else { return }
    switch answer {
    case .success(let place):
      page = Page(place: place, parent: choice.title)
      isPicking = false
      return
    case .failure(.placeReadOnly):
      readOnlyPageIDs.insert(choice.id)
      pageProblem = String(localized: NotionSetupCopy.chooseWritablePage)
    case .failure(.unclear):
      pageProblem = String(localized: NotionSetupCopy.unclearPage)
    case .failure(let reason):
      pageProblem = MeetingSendCopy.placeWords(
        reason, Self.about(place: choice.title), making: true)
      await signInMayBeOver(reason)
    }
    if wasReading { read() }
  }

  /// The new question replaces the one before it.
  private func read(afterTyping: Bool = false) {
    guard isPicking, !isStopped else { return }
    reading?.cancel()
    question += 1
    isReading = true
    reading = Task { [weak self, access, typingPause, question, query = Self.query(words)] in
      if afterTyping { await typingPause() }
      guard !Task.isCancelled else { return }
      let answer = await access.pages(query)
      await self?.take(answer, to: question)
    }
  }

  private func stopReading() {
    reading?.cancel()
    reading = nil
    question += 1
    isReading = false
  }

  /// The answer to an older question is dropped. A cancelled one can hold a part of the pages.
  private func take(
    _ answer: Result<[NotionPageChoice], NoteSendFailure>, to asked: Int
  ) async {
    guard asked == question, isPicking, !isStopped else { return }
    isReading = false
    switch answer {
    case .success(let found):
      listProblem = nil
      pages = found.filter { !isInUse($0) }
    case .failure(let reason):
      pages = nil
      listProblem = MeetingSendCopy.placeWords(reason, Self.about(place: ""), making: false)
      await signInMayBeOver(reason)
    }
  }

  /// The page that gets the notes now is no place for another one.
  private func isInUse(_ choice: NotionPageChoice) -> Bool {
    let place = NotePlace.notion(pageID: choice.id, name: choice.title)
    return [noteApps.setup[.notion]?.meetings, page?.place].contains {
      $0?.isSamePlace(as: place) == true
    }
  }

  private func signInMayBeOver(_ reason: NoteSendFailure) async {
    if reason == .signInNeeded || reason == .signInUnreadable { await readAccount() }
  }

  /// Nil without words.
  private static func query(_ words: String) -> String? {
    let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
    return words.isEmpty ? nil : words
  }

  // MARK: - Saving

  /// The sample note for the chosen parts.
  var sample: MeetingNote? { NoteAppSetupModel.sample(parts: parts) }

  /// Only Turn on needs a sign-in. When the app is on, the parts can be changed without one.
  var canSave: Bool { page != nil && !parts.isEmpty && (isChange || isSignedIn) }

  /// False: nothing is saved, and the window stays open.
  func save() -> Bool {
    guard canSave, let page else { return false }
    return keep {
      $0[.notion] = .init(isOn: true, parts: parts, meetings: page.place)
    }
  }

  /// The sign-in, the page, sent notes and client rules stay.
  func turnOff() -> Bool {
    keep { $0[.notion]?.isOn = false }
  }

  private func keep(_ change: (inout NoteAppsSetup) -> Void) -> Bool {
    let ok = noteApps.save(change)
    problem = ok ? nil : NoteAppsCopy.saveFailed
    return ok
  }

  /// For the words that `MeetingSendCopy` has for Notion.
  nonisolated static func about(place: String) -> MeetingNoteSender.Line.About {
    .init(app: .notion, place: place, action: nil, canChoosePlace: false)
  }
}
