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
}

public struct PasteCompletionEvent: Sendable {
  public let pastedText: String
  public let destinationBundleID: String?
  public let timestamp: Date
  /// #996: the resolver-owned base language the learn-from-edits gate may use
  /// for THIS take (`KernelFinalizationOutcome.learnLanguage`): the user's
  /// lock, a detecting engine's answer, or the dictation text's top hypothesis
  /// when the non-English veto permits it. Separate from the confidence-gated
  /// cleanup language. Nil when the take never reached resolution or the veto
  /// refused it. Evidence for the judge request and the eval record, never a
  /// gate (every language is eligible, founder decision 2026-09-21); consumers
  /// never re-derive or guess it.
  public let language: String?
  /// #3106 PR A: the arrival session of THIS delivered paste (a key tier's committed session, or
  /// Tier 1's edit-only one). Nil only for an event built without one (tests); a delivered
  /// dictation always carries it.
  package let editCapture: (any PasteEditCapturing)?
  /// #3105: the take this paste delivered (`dictation.*` `take_id`), so the
  /// learn-from-edits events can be joined to the take's own rows (its
  /// `dictation.completed` names the destination app). Nil for a paste built without
  /// a take (tests, and any delivery the kernel did not number).
  public let takeID: String?
  /// #5556: the text holds a name as a window spelled it. Nothing is learned from such a paste.
  package let screenNamesApplied: Bool

  public init(
    pastedText: String, destinationBundleID: String?, timestamp: Date = Date(),
    language: String? = nil, takeID: String? = nil
  ) {
    self.init(
      pastedText: pastedText, destinationBundleID: destinationBundleID, timestamp: timestamp,
      language: language, editCapture: nil, takeID: takeID)
  }

  package init(
    pastedText: String, destinationBundleID: String?, timestamp: Date = Date(),
    language: String? = nil, editCapture: (any PasteEditCapturing)?, takeID: String? = nil,
    screenNamesApplied: Bool = false
  ) {
    self.pastedText = pastedText
    self.destinationBundleID = destinationBundleID
    self.timestamp = timestamp
    self.language = language
    self.editCapture = editCapture
    self.takeID = takeID
    self.screenNamesApplied = screenNamesApplied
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
