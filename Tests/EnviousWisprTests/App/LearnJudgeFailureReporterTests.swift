import EnviousWisprCore
import EnviousWisprLLM
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #3105: defects of the learning judge reach Sentry once per process per kind, with a closed
/// cause and no text.
@Suite("Learning judge failure reports (#3105)", .tags(.observabilityContract))
struct LearnJudgeFailureReporterTests {
  private final class Captured: Sendable {
    let calls = OSAllocatedUnfairLock<[(LearnJudgeFailure, String, [String: String])]>(
      initialState: [])
  }

  private func reporter() -> (LearnJudgeFailureReporter, Captured) {
    let captured = Captured()
    let reporter = LearnJudgeFailureReporter(osMajor: 27) { failure, cause, extra in
      captured.calls.withLock { $0.append((failure, cause, extra)) }
    }
    return (reporter, captured)
  }

  @Test("each kind reports once per process; a second kind still reports")
  func oncePerKind() {
    let (reporter, captured) = reporter()
    #expect(reporter.report(.requestBuildFailed, cause: "question_mismatch"))
    #expect(!reporter.report(.requestBuildFailed, cause: "unchanged_run"))
    #expect(reporter.report(.modelLoadFailed, cause: "model_load_failed"))
    let kinds = captured.calls.withLock { $0.map(\.0) }
    #expect(kinds == [.requestBuildFailed, .modelLoadFailed])
  }

  @Test("the payload names kind, closed cause, arm, revision and macOS, and nothing else")
  @MainActor func payloadIsClosed() throws {
    let (reporter, captured) = reporter()
    LearnFromEditsWiring.judgeUnavailableHandler(
      availability: LearnFromEditsAvailability(), reporter: reporter)(.missingFile)
    let call = try #require(captured.calls.withLock { $0.first })
    #expect(call.0 == .modelLoadFailed)
    #expect(call.1 == "missing_file")
    #expect(
      call.2 == [
        "kind": "learn_judge.model_load_failed", "cause": "missing_file", "arm": "classifier",
        "os_major": "27", "judge_revision": "dj-1",
      ])
  }

  @Test("request errors map to closed causes without their values")
  func causeCodes() {
    #expect(CorrectionJudgeRequestError.tooManyCandidates(9).causeCode == "too_many_candidates")
    #expect(CorrectionJudgeRequestError.unchangedRun(id: 2).causeCode == "unchanged_run")
    #expect(CorrectionJudgeRequestError.questionMismatch.causeCode == "question_mismatch")
  }

  @MainActor
  @Test("the Sentry event carries the reporter's payload, groups by kind and cause, and holds no path or text")
  func eventGrouping() throws {
    // The same arguments `LearnJudgeFailureReporter.sentry` hands `captureError`, which builds
    // its event with `makeHandledErrorEvent`, including the audio-environment merge.
    let (reporter, captured) = reporter()
    reporter.report(.modelLoadFailed, cause: "shape_mismatch")
    let call = try #require(captured.calls.withLock { $0.first })
    // A deterministic audio environment, so the merged event's whole `extra` is known.
    let loaded = SentryBreadcrumb.withAudioEnvironmentProvider({ ["snapshot_status": "fresh"] }) {
      SentryBreadcrumb.makeHandledErrorEvent(
        call.0, category: .learnJudgeFailure, stage: LearnJudgeFailureReporter.sentryStage,
        extra: call.2, fingerprintDetail: call.1, environment: "production")
    }
    let extra = try #require(loaded.extra)
    #expect(
      Set(extra.keys)
        == ["kind", "cause", "arm", "os_major", "judge_revision", "audio_environment"])
    #expect(extra["kind"] as? String == "learn_judge.model_load_failed")
    #expect(extra["cause"] as? String == "shape_mismatch")
    #expect(extra["arm"] as? String == "classifier")
    #expect(extra["os_major"] as? String == "27")
    #expect(extra["judge_revision"] as? String == "dj-1")
    #expect(
      loaded.fingerprint
        == [
          "handled_error", "learn_judge_failure", "LearnJudgeFailure#model_load_failed",
          "shape_mismatch", "production",
        ])
    let environment = try #require(extra["audio_environment"] as? [String: Any])
    #expect(Set(environment.keys) == ["snapshot_status"])
    #expect(environment["snapshot_status"] as? String == "fresh")
    #expect(loaded.tags?["pipeline.stage"] == "learn_from_edits")
    let event = SentryBreadcrumb.makeHandledErrorEvent(
      LearnJudgeFailure.requestBuildFailed, category: .learnJudgeFailure,
      stage: LearnJudgeFailureReporter.sentryStage,
      extra: ["cause": "question_mismatch"], fingerprintDetail: "question_mismatch",
      environment: "production")
    #expect(event.message?.formatted == "learn_judge_failure: LearnJudgeFailure#request_build_failed")
    #expect(
      event.fingerprint
        == [
          "handled_error", "learn_judge_failure", "LearnJudgeFailure#request_build_failed",
          "question_mismatch", "production",
        ])
    #expect(event.tags?["error.identity"] == "learn_judge.request_build_failed")
    #expect(
      LearnJudgeFailure.allCases.map(\.sentryFingerprintDescriptor) == [
        "LearnJudgeFailure#model_load_failed", "LearnJudgeFailure#request_build_failed",
      ])
  }
}
