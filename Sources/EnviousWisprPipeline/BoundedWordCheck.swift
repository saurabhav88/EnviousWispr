import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation

/// Asks a word check and never waits longer than it was told to. Shared by the two callers that stand
/// between a dictation and its paste: learned words (#3105), and the names on screen (#5556).
enum BoundedWordCheck {
  enum Answer: Sendable {
    case decided([LearnedWordCheckDecision])
    case late
    case cancelled
    case failed
  }

  /// Ends when the given time is over. A test gives its own, so that a busy Mac cannot decide it.
  typealias Timer = @Sendable (Duration) async -> Void
  static let realTime: Timer = { try? await Task.sleep(for: $0) }

  /// First of (checker answer, deadline) wins; the loser is cancelled and never
  /// awaited, so the caller resumes at the deadline whatever the checker does.
  static func decide(
    _ checker: any LearnedWordChecking, _ questions: [LearnedWordCheckQuestion],
    within deadline: Duration, timer: @escaping Timer = realTime
  ) async -> Answer {
    await first(within: deadline, orLate: .late, timer: timer) {
      do {
        return .decided(try await checker.decide(questions))
      } catch is CancellationError {
        return .cancelled
      } catch {
        return .failed
      }
    }
  }

  /// The answer of `work`, or `late` once `deadline` passes. The late work is cancelled and never
  /// awaited.
  static func first<T: Sendable>(
    within deadline: Duration, orLate late: T, timer: @escaping Timer = realTime,
    _ work: @escaping @Sendable () async -> T
  ) async -> T {
    let once = ResumeOnce()
    return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
      let work = Task {
        let answer = await work()
        if once.claim() { continuation.resume(returning: answer) }
      }
      Task {
        await timer(deadline)
        if once.claim() {
          work.cancel()
          continuation.resume(returning: late)
        }
      }
    }
  }
}

/// Lets exactly one of two racing tasks resume a continuation.
private final class ResumeOnce: @unchecked Sendable {
  private let lock = NSLock()
  private var claimed = false

  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if claimed { return false }
    claimed = true
    return true
  }
}
