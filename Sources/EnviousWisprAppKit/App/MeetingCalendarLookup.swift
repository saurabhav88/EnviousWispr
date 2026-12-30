import EnviousWisprCore
import EnviousWisprServices
import Foundation
import os

/// The calendar lookup a meeting Start waits for, bounded (#4017 R11): the matched event's
/// title and invited people as one snapshot (#4286), plus a privacy-safe outcome (#5742).
///
/// EventKit's read is synchronous and can be slow, so it runs on its own serial queue (never
/// the shared Swift worker pool), and the Start waits at most `bound`: whichever finishes first
/// resumes the Start exactly once. A lookup still running when the bound passes is abandoned;
/// its late answer is dropped, so it can never name a meeting or add its facts after the Start
/// moved on. Only
/// one read runs at a time: while an abandoned read is still stuck, later Starts skip the
/// lookup at once instead of queueing behind it.
enum MeetingCalendarLookup {
  /// Where reads run, and whether one is still running. The app shares one; a test makes its own.
  final class Lane: Sendable {
    let queue = DispatchQueue(label: "com.enviouswispr.meeting-calendar-title", qos: .userInitiated)
    let reading = OSAllocatedUnfairLock(initialState: false)
    static let shared = Lane()
  }

  /// Outcome and timing returned by one bounded lookup. Contains no event content.
  struct Report: Sendable, Equatable {
    let result: CalendarAccess.LookupResult
    let elapsedMs: Int

    var diagnosticLine: String {
      Self.format(result: result, elapsedMs: elapsedMs)
    }

    static func format(result: CalendarAccess.LookupResult, elapsedMs: Int) -> String {
      var line =
        "MEETING_CALENDAR_LOOKUP outcome=\(result.outcome.rawValue) candidates=\(max(0, result.candidateCount)) elapsed_ms=\(max(0, elapsedMs))"
      if let authStatus = result.authStatus {
        line += " auth=\(authStatus.rawValue)"
      }
      return line
    }
  }

  static func lookup(
    at date: Date, bound: Duration, lane: Lane = .shared,
    read: @escaping @Sendable (Date) -> CalendarAccess.LookupResult = {
      CalendarAccess.eventSnapshotResult(at: $0)
    }
  ) async -> Report {
    let started = ContinuousClock.now
    let reading = lane.reading
    let claimed = reading.withLock { busy -> Bool in
      if busy { return false }
      busy = true
      return true
    }
    guard claimed else {
      return Report(
        result: CalendarAccess.LookupResult(snapshot: nil, outcome: .busy, candidateCount: 0),
        elapsedMs: elapsedMilliseconds(since: started))
    }
    let result = await withCheckedContinuation {
      (continuation: CheckedContinuation<CalendarAccess.LookupResult, Never>) in
      let resumed = OSAllocatedUnfairLock(initialState: false)
      let finish: @Sendable (CalendarAccess.LookupResult) -> Void = { result in
        let first = resumed.withLock { done -> Bool in
          if done { return false }
          done = true
          return true
        }
        if first { continuation.resume(returning: result) }
      }
      lane.queue.async {
        let result = read(date)
        reading.withLock { $0 = false }
        finish(result)
      }
      // A timer, not a task: it fires even when every worker thread is busy.
      let seconds = Double(bound.components.seconds) + Double(bound.components.attoseconds) / 1e18
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
        finish(CalendarAccess.LookupResult(snapshot: nil, outcome: .timeout, candidateCount: 0))
      }
    }
    return Report(result: result, elapsedMs: elapsedMilliseconds(since: started))
  }

  static func disabledReport() -> Report {
    Report(
      result: CalendarAccess.LookupResult(snapshot: nil, outcome: .disabled, candidateCount: 0),
      elapsedMs: 0)
  }

  private static func elapsedMilliseconds(since started: ContinuousClock.Instant) -> Int {
    let elapsed = ContinuousClock.now - started
    let ms =
      Double(elapsed.components.seconds) * 1_000
      + Double(elapsed.components.attoseconds) / 1e15
    return max(0, Int(ms.rounded()))
  }
}
