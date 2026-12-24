import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprServices

#if DEBUG
  /// The `meeting.note_sent` row's shape (#5652). When this fails, the founder's query on who
  /// sends notes again and what fails reads a property that is missing or renamed, or the row
  /// carries something beyond the approved closed values and flags.
  @MainActor
  @Suite("meeting.note_sent: approved typed fields, nothing else (#5652)", .serialized,
    .tags(.observabilityContract))
  struct MeetingNoteSentTelemetryTests {
    final class Box: @unchecked Sendable {
      // Test-only capture box; the hook is called synchronously inside the emit on this actor.
      var events: [CapturedTelemetryEvent] = []
    }

    private func capture(_ event: MeetingNoteSentTelemetry) -> CapturedTelemetryEvent? {
      let box = Box()
      let service = TelemetryService.shared
      let previous = service.testEventHook
      service.testEventHook = { captured in
        if captured.name == "meeting.note_sent" { box.events.append(captured) }
      }
      defer { service.testEventHook = previous }
      service.trackMeetingNoteSent(event)
      #expect(box.events.count == 1)
      return box.events.first
    }

    @Test("a done row carries exactly the approved properties and no reason")
    func doneRow() throws {
      let event = MeetingNoteSentTelemetry(
        app: .appleNotes, action: .create, by: .automatic, outcome: .done, reason: .offline,
        parts: NoteParts(summary: true, ownNotes: false, transcript: true), knownClient: true)
      let row = try #require(capture(event))
      #expect(
        row.stringProps == [
          "note_app": "apple_notes", "action": "create", "by": "automatic", "outcome": "done",
        ])
      #expect(
        row.boolProps == [
          "part_summary": true, "part_own_notes": false, "part_transcript": true,
          "known_client": true,
        ])
      #expect(TelemetryService.meetingNoteSentProperties(event).count == 8)
    }

    @Test("a failed row carries its reason")
    func failedRow() throws {
      let event = MeetingNoteSentTelemetry(
        app: .notion, action: .update, by: .click, outcome: .failed, reason: .signInNeeded,
        parts: NoteParts(summary: false, ownNotes: true, transcript: false), knownClient: false)
      let row = try #require(capture(event))
      #expect(
        row.stringProps == [
          "note_app": "notion", "action": "update", "by": "click", "outcome": "failed",
          "reason": "sign_in_needed",
        ])
      #expect(
        row.boolProps == [
          "part_summary": false, "part_own_notes": true, "part_transcript": false,
          "known_client": false,
        ])
      #expect(TelemetryService.meetingNoteSentProperties(event).count == 9)
    }

    @Test("every property leaves the app with the value we gave it", arguments: NoteApp.allCases)
    func survivesTheLastStep(app: NoteApp) throws {
      let props = TelemetryService.meetingNoteSentProperties(
        MeetingNoteSentTelemetry(
          app: app, action: .update, by: .automatic, outcome: .failed, reason: .placeReadOnly,
          parts: NoteParts(summary: true, ownNotes: false, transcript: true), knownClient: true))
      let sent = try #require(
        ObservabilityBootstrap.processPostHogEvent(
          name: "meeting.note_sent", properties: props, uuid: UUID()))
      for (key, value) in props {
        #expect("\(sent[key] ?? "missing")" == "\(value)", "\(key)")
      }
    }

    @Test("every failure reason has its own snake_case wire value")
    func reasonValues() {
      let values = NoteSendFailure.allCases.map { reason in
        TelemetryService.meetingNoteSentProperties(
          MeetingNoteSentTelemetry(
            app: .obsidian, action: .remove, by: .click, outcome: .failed, reason: reason,
            parts: NoteParts(), knownClient: false))["reason"] as? String
      }
      #expect(
        values == [
          "offline", "server_unavailable", "vault_missing", "folder_missing",
          "permission_refused", "sign_in_needed", "sign_in_unreadable", "blocked_by_admin",
          "place_read_only", "note_locked", "too_large", "app_changed", "typing_not_saved",
          "write_failed", "record_not_saved", "other_workspace", "holds_pages", "holds_files",
          "note_missing", "unclear",
        ])
    }

    @Test("app, action, starter and outcome are closed values")
    func closedValues() {
      let apps = NoteApp.allCases.map { app in
        TelemetryService.meetingNoteSentProperties(
          MeetingNoteSentTelemetry(
            app: app, action: .create, by: .click, outcome: .done, reason: nil,
            parts: NoteParts(), knownClient: false))["note_app"] as? String
      }
      #expect(apps == ["obsidian", "notion", "apple_notes"])
      #expect(
        [PendingNote.Action.create, .update, .remove].map(\.rawValue) == [
          "create", "update", "remove",
        ])
      #expect(MeetingNoteSentTelemetry.By.allCases.map(\.rawValue) == ["click", "automatic"])
      #expect(
        MeetingNoteSentTelemetry.Outcome.allCases.map(\.rawValue) == [
          "done", "failed", "unsure", "conflict",
        ])
    }
  }
#endif
