import AppKit
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

#if DEBUG
  import CryptoKit
#endif

/// #3437: who asked for a delivery. Observation only: it never changes a route. The raw value is
/// what logs and telemetry carry; dictation is the default and is omitted from both.
internal enum PasteDeliveryOrigin: String, Sendable {
  case dictation
  /// The Escape Recovery pill's Undo, delivering text held from an earlier take.
  case escapeRecoveryUndo = "escape_recovery_undo"

  /// The value logs and telemetry carry, or nil for an ordinary dictation.
  var reportedValue: String? { self == .dictation ? nil : rawValue }
}

/// Input for a paste delivery operation. Captures session-scoped target info.
@MainActor
internal struct PasteDeliveryRequest {
  /// Today's payload, including its trailing space. ALWAYS present, and until
  /// Chunk 7 the only payload any route submits.
  let legacyText: String
  /// The contextual candidate, or nil when no safe one exists — unreadable caret
  /// context, the setting off, or a deliberate mid-word refusal. Transported
  /// only; plan §6 owns which route may commit it.
  let repairedText: String?
  /// The exact caret context the candidate was computed from, so a later route
  /// can revalidate against the same evidence rather than re-reading.
  let caretContext: PasteService.CaretContext?
  /// Whether the candidate REMOVES words the user dictated.
  ///
  /// This is the only difference from the legacy payload that a stale caret can
  /// turn into a real loss. Every other repair rule changes a letter's case or a
  /// space, and if the caret moved, committing such a candidate costs exactly
  /// what refusing it costs — one wrong capital. Paying for a second caret read
  /// to choose between those two buys nothing, and measured on the founder's
  /// machine on 2026-08-04 it discarded CORRECT fixes on most terminal
  /// dictations, because the re-read fails far more often than the caret
  /// actually moves.
  ///
  /// The duplicate-seam rule is the exception: it drops a word from what the
  /// user said, so committing it against a stale caret loses dictated content.
  /// That case, and only that case, still earns the re-read.
  let candidateDeletesDictatedText: Bool
  let targetApp: NSRunningApplication?
  let targetElement: AXUIElement?
  /// True when the delivery-time retry was attempted. If it recovered
  /// `targetElement`, that element proves same-APP only, never same-window/tab,
  /// so every commit boundary must re-verify the field before submitting a
  /// repaired candidate.
  let targetElementIsRetried: Bool
  let restoreClipboardAfterPaste: Bool
  /// Frozen with `restoreClipboardAfterPaste` (#3672). Marks the temporary paste write and the
  /// restore as transient; only meaningful while the restore is on.
  let keepDictationsOutOfClipboardHistory: Bool
  /// How this delivery's clipboard write is marked: transient only when the restore will undo it AND
  /// the user asked to keep dictations out of clipboard-history apps.
  var pasteWriteKind: PasteService.WriteKind {
    restoreClipboardAfterPaste && keepDictationsOutOfClipboardHistory ? .temporary : .kept
  }
  /// The clipboard policy of a Tier 2 / 2b key paste for this focus: whether the user's clipboard
  /// is restored after it, and how the paste write is marked.
  ///
  /// #1070: a remote session's landing cannot be observed (the arrival reader cannot see inside the
  /// session), and the session may read the clipboard late or not at all, so the dictation stays on
  /// the clipboard as a kept write and nothing is restored. Today's clipboard-only fallback for these
  /// windows already leaves it there. Decided by oversight for the founder, 2026-11-21.
  func keyPasteClipboardPolicy(
    for focus: PasteFocusClassification
  ) -> (restore: Bool, kind: PasteService.WriteKind) {
    if focus == .remoteSession { return (false, .kept) }
    return (restoreClipboardAfterPaste, pasteWriteKind)
  }
  /// The SAME cumulative terminal-resolution budget the caret read used.
  ///
  /// One per delivery, shared by the initial resolution and every commit
  /// revalidation. A fresh budget per route would let the total wait grow with
  /// the number of routes tried, which is the bound this exists to keep.
  let terminalBudget: TerminalResolutionBudget?
  /// #3106: THIS take's id, snapshotted by the caller BEFORE the delivery awaits, so a landing
  /// check resolving 1.5 s later still names its own take. Defaulted so existing constructions
  /// keep compiling; production always passes it.
  var takeID: String? = nil
  /// #3304: the target app's focused standard window, recorded at record start only when no field
  /// was captured. When set, the #3121 gate protects that window (`PasteTargetWindow.recordedWindow`),
  /// and the delivery is key-paste only with no landing retention (plan §3 step 9), so it can never
  /// both paste and show the Copied notice. Defaulted so existing constructions keep compiling.
  var recordedWindow: AXUIElement? = nil
  /// #3961: the captured field's OWN window, read at record start
  /// (`PasteService.captureFieldWindow`).
  /// Evidence for the #3121 gate only, used when the field no longer answers `AXWindow` at paste
  /// time (an app that rebuilt its text box). Unlike `recordedWindow` it never makes the delivery
  /// key-paste only and never turns off landing retention. Defaulted so existing constructions
  /// keep compiling.
  var capturedFieldWindow: AXUIElement? = nil
  /// #3437: who asked for this delivery. Defaulted so dictation constructions are unchanged.
  var origin: PasteDeliveryOrigin = .dictation
  /// #1070: opt-in shortcut for third-party remote desktop / VM clients. Defaults to `.off`.
  var remoteDesktopPasteMode: RemoteDesktopPasteMode = .off
  /// #5331: the record-chord press whose stop this take accepted; the cascade joins that press's
  /// modifier clear at entry. Nil for every other delivery (Undo, History, Paste Last).
  var stopToken: ModifierReleaseGate.StopToken? = nil
  /// #5331 Phase B: the key paste waits for held user modifier keys to come up (`HeldKeyPasteWait`)
  /// instead of ending Copied. Set only on the ordinary dictation route after this take's History
  /// save succeeded; false for every other delivery (Undo, History, Paste Last).
  var waitsForHeldKeys = false
  /// #5556: the payload that also puts back the full stop left off the previous dictation. Only the
  /// Tier 2 Cmd+V may use it, after `PasteService.selectForFullStopJoin` succeeds. Nil otherwise.
  var fullStopJoin: PasteService.FullStopJoin? = nil

  /// #5556: the same payloads with what the screen adds, or nil. Only the direct write and a local
  /// Cmd+V may use it; every other route and every copy that stays keeps the text above.
  var screenVersion: ScreenVersion? = nil

  /// Up to two texts per payload kind, so the seam rules pick the kind exactly as without them.
  struct ScreenVersion {
    /// With the names as the window spells them.
    var names: [PasteService.PastePayloadKind: String] = [:]
    /// Laid out as an email, with those names when there are any.
    var layouts: [PasteService.PastePayloadKind: EmailEnvelope.Layout] = [:]
    /// Whether the user still allows it. Asked at every write, because the switch or the list of
    /// skipped apps can change while a paste waits.
    let isAllowed: @MainActor () -> Bool
    /// Whether the cursor is still where the layout expects it. Asked at every write too.
    var isLayoutAllowed: @MainActor () -> Bool = { false }

    @MainActor fileprivate var layoutsNow: [PasteService.PastePayloadKind: EmailEnvelope.Layout] {
      !layouts.isEmpty && isLayoutAllowed() ? layouts : [:]
    }
  }

  /// What a submitted text took from the screen.
  enum ScreenVariant: Equatable {
    case names, layout, namesAndLayout

    var hasNames: Bool { self != .layout }
    var hasLayout: Bool { self != .names }
  }

  @MainActor var allowedLayouts: [PasteService.PastePayloadKind: EmailEnvelope.Layout]? {
    guard let screenVersion, screenVersion.isAllowed() else { return nil }
    let layouts = screenVersion.layoutsNow
    return layouts.isEmpty ? nil : layouts
  }

  /// The best text for each payload kind that may be written now: the layout, else the names.
  @MainActor var allowedScreenTexts: [PasteService.PastePayloadKind: String] {
    guard let screenVersion, screenVersion.isAllowed() else { return [:] }
    return screenVersion.names.merging(screenVersion.layoutsNow.mapValues(\.text)) { $1 }
  }

  func screenVariant(
    of payload: (text: String, kind: PasteService.PastePayloadKind)
  ) -> ScreenVariant? {
    let names = screenVersion?.names[payload.kind]
    if screenVersion?.layouts[payload.kind]?.text == payload.text {
      return names == nil ? .layout : .namesAndLayout
    }
    return names == payload.text ? .names : nil
  }

  func plainPayload(
    _ kind: PasteService.PastePayloadKind
  ) -> (text: String, kind: PasteService.PastePayloadKind) {
    switch kind {
    case .fullStopJoin: if let fullStopJoin { return (fullStopJoin.text, kind) }
    case .repaired: if let repairedText { return (repairedText, kind) }
    case .legacy: break
    }
    return (legacyText, .legacy)
  }

  /// Copy with clipboard restore disabled for fallback to `.kept` when snapshot capture fails (#4899).
  func withoutClipboardRestore() -> PasteDeliveryRequest {
    PasteDeliveryRequest(
      legacyText: legacyText,
      repairedText: repairedText,
      caretContext: caretContext,
      candidateDeletesDictatedText: candidateDeletesDictatedText,
      targetApp: targetApp,
      targetElement: targetElement,
      targetElementIsRetried: targetElementIsRetried,
      restoreClipboardAfterPaste: false,
      keepDictationsOutOfClipboardHistory: keepDictationsOutOfClipboardHistory,
      terminalBudget: terminalBudget,
      takeID: takeID,
      recordedWindow: recordedWindow,
      capturedFieldWindow: capturedFieldWindow,
      origin: origin,
      remoteDesktopPasteMode: remoteDesktopPasteMode,
      stopToken: stopToken,
      waitsForHeldKeys: waitsForHeldKeys,
      fullStopJoin: fullStopJoin,
      screenVersion: screenVersion)
  }
}

/// Typed outcome of a paste delivery operation. Authoritative input for both
/// UI overlay decisions and Sentry telemetry — decouples the two from the
/// stringly-typed `pasteTier` metric (issue #285).
internal enum PasteDeliveryOutcome: Equatable, Sendable {
  case delivered(tier: PasteTier, durationMs: Int)
  case clipboardOnly(
    tiersAttempted: [PasteTier],
    focus: PasteFocusClassification,
    targetBundleID: String?,
    accessibilityTrusted: Bool,
    targetDiagnostics: PasteElementDiagnostics,
    fallbackReason: ClipboardFallbackReason = .standard,
    expectedPrePostAbort: Bool = false
  )
  case clipboardOnlyAccessibilityDenied(targetBundleID: String?)
  case cgEventCreationFailed(accessibilityTrusted: Bool)
  /// A Tier 1 Accessibility write reported success but could not be verified,
  /// so the cascade stopped rather than risk pasting twice. Distinct from
  /// `clipboardOnly` because the destination state is genuinely UNKNOWN: the
  /// text may already be in the document. The user-facing presentation is the
  /// same clipboard notice; only the typed result differs.
  case axWriteUnverifiable(
    targetBundleID: String?,
    targetDiagnostics: PasteElementDiagnostics
  )
  /// #5331 Phase B: a held-key wait ended for a reason the user or the system gave (Escape, a new
  /// press, a newer copy, a changed field, lock, quit), so nothing was written anywhere on
  /// purpose. The take is in History. No Copied notice and no paste-failure report.
  case notDelivered(heldKeyWait: HeldKeyPasteWait.EndReason)
}

/// Everything the copies observation needs, and nothing it could write with (#2652).
///
/// `@unchecked Sendable` for the `AXUIElement`, matching the house precedent at
/// `PasteService.logElementDiagnostics`, which captures one with `nonisolated(unsafe)` to run its
/// reads off the caller's thread.
///
/// `submittedLengths` holds EVERY attempt's UTF-16 length, never the winner's alone. Routes choose
/// their payload separately, so when the attempts disagree there is no single length the
/// arithmetic can be about and the observation must decline rather than pick one.
package struct PasteCopiesEvidence: @unchecked Sendable {
  package let element: AXUIElement
  package let before: PasteService.CopiesBeforeImage
  package let submittedLengths: [Int]
  /// Whether any route AFTER Tier 1 ran. Every one of them ACTIVATES the destination first,
  /// and activation is what can clear a selection — so this, not "did the setter run", is what
  /// decides whether the before-image's SELECTION LENGTH still describes the field that was
  /// written into. See `PasteCopiesObserver.selectionStillDescribesTheField`.
  package let fallbackRan: Bool

  package init(
    element: AXUIElement, before: PasteService.CopiesBeforeImage, submittedLengths: [Int],
    fallbackRan: Bool
  ) {
    self.element = element
    self.before = before
    self.submittedLengths = submittedLengths
    self.fallbackRan = fallbackRan
  }

  /// The one length the observation may use, or nil when the attempts disagree.
  package var unambiguousSubmittedLength: Int? {
    let distinct = Set(submittedLengths)
    return distinct.count == 1 ? distinct.first : nil
  }
}

/// Result of a paste delivery operation.
internal struct PasteDeliveryResult {
  let tier: PasteTier
  let durationMs: Int
  let outcome: PasteDeliveryOutcome
  /// Which payload the route that last attempted a write submitted, or nil when
  /// no route reached its write (#1785). Records what was SUBMITTED, never
  /// proof of what landed — Tier 2 only proves Cmd+V was posted.
  var submittedPayload: PasteService.PastePayloadKind?
  /// #5556: what that payload took from the screen (`PasteDeliveryRequest.screenVersion`), or nil.
  var submittedScreenVersion: PasteDeliveryRequest.ScreenVariant?
  /// #1332. Why the Tier 1 fast route did not deliver, and both settability
  /// answers as one token. Nil when Tier 1 delivered.
  var axDeclineReason: String?
  var axSettability: String?
  /// #2652. Non-nil only where Tier 1 reached its setter, so the before-image exists without any
  /// read having been added for it. Nil is reported as `no_before_image`, never as one copy.
  var copiesEvidence: PasteCopiesEvidence?
  /// #1070: specific reason a clipboard-only fallback occurred (Screen Sharing Shared Clipboard
  /// off/unreadable, or suppressed because a newer clipboard write took ownership).
  var clipboardFallbackReason: ClipboardFallbackReason = .standard
  /// #5073: non-nil when delivery copied only because a recognized third-party remote desktop
  /// target was dictated into while `remoteDesktopPasteMode == .off`. Empty string when the app
  /// name was unavailable, so the discovery card uses its generic title fallback.
  var remoteDesktopDiscoveryAppName: String? = nil
  /// #2652. Whether the Tier 1 accessibility SETTER ran. Narrower than "evidence exists".
  var copiesSetterReached = false
  /// #3106. The arrival session of the paste that delivered: a key tier's committed session, or
  /// Tier 1's edit-only one (no landing); nil for Tier 3 or when nothing delivered. Observation only
  /// in PR A: nothing reads its landing to decide anything; the wiring keeps a key tier's session
  /// alive until its one report, and the delivery event hands it to #996.
  var arrivalCapture: PasteArrivalCapture? = nil
  /// #3437: the general board's change count returned by THIS delivery's Tier 3 write, the receipt
  /// a later notice compares against to know the board still holds this text. Nil when Tier 3 did
  /// not write. Never read from the board after the fact.
  var fallbackClipboardChangeCount: Int? = nil
  var verifiedPracticeEditor: String? = nil
  /// #5331: the receipt of the stop chord's modifier clear the cascade joined at entry; nil
  /// without a stop token or when no release came in time.
  var chordModifierClear: ModifierReleaseGate.Receipt? = nil
  /// #5331: why the key paste route did not post; nil when it posted or never ran.
  var cgEventFailure: PasteCGEventFailureReason? = nil
  /// #5331 Phase B: the held-key wait's outcome; nil when the delivery never asked to wait.
  var heldKeyWait: HeldKeyPasteWait.Outcome? = nil

  var pasteTierLabel: String {
    if case .clipboardOnlyAccessibilityDenied = outcome {
      return "clipboard_only_ax_denied"
    }
    return tier.rawValue
  }
}

/// Whether the clipboard is still holding a contextual payload that must be
/// replaced with today's payload before the cascade returns.
///
/// Plan §6: no route may carry a contextual payload into a MANUAL paste. The
/// repaired text is only correct at the exact caret it was computed for, and a
/// later Cmd+V happens somewhere we have no claim about — possibly another app,
/// possibly an hour later. Three of the four conditions are what make this rule
/// narrow rather than a blanket rewrite:
///
/// - `submitted` is contextual (`.repaired`, or #5556's `.fullStopJoin`, which also carries a word of
///   the previous dictation): nothing to undo when today's payload was used.
/// - `routeWroteClipboard`: the Tier 1 accessibility write never touches the
///   clipboard, so "restoring" after it would CLOBBER whatever the user had
///   copied with text they never asked for.
/// - `!willRestoreUserClipboard`: when the restore-clipboard setting is on, the
///   user's own snapshot goes back and takes our text with it.
/// - `!fellBackToClipboardOnly`: a failed cascade ends at Tier 3, which already
///   puts today's payload on the clipboard. A second write here would be a
///   second authority for the same rule.
internal func mustRewriteClipboardToLegacy(
  submitted: PasteService.PastePayloadKind?,
  routeWroteClipboard: Bool,
  willRestoreUserClipboard: Bool,
  fellBackToClipboardOnly: Bool,
  submittedScreenVersion: Bool = false
) -> Bool {
  (submitted == .repaired || submitted == .fullStopJoin || submittedScreenVersion)
    && routeWroteClipboard
    && !willRestoreUserClipboard && !fellBackToClipboardOnly
}

/// Whether the pasteboard still holds exactly what this route put there.
///
/// The rewrite above waits for the target app to consume the posted Cmd+V, and
/// during that wait the user — or their clipboard manager — can copy something
/// else. Writing anyway would destroy it. This is the same change-count guard
/// `restoreClipboard` has always applied, asked separately here because the
/// POLICY question ("should this be rewritten at all") is answered before the
/// wait and the FRESHNESS question can only be answered after it.
///
/// Fails closed on an unknown count: if we cannot prove what is on the board is
/// ours, we do not touch it.
internal func clipboardUntouchedSinceSubmit(submitted: Int?, current: Int) -> Bool {
  guard let submitted else { return false }
  return submitted == current
}

/// Classification of the focused AX element at paste time.
internal enum PasteFocusClassification: Equatable {
  /// Element present with a known text-input role. Full cascade applies.
  case textField
  /// No focused element reported (Chromium/Electron lazy-AX tree).
  /// Skip Tier 1 but still attempt Tier 2 Cmd+V.
  case missing
  /// Element present but role not in textRoles. Skip Tier 1 and Tier 2 —
  /// firing Cmd+V would go nowhere. Falls through to clipboard-only overlay.
  case nonText
  /// #1070: the captured focus is the standard window of a known remote-desktop or virtual-machine
  /// client (`SelectionAcquisition.isKeystrokeForwarding`). The session behind it is one opaque
  /// view, so Tier 1 has no field to write; a key paste is meant to reach the field inside the
  /// session, which was never verified in a real client. Its landing cannot be observed, so the
  /// dictation stays on the clipboard.
  /// HELD BACK (#4796, founder 2026-11-25): `classifyPasteFocus` never returns it today.
  case remoteSession
}

/// Pure classification helper. Extracted for unit testing — the live cascade
/// provides the inputs from `request.targetElement` and `PasteService.capturedTargetFacts`.
///
/// #729: when the focused element is non-text AND the target app is a known
/// web-wrapper packager (Pake / Tauri), classify as `.missing` instead of
/// `.nonText` so Tier 2 Cmd+V is still attempted.
///
/// #1070: known remote desktop / VM clients (`SelectionAcquisition.isKeystrokeForwarding`) are
/// checked BEFORE the generic `.missing` fallback so an unconfirmed focus fails closed to
/// `.nonText`:
/// - Confirmed native text fields inside a remote client (`elementPresent && roleIsTextField`)
///   still classify as `.textField`.
/// - Apple Screen Sharing (`com.apple.ScreenSharing`) classifies as `.remoteSession` only when
///   `focusRole == "AXSharedScreen"` AND `screenSharingSharedClipboard == .on`.
/// - UTM (`com.utmapp.UTM`, checked BEFORE generic `AXWindow`/`AXStandardWindow`) classifies as
///   `.remoteSession` only when `remoteDesktopPasteMode != .off`, `focusRole == "AXGroup"`,
///   `focusSubroleRead == .confirmedAbsent`, AND `capturedWindowIdentifier` is `.value(id)` with
///   `id != "home"`.
/// - Other third-party remote clients classify as `.remoteSession` only when
///   `remoteDesktopPasteMode != .off`, `focusRole == "AXWindow"`, AND
///   `focusSubrole == "AXStandardWindow"`.
///   Known accepted opt-in limit (#1070 Gate 2): those clients expose their remote desktop canvas
///   as `AXWindow`/`AXStandardWindow`, and native text fields (`roleIsTextField`), dialogs/sheets
///   (`subrole != "AXStandardWindow"`), and native controls are already excluded. An empty
///   standard connection-manager window with no focused control can still match while the user has
///   explicitly opted in; text remains kept on the clipboard either way. Tighten per-client (as
///   done for UTM above) as additional clients are measured live.
internal func classifyPasteFocus(
  elementPresent: Bool,
  roleIsTextField: Bool,
  targetBundleID: String? = nil,
  focusRole: String? = nil,
  focusSubrole: String? = nil,
  focusSubroleRead: PasteSubroleRead = .unreadable,
  remoteDesktopPasteMode: RemoteDesktopPasteMode = .off,
  screenSharingSharedClipboard: PasteService.ScreenSharingClipboardState = .unreadable,
  capturedWindowIdentifier: PasteFocusWindowIdentifier = .unreadable
) -> PasteFocusClassification {
  if SelectionAcquisition.isKeystrokeForwarding(targetBundleID) {
    guard elementPresent else { return .nonText }
    if roleIsTextField { return .textField }
    if SelectionAcquisition.isScreenSharing(targetBundleID) {
      if focusRole == "AXSharedScreen", screenSharingSharedClipboard == .on {
        return .remoteSession
      }
      return .nonText
    }
    guard remoteDesktopPasteMode != .off else { return .nonText }
    if targetBundleID == SelectionAcquisition.utmBundleIdentifier {
      if focusRole == "AXGroup",
        focusSubroleRead == .confirmedAbsent,
        case .value(let windowID) = capturedWindowIdentifier,
        windowID != "home"
      {
        return .remoteSession
      }
      return .nonText
    }
    if focusRole == "AXWindow", focusSubrole == "AXStandardWindow" {
      return .remoteSession
    }
    return .nonText
  }

  guard elementPresent else { return .missing }
  if roleIsTextField { return .textField }
  if isKnownWebWrapperBundle(targetBundleID) { return .missing }  // #729
  return .nonText
}

/// #729 — bundle-id prefixes for known web-wrapper packagers. Conservative
/// list: only prefixes that no native macOS app uses in practice. Each
/// addition needs a real signal (Sentry event or user report) — not
/// speculative widening, because a false positive fires Cmd+V into a void.
///
/// - `com.pake.*` — Pake (github.com/tw93/Pake). Production format is
///   `com.pake.<hash>` (e.g. `com.pake.c6796d` from #729's Sentry event).
/// - `com.tauri.*` — Tauri (tauri.app) default/dev builds. Production Tauri
///   apps usually rebrand to a custom bundle id, so this only catches the
///   un-rebranded subset.
internal func isKnownWebWrapperBundle(_ bundleID: String?) -> Bool {
  guard let bundleID else { return false }
  if bundleID.hasPrefix("com.pake.") { return true }
  if bundleID.hasPrefix("com.tauri.") { return true }
  return false
}

/// What the cascade does after a Tier 1 Accessibility attempt.
///
/// Extracted as a pure mapping for the same reason `classifyPasteFocus` is: the
/// AX round-trips themselves are live-only and covered by Live UAT, while the
/// decision they feed is the part that can be wrong in a way tests can catch.
internal enum AXDirectDisposition: Equatable {
  /// Verified. Stop the cascade and report Tier 1 delivery.
  case delivered
  /// Provably nothing landed. Continue to Tier 2 exactly as before.
  case continueCascade
  /// The write may have landed but cannot be proven. Suppress every automatic
  /// retry and let the clipboard fallback carry the text, so the user is never
  /// given the same sentence twice.
  case stopUnverified

  /// The `tierFailures` reason this disposition records, or nil on success.
  var tierFailureReason: String? {
    switch self {
    case .delivered: return nil
    case .continueCascade: return "refused"
    case .stopUnverified: return "unverifiable"
    }
  }

  /// Whether any automatic paste attempt may follow. Only a provable
  /// no-mutation may retry.
  var allowsAutomaticRetry: Bool {
    switch self {
    case .delivered, .stopUnverified: return false
    case .continueCascade: return true
    }
  }
}

internal func dispositionForAXDirect(
  _ outcome: PasteService.AXInsertOutcome
) -> AXDirectDisposition {
  switch outcome {
  case .verified: return .delivered
  case .noMutation: return .continueCascade
  case .unverifiable: return .stopUnverified
  }
}

/// Policy-aware disposition (#2652).
///
/// Under the shipped baseline this is the function above, unchanged. Under the V2 arm a
/// setter that RETURNED SUCCESS ends the cascade whatever verification concluded, which
/// is the arm's whole hypothesis: `.noMutation` after a successful write is exactly the
/// state the reporter's duplicate came from, and the reading may simply be stale.
///
/// The V2 branch keys on `writeCall`, never on `outcome`, because `.noMutation` is
/// returned both for "we declined before touching it" and for "the write ran and
/// provably did nothing" — and only the second may stop the cascade. Stopping on the
/// first would refuse the fallback for every Electron app that never accepts the write,
/// which is the coverage loss this bake-off exists to detect rather than to cause.
internal func dispositionForAXDirect(
  _ result: PasteService.AXInsertResult,
  writerPolicy: PasteDeliveryPolicy.WriterPolicy
) -> AXDirectDisposition {
  #if DEBUG
    if writerPolicy == .axOneWriter, case .succeeded = result.writeCall {
      return result.outcome == .verified ? .delivered : .stopUnverified
    }
  #endif
  return dispositionForAXDirect(result.outcome)
}

extension PasteFocusClassification {
  /// Whether a key-based paste (Tier 2 Cmd+V / Tier 2b AppleScript) should be
  /// attempted. True for `.textField`, `.missing` and `.remoteSession`; false for `.nonText`.
  var canAttemptKeyPaste: Bool {
    switch self {
    case .textField, .missing, .remoteSession: return true
    case .nonText: return false
    }
  }
}

/// Why Tier 1 (AX direct write) did not run, or `nil` when it should. Pulled
/// out of `deliver()`'s body so the ROUTING decision — as opposed to the live
/// AX read `isChromiumOmnibox` is computed from — is unit-testable without a
/// real focused element (#2297).
internal func tier1DeclineReason(
  axTrusted: Bool, classification: PasteFocusClassification, isChromiumOmnibox: Bool,
  directWriteSkip: PasteDeliveryPolicy.DirectWriteSkip?, recordedWindowSession: Bool = false,
  offersFullStopJoin: Bool = false
) -> PasteService.AXDeclineReason? {
  if !axTrusted { return .accessibilityDenied }
  switch classification {
  case .textField:
    // #3304: a session protected by its recorded window is key-paste only. Tier 1's unverifiable
    // write can already have inserted and still end in the Copied notice, which such a session
    // must never show after a paste.
    if recordedWindowSession { return .recordedWindowKeyPasteOnly }
    if isChromiumOmnibox { return .chromiumOmniboxNavigationSeam }
    switch directWriteSkip {
    // #2652: Gecko's read-back lags its write, so Tier 1 cannot confirm and Tier 2 doubles it.
    case .gecko: return .geckoDirectWriteUnconfirmable
    // #3863: the terminal's write lands but cannot be verified, which ends in the Copied notice.
    case .terminal: return .terminalDirectWriteUnconfirmable
    case nil: return offersFullStopJoin ? .fullStopJoinKeyPasteOnly : nil
    }
  case .missing: return .focusMissing
  case .nonText: return .focusNonText
  case .remoteSession: return .focusRemoteSession
  }
}

/// Executes the tiered paste cascade: AX direct -> CGEvent Cmd+V -> AppleScript -> clipboard.
///
/// #3121: the window the captured field lives in, resolved once per delivery.
///
/// A key paste goes to the target app's focused WINDOW. When the user moved to another window of
/// the same app before stopping (two Chrome profiles are one process), activating the app keeps
/// that other window front and the paste goes there or nowhere. Knowing the field's own window
/// lets the cascade raise it and refuse a key paste that would land elsewhere.
enum PasteTargetWindow {
  /// No field was captured and no window was recorded. Nothing to compare: every key tier behaves
  /// as before #3121.
  case none
  /// The captured field's `AXWindow`.
  case window(AXUIElement)
  /// A field was captured but its window could not be read (closed, stale, refused, or over
  /// budget). Only a fresh focused-element match may then let a key paste run.
  case unreadable
  /// #3304: no field was captured (a sleeping Chromium host hides it), so the app's focused standard
  /// window at record start stands in. Only a READ of a different focused window refuses: there is
  /// no field to fall back on, and an unreadable answer is not evidence the user moved.
  case recordedWindow(AXUIElement)
  /// #3961: a field was captured, its window cannot be read now (the app rebuilt its text box, or
  /// another unreadable cause), and its own window recorded at record start stands in. Fallback
  /// evidence only: it does not assert the field is dead. The captured field still passes when it
  /// is the focus; otherwise only a non-secure text box of the same process whose own window is
  /// this window may receive the paste (founder 2026-10-20: paste where the cursor is, in the same
  /// window; never another window).
  case startFieldWindow(AXUIElement)
}

/// #3121: whether a key paste would reach the captured field's window. Pure over the injected
/// Accessibility seam so every branch is testable with scripted answers.
@MainActor
enum PasteTargetWindowGate {
  /// Why the gate refused. The raw value is the reason string logged and sent as
  /// `paste.tier_failures` (`target_window_not_confirmed(<reason>)`).
  enum Refusal: String, Equatable, Sendable {
    /// The app's focused window was READ and is another window; the captured field is not the
    /// focus.
    case windowMismatch = "window_mismatch"
    /// The app's focused window could not be read (failed, absent, not an element) and the
    /// captured field is not the focus. Not proof another window is front, only no proof ours is.
    case focusedWindowUnreadable = "focused_window_unreadable"
    /// The captured field's window is unreadable and the field is not the focus.
    case windowUnreadableFocusMismatch = "window_unreadable_focus_mismatch"
    /// The budget refused a read, so the gate could not tell. Fails closed.
    case budget = "budget"
    /// #1070: a remote-session paste requires the captured window itself to be the app's keyboard
    /// focus; the focus was another element (a field in a local popup, for example) or unreadable.
    case capturedFocusMismatch = "captured_focus_mismatch"
  }

  /// Why the gate passed (#3304), logged so a support read or the Live UAT can tell a proven window
  /// match from a pass on no evidence. The raw value is the logged string.
  enum Pass: String, Equatable, Sendable {
    /// `.none`: nothing to compare.
    case noTarget = "no_target"
    /// The app's focused window was read and is the target window.
    case sameWindow = "same_window"
    /// The captured field itself is the app's focus (sheet, popup, or unreadable window).
    case fieldFocused = "field_focused"
    /// `.recordedWindow` only: the focused window could not be read. Not evidence of a move.
    case focusedWindowUnreadable = "focused_window_unreadable"
    /// `.recordedWindow` only: the budget refused the read. Not evidence of a move.
    case budget = "budget"
    /// `.startFieldWindow` only (#3961): the captured field is not the focus, and the focus is a
    /// non-secure text box of the same process in the window the field was in at record start.
    case replacementField = "replacement_field"
  }

  enum Decision: Equatable, Sendable {
    case pass(Pass)
    case refuse(Refusal)
  }

  /// Reads `element`'s window once, through `admit` (which installs the call's bound). With no
  /// captured field, the window recorded at record start (#3304) is the target; a captured field's
  /// own window always wins over it. When that window cannot be read now, the field's window
  /// recorded at record start (#3961) stands in; without one, `.unreadable` as before.
  static func resolve(
    element: AXUIElement?, recordedWindow: AXUIElement? = nil,
    startFieldWindow: AXUIElement?, ax: any PastedRegionAXOperations,
    admit: (AXUIElement) -> Bool
  ) -> PasteTargetWindow {
    guard let element else { return recordedWindow.map { .recordedWindow($0) } ?? .none }
    guard admit(element), case .window(let window) = ax.window(of: element) else {
      return startFieldWindow.map { .startFieldWindow($0) } ?? .unreadable
    }
    return .window(window)
  }

  /// Nil when the key paste would reach the captured field's window; the refusal otherwise.
  static func refusal(
    target: PasteTargetWindow, element: AXUIElement?, pid: pid_t,
    ax: any PastedRegionAXOperations, admit: (AXUIElement) -> Bool,
    requireCapturedFocus: Bool = false
  ) -> Refusal? {
    guard
      case .refuse(let refusal) = decide(
        target: target, element: element, pid: pid, ax: ax, admit: admit,
        requireCapturedFocus: requireCapturedFocus)
    else { return nil }
    return refusal
  }

  /// Whether a key paste would reach the target window, and why.
  ///
  /// `.window`: the app's focused window must be that window, OR the app's focused element must
  /// be the captured field itself (a sheet or popup can own window focus while the field keeps
  /// keyboard focus). `.unreadable`: only the focused-element match. `.none`: always passes.
  /// `.recordedWindow` (#3304): only a read of a different focused window refuses; an unreadable
  /// or over-budget read passes, because with no field there is no other proof to wait for and a
  /// refusal would turn a working paste into Copied-only.
  /// Comparison is `CFEqual`, the identity test `PasteArrivalCapture.targetWindow` uses.
  /// `requireCapturedFocus` (#1070, remote sessions only): the captured element itself must be the
  /// app's focused element, read once; the same focused window is not enough, and no replacement
  /// field is admitted. A budget spent by that read refuses, as the replacement-field read does.
  static func decide(
    target: PasteTargetWindow, element: AXUIElement?, pid: pid_t,
    ax: any PastedRegionAXOperations, admit: (AXUIElement) -> Bool,
    requireCapturedFocus: Bool = false
  ) -> Decision {
    if requireCapturedFocus {
      guard let element else { return .refuse(.capturedFocusMismatch) }
      let application = ax.applicationElement(pid: pid)
      guard admit(application) else { return .refuse(.budget) }
      let focused = ax.focusedElement(ofApplication: application)
      // The read may have spent the budget; an answer that arrived after it is not trusted.
      guard admit(application) else { return .refuse(.budget) }
      guard case .element(let current) = focused, CFEqual(current, element) else {
        return .refuse(.capturedFocusMismatch)
      }
      return .pass(.fieldFocused)
    }
    let mismatch: Refusal
    switch target {
    case .none:
      return .pass(.noTarget)
    case .recordedWindow(let window):
      let application = ax.applicationElement(pid: pid)
      guard admit(application) else { return .pass(.budget) }
      guard case .window(let focusedWindow) = ax.focusedWindow(of: application) else {
        return .pass(.focusedWindowUnreadable)
      }
      return CFEqual(focusedWindow, window) ? .pass(.sameWindow) : .refuse(.windowMismatch)
    case .window(let window):
      let application = ax.applicationElement(pid: pid)
      guard admit(application) else { return .refuse(.budget) }
      if case .window(let focusedWindow) = ax.focusedWindow(of: application) {
        if CFEqual(focusedWindow, window) { return .pass(.sameWindow) }
        mismatch = .windowMismatch
      } else {
        mismatch = .focusedWindowUnreadable
      }
    case .unreadable:
      mismatch = .windowUnreadableFocusMismatch
    case .startFieldWindow(let window):
      return decideStartFieldWindow(window, element: element, pid: pid, ax: ax, admit: admit)
    }
    guard let element else { return .refuse(mismatch) }
    let application = ax.applicationElement(pid: pid)
    guard admit(application) else { return .refuse(.budget) }
    if case .element(let focused) = ax.focusedElement(ofApplication: application),
      CFEqual(focused, element)
    {
      return .pass(.fieldFocused)
    }
    return .refuse(mismatch)
  }
}

extension PasteTargetWindowGate {
  /// `.startFieldWindow` (#3961): the captured field still passes when it is the app's focus
  /// (today's rule); otherwise the app's focused element must be a non-secure text box
  /// (`PasteService.textRoles`) of the same process whose own window is `window`. Every AX call is
  /// admitted on its exact handle first, so a fresh candidate is bounded before its first read and
  /// each read gets only what remains of the caller's cumulative budget. A refused admission, or a
  /// budget spent by the last read, is `.budget`; any other failed check keeps today's reason.
  /// A focus caught mid-rebuild (#3368 measured AXGroup, then AXWebArea, then the new AXTextArea)
  /// refuses that read; activation polls again and dispatch decides again before the paste.
  fileprivate static func decideStartFieldWindow(
    _ window: AXUIElement, element: AXUIElement?, pid: pid_t,
    ax: any PastedRegionAXOperations, admit: (AXUIElement) -> Bool
  ) -> Decision {
    let mismatch = Decision.refuse(.windowUnreadableFocusMismatch)
    let application = ax.applicationElement(pid: pid)
    guard admit(application) else { return .refuse(.budget) }
    guard case .element(let candidate) = ax.focusedElement(ofApplication: application) else {
      return mismatch
    }
    if let element, CFEqual(candidate, element) { return .pass(.fieldFocused) }
    guard admit(candidate) else { return .refuse(.budget) }
    guard ax.pid(of: candidate) == pid else { return mismatch }
    guard admit(candidate) else { return .refuse(.budget) }
    // An unreadable subrole counts as secure (`isSecureField`), so it refuses too.
    guard !SelectionReader.isSecureField(ax.subrole(of: candidate)) else { return mismatch }
    guard admit(candidate) else { return .refuse(.budget) }
    guard let role = ax.role(of: candidate), PasteService.textRoles.contains(role) else {
      return mismatch
    }
    guard admit(candidate) else { return .refuse(.budget) }
    guard case .window(let own) = ax.window(of: candidate) else { return mismatch }
    // The last read may have spent the budget; an answer that arrived after it is not trusted.
    guard admit(candidate) else { return .refuse(.budget) }
    return CFEqual(own, window) ? .pass(.replacementField) : mismatch
  }
}

/// Thin orchestrator over PasteService static methods. Both pipelines call this
/// instead of owning their own paste logic. The cascade is OS-integration code
/// that must exist in exactly one place to prevent drift.
@MainActor
internal final class PasteCascadeExecutor {
  /// #3106: the live seams an arrival session reads and schedules through; #3121's window gate
  /// (`activate`, `dispatchGate`) reads through the same two. Every system-paste
  /// tier is inert on an isolated test pasteboard (`systemPasteCanReachOurText`), so no test run
  /// reaches them; the placement is guarded by `PasteCascadeLandingContractTests`. Injected with
  /// live defaults (#3423), so a test can script what the destination checks read.
  private let landingAX: any PastedRegionAXOperations
  private let landingScheduler: any PastedRegionScheduling
  /// #3423: replaces `raiseAndActivate`'s live raise and activation in a test, so `activate` can
  /// be driven without moving the developer's windows. Nil in production.
  private let activationEffect: (@MainActor (NSRunningApplication) -> Void)?

  /// Prepares and arms the observation for one key-paste tier, immediately before its write.
  ///
  /// `tier1BoundTheTarget`: whether Tier 1 already installed its 0.5 s bound on
  /// `request.targetElement` (`PasteService.insertViaAccessibility(boundMessagingTimeout:)`, the
  /// only other setter of that handle's timeout). That is the value put back after preparation;
  /// otherwise `0`, the global default the handle had. `superseding`: see
  /// `PasteArrivalCapture.prepare` (#5311).
  private func prepareArrivalCapture(
    tier: PasteTier, app: NSRunningApplication, payloadText: String,
    request: PasteDeliveryRequest, tier1BoundTheTarget: Bool,
    superseding: PasteArrivalCapture? = nil
  ) -> PasteArrivalCapture? {
    PasteArrivalCapture.prepare(
      Self.arrivalContext(
        tier: tier, pid: app.processIdentifier, bundleID: app.bundleIdentifier,
        payload: payloadText, request: request),
      superseding: superseding,
      capturedTarget: request.targetElement,
      restoringCapturedTimeoutTo: tier1BoundTheTarget ? PasteService.axMessagingTimeoutSeconds : 0,
      ax: landingAX, scheduler: landingScheduler, patience: revealPatience)
  }

  /// The observation context for one attempted key-paste route, including whether its clipboard
  /// cleanup will judge the landing (#3305). `landingCheck(for:request:)` reads that same stored
  /// value, so the session and the cleanup can never disagree about eligibility.
  static func arrivalContext(
    tier: PasteTier, pid: pid_t, bundleID: String?, payload: String,
    request: PasteDeliveryRequest
  ) -> PasteArrivalCapture.Context {
    // #3304: a session protected by its recorded window never retains, so a paste it dispatched
    // can never be followed by the Copied notice; observation still runs.
    let eligible =
      request.recordedWindow == nil
      && PasteLandingPolicy.routeMayRetain(bundleID: bundleID, tier: tier)
    return .init(
      tier: tier, pid: pid, takeID: request.takeID, bundleID: bundleID, payload: payload,
      origin: request.origin.reportedValue, landingCheckExpected: eligible)
  }

  /// The pasteboard every clipboard write in this cascade goes to.
  ///
  /// EVERY one, verified rather than asserted: an earlier version of this comment
  /// made that claim while `PasteService.pasteToActiveApp` still hard-coded
  /// `NSPasteboard.general` internally, so Tier 2 wrote the real board whatever
  /// this property held. Cloud review found it; `grep -n NSPasteboard.general` on
  /// `PasteService.swift` now returns one comment and no code.
  ///
  /// **WHAT INJECTING A NON-GENERAL BOARD MEANS, so it is not mistaken for a
  /// regression: every tier that triggers a SYSTEM paste goes inert.** Cmd+V, the
  /// AppleScript paste and the menu-item paste are all satisfied by the OS from
  /// `NSPasteboard.general`, so text written anywhere else is written correctly
  /// and pasted nowhere. That is enforced by `systemPasteCanReachOurText`, which
  /// SKIPS every system-paste tier rather than letting one run and paste the real
  /// board's contents. Only the clipboard-only fallback is meaningful with a
  /// board of your choosing, because there the user pastes by hand.
  /// That is the DESIRED behaviour rather than a limitation: a test should not be
  /// pasting into whatever app the developer has frontmost, and production passes
  /// `.general`, where every tier behaves exactly as it always has.
  ///
  /// REQUIRED, not defaulted, and that is the whole point (#2170). This type is
  /// reachable from tests through `@testable import`, and the tiers below write
  /// to it — so a defaulted `.general` would let any test that reaches the
  /// clipboard tier write the developer's real board by omission, which is the
  /// hazard this seam exists to remove.
  ///
  /// #2146 measured what a DEFAULTED capability costs on this exact surface: a
  /// name-based sweep for tests writing the real board found 7 sites, and
  /// flipping the seam's default to fail closed found 9. The two extras
  /// contained no clipboard token anywhere — they inherited the board by not
  /// passing one. A capability reached through a defaulted argument has no
  /// call-site token, so no sweep can enumerate it.
  ///
  /// There is exactly one production construction site, so requiring it is
  /// cheap. `PasteService`'s own writers keep their `.general` default: layer 1
  /// is that parameter, layer 2 is this being mandatory.
  private let pasteboard: NSPasteboard

  /// **Whether a SYSTEM PASTE can deliver what this cascade writes.**
  ///
  /// Every system-paste route — Cmd+V, AppleScript `keystroke "v"`, and an app's
  /// own Edit > Paste menu item — is satisfied by the system from
  /// `NSPasteboard.general`. None of them can be pointed anywhere else. So with
  /// any other board those routes do not merely fail to deliver our text: they
  /// deliver whatever the REAL board happens to hold, into the frontmost app.
  ///
  /// **This is one precondition rather than a guard per route, and that is the
  /// point.** Three consecutive review rounds each found a different route
  /// reaching the general board — the write, then the Cmd+V dispatch, then the
  /// AppleScript and menu paths with their clipboard snapshot/restore. Guarding
  /// them one at a time is answering "which routes touch the general board",
  /// which is a set with a next member. The closed question is this one.
  ///
  /// **ONE PREDICATE, TWO GUARD SITES.** Tiers 2 and 2b share a branch; Tier 2c
  /// (menu paste) is its SIBLING, not a child of it — an earlier version of this
  /// comment claimed all three were one branch and gated only the first, which
  /// left the menu route open under a comment saying it was covered. Tier 3 is
  /// deliberately ungated: it is the plain clipboard write, and the only route
  /// that delivers anything meaningful when the board is not the general one.
  ///
  /// Production passes `.general`, where this is always `true` and the cascade
  /// behaves exactly as it did before the board became injectable.
  private var systemPasteCanReachOurText: Bool {
    pasteboard === NSPasteboard.general
  }

  /// Which delivery policy this cascade runs (#2652).
  ///
  /// Required and undefaulted for the same reason `pasteboard` is: a capability reached
  /// through a defaulted argument leaves no call-site token, so no sweep can enumerate
  /// who is using it. There is exactly one production construction site, so requiring it
  /// costs one line there and buys a grep that cannot miss a future one.
  private let policy: PasteDeliveryPolicy

  /// #3106 PR B: told once, with the take and the board's receipt, when a checked cleanup kept a
  /// missed paste's dictation on the board. AppKit decides whether a pill may still show.
  /// `reportShown` must be called exactly once, with the overlay's own verdict: it completes the
  /// take's `paste.landing_retained` row.
  private let onRetained: RetainedHandler?

  /// #4426: the one per-process estimate of how long each app takes to reveal a paste, shared by
  /// every delivery (ordinary dictation on both engines and Escape Recovery Undo). Required and
  /// undefaulted like `policy`, so no construction site can silently drop learning; nil only where a
  /// test does not observe it.
  private let revealPatience: PasteRevealPatience?

  /// #5331: joins the stop chord's modifier clear (the release gate's bounded wait, with the
  /// paste-route retry). Nil where no dictation take's stop can reach this executor (Undo, tests).
  typealias ChordModifierClearJoin =
    @MainActor (ModifierReleaseGate.StopToken) async -> ModifierReleaseGate.Receipt?
  private let chordModifierClear: ChordModifierClearJoin?

  typealias RetainedHandler =
    @MainActor (
      _ takeID: String, _ retainedChangeCount: Int,
      _ reportShown: @escaping @MainActor (Bool) -> Void
    ) -> Void

  internal init(
    pasteboard: NSPasteboard, policy: PasteDeliveryPolicy,
    revealPatience: PasteRevealPatience?,
    onRetained: RetainedHandler? = nil,
    landingAX: any PastedRegionAXOperations = LivePastedRegionAXOperations(),
    landingScheduler: any PastedRegionScheduling = TaskPastedRegionScheduler(),
    activationEffect: (@MainActor (NSRunningApplication) -> Void)? = nil,
    chordModifierClear: ChordModifierClearJoin? = nil
  ) {
    self.chordModifierClear = chordModifierClear
    self.pasteboard = pasteboard
    self.policy = policy
    self.revealPatience = revealPatience
    self.onRetained = onRetained
    self.landingAX = landingAX
    self.landingScheduler = landingScheduler
    self.activationEffect = activationEffect
  }

  /// #3106 PR B: the landing check a COMMITTED key paste hands its one clipboard cleanup, or nil
  /// when there is none to wait for: no committed session, or a route that could never keep a miss
  /// (Tier 1, clipboard-only, an excluded app). Nil leaves the cleanup exactly as it was.
  ///
  /// Route, app and take come from the session's own context, set when it was prepared for this
  /// tier, and the take id is the one the caller snapshotted before delivery began.
  /// Lets exactly one caller through: a take's `paste.landing_retained` row is completed once.
  @MainActor
  private final class ReportOnce {
    private var done = false
    func claim() -> Bool {
      guard !done else { return false }
      done = true
      return true
    }
  }

  func landingCheck(
    for capture: PasteArrivalCapture?, request: PasteDeliveryRequest,
    after joinUndo: Task<Void, Never>? = nil
  ) -> ClipboardCleanup.LandingCheck? {
    // #3304 and #3305: eligibility (no recorded window, a route that may retain) was decided once
    // when the session's context was built (`arrivalContext`). An ineligible paste gets no check;
    // cleanup restores or rewrites under its ordinary guards.
    guard let capture, capture.context.landingCheckExpected else { return nil }
    let tier = capture.context.tier
    let bundleID = capture.context.bundleID
    let takeID = request.takeID
    // #3437: snapshotted from THIS request, never read from the executor later.
    let origin = request.origin.reportedValue
    let onRetained = self.onRetained
    return ClipboardCleanup.LandingCheck(
      // #4426: the retention verdict, not the 300 ms observation: a potential miss waits for its
      // late watch up to the app's patience, and a sighting within it is never kept.
      decision: {
        let verdict = await capture.retentionVerdict()
        await joinUndo?.value
        return verdict
      },
      // The class is read when the decision is in, not now: a host whose manual-accessibility
      // answer was unknown at prepare can learn it during observation, and the session's own
      // `isMiss` judges the same decision with the class as it then stands.
      mayRetain: { landing in
        PasteLandingPolicy.mayRetain(
          landing, bundleID: bundleID, appClass: capture.appClass, tier: tier)
      },
      legacyText: request.legacyText,
      onOutcome: { outcome in
        // The ONE owner of `paste.landing_retained`: one row per checked miss, completed once.
        let tierLabel = tier.rawValue
        let classLabel = capture.appClass.rawValue
        let once = ReportOnce()
        let report: @MainActor (Bool) -> Void = { shown in
          guard once.claim() else { return }
          TelemetryService.shared.pasteLandingRetained(
            takeID: takeID, tier: tierLabel, appClass: classLabel,
            outcome: outcome == .yielded ? "yielded" : "retained", pillShown: shown,
            origin: origin)
        }
        guard case .retained(let changeCount) = outcome, let takeID, let onRetained else {
          report(false)
          return
        }
        onRetained(takeID, changeCount, report)
      },
      onDecisionTimeout: { capture.cancel() })
  }

  #if DEBUG
    /// The harness run this process belongs to, set once at bootstrap beside the policy.
    ///
    /// Nil in every ordinary DEBUG session. A scored row whose run id does not match the
    /// one the harness launched with is `invalid` rather than attributed to the wrong
    /// run — the cheapest defence against scoring a stale line from a previous process.
    nonisolated(unsafe) static var bakeoffRunID: String?

    /// One entry per ACTUAL writer call, in the order the calls were made (#2652).
    ///
    /// The bake-off's cursor-context veto asks whether a variant changed the bytes we
    /// submit. Nothing in the shipped code could answer that: the result records a
    /// payload KIND (`legacy` / `repaired`), never the bytes, and two variants can agree
    /// on the kind while disagreeing on the string. So the ledger records the route, the
    /// UTF-8 byte count, and a digest of the exact string handed to that call.
    ///
    /// **No raw text, and this may never be widened.** It is DEBUG-only and lands in the
    /// operator's own `app.log`, which is for local troubleshooting. A digest of a short
    /// dictated sentence is guessable, so promoting this to Sentry or PostHog would cross
    /// the privacy boundary that says user content never reaches Envious Labs.
    private func submissionToken(tier: PasteTier, text: String) -> String {
      let bytes = Data(text.utf8)
      let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      return "\(tier.rawValue):\(bytes.count):\(digest.prefix(16))"
    }
  #endif

  func deliver(_ request: PasteDeliveryRequest) async -> PasteDeliveryResult {
    let pasteStart = CFAbsoluteTimeGetCurrent()
    // #5331: before any tier reads the modifier flags, the stop chord's own Control or Option is
    // released if the chord set it (joined with its key-up clear, never a second release). Inside
    // the delivery's timer, so `durationMs` includes the wait.
    var chordClear: ModifierReleaseGate.Receipt?
    if let token = request.stopToken, let join = chordModifierClear {
      chordClear = await join(token)
    }
    let bundleId = request.targetApp?.bundleIdentifier ?? "unknown"
    var tier: PasteTier = .clipboardOnly
    // Tracked for `.clipboardOnly` outcome construction.
    var tiersAttempted: [PasteTier] = []
    var cgEventFailureAccessibilityTrusted: Bool? = nil
    // #5331: the typed reason the key route did not post, set where each refusal is decided.
    var cgEventFailure: PasteCGEventFailureReason?
    // Per-tier failure reasons (issue #313). Keyed by a short stage label
    // (`ax_direct`, `cgevent`, `applescript`, `activation`) rather than by
    // PasteTier so activation timeout, which happens before any tier is
    // attempted, can also be recorded. Populated only on failure paths;
    // attached to the `.clipboardOnly` Sentry payload as `paste.tier_failures`.
    var tierFailures: [String: String] = [:]
    // #729 Tier 2c menu-paste probe outcome, used to compute `paste.focus_class`.
    // nil = the menu probe never ran (not a `.nonText` path, or activation
    // timed out before probing) → no `focus_class` value is emitted.
    var menuProbe: MenuPasteProbe? = nil
    // #3106: the one arrival session that committed, if any. Every tier below is gated on
    // `tier == .clipboardOnly`, so once one commits no later tier runs: at most one per delivery.
    var committedArrivalCapture: PasteArrivalCapture? = nil
    // #5556: puts the caret back when the app ignored a posted join. The clipboard cleanup waits for
    // it before it offers a manual paste, which would otherwise replace the user's last word.
    var joinUndo: Task<Void, Never>? = nil
    // #3121: the captured field's window, resolved by the first key tier's activation and reused.
    var targetWindow: PasteTargetWindow? = nil
    // #3437: the receipt of the Tier 3 write, if it ran.
    var fallbackClipboardChangeCount: Int? = nil

    // Classification of the focused element (PR #220 design intent,
    // restored for Chromium/Electron contenteditable inputs — see #277).
    //
    // - textField: element present with a known text input role. Run full cascade.
    // - missing:   captureKeyboardFocus found no element. Common when Chromium /
    //              Electron apps lazy-init their AX tree (systemWide focus query
    //              returns kAXErrorNoValue even though a DOM contenteditable is
    //              focused). Skip Tier 1 (no element to write to), but STILL
    //              attempt Tier 2 Cmd+V — the target usually accepts it.
    // - nonText:   element present but role not in textRoles (button, page body).
    //              Cmd+V would fire into a void; fall straight to clipboard-only
    //              with the "Copied. Press Cmd+V" overlay (PR #220's protection).
    // - remoteSession (#1070): HELD BACK (#4796), never produced today. When on: a
    //              remote-desktop client's own standard window. Skip Tier 1 (the field is inside
    //              the session), attempt the key paste, keep the dictation on the clipboard.
    // If Accessibility is not trusted, CGEvent Cmd+V can't paste anyway
    // (see gotchas.md § CGEvent Paste Requires Accessibility). Fall back
    // to clipboard-only + overlay so the user can press Cmd+V themselves,
    // matching PR #220's behavior rather than silently synthesizing
    // keystrokes that go nowhere.
    let axTrusted = AXIsProcessTrusted()
    var classification: PasteFocusClassification
    let targetDiagnostics: PasteElementDiagnostics
    var clipboardFallbackReason: ClipboardFallbackReason = .standard
    var clipboardSuppressedByNewerWrite = false
    var clipboardAlreadyKeptByTier2 = false
    var expectedPrePostAbort = false
    var didScheduleRestore = false
    var lastSubmittedAlreadyUnmarkedLegacy = false
    var unresolvedSubmission: UnresolvedClipboardSubmission? = nil
    let targetBundleID = request.targetApp?.bundleIdentifier
    let isRemoteDesktopTarget = SelectionAcquisition.isKeystrokeForwarding(targetBundleID)
    /// #5556: what the last submitted payload took from the screen.
    var submittedScreenVersion: PasteDeliveryRequest.ScreenVariant?
    if !axTrusted {
      classification = classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: nil)
      targetDiagnostics = .unavailable
    } else if let element = request.targetElement {
      #if DEBUG
        // #5312 Live UAT: the pre-classification read block on the monotonic clock, with the
        // copier calls it made and their AXError results. PIDs are read after the block so they
        // are not timed; the log write is queued, never awaited here.
        var probeResults: [Int32] = []
        let probeStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let targetFacts = PasteService.capturedTargetFacts(
          element, keystrokeForwarding: isRemoteDesktopTarget,
          copyAttribute: { probed, attribute in
            let reply = PasteService.liveCopyAttribute(probed, attribute)
            probeResults.append(reply.0.rawValue)
            return reply
          })
        let probeEnd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var probeElementPid: pid_t = -1
        if AXUIElementGetPid(element, &probeElementPid) != .success { probeElementPid = -1 }
        let probeLine =
          "PASTE_TARGET_READS take=\(request.takeID ?? "none") start=\(probeStart) end=\(probeEnd) "
          + "ms=\(String(format: "%.3f", Double(probeEnd - probeStart) / 1_000_000)) "
          + "calls=\(probeResults.count) "
          + "results=\(probeResults.map(String.init).joined(separator: ",")) "
          + "elementPid=\(probeElementPid) targetPid=\(request.targetApp?.processIdentifier ?? -1)"
        Task { await AppLogger.shared.log(probeLine, level: .info, category: "PasteTiming") }
      #else
        let targetFacts = PasteService.capturedTargetFacts(
          element, keystrokeForwarding: isRemoteDesktopTarget)
      #endif
      let roleIsTextField = targetFacts.roleIsTextField
      targetDiagnostics = targetFacts.diagnostics
      let screenSharingState: PasteService.ScreenSharingClipboardState
      if SelectionAcquisition.isScreenSharing(targetBundleID),
        !roleIsTextField,
        targetDiagnostics.role == "AXSharedScreen",
        let app = request.targetApp
      {
        screenSharingState = PasteService.screenSharingSharedClipboardState(
          pid: app.processIdentifier, bundleURL: app.bundleURL)
      } else {
        screenSharingState = .unreadable
      }
      let capturedWindowIdentifier: PasteFocusWindowIdentifier
      if targetBundleID == SelectionAcquisition.utmBundleIdentifier, !roleIsTextField {
        if let fieldWindow = request.capturedFieldWindow {
          capturedWindowIdentifier = PasteService.windowIdentifier(ofWindow: fieldWindow)
        } else {
          capturedWindowIdentifier = PasteService.windowIdentifier(of: element)
        }
      } else {
        capturedWindowIdentifier = .unreadable
      }
      classification = classifyPasteFocus(
        elementPresent: true,
        roleIsTextField: roleIsTextField,
        targetBundleID: targetBundleID,
        focusRole: targetDiagnostics.role,
        focusSubrole: targetDiagnostics.subrole,
        focusSubroleRead: targetDiagnostics.subroleRead,
        remoteDesktopPasteMode: request.remoteDesktopPasteMode,
        screenSharingSharedClipboard: screenSharingState,
        capturedWindowIdentifier: capturedWindowIdentifier
      )
      if SelectionAcquisition.isScreenSharing(targetBundleID),
        !roleIsTextField,
        targetDiagnostics.role == "AXSharedScreen",
        classification != .remoteSession
      {
        clipboardFallbackReason =
          screenSharingState == .off
          ? .screenSharingClipboardOff : .screenSharingClipboardUnreadable
      } else if isRemoteDesktopTarget && classification != .textField {
        clipboardFallbackReason = .remoteCopied
      }
    } else {
      classification = classifyPasteFocus(
        elementPresent: false, roleIsTextField: false, targetBundleID: targetBundleID,
        remoteDesktopPasteMode: request.remoteDesktopPasteMode)
      targetDiagnostics = .missing
      if isRemoteDesktopTarget {
        clipboardFallbackReason = .remoteCopied
      }
    }
    // #5556: Apple Mail's message is a web area, which is not a text role. The screen read confirmed
    // that this one is being edited, so Cmd+V may be used, as for a field with no readable role.
    // Only for the layout: names alone open no new route.
    let isKeyPasteForLayout =
      classification == .nonText && axTrusted && request.allowedLayouts != nil
    if isKeyPasteForLayout { classification = .missing }
    let canAttemptKeyPaste = classification.canAttemptKeyPaste
    // #1070: one clipboard decision for both key tiers and the cleanup below.
    let keyClipboard = request.keyPasteClipboardPolicy(for: classification)
    // #2297: a Chromium (Chrome/Brave/Edge) address bar specifically. Decided
    // here, alongside `classification`, because it changes whether Tier 1
    // should even be attempted — a direct AX write lands the text but never
    // sets Chromium's own "user typed this" tracker, so Enter has nothing to
    // navigate to. Only meaningful when Tier 1 would otherwise run at all, so
    // gated on `.textField` and a present element; Safari is unaffected
    // (`addressBarFamily` returns `nil` for it) and keeps using Tier 1.
    //
    // Cloud review (PR #2451): `addressBarFamily` answers a question about the
    // CAPTURED element handle, which stays true even if the user has since
    // moved focus to a different control in the same Chromium app — Tier 2's
    // Cmd+V goes wherever CURRENT focus is, unlike Tier 1's targeted write
    // into the captured element. `freshFocusedElement` closes that: only skip
    // Tier 1 when the omnibox is PROVABLY still focused right now; if focus
    // moved on, fall through to Tier 1's existing targeted-write behavior,
    // exactly as before this fix existed.
    let isChromiumOmnibox: Bool =
      if classification == .textField, let element = request.targetElement,
        PasteService.addressBarFamily(of: element) == .chromium
      {
        PasteService.freshFocusedElement(matching: element) != nil
      } else {
        false
      }
    // Why Tier 1 did not run, decided HERE rather than inside the write. These
    // are the majority of declines — a reason set covering only the write's own
    // exits would be nil for most of them (#1332).
    var axDeclineReason: PasteService.AXDeclineReason? = tier1DeclineReason(
      axTrusted: axTrusted, classification: classification, isChromiumOmnibox: isChromiumOmnibox,
      directWriteSkip: PasteDeliveryPolicy.directWriteSkip(bundleID: targetBundleID),
      recordedWindowSession: request.recordedWindow != nil,
      offersFullStopJoin: request.fullStopJoin != nil)
    var axSettability: PasteService.AXSettability?
    // Which payload was submitted by the route that last attempted a write.
    // Nil until one does. A later route may legitimately overwrite this: Tier 1
    // can attempt a write, PROVE nothing landed, and hand off to Tier 2, whose
    // choice is then the one the clipboard decision below has to reason about.
    var submittedKind: PasteService.PastePayloadKind?
    // The pasteboard's change count immediately after a clipboard route wrote
    // its payload. Any later write by the user or a clipboard manager advances
    // it, which is how the post-cascade rewrite below knows to keep its hands off.
    var submittedClipboardChangeCount: Int?

    // Tier 1: AX direct insertion (only with a confirmed text field element).
    //
    // `unverifiable` blocks every automatic retry below. The AX write reported
    // success and we could not prove the result, so the text may already be in
    // the user's document; a second paste would duplicate it. The user still
    // gets the text — Tier 3 puts it on the clipboard and shows the existing
    // "press Cmd+V" notice — but we never place it twice on their behalf.
    var axAllowsRetry = true
    #if DEBUG
      // One entry per actual writer call, in call order. See `submissionToken`.
      var submissionLedger: [String] = []
    #endif

    // #2652 V1/V5: refuse Tier 1 when the target is POSITIVELY inside web content.
    //
    // Both confirmed doubled takes landed in WebKit-backed fields, and the one delivery
    // that took the direct route cleanly on the same machine was Safari's address bar,
    // which is native chrome rather than page content. The discriminator already ships —
    // the ancestor walk that `addressBarFamily` uses — and it fails closed, so an
    // unreadable chain is NOT treated as web content and keeps baseline behaviour. That
    // asymmetry is deliberate: this arm is a claim about page content, not about AX
    // uncertainty in general.
    #if DEBUG
      // Why this gate decided what it decided (#2652). Captured here, reported at the
      // emit site below, because the remaining ancestor distance may only be measured
      // AFTER delivery — see `resumeAncestorChainTrace`.
      var webGateTrace: PasteService.AXWebAreaAncestryTrace?

    #endif

    // #2652. The before-image comes ONLY from reads Tier 1 already performs, and the lengths from
    // the attempts themselves. Nothing here reads the destination: an added pre-write AX round trip
    // would land on the delivery path, against a destination whose slow round trip is the suspected
    // cause of the very defect being measured.
    var copiesBeforeImage: PasteService.CopiesBeforeImage?
    var copiesSubmittedLengths: [Int] = []
    /// Whether the Tier 1 SETTER ran, which is a narrower claim than "Tier 1 was attempted"
    /// and narrower again than "a before-image exists". Read from `writeCall`, never inferred
    /// from the presence of evidence.
    var copiesSetterReached = false
    let skipTier1ForWebContent: Bool = {
      #if DEBUG
        guard policy.writer == .webCmdV, let element = request.targetElement else { return false }
        let trace = PasteService.ancestorChainTrace(element)
        webGateTrace = trace
        return trace.result == .containsWebArea
      #else
        return false
      #endif
    }()

    var verifiedPracticeEditor: String?
    // Any pre-write decline skips Tier 1; the DEBUG web gate is separate.
    if classification == .textField, axDeclineReason == nil, !skipTier1ForWebContent,
      let element = request.targetElement
    {
      tiersAttempted.append(.axDirect)
      // The payload choice happens INSIDE the write, against the range read in
      // the same breath as the write itself (plan §6). Nothing is chosen here.
      let tier1Start = CFAbsoluteTimeGetCurrent()
      logPasteTimingStart(step: "ax_direct_write", startedAt: tier1Start, bundleId: bundleId)
      let practiceEditor =
        request.origin == .dictation && !request.targetElementIsRetried
        ? PasteService.practiceEditorIdentifier(of: element) : nil
      let screenTexts = request.allowedScreenTexts
      let insert = PasteService.insertViaAccessibility(
        legacy: screenTexts[.legacy] ?? request.legacyText,
        repaired: request.repairedText.map { screenTexts[.repaired] ?? $0 },
        context: request.caretContext,
        element: element,
        requireFocusedElementMatch: request.targetElementIsRetried || practiceEditor != nil,
        boundMessagingTimeout: policy.boundTier1MessagingTimeout)
      // Case name only, never `\(insert.writeCall)` — both cases carry the
      // dictated text as an associated value, and this log is meant to be
      // read straight off disk, not redacted first.
      let tier1Outcome: String
      switch insert.writeCall {
      case .notAttempted: tier1Outcome = "not_attempted"
      case .succeeded: tier1Outcome = "succeeded"
      case .failed: tier1Outcome = "failed"
      }
      logPasteTiming(
        step: "ax_direct_write", startedAt: tier1Start,
        elapsedMs: (CFAbsoluteTimeGetCurrent() - tier1Start) * 1000,
        outcome: tier1Outcome, bundleId: bundleId)
      copiesBeforeImage = insert.copiesBeforeImage
      if case .succeeded = insert.writeCall { copiesSetterReached = true }
      if case .failed = insert.writeCall { copiesSetterReached = true }
      if let attempted = insert.writeCall.attemptedText {
        copiesSubmittedLengths.append(attempted.utf16.count)
        if let kind = insert.submitted {
          submittedScreenVersion = request.screenVariant(of: (attempted, kind))
        }
        #if DEBUG
          // The log never holds a digest of text shaped by what is on screen (#5556).
          if submittedScreenVersion == nil {
            submissionLedger.append(submissionToken(tier: .axDirect, text: attempted))
          }
        #endif
      }
      let disposition = dispositionForAXDirect(insert, writerPolicy: policy.writer)
      submittedKind = insert.submitted
      axDeclineReason = insert.declineReason
      axSettability = insert.settability
      axAllowsRetry = disposition.allowsAutomaticRetry
      if disposition != .delivered { submittedScreenVersion = nil }
      switch disposition {
      case .delivered:
        tier = .axDirect
        verifiedPracticeEditor = practiceEditor
        // #3106 PR A: Tier 1 wrote the field itself, so there is nothing to observe landing; #996
        // still asks the same owner for its edit-watch capture, with the text this route
        // actually submitted. Only a DELIVERED write gets one. The destination is the written
        // element's own process when no app was recorded (the two are captured independently).
        if let submitted = insert.writeCall.attemptedText,
          let pid = request.targetApp?.processIdentifier ?? landingAX.pid(of: element)
        {
          committedArrivalCapture = PasteArrivalCapture.editOnly(
            pid: pid, bundleID: request.targetApp?.bundleIdentifier, payload: submitted,
            writeVerified: insert.outcome == .verified, ax: landingAX, scheduler: landingScheduler)
        }
      case .continueCascade, .stopUnverified:
        // `tierFailureReason` stays the single authority for these strings, so
        // the switch cannot drift from the enum.
        if let reason = disposition.tierFailureReason {
          tierFailures["ax_direct"] = reason
          emitTierFailureBreadcrumb(stage: "ax_direct", reason: reason, bundleId: bundleId)
        }
      }
    }

    // #5331 Phase B: an ordinary dictation's key paste waits here for held user modifier keys to
    // come up, BEFORE activation, so every gate below reads the world after the release. Only with
    // a captured field: the wait ends with a write only into that same field.
    var heldKeyWait: HeldKeyPasteWait.Outcome?
    var heldKeyWaitElement: AXUIElement?
    // The clipboard's change count when the wait began, kept until this cascade's own first
    // clipboard write: a copy the user makes after that instant is never overwritten.
    var heldKeyWaitClipboardBaseline: Int?
    // The field changed app during the wait: no key paste; Tier 3 may still copy (today's result).
    var heldKeyWaitAppChanged = false
    var heldKeyWaitEnding: HeldKeyPasteWait.EndReason?
    // Only while the captured app is the frontmost app: a user already in another app gets
    // today's behaviour, never a later pull back into the app they left.
    if tier == .clipboardOnly, axAllowsRetry, canAttemptKeyPaste, systemPasteCanReachOurText,
      request.waitsForHeldKeys, let element = request.targetElement,
      let app = request.targetApp, !app.isTerminated,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    {
      let baseline = pasteboard.changeCount
      let frontAtStart = NSWorkspace.shared.frontmostApplication?.processIdentifier
      let outcome = await HeldKeyPasteWait.shared.wait(
        HeldKeyPasteWait.Environment(
          cancelKeyDown: { HeldKeyPasteWait.shared.cancelKeyIsDown?() ?? false },
          invalidation: { [pasteboard] in
            // Clipboard first: a newer copy must never be overwritten by a Copied fallback.
            if pasteboard.changeCount != baseline { return .clipboardChanged }
            if app.isTerminated
              || NSWorkspace.shared.frontmostApplication?.processIdentifier != frontAtStart
            {
              return .focusChanged
            }
            return nil
          }))
      heldKeyWait = outcome
      switch outcome {
      case .notHeld:
        break
      case .released:
        heldKeyWaitElement = element
        heldKeyWaitClipboardBaseline = baseline
        if !Self.heldKeyDestinationStillMatches(request, element: element) {
          heldKeyWaitEnding = .focusChanged
        }
      case .ended(.focusChanged, _):
        heldKeyWaitClipboardBaseline = baseline
        heldKeyWaitAppChanged = true
      case .ended(.cutoff, _):
        // DEBUG UAT arm A only: today's behaviour, the key route below refuses as before.
        break
      case .ended(let reason, _):
        heldKeyWaitEnding = reason
      }
      Task { [label = HeldKeyPasteWait.telemetryLabel(outcome), ms = outcome.waitedMs] in
        await AppLogger.shared.log(
          "Held-key paste wait: outcome=\(label) waited_ms=\(ms.map(String.init) ?? "none")",
          level: .info, category: "PipelineTiming")
      }
    }

    // Tier 2: Activate target app + CGEvent Cmd+V. Attempted when a text field
    // was focused OR when no element was reported at all (Chromium/Electron
    // lazy-AX fallback). Skipped when a non-text element was focused so Cmd+V
    // doesn't fire into a void.
    // `axAllowsRetry` is false only after an unprovable Tier 1 write, and it
    // gates Tier 2b too because 2b lives inside this branch.
    if tier == .clipboardOnly, axAllowsRetry, canAttemptKeyPaste,
      systemPasteCanReachOurText, heldKeyWaitEnding == nil, !heldKeyWaitAppChanged,
      let app = request.targetApp, !app.isTerminated
    {
      // #1070: a remote session's key paste goes only to the captured window itself.
      let requireCapturedFocus = classification == .remoteSession
      let tier2ActivationStart = CFAbsoluteTimeGetCurrent()
      logPasteTimingStart(
        step: "tier2_activate", startedAt: tier2ActivationStart, bundleId: bundleId)
      let tier1BoundTheTarget =
        policy.boundTier1MessagingTimeout && tiersAttempted.contains(.axDirect)
      var activation = await activate(
        app, element: request.targetElement, recordedWindow: request.recordedWindow,
        startFieldWindow: request.capturedFieldWindow,
        target: targetWindow, tier1BoundTheTarget: tier1BoundTheTarget,
        requireCapturedFocus: requireCapturedFocus)
      targetWindow = activation.target
      #if DEBUG
        // #3106 PR B gate G6 (Live UAT only): Tier 2b runs only after this activation times out,
        // which cannot be staged by hand. With `EW_UAT_FORCE_TIER2B=1` in the launch environment the
        // activation reads as timed out, so the REAL AppleScript paste runs against the real target.
        // DEBUG-only, env-gated, logged on every use; Release compiles none of it.
        if ProcessInfo.processInfo.environment["EW_UAT_FORCE_TIER2B"] == "1" {
          activation = Activation(
            activated: false, target: activation.target, windowRefusal: nil,
            elapsed: activation.elapsed)
          Task {
            await AppLogger.shared.log(
              "UAT seam: Tier 2 activation forced to time out (EW_UAT_FORCE_TIER2B)",
              level: .info, category: "PasteTiming")
          }
        }
      #endif
      let activated = activation.activated
      let elapsed = activation.elapsed
      logPasteTiming(
        step: "tier2_activate", startedAt: tier2ActivationStart,
        elapsedMs: (CFAbsoluteTimeGetCurrent() - tier2ActivationStart) * 1000,
        outcome: activation.windowRefusal != nil
          ? "window_not_confirmed" : activated ? "activated" : "not_activated",
        bundleId: bundleId)

      if let windowRefusal = activation.windowRefusal {
        // #3121: the app came front but the captured field's window did not. A Cmd+V now, or
        // Tier 2b's AppleScript paste, would go to the window that IS front. Neither runs;
        // Tier 3 keeps the words on the clipboard and shows the Copied notice.
        let reason = "target_window_not_confirmed(\(windowRefusal.rawValue)) ms=\(elapsed)"
        tierFailures["activation"] = reason
        emitTierFailureBreadcrumb(stage: "activation", reason: reason, bundleId: bundleId)
        logWindowRefusal(
          stage: "activation", reason: reason, bundleId: bundleId, origin: request.origin)
      } else if activated {
        // Revalidated AFTER activation, because bringing the app frontmost is
        // itself capable of moving focus and selection.
        var payload = PasteService.payloadAtCommitBoundary(
          legacy: request.legacyText,
          repaired: request.repairedText,
          context: request.caretContext,
          element: request.targetElement,
          candidateDeletesDictatedText: request.candidateDeletesDictatedText,
          requireCaretUnchanged: request.targetElementIsRetried,
          terminalBudget: request.terminalBudget)
        // #5556: the selection goes in BEFORE the arrival session, so its before-image already knows
        // which words the paste replaces. Never after a held-key wait, whose last check compares the
        // caret with the one read before the selection. Every exit that posted nothing puts the caret
        // back.
        var joinSelection: PasteService.JoinSelection?
        if let join = request.fullStopJoin, heldKeyWaitElement == nil, classification == .textField,
          let context = request.caretContext, let element = request.targetElement,
          let selection = await PasteService.selectForFullStopJoin(
            join, context: context, element: element)
        {
          joinSelection = selection
          payload = (join.text, .fullStopJoin)
        }
        payload = screenVersion(of: payload, request: request, layoutOnly: isKeyPasteForLayout)
        defer {
          if let joinSelection, tier != .cgEvent { PasteService.abandonJoinSelection(joinSelection) }
        }
        // #3106: the arrival session reads the field (AX), so it is prepared HERE, before
        // the omnibox re-check below, which must stay the LAST AX-touching step before the write.
        // Cancelled by the branch-local defer on every exit but a dispatched Cmd+V.
        var arrivalCapture = prepareArrivalCapture(
          tier: .cgEvent, app: app, payloadText: payload.text, request: request,
          tier1BoundTheTarget: tier1BoundTheTarget)
        defer { arrivalCapture?.cancelUnlessCommitted() }
        // #3121 R2-1: app front AND the captured field's window (or the field itself) front, read
        // after every AX step above. The omnibox re-check below stays the LAST AX step and spends
        // what is left of this gate's budget.
        let gate = dispatchGate(
          app: app, target: activation.target, element: request.targetElement,
          tier1BoundTheTarget: tier1BoundTheTarget, takeID: request.takeID, bundleId: bundleId,
          origin: request.origin, requireCapturedFocus: requireCapturedFocus)
        // Cloud review rounds 2 and 4 (PR #2451): both activation AND
        // `payloadAtCommitBoundary`'s own AX re-reads above can move focus off
        // the omnibox before the CGEvent fires. Checking after activation but
        // before the payload re-read (round 2's fix) still left this window
        // open — round 4 caught it. Moved to run LAST, after every AX call
        // this branch makes and immediately before the dispatch, so there is
        // no remaining AX-touching step between the check and the write.
        let chromiumOmniboxStillFocused: Bool =
          if gate.refusal != nil {
            true  // not consulted: the window refusal below already stops the dispatch
          } else if gate.ownerPath {
            true  // #3423: the final owner read below confirms the captured field itself, last
          } else if isChromiumOmnibox || (isRemoteDesktopTarget && classification == .textField),
            let element = request.targetElement
          {
            remainingGateSeconds(gate.budget) > 0
              && PasteService.freshFocusedElement(
                matching: element, messagingTimeout: remainingGateSeconds(gate.budget)) != nil
          } else {
            true
          }
        // The omnibox read above can also take time: the front app is read once more, last. On
        // the owner path (#3423) this is instead the ONE focus read that confirms the owner and the
        // captured field, and no AX step follows it; on the front path it stays a local read.
        let dispatchRefusal =
          gate.refusal
          ?? Self.appFrontRefusal(
            finalDestinationActivity(app: app, element: request.targetElement, gate: gate),
            ownerPathOnly: gate.ownerPath)
        if let windowRefusal = dispatchRefusal {
          // #3121: same shape as the omnibox refusal below: `.cgEvent` is NOT recorded as
          // attempted, because `pasteToActiveApp` is never called.
          let reason = "target_window_not_confirmed(\(windowRefusal))"
          tierFailures["cgevent"] = reason
          cgEventFailure = .targetWindowNotConfirmed
          emitTierFailureBreadcrumb(stage: "cgevent", reason: reason, bundleId: bundleId)
          logWindowRefusal(
            stage: "cgevent", reason: reason, bundleId: bundleId, origin: request.origin)
        } else if !chromiumOmniboxStillFocused {
          // Refuse the blind paste rather than guess where it lands — the same
          // "not confident enough to act automatically" floor PR #220 already
          // uses for a non-text focus: fall through to clipboard-only below.
          // Cloud review round 5: `.cgEvent` must NOT be recorded as attempted
          // here — `pasteToActiveApp` is never called, so a clipboard-only
          // outcome from this path would otherwise falsely claim Cmd+V was
          // tried in its own telemetry.
          tierFailures["cgevent"] = "chromium_omnibox_lost_focus_during_activation"
          cgEventFailure = .focusLost
          emitTierFailureBreadcrumb(
            stage: "cgevent", reason: "chromium_omnibox_lost_focus_during_activation",
            bundleId: bundleId)
        } else {
          tier2Commit: do {
            let preSnapshotBoardCount = pasteboard.changeCount
            let preSnapshotGeneration = ClipboardCleanup.deliveryGeneration
            let preSnapshotBoardID = ObjectIdentifier(pasteboard)
            let capture: ClipboardCleanup.DeliverySnapshotCapture =
              keyClipboard.restore
              ? await ClipboardCleanup.snapshotForDelivery(from: pasteboard)
              : {
                ClipboardCleanup.deliveryClaimsBoard()
                return .unavailableOnStableBoard
              }()
            let snapshot: ClipboardSnapshot? = keyClipboard.restore ? capture.snapshot : nil
            let captureSuspended = keyClipboard.restore && capture.didSuspend

            var effectiveGate = gate
            switch revalidateDestinationAfterSnapshotCapture(
              capture: capture,
              captureSuspended: captureSuspended,
              tier: .cgEvent,
              stage: "cgevent",
              app: app,
              target: activation.target,
              request: request,
              tier1BoundTheTarget: tier1BoundTheTarget,
              bundleId: bundleId,
              requireCapturedFocus: requireCapturedFocus,
              checkOmnibox: isChromiumOmnibox || (isRemoteDesktopTarget && classification == .textField),
              preSnapshotBoardCount: preSnapshotBoardCount,
              preSnapshotGeneration: preSnapshotGeneration,
              preSnapshotBoardID: preSnapshotBoardID,
              initialPayload: payload,
              original: arrivalCapture,
              joinSelection: joinSelection,
              isKeyPasteForLayout: isKeyPasteForLayout)
            {
            case .proceed(let refreshedPayload, let refreshedGate, let proceedArrival):
              payload = refreshedPayload
              if let refreshedGate { effectiveGate = refreshedGate }
              arrivalCapture = proceedArrival
            case .suppressed(let failureReason):
              clipboardSuppressedByNewerWrite = true
              clipboardFallbackReason = .suppressedByNewerWrite
              tierFailures["cgevent"] = failureReason
              cgEventFailure = PasteCGEventFailureReason(suppression: failureReason)
              if failureReason == "clipboard_changed_during_capture" {
                emitTierFailureBreadcrumb(
                  stage: "cgevent", reason: failureReason, bundleId: bundleId)
              }
              break tier2Commit
            case .refused(let failureReason, let isWindowRefusal):
              tierFailures["cgevent"] = failureReason
              cgEventFailure = isWindowRefusal ? .targetWindowNotConfirmed : .focusLost
              emitTierFailureBreadcrumb(stage: "cgevent", reason: failureReason, bundleId: bundleId)
              if isWindowRefusal {
                logWindowRefusal(
                  stage: "cgevent", reason: failureReason, bundleId: bundleId, origin: request.origin)
              }
              break tier2Commit
            }
            // #5331 Phase B: after a held-key wait, the same field is confirmed once more, after
            // the snapshot and as the last read before the write. A failed check writes nothing.
            if let blocked = Self.heldKeyWaitBlocksWrite(
              request, element: heldKeyWaitElement, baseline: heldKeyWaitClipboardBaseline,
              pasteboard: pasteboard)
            {
              heldKeyWaitEnding = blocked
              tierFailures["cgevent"] = "held_key_wait_\(blocked.rawValue)_changed"
              break tier2Commit
            }
            // From this write on, the cascade's own clipboard guards own newer-copy protection.
            heldKeyWaitClipboardBaseline = nil

            let keyClipboard =
              (snapshot != nil) ? keyClipboard : (restore: false, kind: PasteService.WriteKind.kept)
            tiersAttempted.append(.cgEvent)
            submittedKind = payload.kind
            submittedScreenVersion = request.screenVariant(of: payload)
            copiesSubmittedLengths.append(payload.text.utf16.count)
            lastSubmittedAlreadyUnmarkedLegacy =
              payload.text == request.legacyText && keyClipboard.kind != .temporary
            #if DEBUG
              if submittedScreenVersion == nil {
                submissionLedger.append(submissionToken(tier: .cgEvent, text: payload.text))
              }
            #endif
            let pasteModifier: PasteService.PasteKeyModifier =
              if classification == .remoteSession,
                SelectionAcquisition.isThirdPartyRemoteDesktop(targetBundleID),
                request.remoteDesktopPasteMode == .controlV
              {
                .control
              } else {
                .command
              }
            // The owner route posts at the destination's process; the front route posts at the
            // session tap with the layout's "v" key (#3437, #1070).
            // #5331: each poster records its typed reason for not posting.
            final class PosterFailureBox { var value: PasteCGEventFailureReason? }
            let posterFailure = PosterFailureBox()
            let poster: @MainActor () -> PasteService.PasteKeystrokeResult
            if let pid = Self.keystrokeProcess(ownerPath: effectiveGate.ownerPath, app: app) {
              poster = {
                let failure = SyntheticCopyChord.postPasteFailure(at: pid, modifier: pasteModifier)
                posterFailure.value = failure
                switch failure {
                case nil: return .posted
                case .modifiersHeld: return .modifiersHeld
                default: return .eventCreationFailed
                }
              }
            } else {
              poster = {
                let result = PasteService.postPasteKeystrokeResult(
                  keyCode: SyntheticCopyChord.pasteKeyCode(for: pasteModifier),
                  modifier: pasteModifier)
                switch result {
                case .posted: posterFailure.value = nil
                case .modifiersHeld: posterFailure.value = .modifiersHeld
                case .eventCreationFailed: posterFailure.value = .creationFailed
                }
                return result
              }
            }
            // #1070: Apple Screen Sharing needs a cooperative focus bounce after writing to the
            // local clipboard so `applicationDidBecomeActive:` syncs it to the remote Mac, followed
            // by an ordered re-verification (slow AX Shared Clipboard -> captured element + window
            // -> fast frontmost PID + clipboard receipt + user modifiers).
            let expectedWindowForBounce: AXUIElement? =
              switch activation.target {
              case .window(let w), .recordedWindow(let w), .startFieldWindow(let w): w
              case .none, .unreadable: request.capturedFieldWindow ?? request.recordedWindow
              }
            let isScreenSharingRemoteSession =
              classification == .remoteSession
              && SelectionAcquisition.isScreenSharing(targetBundleID)
            final class BounceReasonBox { var value: ClipboardFallbackReason? }
            let bounceReason = BounceReasonBox()
            // #5331: the specific reason the Screen Sharing gate refused, when it knows one.
            final class GateReasonBox { var value: PasteCGEventFailureReason? }
            let gateReason = GateReasonBox()
            let prePostGate: (@MainActor (_ writtenChangeCount: Int) async -> Bool)? =
              if isScreenSharingRemoteSession {
                { [pasteboard = self.pasteboard] writtenChangeCount in
                  guard await PasteService.bounceFocusForScreenSharing(targetApp: app) else {
                    return false
                  }
                  let finalState = PasteService.screenSharingSharedClipboardState(
                    pid: app.processIdentifier, bundleURL: app.bundleURL)
                  guard finalState == .on else {
                    bounceReason.value =
                      finalState == .off
                      ? .screenSharingClipboardOff : .screenSharingClipboardUnreadable
                    return false
                  }
                  guard
                    PasteService.focusedElementAndWindowMatch(
                      pid: app.processIdentifier,
                      expectedElement: request.targetElement,
                      expectedWindow: expectedWindowForBounce)
                  else {
                    gateReason.value = .targetWindowNotConfirmed
                    return false
                  }
                  guard !app.isTerminated,
                    NSWorkspace.shared.frontmostApplication?.processIdentifier
                      == app.processIdentifier
                  else {
                    gateReason.value = .focusLost
                    return false
                  }
                  guard pasteboard.changeCount == writtenChangeCount else { return false }
                  guard !PasteService.userModifiersHeld() else {
                    gateReason.value = .modifiersHeld
                    return false
                  }
                  return true
                }
              } else {
                nil
              }
            let screenSharingHoldID: UUID? =
              isScreenSharingRemoteSession ? ClipboardCleanup.beginAsyncBoardHold() : nil
            defer {
              if let screenSharingHoldID { ClipboardCleanup.endAsyncBoardHold(screenSharingHoldID) }
            }
            let dispatchResult = await PasteService.pasteToActiveApp(
              payload.text, to: self.pasteboard,
              kind: submittedScreenVersion != nil ? .thisMacOnly : keyClipboard.kind,
              beforeKeystroke: prePostGate,
              postKeystroke: poster)
            if let updatedReason = bounceReason.value {
              clipboardFallbackReason = updatedReason
            }
            submittedClipboardChangeCount = dispatchResult.changeCount
            switch dispatchResult {
            case .dispatched:
              tier = .cgEvent
              arrivalCapture?.commit()
              committedArrivalCapture = arrivalCapture
              if let joinSelection, let arrivalCapture {
                joinUndo = Task { @MainActor in
                  _ = await arrivalCapture.retentionVerdict()
                  PasteService.abandonJoinSelection(joinSelection)
                }
              }
            case .beforeKeystrokeAborted(_, let clipboardStillOurs):
              cgEventFailure =
                posterFailure.value ?? gateReason.value
                ?? (clipboardStillOurs ? .prePostAborted : .prePostAbortedNewerClipboard)
              expectedPrePostAbort = true
              tierFailures["cgevent"] =
                clipboardStillOurs ? "pre_post_aborted" : "pre_post_aborted_newer_clipboard"
              emitTierFailureBreadcrumb(
                stage: "cgevent",
                reason: tierFailures["cgevent"] ?? "pre_post_aborted",
                bundleId: bundleId
              )
              if !clipboardStillOurs {
                clipboardSuppressedByNewerWrite = true
                clipboardFallbackReason = .suppressedByNewerWrite
              } else if !keyClipboard.restore, keyClipboard.kind == .kept,
                payload.text == request.legacyText
              {
                clipboardAlreadyKeptByTier2 = true
              }
            case .cgEventCreationFailed(let accessibilityTrusted, _):
              // The poster never ran when the clipboard write failed before it.
              cgEventFailure = posterFailure.value ?? .clipboardWriteFailed
              cgEventFailureAccessibilityTrusted = accessibilityTrusted
              tierFailures["cgevent"] = "creation_failed (ax_trusted=\(accessibilityTrusted))"
              emitTierFailureBreadcrumb(
                stage: "cgevent",
                reason: "creation_failed (ax_trusted=\(accessibilityTrusted))",
                bundleId: bundleId
              )
            }
            if let snapshot, tier == .cgEvent {
              didScheduleRestore = true
              ClipboardCleanup.scheduleRestore(
                snapshot, changeCountAfterPaste: dispatchResult.changeCount,
                markTransient: request.keepDictationsOutOfClipboardHistory, tier: tier,
                on: self.pasteboard,
                landing: landingCheck(for: arrivalCapture, request: request, after: joinUndo))
            }
          }
        }
      } else if !isRemoteDesktopTarget {
        // Activation timed out. Record it as a distinct failure stage so
        // Sentry can separate "target app never came frontmost" from
        // "cgevent failed on the frontmost app".
        tierFailures["activation"] = "timeout_ms=\(elapsed)"
        emitTierFailureBreadcrumb(
          stage: "activation", reason: "timeout_ms=\(elapsed)", bundleId: bundleId
        )
        // Tier 2b: AppleScript Edit > Paste. Reached only when the APP never came front; an app
        // that came front with the wrong window stopped above (#3121).
        // Its own deadline: the usual 0.5 s, shared by the raise and the activation (R3-1).
        let tier2bStartMs = landingScheduler.nowMs
        raiseAndActivate(app, target: activation.target) {
          PasteLandingPrepareBudget.defaultMs - (self.landingScheduler.nowMs - tier2bStartMs)
        }
        // Not a clipboard delay — this waits for the activation to settle before
        // the payload is chosen. It shared `clipboardRestoreDelayMs` by accident
        // of history; #2197 gave it its own name so an edit to one cannot
        // silently retune the other.
        try? await Task.sleep(for: .milliseconds(TimingConstants.activationSettleBeforePasteMs))
        var payload = PasteService.payloadAtCommitBoundary(
          legacy: request.legacyText,
          repaired: request.repairedText,
          context: request.caretContext,
          element: request.targetElement,
          candidateDeletesDictatedText: request.candidateDeletesDictatedText,
          requireCaretUnchanged: request.targetElementIsRetried,
          terminalBudget: request.terminalBudget)
        // #3106: prepared BEFORE the checks below, which stay the last AX-touching steps before
        // `pasteViaAppleScript`. #3121 R2-2: also before the clipboard write, so a refusal writes
        // nothing; the session's deadline starts only at `commit`.
        var arrivalCapture = prepareArrivalCapture(
          tier: .appleScript, app: app, payloadText: payload.text, request: request,
          tier1BoundTheTarget: tier1BoundTheTarget)
        defer { arrivalCapture?.cancelUnlessCommitted() }
        // #3121 R2-1: the settle above is not proof the app, or the field's window, came front.
        let gate = dispatchGate(
          app: app, target: activation.target, element: request.targetElement,
          tier1BoundTheTarget: tier1BoundTheTarget, takeID: request.takeID, bundleId: bundleId,
          origin: request.origin, requireCapturedFocus: requireCapturedFocus)
        // #2297 cloud review round 3: Tier 2b never consulted the omnibox-focus
        // decision at all — the force-activate and settle sleep above can move
        // focus exactly as `activate(app)` does for Tier 2, and a blind
        // AppleScript "Paste" click has the same "lands wherever focus is"
        // property as Tier 2's Cmd+V. Same gate, same latest-possible-moment
        // placement, reusing the primitive already proven for Tier 2.
        let chromiumOmniboxStillFocusedForAppleScript: Bool =
          if gate.refusal != nil {
            true  // not consulted: the window refusal below already stops the paste
          } else if gate.ownerPath {
            true  // #3423: the final owner read below confirms the captured field itself, last
          } else if isChromiumOmnibox, let element = request.targetElement {
            remainingGateSeconds(gate.budget) > 0
              && PasteService.freshFocusedElement(
                matching: element, messagingTimeout: remainingGateSeconds(gate.budget)) != nil
          } else {
            true
          }
        let dispatchRefusal =
          gate.refusal
          ?? Self.appFrontRefusal(
            finalDestinationActivity(app: app, element: request.targetElement, gate: gate),
            ownerPathOnly: gate.ownerPath)
        if let windowRefusal = dispatchRefusal {
          // #3121: nothing was written and `.appleScript` is not recorded as attempted.
          let reason = "target_window_not_confirmed(\(windowRefusal))"
          tierFailures["applescript"] = reason
          emitTierFailureBreadcrumb(stage: "applescript", reason: reason, bundleId: bundleId)
          logWindowRefusal(
            stage: "applescript", reason: reason, bundleId: bundleId, origin: request.origin)
        } else if !chromiumOmniboxStillFocusedForAppleScript {
          // Cloud review round 5 (same shape, Tier 2b): `.appleScript` must NOT
          // be recorded as attempted here — `pasteViaAppleScript` is never
          // called, so a clipboard-only outcome would otherwise falsely claim
          // the AppleScript paste was tried in its own telemetry.
          tierFailures["applescript"] = "chromium_omnibox_lost_focus_during_activation"
          emitTierFailureBreadcrumb(
            stage: "applescript", reason: "chromium_omnibox_lost_focus_during_activation",
            bundleId: bundleId)
        } else {
          tier2bCommit: do {
            let preSnapshotBoardCount = pasteboard.changeCount
            let preSnapshotGeneration = ClipboardCleanup.deliveryGeneration
            let preSnapshotBoardID = ObjectIdentifier(pasteboard)
            let capture: ClipboardCleanup.DeliverySnapshotCapture =
              keyClipboard.restore
              ? await ClipboardCleanup.snapshotForDelivery(from: pasteboard)
              : {
                ClipboardCleanup.deliveryClaimsBoard()
                return .unavailableOnStableBoard
              }()
            let snapshot: ClipboardSnapshot? = keyClipboard.restore ? capture.snapshot : nil
            let captureSuspended = keyClipboard.restore && capture.didSuspend

            switch revalidateDestinationAfterSnapshotCapture(
              capture: capture,
              captureSuspended: captureSuspended,
              tier: .appleScript,
              stage: "applescript",
              app: app,
              target: activation.target,
              request: request,
              tier1BoundTheTarget: tier1BoundTheTarget,
              bundleId: bundleId,
              requireCapturedFocus: requireCapturedFocus,
              checkOmnibox: isChromiumOmnibox,
              preSnapshotBoardCount: preSnapshotBoardCount,
              preSnapshotGeneration: preSnapshotGeneration,
              preSnapshotBoardID: preSnapshotBoardID,
              initialPayload: payload,
              original: arrivalCapture)
            {
            case .proceed(let refreshedPayload, _, let proceedArrival):
              payload = refreshedPayload
              arrivalCapture = proceedArrival
            case .suppressed(let failureReason):
              clipboardSuppressedByNewerWrite = true
              clipboardFallbackReason = .suppressedByNewerWrite
              tierFailures["applescript"] = failureReason
              if failureReason == "clipboard_changed_during_capture" {
                emitTierFailureBreadcrumb(
                  stage: "applescript", reason: failureReason, bundleId: bundleId)
              }
              break tier2bCommit
            case .refused(let failureReason, let isWindowRefusal):
              tierFailures["applescript"] = failureReason
              emitTierFailureBreadcrumb(
                stage: "applescript", reason: failureReason, bundleId: bundleId)
              if isWindowRefusal {
                logWindowRefusal(
                  stage: "applescript", reason: failureReason, bundleId: bundleId,
                  origin: request.origin)
              }
              break tier2bCommit
            }
            // #5331 Phase B: the same last check as Tier 2 before this route's clipboard write.
            if let blocked = Self.heldKeyWaitBlocksWrite(
              request, element: heldKeyWaitElement, baseline: heldKeyWaitClipboardBaseline,
              pasteboard: pasteboard)
            {
              heldKeyWaitEnding = blocked
              tierFailures["applescript"] = "held_key_wait_\(blocked.rawValue)_changed"
              break tier2bCommit
            }
            heldKeyWaitClipboardBaseline = nil

            let keyClipboard =
              (snapshot != nil) ? keyClipboard : (restore: false, kind: PasteService.WriteKind.kept)
            let preWriteCount = pasteboard.changeCount
            let writeReceipt = PasteService.copyToClipboardReturningChangeCount(
              payload.text, to: self.pasteboard,
              kind: keyClipboard.kind)
            let changeCount = writeReceipt.changeCount
            if writeReceipt.ownsBoard(on: self.pasteboard, previousCount: preWriteCount) {
              submittedKind = payload.kind
              copiesSubmittedLengths.append(payload.text.utf16.count)
              lastSubmittedAlreadyUnmarkedLegacy =
                payload.text == request.legacyText && keyClipboard.kind != .temporary
              #if DEBUG
                submissionLedger.append(
                  submissionToken(tier: .appleScript, text: payload.text))
              #endif
              submittedClipboardChangeCount = changeCount
              tiersAttempted.append(.appleScript)
              let tier2bStart = CFAbsoluteTimeGetCurrent()
              logPasteTimingStart(
                step: "tier2b_applescript", startedAt: tier2bStart, bundleId: bundleId)
              let appleScriptOutcome = PasteService.pasteViaAppleScript(pid: app.processIdentifier)
              let tier2bElapsedMs = (CFAbsoluteTimeGetCurrent() - tier2bStart) * 1000
              switch appleScriptOutcome {
              case .succeeded:
                logPasteTiming(
                  step: "tier2b_applescript", startedAt: tier2bStart, elapsedMs: tier2bElapsedMs,
                  outcome: "succeeded", bundleId: bundleId)
                tier = .appleScript
                arrivalCapture?.commit()
                committedArrivalCapture = arrivalCapture
                if let snapshot {
                  didScheduleRestore = true
                  ClipboardCleanup.scheduleRestore(
                    snapshot, changeCountAfterPaste: changeCount,
                    markTransient: request.keepDictationsOutOfClipboardHistory, tier: tier,
                    on: self.pasteboard,
                    landing: landingCheck(for: arrivalCapture, request: request))
                }
              case .timedOut:
                logPasteTiming(
                  step: "tier2b_applescript", startedAt: tier2bStart, elapsedMs: tier2bElapsedMs,
                  outcome: "timed_out", bundleId: bundleId)
                // #2705 Finding 4 / Comment 10: `with timeout` stops waiting on our reply, NOT System
                // Events' in-flight click. Keep exact `payload.text` and never restore over it.
                unresolvedSubmission = Self.unresolvedSubmissionForAttempt(
                  outcome: .unresolved, text: payload.text, submittedKind: payload.kind,
                  submittedChangeCount: changeCount,
                  markedTransient: keyClipboard.kind == .temporary)
                tierFailures["applescript"] = "timeout"
                emitTierFailureBreadcrumb(
                  stage: "applescript", reason: "timeout", bundleId: bundleId)
              case .refused:
                logPasteTiming(
                  step: "tier2b_applescript", startedAt: tier2bStart, elapsedMs: tier2bElapsedMs,
                  outcome: "refused", bundleId: bundleId)
                unresolvedSubmission = Self.unresolvedSubmissionForAttempt(
                  outcome: .refused, text: payload.text, submittedKind: payload.kind,
                  submittedChangeCount: changeCount,
                  markedTransient: keyClipboard.kind == .temporary)
                tierFailures["applescript"] = "refused"
                emitTierFailureBreadcrumb(
                  stage: "applescript", reason: "refused", bundleId: bundleId)
              }
            } else {
              if let snapshot, !writeReceipt.wrote, !writeReceipt.lostOwnership,
                writeReceipt.changeCount != preWriteCount,
                pasteboard.changeCount == writeReceipt.changeCount
              {
                PasteService.restoreClipboard(
                  snapshot, changeCountAfterPaste: writeReceipt.changeCount,
                  markTransient: keyClipboard.kind == .temporary, on: self.pasteboard)
              } else if writeReceipt.lostOwnership || pasteboard.changeCount != writeReceipt.changeCount {
                clipboardSuppressedByNewerWrite = true
                clipboardFallbackReason = .suppressedByNewerWrite
              }
              tierFailures["applescript"] = "clipboard_write_failed"
              emitTierFailureBreadcrumb(
                stage: "applescript", reason: "clipboard_write_failed", bundleId: bundleId)
            }
          }
        }
      }
    }

    // Tier 2c: Language-agnostic Edit > Paste for non-text container roles (#729).
    // Word/Excel/Numbers/OneNote expose their editor as a container AX role, so
    // Tier 2's blind Cmd+V is skipped (canAttemptKeyPaste == false) to avoid
    // firing into a void. Instead we activate the app (snap-back), put our text
    // on the clipboard, then drive the app's OWN Edit > Paste command, found by
    // its ⌘V shortcut. The command's enabled-state separates a real editor
    // (Scenario B — paste it) from no-field-focused (Scenario A — overlay).
    //
    // Deliberately NOT gated on `axAllowsRetry`: this branch requires
    // `.nonText` and Tier 1 only runs on `.textField`, so an unprovable Tier 1
    // write cannot reach here. Adding a guard would service an impossible state.
    if tier == .clipboardOnly, classification == .nonText, axTrusted,
      !isRemoteDesktopTarget,
      systemPasteCanReachOurText,
      let app = request.targetApp, !app.isTerminated
    {
      let tier2cActivationStart = CFAbsoluteTimeGetCurrent()
      logPasteTimingStart(
        step: "tier2c_activate", startedAt: tier2cActivationStart, bundleId: bundleId)
      // Tier 1 runs only on `.textField` and this branch requires `.nonText`, so Tier 1 never
      // bound this target's timeout here.
      let activation = await activate(
        app, element: request.targetElement, recordedWindow: request.recordedWindow,
        startFieldWindow: request.capturedFieldWindow,
        target: targetWindow, tier1BoundTheTarget: false)
      targetWindow = activation.target
      logPasteTiming(
        step: "tier2c_activate", startedAt: tier2cActivationStart,
        elapsedMs: (CFAbsoluteTimeGetCurrent() - tier2cActivationStart) * 1000,
        outcome: activation.windowRefusal != nil
          ? "window_not_confirmed" : activation.activated ? "activated" : "not_activated",
        bundleId: bundleId)
      if let windowRefusal = activation.windowRefusal {
        // #3121: the app came front with another of its windows. Its Edit > Paste would paste
        // there, so the probe does not run; Tier 3 follows.
        let reason =
          "target_window_not_confirmed(\(windowRefusal.rawValue)) ms=\(activation.elapsed)"
        tierFailures["activation"] = reason
        emitTierFailureBreadcrumb(stage: "activation", reason: reason, bundleId: bundleId)
        logWindowRefusal(
          stage: "activation", reason: reason, bundleId: bundleId, origin: request.origin)
      } else if activation.activated {
        tier2cCommit: do {
          let preSnapshotBoardCount = pasteboard.changeCount
          let preSnapshotGeneration = ClipboardCleanup.deliveryGeneration
          let preSnapshotBoardID = ObjectIdentifier(pasteboard)
          let capture: ClipboardCleanup.DeliverySnapshotCapture =
            request.restoreClipboardAfterPaste
            ? await ClipboardCleanup.snapshotForDelivery(from: pasteboard)
            : {
              ClipboardCleanup.deliveryClaimsBoard()
              return .unavailableOnStableBoard
            }()
          let snapshot: ClipboardSnapshot? = request.restoreClipboardAfterPaste ? capture.snapshot : nil
          let captureSuspended = request.restoreClipboardAfterPaste && capture.didSuspend

          switch capture {
          case .changedDuringRead:
            clipboardSuppressedByNewerWrite = true
            clipboardFallbackReason = .suppressedByNewerWrite
            tierFailures["menu_paste"] = "clipboard_changed_during_capture"
            break tier2cCommit
          case .cancelled:
            clipboardSuppressedByNewerWrite = true
            clipboardFallbackReason = .suppressedByNewerWrite
            tierFailures["menu_paste"] = "capture_cancelled"
            break tier2cCommit
          case .captured, .capturedSynchronously, .unavailableOnStableBoard:
            if captureSuspended {
              let preWriteGate = evaluateDispatchGate(
                app: app, target: activation.target, element: request.targetElement,
                tier1BoundTheTarget: false, takeID: request.takeID, bundleId: bundleId,
                origin: request.origin)
              let preWriteRefusal =
                preWriteGate.refusal
                ?? Self.appFrontRefusal(
                  finalDestinationActivity(
                    app: app, element: request.targetElement, gate: preWriteGate),
                  ownerPathOnly: preWriteGate.ownerPath)
              if Task.isCancelled {
                clipboardSuppressedByNewerWrite = true
                clipboardFallbackReason = .suppressedByNewerWrite
                tierFailures["menu_paste"] = "capture_cancelled"
                break tier2cCommit
              } else if ObjectIdentifier(pasteboard) != preSnapshotBoardID
                || ClipboardCleanup.deliveryGeneration != preSnapshotGeneration
                || pasteboard.changeCount != preSnapshotBoardCount
              {
                clipboardSuppressedByNewerWrite = true
                clipboardFallbackReason = .suppressedByNewerWrite
                tierFailures["menu_paste"] = "clipboard_changed_during_capture"
                break tier2cCommit
              } else if let windowRefusal = preWriteRefusal {
                let reason = "target_window_not_confirmed(\(windowRefusal))"
                tierFailures["menu_paste"] = reason
                emitTierFailureBreadcrumb(stage: "menu_paste", reason: reason, bundleId: bundleId)
                logWindowRefusal(
                  stage: "menu_paste", reason: reason, bundleId: bundleId, origin: request.origin)
                break tier2cCommit
              } else {
                ClipboardCleanup.deliveryClaimsBoard()
              }
            }
          }

          let request = (snapshot != nil) ? request : request.withoutClipboardRestore()
          let payload = PasteService.payloadAtCommitBoundary(
            legacy: request.legacyText,
            repaired: request.repairedText,
            context: request.caretContext,
            element: request.targetElement,
            candidateDeletesDictatedText: request.candidateDeletesDictatedText,
            requireCaretUnchanged: request.targetElementIsRetried,
            terminalBudget: request.terminalBudget)
          let preWriteCount = pasteboard.changeCount
          let writeReceipt = PasteService.copyToClipboardReturningChangeCount(
            payload.text, to: self.pasteboard,
            kind: request.pasteWriteKind)
          let changeCount = writeReceipt.changeCount
          if !writeReceipt.ownsBoard(on: self.pasteboard, previousCount: preWriteCount) {
            if let snapshot, !writeReceipt.wrote, !writeReceipt.lostOwnership,
              writeReceipt.changeCount != preWriteCount,
              pasteboard.changeCount == writeReceipt.changeCount
            {
              PasteService.restoreClipboard(
                snapshot, changeCountAfterPaste: writeReceipt.changeCount,
                markTransient: request.pasteWriteKind == .temporary, on: self.pasteboard)
            } else if writeReceipt.lostOwnership || pasteboard.changeCount != writeReceipt.changeCount {
              clipboardSuppressedByNewerWrite = true
              clipboardFallbackReason = .suppressedByNewerWrite
            }
            tierFailures["menu_paste"] = "clipboard_write_failed"
            emitTierFailureBreadcrumb(
              stage: "menu_paste", reason: "clipboard_write_failed", bundleId: bundleId)
          } else {
            submittedKind = payload.kind
            copiesSubmittedLengths.append(payload.text.utf16.count)
            lastSubmittedAlreadyUnmarkedLegacy =
              payload.text == request.legacyText && request.pasteWriteKind != .temporary
            #if DEBUG
              submissionLedger.append(submissionToken(tier: .menuPaste, text: payload.text))
            #endif
            submittedClipboardChangeCount = changeCount
            let menuProbeBudget = PasteService.makeMenuProbeBudget()
            switch PasteService.findPasteMenuItem(
              pid: app.processIdentifier, budget: menuProbeBudget)
            {
            case .found(let menuItem):
              switch PasteService.isMenuItemEnabled(menuItem, budget: menuProbeBudget) {
              case .enabled:
                // Scenario B: a real paste target. Enabled item found.
                menuProbe = .targetEnabled
                // #3106: prepared once the enabled item is known, immediately before AXPress.
                let arrivalCapture = prepareArrivalCapture(
                  tier: .menuPaste, app: app, payloadText: payload.text, request: request,
                  tier1BoundTheTarget: policy.boundTier1MessagingTimeout
                    && tiersAttempted.contains(.axDirect))
                defer { arrivalCapture?.cancelUnlessCommitted() }
                // #3121 R2-1/R2-4: the menu probe's AX reads above can move focus; this is the last
                // AX step before AXPress, and `.menuPaste` counts as attempted only once it passes.
                let gate = dispatchGate(
                  app: app, target: activation.target, element: request.targetElement,
                  tier1BoundTheTarget: false, takeID: request.takeID, bundleId: bundleId,
                  origin: request.origin)
                // `dispatchGate` read the destination last (the front app, or the confirmed focus owner
                // with the captured field, #3423); no AX step follows it before AXPress.
                let dispatchRefusal = gate.refusal
                if let windowRefusal = dispatchRefusal {
                  // The payload stays on the clipboard, as on the `.disabled` arm; Tier 3 follows.
                  let reason = "target_window_not_confirmed(\(windowRefusal))"
                  tierFailures["menu_paste"] = reason
                  emitTierFailureBreadcrumb(stage: "menu_paste", reason: reason, bundleId: bundleId)
                  logWindowRefusal(
                    stage: "menu_paste", reason: reason, bundleId: bundleId, origin: request.origin)
                } else if self.pasteboard.changeCount != changeCount {
                  // Clipboard changed between the write and AXPress (#2705): leave the newer copy alone.
                  let reason = "clipboard_changed_before_press"
                  tierFailures["menu_paste"] = reason
                  emitTierFailureBreadcrumb(stage: "menu_paste", reason: reason, bundleId: bundleId)
                  clipboardSuppressedByNewerWrite = true
                  clipboardFallbackReason = .suppressedByNewerWrite
                } else {
                  tiersAttempted.append(.menuPaste)
                  let pressOutcome = PasteService.pressMenuItem(menuItem)
                  switch pressOutcome {
                  case .succeeded:
                    tier = .menuPaste
                    arrivalCapture?.commit()
                    committedArrivalCapture = arrivalCapture
                    // Restore the user's prior clipboard after the paste lands.
                    if let snapshot {
                      didScheduleRestore = true
                      ClipboardCleanup.scheduleRestore(
                        snapshot, changeCountAfterPaste: changeCount,
                        markTransient: request.keepDictationsOutOfClipboardHistory, tier: tier,
                        on: self.pasteboard,
                        landing: landingCheck(for: arrivalCapture, request: request))
                    }
                  case .possiblyApplied:
                    unresolvedSubmission = Self.unresolvedSubmissionForAttempt(
                      outcome: .unresolved, text: payload.text, submittedKind: payload.kind,
                      submittedChangeCount: changeCount,
                      markedTransient: request.pasteWriteKind == .temporary)
                    tierFailures["menu_paste"] = "possibly_applied"
                    emitTierFailureBreadcrumb(
                      stage: "menu_paste", reason: "possibly_applied", bundleId: bundleId)
                  case .refused:
                    // Enabled but AXPress failed. Leave the payload on the clipboard
                    // (do NOT restore) so the user's manual Cmd+V still works.
                    unresolvedSubmission = Self.unresolvedSubmissionForAttempt(
                      outcome: .refused, text: payload.text, submittedKind: payload.kind,
                      submittedChangeCount: changeCount,
                      markedTransient: request.pasteWriteKind == .temporary)
                    tierFailures["menu_paste"] = "press_failed"
                    emitTierFailureBreadcrumb(
                      stage: "menu_paste", reason: "press_failed", bundleId: bundleId)
                  }
                }
              case .disabled:
                menuProbe = .noTarget
              case .unreadable:
                menuProbe = .unreadable
              }
            case .confirmedAbsent:
              menuProbe = .noTarget
            case .depthLimited:
              menuProbe = .depthLimited
            case .unreadable:
              menuProbe = .unreadable
            }
          }
        }
      } else {
        // Activation timed out for .nonText: do NOT route to the English-only
        // Tier 2b AppleScript path (that fallback is for the key-paste-eligible
        // branch). Fall to clipboard-only; the probe never ran, so no focus_class.
        tierFailures["activation"] = "timeout_ms=\(activation.elapsed)"
        emitTierFailureBreadcrumb(
          stage: "activation", reason: "timeout_ms=\(activation.elapsed)", bundleId: bundleId)
      }
    }

    // Tier 3: Clipboard fallback.
    // The "non-text element focused" log fires only when we deliberately skipped
    // Tier 2 because a non-text element was focused (PR #220's void-protection
    // path). Nil-element paths reach Tier 2 and log their own tier=cgevent.
    if tier == .clipboardOnly, heldKeyWaitEnding == nil,
      let baseline = heldKeyWaitClipboardBaseline, pasteboard.changeCount != baseline
    {
      // #5331 Phase B: the clipboard changed after the wait began and before this cascade wrote
      // it: the newer copy stays, nothing is written.
      heldKeyWaitEnding = .clipboardChanged
    }
    if tier == .clipboardOnly {
      // #5331 Phase B: a held-key wait that ended writes nothing, and stays out of the
      // legacy-rewrite branches below.
      if heldKeyWaitEnding == nil, !clipboardSuppressedByNewerWrite {
        let decisionBoardCount = self.pasteboard.changeCount
        switch Self.tier3FallbackDecision(
          unresolved: unresolvedSubmission,
          legacyText: request.legacyText,
          clipboardAlreadyKeptByTier2: clipboardAlreadyKeptByTier2,
          submittedClipboardChangeCount: submittedClipboardChangeCount,
          currentBoardChangeCount: decisionBoardCount)
        {
        case .suppressedByNewerWrite:
          clipboardSuppressedByNewerWrite = true
          clipboardFallbackReason = .suppressedByNewerWrite
        case .retainInPlace(let receipt, let kind):
          fallbackClipboardChangeCount = receipt
          submittedKind = kind
        case .keepExistingTier2(let receipt):
          fallbackClipboardChangeCount = receipt
          submittedKind = .legacy
        case .publishKept(let fallbackText, let kind):
          // #2465: Tier 3 WRITES the board without snapshotting or restoring.
          let preWriteCount = pasteboard.changeCount
          if preWriteCount != decisionBoardCount {
            clipboardSuppressedByNewerWrite = true
            clipboardFallbackReason = .suppressedByNewerWrite
          } else {
            ClipboardCleanup.deliveryClaimsBoard()
            let receipt = PasteService.copyToClipboardReturningChangeCount(
              fallbackText, to: self.pasteboard, kind: .kept)
            if receipt.ownsBoard(on: self.pasteboard, previousCount: preWriteCount) {
              fallbackClipboardChangeCount = receipt.changeCount
              submittedKind = kind
              lastSubmittedAlreadyUnmarkedLegacy = fallbackText == request.legacyText
            } else if pasteboard.changeCount != receipt.changeCount {
              clipboardSuppressedByNewerWrite = true
              clipboardFallbackReason = .suppressedByNewerWrite
            }
          }
        }
      }
      if !canAttemptKeyPaste {
        Task {
          await AppLogger.shared.log(
            "Paste cascade: non-text element focused, falling back to clipboard-only",
            level: .info, category: "PipelineTiming"
          )
        }
      }
    } else if classification != .remoteSession, !didScheduleRestore,
      Self.shouldRunLegacyRewrite(unresolved: unresolvedSubmission),
      let submitted = submittedClipboardChangeCount,
      let landing = landingCheck(for: committedArrivalCapture, request: request, after: joinUndo)
    {
      ClipboardCleanup.scheduleLegacyRewrite(
        legacyText: request.legacyText, submittedChangeCount: submitted, tier: tier,
        on: self.pasteboard, alreadyUnmarkedLegacy: lastSubmittedAlreadyUnmarkedLegacy,
        landing: landing)
    } else if mustRewriteClipboardToLegacy(
      submitted: submittedKind,
      routeWroteClipboard: tier != .axDirect,
      willRestoreUserClipboard: didScheduleRestore,
      fellBackToClipboardOnly: false,
      submittedScreenVersion: submittedScreenVersion != nil && tier == .cgEvent),
      Self.shouldRunLegacyRewrite(unresolved: unresolvedSubmission)
    {
      if let submitted = submittedClipboardChangeCount {
        ClipboardCleanup.scheduleLegacyRewrite(
          legacyText: request.legacyText, submittedChangeCount: submitted, tier: tier,
          on: self.pasteboard, alreadyUnmarkedLegacy: lastSubmittedAlreadyUnmarkedLegacy)
      }
    }

    let durationMs = Int((CFAbsoluteTimeGetCurrent() - pasteStart) * 1000)
    Task {
      await AppLogger.shared.log(
        "Paste cascade: tier=\(tier.rawValue), app=\(bundleId), duration=\(durationMs)ms",
        level: .info, category: "PipelineTiming"
      )
    }

    // #2652 bake-off evidence. DEBUG-only and emitted only under a forced variant, so a
    // release build's log format is byte-identical to what it was before this existed —
    // the scored comparison needs no release-observable, and adding one would widen the
    // blast radius of a measurement to every user.
    #if DEBUG
      if !policy.isBaseline {
        let attempts = tiersAttempted.map(\.rawValue).joined(separator: ">")
        let ledger = submissionLedger.joined(separator: "|")
        // The gate evidence rides on the DELIVERY line rather than on a line of its own.
        // Two independently scheduled log lines have to be joined by timestamp, and a
        // mis-join produces a confident wrong tabulation with nothing to show for it.
        var gateEvidence = ""
        if let trace = webGateTrace {
          let extended = PasteService.resumeAncestorChainTrace(trace, maxExamined: 60)
          gateEvidence =
            " gate=\(trace.result):\(trace.depthExamined):\(trace.stopReason.rawValue)"
            + " ext=\(extended.result):\(extended.depthExamined):\(extended.stopReason.rawValue)"
            + " roles=\(extended.roles.joined(separator: ">"))"
            + " target=\(targetDiagnostics)"
        }
        Task { [runID = Self.bakeoffRunID, variant = policy.id, gateEvidence] in
          await AppLogger.shared.log(
            "PASTE_BAKEOFF_TRIAL run_id=\(runID ?? "none") variant=\(variant) "
              + "tier=\(tier.rawValue) app=\(bundleId) attempts=\(attempts) "
              + "ledger=\(ledger) duration=\(durationMs)ms" + gateEvidence,
            level: .info, category: "PipelineTiming"
          )
        }
      }
    #endif

    // Construct typed outcome. `cgEventCreationFailed` takes priority over
    // `clipboardOnly` when both would be true — CGEvent failure is a more
    // specific diagnosis than generic fallback.
    let outcome: PasteDeliveryOutcome
    if tier != .clipboardOnly {
      outcome = .delivered(tier: tier, durationMs: durationMs)
    } else if let heldKeyWaitEnding {
      outcome = .notDelivered(heldKeyWait: heldKeyWaitEnding)
    } else if !axAllowsRetry {
      // Only an unprovable Tier 1 write clears this flag, and Tier 1 runs only
      // on a trusted, text-field-classified element — so no other fallback
      // diagnosis can apply here.
      outcome = .axWriteUnverifiable(
        targetBundleID: request.targetApp?.bundleIdentifier,
        targetDiagnostics: targetDiagnostics
      )
    } else if let accessibilityTrusted = cgEventFailureAccessibilityTrusted {
      outcome = .cgEventCreationFailed(accessibilityTrusted: accessibilityTrusted)
    } else if !axTrusted {
      outcome = .clipboardOnlyAccessibilityDenied(
        targetBundleID: request.targetApp?.bundleIdentifier)
    } else {
      outcome = .clipboardOnly(
        tiersAttempted: tiersAttempted,
        focus: classification,
        targetBundleID: request.targetApp?.bundleIdentifier,
        accessibilityTrusted: axTrusted,
        targetDiagnostics: targetDiagnostics,
        fallbackReason: clipboardFallbackReason,
        expectedPrePostAbort: expectedPrePostAbort
      )
    }

    emitPasteTelemetry(
      outcome: outcome, tierFailures: tierFailures, focusClass: menuProbe?.focusClassLabel,
      axDeclineReason: axDeclineReason?.rawValue,
      axSettability: axSettability?.telemetryValue, origin: request.origin,
      keyRoute: Self.keyRouteTelemetry(failure: cgEventFailure, chordClear: chordClear))

    // #2652. Evidence wherever a before-image exists AND something was actually submitted to the
    // destination.
    //
    // Review finding, 2026-09-04: this used to also require `tier != .clipboardOnly`, which
    // discarded the measurement on the two paths where it is most useful. A Tier 1 write that
    // returned `.unverifiable` leaves the tier at `clipboardOnly` even though the setter
    // SUCCEEDED and the text may be in the document; a setter that returned an error hands
    // delivery to a fallback that then succeeds. Both are measurable and both were being
    // reported as `no_before_image`.
    //
    // The submitted-lengths check is what still excludes a genuine nothing-happened: a decline
    // before any writer ran leaves that array empty, so there is no delivery to have arrived once
    // or twice.
    var result = PasteDeliveryResult(
      tier: tier, durationMs: durationMs, outcome: outcome, submittedPayload: submittedKind,
      axDeclineReason: axDeclineReason?.rawValue, axSettability: axSettability?.telemetryValue)
    result.submittedScreenVersion =
      tier == .axDirect || tier == .cgEvent ? submittedScreenVersion : nil
    if let before = copiesBeforeImage, let element = request.targetElement,
      !copiesSubmittedLengths.isEmpty
    {
      // Derived from `tiersAttempted` — the producing code — rather than from any belief about
      // which paths reach a fallback.
      result.copiesEvidence = PasteCopiesEvidence(
        element: element, before: before, submittedLengths: copiesSubmittedLengths,
        fallbackRan: tiersAttempted.contains { $0 != .axDirect })
      result.copiesSetterReached = copiesSetterReached
    }
    result.verifiedPracticeEditor = verifiedPracticeEditor
    result.chordModifierClear = chordClear
    result.cgEventFailure = cgEventFailure
    result.heldKeyWait = heldKeyWait
    result.arrivalCapture = committedArrivalCapture
    result.fallbackClipboardChangeCount = fallbackClipboardChangeCount
    result.clipboardFallbackReason = clipboardFallbackReason
    if case .clipboardOnly = outcome,
      SelectionAcquisition.isThirdPartyRemoteDesktop(targetBundleID),
      classification != .textField,
      request.remoteDesktopPasteMode == .off,
      clipboardFallbackReason == .remoteCopied
    {
      result.remoteDesktopDiscoveryAppName =
        request.targetApp?.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    return result
  }

  /// #729 Tier 2c menu-paste probe outcome. Drives `paste.focus_class`.
  enum MenuPasteProbe {
    /// An enabled Edit > Paste item was found (Scenario B — real paste target).
    case targetEnabled
    /// The item was confirmed absent or confirmed disabled (Scenario A — no
    /// paste target).
    case noTarget
    /// An AX read failed somewhere in the probe (menu bar, traversal, or
    /// enabled-state) — unknown, NOT a confirmed refusal (#1435).
    case unreadable
    /// The traversal hit its own depth bound with menus it never opened —
    /// unknown, and unknown for a DIFFERENT reason than `.unreadable`: nothing
    /// failed, we stopped. Kept separate so #1332's suppression projection can
    /// be measured rather than assumed.
    case depthLimited

    var focusClassLabel: String {
      switch self {
      case .targetEnabled: return "non_text_with_paste_target"
      case .noTarget: return "no_paste_target"
      case .unreadable: return "non_text_menu_unreadable"
      case .depthLimited: return "non_text_menu_depth_limit"
      }
    }
  }

  /// Captured clipboard payload submitted by an AppleScript or menu AXPress attempt whose
  /// completion could not be verified (`.timedOut` / `.possiblyApplied`) (#2705 Finding 4).
  package struct UnresolvedClipboardSubmission: Equatable, Sendable {
    package let text: String
    package let submittedKind: PasteService.PastePayloadKind
    package let submittedChangeCount: Int
    package let markedTransient: Bool
  }

  /// Decision for Tier 3 clipboard fallback handling, extracted for deterministic isolated-board
  /// verification of `#2705` unresolved-submission safety.
  package enum Tier3FallbackAction: Equatable, Sendable {
    case suppressedByNewerWrite
    case retainInPlace(changeCount: Int, submittedKind: PasteService.PastePayloadKind)
    case keepExistingTier2(changeCount: Int)
    case publishKept(text: String, submittedKind: PasteService.PastePayloadKind)
  }

  package enum UnresolvedPostOutcome: Equatable, Sendable {
    case succeeded
    case unresolved
    case refused
  }

  /// Shared outcome mapper used by both `deliver` and `applyPostAttemptPolicy`.
  package static func unresolvedSubmissionForAttempt(
    outcome: UnresolvedPostOutcome,
    text: String,
    submittedKind: PasteService.PastePayloadKind,
    submittedChangeCount: Int,
    markedTransient: Bool
  ) -> UnresolvedClipboardSubmission? {
    guard outcome == .unresolved else { return nil }
    return UnresolvedClipboardSubmission(
      text: text,
      submittedKind: submittedKind,
      submittedChangeCount: submittedChangeCount,
      markedTransient: markedTransient)
  }

  /// Resolves what post-delivery scheduling runs for an AppleScript or menu-press outcome.
  /// Both `.unresolved` and `.refused` perform ZERO restore and ZERO legacy-rewrite scheduling.
  @MainActor
  package static func applyPostAttemptPolicy(
    outcome: UnresolvedPostOutcome,
    submission: UnresolvedClipboardSubmission,
    board: NSPasteboard,
    legacyText: String,
    clipboardAlreadyKeptByTier2: Bool = false,
    scheduleRestore: () -> Void,
    scheduleLegacyRewrite: () -> Void
  ) -> (fallback: Tier3FallbackAction?, unresolved: UnresolvedClipboardSubmission?) {
    let unresolved = unresolvedSubmissionForAttempt(
      outcome: outcome,
      text: submission.text,
      submittedKind: submission.submittedKind,
      submittedChangeCount: submission.submittedChangeCount,
      markedTransient: submission.markedTransient)
    switch outcome {
    case .succeeded:
      scheduleRestore()
      return (nil, nil)
    case .unresolved, .refused:
      let action = tier3FallbackDecision(
        unresolved: unresolved,
        legacyText: legacyText,
        clipboardAlreadyKeptByTier2: clipboardAlreadyKeptByTier2,
        submittedClipboardChangeCount: submission.submittedChangeCount,
        currentBoardChangeCount: board.changeCount)
      if outcome == .unresolved, shouldRunLegacyRewrite(unresolved: unresolved) {
        scheduleLegacyRewrite()
      }
      return (action, unresolved)
    }
  }

  package static func tier3FallbackDecision(
    unresolved: UnresolvedClipboardSubmission?,
    legacyText: String,
    clipboardAlreadyKeptByTier2: Bool,
    submittedClipboardChangeCount: Int?,
    currentBoardChangeCount: Int
  ) -> Tier3FallbackAction {
    if let unresolved {
      guard currentBoardChangeCount == unresolved.submittedChangeCount else {
        return .suppressedByNewerWrite
      }
      // Always retain in place: re-writing via `clearContents()` + `setString` would momentarily
      // empty the clipboard while a late AppleScript/AXPress paste may still be landing (#2705).
      return .retainInPlace(
        changeCount: unresolved.submittedChangeCount,
        submittedKind: unresolved.submittedKind)
    }
    if let submittedClipboardChangeCount, currentBoardChangeCount != submittedClipboardChangeCount {
      return .suppressedByNewerWrite
    }
    if clipboardAlreadyKeptByTier2, let submittedClipboardChangeCount {
      return .keepExistingTier2(changeCount: submittedClipboardChangeCount)
    }
    return .publishKept(text: legacyText, submittedKind: .legacy)
  }

  package static func shouldRunLegacyRewrite(unresolved: UnresolvedClipboardSubmission?) -> Bool {
    unresolved == nil
  }

  /// What the dispatch gate decided (#3121), and whether the destination passed as the confirmed
  /// keyboard-focus owner rather than the front app (#3423).
  typealias DispatchGate = (refusal: String?, budget: PasteLandingPrepareBudget, ownerPath: Bool)

  /// What one activation achieved (#3121).
  struct Activation {
    /// The app came frontmost.
    let activated: Bool
    /// The captured field's window, resolved once inside this activation's deadline.
    let target: PasteTargetWindow
    /// Set only when the app came front but the window check still refused at the deadline.
    let windowRefusal: PasteTargetWindowGate.Refusal?
    /// Wall-clock milliseconds, Accessibility time included.
    let elapsed: Int
  }

  /// Activate `app`, raise the captured field's window (#3121), and poll until the app is
  /// frontmost AND `PasteTargetWindowGate` passes, or the activation deadline elapses. Re-issues
  /// the raise and the activation every ~300ms. Shared by Tier 2 (Cmd+V) and Tier 2c (menu paste).
  ///
  /// The deadline is wall-clock and includes Accessibility time: every AX call gets at most what
  /// remains of it, capped at the usual 0.5 s, and is skipped when nothing remains. `target` is
  /// passed when an earlier tier already resolved it, so a delivery reads the window once.
  func activate(
    _ app: NSRunningApplication, element: AXUIElement?, recordedWindow: AXUIElement?,
    startFieldWindow: AXUIElement? = nil,
    target known: PasteTargetWindow?, tier1BoundTheTarget: Bool,
    requireCapturedFocus: Bool = false
  ) async -> Activation {
    let timeoutMs = TimingConstants.activationTimeoutMs
    let startMs = landingScheduler.nowMs
    let pid = app.processIdentifier
    func remainingMs() -> Int { timeoutMs - (landingScheduler.nowMs - startMs) }
    func stepBudget() -> PasteLandingPrepareBudget {
      PasteLandingPrepareBudget(
        totalMs: min(PasteLandingPrepareBudget.defaultMs, max(0, remainingMs())),
        scheduler: landingScheduler, ax: landingAX)
    }
    defer { restoreCapturedTimeout(element, tier1BoundTheTarget: tier1BoundTheTarget) }
    let target =
      known
      ?? PasteTargetWindowGate.resolve(
        element: element, recordedWindow: recordedWindow, startFieldWindow: startFieldWindow,
        ax: landingAX, admit: stepBudget().admit)
    // #3423: a destination that already owns the keyboard focus with the captured field focused
    // (a non-activating launcher panel) is never front, so activating it cannot be observed and
    // could close the panel. One admission read; the dispatch gate re-reads before the key event.
    // Every other answer runs today's loop unchanged.
    if landingAX.destinationActivity(
      pid: pid, capturedElement: element, mode: .full, budget: stepBudget())
      == .focusOwner(elementConfirmed: true)
    {
      Task {
        await AppLogger.shared.log(
          "activation skipped: destination owns the keyboard focus (#3423)",
          level: .info, category: "PasteTiming")
      }
      return Activation(
        activated: true, target: target, windowRefusal: nil,
        elapsed: landingScheduler.nowMs - startMs)
    }
    func issue() { raiseAndActivate(app, target: target, remainingMs: remainingMs) }
    issue()
    var lastIssueMs = landingScheduler.nowMs
    var appFront = false
    var refusal: PasteTargetWindowGate.Refusal? = nil
    while remainingMs() > 0 {
      try? await Task.sleep(for: .milliseconds(TimingConstants.activationPollIntervalMs))
      // `.frontOnly`: the poll never reads the keyboard focus (#3423).
      appFront =
        landingAX.destinationActivity(
          pid: pid, capturedElement: element, mode: .frontOnly, budget: nil) == .frontApp
      if appFront {
        let latest = PasteTargetWindowGate.refusal(
          target: target, element: element, pid: pid, ax: landingAX, admit: stepBudget().admit,
          requireCapturedFocus: requireCapturedFocus)
        if latest == nil {
          refusal = nil
          break
        }
        // A persistent refusal reaches the deadline, and the last check then has no time left, so
        // it reads `.budget`. Keep the reason an earlier check actually observed (Live UAT, a
        // closed window logged `budget` instead of `window_unreadable_focus_mismatch`).
        if latest != .budget || refusal == nil { refusal = latest }
      }
      if landingScheduler.nowMs - lastIssueMs >= 300, remainingMs() > 0 {
        issue()
        lastIssueMs = landingScheduler.nowMs
      }
    }
    return Activation(
      activated: appFront, target: target, windowRefusal: appFront ? refusal : nil,
      elapsed: landingScheduler.nowMs - startMs)
  }

  /// One activation attempt (#3121): raise the captured field's window, then bring the app
  /// frontmost. Both AX calls spend `remainingMs()` of the caller's deadline, capped at 0.5 s, and
  /// are skipped when nothing remains (R3-1). `app.activate()` is not an AX call and always runs.
  private func raiseAndActivate(
    _ app: NSRunningApplication, target: PasteTargetWindow, remainingMs: () -> Int
  ) {
    if let activationEffect {
      activationEffect(app)
      return
    }
    if let raise = Self.windowToRaise(target),
      let seconds = Self.activationCallSeconds(remainingMs())
    {
      let budget = PasteLandingPrepareBudget(
        totalMs: Int(seconds * 1000), scheduler: landingScheduler, ax: landingAX)
      PasteService.raiseWindow(raise, admit: budget.admit)
    }
    if let seconds = Self.activationCallSeconds(remainingMs()) {
      _ = PasteService.forceActivateApp(pid: app.processIdentifier, messagingTimeout: seconds)
    }
    app.activate()
  }

  /// The window an activation raises before bringing the app front (#3121): the captured field's
  /// window, the window recorded with no field (#3304), or the field's window recorded at record
  /// start when it cannot be read now (#3961). Nil when there is nothing to raise.
  static func windowToRaise(_ target: PasteTargetWindow) -> AXUIElement? {
    switch target {
    case .window(let window), .recordedWindow(let window), .startFieldWindow(let window):
      return window
    case .none, .unreadable: return nil
    }
  }

  /// The last destination read before a Tier 2 or 2b key event (#3423), after the omnibox
  /// re-check. Front path: a local front read, no AX call, so the omnibox read stays the last AX
  /// step. Owner path: ONE fresh focus read that confirms both the owner and the captured field,
  /// and is itself the last AX step.
  func finalDestinationActivity(
    app: NSRunningApplication, element: AXUIElement?, gate: DispatchGate
  ) -> DestinationActivity {
    landingAX.destinationActivity(
      pid: app.processIdentifier, capturedElement: element,
      mode: gate.ownerPath ? .full : .frontOnly, budget: gate.budget)
  }

  /// The bound for one activation AX call given what remains of its deadline: at most the usual
  /// 0.5 s, nil when nothing remains (the call is skipped).
  static func activationCallSeconds(_ remainingMs: Int) -> Double? {
    remainingMs > 0
      ? Double(min(PasteLandingPrepareBudget.defaultMs, remainingMs)) / 1000 : nil
  }

  /// The last check before a key paste is dispatched (#3121 R2-1): the target app is frontmost AND
  /// `PasteTargetWindowGate` passes. Its own cumulative 0.5 s budget, which the Chromium omnibox
  /// re-check that follows it shares (`remainingGateSeconds`). Nil means dispatch may proceed.
  func dispatchGate(
    app: NSRunningApplication, target: PasteTargetWindow, element: AXUIElement?,
    tier1BoundTheTarget: Bool, takeID: String?, bundleId: String,
    origin: PasteDeliveryOrigin = .dictation, requireCapturedFocus: Bool = false
  ) -> DispatchGate {
    evaluateDispatchGate(
      app: app, target: target, element: element, tier1BoundTheTarget: tier1BoundTheTarget,
      takeID: takeID, bundleId: bundleId, origin: origin,
      requireCapturedFocus: requireCapturedFocus)
  }

  /// Synchronous post-capture revalidation shared by Tier 2 and Tier 2b (#4899).
  ///
  /// When snapshot capture suspended on an off-main foreign read, refreshes the commit payload and
  /// arrival baseline, re-runs the synchronous destination gate + omnibox check + front check, and
  /// re-verifies cancellation, board identity, delivery generation, and `changeCount` right before
  /// recording attempted tiers or mutating the clipboard.
  ///
  /// `original`: the tier's arrival capture prepared before the snapshot. `.proceed` carries the
  /// capture the tier must commit: `original` when the capture did not suspend, the refreshed one
  /// when it did. The refreshed one supersedes `original` (#5311), so an armed original never
  /// counts as a concurrent paste against its own take.
  enum PostCaptureRevalidationResult {
    case proceed(
      payload: (text: String, kind: PasteService.PastePayloadKind),
      gate: DispatchGate?,
      arrivalCapture: PasteArrivalCapture?)
    case suppressed(reason: String)
    case refused(reason: String, isWindowRefusal: Bool)
  }

  func revalidateDestinationAfterSnapshotCapture(
    capture: ClipboardCleanup.DeliverySnapshotCapture,
    captureSuspended: Bool,
    tier: PasteTier,
    stage: String,
    app: NSRunningApplication,
    target: PasteTargetWindow,
    request: PasteDeliveryRequest,
    tier1BoundTheTarget: Bool,
    bundleId: String,
    requireCapturedFocus: Bool,
    checkOmnibox: Bool,
    preSnapshotBoardCount: Int,
    preSnapshotGeneration: UInt64,
    preSnapshotBoardID: ObjectIdentifier,
    initialPayload: (text: String, kind: PasteService.PastePayloadKind),
    original: PasteArrivalCapture?,
    joinSelection: PasteService.JoinSelection? = nil,
    isKeyPasteForLayout: Bool = false
  ) -> PostCaptureRevalidationResult {
    switch capture {
    case .changedDuringRead:
      return .suppressed(reason: "clipboard_changed_during_capture")
    case .cancelled:
      return .suppressed(reason: "capture_cancelled")
    case .captured, .capturedSynchronously, .unavailableOnStableBoard:
      guard captureSuspended else {
        return .proceed(
          payload: initialPayload,
          gate: nil,
          arrivalCapture: original)
      }
      let refreshedBase =
        if let joinSelection, PasteService.keepJoinSelection(joinSelection) {
          initialPayload
        } else {
          PasteService.payloadAtCommitBoundary(
            legacy: request.legacyText,
            repaired: request.repairedText,
            context: request.caretContext,
            element: request.targetElement,
            candidateDeletesDictatedText: request.candidateDeletesDictatedText,
            requireCaretUnchanged: request.targetElementIsRetried,
            terminalBudget: request.terminalBudget)
        }
      // Only Cmd+V may carry the screen version (#5556); the other routes keep the plain text.
      let refreshedPayload =
        tier == .cgEvent
        ? screenVersion(of: refreshedBase, request: request, layoutOnly: isKeyPasteForLayout)
        : refreshedBase
      #if DEBUG
        // #5311 Live UAT: ties a marker-witness row to a refreshed capture by take ID. The phase is
        // read before `prepare` finishes an armed original.
        let supersededPhase: String? =
          switch original?.phase {
          case nil: "none"
          case .armed?: "armed"
          case .watching?, .shadowing?: "committed"
          // Not expected: both callers pass their own uncommitted capture. No trace line rather
          // than a value the trace does not define.
          case .finished?: nil
          }
      #endif
      let refreshedArrival = prepareArrivalCapture(
        tier: tier, app: app, payloadText: refreshedPayload.text, request: request,
        tier1BoundTheTarget: tier1BoundTheTarget, superseding: original)
      #if DEBUG
        let refreshTake = request.takeID ?? "none"
        let refreshTier = tier.rawValue
        if let supersededPhase {
          Task {
            await AppLogger.shared.log(
              "PASTE_CAPTURE_REFRESH take=\(refreshTake) tier=\(refreshTier) "
                + "superseded=\(supersededPhase)",
              level: .info, category: "PasteTiming")
          }
        }
      #endif
      let freshGate = evaluateDispatchGate(
        app: app, target: target, element: request.targetElement,
        tier1BoundTheTarget: tier1BoundTheTarget, takeID: request.takeID, bundleId: bundleId,
        origin: request.origin, requireCapturedFocus: requireCapturedFocus)
      let freshOmniboxStillFocused: Bool =
        if freshGate.refusal != nil || freshGate.ownerPath {
          true
        } else if checkOmnibox, let element = request.targetElement {
          isElementStillFocusedAfterCapture(element, budget: freshGate.budget)
        } else {
          true
        }
      let freshRefusal =
        freshGate.refusal
        ?? Self.appFrontRefusal(
          finalDestinationActivity(app: app, element: request.targetElement, gate: freshGate),
          ownerPathOnly: freshGate.ownerPath)
      if Task.isCancelled {
        refreshedArrival?.cancelUnlessCommitted()
        return .suppressed(reason: "capture_cancelled")
      }
      if ObjectIdentifier(pasteboard) != preSnapshotBoardID
        || ClipboardCleanup.deliveryGeneration != preSnapshotGeneration
        || pasteboard.changeCount != preSnapshotBoardCount
      {
        refreshedArrival?.cancelUnlessCommitted()
        return .suppressed(reason: "clipboard_changed_during_capture")
      }
      if let windowRefusal = freshRefusal {
        refreshedArrival?.cancelUnlessCommitted()
        return .refused(
          reason: "target_window_not_confirmed(\(windowRefusal))", isWindowRefusal: true)
      }
      if !freshOmniboxStillFocused {
        refreshedArrival?.cancelUnlessCommitted()
        return .refused(
          reason: "chromium_omnibox_lost_focus_during_activation", isWindowRefusal: false)
      }
      ClipboardCleanup.deliveryClaimsBoard()
      return .proceed(
        payload: refreshedPayload, gate: freshGate, arrivalCapture: refreshedArrival)
    }
  }

  /// #5556: the screen version of a Cmd+V payload, or the payload itself.
  ///
  /// Cmd+V goes to whatever has the focus now. The user can move from the message to the subject line
  /// while the text is prepared, so the message must still be the focused box.
  ///
  /// - Parameter layoutOnly: Cmd+V is used only because of the layout, so without it the plain text goes.
  private func screenVersion(
    of payload: (text: String, kind: PasteService.PastePayloadKind), request: PasteDeliveryRequest,
    layoutOnly: Bool
  ) -> (text: String, kind: PasteService.PastePayloadKind) {
    let text =
      layoutOnly
      ? request.allowedLayouts?[payload.kind]?.text : request.allowedScreenTexts[payload.kind]
    guard let text, let element = request.targetElement,
      PasteService.freshFocusedElement(matching: element) != nil
    else {
      // A payload that is already a screen version goes back to the plain text of its kind.
      return request.screenVariant(of: payload) != nil
        ? request.plainPayload(payload.kind) : payload
    }
    return (text, payload.kind)
  }

  private func isElementStillFocusedAfterCapture(
    _ element: AXUIElement, budget: PasteLandingPrepareBudget
  ) -> Bool {
    let timeoutSeconds = remainingGateSeconds(budget)
    return timeoutSeconds > 0
      && PasteService.freshFocusedElement(matching: element, messagingTimeout: timeoutSeconds) != nil
  }

  /// Synchronous gate evaluator shared by the three syntactic `dispatchGate` sites and the
  /// post-read / pre-write revalidation after an off-main clipboard read (#4899).
  private func evaluateDispatchGate(
    app: NSRunningApplication, target: PasteTargetWindow, element: AXUIElement?,
    tier1BoundTheTarget: Bool, takeID: String?, bundleId: String,
    origin: PasteDeliveryOrigin = .dictation, requireCapturedFocus: Bool = false
  ) -> DispatchGate {
    let budget = PasteLandingPrepareBudget(scheduler: landingScheduler, ax: landingAX)
    defer { restoreCapturedTimeout(element, tier1BoundTheTarget: tier1BoundTheTarget) }
    if let notFront = Self.appFrontRefusal(
      landingAX.destinationActivity(
        pid: app.processIdentifier, capturedElement: element, mode: .full, budget: budget),
      ownerPathOnly: false)
    {
      return (notFront, budget, false)
    }
    let decision = PasteTargetWindowGate.decide(
      target: target, element: element, pid: app.processIdentifier, ax: landingAX,
      admit: budget.admit, requireCapturedFocus: requireCapturedFocus)
    logGateDecision(decision, target: target, takeID: takeID, bundleId: bundleId, origin: origin)
    let refusal: PasteTargetWindowGate.Refusal?
    if case .refuse(let reason) = decision { refusal = reason } else { refusal = nil }
    // The window read can take the whole budget; the user can switch apps meanwhile, and the
    // target app still reports its own focused window. Re-read the front app last.
    if let refusal { return (refusal.rawValue, budget, false) }
    // `ownerPath` (#3423): the destination passed as the confirmed focus owner, not as the front
    // app, so the caller's last check must be a fresh owner read rather than a front read.
    let last = landingAX.destinationActivity(
      pid: app.processIdentifier, capturedElement: element, mode: .full, budget: budget)
    return (
      Self.appFrontRefusal(last, ownerPathOnly: false), budget,
      last == .focusOwner(elementConfirmed: true)
    )
  }

  /// `app_not_front` unless a key paste may be dispatched to the destination (#3423): it is the
  /// front app (today's rule, a local `NSWorkspace` read with no AX call, so it can follow the
  /// omnibox re-check without breaking "the omnibox read is the last AX step"), or it owns the
  /// keyboard focus AND the focused element is the captured field. An owner without the captured
  /// field never receives a key paste.
  ///
  /// `ownerPathOnly`: the dispatch was admitted as the focus owner, so only a fresh confirmed owner
  /// passes; a destination that turned front meanwhile skipped the front path's omnibox re-check
  /// and is refused (Copied, today's outcome for a launcher).
  /// The process the Tier 2 Cmd+V is aimed at, or nil for the session tap (#3423).
  ///
  /// A Cmd+V posted at the annotated session tap goes to the FRONT application. On the owner path
  /// the destination owns the keyboard focus without being front, so that post lands in the app
  /// behind the panel. Measured 2026-10-04 with the launcher fixture over TextEdit: a key posted at
  /// the annotated session tap was typed into TextEdit; the same key posted at the panel's pid was
  /// typed into the panel's focused field. The owner path therefore aims at the destination's pid;
  /// the front path keeps the session tap unchanged.
  static func keystrokeProcess(ownerPath: Bool, app: NSRunningApplication) -> pid_t? {
    ownerPath ? app.processIdentifier : nil
  }

  static func appFrontRefusal(_ activity: DestinationActivity, ownerPathOnly: Bool) -> String? {
    switch activity {
    case .focusOwner(elementConfirmed: true): nil
    case .frontApp: ownerPathOnly ? "app_not_front" : nil
    case .focusOwner(elementConfirmed: false), .notActive: "app_not_front"
    }
  }

  /// Seconds left in a dispatch gate's budget for the omnibox re-check; zero or less means the
  /// re-check must not run (a zero messaging timeout installs the unbounded system default).
  private func remainingGateSeconds(_ budget: PasteLandingPrepareBudget) -> Double {
    Double(PasteLandingPrepareBudget.defaultMs - budget.elapsedMs) / 1000
  }

  /// Puts back the captured field's messaging timeout after a window read bounded it, to the value
  /// `prepareArrivalCapture` restores: Tier 1's 0.5 s when Tier 1 bound it, otherwise `0`, the
  /// global default the handle had.
  private func restoreCapturedTimeout(_ element: AXUIElement?, tier1BoundTheTarget: Bool) {
    guard let element else { return }
    _ = landingAX.setMessagingTimeout(
      element, seconds: tier1BoundTheTarget ? PasteService.axMessagingTimeoutSeconds : 0)
  }

  /// #5331 Phase B: the last check before the first clipboard write after a held-key wait. The AX
  /// reads come first; the cheap reads that can change fastest (front app, clipboard count) come
  /// last, right before the write. Nil means write; no wait means nil.
  private static func heldKeyWaitBlocksWrite(
    _ request: PasteDeliveryRequest, element: AXUIElement?, baseline: Int?,
    pasteboard: NSPasteboard
  ) -> HeldKeyPasteWait.EndReason? {
    if let element {
      guard heldKeyDestinationStillMatches(request, element: element) else { return .focusChanged }
      if let app = request.targetApp,
        NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier
      {
        return .focusChanged
      }
    }
    if let baseline, pasteboard.changeCount != baseline { return .clipboardChanged }
    return nil
  }

  /// #5331 Phase B: after a held-key wait the write goes only into the captured field. The caret is
  /// compared only when it can be read: a selection or the text beside it that changed while a key
  /// was held (Shift+arrow) refuses the write; an unreadable caret leaves the field identity, and
  /// `payloadAtCommitBoundary` decides the payload as it always does.
  private static func heldKeyDestinationStillMatches(
    _ request: PasteDeliveryRequest, element: AXUIElement
  ) -> Bool {
    guard PasteService.freshFocusedElement(matching: element) != nil else { return false }
    if let context = request.caretContext,
      let fresh = PasteService.readCaretContext(
        element: element, terminalBudget: request.terminalBudget)
    {
      return fresh == context
    }
    return true
  }

  /// Fires Sentry captureError for non-delivered outcomes. Owned by the cascade
  /// so overlay UI and telemetry both derive from the same typed outcome.
  private func emitPasteTelemetry(
    outcome: PasteDeliveryOutcome, tierFailures: [String: String], focusClass: String?,
    axDeclineReason: String? = nil, axSettability: String? = nil,
    origin: PasteDeliveryOrigin, keyRoute: [String: Any] = [:]
  ) {
    switch outcome {
    case .delivered:
      return
    case .notDelivered(let reason):
      // #5331 Phase B: an intentional no-write, never a paste failure.
      SentryBreadcrumb.add(
        stage: "paste", message: "paste.outcome=held_key_wait_ended", level: .info,
        data: ["paste.held_key_wait": reason.rawValue, "paste.origin": origin.rawValue])
    case .clipboardOnly(
      let tiers, let focus, let bundle, let accessibilityTrusted, let diagnostics, _,
      let expectedPrePostAbort):
      let tierStrings = tiers.map(\.rawValue)
      let extra = Self.clipboardOnlyTelemetryExtra(
        axDeclineReason: axDeclineReason,
        axSettability: axSettability,
        tiersAttempted: tierStrings,
        focus: focus,
        targetBundleID: bundle,
        accessibilityTrusted: accessibilityTrusted,
        targetDiagnostics: diagnostics,
        tierFailures: tierFailures,
        focusClass: focusClass,
        origin: origin
      ).merging(keyRoute) { $1 }
      if expectedPrePostAbort {
        SentryBreadcrumb.add(
          stage: "paste",
          message: "paste.outcome=clipboard_only_pre_post_abort",
          level: .info,
          data: extra
        )
      } else if Self.isExpectedNonTextRefusal(
        tiersAttempted: tierStrings,
        focus: focus,
        focusClass: focusClass,
        targetBundleID: bundle
      ) {
        SentryBreadcrumb.add(
          stage: "paste",
          message: "paste.outcome=clipboard_only_no_target",
          level: .info,
          data: extra
        )
      } else {
        let err = HeartPathError.pasteCascadeClipboardFallback(
          tiersAttempted: tierStrings,
          focusClassification: focus.telemetryLabel,
          targetBundleID: bundle
        )
        SentryBreadcrumb.captureError(err, category: .pasteFailed, stage: "paste", extra: extra)
      }
    case .axWriteUnverifiable(let bundle, let diagnostics):
      // Reuses the clipboard-fallback payload shape so there is one authority
      // for it. `focus` and `accessibilityTrusted` are invariants of this case,
      // not assumptions: Tier 1 runs only when the element classified as
      // `.textField` and Accessibility is trusted. The distinguishing signal is
      // `paste.tier_failures["ax_direct"] == "unverifiable"`.
      let tierStrings = [PasteTier.axDirect.rawValue]
      let extra = Self.clipboardOnlyTelemetryExtra(
        axDeclineReason: axDeclineReason,
        axSettability: axSettability,
        tiersAttempted: tierStrings,
        focus: .textField,
        targetBundleID: bundle,
        accessibilityTrusted: true,
        targetDiagnostics: diagnostics,
        tierFailures: tierFailures,
        focusClass: nil,
        origin: origin
      ).merging(keyRoute) { $1 }
      let err = HeartPathError.pasteCascadeClipboardFallback(
        tiersAttempted: tierStrings,
        focusClassification: PasteFocusClassification.textField.telemetryLabel,
        targetBundleID: bundle
      )
      SentryBreadcrumb.captureError(err, category: .pasteFailed, stage: "paste", extra: extra)
    case .cgEventCreationFailed(let accessibilityTrusted):
      let err = HeartPathError.pasteCGEventCreationFailed(
        accessibilityTrusted: accessibilityTrusted)
      var extra: [String: Any] = [
        "paste.outcome": "cgevent_creation_failed",
        "paste.accessibility_trusted": accessibilityTrusted,
        "paste.cgevent_failed": true,
        "paste.tier_failures": tierFailures,
      ]
      // #3437: omitted for dictation, so its shape is unchanged.
      if let origin = origin.reportedValue { extra["paste.origin"] = origin }
      extra.merge(keyRoute) { $1 }
      SentryBreadcrumb.captureError(err, category: .pasteFailed, stage: "paste", extra: extra)
    case .clipboardOnlyAccessibilityDenied(let targetBundleID):
      var data: [String: Any] = [
        "target_bundle_id": targetBundleID ?? "unknown",
        "paste.accessibility_trusted": false,
      ]
      // #3437: omitted for dictation, so its shape is unchanged.
      if let origin = origin.reportedValue { data["paste.origin"] = origin }
      data.merge(keyRoute) { $1 }
      SentryBreadcrumb.add(
        stage: "paste",
        message: "paste.outcome=clipboard_only_ax_denied",
        level: .info,
        data: data
      )
    }
  }

  /// #5331: the key route's typed failure and the stop chord's modifier clear on the Sentry
  /// `paste.outcome` payload. Each key is omitted when unknown.
  internal static func keyRouteTelemetry(
    failure: PasteCGEventFailureReason?, chordClear: ModifierReleaseGate.Receipt?
  ) -> [String: Any] {
    var fields: [String: Any] = [:]
    if let failure { fields["paste.cgevent_failure"] = failure.rawValue }
    if let chordClear { fields["paste.modifier_clear"] = chordClear.telemetryLabel }
    return fields
  }

  /// Whether a clipboard-only outcome is a CONFIRMED correct refusal, and so
  /// belongs on the counted breadcrumb channel rather than the alerting error
  /// channel (#1430, narrowed #1332). False in every other case, because
  /// anything short of full confirmation could be a real, scaling defect.
  ///
  /// Requires exact confirmation (`focusClass == "no_paste_target"`) rather than
  /// defaulting an absent probe result to "no target": `canAttemptKeyPaste` is
  /// always false for `.nonText`, so Tier 2c's menu probe is the ONLY paste
  /// attempt for a non-text target, and `focusClass` is nil whenever that probe
  /// never ran or never resolved — activation timeout, a terminated target app,
  /// or no target app captured at all — none of which is a confirmed refusal
  /// (Codex code-diff review r2, #1430). `"non_text_with_paste_target"` means
  /// the probe found a real, enabled paste target and pressing it failed, which
  /// is a real failure rather than a refusal (Codex code-diff review r1). Any
  /// other or future label fails closed the same way.
  ///
  /// `roleSource` was a parameter until #1332 and is deliberately gone rather
  /// than merely unread. It required the ELEMENT's role to have been captured
  /// before trusting the MENU probe's answer, which lets one instrument's
  /// failure suppress the other instrument's positive result. The menu probe is
  /// independent evidence: since #1435 `no_paste_target` means the app's own
  /// menu bar was read and its Paste command is confirmed absent or confirmed
  /// disabled, and since this issue's Chunk 1a a search that merely ran out of
  /// depth reports `non_text_menu_depth_limit` instead of masquerading as a
  /// confirmation. Removing the parameter rather than ignoring it turns the
  /// stale `unrecognizedRoleSourceFailsClosed` test into a compile error rather
  /// than a test that keeps passing under a comment describing a literal
  /// nothing reads.
  ///
  /// KNOWN RESIDUAL, stated so this is not read as claiming more than it
  /// proves: a real text target whose role read fails classifies as `.nonText`,
  /// and if that app ALSO reports its Paste command absent or disabled it is
  /// silenced here. A failed role read is NO answer rather than a wrong one, so
  /// the residual needs one independent role-read failure plus a misleading menu
  /// answer. Chunks 0 and 1a narrow it to that; they do not eliminate it.
  internal static func isExpectedNonTextRefusal(
    tiersAttempted: [String],
    focus: PasteFocusClassification,
    focusClass: String?,
    targetBundleID: String?
  ) -> Bool {
    // `paste_failed` should mean a paste we ATTEMPTED that failed. Every real
    // route appends its tier before trying (ax_direct, cgevent, applescript,
    // menu_paste), so a non-empty list is proof something was attempted and
    // this is not a refusal at all.
    guard tiersAttempted.isEmpty else { return false }
    // The Mac is locked. There is no session to paste into, and no reading of
    // the focused element can make one appear.
    if targetBundleID == "com.apple.loginwindow" { return true }
    // #1070: remote desktop / VM clients intentionally stay clipboard-only when the user has
    // Remote desktop paste off, when Screen Sharing's Shared Clipboard is off/unreadable, or when
    // focus is outside a confirmed remote view; Tier 2c is intentionally skipped for them.
    if SelectionAcquisition.isKeystrokeForwarding(targetBundleID), focus == .nonText { return true }
    return focus == .nonText && focusClass == "no_paste_target"
  }

  internal static func clipboardOnlyTelemetryExtra(
    axDeclineReason: String? = nil,
    axSettability: String? = nil,
    tiersAttempted: [String],
    focus: PasteFocusClassification,
    targetBundleID: String?,
    accessibilityTrusted: Bool,
    targetDiagnostics: PasteElementDiagnostics,
    tierFailures: [String: String],
    focusClass: String? = nil,
    origin: PasteDeliveryOrigin = .dictation
  ) -> [String: Any] {
    var extra: [String: Any] = [
      "paste.tiers_attempted": tiersAttempted,
      "paste.focus_classification": focus.telemetryLabel,
      "paste.target_bundle_id": targetBundleID ?? NSNull(),
      "paste.outcome": "clipboard_only",
      "paste.tier_failures": tierFailures,
      "paste.accessibility_trusted": accessibilityTrusted,
      "paste.target_element_role": targetDiagnostics.role ?? NSNull(),
      "paste.target_element_subrole": targetDiagnostics.subrole ?? NSNull(),
      "paste.target_element_role_source": targetDiagnostics.roleSource,
      "paste.target_element_subrole_status": targetDiagnostics.subroleStatus,
    ]
    // #1332: WHY the fast route declined, and both settability answers as one
    // token. Genuinely OMITTED when nil rather than sent as a placeholder — a
    // sentinel string would be indistinguishable from a real value in every
    // query built on this, and older event shapes must stay unchanged.
    if let axDeclineReason { extra["paste.ax_decline_reason"] = axDeclineReason }
    if let axSettability { extra["paste.ax_settability"] = axSettability }
    // #729: present only when the Tier 2c menu probe actually ran (Scenario
    // A/B discriminator). Absent on .textField/.missing and on activation
    // timeout before probing.
    if let focusClass {
      extra["paste.focus_class"] = focusClass
    }
    // #3437: an Undo restore's fallback stays visible without reading as a dictation paste
    // failure. Omitted for dictation, so dictation's event shape is unchanged.
    if let origin = origin.reportedValue { extra["paste.origin"] = origin }
    return extra
  }

  /// Emit a non-blocking Sentry breadcrumb for a single tier failure. The
  /// clipboard-only handled-error event carries the full `tier_failures` map;
  /// these breadcrumbs preserve the trail when the session reaches Sentry via
  /// an unrelated later error or crash.
  /// #3121: the one local line for a key paste refused by the window gate, so a support read of
  /// `app.log` (and the Live UAT) can see WHY a dictation went to the clipboard; the breadcrumb and
  /// `paste.tier_failures` reach Sentry only.
  private func logWindowRefusal(
    stage: String, reason: String, bundleId: String, origin: PasteDeliveryOrigin
  ) {
    let originSuffix = origin.reportedValue.map { " origin=\($0)" } ?? ""
    Task.detached {
      await AppLogger.shared.log(
        "WINDOW_GATE refused stage=\(stage) reason=\(reason) bundle_id=\(bundleId)\(originSuffix)",
        level: .info, category: "PasteCascade")
    }
  }

  /// #3304: the dispatch gate's own read result, one line per key-tier dispatch check, so the Live
  /// UAT can tell a proven window match from a pass on no evidence. Names only: never a title or
  /// text. Silent for `.none`, which reads nothing.
  private func logGateDecision(
    _ decision: PasteTargetWindowGate.Decision, target: PasteTargetWindow, takeID: String?,
    bundleId: String, origin: PasteDeliveryOrigin
  ) {
    guard let kind = Self.gateLogKind(target) else { return }
    let result: String
    switch decision {
    case .pass(let pass): result = "pass_\(pass.rawValue)"
    case .refuse(let refusal): result = "refuse_\(refusal.rawValue)"
    }
    let take = takeID ?? "none"
    let originSuffix = origin.reportedValue.map { " origin=\($0)" } ?? ""
    Task.detached {
      await AppLogger.shared.log(
        "WINDOW_GATE dispatch target=\(kind) result=\(result) take_id=\(take) bundle_id=\(bundleId)\(originSuffix)",
        level: .info, category: "PasteCascade")
    }
  }

  /// The `target=` value of a `WINDOW_GATE dispatch` line; nil for `.none`, which reads nothing
  /// and logs nothing.
  static func gateLogKind(_ target: PasteTargetWindow) -> String? {
    switch target {
    case .none: return nil
    case .window: return "field_window"
    case .unreadable: return "field_window_unreadable"
    case .recordedWindow: return "recorded_window"
    case .startFieldWindow: return "field_window_recorded"
    }
  }

  private func emitTierFailureBreadcrumb(stage: String, reason: String, bundleId: String) {
    SentryBreadcrumb.add(
      stage: "paste",
      message: "paste.tier_failed: \(stage)",
      level: .info,
      data: [
        "tier": stage,
        "reason": reason,
        "target_bundle_id": bundleId,
      ]
    )
  }

  /// #2705 Phase 2: per-call timing for the exact operations #2633 found
  /// unbounded. Deliberately a plain local debug-log line, not a Sentry
  /// breadcrumb or telemetry event — the goal is something readable with
  /// `tail -f ~/Library/Logs/EnviousWispr/app.log \| grep PasteTiming` while
  /// reproducing the freeze on purpose, not a fleet-wide signal.
  ///
  /// Three cloud-review rounds on PR #2716 found the same root property
  /// missing three different ways: (1) a completion-only line is silent for
  /// a call that never returns; (2) a plain `Task { }` inherits this
  /// `@MainActor` method's isolation and only queues behind the very
  /// blocking call it's meant to precede; (3) two independently-scheduled
  /// `Task.detached` jobs (start and completion) have no guaranteed arrival
  /// order at `AppLogger`, so a fast call can print its completion before
  /// its own start line. All three are the same class: nothing about
  /// WHEN or IN WHAT ORDER these lines physically get written can be
  /// trusted, because they are best-effort diagnostic writes racing a path
  /// this whole feature exists to observe without slowing down.
  ///
  /// The fix that closes the class rather than patching the next instance
  /// of it: stop depending on write order or wall-clock write time
  /// entirely. `startedAt` is captured SYNCHRONOUSLY, in true program
  /// order, on the caller's own thread, before either log call is ever
  /// scheduled — and it is embedded in BOTH the start and completion line.
  /// A reader sorts or greps on `started_at` to recover true order and to
  /// pair a start with its completion, regardless of which task actually
  /// wins the race to reach `AppLogger` first. `Task.detached` (not a plain
  /// `Task { }`) still matters for the start line specifically, so it has
  /// a chance to begin running before a synchronous blocking call starves
  /// it — but nothing about correctness depends on it succeeding.
  private func logPasteTimingStart(step: String, startedAt: Double, bundleId: String) {
    Task.detached {
      await AppLogger.shared.log(
        "step=\(step) started_at=\(String(format: "%.6f", startedAt)) start bundle_id=\(bundleId)",
        level: .info, category: "PasteTiming")
    }
  }

  /// See `logPasteTimingStart` above for why `startedAt` (not just the
  /// derived `elapsedMs`) is embedded here too — it is the join key and
  /// sort key that makes physical write order irrelevant.
  private func logPasteTiming(
    step: String, startedAt: Double, elapsedMs: Double, outcome: String, bundleId: String
  ) {
    Task.detached {
      await AppLogger.shared.log(
        "step=\(step) started_at=\(String(format: "%.6f", startedAt)) "
          + "elapsed_ms=\(String(format: "%.1f", elapsedMs)) outcome=\(outcome) "
          + "bundle_id=\(bundleId)",
        level: .info, category: "PasteTiming")
    }
  }
}

extension PasteFocusClassification {
  /// Stable string label for Sentry tags.
  fileprivate var telemetryLabel: String {
    switch self {
    case .textField: return "text_field"
    case .missing: return "missing"
    case .nonText: return "non_text"
    case .remoteSession: return "remote_session"
    }
  }
}
