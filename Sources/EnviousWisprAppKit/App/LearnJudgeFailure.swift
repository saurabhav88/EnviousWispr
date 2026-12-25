import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import os

/// #3105: defects of the learning judge (the bundled `DictionaryJudge`, #5673) that reach
/// Sentry. Our own shipped model failing is a defect (sentry-operations.md RULE:
/// sentry-for-bugs-posthog-for-behaviour); a busy-Mac deadline or a watcher that
/// lost the text is behaviour and stays a PostHog count (`learn_judged`,
/// `learn_observation_ended`). Never text: a closed kind and cause, the judge
/// revision, the arm and the macOS major.
enum LearnJudgeFailure: Error, Equatable, Sendable, CaseIterable {
  /// The bundled model did not load (`OutputClassifierDisabledReason`).
  case modelLoadFailed
  /// The request the watcher built was refused (`CorrectionJudgeRequestError`).
  case requestBuildFailed
}

extension LearnJudgeFailure: StableSentryErrorIdentity {
  var sentryFingerprintDescriptor: String {
    switch self {
    case .modelLoadFailed: "LearnJudgeFailure#model_load_failed"
    case .requestBuildFailed: "LearnJudgeFailure#request_build_failed"
    }
  }

  var sentrySemanticID: String {
    switch self {
    case .modelLoadFailed: "learn_judge.model_load_failed"
    case .requestBuildFailed: "learn_judge.request_build_failed"
    }
  }
}

/// Reports each `LearnJudgeFailure` kind once per process. The latch belongs to
/// the reporter, so a test's reporter never shares state with production's.
final class LearnJudgeFailureReporter: Sendable {
  typealias Capture = @Sendable (LearnJudgeFailure, _ cause: String, _ extra: [String: String]) ->
    Void

  static let shared = LearnJudgeFailureReporter()

  private let reported = OSAllocatedUnfairLock<Set<LearnJudgeFailure>>(initialState: [])
  private let capture: Capture
  private let osMajor: Int

  init(
    osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    capture: @escaping Capture = LearnJudgeFailureReporter.sentry
  ) {
    self.osMajor = osMajor
    self.capture = capture
  }

  /// `cause` is a closed snake_case token from the failing layer's own enum.
  /// Returns whether this call reported (the first of its kind this process).
  @discardableResult
  func report(_ failure: LearnJudgeFailure, cause: String) -> Bool {
    let first = reported.withLock { $0.insert(failure).inserted }
    guard first else { return false }
    capture(
      failure, cause,
      [
        "kind": failure.sentrySemanticID, "cause": cause,
        "arm": TelemetryService.LearnFromEditsTelemetry.Arm.classifier.rawValue,
        "os_major": String(osMajor), "judge_revision": DictionaryJudge.revision,
      ])
    return true
  }

  static let sentryStage = "learn_from_edits"

  /// `captureError` is main-actor isolated, so the capture hops. The latch already decided.
  static let sentry: Capture = { failure, cause, extra in
    Task { @MainActor in
      SentryBreadcrumb.captureError(
        failure, category: .learnJudgeFailure, stage: sentryStage, extra: extra,
        fingerprintDetail: cause)
    }
  }
}
