import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprNoteApps
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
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
    var frames: [MeetingSendAction: CGRect] = [:]
    let host = NSHostingView(
      rootView: MeetingSendLineBody(content: content, perform: { _ in })
        .onPreferenceChange(MeetingSendButtonFrames.self) { found in
          MainActor.assumeIsolated { frames = found }
        }
        .frame(width: Self.width))
    host.frame = NSRect(x: 0, y: 0, width: Self.width, height: 600)
    host.layoutSubtreeIfNeeded()

    #expect(frames.count == 3, "the harness returned \(frames)")
    for (action, frame) in frames {
      #expect(frame.minX >= 0 && frame.maxX <= Self.width, "\(action) at \(frame)")
    }
    // They do not fit in one row, so they wrapped.
    #expect(Set(frames.values.map { $0.midY.rounded() }).count > 1, "\(frames)")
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

      func take(_ vault: URL) async -> String? {
        let problem = MeetingSendLine.takeVault(
          vault, meetingID: meeting, app: .obsidian, sender, noteApps)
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
