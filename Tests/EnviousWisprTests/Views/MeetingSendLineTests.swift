import AppKit
import EnviousWisprAppKitTestSupport
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

/// #5652: when this fails, a button of a line under the meeting's title is cut off or cannot be
/// reached in the smallest window.
@MainActor
@Suite("Meeting send line layout (#5652)", .tags(.productOutcome))
struct MeetingSendLineTests {

  init() { _ = NSApplication.shared }

  /// The header's width in the smallest window: the window less the sidebar card (200, as
  /// `SettingsView` frames it), the three frame gaps and the header's side margins.
  static let width: CGFloat =
    MainWindowLayout.minimum.width - 200 - 3 * SettingsLayout.windowFrameInset
    - 2 * SettingsLayout.contentH

  /// Forty percent longer, as German can be.
  static func longer(_ text: String) -> String {
    text + String(repeating: "m", count: (text.count * 2 + 4) / 5)
  }

  private static func frames(_ content: MeetingSendLineContent) -> [MeetingSendAction: CGRect] {
    var frames: [MeetingSendAction: CGRect] = [:]
    let host = NSHostingView(
      rootView: MeetingSendLineBody(content: content, perform: { _ in })
        .onPreferenceChange(MeetingSendButtonFrames.self) { found in
          MainActor.assumeIsolated { frames = found }
        }
        .frame(width: width))
    host.frame = NSRect(x: 0, y: 0, width: width, height: 600)
    host.layoutSubtreeIfNeeded()
    return frames
  }

  @Test("short words leave the buttons on one row at the right, as in the approved picture")
  func buttonsStandBesideShortWords() throws {
    let frames = Self.frames(
      MeetingSendCopy.content(
        for: .saved(
          .init(app: .obsidian, place: "Meetings", action: .create, canChoosePlace: false))))
    let open = try #require(frames[.open])
    let undo = try #require(frames[.undo])
    #expect(open.midY.rounded() == undo.midY.rounded(), "\(frames)")
    #expect(open.minX > Self.width / 2 && open.maxX <= undo.minX, "\(frames)")
    // The box has a side margin of 12.
    #expect(abs(undo.maxX - (Self.width - 12)) < 1, "\(frames)")
  }

  @Test("long words wrap and every button stays inside at the smallest window")
  func buttonsStayInside() {
    let content = MeetingSendLineContent(
      title: Self.longer("Not sent to Obsidian."),
      text: Self.longer("We could not confirm that this note was saved. Look in Notion first."),
      systemImage: "exclamationmark.triangle", tone: .error,
      buttons: [
        .init(action: .open, label: Self.longer("Send without transcript")),
        .init(action: .sendAgain, label: Self.longer("Open System Settings"), style: .quiet),
        .init(action: .closeUnclear, label: "Close", style: .close),
      ])
    let frames = Self.frames(content)

    #expect(frames.count == 3, "the harness returned \(frames)")
    for (action, frame) in frames {
      #expect(frame.minX >= 0 && frame.maxX <= Self.width, "\(action) at \(frame)")
    }
    // They do not fit in one row, so they wrapped.
    #expect(Set(frames.values.map { $0.midY.rounded() }).count > 1, "\(frames)")
  }
}

/// #5652: when this fails, a button of a line does something else than it says, such as Undo
/// keeping the note.
@MainActor
@Suite("Meeting send line buttons (#5652)", .tags(.productOutcome))
struct MeetingSendActionTests {
  /// Writes down what it was asked for.
  private final class Asked: MeetingSendActing {
    var calls: [String] = []
    let meeting: UUID

    init(_ meeting: UUID) { self.meeting = meeting }

    func note(_ call: String, _ meetingID: UUID, _ app: NoteApp) {
      #expect(meetingID == meeting)
      calls.append("\(call) \(app.rawValue)")
    }

    func open(_ id: UUID, _ app: NoteApp) { note("open", id, app) }
    func undo(_ id: UUID, _ app: NoteApp) { note("undo", id, app) }
    func update(_ id: UUID, _ app: NoteApp) { note("update", id, app) }
    func keepTheirs(_ id: UUID, _ app: NoteApp) { note("keepTheirs", id, app) }
    func replaceTheirs(_ id: UUID, _ app: NoteApp) { note("replaceTheirs", id, app) }
    func confirmRemove(_ id: UUID, _ app: NoteApp) { note("confirmRemove", id, app) }
    func keepNote(_ id: UUID, _ app: NoteApp) { note("keepNote", id, app) }
    func tryNow(_ id: UUID, _ app: NoteApp) { note("tryNow", id, app) }
    func cancel(_ id: UUID, _ app: NoteApp) { note("cancel", id, app) }
    func sendAgain(_ id: UUID, _ app: NoteApp) { note("sendAgain", id, app) }
    func confirmSendAgain(_ id: UUID, _ app: NoteApp) { note("confirmSendAgain", id, app) }
    func closeUnclear(_ id: UUID, _ app: NoteApp) { note("closeUnclear", id, app) }
    func createMissingFolder(_ id: UUID, _ app: NoteApp) { note("createMissingFolder", id, app) }
    func sendWithoutTranscript(_ id: UUID, _ app: NoteApp) {
      note("sendWithoutTranscript", id, app)
    }
  }

  nonisolated static let table: [(MeetingSendAction, String)] = [
    (.open, "open notion"), (.undo, "undo notion"), (.update, "update notion"),
    (.keepTheirs, "keepTheirs notion"), (.replaceTheirs, "replaceTheirs notion"),
    (.remove, "confirmRemove notion"), (.keepNote, "keepNote notion"),
    (.tryNow, "tryNow notion"), (.cancel, "cancel notion"), (.sendAgain, "sendAgain notion"),
    (.confirmSendAgain, "confirmSendAgain notion"), (.closeUnclear, "closeUnclear notion"),
    (.createFolder, "createMissingFolder notion"),
    (.sendWithoutTranscript, "sendWithoutTranscript notion"), (.choosePlace, "choosePlace notion"),
    (.chooseVault, "chooseVault"), (.signIn, "signIn"), (.openBrowserAgain, "openBrowserAgain"),
    (.cancelSignIn, "cancelSignIn"), (.openSetup, "openNoteApps"),
    (
      .openSystemSettings,
      "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    ),
  ]

  @Test("every action has a row here")
  func everyActionIsListed() {
    #expect(Set(Self.table.map(\.0)) == Set(MeetingSendAction.allCases))
    #expect(Self.table.count == MeetingSendAction.allCases.count)
  }

  @Test("each button asks for its own thing, once", arguments: table)
  func asks(_ action: MeetingSendAction, _ expected: String) {
    let meeting = UUID()
    let asked = Asked(meeting)
    MeetingSendLine.perform(
      action, meetingID: meeting, app: .notion, sender: asked,
      others: .init(
        signIn: { asked.calls.append("signIn") },
        openBrowserAgain: { asked.calls.append("openBrowserAgain") },
        cancelSignIn: { asked.calls.append("cancelSignIn") },
        choosePlace: { asked.calls.append("choosePlace \($0.rawValue)") },
        chooseVault: { asked.calls.append("chooseVault") },
        openNoteApps: { asked.calls.append("openNoteApps") },
        openURL: { asked.calls.append($0.absoluteString) }))
    #expect(asked.calls == [expected])
  }
}

#if DEBUG
  /// #5652: when these fail, Choose vault takes a folder that is no vault, or the note that waits
  /// does not go into the chosen one.
  @MainActor
  @Suite(
    "Meeting send line: choosing a vault (#5652)", .tags(.productOutcome),
    .timeLimit(.minutes(1)))
  struct MeetingSendVaultTests {

    /// A note that waits because its vault is gone.
    @MainActor
    private struct Waiting {
      let folder = TestTemporaryDirectory.url.appending(path: "SendVault-\(UUID().uuidString)")
      let app = FakeNotesApp()
      let noteApps: NoteAppsModel
      let sender: MeetingNoteSender
      let meeting: UUID

      var setupFolder: URL { folder.appending(path: "setup") }

      init() async throws {
        let store = MeetingStore(root: folder.appending(path: "meetings"))
        let record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
        try store.create(record)
        meeting = record.id
        let old = NotePlace.obsidian(vaultPath: "/gone", bookmark: nil, folder: "Meetings")
        let noteApps = NoteAppsModel(
          store: NoteAppsStore(directory: folder.appending(path: "setup")))
        #expect(
          noteApps.save { $0[.obsidian] = .init(isOn: true, parts: NoteParts(), meetings: old) })
        self.noteApps = noteApps
        sender = MeetingNoteSender(
          dependencies: .init(
            destinations: [.obsidian: app], setup: { noteApps.setup }, exists: { _ in true },
            source: { _ in
              MeetingNoteSource(
                title: "Pricing", date: Date(timeIntervalSince1970: 1_798_000_000),
                summary: "We agreed.")
            },
            flushTyping: { _ in true },
            records: MeetingNoteRecords(
              writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) })),
            show: { _, _ in }, showApp: { _ in }, watch: { _ in nil }, emit: { _ in },
            log: { _ in }))
        app.answers = [.refuses(.vaultMissing)]
        sender.send(meeting, app: .obsidian, place: old, parts: NoteParts())
        await sender.waitUntilIdle()
        #expect(app.calls == ["create"] && app.notes.isEmpty)
      }

      func folder(_ name: String, isVault: Bool) throws -> URL {
        let url = folder.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
          at: isVault ? url.appending(path: ".obsidian") : url, withIntermediateDirectories: true)
        return url
      }

      func take(_ vault: URL, list: ObsidianVaults = ObsidianVaults()) async -> String? {
        let problem = await MeetingSendLine.takeVault(
          vault, meetingID: meeting, app: .obsidian, sender, noteApps, list: list)
        await sender.waitUntilIdle()
        return problem
      }

      var meetingsVault: String? {
        guard case .obsidian(let path, _, _) = noteApps.setup[.obsidian]?.meetings else {
          return nil
        }
        return URL(filePath: path).lastPathComponent
      }
    }

    @Test("a first send into a vault that is gone leaves a line that offers Choose vault")
    func firstSendOffersChooseVault() async throws {
      let waiting = try await Waiting()
      let line = try #require(waiting.sender.lines(for: waiting.meeting).first)
      let content = MeetingSendCopy.content(for: line, vaultName: "gone")
      #expect(content.buttons.map(\.action) == [.chooseVault, .tryNow, .cancel])
    }

    @Test("a folder that is no vault is refused and nothing changes")
    func notAVault() async throws {
      let waiting = try await Waiting()
      let problem = await waiting.take(try waiting.folder("Plain", isVault: false))
      #expect(problem == "This is not an Obsidian vault.")
      #expect(waiting.meetingsVault == "gone")
      #expect(waiting.app.calls == ["create"])
    }

    @Test("a choice that cannot be saved is said, and the note stays where it was")
    func notSaved() async throws {
      let waiting = try await Waiting()
      let vault = try waiting.folder("Work", isVault: true)
      try FileManager.default.removeItem(at: waiting.setupFolder)
      try Data().write(to: waiting.setupFolder)
      let problem = await waiting.take(vault)
      #expect(problem == "Your choice could not be saved.")
      #expect(waiting.meetingsVault == "gone")
      #expect(waiting.app.calls == ["create"])
    }

    @Test("a vault whose disk does not answer is not taken, and is not called something else")
    func noAnswer() async throws {
      let waiting = try await Waiting()
      let disk = DispatchSemaphore(value: 0)
      defer { disk.signal() }
      let list = ObsidianVaults(listFile: waiting.folder, timeLimit: 0.05) { _ in
        disk.wait()
        return nil
      }
      let problem = await waiting.take(try waiting.folder("Slow", isVault: true), list: list)
      #expect(problem == "Your choice could not be saved.")
      #expect(waiting.meetingsVault == "gone")
      #expect(waiting.app.calls == ["create"])
    }

    @Test("a vault is kept for later notes and the waiting one goes into it")
    func taken() async throws {
      let waiting = try await Waiting()
      let problem = await waiting.take(try waiting.folder("Work", isVault: true))
      #expect(problem == nil)
      #expect(waiting.meetingsVault == "Work")
      #expect(waiting.app.notes.count == 1)
      guard case .obsidian(let path, _, let folder) = waiting.app.notes.first?.place else {
        Issue.record("no note was made")
        return
      }
      #expect(URL(filePath: path).lastPathComponent == "Work")
      #expect(folder == "Meetings")
    }
  }
#endif
