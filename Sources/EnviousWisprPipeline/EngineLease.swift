import Foundation

/// #2648 — the single arbiter of workload overlap on the shared ASR-and-polish
/// resource.
///
/// EG-1's helper serves one inference request at a time. S1-mini's llama-server is
/// launched with no `-np`, so it has the server's own default, four slots, but all
/// of them share one GPU. A file import sends a 500-word part that keeps the engine
/// busy for roughly twelve seconds; live dictation's polish budget is fifteen. A
/// dictation arriving mid-part would queue behind it, or share the GPU with it,
/// and could silently lose its polish. The founder's call (2026-09-04) is to LOCK
/// dictation for the duration of an import rather than hand the engine back and
/// forth mid-flight.
///
/// **This is not `EngineRecoveryGate`, and the deciding property is that gate's
/// `mutationCount`** (`EngineRecoveryGate.swift:56-59`): it deliberately admits
/// several non-recovery mutations at once, because its job is to keep recovery
/// away from engine MUTATION, not to admit one workload. This type admits
/// exactly one holder. The two answer different questions and both stay.
///
/// **`@MainActor` rather than an actor, matching `EngineRecoveryGate`.** Every
/// real participant — the record-start paths, the dictation lifecycle, crash
/// recovery, the file import coordinator — is already `@MainActor`, so a claim
/// is a synchronous, non-suspending turn on an isolation they are all on
/// already. MainActor permits synchronous admission and release for current
/// callers. **Atomicity comes from having no suspension between checking and
/// storing ownership; a non-suspending actor method would also be atomic**
/// (`swift-concurrency-patterns.md`
/// an-actor-is-not-a-mutex-for-a-multi-step-transaction). So the thing to
/// preserve is not the isolation but the absence of the `await`: **do not add
/// one to `admit`.**
///
/// The one participant that is NOT on the main actor is EG-1's health probe,
/// which lives a module below and must not import upward. **Health-probe
/// integration is deferred and must land before file import is enabled**: it
/// will read this through an injected `@Sendable () async -> Bool` closure that
/// hops here, and it will never take a token.
///
/// **This is a refusal lock, not a queue.** There is no waiter list: a caller
/// that cannot have the resource is told so immediately and shows the user why.
/// Queueing would make a record press appear to do nothing for minutes.
///
/// **One exception, dictation's turn after a meeting operation (#3973 C1).** Dictation has
/// priority over EnviousMeet's after-meeting transcript (decision 11), and the meeting gives
/// the engine back after each engine operation. So a dictation that finds the meeting holding
/// the engine reserves the NEXT turn (`waitForReservedTurn`) instead of being refused: while
/// the reservation stands every other claim is refused naming `.dictation`, and the meeting's
/// release hands ownership straight to the waiting dictation in the same synchronous step, so
/// nothing can take the turn in between. One reservation at a time; cancelling it (the press
/// ended, was superseded, or the app is quitting) withdraws it without a grant.
///
/// **Only the matching token releases.** A stale holder handing back a token
/// from a run that already ended cannot evict the current one.
@MainActor
package final class EngineLease {
  /// The workloads that can occupy the shared resource. Defined once as
  /// `SharedEngineHolder` in `PipelineVocabulary.swift`, because a refusal
  /// names the holder to the user and `RecordingWarningReason` carries it.
  package typealias Holder = SharedEngineHolder

  /// Opaque proof of the claim. The identity is private so a caller cannot
  /// forge one, and equality is by identity so two claims by the same holder
  /// are still two different claims.
  package struct Token: Sendable, Equatable {
    fileprivate let id: UUID
    package let holder: Holder

    fileprivate init(holder: Holder) {
      self.id = UUID()
      self.holder = holder
    }
  }

  /// The answer to one claim: the proof, or WHO refused it.
  ///
  /// One value rather than a claim followed by a second "who has it" read,
  /// because a refusal that has to ask a second question needs a fallback for
  /// the answer coming back empty, and a plausible fallback is indistinguishable
  /// from a real answer downstream — here it would name a job to wait for that
  /// nobody is running.
  package enum Admission: Sendable {
    case granted(Token)
    case refused(by: Holder)
  }

  /// A pending dictation's claim on the next turn (#3973 C1). Opaque, compared by identity.
  package struct Reservation: Sendable, Equatable {
    fileprivate let id = UUID()
  }

  private var held: Token?
  private var reservation: Reservation?
  /// The reserved dictation's wait, resumed with its token at the hand-off or nil when the
  /// reservation is withdrawn. Present exactly while `reservation` is.
  private var reservationWaiter: CheckedContinuation<Token?, Never>?

  /// #3973 C1: called when a dictation's reservation is withdrawn without a grant, so a meeting
  /// that waited behind it looks again. Not `onReleased`: nothing was released.
  package var onReservationWithdrawn: (@MainActor () -> Void)?

  /// #3546 A3: called after every effective release, so work deferred because the engine
  /// was held (the in-session Parakeet Ultra activation) is offered again whoever held it,
  /// without each holder remembering to say so. Synchronous; it must not re-enter `admit`.
  package var onReleased: (@MainActor () -> Void)?

  /// #4845: called after every grant (a press, a reserved hand-off, any other holder), so work
  /// that must never make a holder wait (a polish readiness check on the shared server) stands
  /// down the moment the engine is claimed. Synchronous; it must not re-enter `admit`.
  package var onGranted: (@MainActor () -> Void)?

  package init() {}

  /// Claims the resource, or refuses and names the holder.
  ///
  /// No suspension point: see the type's note on atomicity.
  package func admit(_ holder: Holder) -> Admission {
    if let held { return .refused(by: held.holder) }
    // #3973 C1: a reserved turn belongs to the waiting dictation; it is handed over by the
    // release that frees the engine, so a free engine with a reservation is only the instant
    // before that hand-off resumes the waiter. Refuse as the holder that is about to own it.
    if reservation != nil { return .refused(by: .dictation) }
    return .granted(grant(holder))
  }

  private func grant(_ holder: Holder) -> Token {
    let token = Token(holder: holder)
    held = token
    admissionEpoch += 1
    onGranted?()
    return token
  }

  /// #3973 C1: waits for the engine on dictation's behalf when it is held. Reserves the next
  /// turn synchronously (handing the reservation to `onReserved` before any suspension, so a
  /// canceller can name it), then returns the granted token when the holder releases, or nil
  /// when the reservation is withdrawn (`cancelReservation`, or the calling task cancelled).
  /// A free engine grants at once. Returns nil without reserving when another reservation
  /// already stands: one waiting dictation at a time.
  package func waitForReservedTurn(onReserved: (Reservation) -> Void) async -> Token? {
    guard reservation == nil else { return nil }
    guard held != nil else { return grant(.dictation) }
    let reserved = Reservation()
    reservation = reserved
    onReserved(reserved)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // Same main-actor step as the reservation above: a release cannot run in between.
        if reservation == reserved {
          reservationWaiter = continuation
        } else {
          continuation.resume(returning: nil)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancelReservation(reserved) }
    }
  }

  /// Withdraws `reservation` if it is the live one, resuming its wait with nil. Returns
  /// whether it was. A reservation already handed its token is no longer live: the caller then
  /// owns that token and releases it.
  @discardableResult
  package func cancelReservation(_ reservation: Reservation) -> Bool {
    guard self.reservation == reservation else { return false }
    self.reservation = nil
    let waiter = reservationWaiter
    reservationWaiter = nil
    waiter?.resume(returning: nil)
    onReservationWithdrawn?()
    return true
  }

  /// A dictation is waiting for the next turn (#3973 C1). New meeting engine work does not
  /// start while this is true.
  package var hasPendingReservation: Bool { reservation != nil }

  /// Releases the claim if `token` is the live one. Returns whether it was.
  ///
  /// Safe to call more than once, and safe to call with a token from a run that
  /// has already ended — both are no-ops.
  @discardableResult
  package func release(_ token: Token) -> Bool {
    guard held == token else { return false }
    held = nil
    // #3973 C1: the waiting dictation takes the turn in this same step.
    if reservation != nil, let waiter = reservationWaiter {
      reservation = nil
      reservationWaiter = nil
      waiter.resume(returning: grant(.dictation))
    }
    onReleased?()
    return true
  }

  /// Who holds the resource right now, so a refusal can name it.
  package var currentHolder: Holder? { held?.holder }

  /// What EG-1's health probe reads before it builds a connector. A health
  /// check that reports failure because something else is legitimately using
  /// the engine is worse than no health check.
  package var isBusy: Bool { held != nil }

  /// How many claims this lease has GRANTED, ever.
  ///
  /// **An interval question needs an interval instrument.** "Is the engine busy"
  /// answers about an instant, and the health probe needs to know whether
  /// anything used the engine WHILE its request was in flight — a workload that
  /// claims and releases inside that window leaves both a before and an after
  /// sample reading false, while the probe queued behind it the whole time and
  /// came back slow. Two rounds of review each moved a sample; the third
  /// replaced the instrument.
  ///
  /// Monotonic, so a reader compares two readings and never interprets the
  /// value. Wrapping is not a concern at one increment per workload.
  package private(set) var admissionEpoch = 0
}
