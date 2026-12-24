#if DEBUG
  import EnviousWisprAppKitTestSupport
  import Foundation
  import Testing

  @testable import EnviousWisprAppKit
  @testable import EnviousWisprCore
  @testable import EnviousWisprNoteApps
  @testable import EnviousWisprStorage

  /// #5652: when these fail, the Live UAT of sending reports a note that was not sent, sends one
  /// that the page would not offer, or prints a folder nobody asked for. No customer sees the
  /// door; the proof of sending does.
  @MainActor
  @Suite(
    "Notes apps dev-control commands", .tags(.harnessContract, .localParallel),
    .timeLimit(.minutes(1)))
  struct DevControlNoteAppsTests {
    static let summary = "Zebra decision text."

    @MainActor
    final class Door {
      let rig: DevControlMeetingTests.Rig
      let app = FakeNotesApp()
      let model: NoteAppsModel
      let folder = TestTemporaryDirectory.url.appending(path: "door-\(UUID().uuidString)")
      var source = MeetingNoteSource(
        title: "Pricing", date: Date(timeIntervalSince1970: 1_798_000_000),
        summary: DevControlNoteAppsTests.summary)

      init() throws {
        rig = try DevControlMeetingTests.Rig()
        model = NoteAppsModel(
          store: NoteAppsStore(directory: folder.appending(path: "setup")))
        let coordinator = rig.harness.coordinator
        rig.meetings = DevControlMeetings(
          sources: .init(
            coordinator: { coordinator },
            startFlow: { [unowned rig] in rig.flow },
            transcripts: { [unowned rig] in rig.history.coordinator },
            noteApps: { [model] in model },
            noteContentReady: { _ in true }))
        coordinator.noteSender = MeetingNoteSender(
          dependencies: .init(
            destinations: [.obsidian: app], setup: { [model] in model.setup },
            exists: { coordinator.record(id: $0) != nil },
            source: { [unowned self] _ in source }, flushTyping: { _ in true },
            records: coordinator.noteRecords, show: { _, _ in }, showApp: { _ in },
            watch: { _ in nil }, emit: { _ in }, log: { _ in }))
      }

      func vault(_ name: String = "Vault") throws -> URL {
        let vault = folder.appending(path: name)
        try FileManager.default.createDirectory(
          at: vault.appending(path: ".obsidian"), withIntermediateDirectories: true)
        return vault
      }

      func turnOn() async throws {
        let result = await rig.call(
          "meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": try vault().path])
        #expect(DevControlMeetingTests.ok(result) != nil)
      }

      func meeting() async throws -> String {
        await rig.harness.coordinator.start(from: .history)
        let id = try #require(rig.harness.coordinator.meetings.first).id
        await rig.harness.coordinator.stop(reason: .user)
        await MeetingCoordinatorTests.livePassFinished(rig.harness.coordinator, id)
        return id.uuidString
      }

      /// The reply's Obsidian entry, and the whole reply as text.
      func obsidian(_ name: String, _ args: [String: Any]) async -> (
        entry: [String: Any], body: [String: Any], text: String
      ) {
        let body = DevControlMeetingTests.ok(await rig.call(name, args)) ?? [:]
        let entry = (body["apps"] as? [String: Any])?["obsidian"] as? [String: Any] ?? [:]
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        return (entry, body, String(decoding: data, as: UTF8.self))
      }
    }

    @Test("setup is saved through the model, read back, and paths show only when asked")
    func setup() async throws {
      let door = try Door()
      let vault = try door.vault()
      let on = await door.rig.call(
        "meeting.noteApps.set",
        [
          "app": "obsidian", "on": true, "vault": vault.path, "folder": "Calls",
          "parts": ["summary", "transcript"],
        ])
      #expect(DevControlMeetingTests.ok(on) != nil)
      #expect(door.model.setup[.obsidian]?.parts == NoteParts(ownNotes: false, transcript: true))

      let quiet = await door.obsidian("meeting.noteApps.get", [:])
      #expect(quiet.entry["on"] as? Bool == true)
      #expect(quiet.entry["parts"] as? [String] == ["summary", "transcript"])
      #expect(!quiet.text.contains("Calls"))
      #expect(!quiet.text.contains(vault.lastPathComponent))
      let asked = await door.obsidian("meeting.noteApps.get", ["paths": true])
      #expect((asked.entry["meetings"] as? [String: Any])?["folder"] as? String == "Calls")

      _ = await door.rig.call("meeting.noteApps.set", ["app": "obsidian", "on": false])
      #expect(door.model.setup[.obsidian]?.isOn == false)
      #expect(door.model.setup[.obsidian]?.meetings.displayName == "Calls")
    }

    @Test("a send makes one note, and the reply holds no note text or folder")
    func sendOnce() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()

      let sent = await door.obsidian("meeting.send", ["meetingID": id, "app": "obsidian"])
      #expect(sent.entry["receipt"] as? Bool == true)
      #expect(sent.entry["menu"] as? String == "sent")
      #expect(sent.entry["noteID"] == nil)
      #expect(!sent.text.contains(Self.summary))
      #expect(!sent.text.contains("Meetings"))

      let again = await door.rig.call("meeting.send", ["meetingID": id, "app": "obsidian"])
      #expect(DevControlMeetingTests.code(again) == "rejected")
      #expect(door.app.calls == ["create"])

      let read = await door.obsidian("meeting.sent.get", ["meetingID": id, "paths": true])
      #expect(read.entry["noteID"] as? String == door.app.notes.first?.noteID)
      #expect((read.entry["place"] as? [String: Any])?["folder"] as? String == "Meetings")
      #expect(!read.text.contains(Self.summary))
    }

    @Test("a chosen folder and parts are the ones sent")
    func sendElsewhere() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      let sent = await door.obsidian(
        "meeting.send",
        ["meetingID": id, "app": "obsidian", "folder": "Acme", "parts": ["summary"]])
      #expect(sent.entry["receipt"] as? Bool == true)
      #expect(door.app.notes.first?.place.displayName == "Acme")
    }

    @Test("an act calls the sender, and says whether anything moved")
    func act() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      _ = await door.rig.call("meeting.send", ["meetingID": id, "app": "obsidian"])

      let idle = await door.obsidian(
        "meeting.sent.act", ["meetingID": id, "app": "obsidian", "action": "keepNote"])
      #expect(idle.body["changed"] as? Bool == false)
      let undone = await door.obsidian(
        "meeting.sent.act", ["meetingID": id, "app": "obsidian", "action": "undo"])
      #expect(undone.body["changed"] as? Bool == true)
      #expect(undone.entry["receipt"] as? Bool == false)
      #expect(undone.entry["stopped"] as? Bool == true)
      #expect(door.app.calls == ["create", "remove"])
    }

    @Test("unknown apps, meetings, actions and folders are refused, never ok")
    func refusals() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      let other = UUID().uuidString
      let cases: [(String, [String: Any], String)] = [
        ("meeting.noteApps.get", ["paths": 1], "badArgs"),
        ("meeting.noteApps.set", ["app": "evernote", "on": false], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": true], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": "relative"], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": false, "parts": ["summary"]], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": "/nowhere"], "badValue"),
        ("meeting.noteApps.set", ["app": "notion", "on": false], "rejected"),
        ("meeting.send", ["meetingID": id, "app": "evernote"], "badArgs"),
        ("meeting.send", ["meetingID": id, "app": "appleNotes"], "rejected"),
        ("meeting.send", ["meetingID": id, "app": "obsidian", "folder": "../x"], "badArgs"),
        ("meeting.send", ["meetingID": id, "app": "obsidian", "parts": [String]()], "badArgs"),
        ("meeting.send", ["meetingID": other, "app": "obsidian"], "notFound"),
        ("meeting.sent.get", ["meetingID": other], "notFound"),
        ("meeting.sent.get", ["meetingID": id, "app": "evernote"], "badArgs"),
        ("meeting.sent.act", ["meetingID": id, "app": "obsidian", "action": "burn"], "badArgs"),
        ("meeting.sent.act", ["meetingID": other, "app": "obsidian", "action": "undo"], "notFound"),
      ]
      for (name, args, code) in cases {
        #expect(
          DevControlMeetingTests.code(await door.rig.call(name, args)) == code, "\(name) \(args)")
      }
      #expect(door.app.calls.isEmpty)
    }

    @Test("an imported meeting saves the facts file's calendar and call facts")
    func importFacts() async throws {
      let door = try Door()
      try FileManager.default.createDirectory(at: door.folder, withIntermediateDirectories: true)
      let audio = door.folder.appending(path: "sample.wav")
      try DevControlMeetingTests.writeFixtureWAV(to: audio)
      let turns = door.folder.appending(path: "turns.json")
      try Data(#"[{"speaker":"Ada","startMs":0,"endMs":120,"text":"Hello"}]"#.utf8)
        .write(to: turns)
      let facts = door.folder.appending(path: "facts.json")
      try Data(
        """
        {"calendar": {"title": "Renewal", "rivalEvents": 2, "isCanceled": true},
         "attendees": [{"email": "ana@acme.example", "status": "declined"}],
         "callParties": [{"name": "Bo"}]}
        """.utf8
      ).write(to: facts)
      let id = UUID()
      _ = await door.rig.call(
        "meeting.import",
        [
          "meetingID": id.uuidString, "audio": audio.path, "transcript": turns.path,
          "facts": facts.path,
        ])
      await door.rig.meetings.importTask?.value
      let status = door.rig.meetings.importStatus(["meetingID": id.uuidString])
      #expect(DevControlMeetingTests.ok(status)?["state"] as? String == "ready")
      let context = try #require(door.rig.harness.coordinator.documents.context(id))
      #expect(context.calendarEvents.first?.title == "Renewal")
      #expect(context.calendarEvents.first?.rivalEvents == 2)
      #expect(context.calendarEvents.first?.isCanceled == true)
      #expect(context.attendees.first?.status == .declined)
      #expect(context.callParties.first?.name == "Bo")
    }

    @Test(
      "a facts file with a misspelled key or value leaves no meeting",
      arguments: [
        #"{"calendar": {"title": "T", "cancelled": true}}"#,
        #"{"attendees": [{"email": "a@b.c", "status": "no"}]}"#, "{}",
      ])
    func badFacts(text: String) async throws {
      let door = try Door()
      try FileManager.default.createDirectory(at: door.folder, withIntermediateDirectories: true)
      let facts = door.folder.appending(path: "facts.json")
      try Data(text.utf8).write(to: facts)
      let id = UUID().uuidString
      _ = await door.rig.call(
        "meeting.import", ["meetingID": id, "audio": "/fixture.wav", "facts": facts.path])
      await door.rig.meetings.importTask?.value
      guard
        case .errorWithReceipt(let code, _, _) =
          door.rig.meetings.importStatus(["meetingID": id])
      else {
        Issue.record("a bad facts file did not end in an error receipt")
        return
      }
      #expect(code == "badValue")
      #expect(door.rig.harness.coordinator.meetings.isEmpty)
    }
  }
#endif
