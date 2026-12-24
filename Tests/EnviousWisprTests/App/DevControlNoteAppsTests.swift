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
    @Observable
    final class Door {
      let rig: DevControlMeetingTests.Rig
      let app = FakeNotesApp()
      let model: NoteAppsModel
      let folder = TestTemporaryDirectory.url.appending(path: "door-\(UUID().uuidString)")
      var source = MeetingNoteSource(
        title: "Pricing", date: Date(timeIntervalSince1970: 1_798_000_000),
        summary: DevControlNoteAppsTests.summary)
      /// True: the sender reads the meeting as the app wires it, not `source`.
      var usesPageSource = false
      var decision = SendDecision.Decision.nothing
      /// Another title than the saved one, for the suggestion.
      var shownTitle: String?
      var shown: [URL] = []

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
            noteApps: { [model] in model }))
        coordinator.noteSender = MeetingNoteSender(
          dependencies: .init(
            destinations: [.obsidian: app], setup: { [model] in model.setup },
            exists: { coordinator.record(id: $0) != nil },
            source: { [unowned self] id in
              usesPageSource
                ? MeetingWiring.noteSource(
                  coordinator, rig.history.coordinator, meetingID: id) : source
            },
            flushTyping: { _ in true }, decide: { [unowned self] _, _, _ in decision },
            records: coordinator.noteRecords, show: { [unowned self] url, _ in shown.append(url) },
            showApp: { _ in }, watch: { _ in nil },
            sleep: { _ in throw CancellationError() }, emit: { _ in }, log: { _ in }))
      }

      func vault(_ name: String = "Vault") throws -> URL {
        let vault = folder.appending(path: name)
        try FileManager.default.createDirectory(
          at: vault.appending(path: ".obsidian"), withIntermediateDirectories: true)
        return vault
      }

      func turnOn(parts: [String] = ["summary", "ownNotes"]) async throws {
        let result = await rig.call(
          "meeting.noteApps.set",
          ["app": "obsidian", "on": true, "vault": try vault().path, "parts": parts])
        #expect(DevControlMeetingTests.ok(result) != nil)
      }

      /// A ready meeting. `savesRow`: History has its transcript row, as in the app.
      func meeting(savesRow: Bool = true) async throws -> String {
        await rig.harness.coordinator.start(from: .history)
        let id = try #require(rig.harness.coordinator.meetings.first).id
        await rig.harness.coordinator.stop(reason: .user)
        await MeetingCoordinatorTests.livePassFinished(rig.harness.coordinator, id)
        if savesRow { try await saveRow() }
        return id.uuidString
      }

      func saveRow() async throws {
        let row = try #require(rig.harness.saved.last)
        try await rig.history.coordinator.saveAndShowDurably(row)
      }

      func act(_ id: String, _ action: String) async -> (
        entry: [String: Any], body: [String: Any], text: String
      ) {
        await obsidian(
          "meeting.sent.act", ["meetingID": id, "app": "obsidian", "action": action])
      }

      /// The Obsidian lines' names, in the reply's entry.
      static func lineNames(_ entry: [String: Any]) -> [String] {
        (entry["lines"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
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

      #expect(sent.body["changed"] as? Bool == true)

      // The sender's own guard, not the door, keeps a second send from a second note.
      let again = await door.obsidian("meeting.send", ["meetingID": id, "app": "obsidian"])
      #expect(again.body["changed"] as? Bool == false)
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

    @Test(
      "each act name calls its own button of the sender",
      arguments: DevControlMeetings.NoteAction.allCases)
    func act(_ action: DevControlMeetings.NoteAction) async throws {
      let door = try Door()
      try await door.turnOn(parts: ["summary", "transcript"])
      let id = try await door.meeting()
      func send() async {
        _ = await door.rig.call("meeting.send", ["meetingID": id, "app": "obsidian"])
      }
      /// Sent, then typed in by somebody in the other app.
      func sendAndEdit() async {
        await send()
        door.app.editNote()
      }
      /// Written, but the answer is lost and a search cannot tell.
      func sendUnproven() async {
        door.app.answers = [.madeNoAnswer]
        door.app.findAnswer = .unknown(.unclear)
        await send()
      }

      // What is there before the act, then: the writes, the lines, receipt, stopped, changed.
      let calls: [String]
      var lines: [String] = []
      var receipt = true
      var stopped = false
      var changed = true
      switch action {
      case .update:
        await send()
        door.source.summary = "New text"
        calls = ["create", "update"]
        lines = ["saved"]
      case .keepTheirs, .replaceTheirs:
        await sendAndEdit()
        door.source.summary = "New text"
        let asked = await door.act(id, "update")
        #expect(Door.lineNames(asked.entry) == ["conflict"])
        if action == .keepTheirs {
          calls = ["create"]
        } else {
          calls = ["create", "update, old copy kept"]
        }
        lines = ["saved"]
      case .undo:
        await send()
        calls = ["create", "remove"]
        receipt = false
        stopped = true
      case .confirmRemove, .keepNote:
        await sendAndEdit()
        let asked = await door.act(id, "undo")
        #expect(Door.lineNames(asked.entry) == ["askRemove"])
        if action == .confirmRemove {
          calls = ["create", "remove"]
          receipt = false
          stopped = true
        } else {
          calls = ["create"]
          lines = ["saved"]
        }
      case .cancel, .tryNow:
        door.app.answers = [.refuses(.offline)]
        await send()
        if action == .cancel {
          calls = ["create"]
          receipt = false
          stopped = true
        } else {
          calls = ["create", "create"]
          lines = ["saved"]
        }
      case .sendWithoutTranscript:
        door.app.answers = [.refuses(.tooLarge)]
        await send()
        calls = ["create", "create"]
        lines = ["saved"]
      case .sendAgain:
        await sendUnproven()
        calls = ["create"]
        lines = ["secondCopy"]
        receipt = false
      case .confirmSendAgain:
        await sendUnproven()
        _ = await door.act(id, "sendAgain")
        door.app.findAnswer = nil
        calls = ["create", "create"]
        lines = ["saved"]
      case .closeUnclear:
        await sendUnproven()
        calls = ["create"]
        receipt = false
        stopped = true
      case .open:
        await send()
        calls = ["create"]
        lines = ["saved"]
        changed = false
      }

      let done = await door.act(id, action.rawValue)
      #expect(done.body["action"] as? String == action.rawValue)
      #expect(done.body["changed"] as? Bool == changed)
      #expect(door.app.calls == calls)
      #expect(Door.lineNames(done.entry) == lines)
      #expect(done.entry["receipt"] as? Bool == receipt)
      #expect(done.entry["stopped"] as? Bool == stopped)
      #expect(door.shown == (action == .open ? [FakeNotesApp.address] : []))
      if action == .sendWithoutTranscript || action == .tryNow {
        let meeting = try #require(UUID(uuidString: id))
        guard
          case .loaded(let notes) = await door.rig.harness.coordinator.noteRecords.load(meeting)
        else {
          Issue.record("no record of the sent note")
          return
        }
        #expect(notes[.obsidian]?.receipt?.parts.transcript == (action == .tryNow))
      }
    }

    @Test(
      "a send that fails or waits reads back its line, pending request and reason",
      arguments: [
        (NoteSendFailure.offline, "waiting"), (NoteSendFailure.folderMissing, "folderGone"),
      ])
    func problems(_ reason: NoteSendFailure, _ name: String) async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      door.app.answers = [.refuses(reason)]
      _ = await door.rig.call("meeting.send", ["meetingID": id, "app": "obsidian"])

      for paths in [false, true] {
        let read = await door.obsidian("meeting.sent.get", ["meetingID": id, "paths": paths])
        let line = try #require((read.entry["lines"] as? [[String: Any]])?.first)
        #expect(line["name"] as? String == name)
        #expect(line["action"] as? String == "create")
        #expect(line["reason"] == nil)
        #expect(line["place"] as? String == (paths ? "Meetings" : nil))
        #expect(read.entry["pendingPhase"] as? String == "wanted")
        #expect(read.entry["pendingAction"] as? String == "create")
        #expect(read.entry["problem"] as? String == reason.rawValue)
        #expect(read.entry["receipt"] as? Bool == false)
      }
    }

    @Test("a line that waits for a click names why")
    func lineReason() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      door.decision = .waits(
        .init(
          reason: .declined, app: .obsidian,
          place: .obsidian(vaultPath: "/v", bookmark: nil, folder: "Acme"), client: "Acme"))
      let read = await door.obsidian("meeting.sent.get", ["meetingID": id])
      let line = try #require((read.entry["lines"] as? [[String: Any]])?.first)
      #expect(line["name"] as? String == "notByItself")
      #expect(line["reason"] as? String == "declined")
      #expect(!read.text.contains("Acme"))
    }

    @Test("a send waits for the meeting's saved transcript to be readable")
    func sendWaitsForTranscript() async throws {
      let door = try Door()
      door.usesPageSource = true
      try await door.turnOn(parts: ["ownNotes"])
      let id = try await door.meeting(savesRow: false)
      let meeting = try #require(UUID(uuidString: id))
      await door.rig.harness.coordinator.documents.load(meeting)
      door.rig.harness.coordinator.documents.setNotes(meeting, "Call them back")
      let late = Task {
        try await Task.sleep(for: .milliseconds(200))
        try await door.saveRow()
      }
      let sent = await door.obsidian("meeting.send", ["meetingID": id, "app": "obsidian"])
      try await late.value
      #expect(sent.entry["receipt"] as? Bool == true)
      #expect(door.app.calls == ["create"])
    }

    @Test("clients and everyone else change through the model, and names show only when asked")
    func clients() async throws {
      let door = try Door()
      try await door.turnOn()
      func set(_ args: [String: Any]) async -> [String: Any]? {
        DevControlMeetingTests.ok(await door.rig.call("meeting.noteApps.set", args))
      }
      let added = await set([
        "client": "add", "name": "Acme", "domains": ["Acme.example"], "app": "obsidian",
        "folder": "Clients/Acme",
      ])
      #expect(added?["clientCount"] as? Int == 1)
      let client = try #require(door.model.setup.clients.first)
      #expect(client.name == "Acme")
      #expect(client.domains == ["acme.example"])
      #expect(client.place.displayName == "Clients/Acme")
      #expect(client.automaticSince == nil)

      let id = client.id.uuidString
      _ = await set(["client": "switch", "id": id, "on": true])
      let since = try #require(door.model.setup.clients.first?.automaticSince)
      _ = await set(["client": "switch", "id": id, "on": true])
      #expect(door.model.setup.clients.first?.automaticSince == since)
      _ = await set(["everyoneElse": true, "app": "obsidian"])
      #expect(door.model.setup.everyoneElse?.app == .obsidian)

      let quiet = await door.obsidian("meeting.noteApps.get", [:])
      let listed = try #require((quiet.body["clients"] as? [[String: Any]])?.first)
      #expect(listed["id"] as? String == id)
      #expect(listed["automatic"] as? Bool == true)
      #expect(quiet.body["everyoneElse"] as? String == "obsidian")
      #expect(!quiet.text.lowercased().contains("acme"))
      let asked = await door.obsidian("meeting.noteApps.get", ["paths": true])
      let named = try #require((asked.body["clients"] as? [[String: Any]])?.first)
      #expect(named["name"] as? String == "Acme")
      #expect(named["domains"] as? [String] == ["acme.example"])
      #expect((named["place"] as? [String: Any])?["folder"] as? String == "Clients/Acme")

      _ = await set(["client": "switch", "id": id, "on": false])
      #expect(door.model.setup.clients.first?.automaticSince == nil)
      _ = await set(["client": "remove", "id": id])
      _ = await set(["everyoneElse": false])
      #expect(door.model.setup.clients.isEmpty)
      #expect(door.model.setup.everyoneElse == nil)
    }

    @Test("the reply about a meeting says what the pop-up suggests")
    func suggestion() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      let meeting = try #require(UUID(uuidString: id))
      let coordinator = door.rig.harness.coordinator
      func suggested(paths: Bool = false) async -> (kind: String?, name: String?, text: String) {
        let read = await door.obsidian("meeting.sent.get", ["meetingID": id, "paths": paths])
        let suggestion = read.body["suggestion"] as? [String: Any]
        return (suggestion?["kind"] as? String, suggestion?["name"] as? String, read.text)
      }
      #expect(await suggested().kind == "meetings")

      coordinator.sendRules = MeetingSendRules(
        documents: coordinator.documents,
        dependencies: .init(
          setup: { [model = door.model] in model.setup },
          record: { [door] id in
            var record = coordinator.record(id: id)
            if let title = door.shownTitle { record?.title = title }
            return record
          },
          meetings: { coordinator.meetings }, hasReadEveryMeeting: { true },
          callLogVersion: { _ in 0 }, readCallNames: { _ in [] }, usesCalendar: { true },
          calendarAccess: { .granted }, readCalendarAccess: { true }, hasTranscript: { _ in true },
          summaryHold: { _ in nil }, isSummaryOutOfDate: { _ in false }, lookAgain: { _ in },
          lookAtAll: {}))
      #expect(
        await coordinator.documents.recordFacts(meeting, MeetingSendRulesTests.callFacts()))
      let quiet = await suggested()
      #expect(quiet.kind == "client")
      #expect(!quiet.text.lowercased().contains("acme"))
      #expect(await suggested(paths: true).name == "Acme")
      door.shownTitle = "Interview with Dana"
      #expect(await suggested().kind == "interview")
    }

    @Test("another vault takes the client folders and keeps the folder name")
    func anotherVault() async throws {
      let door = try Door()
      let first = try door.vault("First")
      let second = try door.vault("Second")
      _ = await door.rig.call(
        "meeting.noteApps.set",
        ["app": "obsidian", "on": true, "vault": first.path, "folder": "Calls"])
      let client = NotePlace.obsidian(vaultPath: first.path, bookmark: nil, folder: "Acme")
      #expect(
        door.model.save {
          $0.clients = [.init(name: "Acme", domains: ["acme.example"], place: client)]
        })

      let moved = await door.rig.call(
        "meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": second.path])
      #expect(DevControlMeetingTests.ok(moved) != nil)
      for (place, folder) in [
        (door.model.setup[.obsidian]?.meetings, "Calls"),
        (door.model.setup.clients.first?.place, "Acme"),
      ] {
        guard case .obsidian(let vaultPath, _, let name)? = place else {
          Issue.record("not an Obsidian place")
          continue
        }
        #expect(URL(filePath: vaultPath).lastPathComponent == "Second")
        #expect(name == folder)
      }
    }

    @Test("a setup that a newer version saved is refused and left as it was")
    func newerSetup() async throws {
      let door = try Door()
      let directory = door.folder.appending(path: "setup")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let file = directory.appending(path: NoteAppsStore.fileName)
      let bytes = Data(#"{"formatVersion": 99}"#.utf8)
      try bytes.write(to: file)
      let result = await door.rig.call(
        "meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": try door.vault().path])
      #expect(DevControlMeetingTests.code(result) == "rejected")
      #expect(try Data(contentsOf: file) == bytes)
    }

    @Test("unknown apps, meetings, actions and folders are refused, never ok")
    func refusals() async throws {
      let door = try Door()
      try await door.turnOn()
      let id = try await door.meeting()
      let other = UUID().uuidString
      func add(_ change: [String: Any]) -> [String: Any] {
        ["client": "add", "name": "Acme", "domains": ["acme.example"], "app": "obsidian"]
          .merging(change) { $1 }
      }
      let cases: [(String, [String: Any], String)] = [
        ("meeting.noteApps.get", ["paths": 1], "badArgs"),
        ("meeting.noteApps.set", ["app": "evernote", "on": false], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": true], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": "relative"], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": false, "parts": ["summary"]], "badArgs"),
        ("meeting.noteApps.set", ["app": "obsidian", "on": true, "vault": "/nowhere"], "badValue"),
        ("meeting.noteApps.set", ["app": "notion", "on": false], "rejected"),
        ("meeting.noteApps.set", ["client": "rename", "id": other], "badArgs"),
        ("meeting.noteApps.set", ["client": "remove", "id": other, "on": true], "badArgs"),
        ("meeting.noteApps.set", ["client": "remove", "id": "acme"], "badArgs"),
        ("meeting.noteApps.set", ["client": "switch", "id": other, "on": 1], "badArgs"),
        ("meeting.noteApps.set", ["client": "switch", "id": other], "badArgs"),
        ("meeting.noteApps.set", ["client": "switch", "id": other, "on": true], "notFound"),
        ("meeting.noteApps.set", ["client": "remove", "id": other], "notFound"),
        ("meeting.noteApps.set", add(["name": " "]), "badArgs"),
        ("meeting.noteApps.set", add(["domains": [String]()]), "badArgs"),
        ("meeting.noteApps.set", add(["domains": ["dana@acme.example"]]), "badArgs"),
        ("meeting.noteApps.set", add(["folder": "../x"]), "badArgs"),
        ("meeting.noteApps.set", add(["app": "notion"]), "rejected"),
        ("meeting.noteApps.set", ["everyoneElse": true], "badArgs"),
        ("meeting.noteApps.set", ["everyoneElse": 0], "badArgs"),
        ("meeting.noteApps.set", ["everyoneElse": false, "app": "obsidian"], "badArgs"),
        ("meeting.noteApps.set", ["everyoneElse": true, "app": "appleNotes"], "rejected"),
        ("meeting.send", ["meetingID": id, "app": "evernote"], "badArgs"),
        ("meeting.send", ["meetingID": id, "app": "appleNotes"], "rejected"),
        ("meeting.sent.act", ["meetingID": id, "app": "notion", "action": "undo"], "rejected"),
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
      #expect(door.model.setup.clients.isEmpty)
      #expect(door.model.setup.everyoneElse == nil)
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
