import AppKit
import EnviousWisprCore
import EnviousWisprNoteApps
import EnviousWisprStorage
import Foundation
import Network
import os

/// Sends a meeting's note to a notes app and records it (#5652). The only caller of an adapter.
///
/// - Our record says `writing` on disk before anything is written outside. After a crash, a quit
///   or a lost answer we therefore search for the note first and never make a second one.
/// - Text that somebody typed in the other app is replaced or removed only after a yes.
/// - Everything asked for one meeting and app runs in order, and each step reads the record
///   again when it starts, so a second click finds the first one's result and does nothing.
/// - One write per app at a time.
@MainActor
@Observable
final class MeetingNoteSender {
  struct Dependencies {
    var destinations: [NoteApp: any NoteDestination]
    /// The setup, or nil when its file cannot be used now.
    var setup: @MainActor () -> NoteAppsSetup?
    /// Saves that a folder or a page of the setup was gone and is there again, at another address.
    var placeMadeAgain: @MainActor (_ gone: NotePlace, _ made: NotePlace) -> Void = { _, _ in }
    /// False for a meeting that is gone or being deleted.
    var exists: @MainActor (UUID) -> Bool
    /// What the meeting page shows now. Nil: not known, or the meeting is still in work.
    var source: @MainActor (UUID) -> MeetingNoteSource?
    /// Saves what the user typed. False: something could not be saved.
    var flushTyping: @MainActor (UUID) async -> Bool
    /// Whether a rule sends this meeting, whose record we hold. `forWriting`: we write next, so
    /// typing that is not saved must stop it.
    var decide: @MainActor (UUID, SentNotes, _ forWriting: Bool) -> SendDecision.Decision = {
      _, _, _ in .nothing
    }
    /// `decide` may soon answer something else for this meeting, without the user.
    var isUndecided: @MainActor (UUID) -> Bool = { _ in false }
    /// The meetings that a rule may still send. Nil: no rule sends anything by itself.
    var automaticMeetings: @MainActor () -> [UUID]? = { nil }
    /// When a meeting gets too old to be sent by itself. Nil: there is no such meeting.
    var automaticEnds: @MainActor (UUID) -> Date? = { _ in nil }
    /// Reads again what a rule needs and nobody reports, before a note goes by itself.
    var refreshRules: @MainActor () async -> Void = {}
    var records: MeetingNoteRecords
    /// Opens a note, or shows the file when no app takes the address.
    var show: @MainActor (URL, _ orFile: URL?) -> Void
    var showApp: @MainActor (NoteApp) -> Void
    /// Calls back whenever something that stopped a send may be over. Asked for once, when the
    /// first note waits or a rule sends by itself. The answer is kept as long as the sender.
    var watch: @MainActor (@escaping @MainActor () -> Void) -> AnyObject?
    var now: @MainActor () -> Date = { Date() }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var emit: @MainActor (MeetingNoteSentTelemetry) -> Void
    var log: @MainActor (String) -> Void
  }

  /// One line under a meeting's title. The page owns its words and buttons.
  enum Line: Equatable {
    struct About: Equatable {
      let app: NoteApp
      /// The folder or page as the user reads it. Empty: the vault itself, or not known.
      let place: String
      /// What was asked for, or done last. Nil: the note is there and nothing was asked.
      let action: PendingNote.Action?
      /// False: the note is there already, so choosing another folder changes nothing.
      let canChoosePlace: Bool
      /// False: the app is off, so nothing new is sent to it.
      var isOn = true
      /// It is the page that all our other pages are in, so only the setup can choose another one.
      var isRootPage = false
      /// The app has no trash for this note.
      var removesForGood = false
      /// It did not go, and it is still asked for.
      var canCancel = false
      /// It has started and can still happen, so nothing can be canceled: the line only closes.
      var canClose = false
    }

    /// Why a note that has a rule waits for a click.
    enum Reason {
      case declined, twoEvents, severalCompanies, notConfirmed, summaryOutOfDate, calendarOff
    }

    case sending(About)
    case saved(About)
    /// The meeting was changed here after it was sent.
    case changed(About)
    /// Changed on both sides: Keep it, Replace it.
    case conflict(About)
    /// Changed there: Remove, Keep it.
    case askRemove(About)
    /// The app cannot tell us about changes there. `About.action` says what would lose them.
    case cannotSeeChanges(About)
    /// It goes when the app can be reached: Try now, Cancel.
    case waiting(About)
    /// `client` is nil when the note would go to Meetings.
    case notByItself(About, client: String?, Reason)
    case excerptsOnly(About)
    /// An automatic note that will not go by itself any more, and why it did not go. The button
    /// for that reason sends it.
    case notSent(About, NoteSendFailure)
    /// It may have been saved: Open, Send again, close.
    case unclear(About)
    /// Sending again may make a second copy: Send again, Cancel.
    case secondCopy(About)
    case noteGone(About)
    case folderGone(About)
    case vaultGone(About)
    case signIn(About)
    case signInUnreadable(About)
    case placeReadOnly(About)
    case blockedByAdmin(About)
    case permissionRefused(About)
    case noteLocked(About)
    /// The note in Notion has the user's own pages in it, which an update would delete.
    case holdsPages(About)
    case otherWorkspace(About)
    /// The note has the user's own pictures or files in it, which an update would delete.
    case holdsFiles(About)
    case tooLarge(About)
    case appChanged(About)
    case typingNotSaved(About)
    /// Not written. After an update the old note is still there.
    case failed(About)
  }

  enum MenuState: Equatable {
    case notSetUp, canSend, sending
    /// Send is there, but disabled: the meeting has nothing to send now, or the line on its page
    /// asks what to do with a note that may be there.
    case cannotSendNow
    case sent(canUpdate: Bool)
    /// Our record of this meeting cannot be read, or a newer build wrote it.
    case readOnly
  }

  private struct Key: Hashable {
    let meeting: UUID
    let app: NoteApp
  }

  private enum Question: Equatable {
    case replace, remove, removeForGood, replaceUnseen, removeUnseen
    /// Names the place where Send again puts the note.
    case secondCopy(NotePlace)
  }

  /// One try to carry out a request.
  private struct Attempt {
    var request: PendingNote
    /// The place that the user chose after a write to `request.place` that may have happened.
    /// Nothing is written there before we know that the first place has no note.
    var newPlace: NotePlace?
    /// The user pressed Send again. When we still cannot tell, we ask about a second copy.
    var isSendAgain = false
    /// The user agreed to lose the changes made in the other app.
    var confirmed = false
    /// A write that got no answer and is proven absent may be made once more.
    var mayRepeat = true
    /// The problem that was reported before this try, so the same one is not reported again.
    var reported: NoteSendFailure?
    /// The problem that stood before this try: the same one again keeps its date.
    var earlier: NoteProblem?
  }

  /// What the page and the menu ask about a meeting's content at every redraw. To work it out we
  /// read the whole transcript, so it is kept until the content changes.
  private struct Content {
    let hash: String
    /// False: no chosen part has text.
    let hasNote: Bool
    let isCurrent: OSAllocatedUnfairLock<Bool>
  }

  /// How often we try again by ourselves. Then the next change around us does it.
  static let retryDelays: [Duration] = [.seconds(60), .seconds(300), .seconds(1800)]

  /// Our records of the meetings that somebody looked at. Ahead of the disk only while a save
  /// has failed.
  private var records: [UUID: SentNotes] = [:]
  private var readOnly: Set<UUID> = []
  private var sending: [Key: PendingNote.Action] = [:]
  private var questions: [Key: Question] = [:]
  /// Notes saved in this app session whose line nobody has left yet, and by what.
  private var newlySaved: [Key: PendingNote.Action] = [:]
  private var jobs: [Key: [UUID: Task<Void, Never>]] = [:]
  /// Tells the views that a `Content` they used is out of date.
  private var contentChanges = 0

  @ObservationIgnored private let deps: Dependencies
  @ObservationIgnored private var contents: [UUID: [NoteParts: Content]] = [:]
  @ObservationIgnored private var lastJob: [Key: Task<Void, Never>] = [:]
  @ObservationIgnored private var queuedLooks: Set<Key> = []
  /// Clicks on Send whose turn has not come.
  @ObservationIgnored private var queuedSends: [Key: Int] = [:]
  @ObservationIgnored private var loads: [UUID: Task<Void, Never>] = [:]
  /// The attempt that our file names. Another one there means that the file is not ours to change.
  @ObservationIgnored private var attemptOnDisk: [Key: UUID] = [:]
  /// Written outside, but our record of it could not be saved yet.
  @ObservationIgnored private var unrecorded: [Key: PendingNote] = [:]
  @ObservationIgnored private var outside: Set<Key> = []
  @ObservationIgnored private var busyApps: Set<NoteApp> = []
  @ObservationIgnored private var turns: [NoteApp: [CheckedContinuation<Void, Never>]] = [:]
  @ObservationIgnored private var retries: [Key: (tried: Int, timer: Task<Void, Never>?)] = [:]
  @ObservationIgnored private var watcher: AnyObject?
  @ObservationIgnored private var isWatching = false

  init(dependencies: Dependencies) {
    deps = dependencies
  }

  // MARK: - What the page and the menu show

  func lines(for meetingID: UUID) -> [Line] {
    guard let record = shownRecord(meetingID), !readOnly.contains(meetingID) else { return [] }
    let decision = decide(meetingID)
    return NoteApp.allCases.compactMap {
      line(Key(meeting: meetingID, app: $0), record[$0] ?? SentNote(), decision)
    }
  }

  func menuState(_ meetingID: UUID, _ app: NoteApp) -> MenuState {
    let key = Key(meeting: meetingID, app: app)
    let record = shownRecord(meetingID)
    if readOnly.contains(meetingID) { return .readOnly }
    if sending[key] != nil { return .sending }
    let note = record?[app]
    if let receipt = note?.receipt {
      return .sent(canUpdate: note?.pending == nil && changedHash(key, since: receipt) != nil)
    }
    guard let parts = partsNow(app) else { return .notSetUp }
    if note?.pending?.phase == .writing {
      return note?.problem == nil ? .sending : .cannotSendNow
    }
    return record != nil && content(meetingID, parts)?.hasNote == true ? .canSend : .cannotSendNow
  }

  /// True while a note is on its way: a relaunch waits.
  var hasWorkInFlight: Bool { !jobs.isEmpty }

  /// The user left the meeting's page: its "Saved" lines and open questions go.
  func pageLeft(_ meetingID: UUID) {
    for key in keys(meetingID) {
      newlySaved[key] = nil
      questions[key] = nil
    }
    contents[meetingID] = nil
    // Perhaps the file can be read the next time.
    if readOnly.remove(meetingID) != nil { records[meetingID] = nil }
  }

  private func line(_ key: Key, _ note: SentNote, _ decision: SendDecision.Decision) -> Line? {
    let request = asked(key, decision)
    let place = request?.place ?? note.receipt?.place
    let about = Line.About(
      app: key.app, place: place?.displayName ?? "",
      action: request?.action ?? newlySaved[key] ?? (note.receipt == nil ? .create : nil),
      canChoosePlace: request?.action == .create, isOn: isOn(key.app),
      isRootPage: rootPage.map { place?.isSamePlace(as: $0) == true } ?? false,
      canCancel: note.pending?.phase == .wanted, canClose: note.pending?.phase == .writing)
    if let action = sending[key] { return .sending(asking(about, action)) }
    // Nothing of ours is there, and the user turned the app off.
    if isOff(key.app), note.receipt == nil, note.pending?.phase != .writing,
      !(isInOtherWorkspace(key.app) && note.problem?.reason == .otherWorkspace)
    {
      return nil
    }
    switch questions[key] {
    case .replace: return .conflict(about)
    case .remove: return .askRemove(about)
    case .removeForGood:
      var about = about
      about.removesForGood = true
      return .askRemove(about)
    case .replaceUnseen: return .cannotSeeChanges(asking(about, .update))
    case .removeUnseen: return .cannotSeeChanges(asking(about, .remove))
    case .secondCopy(let place):
      return .secondCopy(
        Line.About(
          app: key.app, place: place.displayName, action: about.action, canChoosePlace: true))
    case nil: break
    }
    if let reason = note.problem?.reason {
      if request?.isFromRule == true, owed(key, decision) == nil, !deps.isUndecided(key.meeting) {
        return .notSent(about, reason)
      }
      // Nothing waits to go by itself.
      if note.pending == nil, reason.retriesByItself { return .notSent(about, reason) }
      return line(for: reason, about, mayBeThere: note.pending?.phase == .writing)
    }
    if let pending = note.pending {
      return pending.phase == .writing ? .sending(about) : .waiting(about)
    }
    if let receipt = note.receipt {
      if let hash = changedHash(key, since: receipt), hash != note.keptHash {
        return .changed(about)
      }
      return newlySaved[key] != nil ? .saved(about) : nil
    }
    guard case .waits(let waiting) = decision, waiting.app == key.app else { return nil }
    return line(for: waiting)
  }

  private func line(for waiting: SendDecision.Waiting) -> Line {
    let about = Line.About(
      app: waiting.app, place: waiting.place.displayName, action: .create, canChoosePlace: true)
    let reason: Line.Reason
    switch waiting.reason {
    case .summaryExcerpts: return .excerptsOnly(about)
    case .declined: reason = .declined
    case .twoEvents: reason = .twoEvents
    case .moreThanOneCompany: reason = .severalCompanies
    case .notConfirmed: reason = .notConfirmed
    case .summaryOutOfDate: reason = .summaryOutOfDate
    case .calendarOff: reason = .calendarOff
    }
    return .notByItself(about, client: waiting.client, reason)
  }

  private func asking(_ about: Line.About, _ action: PendingNote.Action) -> Line.About {
    Line.About(app: about.app, place: about.place, action: action, canChoosePlace: false)
  }

  /// `mayBeThere`: the outside write may have happened, so the user looks there first.
  private func line(for reason: NoteSendFailure, _ about: Line.About, mayBeThere: Bool) -> Line {
    switch reason {
    case .offline, .serverUnavailable: mayBeThere ? .unclear(about) : .waiting(about)
    case .unclear: .unclear(about)
    case .vaultMissing: .vaultGone(about)
    case .folderMissing: .folderGone(about)
    case .permissionRefused: .permissionRefused(about)
    case .signInNeeded: .signIn(about)
    case .signInUnreadable: .signInUnreadable(about)
    case .blockedByAdmin: .blockedByAdmin(about)
    case .placeReadOnly: .placeReadOnly(about)
    case .noteLocked: .noteLocked(about)
    case .holdsPages: .holdsPages(about)
    case .otherWorkspace: .otherWorkspace(about)
    case .holdsFiles: .holdsFiles(about)
    case .tooLarge: .tooLarge(about)
    case .appChanged: .appChanged(about)
    case .typingNotSaved: .typingNotSaved(about)
    case .writeFailed, .recordNotSaved: .failed(about)
    case .noteMissing: .noteGone(about)
    }
  }

  // MARK: - What the Meetings list shows

  /// The new notes that did not arrive and need the user. Reads only what is in memory; the
  /// launch look has read the record of every unfinished note.
  func failures() -> [MeetingNoteFailure] {
    records.flatMap { meetingID, record -> [MeetingNoteFailure] in
      guard !readOnly.contains(meetingID), deps.exists(meetingID) else { return [] }
      return NoteApp.allCases.compactMap { app in
        let key = Key(meeting: meetingID, app: app)
        guard isOn(app) || isInOtherWorkspace(app), sending[key] == nil,
          let pending = record[app]?.pending, pending.action == .create,
          let problem = record[app]?.problem
        else { return nil }
        let mayBeThere = pending.phase == .writing
        var at = problem.at
        // A note that only waits is left out, unless no rule will send it any more.
        if !mayBeThere, problem.reason.retriesByItself {
          guard pending.isFromRule, owed(key) == nil, !deps.isUndecided(meetingID) else {
            return nil
          }
          // It failed when its time ended, not when it began to wait. A Close in between was
          // for other notes.
          if let end = deps.automaticEnds(meetingID), end <= deps.now() { at = max(at, end) }
        }
        return MeetingNoteFailure(
          meetingID: meetingID, app: app, at: at, couldNotConfirm: mayBeThere)
      }
    }
  }

  // MARK: - What the user asks for

  /// Takes the place of a request that did not go: nothing was written for it.
  func send(_ meetingID: UUID, app: NoteApp, place: NotePlace, parts: NoteParts) {
    guard place.app == app else { return }
    perform(meetingID, app, isSend: true) { sender, key in
      let note = sender.entry(key)
      guard note.pending?.phase != .writing, note.receipt == nil, sender.isOn(app),
        let request = sender.newRequest(key, place: place, parts: parts)
      else { return }
      await sender.start(key, request)
    }
  }

  func update(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard let receipt = sender.entry(key).receipt, let request = sender.updateRequest(key),
        sender.changedHash(key, since: receipt) != nil
      else { return }
      await sender.start(key, request)
    }
  }

  /// Keep it, after changes on both sides. The line comes back when the meeting changes again.
  func keepTheirs(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard sender.takeQuestion(key, .replace, .replaceUnseen),
        let receipt = sender.entry(key).receipt
      else { return }
      let hash = sender.changedHash(key, since: receipt)
      await sender.change(key) { $0.keptHash = hash }
    }
  }

  func replaceTheirs(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard sender.takeQuestion(key, .replace, .replaceUnseen),
        let request = sender.updateRequest(key)
      else { return }
      await sender.start(key, request, confirmed: true)
    }
  }

  /// Undo, and Remove in the menu.
  func undo(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard let request = sender.removeRequest(key) else { return }
      await sender.start(key, request)
    }
  }

  func confirmRemove(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard sender.takeQuestion(key, .remove, .removeForGood, .removeUnseen),
        let request = sender.removeRequest(key)
      else { return }
      await sender.start(key, request, confirmed: true)
    }
  }

  func keepNote(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      _ = sender.takeQuestion(key, .remove, .removeForGood, .removeUnseen)
    }
  }

  /// Stops a note that waits, and keeps it from going by itself later. A write that has started
  /// is not stopped.
  func cancel(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      if sender.takeSecondCopy(key) != nil { return }
      let note = sender.entry(key)
      let request = sender.asked(key)
      guard note.pending?.phase != .writing, request != nil || note.problem != nil else { return }
      sender.stopRetrying(key)
      let saved = await sender.change(key) {
        $0.pending = nil
        $0.problem = nil
        if $0.receipt == nil { $0.stoppedAt = sender.deps.now() }
      }
      // While it only waited, no row was sent. This is its end.
      if saved != .superseded, let request, let reason = note.problem?.reason,
        reason.retriesByItself
      {
        sender.report(key, request, .failed, reason)
      }
    }
  }

  /// Does again what did not work.
  func tryNow(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      let note = sender.entry(key)
      if let request = sender.requestToRepeat(key) {
        await sender.start(key, request)
      } else if note.problem != nil, note.receipt != nil {
        await sender.openNote(key)
      }
    }
  }

  /// In the unclear state: searches first, and asks when we still cannot tell. For a note that
  /// is gone in the other app: makes a new one.
  func sendAgain(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      let note = sender.entry(key)
      if let pending = note.pending {
        guard pending.phase == .writing else { return }
        await sender.start(key, pending.byUser(), isSendAgain: true)
      } else if note.problem?.reason == .noteMissing, sender.isOn(app) {
        await sender.replaceMissing(key)
      }
    }
  }

  /// The user can have put the note back since we saw that it is gone. Then there is no second one.
  private func replaceMissing(_ key: Key) async {
    await followVault(key)
    guard let receipt = entry(key).receipt, let destination = deps.destinations[key.app] else {
      return
    }
    switch await destination.version(of: receipt) {
    case .missing:
      guard let request = newRequest(key, place: receipt.place, parts: receipt.parts) else {
        return
      }
      await start(key, request)
    case .version, .unknown(.unclear): await openNote(key)
    case .unknown(let reason):
      await change(key) { $0.problem = NoteProblem(reason: reason, at: deps.now()) }
    }
  }

  /// The user accepts that there may be two notes: a new attempt with its own marker.
  func confirmSendAgain(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard let place = sender.takeSecondCopy(key), let pending = sender.entry(key).pending else {
        return
      }
      await sender.start(key, pending.byUser(id: UUID(), phase: .wanted, place: place))
    }
  }

  /// The user found the note there, or does not want it any more. Changes nothing outside.
  func closeUnclear(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard sender.entry(key).pending?.phase == .writing else { return }
      sender.questions[key] = nil
      sender.stopRetrying(key)
      await sender.change(key) {
        $0.pending = nil
        $0.problem = nil
        $0.stoppedAt = sender.deps.now()
      }
    }
  }

  func chooseAnotherPlace(_ meetingID: UUID, _ place: NotePlace) {
    perform(meetingID, place.app, isSend: true) { sender, key in
      guard let request = sender.requestToRepeat(key), request.action == .create else { return }
      await sender.start(key, request, in: place)
    }
  }

  func createMissingFolder(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard let request = sender.requestToRepeat(key), request.action == .create else { return }
      switch await sender.makePlace(named: request.place.lastName, beside: request.place) {
      case .success(let place):
        // Else the next note of this client asks for the old one again.
        if !place.isSamePlace(as: request.place) {
          sender.deps.placeMadeAgain(request.place, place)
        }
        await sender.start(key, request, in: place)
      case .failure(let reason):
        await sender.change(key) { $0.problem = sender.problem(reason, after: $0.problem) }
      }
    }
  }

  func sendWithoutTranscript(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in
      guard let request = sender.requestToRepeat(key) else { return }
      var parts = request.parts
      parts.transcript = false
      guard !parts.isEmpty else { return }
      await sender.start(key, request.byUser(parts: parts))
    }
  }

  func open(_ meetingID: UUID, _ app: NoteApp) {
    perform(meetingID, app) { sender, key in await sender.openNote(key) }
  }

  private func openNote(_ key: Key) async {
    await followVault(key)
    guard let receipt = entry(key).receipt, let destination = deps.destinations[key.app] else {
      return deps.showApp(key.app)
    }
    var problem: NoteSendFailure?
    switch await destination.opening(receipt) {
    case .open(let url, let file): deps.show(url, file)
    case .shown: break
    case .missing: problem = .noteMissing
    // There are two copies of it, and only the user can tell which one is the note.
    case .failed(.unclear): deps.showApp(key.app)
    case .failed(let reason): problem = reason
    }
    // A request that waits keeps its own problem.
    let note = entry(key)
    guard note.pending == nil, note.problem?.reason != problem else { return }
    await change(key) {
      $0.problem = problem.map { NoteProblem(reason: $0, at: deps.now()) }
    }
  }

  /// When the vault of a sent note is gone, the user can have chosen it again at its new place.
  private func followVault(_ key: Key) async {
    guard let destination = deps.destinations[key.app], let receipt = entry(key).receipt,
      let chosen = deps.setup()?[key.app]?.meetings,
      let place = receipt.place.moved(toVaultOf: chosen),
      await destination.version(of: receipt) == .unknown(.vaultMissing)
    else { return }
    var found = receipt
    found.place = place
    guard case .version = await destination.version(of: found) else { return }
    await change(key) { $0.receipt = found }
  }

  /// Where the note is, or where it was to go.
  func place(of meetingID: UUID, _ app: NoteApp) -> NotePlace? {
    let key = Key(meeting: meetingID, app: app)
    return asked(key)?.place ?? entry(key).receipt?.place
  }

  /// The folders or pages that Change… offers.
  func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure> {
    await deps.destinations[place.app]?.places(near: base(for: place)) ?? .failure(.writeFailed)
  }

  func makePlace(named name: String, beside place: NotePlace) async
    -> Result<NotePlace, NoteSendFailure>
  {
    let base = base(for: place)
    if let rootPage, base == rootPage,
      name.caseInsensitiveCompare(rootPage.displayName) == .orderedSame
    {
      return .success(rootPage)
    }
    return await deps.destinations[place.app]?.makePlace(named: name, beside: base)
      ?? .failure(.writeFailed)
  }

  /// The Notion page from the setup. All our other pages there are in it.
  private var rootPage: NotePlace? { deps.setup()?[.notion]?.meetings }

  /// Where the list of folders starts and where a new one goes. A Notion page lists only the
  /// pages in it, and the page of a note can be gone, so there it is always the root page.
  private func base(for place: NotePlace) -> NotePlace {
    guard case .notion = place else { return place }
    return rootPage ?? place
  }

  // MARK: - Looking again

  /// Something about the meeting may be new. Goes on with what is owed, waits or got no answer.
  func look(_ meetingID: UUID) {
    for app in NoteApp.allCases where deps.destinations[app] != nil {
      let key = Key(meeting: meetingID, app: app)
      guard queuedLooks.insert(key).inserted else { continue }
      perform(meetingID, app) { sender, key in await sender.goOn(key) }
    }
  }

  /// The meeting has a transcript and, when one was asked for, its summary, or the summary could
  /// not be written.
  func contentReady(_ meetingID: UUID) { look(meetingID) }

  /// Something around us changed: the app is in front, the Mac woke, a disk or the network is
  /// back, or the setup or the calendar access is new.
  func lookAtWaiting() {
    let waiting = records.filter { meetingID, record in
      NoteApp.allCases.contains {
        record[$0]?.pending != nil || record[$0]?.problem != nil
          || unrecorded[Key(meeting: meetingID, app: $0)] != nil
      }
    }
    lookAtAutomatic(and: Array(waiting.keys))
  }

  /// Once per launch: goes on with the notes that were not finished, and with the meetings that
  /// became ready while the app was closed.
  func launch(_ meetingIDs: [UUID]) async {
    lookAtAutomatic(and: await deps.records.unfinished(among: meetingIDs))
  }

  private func lookAtAutomatic(and others: [UUID]) {
    let automatic = deps.automaticMeetings()
    if automatic != nil { startWatching() }
    for meetingID in Set(others).union(automatic ?? []) { look(meetingID) }
  }

  /// The meeting is being deleted. Returns once nothing more is written for it. A note that was
  /// already sent stays in the other app.
  func cancelAndWait(_ meetingID: UUID) async {
    var writing: [Task<Void, Never>] = []
    for key in keys(meetingID) {
      let mine = jobs[key].map { Array($0.values) } ?? []
      for job in mine { job.cancel() }
      if outside.contains(key) { writing += mine }
      stopRetrying(key)
    }
    forget(meetingID)
    for job in writing { await job.value }
    forget(meetingID)
  }

  private func forget(_ meetingID: UUID) {
    records[meetingID] = nil
    readOnly.remove(meetingID)
    for key in keys(meetingID) {
      questions[key] = nil
      newlySaved[key] = nil
      attemptOnDisk[key] = nil
      unrecorded[key] = nil
    }
    contents[meetingID] = nil
  }

  private func goOn(_ key: Key) async {
    // The note is there and only our record is behind.
    if unrecorded[key] != nil, await change(key, { _ in }) != .yes { return }
    guard var request = asked(key) else { return }
    // Send takes the place of a new note that did not go. That note must not go first, to the
    // folder of before.
    if queuedSends[key] != nil, request.action == .create, !request.mayBeThere { return }
    // After a sign-in to another workspace the note that the user sent stays, and Notion's answer
    // says why it waits. A rule asks again by itself.
    let staysForUser = isInOtherWorkspace(key.app) && !request.isFromRule
    if isOff(key.app), !request.mayBeThere, request.action != .remove, !staysForUser {
      return await drop(key)
    }
    if request.isFromRule, owed(key) == nil { return }
    let earlier = entry(key).problem
    let reason = earlier?.reason
    // The folder was the problem, and the rule names another one now.
    let isElsewhere =
      request.isFromRule && (reason == .folderMissing || reason == .placeReadOnly)
      && entry(key).pending.map { !$0.place.isSamePlace(as: request.place) } == true
    guard request.mayBeThere || isElsewhere || reason?.mayPassByItself != false else { return }
    if request.isFromRule {
      await deps.refreshRules()
      let isTypingSaved = await deps.flushTyping(key.meeting)
      // What the user typed last can change the answer. When it is not saved, the rule must still
      // ask for the note, or there is no failure to tell about.
      guard let latest = owed(key, forWriting: isTypingSaved) else { return }
      request = latest
      guard isTypingSaved else {
        return await fail(
          key, Attempt(request: request, reported: reason, earlier: earlier), .typingNotSaved)
      }
    }
    var attempt = Attempt(request: request, reported: reason, earlier: earlier)
    if case .secondCopy(let place) = questions[key], place != request.place {
      attempt.newPlace = place
    }
    await run(key, attempt)
  }

  private func drop(_ key: Key) async {
    stopRetrying(key)
    guard entry(key).pending != nil || entry(key).problem != nil else { return }
    await change(key) {
      $0.pending = nil
      $0.problem = nil
    }
  }

  // MARK: - Sending

  /// Saves what the user asked for, so that it survives a quit, and does it. `place`: where the
  /// user wants the note now.
  private func start(
    _ key: Key, _ request: PendingNote, in place: NotePlace? = nil, confirmed: Bool = false,
    isSendAgain: Bool = false
  ) async {
    sending[key] = request.action
    defer { sending[key] = nil }
    questions[key] = nil
    stopRetrying(key)
    var attempt = Attempt(
      request: request, isSendAgain: isSendAgain, confirmed: confirmed,
      earlier: entry(key).problem)
    if let place, place != request.place {
      if request.mayBeThere {
        attempt.newPlace = place
      } else {
        attempt.request = request.byUser(place: place)
      }
    }
    let request = attempt.request
    switch await change(
      key,
      {
        $0.pending = request
        $0.problem = nil
        $0.stoppedAt = nil
        if request.action == .create { $0.receipt = nil }
      })
    {
    case .yes: await run(key, attempt)
    // Our file still says `writing` and a search writes nothing. Without one the note would count
    // as not sent, and the next try would make a second one.
    case .no where request.mayBeThere: await run(key, attempt)
    case .no: await fail(key, attempt, .recordNotSaved)
    case .superseded: break
    }
  }

  private func run(_ key: Key, _ attempt: Attempt) async {
    await takeTurn(key.app)
    defer { endTurn(key.app) }
    if attempt.request.mayBeThere {
      await find(key, attempt)
    } else {
      await write(key, attempt)
    }
  }

  /// Our own write may have happened: looks for the note by its marker.
  private func find(_ key: Key, _ attempt: Attempt) async {
    guard let destination = deps.destinations[key.app], !Task.isCancelled else { return }
    var attempt = attempt
    // The vault that the user chose can be the first one, moved: then the note is there.
    if let request = attempt.newPlace.map({ attempt.request.byUser(place: $0) }),
      case .found(let note) = await destination.find(request)
    {
      attempt.request = request
      return await land(key, attempt, note)
    }
    switch await destination.find(attempt.request) {
    case .found(let note): await land(key, attempt, note)
    case .absent where isOff(key.app): await drop(key)
    // The look that follows the rule's answer starts here again.
    case .absent where isRuleUndecided(key, attempt.request): break
    case .absent:
      guard attempt.mayRepeat, mayWriteAgain(key, attempt.request) else {
        return await fail(key, attempt, entry(key).problem?.reason ?? .writeFailed)
      }
      attempt.mayRepeat = false
      attempt.isSendAgain = false
      if let place = attempt.newPlace {
        attempt.newPlace = nil
        attempt.request = attempt.request.byUser(phase: .wanted, place: place)
        let request = attempt.request
        guard await change(key, { $0.pending = request }) != .superseded else { return }
      }
      await write(key, attempt)
    case .unknown(let reason):
      if let place = attempt.newPlace {
        questions[key] = .secondCopy(place)
      } else if attempt.isSendAgain, reason == .unclear || reason.retriesByItself {
        questions[key] = .secondCopy(attempt.request.place)
      }
      await markUnclear(key, attempt, reason)
    }
  }

  private func isRuleUndecided(_ key: Key, _ request: PendingNote) -> Bool {
    !request.byClick && owed(key) == nil && deps.isUndecided(key.meeting)
  }

  /// A click, or a rule that still asks for the same note.
  private func mayWriteAgain(_ key: Key, _ request: PendingNote) -> Bool {
    entry(key).stoppedAt == nil
      && (request.byClick || owed(key)?.place.isSamePlace(as: request.place) == true)
  }

  /// Record, outside write, receipt, line, telemetry: always in this order.
  private func write(_ key: Key, _ attempt: Attempt) async {
    guard let destination = deps.destinations[key.app], !Task.isCancelled else { return }
    sending[key] = attempt.request.action
    defer { sending[key] = nil }
    if attempt.request.action != .create { await followVault(key) }
    var attempt = attempt
    let receipt = entry(key).receipt
    guard attempt.request.action == .create || receipt != nil else { return await drop(key) }
    var note: MeetingNote?

    if attempt.request.action != .remove {
      guard await deps.flushTyping(key.meeting) else {
        return await fail(key, attempt, .typingNotSaved)
      }
      if !attempt.request.byClick {
        // The user clicked while this note was made ready or waited for its turn. The click has
        // its own folder, and it is next.
        guard queuedSends[key] == nil else { return }
        // The content chosen now, not when this note began to wait for its turn.
        guard let owed = owed(key, forWriting: true),
          owed.place.isSamePlace(as: attempt.request.place)
        else { return }
        attempt.request.parts = owed.parts
      }
      guard let made = makeNote(key.meeting, attempt.request.parts) else {
        // No chosen part has text, so there is nothing to wait for.
        if deps.source(key.meeting) != nil { return await drop(key) }
        // The meeting is in work, for example during Transcribe again: the request waits.
        if entry(key).pending?.phase == .writing {
          await change(key) { $0.pending?.phase = .wanted }
        }
        return
      }
      note = made.note
      attempt.request.title = made.note.title
      attempt.request.sourceHash = made.hash
      attempt.request.plannedVersion =
        attempt.request.action == .create
        ? (destination as? any NoteVersionPredicting)?
          .version(holding: made.note, marker: attempt.request.id) : nil
    }
    if let receipt, attempt.request.action != .create, !attempt.confirmed {
      guard await isAsWeLeftIt(key, attempt, receipt, note, destination) else { return }
    }

    attempt.request.phase = .writing
    let request = attempt.request
    switch await change(
      key,
      {
        $0.pending = request
        $0.problem = nil
      })
    {
    case .yes: break
    case .no: return await fail(key, attempt, .recordNotSaved)
    case .superseded: return
    }
    guard !Task.isCancelled else { return }

    outside.insert(key)
    let answer: Answer =
      switch (request.action, note, receipt) {
      case (.create, let note?, _):
        Answer(await destination.create(note, attempt: request))
      case (.update, let note?, let receipt?):
        Answer(await destination.update(receipt, with: note, keepOldCopy: attempt.confirmed))
      case (.remove, _, let receipt?): Answer(await destination.remove(receipt))
      // Checked above: there is a note to write or a receipt to work on.
      default: .nothingWritten(.writeFailed)
      }
    outside.remove(key)

    switch answer {
    case .done(let written): await land(key, attempt, written)
    case .nothingWritten(let reason): await fail(key, attempt, reason)
    case .noAnswer: await lookAfterNoAnswer(key, attempt)
    }
  }

  /// An adapter's answer to any of the three writes.
  private enum Answer {
    /// Nil: the note is gone, as asked.
    case done(WrittenNote?)
    case nothingWritten(NoteSendFailure)
    case noAnswer

    init(_ write: NoteWrite) {
      self =
        switch write {
        case .written(let note): .done(note)
        case .nothingWritten(let reason): .nothingWritten(reason)
        case .noAnswer: .noAnswer
        }
    }

    init(_ removal: NoteRemoval) {
      self =
        switch removal {
        case .removed, .missing: .done(nil)
        case .notRemoved(let reason): .nothingWritten(reason)
        case .noAnswer: .noAnswer
        }
    }
  }

  private func lookAfterNoAnswer(_ key: Key, _ attempt: Attempt) async {
    var attempt = attempt
    if attempt.request.action == .create { return await find(key, attempt) }
    // The note's version tells whether an update or a removal happened. `write` reads it.
    guard attempt.mayRepeat else { return await markUnclear(key, attempt, .unclear) }
    attempt.mayRepeat = false
    attempt.confirmed = false
    await write(key, attempt)
  }

  /// Update and Remove go on only when nobody changed the note since we wrote it. `note` is what
  /// an update writes.
  private func isAsWeLeftIt(
    _ key: Key, _ attempt: Attempt, _ receipt: NoteReceipt, _ note: MeetingNote?,
    _ destination: any NoteDestination
  ) async -> Bool {
    let isRemoval = attempt.request.action == .remove
    let afterUpdate = note.flatMap {
      (destination as? any NoteVersionPredicting)?.version(holding: $0, marker: receipt.markerID)
    }
    switch await destination.version(of: receipt) {
    case .version(receipt.theirVersion): return true
    // Our own update did happen, and only its answer or our record of it was lost.
    case .version(let there) where there == afterUpdate:
      await land(
        key, attempt, WrittenNote(noteID: receipt.noteID, title: receipt.title, version: there))
    case .version where isRemoval:
      let isForGood = await destination.removesForGood(receipt)
      await ask(key, attempt, isForGood ? .removeForGood : .remove)
    case .version: await ask(key, attempt, .replace)
    case .unknown(.unclear): await ask(key, attempt, isRemoval ? .removeUnseen : .replaceUnseen)
    // The write that got no answer can still happen, for example on a slow disk.
    case .unknown(let reason) where attempt.request.phase == .writing:
      await markUnclear(key, attempt, reason)
    case .unknown(let reason): await fail(key, attempt, reason)
    case .missing where isRemoval: await land(key, attempt, nil)
    case .missing: await fail(key, attempt, .noteMissing)
    }
    return false
  }

  // MARK: - How a try ends

  /// It worked. `written` is nil for a removal.
  private func land(_ key: Key, _ attempt: Attempt, _ written: WrittenNote?) async {
    let request = attempt.request
    stopRetrying(key)
    let saved = await change(key) {
      // An updated note keeps the marker it was made with, and it is where we found it.
      let old = request.action == .update ? $0.receipt : nil
      $0.pending = nil
      $0.problem = nil
      $0.keptHash = nil
      $0.receipt = written.map {
        NoteReceipt(
          markerID: old?.markerID ?? request.id, noteID: $0.noteID,
          place: old?.place ?? request.place, title: $0.title, parts: request.parts,
          sourceHash: request.sourceHash, theirVersion: request.plannedVersion ?? $0.version,
          sentAt: deps.now())
      }
      if written == nil { $0.stoppedAt = deps.now() }
    }
    guard saved != .superseded else { return }
    questions[key] = nil
    newlySaved[key] = written == nil ? nil : request.action
    if saved == .yes {
      report(key, request, .done)
    } else {
      // Our file still says `writing`. The next look saves the receipt; after a relaunch it
      // finds the note.
      unrecorded[key] = request
    }
  }

  /// Nothing was written outside. The request stays in our record, with its place: a click goes
  /// on when its reason has gone away, and a rule's note also needs the rule to ask for it still.
  private func fail(_ key: Key, _ attempt: Attempt, _ why: NoteSendFailure) async {
    // `unclear` asks whether a note is there. Here we know that nothing was written.
    let reason = why == .unclear ? .writeFailed : why
    var request = attempt.request
    request.phase = .wanted
    let saved = await change(key) {
      $0.pending = reason != .noteMissing ? request : nil
      $0.problem = problem(reason, after: attempt.earlier)
    }
    guard saved != .superseded else { return }
    if reason.retriesByItself {
      retryLater(key, reason)
    } else if reason != attempt.reported {
      report(key, request, .failed, reason)
    }
  }

  /// The write may have happened. Only a search or the user can go on from here.
  private func markUnclear(_ key: Key, _ attempt: Attempt, _ reason: NoteSendFailure) async {
    if entry(key).problem?.reason != reason {
      let saved = await change(key) {
        $0.pending = attempt.request
        $0.problem = problem(reason, after: attempt.earlier)
      }
      guard saved != .superseded else { return }
    }
    if reason.retriesByItself {
      retryLater(key, reason)
    } else if reason != attempt.reported {
      report(key, attempt.request, .unsure, reason)
    }
  }

  /// A failure that comes again for the same reason keeps its first date, so the line that the
  /// user closed above the Meetings list stays closed.
  private func problem(_ reason: NoteSendFailure, after earlier: NoteProblem?) -> NoteProblem {
    if let earlier, earlier.reason == reason { return earlier }
    return NoteProblem(reason: reason, at: deps.now())
  }

  private func ask(_ key: Key, _ attempt: Attempt, _ question: Question) async {
    let saved = await change(key) {
      $0.pending = nil
      $0.problem = nil
    }
    guard saved != .superseded else { return }
    questions[key] = question
    report(key, attempt.request, .conflict)
  }

  private func report(
    _ key: Key, _ request: PendingNote, _ outcome: MeetingNoteSentTelemetry.Outcome,
    _ reason: NoteSendFailure? = nil
  ) {
    deps.log(
      "meeting note app=\(key.app.rawValue) action=\(request.action.rawValue) outcome=\(outcome.rawValue) reason=\(reason?.rawValue ?? "none")"
    )
    deps.emit(
      MeetingNoteSentTelemetry(
        app: key.app, action: request.action, by: request.byClick ? .click : .automatic,
        outcome: outcome, reason: reason, parts: request.parts,
        knownClient: deps.setup()?.clients.contains { $0.place.isSamePlace(as: request.place) }
          ?? false))
  }

  /// A note that only waits sends no telemetry until it ends.
  private func retryLater(_ key: Key, _ reason: NoteSendFailure) {
    deps.log("meeting note waiting app=\(key.app.rawValue) reason=\(reason.rawValue)")
    let tried = retries[key]?.tried ?? 0
    guard retries[key]?.timer == nil, tried < Self.retryDelays.count else { return }
    let timer = Task { [weak self, sleep = deps.sleep] in
      guard (try? await sleep(Self.retryDelays[tried])) != nil, !Task.isCancelled, let self else {
        return
      }
      self.retries[key]?.timer = nil
      self.look(key.meeting)
    }
    retries[key] = (tried + 1, timer)
  }

  private func stopRetrying(_ key: Key) {
    retries.removeValue(forKey: key)?.timer?.cancel()
  }

  // MARK: - Requests

  private func newRequest(_ key: Key, place: NotePlace, parts: NoteParts) -> PendingNote? {
    guard let made = makeNote(key.meeting, parts) else { return nil }
    return PendingNote(
      phase: .wanted, action: .create, byClick: true, place: place, parts: parts,
      title: made.note.title, sourceHash: made.hash, at: deps.now())
  }

  /// Uses what is chosen for the app now, not what the note had.
  private func updateRequest(_ key: Key) -> PendingNote? {
    guard let parts = partsNow(key.app) else { return nil }
    return request(.update, key, parts: parts)
  }

  /// Works also when the app is off: the note is still there.
  private func removeRequest(_ key: Key) -> PendingNote? {
    entry(key).receipt.flatMap { request(.remove, key, parts: $0.parts) }
  }

  private func request(_ action: PendingNote.Action, _ key: Key, parts: NoteParts) -> PendingNote? {
    let note = entry(key)
    guard let receipt = note.receipt, note.pending?.phase != .writing else { return nil }
    return PendingNote(
      phase: .wanted, action: action, byClick: true, place: receipt.place, parts: parts,
      title: receipt.title, sourceHash: receipt.sourceHash, at: deps.now())
  }

  /// What a button beside a problem repeats, in the same place.
  private func requestToRepeat(_ key: Key) -> PendingNote? { asked(key)?.byUser() }

  /// What is asked for in our record or by a rule. A rule's note is worked out again each time;
  /// the one in our record only keeps what did not go, for the user.
  private func asked(_ key: Key, _ decision: SendDecision.Decision? = nil) -> PendingNote? {
    let pending = entry(key).pending
    if let pending, !pending.isFromRule { return pending }
    return owed(key, decision) ?? pending
  }

  /// The note that a rule asks for now. `decision`: for a caller that has it already.
  private func owed(
    _ key: Key, _ decision: SendDecision.Decision? = nil, forWriting: Bool = false
  ) -> PendingNote? {
    let note = entry(key)
    guard note.receipt == nil, note.stoppedAt == nil,
      case .owed(let owed) = decision ?? decide(key.meeting, forWriting: forWriting),
      owed.app == key.app
    else { return nil }
    // `write` names the note when it makes it.
    return PendingNote(
      phase: .wanted, action: .create, byClick: false, client: owed.client, place: owed.place,
      parts: owed.parts, title: "", sourceHash: "", at: deps.now())
  }

  private func decide(_ meetingID: UUID, forWriting: Bool = false) -> SendDecision.Decision {
    guard let record = records[meetingID] else { return .nothing }
    return deps.decide(meetingID, record, forWriting)
  }

  private func makeNote(_ meetingID: UUID, _ parts: NoteParts) -> (note: MeetingNote, hash: String)?
  {
    guard let source = deps.source(meetingID),
      let note = MeetingNoteBuilder.note(from: source, parts: parts, headings: .interface)
    else { return nil }
    return (note, MeetingNoteBuilder.sourceHash(of: source, parts: parts))
  }

  /// The meeting's hash when it is not the one that was sent and an update has text to send.
  private func changedHash(_ key: Key, since receipt: NoteReceipt) -> String? {
    guard let parts = partsNow(key.app), content(key.meeting, parts)?.hasNote == true,
      let hash = content(key.meeting, receipt.parts)?.hash, hash != receipt.sourceHash
    else { return nil }
    return hash
  }

  /// Nil: not known, or the meeting is still in work. That is asked again each time.
  private func content(_ meetingID: UUID, _ parts: NoteParts) -> Content? {
    _ = contentChanges
    if let known = contents[meetingID]?[parts], known.isCurrent.withLock({ $0 }) { return known }
    let isCurrent = OSAllocatedUnfairLock(initialState: true)
    let source = withObservationTracking {
      deps.source(meetingID)
    } onChange: { [weak self] in
      let wasUsed = isCurrent.withLock { isCurrent in
        defer { isCurrent = false }
        return isCurrent
      }
      if wasUsed { Task { @MainActor in self?.contentChanges += 1 } }
    }
    guard let source else {
      isCurrent.withLock { $0 = false }
      return nil
    }
    let content = Content(
      hash: MeetingNoteBuilder.sourceHash(of: source, parts: parts),
      hasNote: MeetingNoteBuilder.note(from: source, parts: parts, headings: .interface) != nil,
      isCurrent: isCurrent)
    contents[meetingID, default: [:]][parts] = content
    return content
  }

  private func isOn(_ app: NoteApp) -> Bool { partsNow(app) != nil }

  /// The parts chosen for an app that is on.
  private func partsNow(_ app: NoteApp) -> NoteParts? {
    guard deps.destinations[app] != nil, let setup = deps.setup()?[app], setup.isOn else {
      return nil
    }
    return setup.parts
  }

  /// Known to be off. A setup that cannot be read says nothing.
  private func isOff(_ app: NoteApp) -> Bool { deps.setup() != nil && !isOn(app) }

  private func isInOtherWorkspace(_ app: NoteApp) -> Bool {
    deps.setup()?[app]?.isInOtherWorkspace == true
  }

  private func takeQuestion(_ key: Key, _ expected: Question...) -> Bool {
    guard let question = questions[key], expected.contains(question) else { return false }
    questions[key] = nil
    return true
  }

  /// The place where Send again puts the note.
  private func takeSecondCopy(_ key: Key) -> NotePlace? {
    guard case .secondCopy(let place) = questions[key] else { return nil }
    questions[key] = nil
    return place
  }

  // MARK: - Our record

  private enum Saved { case yes, no, superseded }

  private func entry(_ key: Key) -> SentNote { records[key.meeting]?[key.app] ?? SentNote() }

  /// Changes our record, on disk first. `no`: only the memory has it. `superseded`: the meeting
  /// is gone, or the file names another attempt; then nothing was changed.
  @discardableResult
  private func change(_ key: Key, _ edit: (inout SentNote) -> Void) async -> Saved {
    guard records[key.meeting] != nil else { return .superseded }
    var note = entry(key)
    edit(&note)
    let result = await deps.records.save(
      note == SentNote() ? nil : note, for: key.app, meeting: key.meeting,
      replacing: attemptOnDisk[key])
    guard records[key.meeting] != nil else { return .superseded }
    if result == .superseded {
      forget(key.meeting)
      _ = await isLoaded(key.meeting)
      return .superseded
    }
    records[key.meeting]?[key.app] = note
    watchIfNeeded(note)
    guard result == .saved else { return .no }
    attemptOnDisk[key] = note.pending?.id
    if let request = unrecorded.removeValue(forKey: key) { report(key, request, .done) }
    return .yes
  }

  /// The record for drawing. Not read yet: starts the read, and the answer redraws the view.
  private func shownRecord(_ meetingID: UUID) -> SentNotes? {
    if records[meetingID] == nil, deps.exists(meetingID) { load(meetingID) }
    return records[meetingID]
  }

  @discardableResult
  private func isLoaded(_ meetingID: UUID) async -> Bool {
    if records[meetingID] == nil, deps.exists(meetingID) { await load(meetingID).value }
    return records[meetingID] != nil && !readOnly.contains(meetingID)
  }

  @discardableResult
  private func load(_ meetingID: UUID) -> Task<Void, Never> {
    if let load = loads[meetingID] { return load }
    let load = Task { [weak self, records = deps.records] in
      let found = await records.load(meetingID)
      guard let self else { return }
      self.loads[meetingID] = nil
      if self.records[meetingID] == nil, self.deps.exists(meetingID) {
        self.adopt(found, meetingID)
      }
    }
    loads[meetingID] = load
    return load
  }

  private func adopt(_ found: MeetingStore.SentNotesLoad, _ meetingID: UUID) {
    var record = SentNotes()
    switch found {
    case .loaded(let notes): record = notes
    case .absent: break
    case .unreadable, .newerFormat: readOnly.insert(meetingID)
    }
    records[meetingID] = record
    for key in keys(meetingID) {
      attemptOnDisk[key] = record[key.app]?.pending?.id
      watchIfNeeded(record[key.app] ?? SentNote())
    }
  }

  private func watchIfNeeded(_ note: SentNote) {
    if note.pending != nil || note.problem != nil { startWatching() }
  }

  private func startWatching() {
    guard !isWatching else { return }
    isWatching = true
    watcher = deps.watch { [weak self] in self?.lookAtWaiting() }
  }

  // MARK: - Order

  private func keys(_ meetingID: UUID) -> [Key] {
    NoteApp.allCases.map { Key(meeting: meetingID, app: $0) }
  }

  /// Runs `job` after everything asked before for the same meeting and app.
  private func perform(
    _ meetingID: UUID, _ app: NoteApp, isSend: Bool = false,
    _ job: @escaping @MainActor (MeetingNoteSender, Key) async -> Void
  ) {
    let key = Key(meeting: meetingID, app: app)
    if isSend { queuedSends[key, default: 0] += 1 }
    let id = UUID()
    let previous = lastJob[key]
    let task = Task { [weak self] in
      await previous?.value
      guard let self else { return }
      self.queuedLooks.remove(key)
      if isSend, let left = self.queuedSends[key] {
        self.queuedSends[key] = left > 1 ? left - 1 : nil
      }
      if !Task.isCancelled, await self.isLoaded(meetingID) { await job(self, key) }
      self.jobs[key]?[id] = nil
      if self.jobs[key]?.isEmpty == true {
        self.jobs[key] = nil
        self.lastJob[key] = nil
      }
    }
    lastJob[key] = task
    jobs[key, default: [:]][id] = task
  }

  private func takeTurn(_ app: NoteApp) async {
    if busyApps.insert(app).inserted { return }
    await withCheckedContinuation { turns[app, default: []].append($0) }
  }

  /// Hands the turn to the next one without letting go of it.
  private func endTurn(_ app: NoteApp) {
    guard var waiting = turns[app], !waiting.isEmpty else {
      busyApps.remove(app)
      return
    }
    let next = waiting.removeFirst()
    turns[app] = waiting
    next.resume()
  }

  #if DEBUG
    /// Returns when everything asked so far has ended. Notes that wait for a retry do not count.
    func waitUntilIdle() async {
      while let next = jobs.values.first?.values.first ?? loads.values.first { await next.value }
    }
  #endif
}

extension MeetingNoteSender.Line {
  /// The app and place of a line, whatever it says.
  var about: About {
    switch self {
    case .sending(let about), .saved(let about), .changed(let about), .conflict(let about),
      .askRemove(let about), .cannotSeeChanges(let about), .waiting(let about),
      .notByItself(let about, _, _), .excerptsOnly(let about), .notSent(let about, _),
      .unclear(let about), .secondCopy(let about), .noteGone(let about), .folderGone(let about),
      .vaultGone(let about), .signIn(let about), .signInUnreadable(let about),
      .placeReadOnly(let about), .blockedByAdmin(let about), .permissionRefused(let about),
      .noteLocked(let about), .holdsPages(let about), .holdsFiles(let about),
      .otherWorkspace(let about), .tooLarge(let about),
      .appChanged(let about), .typingNotSaved(let about), .failed(let about):
      about
    }
  }
}

extension PendingNote {
  /// Our own earlier write of a new note may have happened. An update or a removal is checked by
  /// the note's version instead.
  fileprivate var mayBeThere: Bool { phase == .writing && action == .create }

  /// A rule asked for it, not the user, and nothing was written.
  fileprivate var isFromRule: Bool { !byClick && phase == .wanted }

  /// The same request, now asked for by a click.
  fileprivate func byUser(
    id: UUID? = nil, phase: Phase? = nil, place: NotePlace? = nil, parts: NoteParts? = nil
  ) -> PendingNote {
    var request = PendingNote(
      id: id ?? self.id, phase: phase ?? self.phase, action: action, byClick: true,
      place: place ?? self.place, parts: parts ?? self.parts, title: title,
      sourceHash: sourceHash, at: at)
    request.plannedVersion = plannedVersion
    return request
  }
}

extension NotePlace {
  /// The folder of the same name in the vault of `other`. Nil: that is the same vault.
  fileprivate func moved(toVaultOf other: NotePlace) -> NotePlace? {
    guard case .obsidian(let path, _, let folder) = self,
      case .obsidian(let otherPath, let bookmark, _) = other, path != otherPath
    else { return nil }
    return .obsidian(vaultPath: otherPath, bookmark: bookmark, folder: folder)
  }

  /// The name of the folder or page itself, without the folders around it.
  fileprivate var lastName: String {
    guard case .obsidian(_, _, let folder) = self else { return displayName }
    return folder.split(separator: "/").last.map(String.init) ?? folder
  }
}

extension NoteSendFailure {
  /// The reason can go away without a click in our app, so every look tries again.
  fileprivate var mayPassByItself: Bool {
    switch self {
    case .offline, .serverUnavailable, .vaultMissing, .permissionRefused, .signInNeeded,
      .otherWorkspace, .signInUnreadable, .appChanged, .unclear:
      true
    case .folderMissing, .blockedByAdmin, .placeReadOnly, .noteLocked, .holdsPages, .holdsFiles,
      .tooLarge,
      .typingNotSaved, .writeFailed, .recordNotSaved, .noteMissing:
      false
    }
  }
}

/// `sent-notes.json` of each meeting, read and written in the order of all meeting files.
struct MeetingNoteRecords: Sendable {
  enum Saved: Sendable { case saved, failed, superseded }

  let writer: MeetingFileWriter

  func load(_ meetingID: UUID) async -> MeetingStore.SentNotesLoad {
    (try? await writer.run { $0.loadSentNotes(meeting: meetingID) }) ?? .unreadable
  }

  /// The meetings with a note that was asked for and is not finished.
  func unfinished(among meetingIDs: [UUID]) async -> [UUID] {
    let found = try? await writer.run { store in
      meetingIDs.filter {
        guard case .loaded(let notes) = store.loadSentNotes(meeting: $0) else { return false }
        return NoteApp.allCases.contains { notes[$0]?.pending != nil }
      }
    }
    return found ?? []
  }

  /// Saves one app's entry while the file still names `attempt` (nil: none). So the end of an
  /// attempt never replaces the record of another one.
  func save(_ note: SentNote?, for app: NoteApp, meeting: UUID, replacing attempt: UUID?) async
    -> Saved
  {
    let saved = try? await writer.run { store -> Saved in
      if case .loaded(let notes) = store.loadSentNotes(meeting: meeting),
        notes[app]?.pending?.id != attempt
      {
        return .superseded
      }
      try store.saveSentNote(note, for: app, meeting: meeting)
      return .saved
    }
    return saved ?? .failed
  }
}

/// The changes outside that can end what stopped a send: the app comes to the front, the Mac
/// wakes, a disk is connected, the network is back. Lives as long as the app.
@MainActor
final class MeetingNoteTriggers {
  private let path = NWPathMonitor()
  /// The first report is where we start, not a change.
  private var wasOnline = true

  init(onTrigger: @escaping @MainActor () -> Void) {
    let workspace = NSWorkspace.shared.notificationCenter
    for (center, name) in [
      (NotificationCenter.default, NSApplication.didBecomeActiveNotification),
      (workspace, NSWorkspace.didWakeNotification), (workspace, NSWorkspace.didMountNotification),
    ] {
      center.addObserver(forName: name, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { onTrigger() }
      }
    }
    path.pathUpdateHandler = { [weak self] path in
      let isOnline = path.status == .satisfied
      Task { @MainActor in
        guard let self else { return }
        if isOnline, !self.wasOnline { onTrigger() }
        self.wasOnline = isOnline
      }
    }
    path.start(queue: DispatchQueue(label: "com.enviouswispr.meetingNotes.path"))
  }
}
