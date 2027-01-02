import EnviousWisprCore
import Foundation

/// Phase 0 (#640) — broadcasts paste-completion events from the dictation
/// pipeline. Bible §6.5.
///
/// Emitted by `KernelFinalizationWiring` after a successful auto-paste. Phase 7
/// (#629) auto-learn is the first planned subscriber: it watches for edits to
/// the just-pasted text and surfaces them as custom-word suggestions.
///
/// **Scope of emission** (intentional, see plan §3.5):
/// - YES: dictation auto-paste via the wiring's `deliver` closure when
///   the cascade outcome is `.delivered`: a route reported success or dispatched
///   its paste. That is NOT verified landing (#3106 measured dispatched pastes
///   that went nowhere); the arrival session observes landing separately.
/// - NO: dictation auto-paste that fell back to clipboard-only (e.g. AX
///   denied, CGEvent failed) — observers would falsely learn from a paste
///   that did not happen.
/// - NO: dictation copy-only branch (no paste attempted).
/// - NO: saved-transcript Copy/Paste buttons (manual UI gesture, not dictation).
/// #3106 PR A: the one owner of the post-write read for a delivered paste, as #996 sees it. The
/// watcher asks it once, after its own gates, for the region to watch; the owner does the fresh read
/// and its retries. Main-actor isolated (so the conforming session is `Sendable` without an escape):
/// its answer holds Accessibility handles and never leaves the main actor.
@MainActor
package protocol PasteEditCapturing: AnyObject, Sendable {
  func editWatchCapture(pastedAtMs: Int) async -> PastedRegionCaptureOutcome
  /// The watch that asked is gone: end a pending request now (its waiters get
  /// `captureUnsupported`) and read nothing more for it. Touches nothing else the owner does
  /// (a key paste's landing decision, shadow and report go on). Idempotent.
  func cancelEditWatchCapture()
  /// #5556: true only when this paste is proven to be in the field. Waits for the landing verdict.
  func arrivalProven() async -> Bool
}

public struct PasteCompletionEvent: Sendable {
  public let pastedText: String
  public let destinationBundleID: String?
  public let timestamp: Date
  /// #3106 PR A: the arrival session of THIS delivered paste (a key tier's committed session, or
  /// Tier 1's edit-only one). Nil only for an event built without one (tests); a delivered
  /// dictation always carries it.
  package let editCapture: (any PasteEditCapturing)?
  /// #3105: the take this paste delivered (`dictation.*` `take_id`), so the
  /// learn-from-edits events can be joined to the take's own rows (its
  /// `dictation.completed` names the destination app). Nil for a paste built without
  /// a take (tests, and any delivery the kernel did not number).
  public let takeID: String?
  /// #5791: replacements the window applied in the delivered paste (files, code names, and people),
  /// used to suppress revert learning while keeping post-paste edit watching active.
  package let screenEdits: [ScreenAppliedEdit]
  /// #5556: whether any window spelling was applied to this paste.
  package var screenNamesApplied: Bool { !screenEdits.isEmpty }
  /// #5556: person-name changes among `screenEdits` eligible for learning, from left to right.
  package var screenPairs: [ScreenPair] { screenEdits.compactMap(\.learnablePair) }
  /// #5716: the delivered text is English, so a fix of it may take the accent rule.
  package let isEnglish: Bool

  public init(
    pastedText: String, destinationBundleID: String?, timestamp: Date = Date(),
    takeID: String? = nil
  ) {
    self.init(
      pastedText: pastedText, destinationBundleID: destinationBundleID, timestamp: timestamp,
      editCapture: nil, takeID: takeID)
  }

  package init(
    pastedText: String, destinationBundleID: String?, timestamp: Date = Date(),
    editCapture: (any PasteEditCapturing)?, takeID: String? = nil,
    screenEdits: [ScreenAppliedEdit] = [], isEnglish: Bool = false
  ) {
    self.pastedText = pastedText
    self.destinationBundleID = destinationBundleID
    self.timestamp = timestamp
    self.editCapture = editCapture
    self.takeID = takeID
    self.screenEdits = screenEdits
    self.isEnglish = isEnglish
  }
}

/// Subscribers conform to receive `PasteCompletionEvent` notifications.
/// Stored weakly by `PasteCompletionRegistry`. Calls to `pasteCompleted` run
/// on `@MainActor` because the registry itself is `@MainActor`-isolated.
@MainActor
public protocol PasteCompletionObserver: AnyObject {
  func pasteCompleted(_ event: PasteCompletionEvent)
}

/// Single shared registry per app instance. Constructed once at the composition
/// root (`WisprBootstrapper`) and passed to `KernelFinalizationWiring`, the sole
/// production finalization path. Phase 7 subscribers register here. (#1106 moved
/// construction here from the deleted re-polish service.)
///
/// All operations execute on `@MainActor` because the only emitter
/// (the wiring's `deliver` closure) and the only foreseeable subscribers
/// (AX observation in Phase 7) live on the main actor. Keeping the actor
/// constraint tight avoids paying for unnecessary cross-actor hops on the
/// dictation hot path.
@MainActor
public final class PasteCompletionRegistry {
  private final class WeakBox {
    weak var value: (any PasteCompletionObserver)?
    init(_ value: any PasteCompletionObserver) { self.value = value }
  }

  private var observers: [WeakBox] = []

  public init() {}

  /// Register `observer` for future events. Idempotent on object identity.
  /// Stored weakly — observers must outlive their registration via their own
  /// strong reference.
  public func subscribe(_ observer: any PasteCompletionObserver) {
    let alreadyRegistered = observers.contains { box in
      guard let existing = box.value else { return false }
      return ObjectIdentifier(existing) == ObjectIdentifier(observer)
    }
    guard !alreadyRegistered else { return }
    observers.append(WeakBox(observer))
  }

  /// Broadcast `event` to all live observers. Dead weak references are
  /// pruned during this call.
  public func emit(_ event: PasteCompletionEvent) {
    observers.removeAll { $0.value == nil }
    for box in observers {
      box.value?.pasteCompleted(event)
    }
  }

  /// Test-only — current observer count (after pruning dead weak refs).
  // periphery:ignore - test seam
  public var observerCount: Int {
    observers.removeAll { $0.value == nil }
    return observers.count
  }
}
