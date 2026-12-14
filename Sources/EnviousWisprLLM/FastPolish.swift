import EnviousWisprCore
import Foundation
import os

/// #5393: the pieces Faster polish shares between the OpenAI and Claude connectors.
///
/// A Faster polish is one request for the provider's fast lane (OpenAI `service_tier: "fast"`
/// on the Responses API, Claude `speed: "fast"`), given at most `FastAttempt.budgetSeconds`,
/// with no retries. Any failure falls back to the connector's standard request inside the
/// same polish. The weekly cloud model routine sends the same one request to learn which
/// models have a fast lane (`CloudModelRoutineReceipt`).

/// What one fast-lane send produced.
enum FastSendResult: Sendable {
  /// A usable answer. `served` is true when the provider said it used its fast lane.
  case answered(LLMResult, served: Bool)
  /// The provider said this model has no fast lane (OpenAI HTTP 400 naming `service_tier`,
  /// Claude HTTP 400 naming the `speed` parameter).
  case refused
}

/// Models whose provider refused the fast lane this app run. Never persisted: the weekly
/// model list owns what is known across runs, and a relaunch tries again.
enum FastModeRefusals {
  private static let refused = OSAllocatedUnfairLock<Set<String>>(initialState: [])

  private static func key(_ provider: LLMProvider, _ model: String) -> String {
    "\(provider.rawValue)/\(model)"
  }

  static func contains(_ provider: LLMProvider, model: String) -> Bool {
    refused.withLock { $0.contains(key(provider, model)) }
  }

  /// Returns true when newly recorded, so the caller logs once.
  @discardableResult
  static func record(_ provider: LLMProvider, model: String) -> Bool {
    refused.withLock { $0.insert(key(provider, model)).inserted }
  }

  /// Test hook: forget one model so scripted transport tests stay independent.
  static func reset(_ provider: LLMProvider, model: String) {
    _ = refused.withLock { $0.remove(key(provider, model)) }
  }
}

enum FastAttemptRunner {
  /// How the fast attempt ended when it did not return a usable answer.
  enum Miss: Error, Sendable {
    case refused
    /// Failed or ran past its budget; the standard request answers instead.
    case notServed(String)
  }

  /// Runs `send` for at most `budgetSeconds`. A cancelled CALLER is rethrown as
  /// `CancellationError`, so the standard request never starts after the dictation was
  /// abandoned. Every other failure, and the budget running out, is a `Miss`.
  static func run(
    budgetSeconds: Double,
    send: @escaping @Sendable () async throws -> FastSendResult
  ) async throws -> Result<(LLMResult, served: Bool), Miss> {
    enum Lap: Sendable {
      case sent(FastSendResult)
      case budgetEnded
    }
    let lap: Result<Lap, Error>
    do {
      lap = .success(
        try await withThrowingTaskGroup(of: Lap.self) { group in
          group.addTask { .sent(try await send()) }
          group.addTask {
            try await Task.sleep(for: .seconds(budgetSeconds))
            return .budgetEnded
          }
          defer { group.cancelAll() }
          guard let first = try await group.next() else { return .budgetEnded }
          return first
        })
    } catch {
      lap = .failure(error)
    }
    if Task.isCancelled { throw CancellationError() }
    switch lap {
    case .success(.sent(.answered(let result, let served))):
      return .success((result, served))
    case .success(.sent(.refused)):
      return .failure(.refused)
    case .success(.budgetEnded):
      return .failure(.notServed("budget"))
    case .failure(let error):
      return .failure(.notServed(shortReason(error)))
    }
  }

  static func shortReason(_ error: Error) -> String {
    if let urlError = error as? URLError { return "urlerror_\(urlError.code.rawValue)" }
    if case LLMError.classified(let reason) = error { return "\(reason)" }
    return "\(type(of: error))"
  }

  static func log(provider: String, model: String, outcome: FastPolishOutcome, detail: String?) {
    let suffix = detail.map { " reason=\($0)" } ?? ""
    Task {
      await AppLogger.shared.log(
        "Faster polish provider=\(provider) model=\(model) outcome=\(outcome.rawValue)\(suffix)",
        level: .info, category: "LLM")
    }
  }
}
