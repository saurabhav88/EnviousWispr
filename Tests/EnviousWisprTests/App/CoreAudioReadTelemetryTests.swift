import EnviousWisprAudio
import EnviousWisprServices
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

/// #4021: `audio.core_audio_read_stuck` is the only fleet signal that a Core Audio read got no
/// answer (or later recovered). When these fail, the post-release check would read a wrong or
/// missing count, or the event would carry something it must not.
#if DEBUG
@MainActor
@Suite("Core Audio read telemetry", .tags(.observabilityContract))
struct CoreAudioReadTelemetryTests {
  /// Installs the test hook, runs `body` synchronously, restores it (never across an await).
  private func capture(_ body: () -> Void) -> [CapturedTelemetryEvent] {
    let events = OSAllocatedUnfairLock(initialState: [CapturedTelemetryEvent]())
    TelemetryService.shared.testEventHook = { event in
      if event.name == "audio.core_audio_read_stuck" { events.withLock { $0.append(event) } }
    }
    defer { TelemetryService.shared.testEventHook = nil }
    body()
    return events.withLock { $0 }
  }

  @Test("A timeout sends read, phase and bound only")
  func timedOutShape() {
    let events = capture {
      CoreAudioLaneReporting.report(
        name: "device_snapshot", phase: .timedOut, bound: .seconds(1), returnedAfter: nil)
    }
    #expect(
      events == [
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: ["read": "device_snapshot", "phase": "timed_out"],
          intProps: ["bound_ms": 1000])
      ])
  }

  @Test("A recovery adds how long the read took, with the bound that read was given")
  func recoveredShape() {
    let events = capture {
      CoreAudioLaneReporting.report(
        name: "choice_validation", phase: .recovered, bound: .milliseconds(1500),
        returnedAfter: .milliseconds(4250))
    }
    #expect(
      events == [
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: ["read": "choice_validation", "phase": "recovered"],
          intProps: ["bound_ms": 1500, "returned_after_ms": 4250])
      ])
  }

  /// #4601 §3.8: the audio-unit lane's stuck jobs reach the same event with their own reads.
  @Test("A stuck microphone start and its recovery send microphone_start with the job's limit")
  func audioUnitLaneShapes() {
    let events = capture {
      AudioUnitLaneReporting.report(
        name: "microphone_start", phase: .timedOut, limit: .seconds(5), after: nil)
      AudioUnitLaneReporting.report(
        name: "microphone_start", phase: .recovered, limit: .seconds(5), after: .milliseconds(7300))
      AudioUnitLaneReporting.report(
        name: "running_probe", phase: .timedOut, limit: .seconds(1), after: nil)
      AudioUnitLaneReporting.report(
        name: "microphone_release", phase: .timedOut, limit: .seconds(5), after: nil)
      AudioUnitLaneReporting.report(name: "not_a_lane_job", phase: .timedOut, limit: .seconds(1), after: nil)
    }
    #expect(
      events == [
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: ["read": "microphone_start", "phase": "timed_out"],
          intProps: ["bound_ms": 5000]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: ["read": "microphone_start", "phase": "recovered"],
          intProps: ["bound_ms": 5000, "returned_after_ms": 7300]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: ["read": "microphone_probe", "phase": "timed_out"],
          intProps: ["bound_ms": 1000]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_release", "phase": "timed_out", "release_step": "unknown",
          ],
          intProps: ["bound_ms": 5000]),
      ])
  }

  /// #4934: only a release row names a step; only a recovery carries the refusal count.
  @Test("A release row names its step, and a recovery counts the refused starts")
  func releaseStepFields() {
    let events = capture {
      AudioUnitLaneReporting.report(
        name: "microphone_release", phase: .timedOut, limit: .seconds(5), after: nil, step: .stop,
        refusedWhileStuck: 3)
      AudioUnitLaneReporting.report(
        name: "microphone_release", phase: .recovered, limit: .seconds(5), after: .seconds(15),
        step: .stop, refusedWhileStuck: 0)
      AudioUnitLaneReporting.report(
        name: "microphone_start", phase: .recovered, limit: .seconds(5), after: .seconds(6),
        step: .stop, refusedWhileStuck: 2)
    }
    #expect(
      events == [
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_release", "phase": "timed_out", "release_step": "stop",
          ],
          intProps: ["bound_ms": 5000]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_release", "phase": "recovered", "release_step": "stop",
          ],
          intProps: ["bound_ms": 5000, "returned_after_ms": 15000, "refused_while_stuck": 0]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: ["read": "microphone_start", "phase": "recovered"],
          intProps: ["bound_ms": 5000, "returned_after_ms": 6000, "refused_while_stuck": 2]),
      ])
  }

  /// #4934: every lane step maps to its own value in the event vocabulary; a swap changes the
  /// dashboard's answer to "which native call hung".
  @Test("Every release step maps to its own event vocabulary value")
  func everyReleaseStepMapsToItsOwnValue() {
    // The right-hand strings are the literal `release_step` values the dashboard receives.
    let labels: [(AudioUnitLane.ReleaseStep?, String)] = [
      (nil, "unknown"),
      (.notStarted, "not_started"),
      (.listenerRemoval, "listener_removal"),
      (.stop, "stop"),
      (.uninitialize, "uninitialize"),
      (.dispose, "dispose"),
      (.cleanup, "cleanup"),
    ]
    // Through the real report path, so the emitted row is what is checked, not the lookup alone.
    let sent = capture {
      for (input, _) in labels {
        AudioUnitLaneReporting.report(
          name: "microphone_release", phase: .timedOut, limit: .seconds(5), after: nil, step: input)
      }
    }
    #expect(sent.map { $0.stringProps["release_step"] } == labels.map { Optional($0.1) })
    let table = labels.map { ($0.0, AudioUnitLaneReporting.releaseStep($0.0)) }
    #expect(
      table.compactMap { $0.1.rawValue }.count == Set(table.map { $0.1.rawValue }).count,
      "each input has its own distinct output")
    #expect(
      Set(table.map { $0.1 }.map(\.rawValue))
        == Set(CoreAudioReadTelemetry.ReleaseStep.allCases.map(\.rawValue)),
      "the table covers the whole vocabulary")
  }

  /// Every job name the lane is given in the shipped code has a row in the mapping, so a stuck
  /// job is never silently dropped. Reads the two submitting files' literal names; the lane's
  /// own default release name is listed by hand.
  @Test("Every audio-unit lane job name maps to the event vocabulary")
  func everyLaneJobNameIsMapped() throws {
    var names: Set<String> = ["microphone_release"]
    let pattern = try NSRegularExpression(pattern: #"lane\.(?:run|open)\(\s*"([a-z_]+)""#)
    for file in [
      "Sources/EnviousWisprAudio/HALDeviceInputSource.swift",
      "Sources/EnviousWisprAudio/AudioCaptureManager.swift",
    ] {
      let text = try String(contentsOf: RepoRoot.url.appending(path: file), encoding: .utf8)
      for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        if let range = Range(match.range(at: 1), in: text) { names.insert(String(text[range])) }
      }
    }
    #expect(names.count >= 6, "the scan found too few names: \(names.sorted())")
    #expect(Set(AudioUnitLaneReporting.readForOperation.keys) == names)
  }

  @Test("Recovery details emit on recovered only, omit skipped steps, and carry zero UIDs")
  func recoveryDetailsAndSkippedDispose() {
    let events = capture {
      // Timed-out rows must omit all recovery-only properties even if a detail is supplied.
      AudioUnitLaneReporting.report(
        name: "microphone_release", phase: .timedOut, limit: .seconds(5), after: nil, step: .stop,
        detail: AudioUnitLane.RecoveryDetail(stopStatus: 60, skippedDispose: true))
      // Empirical stop timeout recovery: stop_os_status + skipped_dispose=true, nil uninit/dispose omitted.
      AudioUnitLaneReporting.report(
        name: "microphone_release", phase: .recovered, limit: .seconds(5), after: .seconds(15),
        step: .stop, refusedWhileStuck: 0,
        detail: AudioUnitLane.RecoveryDetail(
          stopStatus: 60, uninitializeStatus: nil, disposeStatus: nil, skippedDispose: true))
      // Healthy slow release recovery: skipped_dispose false is omitted; statuses emitted.
      AudioUnitLaneReporting.report(
        name: "microphone_release", phase: .recovered, limit: .seconds(5), after: .seconds(6),
        step: .dispose, refusedWhileStuck: 0,
        detail: AudioUnitLane.RecoveryDetail(
          stopStatus: 0, uninitializeStatus: 0, disposeStatus: 0, skippedDispose: false))
      // Slow open failure recovery: strips prepare prefix onto closed OpenStep vocabulary.
      AudioUnitLaneReporting.report(
        name: "microphone_start", phase: .recovered, limit: .seconds(5), after: .seconds(7),
        refusedWhileStuck: 1,
        detail: AudioUnitLane.RecoveryDetail(
          openOutcome: .failed,
          openStep: "HALDeviceInputSource.prepare.start",
          openStatus: -50))
      // Unknown open step collapses to `.other` (never free text).
      AudioUnitLaneReporting.report(
        name: "microphone_start", phase: .recovered, limit: .seconds(5), after: .seconds(8),
        refusedWhileStuck: 0,
        detail: AudioUnitLane.RecoveryDetail(
          openOutcome: .failed,
          openStep: "HALDeviceInputSource.prepare.unmapped_device_uid_123",
          openStatus: nil))
    }

    #expect(
      events == [
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_release", "phase": "timed_out", "release_step": "stop",
          ],
          intProps: ["bound_ms": 5000]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_release", "phase": "recovered", "release_step": "stop",
          ],
          intProps: [
            "bound_ms": 5000, "returned_after_ms": 15000, "refused_while_stuck": 0,
            "stop_os_status": 60,
          ],
          boolProps: ["skipped_dispose": true]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_release", "phase": "recovered", "release_step": "dispose",
          ],
          intProps: [
            "bound_ms": 5000, "returned_after_ms": 6000, "refused_while_stuck": 0,
            "stop_os_status": 0, "uninitialize_os_status": 0, "dispose_os_status": 0,
          ]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_start", "phase": "recovered", "open_outcome": "failed",
            "open_step": "start",
          ],
          intProps: [
            "bound_ms": 5000, "returned_after_ms": 7000, "refused_while_stuck": 1,
            "open_os_status": -50,
          ]),
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: [
            "read": "microphone_start", "phase": "recovered", "open_outcome": "failed",
            "open_step": "other",
          ],
          intProps: [
            "bound_ms": 5000, "returned_after_ms": 8000, "refused_while_stuck": 0,
          ]),
      ])
  }

  @Test("A timeout never carries returned_after_ms, and an unknown read name sends nothing")
  func omissionsAndClosedVocabulary() {
    let timedOut = capture {
      TelemetryService.shared.coreAudioReadStuck(
        read: .deviceSnapshot, phase: .timedOut, boundMs: 1000, returnedAfterMs: 999)
    }
    #expect(timedOut.first?.intProps == ["bound_ms": 1000])
    let unknown = capture {
      CoreAudioLaneReporting.report(
        name: "some free text", phase: .timedOut, bound: .seconds(1), returnedAfter: nil)
    }
    #expect(unknown.isEmpty)

    // Every property that reaches the vendors, whatever its type: exactly these keys.
    let keys = OSAllocatedUnfairLock(initialState: [Set<String>]())
    TelemetryService.shared.testRawPropertiesHook = { name, props in
      guard name == "audio.core_audio_read_stuck" else { return }
      let names = Set(props.keys)
      keys.withLock { $0.append(names) }
    }
    defer { TelemetryService.shared.testRawPropertiesHook = nil }
    TelemetryService.shared.coreAudioReadStuck(read: .choiceValidation, phase: .recovered, boundMs: 1000, returnedAfterMs: 2000)
    TelemetryService.shared.coreAudioReadStuck(read: .deviceSnapshot, phase: .timedOut, boundMs: 1000)
    #expect(
      keys.withLock { $0 } == [
        ["read", "phase", "bound_ms", "returned_after_ms"], ["read", "phase", "bound_ms"],
      ], "no device name, UID or other content")
    #expect(
      Set(CoreAudioReadTelemetry.Read.allCases.map(\.rawValue)) == [
        "device_snapshot", "choice_validation", "microphone_start", "microphone_release",
        "microphone_probe",
      ])
    #expect(
      Set(CoreAudioReadTelemetry.Phase.allCases.map(\.rawValue)) == ["timed_out", "recovered"])
  }
}
#endif
