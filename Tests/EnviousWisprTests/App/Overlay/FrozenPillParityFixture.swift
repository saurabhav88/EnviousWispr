import CoreGraphics
import Foundation

// The frozen parity oracle for the #2375 Phase 3 catalog migration (chunk C0).
//
// **Every value here was RUN, not read.** A characterization pass drove each
// request through the shipped reducer at `main` `da103706` and printed what it
// observed; these rows are that output transcribed. The distinction is the whole
// point of the chunk: the values Phase 3 must preserve do not come from one
// owner today — the definition fields come from `OverlayReducer` and both
// recording geometries come from the director's own substitution — so no single
// file can be read to produce "the base revision's answer".
//
// **THE SCHEMA IS DELIBERATELY RENAME-NEUTRAL and must stay that way.** It names
// none of C0's forbidden MIGRATION types anywhere, including in comments — a
// narrower claim than "no production type", which this comment used to make and
// which its own line 10 falsifies. Kinds and severities are
// Strings, widths and expiries are fixture-local enums, and the recording rows
// key on a fixture-local capability.
//
// The reason comments count: C1b's proof is that the renamed type's occurrence
// population is exactly the count measured before the work began, and that count
// comes from a plain text search — which cannot tell a comment from code. A
// mention here would enlarge the population silently, so the oracle would break
// the other proof that depends on it. (The test that enforced the forbidden list
// was retired in #3505; keep the rule by review.)
//
// Nothing in this file is derived from any post-refactor implementation. A table
// that reads its expectations from the code under test proves only
// self-consistency.

// MARK: - Fixture-local value types

enum FrozenWidth: Equatable, Sendable {
  case fixed(CGFloat)
  /// The view pins its own width, so the call site's number is discarded.
  case measured
}

enum FrozenExpiry: Equatable, Sendable {
  case untilReplaced
  /// `hover` is what a pointer over the pill does, as a plain word so the oracle
  /// names no production type: "ignore", "restartFull" or "resume(floor: N)".
  case after(seconds: Double, hover: String)
}

struct FrozenAnnouncement: Equatable, Sendable {
  let text: String
  let isHighPriority: Bool
}

/// The notice fields, as Strings so the schema names no production enum.
struct FrozenNotice: Equatable, Sendable {
  let kind: String
  let text: String
  let secondary: String?
  let severity: String
  let isMultiline: Bool
  let actionLabel: String?
  let actionCase: String?
}

struct FrozenRow: Equatable, Sendable {
  let label: String
  /// False for `hidden`, which produces no definition and still announces.
  let hasDefinition: Bool
  /// `notice` for a notice-backed pill; otherwise the content's own tag.
  let contentTag: String
  let notice: FrozenNotice?
  let width: FrozenWidth?
  let fixedHeight: CGFloat?
  let expiry: FrozenExpiry?
  let announcement: FrozenAnnouncement?
}

/// Which capability state the recording pill was composed under. **A capability,
/// never a design** — these keys describe what the base revision could observe,
/// and the base revision has no notion of a user-chosen design.
enum FrozenRecordingCapability: String, Sendable {
  case withoutWords
  case withWords
}

struct FrozenRecordingRow: Equatable, Sendable {
  let capability: FrozenRecordingCapability
  /// What the director actually sizes the window to, which is NOT what the
  /// reducer returns for the with-words case.
  let effectiveWidth: CGFloat
  let fixedHeight: CGFloat?
  /// Captured so the design-versus-capability equivalence is a measured row
  /// rather than an argument.
  ///
  /// **The NAME is base-revision vocabulary and is deliberately not renamed**: it
  /// records what the base revision observed, and editing a frozen capture to
  /// match today's names destroys the evidence it exists to be. What it means is
  /// the CAPABILITY — whether that pill showed words as you speak — which is a
  /// question the shipped code still answers, under a different name. #2376 C2
  /// deleted the leaf parameter this shares a spelling with, so no leaf receives
  /// a boolean any more; this row is unaffected because it never described a leaf.
  ///
  /// **Deliberately naming no current type**, because `fixtureIsRenameNeutral`
  /// forbids it: an oracle that cites the code under test is tied to it, and this
  /// file's whole value is being independent of it.
  let usesPreviewLayout: Bool
}

// MARK: - The frozen rows

enum FrozenPillParity {

  /// Definition parity for every request, keyed by label.
  ///
  /// Eighteen canonical request rows — the sixteen pipeline intents plus the two
  /// feature routes — and the two route-dependent outcomes of
  /// `reduceAccessibilityNotice`. **The eighteen already include BOTH Bluetooth
  /// routes**, which is what makes the duplicate observable; an earlier draft of
  /// this comment counted that second route again and described 21 rows against
  /// a table of 20.
  static let rows: [FrozenRow] = [
    // **Captured from a RECORDING, not from a fresh reducer.** A fresh reducer
    // already sits at `hidden`, so the dedup guard makes the request a no-op and
    // it announces nothing. That is a true measurement of the wrong transition.
    // The observed dictation-ending transition is recording -> hidden.
    //
    // Deliberately NOT claiming that production never sends hidden from an idle
    // state. The capture establishes which transition matters here, and says
    // nothing about which requests production can emit.
    //
    // Only this row is affected: every other intent differs from a fresh
    // reducer's starting intent, so each of them is new and announces normally.
    //
    // The same transition also cancels the armed expiry and emits
    // `recordingStateChanged(false)`, which is how Live Preview learns the
    // dictation ended. Those observations are OUTSIDE this fixture's
    // definition-parity schema and are recorded here purely as capture
    // provenance — so the next reader knows this row is a slice of a larger
    // observation. This comment does NOT claim another table asserts them.
    FrozenRow(
      label: "hidden", hasDefinition: false, contentTag: "none", notice: nil,
      width: nil, fixedHeight: nil, expiry: nil,
      announcement: FrozenAnnouncement(text: "Recording complete", isHighPriority: false)),

    FrozenRow(
      label: "recording", hasDefinition: true, contentTag: "recording", notice: nil,
      width: .fixed(185), fixedHeight: nil, expiry: .untilReplaced,
      announcement: FrozenAnnouncement(text: "Recording started", isHighPriority: true)),

    FrozenRow(
      label: "processing.transcribing", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "processing", text: "Transcribing...", secondary: nil, severity: "neutral",
        isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .measured, fixedHeight: nil, expiry: .untilReplaced,
      announcement: FrozenAnnouncement(text: "Processing transcription", isHighPriority: false)),

    // #5636: new pill, no shipped original. It must stay until the next pill replaces it.
    FrozenRow(
      label: "processing.loadingModel", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "warmingUp", text: "Transcribing in a moment…", secondary: "Whisper is warming up",
        severity: "neutral", isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil, expiry: .untilReplaced,
      announcement: FrozenAnnouncement(
        text: "Transcribing in a moment. Whisper is warming up.", isHighPriority: false)),

    FrozenRow(
      label: "clipboardFallback", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "processing", text: "Copied. Press ⌘V to paste", secondary: nil,
        severity: "neutral", isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .measured, fixedHeight: nil,
      expiry: .after(seconds: 2.5, hover: "ignore"),
      announcement: FrozenAnnouncement(text: "Text copied to clipboard", isHighPriority: true)),

    FrozenRow(
      label: "accessibilityToast", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "accessibilityToast", text: "Auto-paste needs Accessibility", secondary: nil,
        severity: "neutral", isMultiline: true, actionLabel: "Grant",
        actionCase: "grantAccessibility"),
      width: .fixed(300), fixedHeight: nil,  // #3912: content height
      expiry: .after(seconds: 6, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Accessibility permission needed for auto-paste", isHighPriority: true)),

    // Notice and announcement text re-frozen 2026-10-04 (#3438): the founder approved
    // replacing "Polish failed. Using raw text." with "Pasted without AI polish.", a
    // deliberate copy change, so the oracle carries the new sentence. Every other value in
    // this row is the original capture.
    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height. Every other value is the capture.
    FrozenRow(
      label: "warning.polishFailed", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "notification", text: "Pasted without AI polish.", secondary: nil,
        severity: "warning", isMultiline: true, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 2.5, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Warning: Pasted without AI polish.", isHighPriority: false)),

    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height. Every other value is the capture.
    FrozenRow(
      label: "error.asrFailed", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "notification", text: "Transcription error. Try again.", secondary: nil,
        severity: "error", isMultiline: true, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 3, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Error: Transcription error. Try again.", isHighPriority: true)),

    // The ONLY content-sized notification: `fitToContent:` is passed
    // `style.isMultiline`, and advisory is the one style where that is true.
    FrozenRow(
      label: "advisory.zeroSignal", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "notification",
        text:
          "Audio isn't capturing. Your lid may be closed, your headset muted, or there may be a hardware issue. Please check your microphone settings.",
        secondary: nil, severity: "advisory", isMultiline: true, actionLabel: nil,
        actionCase: nil),
      width: .fixed(360), fixedHeight: nil,
      expiry: .after(seconds: 8, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text:
          "Audio isn't capturing. Your lid may be closed, your headset muted, or there may be a hardware issue. Please check your microphone settings.",
        isHighPriority: true)),

    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height. Every other value is the capture.
    FrozenRow(
      label: "interruption.deviceRemoved", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "notification", text: "Microphone disconnected.", secondary: nil,
        severity: "distress", isMultiline: true, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 2, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Interruption: Microphone disconnected.", isHighPriority: true)),

    // #3912 re-froze this row's height (founder-approved wrap design, 2026-10-17): the chip
    // keeps its 340 width and takes its height from the sentence.
    FrozenRow(
      label: "passiveChip", hasDefinition: true, contentTag: "languageChip", notice: nil,
      width: .fixed(340), fixedHeight: nil,
      expiry: .after(seconds: 6, hover: "restartFull"),
      announcement: FrozenAnnouncement(text: "Detected Spanish", isHighPriority: false)),

    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height.
    // #4992 removed "after a restart" from the captured subtitle so idle warm-up is accurate.
    FrozenRow(
      label: "cachingModel", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "warmingUp", text: "Getting dictation ready…",
        secondary: "Parakeet is warming up", severity: "neutral",
        isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 2, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Getting dictation ready, one moment", isHighPriority: false)),

    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height. Every other value is the capture.
    FrozenRow(
      label: "engineReady", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "ready", text: "Ready — press to dictate", secondary: nil, severity: "neutral",
        isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 1.5, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Dictation ready. Press to start.", isHighPriority: true)),

    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height. Every other value is the capture.
    FrozenRow(
      label: "recoveringLastRecording", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "recovery", text: "Recovering your last recording…",
        secondary: "Anything saved lands in History", severity: "neutral", isMultiline: true,
        actionLabel: "Discard", actionCase: "discardRecovery"),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 6, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Recovering your last recording. Press Discard to skip.", isHighPriority: true)),

    // `ready`, NOT `notification`: routing a success through the notification
    // leaf would paint it as a warning, which is the mis-kind this mapping
    // exists to stop.
    // #3912 re-froze this row's box (founder-approved wrap design, 2026-10-17): it wraps at
    // the 320-point message width with a content height. Every other value is the capture.
    FrozenRow(
      label: "recoverySucceeded", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "ready", text: "Recovered your last recording", secondary: "Saved to History",
        severity: "neutral", isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .fixed(320), fixedHeight: nil,
      expiry: .after(seconds: 3, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Recovered your last recording. Saved to History.", isHighPriority: true)),

    // THE DUPLICATE, both routes. These two rows are byte-identical in the base
    // revision, which is the measured form of the defect: they agree today and
    // nothing holds them to it.
    FrozenRow(
      label: "bluetoothAwareness.pipelineRoute", hasDefinition: true,
      contentTag: "bluetoothAwareness", notice: nil,
      width: .fixed(320), fixedHeight: nil, expiry: .untilReplaced,
      announcement: FrozenAnnouncement(
        text:
          "Bluetooth microphone detected. Wait a moment before speaking on a cold start. Its choices are also in the EnviousWispr menu bar menu.",
        isHighPriority: false)),

    FrozenRow(
      label: "bluetoothAwareness.featureRoute", hasDefinition: true,
      contentTag: "bluetoothAwareness", notice: nil,
      width: .fixed(320), fixedHeight: nil, expiry: .untilReplaced,
      announcement: FrozenAnnouncement(
        text:
          "Bluetooth microphone detected. Wait a moment before speaking on a cold start. Its choices are also in the EnviousWispr menu bar menu.",
        isHighPriority: false)),

    // Announcement text re-frozen 2026-09-11 (#2807): the founder renamed the cancelled
    // thing from "Transcript" to "Dictation", a deliberate copy change, so the oracle
    // carries the new sentence. Every other value in this row is the `da103706` capture.
    FrozenRow(
      label: "escapeRecovery", hasDefinition: true, contentTag: "escapeRecovery", notice: nil,
      width: .measured, fixedHeight: nil,
      expiry: .after(seconds: 3, hover: "restartFull"),
      announcement: FrozenAnnouncement(
        text: "Dictation cancelled. Press Undo to get it back, or find it in History.",
        isHighPriority: false)),

    // The one presentation with no matching intent, so the shipped announcement
    // switch has no arm for it. `nil` is asserted rather than the row omitted.
    FrozenRow(
      label: "importStatus.featureRoute", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "importStatus", text: "Imported 12 words", secondary: nil, severity: "neutral",
        isMultiline: true, actionLabel: nil, actionCase: nil),
      width: .measured, fixedHeight: nil,
      expiry: .after(seconds: 3, hover: "ignore"),
      announcement: nil),

    // The accessibility path's two outcomes. The refused case draws the CLIPBOARD definition
    // and speaks the pill's own sentence (#2321, founder 2026-10-04); it used to retain the
    // ACCESSIBILITY announcement, so VoiceOver said something different from the screen.
    FrozenRow(
      label: "accessibilityNotice.toastRefused", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "processing", text: "Copied. Press ⌘V to paste", secondary: nil,
        severity: "neutral", isMultiline: false, actionLabel: nil, actionCase: nil),
      width: .measured, fixedHeight: nil,
      expiry: .after(seconds: 2.5, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Copied. Press ⌘V to paste", isHighPriority: true)),

    FrozenRow(
      label: "accessibilityNotice.toastShown", hasDefinition: true, contentTag: "notice",
      notice: FrozenNotice(
        kind: "accessibilityToast", text: "Auto-paste needs Accessibility", secondary: nil,
        severity: "neutral", isMultiline: true, actionLabel: "Grant",
        actionCase: "grantAccessibility"),
      width: .fixed(300), fixedHeight: nil,  // #3912: content height
      expiry: .after(seconds: 6, hover: "ignore"),
      announcement: FrozenAnnouncement(
        text: "Accessibility permission needed for auto-paste", isHighPriority: true)),
  ]

  /// The two recording geometries the DIRECTOR substitutes.
  ///
  /// **Compare `withWords.effectiveWidth` (400) against the `recording` row's
  /// `width` (185) above: that is the dead-literal defect, measured rather than
  /// argued.** The reducer's 185 is the without-words answer and is discarded for
  /// the with-words case. Neither reserves a height since #4841.
  static let recordingRows: [FrozenRecordingRow] = [
    FrozenRecordingRow(
      capability: .withoutWords, effectiveWidth: 185, fixedHeight: nil,
      usesPreviewLayout: false),
    FrozenRecordingRow(
      capability: .withWords, effectiveWidth: 400, fixedHeight: nil,
      usesPreviewLayout: true),
  ]
}
