import AppKit
@preconcurrency import ApplicationServices
import EnviousWisprCore
import Foundation

// MARK: - Pasted-region observation (#996 §3.1 steps 2–4)
//
// The Services owner of "what happened to the text we just pasted". It does
// three bounded things and nothing else: CAPTURE the focused element and the
// pasted text's position inside it, OBSERVE that element for changes through
// an `AXObserver` plus a slow poll, and REPORT the current anchored region or a
// closed end reason. Token alignment, judging, proposal creation and the
// per-paste lifecycle (generations, two bursts, the stop-on-next-dictation
// rule) live in the App watcher (chunk 5e); nothing here decides whether an
// edit is a correction.
//
// Every Accessibility call goes through `PastedRegionAXOperations`, and every
// timer through `PastedRegionScheduling`, so the whole state machine runs under
// test with fakes: anchors, limits, the failure policy, cancellation and stale
// callbacks are all provable without a live element. What the fakes cannot
// prove (real notification delivery, focused-element behaviour in real apps,
// the Electron opt-in) is Live UAT in chunk 5h.

// MARK: - Contracts

/// The closed end-reason vocabulary (plan §3.1 step 4). Raw values are the
/// telemetry enum for `custom_words.learn_observation_ended.reason`, so a new
/// case is a schema change and gets a knowledge row.
///
/// The observer itself can end with every reason EXCEPT `settled` and
/// `nextDictationStarted`: settling is a non-terminal event here (the watcher
/// decides when a settled burst ends the watch), and the next dictation is a
/// pipeline fact the watcher observes.
package enum PastedRegionEndReason: String, Sendable, Equatable, CaseIterable {
  case settled
  case textboxEmptied = "textbox_emptied"
  case regionRemoved = "region_removed"
  case dictatedTextNotFound = "dictated_text_not_found"
  case anchorAmbiguous = "anchor_ambiguous"
  case focusChanged = "focus_changed"
  /// The watched box went away: its destroyed notification, or (#3368) a read that found its
  /// handle invalid while focus sat on a new box without the text (`replacedBoxRole`).
  case elementDestroyed = "element_destroyed"
  case nextDictationStarted = "next_dictation_started"
  case editDistanceExceeded = "edit_distance_exceeded"
  case ceilingElapsed = "ceiling_elapsed"
  case captureUnsupported = "capture_unsupported"
  case permissionLost = "permission_lost"
  case appTerminated = "app_terminated"

  /// #996 (Wispr Flow parity, baseline 2026-09-20): whether an edit that was
  /// seen but had not yet sat quiet for `settleMs` is FLUSHED as one last
  /// `.settled` before this end. The flushed region is always the last GOOD
  /// read: bounded, located, inside the edit-distance limit. What differs per
  /// reason is whether the field is still telling us anything:
  /// - true for the ends a person causes by moving on from a fix they just
  ///   typed: the box emptied because the message was sent (Flow's dominant
  ///   stop reason, 79% of its rows), focus moved, the field went away, the
  ///   app quit, the ceiling ran out; and for the ends where the CURRENT read
  ///   no longer resembles the paste (region gone, anchors doubled, distance
  ///   exceeded). A chat composer that was just sent reads as its placeholder
  ///   text, not as empty (Discord, app matrix 2026-09-20), so a send can
  ///   arrive as `regionRemoved` or `editDistanceExceeded` as well as
  ///   `textboxEmptied`; the fix typed a moment before is the same fix.
  /// - false when the field could not be read at all (`captureUnsupported`
  ///   after repeated failures, `permissionLost`): the host is wedged or the
  ///   permission is gone, and nothing about it should be acted on. ONE
  ///   exception, decided by the observer rather than by the reason: a box
  ///   that stopped answering AFTER a good read saw the fix is a send that
  ///   arrived as three failed reads (WhatsApp 2026-09-21: fix typed, Return
  ///   pressed, the old composer element answered nothing three times; the
  ///   fix was seen and then dropped). The observer flushes that last good
  ///   read through `end(_:lostBoxFlush:)` when every failure in the run was
  ///   a read of the box itself (not `unstable`, not a failed focus query)
  ///   and the fix is at least `flushMinQuietMs` old, the partial-word guard.
  /// `nextDictationStarted` is a send-shaped end the WATCHER asks for
  /// (`finish(_:)`): Wispr Flow's second stop signal after the emptied box;
  /// a fix typed before the next recording is the same fix (Codex r30).
  /// `settled` and `dictatedTextNotFound` are not observer ends (see above).
  /// A young pending edit is withheld only when FOCUS moved: that is the
  /// measured partial-word path (a poll catches "S" mid-word and an app
  /// switch follows at once). The age is measured from the READ that saw the
  /// change, not from the keystroke, so on a poll-backed host a send 900 ms
  /// after the fix can look 150 ms old; send-shaped ends (emptied, removed,
  /// replaced, destroyed, quit, ceiling) therefore flush the last good read
  /// at any age (Codex round 6).
  package var minimumPendingEditAgeMs: Int {
    self == .focusChanged ? PastedRegionTiming.flushMinQuietMs : 0
  }

  /// The evidence a flushed pending edit carries (#3101); nil for the ends
  /// that never flush. Exhaustive on purpose: a new end reason must choose.
  package var pendingEvidence: SettleEvidence? {
    switch self {
    case .textboxEmptied, .elementDestroyed, .appTerminated, .regionRemoved, .anchorAmbiguous,
      .editDistanceExceeded, .nextDictationStarted:
      return .strong
    case .focusChanged, .ceilingElapsed:
      return .weak
    case .settled, .dictatedTextNotFound, .captureUnsupported, .permissionLost:
      return nil
    }
  }

  package var flushesPendingEdit: Bool {
    switch self {
    case .textboxEmptied, .focusChanged, .elementDestroyed, .appTerminated, .regionRemoved,
      .anchorAmbiguous, .editDistanceExceeded, .ceilingElapsed, .nextDictationStarted:
      return true
    case .settled, .dictatedTextNotFound, .captureUnsupported, .permissionLost:
      return false
    }
  }
}

/// One timing and bounds contract for the whole capture path. Values from the
/// plan (§3.1 steps 2–4, §3a `settleMs`); a reader of any consumer finds the
/// number here and nowhere else.
package enum PastedRegionTiming {
  /// Quiet time after the last change before a snapshot counts as settled.
  /// Plan §3a: from Wispr Flow's `next_dictation_started` rows; revisit only
  /// with at least 30 measured bursts.
  package static let settleMs = 1500
  /// The poll that backs (or replaces) `AXObserver` delivery while identity holds.
  package static let pollMs = 750
  /// The least a pending edit must have sat, as READ, before a `focusChanged`
  /// end may flush it (`PastedRegionEndReason.minimumPendingEditAgeMs`). A
  /// poll that lands MID-WORD followed at once by a focus change (VS Code's
  /// suggest popup while typing "Saurabh": the flushed region read "S", app
  /// matrix 2026-09-20; the popup itself is now tolerated by `focusGraceMs`,
  /// an app switch is not) is younger than this; a person leaving the field
  /// after finishing a word is not. Send-shaped ends are not gated.
  package static let flushMinQuietMs = 500
  /// How long the focused element may differ from the watched one, inside the
  /// same application, before the watch ends as `focusChanged`. An editor's
  /// autocomplete popup (VS Code's suggest widget, measured 2026-09-20 while
  /// "Saurabh" was typed) takes accessibility focus after the first letter and
  /// gives it back on the next keystroke; ending there loses every fix typed
  /// in such an editor. The watched element's value stays readable meanwhile,
  /// so observation continues and only a focus that STAYS away ends the
  /// watch. One settle interval: a person who left the field for good has
  /// long stopped editing it by then. A different frontmost application still
  /// ends at once.
  package static let focusGraceMs = 1500
  /// Cursor-aware settling (founder UAT 2026-09-21, Codex r30): a quiet
  /// interval is permission to CHECK whether editing finished, not proof
  /// that it did. When the settle timer fires with the caret still inside or
  /// immediately after the changed span, the interval is re-armed; this is
  /// the absolute bound, measured from the first deferral of a change
  /// revision, after which the latest good region settles regardless. A new
  /// revision starts a new bound; the ceiling below still wins.
  package static let caretCapMs = 10_000
  /// #3368: while the watched box answers `invalidUIElement` and focus sits on a non-text element
  /// of the same window (a composer being rebuilt), the read is not counted as a failure; the box
  /// is checked again after this long, at most `boxTransitionChecks` times per watch, then reads
  /// count as before. Measured in Codex 2026-10-20: focus reached the new composer 100 to 150 ms
  /// after a send, while all three counted reads could land before it (3 of 5 sends in a chat).
  package static let boxTransitionRecheckMs = 250
  package static let boxTransitionChecks = 4
  /// Wall-clock ceiling from paste; observation never outlives it.
  package static let ceilingMs = 60_000
  /// #3106 PR A, the arrival session. The landing decision is published at the first new
  /// occurrence, or at this deadline from dispatch when none was seen. Measured 2026-09-23 on this
  /// M4 Pro (#3106 comments 5798082590, 5798253620): 46/46 Cmd+V and 13/14 AX-menu pastes were
  /// first observed at 0.2-120 ms; the one miss was a real miss. A trial value: the late-hit shadow
  /// below measures whether any real paste arrives after it.
  package static let landingDeadlineMs = 300
  /// The session's poll backstop between notification wakeups. A requested cadence: one read can
  /// take longer, and only one read runs at a time.
  package static let arrivalPollMs = 25
  /// How long a potential eligible miss keeps being read after its decision, to catch a late hit.
  /// Also #996's capture opportunity, counted from its own first request. Moved here with its
  /// reason from the watcher's retry loop (#3106 PR A):
  ///
  /// Capture grace (#996, app matrix 2026-09-20): a key-event paste (Tier 2 Cmd+V into Slack,
  /// Word, Chrome) lands AFTER the completion event fires, so the first read of the focused field
  /// can still show the pre-paste text (Slack and Word: `dictated_text_not_found` 25 ms after the
  /// paste, the text present a second later). The capture was retried until
  /// `dictated_text_not_found` or `no_focused_element` was final. 10 × 150 ms = 1.5 s: the Tier 2b
  /// MENU paste (an AppleScript click on Edit › Paste, Slack when the key event is refused) lands
  /// later than the key event and missed a 0.9 s grace twice on 2026-09-20; 1.5 s is also the
  /// settle interval, so a person who starts fixing inside it is caught by the first poll after
  /// capture. (#3106, 2026-09-23: a 5 ms probe saw Cmd+V and AX-menu pastes in Slack and Word
  /// within 11-75 ms; the grace is kept for #996 until its app matrix is re-run on this reader.)
  package static let arrivalShadowMs = 1500
  /// Values longer than this are never read into memory as evidence.
  package static let maxValueUTF16 = 20_000
  /// Context kept either side of the pasted text to re-find the region.
  package static let anchorUTF16 = 64
  /// A region that moved further than this fraction of the pasted length from
  /// the pasted text is a rewrite, not an edit (`editDistanceExceeded`).
  package static let editDistanceLimitFraction = 0.5
  /// The budget never drops below this many UTF-16 units: a one-word paste
  /// ("Zorab", limit 2 by the fraction alone) must still admit its full
  /// replacement ("Saurabh", distance 4); a rewrite of a short paste is the
  /// judge's to refuse. Cloud review of PR #3054.
  package static let editDistanceLimitFloor = 12
  /// The banded distance visits `PastedRegionLocator.bandedDistanceCells`
  /// cells; above this budget the check is INCONCLUSIVE and the watch ends as
  /// `captureUnsupported` (a processing limit), never "within budget".
  /// 16M cells is a same-length region of about 4,000 pasted units at the 50%
  /// band, measured at 144 ms in Release on an M4 Pro (2026-09-26).
  package static let editDistanceCellBudget = 16_000_000
  /// The cell budget for `edit_budget_ratio`, a telemetry number computed on
  /// the main actor right after a distance check that may already have spent
  /// `editDistanceCellBudget`. Measured 2026-09-26 (Release, M4 Pro): 16M cells
  /// took 144 ms and 6.25M took 55 ms, so a quarter of the check's budget
  /// (about 36 ms) covers same-length rewrites up to 2,000 pasted units and
  /// omits the ratio past that.
  package static let editBudgetRatioCellBudget = 4_000_000
  /// Consecutive failed or non-text reads before observation ends as
  /// `captureUnsupported`. Three polls is about two seconds: long enough to ride
  /// out a busy provider, short enough that a field that never answers does not
  /// hold a watch open to the ceiling.
  package static let maxConsecutiveReadFailures = 3
}

/// Up to `anchorUTF16` units of text either side of the pasted text, taken at
/// capture. Never split inside a Unicode scalar: a window that would cut a
/// surrogate pair is shortened by one unit.
package struct PastedRegionAnchors: Sendable, Equatable {
  package let before: String
  package let after: String

  package init(before: String, after: String) {
    self.before = before
    self.after = after
  }
}

/// A text change the observer saw, or the settled form of the last one.
package enum PastedRegionEvent: Sendable, Equatable {
  /// The anchored region now reads `region` (differs from the last report).
  case changed(region: String)
  /// `settleMs` passed with no further change since the last `changed`, or a
  /// pending edit was flushed by an end. Non-terminal: observation continues
  /// until an end reason. `evidence` is how strongly the observer knows the
  /// edit is FINISHED (#3101); it defaults to `.weak`, the safe direction.
  case settled(region: String, evidence: SettleEvidence = .weak)
  /// Observation is over; no further events are delivered.
  case ended(PastedRegionEndReason)
}

/// How strongly the observer knows a settled edit is finished (#3101). A
/// half-finished retype and a finished fix followed by an app switch look the
/// same to the observer (caret at the word, then focus leaves), so no route is
/// removed: weak evidence makes the watcher demand a higher judge score
/// (`ObservedCorrectionWatcher.weakEvidenceThreshold`). The app matrix of
/// 2026-09-30 found a quick app switch after a finished fix is taught only by
/// the focus-change flush in TextEdit, Chrome, Discord, Word and Obsidian.
package enum SettleEvidence: String, Sendable, Equatable {
  /// The caret left the edit, or a send-shaped end (the box emptied or was
  /// replaced, the element or app went away, the next dictation started).
  case strong
  /// Time or focus only: the caret cap, an unusable caret range, a focus
  /// change, the ceiling, or a lost box (three failed reads, not a proven send).
  case weak
}

/// Why `capture` did not start a watch although nothing was wrong with the
/// pasted text: these are §3.2 gate skips, not observation end reasons.
package enum PastedRegionCaptureSkip: String, Sendable, Equatable, CaseIterable {
  case secureField = "secure_field"
  case noFocusedElement = "no_focused_element"
  /// The destination process is not the active application.
  case destinationMismatch = "destination_mismatch"
}

package enum PastedRegionCaptureOutcome: Equatable {
  case captured(PastedRegionTarget)
  case skipped(PastedRegionCaptureSkip)
  /// Nothing to observe: the value could not be read, was too long, did not
  /// contain the pasted text exactly once. Reported with the end reason the
  /// watcher records for the paste.
  case ended(PastedRegionEndReason)

  package static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.captured(let a), .captured(let b)): return a == b
    case (.skipped(let a), .skipped(let b)): return a == b
    case (.ended(let a), .ended(let b)): return a == b
    default: return false
    }
  }
}

/// One bounded attempt to see the pasted text in the destination's focused field (#3106 PR A):
/// every cause kept apart, for the arrival session that retries it. Holds Accessibility handles,
/// so it stays on the main actor and is never `Sendable`.
package enum PastedRegionArrivalAttempt {
  /// A complete, stable read of a readable field, with every occurrence of the pasted text in it
  /// (or why the count could not finish).
  case readable(PastedRegionReadableField)
  /// The value changed between reads: not yet stable, never a stable absence.
  case unstable(element: AXUIElement, reader: PastedRegionTextReader)
  /// The application answered that nothing is focused.
  case noFocus
  /// Secure, or a subrole that could not be read (fail closed): never read.
  case secureField
  /// The destination process is not the active application.
  case destinationMismatch
  case unsupported(PastedRegionUnsupportedRead)
  /// The focus query or the text read failed with this error.
  case queryFailed(AXError)
  case permissionLost
  case appTerminated
}

/// Why a field could not be read at all (never "the text is absent").
package enum PastedRegionUnsupportedRead: Sendable, Equatable {
  /// A messaging timeout could not be installed, so any read would be unbounded.
  case timeoutNotInstalled
  /// Neither reader answered with text.
  case absent
  case notText
  /// Over `PastedRegionTiming.maxValueUTF16`.
  case tooLong
}

/// The readable field an arrival attempt saw.
package struct PastedRegionReadableField {
  package let application: AXUIElement
  package let element: AXUIElement
  package let reader: PastedRegionTextReader
  package let value: String
  /// Whether the application advertises `AXManualAccessibility`; nil when that could not be read.
  package let manualAccessibility: Bool?
  package let occurrences: PastedRegionLocator.Occurrences
}

/// Everything a watch needs, fixed at capture.
package struct PastedRegionTarget: Equatable {
  package let pid: pid_t
  package let application: AXUIElement
  package let element: AXUIElement
  package let pastedText: String
  /// The value's own units for the located paste, `[start, end)` as read: the
  /// same text as `pastedText` except where the host renders it differently
  /// (a terminal wraps a long line into rows with a newline and a gutter,
  /// #996 Ghostty follow-up; a contenteditable stores a no-break space). The
  /// observer compares later reads against THIS, so a host's rendering never
  /// counts as an edit; the watcher aligns edits against `pastedText`, whose
  /// whitespace tokenizer sees the two alike.
  package let renderedText: String
  package let anchors: PastedRegionAnchors
  /// Whether the application advertised `AXManualAccessibility` (an
  /// Electron/Chromium host). Telemetry `app_class` evidence for the watcher;
  /// never a bundle id.
  package let isManualAccessibilityHost: Bool
  /// When the paste landed, in the scheduler's clock; the 60 s ceiling is
  /// measured from here.
  package let pastedAtMs: Int
  /// The reader that produced the captured value; every read of the watch
  /// uses the same one (#3073).
  package let reader: PastedRegionTextReader

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.pid == rhs.pid && CFEqual(lhs.application, rhs.application)
      && CFEqual(lhs.element, rhs.element) && lhs.pastedText == rhs.pastedText
      && lhs.renderedText == rhs.renderedText && lhs.anchors == rhs.anchors
      && lhs.isManualAccessibilityHost == rhs.isManualAccessibilityHost
      && lhs.pastedAtMs == rhs.pastedAtMs && lhs.reader == rhs.reader
  }
}

/// The observer the App watcher drives: edit observation only (#3106 PR A moved capture to the
/// paste's arrival session). `stop()` is idempotent and every callback queued before it produces
/// nothing afterwards.
@MainActor
package protocol PastedRegionObserving: AnyObject {
  func start(
    _ target: PastedRegionTarget, onEvent: @escaping @MainActor (PastedRegionEvent) -> Void)
  func stop()
  /// End the watch for a reason the WATCHER knows first (a new dictation),
  /// flushing a pending edit the way the observer's own send-shaped ends do,
  /// then delivering `.ended(reason)`. No-op when nothing is observed.
  func finish(_ reason: PastedRegionEndReason)
  var isObserving: Bool { get }
  /// #3105: counts that describe WHY the last watch lost the text (which
  /// landmark, how many hits, the field's shape, or how far past the rewrite budget), for
  /// `regionRemoved`, `anchorAmbiguous` and `editDistanceExceeded` ends. Nil for
  /// every other end. Never a character of the text.
  var lastEndDetail: PastedRegionEndDetail? { get }
}

/// #3105: the content-free shape of a watch that lost the pasted text. The
/// region fields come from `PastedRegionLocator.AmbiguityReport` (which needle,
/// hits, rows, the needle's shape); the edit field is how many rewrite budgets
/// the edit used. Counts only, safe to send (the privacy boundary
/// is content, `sentry-operations.md` RULE: telemetry-privacy-boundary).
package struct PastedRegionEndDetail: Equatable, Sendable {
  package let region: PastedRegionLocator.AmbiguityReport?
  /// How far past the rewrite budget the edit went: edit distance / budget,
  /// rounded to 0.1 and capped at `PastedRegionLocator.editBudgetRatioCap`
  /// (the cap reads as "at least"). Nil when the exact distance would cost
  /// more than `PastedRegionTiming.editBudgetRatioCellBudget`.
  package let editBudgetRatio: Double?

  package init(region: PastedRegionLocator.AmbiguityReport? = nil, editBudgetRatio: Double? = nil) {
    self.region = region
    self.editBudgetRatio = editBudgetRatio
  }
}

// MARK: - Seams

/// One read of an element's value, typed so a missing attribute, a non-string
/// answer and a failed call stay three different facts.
package enum PastedRegionValueRead: Sendable, Equatable {
  case text(String)
  /// `.noValue` / `.attributeUnsupported`: the element has no text value.
  case absent
  /// The attribute answered with something that is not a string.
  case notText
  case failed(AXError)
  /// The text is longer than `PastedRegionTiming.maxValueUTF16`. Produced by
  /// `PastedRegionObserver.readText` only, never by a primitive read: the
  /// range reader refuses before reading, the value reader after.
  case tooLong
  /// The field changed between the calls composing one range snapshot (the
  /// count read after the text differs from the count read before it): a
  /// paste landing late on a slow host, or a keystroke. Retryable; no
  /// partial text is ever accepted (cloud review of PR #3077).
  case unstable
}

/// One read of `AXNumberOfCharacters` (#3073), typed like the value read.
package enum PastedRegionCountRead: Sendable, Equatable {
  case count(Int)
  /// `.noValue` / `.attributeUnsupported`, or an answer that is not a number.
  case absent
  case failed(AXError)
}

/// How an element's text is read (#3073). Chosen once at capture and kept
/// for every read of that watch: a host answering both attributes could
/// render the same text two ways, and a switch mid-watch would read as an
/// edit.
package enum PastedRegionTextReader: String, Sendable, Equatable {
  /// The whole `AXValue`, the first choice.
  case value
  /// `AXStringForRange(0, AXNumberOfCharacters)`, for editors that expose
  /// text only through the parameterized attribute.
  case range
  /// `AXStringForTextMarkerRange(AXTextMarkerRangeForUIElement(element))`, the element's whole
  /// text through WebKit's text markers (#3863). Chosen only for an `AXWebArea` whose `AXValue`
  /// is a successful EMPTY string: Mail's compose body answers `""` there before and after a
  /// paste, while its markers return the real body (measured 2026-10-19, macOS 27.2). Wispr Flow
  /// and superwhisper read web areas the same way.
  case textMarkers
}

/// A reader may be reused only for the exact field that supplied its before-image (#4426).
package struct PastedRegionReaderPreference {
  package let element: AXUIElement
  package let reader: PastedRegionTextReader

  package init(element: AXUIElement, reader: PastedRegionTextReader) {
    self.element = element
    self.reader = reader
  }
}

/// One read of `AXTextMarkerRangeForUIElement` (#3863). The range is an opaque WebKit value,
/// passed back unchanged to the string read; it is never an `AXValue` range.
package enum PastedRegionMarkerRangeRead {
  case range(CFTypeRef)
  /// The host does not support text markers for this element.
  case absent
  case failed(AXError)
}

/// The focused element of a process. `noFocus` is a distinct case name on
/// purpose: a bare `.none` inside an optional context is `Optional.none`.
package enum PastedRegionFocus {
  case element(AXUIElement)
  case noFocus
  case queryFailed(AXError)
}

/// One read of `AXRole` (#2705 / #5015), preserving AX errors so unreadable roles are not
/// collapsed to confirmed non-`AXWebArea`.
package enum PastedRegionRoleRead: Sendable, Equatable {
  case role(String?)
  case failed(AXError)
}

/// One read of a window attribute (`AXWindow` of an element, `AXFocusedWindow` of an application),
/// typed so an absent attribute, an answer that is not an element and a failed call stay three
/// different facts (#3106).
package enum PastedRegionWindowRead {
  case window(AXUIElement)
  /// `.noValue` / `.attributeUnsupported`: no window to report.
  case absent
  /// The attribute answered with something that is not an `AXUIElement`.
  case notElement
  /// The call failed, including a stale element (`.invalidUIElement`) and `.cannotComplete`.
  case failed(AXError)
}

/// One read of the selected text range, UTF-16 units relative to the element.
package enum PastedRegionSelectedRange: Sendable, Equatable {
  case range(location: Int, length: Int)
  /// Unreadable, not an AXValue range, or the host refuses: the caller falls
  /// back to quiet-only settling.
  case unavailable
}

package enum PastedRegionAXNotification: Sendable, Hashable, CaseIterable {
  case valueChanged
  case focusedElementChanged
  case elementDestroyed
}

/// What one registration asks for and the budget rule that stops it, shared by the live
/// `Registration.make` and the tests' fake (#3141). The fake used to carry its own copy of this
/// loop, so a test "of the budget" passed against the copy while the live loop could be broken.
package enum PastedRegionRegistrationPlan {
  /// The live order: value-changed and destroyed on the element, then focus on the application.
  package static func wanted<Target>(
    element: Target?, application: Target
  ) -> [(Target, PastedRegionAXNotification)] {
    var wanted: [(Target, PastedRegionAXNotification)] = []
    if let element {
      wanted.append((element, .valueChanged))
      wanted.append((element, .elementDestroyed))
    }
    wanted.append((application, .focusedElementChanged))
    return wanted
  }

  /// Asks `admit` before each add and stops at the first refusal, keeping what already
  /// registered. `add` performs one registration and answers whether it succeeded.
  @MainActor
  package static func register<Target>(
    _ wanted: [(Target, PastedRegionAXNotification)],
    admit: (Target) -> Bool,
    add: (Target, PastedRegionAXNotification) -> Bool
  ) -> [(Target, PastedRegionAXNotification)] {
    var registered: [(Target, PastedRegionAXNotification)] = []
    for (target, kind) in wanted {
      guard admit(target) else { break }
      if add(target, kind) { registered.append((target, kind)) }
    }
    return registered
  }
}

@MainActor
package protocol PastedRegionAXRegistration: AnyObject {
  func invalidate()
  /// The notifications that ACTUALLY registered (#3106). A partial registration is still
  /// returned; a caller that needs every notification compares against what it asked for.
  var registeredNotifications: Set<PastedRegionAXNotification> { get }
}

/// #3423: what one system-wide keyboard-focus read said. A failed or refused call (`.unreadable`)
/// is never merged with "the system answered: nothing is focused" (`.noElement`), and an element
/// whose owner pid could not be read is kept (`.ownerUnreadable`), never discarded.
package enum KeyboardFocusRead {
  case focused(element: AXUIElement, ownerPID: pid_t)
  case noElement
  case ownerUnreadable(element: AXUIElement)
  case unreadable
}

/// #3423: whether a destination application is where keyboard input goes now.
package enum DestinationActivity: Equatable, Sendable {
  /// The destination is the front application: today's answer, decided with no focus read.
  case frontApp
  /// The destination is not front but owns the system keyboard focus (a non-activating launcher
  /// panel). `elementConfirmed`: the focused element is the captured field itself.
  case focusOwner(elementConfirmed: Bool)
  /// Neither, or the focus could not be read: exactly today's front-only refusal.
  case notActive
}

/// #3423: `.frontOnly` never reads the keyboard focus (the activation poll); `.full` may, once.
package enum DestinationActivityMode: Sendable {
  case full
  case frontOnly
}

/// #3423: compared before and after a landing watch; a different token is an app switch. Opaque on
/// purpose, so a caller compares tokens rather than re-deriving "front" itself. The focus owner is
/// part of it only while the destination is not front, so an ordinary front destination costs no
/// focus read and compares exactly as before.
package struct DestinationSwitchToken: Equatable, Sendable {
  let frontPID: pid_t?
  let ownerPID: pid_t?
}

/// #3423: one application that may hold keyboard input, as the learning watcher sees it.
package struct ActiveApplication: Equatable, Sendable {
  package let pid: pid_t
  package let bundleID: String?
  /// A fresh system-wide read confirmed this application owns the keyboard focus.
  package let isFocusOwner: Bool

  package init(pid: pid_t, bundleID: String?, isFocusOwner: Bool) {
    self.pid = pid
    self.bundleID = bundleID
    self.isFocusOwner = isFocusOwner
  }
}

/// #3423: the pure decision behind `destinationActivity` and `destinationSwitchToken`. The live
/// seam and every test fake call this with their own front and focus answers, so the rule exists
/// once.
///
/// **Additive only.** The front branch is evaluated first and is today's rule unchanged; the focus
/// owner can only add a pass that today is a refusal, and any focus answer that cannot confirm the
/// owner (`.noElement`, `.ownerUnreadable`, `.unreadable`, another pid) is `.notActive`, today's
/// answer. Nothing that passes today can start refusing.
@MainActor
package enum DestinationActivityEvaluator {
  package static func evaluate(
    pid: pid_t, capturedElement: AXUIElement?, mode: DestinationActivityMode,
    front: () -> pid_t?, focus: () -> KeyboardFocusRead
  ) -> DestinationActivity {
    if front() == pid { return .frontApp }
    guard mode == .full else { return .notActive }
    guard case .focused(let element, let owner) = focus(), owner == pid else { return .notActive }
    return .focusOwner(elementConfirmed: capturedElement.map { CFEqual(element, $0) } ?? false)
  }

  /// The front pid always; the focus owner only when `pid` is not front (one read, or none).
  package static func switchToken(
    pid: pid_t, front: () -> pid_t?, focus: () -> KeyboardFocusRead
  ) -> DestinationSwitchToken {
    let frontPID = front()
    guard frontPID != pid, case .focused(_, let owner) = focus() else {
      return DestinationSwitchToken(frontPID: frontPID, ownerPID: nil)
    }
    return DestinationSwitchToken(frontPID: frontPID, ownerPID: owner)
  }

  /// The applications that may hold keyboard input, front first, then the confirmed focus owner
  /// when it is another application; one entry per pid. `application` resolves a pid.
  ///
  /// When the front app already has the destination's bundle, that is today's answer and no focus
  /// is read: an ordinary front destination pays nothing (plan section 11.1 core criterion).
  package static func activeApplications(
    front: ActiveApplication?, destinationBundleID: String?, focus: () -> KeyboardFocusRead,
    application: (pid_t) -> ActiveApplication?
  ) -> [ActiveApplication] {
    if let front, front.bundleID == destinationBundleID { return [front] }
    let owner: pid_t? = if case .focused(_, let pid) = focus() { pid } else { nil }
    guard let front else { return owner.flatMap(application).map { [$0] } ?? [] }
    let frontEntry = ActiveApplication(
      pid: front.pid, bundleID: front.bundleID, isFocusOwner: owner == front.pid)
    guard let owner, owner != front.pid, let ownerEntry = application(owner) else {
      return [frontEntry]
    }
    return [frontEntry, ownerEntry]
  }
}

/// Every Accessibility operation the observer performs. The production
/// conformer is `LivePastedRegionAXOperations`; tests script answers.
@MainActor
package protocol PastedRegionAXOperations: AnyObject {
  func isTrusted() -> Bool
  func isProcessRunning(_ pid: pid_t) -> Bool
  func applicationElement(pid: pid_t) -> AXUIElement
  func focusedElement(pid: pid_t) -> PastedRegionFocus
  /// Whether the bound was installed; a read behind a failed install is unbounded.
  func setMessagingTimeout(_ element: AXUIElement, seconds: Double) -> Bool
  /// #3423: whether `pid` counts as the active destination: the front app (today's rule, decided
  /// without a focus read), or, when it is not front, the confirmed keyboard-focus owner. The ONE
  /// answer to that question: there is no raw front-pid read on this seam, because the front
  /// application is not always the owner of the keyboard focus (a non-activating launcher panel
  /// takes the focus and leaves the front app unchanged). `.frontOnly` never reads the focus; `.full` reads it at most once, and only
  /// when `pid` is not the front app. See `DestinationActivityEvaluator`.
  func destinationActivity(
    pid: pid_t, capturedElement: AXUIElement?, mode: DestinationActivityMode,
    budget: PasteLandingPrepareBudget?
  ) -> DestinationActivity
  /// #3423: an opaque snapshot for "did the active destination change between two moments".
  /// Equal tokens mean no switch.
  func destinationSwitchToken(pid: pid_t, budget: PasteLandingPrepareBudget?)
    -> DestinationSwitchToken
  func subrole(of element: AXUIElement) -> SelectionReader.SubroleOutcome
  /// Nil when the attribute names could not be read: "could not tell" is not "unsupported".
  func supportsManualAccessibility(_ application: AXUIElement) -> Bool?
  /// Returns whether the attribute write succeeded.
  func enableManualAccessibility(_ application: AXUIElement) -> Bool
  func readValue(of element: AXUIElement) -> PastedRegionValueRead
  /// `AXSelectedTextRange` of `element` in UTF-16 units (caret = length 0);
  /// `.unavailable` when the host does not answer with a range. The live
  /// conformer reuses `PasteService.selectedRange`, the one type-checked
  /// reader of that attribute.
  func selectedRange(of element: AXUIElement) -> PastedRegionSelectedRange
  /// `AXNumberOfCharacters`, in UTF-16 units (#3073).
  func characterCount(of element: AXUIElement) -> PastedRegionCountRead
  /// `AXStringForRange` for `length` UTF-16 units from `location` (#3073).
  /// A range past the field's length fails outright rather than clamping
  /// (accessibility-macos.md FACT: reading-caret-context-from-another-app).
  func string(of element: AXUIElement, location: Int, length: Int) -> PastedRegionValueRead
  /// `AXRole` of `element`, one call; nil when it cannot be read (#3863).
  func role(of element: AXUIElement) -> String?
  /// `AXTitle` of `element` (a window), one call; nil when it cannot be read or is not a string
  /// (#3368).
  func title(of element: AXUIElement) -> String?
  /// `AXPlaceholderValue` and `AXDescription` of `element`, the strings an EMPTY composer may
  /// report as its value (Codex answers `AXValue` with its placeholder, which it also exposes as
  /// `AXDescription`; measured 2026-10-20). Unreadable or non-string answers are left out (#3368).
  func placeholderTexts(of element: AXUIElement) -> [String]
  /// `AXTextMarkerRangeForUIElement` with `element` as its own parameter, one call (#3863).
  func textMarkerRange(of element: AXUIElement) -> PastedRegionMarkerRangeRead
  /// `AXStringForTextMarkerRange` for a range `textMarkerRange(of:)` returned, one call (#3863).
  func string(of element: AXUIElement, textMarkerRange: CFTypeRef) -> PastedRegionValueRead
  /// Registers value-changed and destroyed on `element`, focused-element-changed
  /// on `application`, with the observer's run-loop source on the MAIN run loop.
  /// Returns nil when the observer could not be created or no notification
  /// registered; the caller keeps polling.
  func register(
    pid: pid_t, element: AXUIElement, application: AXUIElement,
    handler: @escaping @MainActor (PastedRegionAXNotification) -> Void
  ) -> (any PastedRegionAXRegistration)?

  // MARK: #3106 paste arrival session: one AX call per method, on the exact handle given

  /// `AXFocusedUIElement` of THIS application handle, one call. The caller installs the handle's
  /// messaging timeout first; nothing here creates another handle or sets its own bound.
  func focusedElement(ofApplication application: AXUIElement) -> PastedRegionFocus
  /// The process that owns `element`, or nil when it cannot be read.
  func pid(of element: AXUIElement) -> pid_t?
  /// `AXWindow` of `element`, one call.
  func window(of element: AXUIElement) -> PastedRegionWindowRead
  /// `AXFocusedWindow` of `application`, one call.
  func focusedWindow(of application: AXUIElement) -> PastedRegionWindowRead
  /// Registers value-changed and destroyed on `element` (when there is one) and focus-changed on
  /// `application`. `admit` is asked before EACH `AXObserverAddNotification` with the handle that
  /// call messages; a refusal stops registering. Returns nil when the observer could not be
  /// created or nothing registered; otherwise `registeredNotifications` says what did.
  /// `handler` receives the element each notification names: for focus-changed, the element the
  /// application announces as focused (#3152).
  func registerLanding(
    pid: pid_t, element: AXUIElement?, application: AXUIElement,
    admit: @MainActor (AXUIElement) -> Bool,
    handler: @escaping @MainActor (PastedRegionAXNotification, AXUIElement) -> Void
  ) -> (any PastedRegionAXRegistration)?

  // MARK: #5015 cumulative-budget protocol witnesses (dynamic dispatch on `any PastedRegionAXOperations`)

  func focusedElement(
    pid: pid_t, application: AXUIElement, budget: PasteLandingPrepareBudget
  ) -> PastedRegionFocus
  func supportsManualAccessibility(
    _ application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> Bool?
  func enableManualAccessibility(
    _ application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> Bool
  func subrole(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> SelectionReader.SubroleOutcome
  func selectedRange(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> PastedRegionSelectedRange
  func selectedRange(
    of element: AXUIElement, using reader: PastedRegionTextReader,
    budget: PasteLandingPrepareBudget?
  ) -> PastedRegionSelectedRange
  func role(of element: AXUIElement, budget: PasteLandingPrepareBudget?) -> String?
  func roleRead(of element: AXUIElement) -> PastedRegionRoleRead
  func title(of element: AXUIElement, budget: PasteLandingPrepareBudget?) -> String?
  func placeholderAttribute(
    of element: AXUIElement, attribute: CFString, budget: PasteLandingPrepareBudget?
  ) -> String?
  func window(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> PastedRegionWindowRead
  func register(
    pid: pid_t, element: AXUIElement, application: AXUIElement,
    admit: @MainActor (AXUIElement) -> Bool,
    handler: @escaping @MainActor (PastedRegionAXNotification) -> Void
  ) -> (any PastedRegionAXRegistration)?
}

@MainActor
extension PastedRegionAXOperations {
  package func focusedElement(
    pid: pid_t, application: AXUIElement, budget: PasteLandingPrepareBudget
  ) -> PastedRegionFocus {
    guard budget.admit(application) else { return .queryFailed(.cannotComplete) }
    return focusedElement(pid: pid)
  }

  package func supportsManualAccessibility(
    _ application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> Bool? {
    supportsManualAccessibility(application)
  }

  package func enableManualAccessibility(
    _ application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> Bool {
    enableManualAccessibility(application)
  }

  package func subrole(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> SelectionReader.SubroleOutcome
  {
    subrole(of: element)
  }

  package func selectedRange(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> PastedRegionSelectedRange
  {
    selectedRange(of: element)
  }

  package func selectedRange(
    of element: AXUIElement, using reader: PastedRegionTextReader,
    budget: PasteLandingPrepareBudget?
  ) -> PastedRegionSelectedRange {
    switch reader {
    case .value, .range:
      return selectedRange(of: element, budget: budget)
    case .textMarkers:
      return .unavailable
    }
  }

  package func role(of element: AXUIElement, budget: PasteLandingPrepareBudget?) -> String? {
    role(of: element)
  }

  package func roleRead(of element: AXUIElement) -> PastedRegionRoleRead {
    .role(role(of: element))
  }

  package func title(of element: AXUIElement, budget: PasteLandingPrepareBudget?) -> String? {
    title(of: element)
  }

  package func placeholderAttribute(
    of element: AXUIElement, attribute: CFString, budget: PasteLandingPrepareBudget?
  ) -> String? {
    let texts = placeholderTexts(of: element)
    if attribute as String == kAXPlaceholderValueAttribute as String { return texts.first }
    if attribute as String == kAXDescriptionAttribute as String { return texts.dropFirst().first }
    return nil
  }

  package func window(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> PastedRegionWindowRead
  {
    window(of: element)
  }

  package func register(
    pid: pid_t, element: AXUIElement, application: AXUIElement,
    admit: @MainActor (AXUIElement) -> Bool,
    handler: @escaping @MainActor (PastedRegionAXNotification) -> Void
  ) -> (any PastedRegionAXRegistration)? {
    guard admit(application) else { return nil }
    return register(pid: pid, element: element, application: application, handler: handler)
  }
}

@MainActor
package protocol PastedRegionScheduledWork: AnyObject {
  func cancel()
}

/// One-shot main-actor timers. Production uses a `Task` sleeping on the
/// continuous clock; tests advance a fake by hand.
@MainActor
package protocol PastedRegionScheduling: AnyObject {
  /// Monotonic milliseconds from an arbitrary epoch; the paste deadline is
  /// expressed in this clock so the ceiling counts from the PASTE, not from
  /// whenever capture happened to run.
  var nowMs: Int { get }
  func schedule(afterMs: Int, _ action: @escaping @MainActor () -> Void)
    -> any PastedRegionScheduledWork
}

// MARK: - Pure text geometry

/// UTF-16 arithmetic over the field value: locate the pasted text, cut anchors,
/// re-find the region between them. No Accessibility, no state.
package enum PastedRegionLocator {

  package enum Location: Equatable {
    /// UTF-16 offsets `[start, end)` of the single occurrence.
    case unique(start: Int, end: Int)
    case absent
    case ambiguous
  }

  /// A located region with its absolute UTF-16 offsets in the field, the unit
  /// the caret is reported in.
  package struct Located: Equatable {
    package let text: String
    package let start: Int
    package let end: Int
    package init(text: String, start: Int, end: Int) {
      self.text = text
      self.start = start
      self.end = end
    }
  }

  package enum Region: Equatable {
    case region(String)
    /// An anchor is gone (or a non-empty pasted text has no anchors left to
    /// find): the region can no longer be located.
    case lost
    /// An anchor occurs more than once; the region is not uniquely defined.
    case ambiguous
  }

  /// Where `pasted` occurs in `value`, as UTF-16 offsets. Empty pasted text is
  /// `absent`: nothing to observe.
  ///
  /// Host habits are folded away before matching: curled quotes (`foldUnit`), collapsed empty
  /// lines (`matchWrapTolerant`) and three of spacing. Two were measured on
  /// the 2026-09-20 app matrix (#996): a contenteditable (Gmail in Chrome,
  /// Slack) stores a pasted trailing space as NO-BREAK SPACE, and some
  /// composers drop the trailing space altogether. Fixed-width space variants
  /// are folded to U+0020 on both sides (a 1:1 fold, so the offsets stay the
  /// value's own), and when the text is absent the needle is retried without
  /// its trailing whitespace. The last is the terminal (Ghostty, measured
  /// 2026-09-21): its `AXTextArea` value is the screen, one row per line, so a
  /// paste longer than the window wraps into `word\n  word` with a gutter,
  /// and the one-line "Saoirse" sentence located while the four-sentence
  /// paragraph read `dictated_text_not_found`. A space in the pasted text
  /// therefore matches ANY run of whitespace in the value (spaces, tabs, line
  /// breaks, folded no-break spaces). A wrap that falls inside a word still
  /// does not match: the pasted text is known exactly, so a break where it
  /// has no space is not the paste. Offsets always describe `value` as read.
  /// A FINAL whitespace run reports `end` before its first line break, so the
  /// located region never crosses from the pasted row into whatever the host
  /// draws on the next one (#3100); an inner run still carries the host's
  /// rendered wrap, and the located slice still carries its own rendering.
  package static func locate(pasted: String, in value: String) -> Location {
    guard !pasted.isEmpty else { return .absent }
    let haystack = value.utf16.map(foldUnit)
    let full = pasted.utf16.map(foldUnit)
    var hits = wrapTolerantOccurrences(of: full, in: haystack, limit: 2)
    if hits.isEmpty {
      let trimmed = Array(full.reversed().drop(while: isSpaceUnit).reversed())
      if !trimmed.isEmpty, trimmed.count < full.count {
        hits = wrapTolerantOccurrences(of: trimmed, in: haystack, limit: 2)
      }
    }
    switch hits.count {
    case 0: return .absent
    case 1: return .unique(start: hits[0].start, end: hits[0].end)
    default: return .ambiguous
    }
  }

  /// Every occurrence of the pasted text, for counting (#3106: a NEW occurrence is what proves a
  /// paste landed, so a phrase already in the field, or a second identical chunk, must count).
  package enum Occurrences: Equatable {
    /// The scan finished. `[start, end)` per occurrence in the value's own UTF-16 offsets, ordered
    /// by `start`; empty only when the text genuinely does not occur.
    case complete([Located])
    /// The scan could not answer. Never a partial list: a count missing hits past the stopping
    /// point would read as "the paste did not land".
    case incomplete(Incomplete)
  }

  package enum Incomplete: Equatable {
    /// The value or pasted text exceeds `PastedRegionTiming.maxValueUTF16`.
    case tooLong
    /// The scan spent `workBudget` unit examinations before it finished.
    case workBudget
  }

  /// Haystack units the matcher may examine in one count. A healthy count costs about
  /// value length x (1 + partial-match depth); a value near the 20,000-unit limit that repeats a
  /// long prefix of the pasted text is the adversarial case this bounds. (#3106 PR A measures the
  /// real cost before this number is relied on.)
  package static let occurrenceWorkBudget = 2_000_000

  /// `locate`'s matching, counted instead of classified. Same folding (`foldUnit`), same
  /// wrap-tolerant matcher, same leading-space anchoring. At each start the full text is tried
  /// first and the trailing-whitespace-omitted form only if the full text does not match there,
  /// so one occurrence rendered either way counts ONCE. Unlike `locate`, the omitted form is tried
  /// per position, not only when the full text is absent everywhere: one full rendering must not
  /// hide a second, trimmed one. `locate` keeps its own exact-first rule for #996.
  package static func occurrences(
    ofPasted pasted: String, in value: String, workBudget: Int = occurrenceWorkBudget
  ) -> Occurrences {
    guard workBudget >= 0 else { return .incomplete(.workBudget) }
    let limit = PastedRegionTiming.maxValueUTF16
    guard value.utf16.prefix(limit + 1).count <= limit,
      pasted.utf16.prefix(limit + 1).count <= limit
    else { return .incomplete(.tooLong) }
    guard !pasted.isEmpty else { return .complete([]) }
    let haystack = value.utf16.map(foldUnit)
    let full = pasted.utf16.map(foldUnit)
    let trimmedForm = Array(full.reversed().drop(while: isSpaceUnit).reversed())
    let trimmed: [UInt16]? =
      trimmedForm.isEmpty || trimmedForm.count == full.count ? nil : trimmedForm
    let units = Array(value.utf16)
    var work = workBudget
    var found: [Located] = []
    var i = 0
    while i < haystack.count {
      // Leading-space anchoring, as in `wrapTolerantOccurrences`: once per host whitespace run.
      // Both forms share the first unit, so one check serves both.
      if isSpaceUnit(full[0]), i > 0, isSpaceUnit(haystack[i - 1]) {
        i += 1
        continue
      }
      var match = matchWrapTolerant(full, in: haystack, at: i, work: &work)
      if work < 0 { return .incomplete(.workBudget) }
      if match == nil, let trimmed {
        match = matchWrapTolerant(trimmed, in: haystack, at: i, work: &work)
        if work < 0 { return .incomplete(.workBudget) }
      }
      if let match {
        found.append(
          Located(
            text: String(decoding: units[i..<match.reported], as: UTF16.self),
            start: i, end: match.reported))
      }
      i += 1
    }
    return .complete(found)
  }

  /// `occurrences(of:in:limit:)` where a run of U+0020 in `needle` matches a
  /// run of whitespace units in `haystack` at least as long. Every other unit
  /// must match exactly. Returns `[start, end)` per hit, `end` depending on
  /// the run lengths. A needle that starts with a space is anchored once per
  /// haystack run, at the run's first unit, so one wrapped occurrence is one
  /// hit and not one per unit of the run.
  static func wrapTolerantOccurrences(
    of needle: [UInt16], in haystack: [UInt16], limit: Int
  ) -> [(start: Int, end: Int)] {
    guard !needle.isEmpty else { return [] }
    var hits: [(start: Int, end: Int)] = []
    var i = 0
    while i < haystack.count, hits.count < limit {
      if isSpaceUnit(needle[0]), i > 0, isSpaceUnit(haystack[i - 1]) {
        i += 1
        continue
      }
      if let match = matchWrapTolerant(needle, in: haystack, at: i) {
        hits.append((start: i, end: match.reported))
      }
      i += 1
    }
    return hits
  }

  /// The end offset of a match of `needle` starting at `haystack[start]`, or
  /// nil. A needle space run of length k must meet a haystack whitespace run
  /// of length >= k and then takes the whole run; a needle non-space must
  /// equal the unit. A needle run that breaks the line must meet a run that
  /// breaks the line, of any length: Slack reports a pasted empty line as one
  /// break (#5556, measured 2026-12-27), so the value can be the shorter text.
  ///
  /// `end` is what the match consumed. `reported` is what the REGION ends at,
  /// and it never crosses the line break that closes the region's own row.
  ///
  /// #3100: a dictation carries a trailing space, a terminal reports each row
  /// without its padding, so the needle's trailing space run meets the row's
  /// LINE BREAK and, taking the whole run, carries the region onto the first
  /// glyph of the next row. In an agent CLI the next row is the rule drawn
  /// under the input box, one glyph repeated, and a 64-unit landmark cut from
  /// it matches that rule in several places, so the region can never be
  /// re-found. The FINAL run is therefore reported only as far as its first
  /// line break; the match itself still consumes the whole run, and an inner
  /// run still crosses a wrap, which is what makes a wrapped paste locatable.
  private static func matchWrapTolerant(_ needle: [UInt16], in haystack: [UInt16], at start: Int)
    -> (end: Int, reported: Int)?
  {
    var unmetered = Int.max
    return matchWrapTolerant(needle, in: haystack, at: start, work: &unmetered)
  }

  /// The matcher itself. `work` is decremented once per haystack unit examined; a caller that
  /// meters it reads a negative remainder as "stopped, not answered" (#3106: the occurrence
  /// count must never mistake a refused scan for a complete one).
  private static func matchWrapTolerant(
    _ needle: [UInt16], in haystack: [UInt16], at start: Int, work: inout Int
  ) -> (end: Int, reported: Int)? {
    var n = 0
    var h = start
    // Where the run that ends the needle first broke a line, if it did.
    var finalRunBreak: Int?
    while n < needle.count {
      if isSpaceUnit(needle[n]) {
        let needleRunStart = n
        var needleBreaks = false
        while n < needle.count, isSpaceUnit(needle[n]) {
          work -= 1
          guard work >= 0 else { return nil }
          if isLineBreakUnit(needle[n]) { needleBreaks = true }
          n += 1
        }
        work -= 1
        guard work >= 0, h < haystack.count, isSpaceUnit(haystack[h]) else { return nil }
        let haystackRunStart = h
        var firstBreak: Int?
        while h < haystack.count, isSpaceUnit(haystack[h]) {
          work -= 1
          if work < 0 { return nil }
          if firstBreak == nil, isLineBreakUnit(haystack[h]) { firstBreak = h }
          h += 1
        }
        guard needleBreaks ? firstBreak != nil : h - haystackRunStart >= n - needleRunStart
        else { return nil }
        finalRunBreak = n == needle.count ? firstBreak : nil
      } else {
        work -= 1
        guard work >= 0, h < haystack.count, haystack[h] == needle[n] else { return nil }
        n += 1
        h += 1
        finalRunBreak = nil
      }
    }
    // A needle that is ONLY whitespace can meet a run that begins with the
    // break, which would clamp the region to nothing. The consumed end is
    // right for that one shape, and polish never emits whitespace alone.
    let reported = finalRunBreak ?? h
    return (end: h, reported: reported == start ? h : reported)
  }

  static func isLineBreakUnit(_ unit: UInt16) -> Bool {
    unit == 0x000A || unit == 0x000D
  }

  /// NO-BREAK SPACE, NARROW NO-BREAK SPACE and FIGURE SPACE read as U+0020.
  /// A curly quote reads as the straight one: Slack curls the quotes of a pasted text (#5556,
  /// measured 2026-12-27: "I'll" came back as "I’ll", so the paste was not found).
  /// Same width in UTF-16, so a folded index is a real index into the value.
  static func foldUnit(_ unit: UInt16) -> UInt16 {
    switch unit {
    case 0x00A0, 0x202F, 0x2007: return 0x0020
    case 0x2018, 0x2019: return 0x0027
    case 0x201C, 0x201D: return 0x0022
    default: return unit
    }
  }

  static func isSpaceUnit(_ unit: UInt16) -> Bool {
    unit == 0x0020 || unit == 0x0009 || unit == 0x000A || unit == 0x000D
  }

  /// Anchors around `[start, end)`, at most `anchorUTF16` units each, shortened
  /// so neither cuts a surrogate pair.
  package static func anchors(
    around start: Int, end: Int, in value: String, width: Int = PastedRegionTiming.anchorUTF16
  ) -> PastedRegionAnchors {
    let units = Array(value.utf16)
    var beforeStart = max(0, start - width)
    if beforeStart > 0, beforeStart < units.count, UTF16.isTrailSurrogate(units[beforeStart]) {
      beforeStart += 1
    }
    var afterEnd = min(units.count, end + width)
    if afterEnd < units.count, afterEnd > 0, UTF16.isTrailSurrogate(units[afterEnd]) {
      afterEnd -= 1
    }
    let before = String(decoding: units[beforeStart..<min(start, units.count)], as: UTF16.self)
    let after = String(decoding: units[min(end, afterEnd)..<afterEnd], as: UTF16.self)
    return PastedRegionAnchors(before: before, after: after)
  }

  /// The text between the anchors in the current value. An empty `before`
  /// means the region starts at the beginning of the field, an empty `after`
  /// that it runs to the end (that is what capture produced when the paste sat
  /// at an edge). Both empty means the pasted text WAS the whole field, and the
  /// whole field is the region.
  package static func region(in value: String, anchors: PastedRegionAnchors) -> Region {
    switch locateRegion(in: value, anchors: anchors) {
    case .located(let l): return .region(l.text)
    case .lost: return .lost
    case .ambiguous: return .ambiguous
    }
  }

  package enum LocatedRegion: Equatable {
    case located(Located)
    case lost
    case ambiguous
  }

  /// `region(in:anchors:)` with the offsets retained (Codex r30: the caret
  /// and the changed span must share one unit, the field's UTF-16 offset).
  package static func locateRegion(in value: String, anchors: PastedRegionAnchors) -> LocatedRegion
  {
    let units = Array(value.utf16)
    let before = Array(anchors.before.utf16)
    let after = Array(anchors.after.utf16)
    var start = 0
    var end = units.count
    if !before.isEmpty {
      let hits = occurrences(of: before, in: units, limit: 2)
      guard hits.count == 1 else { return hits.isEmpty ? .lost : .ambiguous }
      start = hits[0] + before.count
    }
    if !after.isEmpty {
      // Search only past the start anchor, so an `after` that also appears
      // before the region is not a false ambiguity.
      let tail = Array(units[start...])
      let hits = occurrences(of: after, in: tail, limit: 2)
      guard hits.count == 1 else { return hits.isEmpty ? .lost : .ambiguous }
      end = start + hits[0]
    }
    guard start <= end else { return .lost }
    return .located(
      Located(text: String(decoding: units[start..<end], as: UTF16.self), start: start, end: end))
  }

  /// The conservative UTF-16 envelope of everything that changed between the
  /// pasted rendering and the current region, relative to the region: the
  /// span between the longest common prefix and the longest common suffix.
  /// Several separate edits become one wider envelope, which can only make
  /// the watcher wait longer, never settle an actively edited word. An
  /// unchanged region yields an empty envelope at the end.
  package static func changedEnvelope(pasted: String, region: String) -> Range<Int> {
    let a = Array(pasted.utf16)
    let b = Array(region.utf16)
    var prefix = 0
    while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < a.count - prefix, suffix < b.count - prefix,
      a[a.count - 1 - suffix] == b[b.count - 1 - suffix]
    { suffix += 1 }
    // Never start or end inside a surrogate pair: a replacement between two
    // emoji sharing a lead unit would otherwise begin between lead and trail.
    var lower = prefix
    var upper = b.count - suffix
    if lower > 0, lower < b.count, UTF16.isTrailSurrogate(b[lower]) { lower -= 1 }
    if upper > 0, upper < b.count, UTF16.isTrailSurrogate(b[upper]) { upper += 1 }
    return lower..<upper
  }

  package enum EditDistanceVerdict: Equatable {
    case within
    case exceeded
    /// The exact decision would cost more than `editDistanceCellBudget`.
    case inconclusive
  }

  /// Whether `region` has drifted further than `limitFraction` of the pasted
  /// length from `pasted`, in UTF-16 edit distance. The length difference is an
  /// exact lower bound and answers most rewrites alone; otherwise the banded
  /// distance decides, or the answer is `inconclusive` when its cell count
  /// would exceed the budget. An inconclusive answer is never "within".
  package static func editDistance(
    pasted: String, region: String,
    limitFraction: Double = PastedRegionTiming.editDistanceLimitFraction,
    limitFloor: Int = PastedRegionTiming.editDistanceLimitFloor,
    cellBudget: Int = PastedRegionTiming.editDistanceCellBudget
  ) -> EditDistanceVerdict {
    let a = Array(pasted.utf16)
    let b = Array(region.utf16)
    let limit = editLimit(
      pastedUTF16: a.count, limitFraction: limitFraction, limitFloor: limitFloor)
    if abs(a.count - b.count) > limit { return .exceeded }
    if a == b { return .within }
    guard bandedDistanceCells(m: a.count, n: b.count, cap: limit) <= cellBudget else {
      return .inconclusive
    }
    return bandedDistanceExceeds(a, b, limit: limit) ? .exceeded : .within
  }

  /// `edit_budget_ratio` stops counting here: 4 means "at least four budgets".
  package static let editBudgetRatioCap = 4.0

  /// Edit distance over the rewrite budget for a watch that already exceeded
  /// it, for telemetry only (#3105): exact up to `editBudgetRatioCap` budgets,
  /// rounded to 0.1. Nil when that exact count would visit more than
  /// `cellBudget` cells.
  package static func editBudgetRatio(
    pasted: String, region: String,
    cellBudget: Int = PastedRegionTiming.editBudgetRatioCellBudget
  ) -> Double? {
    let a = Array(pasted.utf16)
    let b = Array(region.utf16)
    let limit = editLimit(pastedUTF16: a.count)
    let cap = Int(Double(limit) * editBudgetRatioCap)
    guard bandedDistanceCells(m: a.count, n: b.count, cap: cap) <= cellBudget else { return nil }
    let distance = bandedDistance(a, b, cap: cap)
    return (min(Double(distance) / Double(limit), editBudgetRatioCap) * 10).rounded() / 10
  }

  /// The most cells `bandedDistance` visits: one band of at most `2 × cap + 1`
  /// columns, never wider than the region, per pasted unit.
  package static func bandedDistanceCells(m: Int, n: Int, cap: Int) -> Int {
    max(m, 1) * min(max(n, 1), 2 * cap + 1)
  }

  /// Ukkonen-banded Levenshtein distance, exact up to `cap` and `cap + 1`
  /// beyond it. Only the band's cells are touched, so the cost is
  /// `bandedDistanceCells(m:n:cap:)`.
  package static func bandedDistance(_ a: [UInt16], _ b: [UInt16], cap: Int) -> Int {
    if a == b { return 0 }
    let m = a.count
    let n = b.count
    guard m > 0 else { return min(n, cap + 1) }
    guard n > 0 else { return min(m, cap + 1) }
    guard abs(m - n) <= cap else { return cap + 1 }
    let inf = cap + 1
    var previous = [Int](repeating: inf, count: n + 1)
    var current = [Int](repeating: inf, count: n + 1)
    for j in 0...min(n, cap) { previous[j] = j }
    for i in 1...m {
      let lo = max(1, i - cap)
      let hi = min(n, i + cap)
      // The cells the band reads outside itself: its left neighbour in this
      // row and, for the next row, its right neighbour. A buffer holds a row
      // from two steps back, so each is reset rather than trusted.
      current[lo - 1] = lo == 1 && i <= cap ? i : inf
      if hi < n { current[hi + 1] = inf }
      var rowMin = current[lo - 1]
      if lo <= hi {
        for j in lo...hi {
          let cost = a[i - 1] == b[j - 1] ? 0 : 1
          let value = min(previous[j - 1] + cost, previous[j] + 1, current[j - 1] + 1, inf)
          current[j] = value
          rowMin = min(rowMin, value)
        }
      }
      if rowMin > cap { return cap + 1 }
      swap(&previous, &current)
    }
    return min(previous[n], cap + 1)
  }

  /// The rewrite budget in UTF-16 units: `max(fraction × pasted length, floor)`.
  package static func editLimit(
    pastedUTF16: Int,
    limitFraction: Double = PastedRegionTiming.editDistanceLimitFraction,
    limitFloor: Int = PastedRegionTiming.editDistanceLimitFloor
  ) -> Int {
    max(Int((Double(pastedUTF16) * limitFraction).rounded(.down)), limitFloor)
  }

  /// Whether the UTF-16 edit distance exceeds `limit`; stops as soon as a
  /// whole band row is past it.
  package static func bandedDistanceExceeds(_ a: [UInt16], _ b: [UInt16], limit: Int) -> Bool {
    if limit <= 0 { return a != b }
    return bandedDistance(a, b, cap: limit) > limit
  }

  /// Why an `.ambiguous` answer happened, in COUNTS ONLY.
  ///
  /// #3100: in a terminal the accessibility value is the screen, and the
  /// screen is full of drawn rules and padding that repeat. Nothing here
  /// carries a character of the user's text — the fields are lengths, hit
  /// counts and shape numbers, so the report is safe to log on a real
  /// machine while a real person dictates.
  package struct AmbiguityReport: Equatable, Sendable {
    /// `before`, `after` or `pasted`: which needle was not unique.
    package let side: String
    /// How many times the needle occurs, counted up to `hitCeiling`.
    package let hits: Int
    package let needleUTF16: Int
    package let valueUTF16: Int
    /// Lines in the value: a terminal answers with one row per line.
    package let valueRows: Int
    /// Distinct UTF-16 units in the needle. A drawn box rule has very few.
    package let distinctUnits: Int
    /// Longest run of one repeated unit in the needle.
    package let longestRun: Int

    package init(
      side: String, hits: Int, needleUTF16: Int, valueUTF16: Int, valueRows: Int,
      distinctUnits: Int, longestRun: Int
    ) {
      self.side = side
      self.hits = hits
      self.needleUTF16 = needleUTF16
      self.valueUTF16 = valueUTF16
      self.valueRows = valueRows
      self.distinctUnits = distinctUnits
      self.longestRun = longestRun
    }

    package var logLine: String {
      "side=\(side) hits=\(hits) needle_utf16=\(needleUTF16) value_utf16=\(valueUTF16) "
        + "value_rows=\(valueRows) distinct_units=\(distinctUnits) longest_run=\(longestRun)"
    }
  }

  /// Counting stops here: the question is "more than one", not "how many".
  package static let hitCeiling = 8

  static func shape(of needle: [UInt16]) -> (distinct: Int, longestRun: Int) {
    guard !needle.isEmpty else { return (0, 0) }
    var seen = Set<UInt16>()
    var longest = 1
    var run = 1
    for i in needle.indices {
      seen.insert(needle[i])
      if i > 0, needle[i] == needle[i - 1] {
        run += 1
        longest = max(longest, run)
      } else {
        run = 1
      }
    }
    return (seen.count, longest)
  }

  static func rows(in units: [UInt16]) -> Int {
    units.reduce(1) { $1 == 0x000A ? $0 + 1 : $0 }
  }

  static func report(side: String, needle: [UInt16], hits: Int, value: [UInt16])
    -> AmbiguityReport
  {
    let s = shape(of: needle)
    return AmbiguityReport(
      side: side, hits: hits, needleUTF16: needle.count, valueUTF16: value.count,
      valueRows: rows(in: value), distinctUnits: s.distinct, longestRun: s.longestRun)
  }

  /// The report for an `.ambiguous` answer from `locate(pasted:in:)`.
  package static func ambiguityReport(pasted: String, in value: String) -> AmbiguityReport? {
    let haystack = value.utf16.map(foldUnit)
    let full = pasted.utf16.map(foldUnit)
    var hits = wrapTolerantOccurrences(of: full, in: haystack, limit: hitCeiling)
    var needle = full
    if hits.isEmpty {
      let trimmed = Array(full.reversed().drop(while: isSpaceUnit).reversed())
      if !trimmed.isEmpty, trimmed.count < full.count {
        hits = wrapTolerantOccurrences(of: trimmed, in: haystack, limit: hitCeiling)
        needle = trimmed
      }
    }
    guard hits.count > 1 else { return nil }
    return report(side: "pasted", needle: needle, hits: hits.count, value: haystack)
  }

  /// The report for an `.ambiguous` answer from `locateRegion(in:anchors:)`.
  /// Reports the FIRST side that is not unique, which is the side that ended
  /// the watch.
  package static func ambiguityReport(in value: String, anchors: PastedRegionAnchors)
    -> AmbiguityReport?
  {
    let units = Array(value.utf16)
    let before = Array(anchors.before.utf16)
    let after = Array(anchors.after.utf16)
    var start = 0
    if !before.isEmpty {
      let hits = occurrences(of: before, in: units, limit: hitCeiling)
      guard hits.count == 1 else {
        guard hits.count > 1 else { return nil }
        return report(side: "before", needle: before, hits: hits.count, value: units)
      }
      start = hits[0] + before.count
    }
    if !after.isEmpty {
      let tail = Array(units[start...])
      let hits = occurrences(of: after, in: tail, limit: hitCeiling)
      guard hits.count == 1 else {
        guard hits.count > 1 else { return nil }
        return report(side: "after", needle: after, hits: hits.count, value: units)
      }
    }
    return nil
  }

  /// The report for a `.lost` answer from `locateRegion(in:anchors:)`: which
  /// side vanished, and the shape of the landmark that did. Counts only.
  package static func missingAnchorReport(in value: String, anchors: PastedRegionAnchors)
    -> AmbiguityReport?
  {
    let units = Array(value.utf16)
    let before = Array(anchors.before.utf16)
    let after = Array(anchors.after.utf16)
    var start = 0
    if !before.isEmpty {
      let hits = occurrences(of: before, in: units, limit: hitCeiling)
      if hits.isEmpty { return report(side: "before", needle: before, hits: 0, value: units) }
      guard hits.count == 1 else { return nil }
      start = hits[0] + before.count
    }
    if !after.isEmpty {
      let tail = Array(units[start...])
      let hits = occurrences(of: after, in: tail, limit: hitCeiling)
      if hits.isEmpty { return report(side: "after", needle: after, hits: 0, value: units) }
    }
    return nil
  }

  /// Start offsets of `needle` in `haystack`, stopping after `limit` hits.
  static func occurrences(of needle: [UInt16], in haystack: [UInt16], limit: Int) -> [Int] {
    guard !needle.isEmpty, needle.count <= haystack.count else { return [] }
    var hits: [Int] = []
    var i = 0
    let last = haystack.count - needle.count
    while i <= last, hits.count < limit {
      if haystack[i] == needle[0] {
        var k = 1
        while k < needle.count, haystack[i + k] == needle[k] { k += 1 }
        if k == needle.count { hits.append(i) }
      }
      i += 1
    }
    return hits
  }
}

// MARK: - Observer

@MainActor
package final class PastedRegionObserver: PastedRegionObserving {

  private let ax: any PastedRegionAXOperations
  private let scheduler: any PastedRegionScheduling

  /// #3100 probe: why the region stopped being unique, as counts only.
  /// DEBUG builds only; a Release build logs nothing at all.
  static func logAmbiguity(path: String, _ report: PastedRegionLocator.AmbiguityReport?) {
    #if DEBUG
      let detail = report?.logLine ?? "side=none_found"
      Task {
        await AppLogger.shared.log(
          "anchor_ambiguous_probe path=\(path) \(detail)", level: .info,
          category: "LearnFromEdits")
      }
    #endif
  }

  /// #3100 probe: why a region stopped being findable. `kind` is
  /// `anchor_lost` (a landmark is gone) or `empty_region` (both landmarks are
  /// there and nothing is left between them). Counts only; the pasted text is
  /// read for ONE boolean, never logged.
  static func logRegionRemoved(
    path: String, kind: String, pastedText: String,
    report: PastedRegionLocator.AmbiguityReport? = nil,
    start: Int? = nil, end: Int? = nil, valueUTF16: Int
  ) {
    #if DEBUG
      let trailing = pastedText.utf16.last.map { PastedRegionLocator.isSpaceUnit($0) } ?? false
      var fields = [
        "region_removed_probe", "path=\(path)", "kind=\(kind)",
        "pasted_trailing_whitespace=\(trailing)", "value_utf16=\(valueUTF16)",
      ]
      if let report { fields.append(report.logLine) }
      if let start, let end {
        fields.append("start=\(start)")
        fields.append("end=\(end)")
        fields.append("region_utf16=\(max(0, end - start))")
      }
      let line = fields.joined(separator: " ")
      Task {
        await AppLogger.shared.log(line, level: .info, category: "LearnFromEdits")
      }
    #endif
  }

  private struct Watch {
    let target: PastedRegionTarget
    /// #3368: the window that held the watched box when the watch started, and that window's
    /// title then; nil when either could not be read, which turns off `replacedBoxRole` (fail
    /// closed).
    var startWindow: AXUIElement?
    var startWindowTitle: String?
    /// #3368: the pending re-check while a replaced composer is being rebuilt, and how many were
    /// used (`boxTransitionChecks`).
    var boxRecheck: (any PastedRegionScheduledWork)?
    var boxTransitionChecksUsed = 0
    let generation: UInt64
    let onEvent: @MainActor (PastedRegionEvent) -> Void
    var registration: (any PastedRegionAXRegistration)?
    var registrationFailed = false
    var poll: (any PastedRegionScheduledWork)?
    var settle: (any PastedRegionScheduledWork)?
    var ceiling: (any PastedRegionScheduledWork)?
    var lastRegion: String
    /// Absolute UTF-16 offsets of `lastRegion` in the field, from the read
    /// that produced it; the caret is compared in the same unit.
    var lastRegionStart = 0
    var lastRegionEnd = 0
    /// UTF-16 length of the complete field value from the same good read that
    /// produced `lastRegionStart` and `lastRegion`; a foreign range past it is
    /// malformed.
    var lastValueUTF16Count = 0
    var changedSinceSettled = false
    /// #3101: the last settle was WEAK evidence and the text has not changed
    /// since. A strong end that follows (a send, the next dictation) re-emits
    /// the same region as strong, so a fix the watcher held back on weak
    /// evidence is learned without a new judge call.
    var weakSettleAwaitingUpgrade = false
    /// Absolute deadline of the cursor-aware deferral for the current change
    /// revision (`caretCapMs`); nil until the first deferral, cleared on a
    /// new revision.
    var caretDeadlineMs: Int?
    /// When `lastRegion` was last read as changed, for `flushMinQuietMs`.
    var lastChangeAtMs = 0
    /// When the focused element first differed from the watched one within the
    /// same application; nil while focus is on the element (`focusGraceMs`).
    var focusAwayAtMs: Int?
    /// Bumped on every reported change; a settle timer settles only the
    /// revision it was armed for.
    var changeRevision: UInt64 = 0
    var consecutiveReadFailures = 0
    /// The kinds of the current failure run, for the log line.
    var readFailureKinds: [String] = []
    /// True only while every failure in the current run came from reading
    /// the watched box itself and was stable enough to support a lost-box
    /// flush (`recordReadFailure` owns the classification).
    var failureRunPermitsLostBoxFlush = true
  }

  private var watch: Watch?
  private var generation: UInt64 = 0

  /// Diagnostic lines (never text content): which kind each failed read was
  /// and whether an end flushed a pending fix. nil in tests and when nothing
  /// listens.
  private let log: (@MainActor (String) -> Void)?

  package init(
    ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling,
    log: (@MainActor (String) -> Void)? = nil
  ) {
    self.ax = ax
    self.scheduler = scheduler
    self.log = log
  }

  package var isObserving: Bool { watch != nil }
  package private(set) var lastEndDetail: PastedRegionEndDetail?

  // MARK: Capture (§3.1 step 2)

  /// What one bounded read of the destination's focused field produced, before anyone decides what
  /// it means. The ONE implementation of the capture's Accessibility mechanics (#3106 PR A): the
  /// legacy `capture` and the typed `attemptArrival` both project from it, so their trust, process,
  /// frontmost, bound, secure-field and reader rules cannot drift apart.
  private enum FocusedFieldRead {
    case field(
      application: AXUIElement, element: AXUIElement, reader: PastedRegionTextReader,
      read: PastedRegionValueRead, manualAccessibility: Bool?)
    case permissionLost
    case appTerminated
    case destinationMismatch
    /// A messaging timeout could not be installed on the application or the field.
    case timeoutNotInstalled
    /// Cumulative preparation budget exhausted or an AX call timed out (`.cannotComplete`).
    case budgetExhausted
    case noFocus
    case focusQueryFailed(AXError)
    case secureField
  }

  /// - Parameter enableManualAccessibility: the legacy capture opts an Electron/Chromium host in
  ///   on EVERY capture (below); the arrival attempt never writes the attribute, because its
  ///   session enables it once after dispatch and then only reads (#3106 PR A).
  private func readFocusedField(
    pid: pid_t, enableManualAccessibility: Bool,
    preferredReader: PastedRegionReaderPreference? = nil,
    budget suppliedBudget: PasteLandingPrepareBudget? = nil
  ) -> FocusedFieldRead {
    guard ax.isTrusted() else { return .permissionLost }
    guard pid > 0, ax.isProcessRunning(pid) else { return .appTerminated }
    let budget = suppliedBudget ?? PasteLandingPrepareBudget(scheduler: scheduler, ax: ax)
    let activity = ax.destinationActivity(
      pid: pid, capturedElement: nil, mode: .full, budget: budget)
    if budget.isExhaustedOrRefused {
      return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
    }
    guard activity != .notActive else { return .destinationMismatch }

    let application = ax.applicationElement(pid: pid)
    guard budget.admit(application) else {
      return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
    }

    let manualAccessibility = ax.supportsManualAccessibility(application, budget: budget)
    if budget.isExhaustedOrRefused {
      return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
    }
    if enableManualAccessibility, manualAccessibility ?? false {
      guard budget.admit(application) else {
        return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
      }
      _ = ax.enableManualAccessibility(application, budget: budget)
      if budget.isExhaustedOrRefused {
        return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
      }
    }

    let element: AXUIElement
    switch ax.focusedElement(pid: pid, application: application, budget: budget) {
    case .element(let focused):
      if budget.isExhaustedOrRefused {
        return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
      }
      element = focused
    case .noFocus:
      if budget.isExhaustedOrRefused {
        return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
      }
      return .noFocus
    case .queryFailed(let error):
      if budget.refusal == .timeoutNotInstalled { return .timeoutNotInstalled }
      if budget.isExhaustedOrRefused { return .budgetExhausted }
      return .focusQueryFailed(error)
    }

    guard budget.admit(element) else {
      return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
    }

    let subroleOutcome = ax.subrole(of: element, budget: budget)
    if budget.isExhaustedOrRefused {
      return budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted
    }
    if SelectionReader.isSecureField(subroleOutcome) { return .secureField }

    var preferred: (reader: PastedRegionTextReader, read: PastedRegionValueRead)?
    if let preferredReader, CFEqual(element, preferredReader.element) {
      let read = Self.readText(
        of: element, using: preferredReader.reader, ax: ax, admit: budget.admit)
      if budget.refusal == .timeoutNotInstalled { return .timeoutNotInstalled }
      if budget.isExhaustedOrRefused || read == nil { return .budgetExhausted }
      if let read {
        switch read {
        case .absent, .notText: break
        case .text, .failed, .tooLong, .unstable: preferred = (preferredReader.reader, read)
        }
      }
    }
    let chosen: (reader: PastedRegionTextReader, read: PastedRegionValueRead)?
    if let preferred {
      chosen = preferred
    } else {
      chosen = Self.selectTextReader(of: element, ax: ax, admit: budget.admit)
      if budget.refusal == .timeoutNotInstalled { return .timeoutNotInstalled }
      if budget.isExhaustedOrRefused || chosen == nil { return .budgetExhausted }
    }
    let (reader, read) = chosen ?? (.value, .absent)
    return .field(
      application: application, element: element, reader: reader, read: read,
      manualAccessibility: manualAccessibility)
  }

  package func capture(pid: pid_t, pastedText: String, pastedAtMs: Int)
    -> PastedRegionCaptureOutcome
  {
    let application: AXUIElement
    let element: AXUIElement
    let reader: PastedRegionTextReader
    let read: PastedRegionValueRead
    let isManualHost: Bool
    switch readFocusedField(pid: pid, enableManualAccessibility: true) {
    case .permissionLost: return .ended(.permissionLost)
    case .appTerminated: return .ended(.appTerminated)
    case .destinationMismatch: return .skipped(.destinationMismatch)
    case .timeoutNotInstalled, .budgetExhausted: return .ended(.captureUnsupported)
    case .noFocus: return .skipped(.noFocusedElement)
    case .focusQueryFailed(let error): return .ended(Self.endReason(forQueryFailure: error))
    case .secureField: return .skipped(.secureField)
    case .field(let app, let field, let fieldReader, let fieldRead, let manualAccessibility):
      application = app
      element = field
      reader = fieldReader
      read = fieldRead
      // An unreadable answer is treated as "not a manual host", exactly as before it could be told
      // apart (#3106): the watcher's behaviour does not change.
      isManualHost = manualAccessibility ?? false
    }
    switch read {
    case .text(let value):
      switch PastedRegionLocator.locate(pasted: pastedText, in: value) {
      case .absent: return .ended(.dictatedTextNotFound)
      case .ambiguous:
        #if DEBUG
          Self.logAmbiguity(
            path: "capture", PastedRegionLocator.ambiguityReport(pasted: pastedText, in: value))
        #endif
        return .ended(.anchorAmbiguous)
      case .unique(let start, let end):
        let anchors = PastedRegionLocator.anchors(around: start, end: end, in: value)
        let units = Array(value.utf16)
        let rendered = String(decoding: units[start..<end], as: UTF16.self)
        return .captured(
          PastedRegionTarget(
            pid: pid, application: application, element: element, pastedText: pastedText,
            renderedText: rendered, anchors: anchors, isManualAccessibilityHost: isManualHost,
            pastedAtMs: pastedAtMs, reader: reader))
      }
    case .absent, .notText, .tooLong:
      return .ended(.captureUnsupported)
    case .unstable:
      // The text is not STABLY there yet: an answer the arrival session's #996
      // capture retries through its grace (`PastedRegionTiming.arrivalShadowMs`).
      return .ended(.dictatedTextNotFound)
    case .failed(let error):
      return .ended(Self.endReason(forQueryFailure: error))
    }
  }

  /// One bounded attempt to see the pasted text, for the arrival session that retries it (#3106
  /// PR A). The same Accessibility mechanics as `capture` (`readFocusedField`), without the
  /// manual-accessibility write, and without collapsing causes: a stable read with no occurrence
  /// keeps its field, reader and value for the baseline comparison; an unstable read is never a
  /// stable absence; a repeated phrase is a readable field with several positions, not an
  /// ambiguity.
  package func attemptArrival(
    pid: pid_t, pastedText: String, preferredReader: PastedRegionReaderPreference? = nil,
    budget: PasteLandingPrepareBudget? = nil
  ) -> PastedRegionArrivalAttempt {
    switch readFocusedField(
      pid: pid, enableManualAccessibility: false, preferredReader: preferredReader, budget: budget)
    {
    case .permissionLost: return .permissionLost
    case .appTerminated: return .appTerminated
    case .destinationMismatch: return .destinationMismatch
    case .timeoutNotInstalled: return .unsupported(.timeoutNotInstalled)
    case .budgetExhausted: return .queryFailed(.cannotComplete)
    case .noFocus: return .noFocus
    case .focusQueryFailed(let error): return .queryFailed(error)
    case .secureField: return .secureField
    case .field(let application, let element, let reader, let read, let manualAccessibility):
      switch read {
      case .text(let value):
        return .readable(
          PastedRegionReadableField(
            application: application, element: element, reader: reader, value: value,
            manualAccessibility: manualAccessibility,
            occurrences: PastedRegionLocator.occurrences(ofPasted: pastedText, in: value)))
      case .unstable: return .unstable(element: element, reader: reader)
      case .absent: return .unsupported(.absent)
      case .notText: return .unsupported(.notText)
      case .tooLong: return .unsupported(.tooLong)
      case .failed(let error): return .queryFailed(error)
      }
    }
  }

  /// The element's complete text through one reader (#3073). The ceiling
  /// `PastedRegionTiming.maxValueUTF16` is applied here for BOTH readers,
  /// the only place it is: the range reader refuses before anything is read
  /// into memory, the value reader can only measure what it was handed.
  ///
  /// Range path, fail closed: a count that is not a number is `absent`; a
  /// string of any other UTF-16 length than the count is `absent` too
  /// (`AXStringForRange(0, n)` is not guaranteed to return n units, and a
  /// truncated snapshot would mis-anchor the region; accessibility-macos.md
  /// FACT: reading-caret-context-from-another-app), and the count is read
  /// again after the text so a field that changed between the calls is
  /// `unstable` (retryable) instead of an exact-length prefix. A count of
  /// zero is the empty text, so `textboxEmptied` survives the range path.
  package func readText(of element: AXUIElement, using reader: PastedRegionTextReader)
    -> PastedRegionValueRead
  {
    // `admit` never refuses here, so the optional is always a read: the learn watcher's reads are
    // bounded by the timeout its capture installed, exactly as before #3106.
    Self.readText(of: element, using: reader, ax: ax, admit: { _ in true }) ?? .absent
  }

  /// The one implementation of both readers. `admit` is asked before EACH Accessibility call with
  /// the handle that call messages (#3106's cumulative preparation budget installs the remaining
  /// timeout there); nil means it refused and the read stopped, which is not an answer about the
  /// field.
  package static func readText(
    of element: AXUIElement, using reader: PastedRegionTextReader,
    ax: any PastedRegionAXOperations, admit: @MainActor (AXUIElement) -> Bool,
    onError: (@MainActor (AXError) -> Void)? = nil
  ) -> PastedRegionValueRead? {
    func forwardFailure(_ read: PastedRegionValueRead) -> PastedRegionValueRead {
      if case .failed(let error) = read { onError?(error) }
      return read
    }
    switch reader {
    case .value:
      guard admit(element) else { return nil }
      let read = forwardFailure(ax.readValue(of: element))
      if case .text(let value) = read, value.utf16.count > PastedRegionTiming.maxValueUTF16 {
        return .tooLong
      }
      return read
    case .range:
      guard admit(element) else { return nil }
      switch ax.characterCount(of: element) {
      case .failed(let error):
        onError?(error)
        return .failed(error)
      case .absent: return .absent
      case .count(let count):
        guard count >= 0 else { return .absent }
        guard count <= PastedRegionTiming.maxValueUTF16 else { return .tooLong }
        guard count > 0 else { return .text("") }
        guard admit(element) else { return nil }
        let read = forwardFailure(ax.string(of: element, location: 0, length: count))
        if read == .notText { return read }
        guard admit(element) else { return nil }
        switch ax.characterCount(of: element) {
        case .count(let current) where current > PastedRegionTiming.maxValueUTF16:
          if case .failed = read { return read }
          return .tooLong
        case .count(let current) where current != count:
          return .unstable
        case .count:
          if case .failed = read { return read }
          if case .text(let value) = read, value.utf16.count != count { return .absent }
          return read
        case .absent:
          if case .failed = read { return read }
          return .absent
        case .failed(let error):
          if case .failed = read { return read }
          onError?(error)
          return .failed(error)
        }
      }
    case .textMarkers:
      guard admit(element) else { return nil }
      let range: CFTypeRef
      switch ax.textMarkerRange(of: element) {
      case .range(let marked): range = marked
      case .absent: return .absent
      case .failed(let error):
        onError?(error)
        return .failed(error)
      }
      guard admit(element) else { return nil }
      let read = forwardFailure(ax.string(of: element, textMarkerRange: range))
      if case .text(let value) = read, value.utf16.count > PastedRegionTiming.maxValueUTF16 {
        return .tooLong
      }
      guard case .text = read else { return read }
      guard admit(element) else { return nil }
      switch ax.textMarkerRange(of: element) {
      case .range(let current): return CFEqual(current, range) ? read : .unstable
      case .absent: return .absent
      case .failed(let error):
        onError?(error)
        return .failed(error)
      }
    }
  }

  package static func selectTextReader(
    of element: AXUIElement, ax: any PastedRegionAXOperations,
    admit: @MainActor (AXUIElement) -> Bool,
    onError: (@MainActor (AXError) -> Void)? = nil
  ) -> (reader: PastedRegionTextReader, read: PastedRegionValueRead)? {
    guard
      let read = readText(of: element, using: .value, ax: ax, admit: admit, onError: onError)
    else { return nil }
    switch read {
    case .absent, .notText:
      guard
        let ranged = readText(of: element, using: .range, ax: ax, admit: admit, onError: onError)
      else {
        return nil
      }
      return (.range, ranged)
    case .text(let value) where value.isEmpty:
      guard admit(element) else { return nil }
      switch ax.roleRead(of: element) {
      case .failed(let error):
        onError?(error)
        return (.value, .failed(error))
      case .role("AXWebArea"):
        guard
          let marked = readText(
            of: element, using: .textMarkers, ax: ax, admit: admit, onError: onError)
        else {
          return nil
        }
        switch marked {
        case .absent, .notText: return (.value, read)
        case .text, .tooLong, .failed, .unstable: return (.textMarkers, marked)
        }
      case .role:
        return (.value, read)
      }
    case .text, .failed, .tooLong, .unstable:
      return (.value, read)
    }
  }

  /// A failed Accessibility call at capture or during a watch. Only the codes
  /// that name a lost permission are `permissionLost`; everything else is the
  /// destination not answering, which is `captureUnsupported`.
  static func endReason(forQueryFailure error: AXError) -> PastedRegionEndReason {
    switch error {
    case .apiDisabled, .notImplemented: return .permissionLost
    default: return .captureUnsupported
    }
  }

  // MARK: Observe (§3.1 steps 3–4)

  package func start(
    _ target: PastedRegionTarget, onEvent: @escaping @MainActor (PastedRegionEvent) -> Void
  ) {
    stop()
    lastEndDetail = nil
    generation &+= 1
    let gen = generation
    var w = Watch(
      target: target, generation: gen, onEvent: onEvent, lastRegion: target.renderedText)
    // The ceiling is measured from the PASTE. Capture and start may run later;
    // that time is not added, and an already-expired deadline ends at once,
    // before anything is registered.
    let deadline = target.pastedAtMs + PastedRegionTiming.ceilingMs
    let initialRemaining = deadline - scheduler.nowMs
    guard initialRemaining > 0 else {
      watch = w
      end(.ceilingElapsed)
      return
    }
    let startBudget = PasteLandingPrepareBudget(
      totalMs: min(PasteLandingPrepareBudget.defaultMs, initialRemaining),
      scheduler: scheduler, ax: ax)
    // Snapshot the starting window & title without letting a window-timeout failure poison the
    // registration budget on the watched target element/application.
    if startBudget.admit(target.element),
      case .window(let window) = ax.window(of: target.element, budget: startBudget),
      !startBudget.isExhaustedOrRefused
    {
      let remSeconds = min(
        PasteService.axMessagingTimeoutSeconds,
        Double(max(0, startBudget.remainingMs)) / 1000.0)
      if remSeconds > 0, ax.setMessagingTimeout(window, seconds: remSeconds) {
        let title = ax.title(of: window, budget: nil)
        if !startBudget.isExhaustedOrRefused {
          w.startWindow = window
          w.startWindowTitle = title
        }
      }
    }
    w.registration = ax.register(
      pid: target.pid, element: target.element, application: target.application,
      admit: startBudget.admit
    ) { [weak self] notification in
      self?.handle(notification, generation: gen)
    }
    w.registrationFailed = w.registration == nil
    watch = w
    // The window read and the registration message the host: the ceiling is never extended by
    // their time.
    let remaining = deadline - scheduler.nowMs
    guard remaining > 0 else {
      end(.ceilingElapsed)
      return
    }
    schedulePoll(generation: gen)
    watch?.ceiling = scheduler.schedule(afterMs: remaining) { [weak self] in
      guard let self, self.watch?.generation == gen else { return }
      self.end(.ceilingElapsed)
    }
  }

  package func stop() {
    guard let w = watch else { return }
    // Invalidate BEFORE clearing, so a callback that fires synchronously during
    // invalidation finds no watch.
    watch = nil
    generation &+= 1
    w.registration?.invalidate()
    w.poll?.cancel()
    w.settle?.cancel()
    w.ceiling?.cancel()
    w.boxRecheck?.cancel()
  }

  /// Whether the `AXObserver` could be registered for the current watch. False
  /// means the poll is the only source of changes. Test and diagnostics seam.
  package var isPollOnly: Bool { watch?.registrationFailed ?? false }

  // MARK: Timing state
  //
  // Every timer and callback below is a WAKE-UP, never the proof of anything.
  // The transition table, which the tests enumerate row by row:
  //
  //   event              | precondition                  | effect
  //   -------------------|-------------------------------|------------------------------------------
  //   any callback       | deadline passed               | end(ceilingElapsed) once; nothing else runs
  //   any callback       | stale generation/revision     | dropped
  //   read ok, changed   |                               | lastRegion, revision+1, unsettled=true,
  //                      |                               | emit changed (deadline rechecked after AX),
  //                      |                               | settle re-armed (fresh 1500 ms)
  //   read ok, unchanged | unsettled && no settle armed  | settle armed (fresh 1500 ms): a quiet
  //                      |                               | interval starts only from a GOOD read
  //   read ok, unchanged | otherwise                     | nothing
  //   read failed        |                               | failures+1, pending settle CANCELLED
  //                      |                               | (a failed read is not quiet time);
  //                      |                               | third in a row → end(captureUnsupported)
  //   settle fires       | revision current, unsettled   | one more full observation; settled only
  //                      |                               | on unchanged with revision still current
  //   ceiling fires      |                               | end(ceilingElapsed)
  //   stop()             |                               | idempotent; timers cancelled, registration
  //                      |                               | invalidated, generation bumped
  //   client callback    | called stop() inside          | generation recheck: nothing armed after

  private func handle(_ notification: PastedRegionAXNotification, generation gen: UInt64) {
    guard let w = watch, w.generation == gen else { return }
    // "Any callback, deadline passed → ceilingElapsed" beats every other reason.
    if endIfPastDeadline(generation: gen) { return }
    switch notification {
    case .elementDestroyed: end(.elementDestroyed)
    case .focusedElementChanged:
      evaluate(generation: gen, checkIdentity: true, source: "focus_notification")
    case .valueChanged: evaluate(generation: gen, checkIdentity: true, source: "value_notification")
    }
  }

  private func schedulePoll(generation gen: UInt64) {
    guard watch?.generation == gen else { return }
    watch?.poll = scheduler.schedule(afterMs: PastedRegionTiming.pollMs) { [weak self] in
      guard let self, self.watch?.generation == gen else { return }
      self.evaluate(generation: gen, checkIdentity: true)
      self.schedulePoll(generation: gen)
    }
  }

  private enum Observation {
    case unchanged
    case changed
    /// The read did not produce a value; nothing about quiet time is known.
    case failed
    case ended
  }

  /// The paste-derived absolute deadline. Checked at every callback entry and
  /// again before any emission that follows an Accessibility call, because a
  /// delayed main actor (or a Mac waking up) can run an overdue poll or settle
  /// before the queued ceiling callback.
  private func deadlinePassed(_ w: Watch) -> Bool {
    scheduler.nowMs >= w.target.pastedAtMs + PastedRegionTiming.ceilingMs
  }

  /// Ends with `ceilingElapsed` when the deadline has passed. Returns true when
  /// the watch was ended (or is already gone).
  private func endIfPastDeadline(generation gen: UInt64) -> Bool {
    guard let w = watch, w.generation == gen else { return true }
    guard deadlinePassed(w) else { return false }
    end(.ceilingElapsed)
    return true
  }

  /// One observation: deadline, permission, process, the active application,
  /// the focused element, then the value, then the region. Every path here
  /// re-validates the destination; value-changed notifications included,
  /// because an inactive application keeps its focused element.
  @discardableResult
  private func evaluate(
    generation gen: UInt64, checkIdentity: Bool, source: String = "poll",
    budget suppliedBudget: PasteLandingPrepareBudget? = nil
  ) -> Observation {
    guard let w = watch, w.generation == gen else { return .ended }
    if endIfPastDeadline(generation: gen) { return .ended }
    let target = w.target
    guard ax.isTrusted() else {
      end(.permissionLost)
      return .ended
    }
    guard ax.isProcessRunning(target.pid) else {
      end(.appTerminated)
      return .ended
    }
    let budget = suppliedBudget ?? PasteLandingPrepareBudget(scheduler: scheduler, ax: ax)
    if checkIdentity {
      let activity = ax.destinationActivity(
        pid: target.pid, capturedElement: nil, mode: .full, budget: budget)
      if endIfPastDeadline(generation: gen) { return .ended }
      if budget.isExhaustedOrRefused {
        return recordReadFailure(
          error: .cannotComplete, kind: "budgetExhausted", permitsLostBoxFlush: false,
          generation: gen)
      }
      guard activity != .notActive else {
        end(.focusChanged)
        return .ended
      }
      let focusedResult = ax.focusedElement(
        pid: target.pid, application: target.application, budget: budget)
      if endIfPastDeadline(generation: gen) { return .ended }
      switch focusedResult {
      case .element(let focused):
        if budget.isExhaustedOrRefused {
          return recordReadFailure(
            error: .cannotComplete, kind: "budgetExhausted", permitsLostBoxFlush: false,
            generation: gen)
        }
        if CFEqual(focused, target.element) {
          watch?.focusAwayAtMs = nil
        } else if focusAwayTooLong(generation: gen) {
          end(.focusChanged)
          return .ended
        }
      case .noFocus:
        if budget.isExhaustedOrRefused {
          return recordReadFailure(
            error: .cannotComplete, kind: "budgetExhausted", permitsLostBoxFlush: false,
            generation: gen)
        }
        if focusAwayTooLong(generation: gen) {
          end(.focusChanged)
          return .ended
        }
      case .queryFailed(let error):
        return recordReadFailure(
          error: error, kind: "focusQueryFailed(\(error.rawValue))", permitsLostBoxFlush: false,
          generation: gen)
      }
    }
    let readResult = Self.readText(
      of: target.element, using: target.reader, ax: ax, admit: budget.admit)
    if endIfPastDeadline(generation: gen) { return .ended }
    guard let read = readResult else {
      return recordReadFailure(
        error: .cannotComplete, kind: "budgetExhausted", permitsLostBoxFlush: false,
        generation: gen)
    }
    switch read {
    case .failed(let error):
      if error == .invalidUIElement, checkIdentity, !budget.isExhaustedOrRefused {
        let replaced = replacedBoxRole(of: w, budget: budget)
        if endIfPastDeadline(generation: gen) { return .ended }
        if case .failure(let refusal) = replaced {
          if refusal == .budgetExhausted {
            return recordReadFailure(
              error: .cannotComplete, kind: "budgetExhausted", permitsLostBoxFlush: false,
              generation: gen)
          }
          log?("learn_box_kept reason=\(refusal.rawValue)")
          if refusal == .notATextBox, deferBoxCheck(generation: gen) { return .failed }
        }
        if case .success(let role) = replaced {
          let replacedActivity = ax.destinationActivity(
            pid: target.pid, capturedElement: nil, mode: .full, budget: budget)
          if endIfPastDeadline(generation: gen) { return .ended }
          if budget.isExhaustedOrRefused {
            return recordReadFailure(
              error: .cannotComplete, kind: "budgetExhausted", permitsLostBoxFlush: false,
              generation: gen)
          }
          guard replacedActivity != .notActive else {
            end(.focusChanged)
            return .ended
          }
          log?("learn_box_replaced role=\(role)")
          end(.elementDestroyed)
          return .ended
        }
      }
      return recordReadFailure(
        error: error, kind: "failed(\(error.rawValue))", permitsLostBoxFlush: true, generation: gen)
    case .absent:
      return recordReadFailure(
        error: nil, kind: "absent", permitsLostBoxFlush: true, generation: gen)
    case .notText:
      return recordReadFailure(
        error: nil, kind: "notText", permitsLostBoxFlush: true, generation: gen)
    case .unstable:
      // A person mid-keystroke; the next poll reads a settled field. Three in
      // a row are still a host that cannot be read, and never a lost box.
      return recordReadFailure(
        error: nil, kind: "unstable", permitsLostBoxFlush: false, generation: gen)
    case .tooLong:
      end(.captureUnsupported)
      return .ended
    case .text(let value):
      watch?.consecutiveReadFailures = 0
      watch?.readFailureKinds = []
      watch?.failureRunPermitsLostBoxFlush = true
      if value.isEmpty {
        end(.textboxEmptied)
        return .ended
      }
      switch PastedRegionLocator.locateRegion(in: value, anchors: target.anchors) {
      case .lost:
        #if DEBUG
          Self.logRegionRemoved(
            path: "poll", kind: "anchor_lost", pastedText: target.pastedText,
            report: PastedRegionLocator.missingAnchorReport(in: value, anchors: target.anchors),
            valueUTF16: value.utf16.count)
        #endif
        lastEndDetail = PastedRegionEndDetail(
          region: PastedRegionLocator.missingAnchorReport(in: value, anchors: target.anchors))
        end(.regionRemoved)
        return .ended
      case .ambiguous:
        #if DEBUG
          Self.logAmbiguity(
            path: "poll",
            PastedRegionLocator.ambiguityReport(in: value, anchors: target.anchors))
        #endif
        lastEndDetail = PastedRegionEndDetail(
          region: PastedRegionLocator.ambiguityReport(in: value, anchors: target.anchors))
        end(.anchorAmbiguous)
        return .ended
      case .located(let located):
        let region = located.text
        if region.isEmpty {
          #if DEBUG
            Self.logRegionRemoved(
              path: "poll", kind: "empty_region", pastedText: target.pastedText,
              start: located.start, end: located.end, valueUTF16: value.utf16.count)
          #endif
          // Both landmarks are there and nothing is between them: side
          // `empty_region`, no needle, the field's shape only.
          lastEndDetail = PastedRegionEndDetail(
            region: PastedRegionLocator.report(
              side: "empty_region", needle: [], hits: 0, value: Array(value.utf16)))
          end(.regionRemoved)
          return .ended
        }
        guard region != w.lastRegion else {
          // The same text can sit at a new offset (text inserted before the
          // anchor): the coordinates the caret is compared with follow every
          // good read, changed or not (Codex r32).
          watch?.lastRegionStart = located.start
          watch?.lastRegionEnd = located.end
          watch?.lastValueUTF16Count = value.utf16.count
          // A GOOD unchanged read after a cancelled settle restarts the quiet
          // interval, so an edit is never stranded until the ceiling.
          if w.changedSinceSettled, watch?.settle == nil {
            armSettle(generation: gen, revision: w.changeRevision)
          }
          // #3101: after a WEAK settle, a caret that now leaves the unchanged
          // edit is strong evidence for that same text. The caret deferral
          // deadline is not this check's: it is set aside and restored.
          if w.weakSettleAwaitingUpgrade, !w.changedSinceSettled {
            let deadline = watch?.caretDeadlineMs
            watch?.caretDeadlineMs = nil
            let trigger = settleTrigger(generation: gen, budget: budget)
            watch?.caretDeadlineMs = deadline
            // The caret read took time: an expired watch ends, it does not upgrade.
            if endIfPastDeadline(generation: gen) { return .ended }
            if trigger == .caretLeft, let fresh = watch, fresh.generation == gen,
              fresh.weakSettleAwaitingUpgrade, !fresh.changedSinceSettled
            {
              watch?.weakSettleAwaitingUpgrade = false
              log?("learn_settle_upgraded reason=caret_left")
              fresh.onEvent(.settled(region: fresh.lastRegion, evidence: .strong))
            }
          }
          return .unchanged
        }
        switch PastedRegionLocator.editDistance(pasted: target.renderedText, region: region) {
        case .exceeded:
          lastEndDetail = PastedRegionEndDetail(
            editBudgetRatio: PastedRegionLocator.editBudgetRatio(
              pasted: target.renderedText, region: region))
          end(.editDistanceExceeded)
          return .ended
        case .inconclusive:
          end(.captureUnsupported)
          return .ended
        case .within:
          break
        }
        // The distance computation is bounded but not free; the deadline is
        // checked once more immediately before the state change and emission.
        if endIfPastDeadline(generation: gen) { return .ended }
        watch?.lastRegion = region
        watch?.lastRegionStart = located.start
        watch?.lastRegionEnd = located.end
        watch?.lastValueUTF16Count = value.utf16.count
        watch?.changedSinceSettled = true
        watch?.weakSettleAwaitingUpgrade = false
        watch?.lastChangeAtMs = scheduler.nowMs
        watch?.changeRevision &+= 1
        watch?.caretDeadlineMs = nil
        let revision = watch?.changeRevision ?? 0
        log?("learn_read_changed source=\(source)")
        w.onEvent(.changed(region: region))
        // The client may have called `stop()` from inside the callback.
        guard watch?.generation == gen else { return .ended }
        armSettle(generation: gen, revision: revision)
        return .changed
      }
    }
  }

  /// #3368: whether the watched box was REPLACED, read after its handle answered
  /// `invalidUIElement`: focus is on a different text box of the same process and the same window,
  /// and that box is empty (no text, or only its placeholder). Returns that box's role, or
  /// why not (no state changes either way). Measured in Codex 2026-10-20: a send walks focus through
  /// `AXGroup` and `AXWebArea` to a new empty `AXTextArea` within about 150 ms; only the last one
  /// qualifies, so the earlier reads stay ordinary failures. Leaving for another conversation in
  /// the same window rebuilds the composer the same way (measured in Codex 2026-10-20, a half-typed
  /// fix then New chat); the window title is what tells them apart: a send keeps the conversation
  /// and its title, a switch changes it, so a changed or unreadable title refuses and the
  /// half-typed fix keeps today's weak lost-box path.
  private func replacedBoxRole(
    of w: Watch, budget: PasteLandingPrepareBudget
  ) -> Result<String, ReplacedBoxRefusal> {
    guard let startWindow = w.startWindow, let startTitle = w.startWindowTitle, !startTitle.isEmpty
    else {
      return .failure(.startWindowUnknown)
    }
    let target = w.target
    let focusResult = ax.focusedElement(
      pid: target.pid, application: target.application, budget: budget)
    if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
    guard case .element(let candidate) = focusResult else {
      return .failure(.noFocus)
    }
    guard !CFEqual(candidate, target.element) else { return .failure(.sameElement) }
    guard budget.admit(candidate) else {
      return .failure(
        budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted)
    }
    guard ax.pid(of: candidate) == target.pid else { return .failure(.otherProcess) }
    guard budget.admit(candidate) else {
      return .failure(
        budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted)
    }
    let subroleOutcome = ax.subrole(of: candidate, budget: budget)
    if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
    guard !SelectionReader.isSecureField(subroleOutcome) else {
      return .failure(.secure)
    }
    guard budget.admit(candidate) else {
      return .failure(
        budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted)
    }
    let candidateRole = ax.role(of: candidate, budget: budget)
    if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
    guard let role = candidateRole, role == "AXTextArea" || role == "AXTextField" else {
      return .failure(.notATextBox)
    }
    guard budget.admit(candidate) else {
      return .failure(
        budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted)
    }
    let windowResult = ax.window(of: candidate, budget: budget)
    if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
    guard case .window(let window) = windowResult, CFEqual(window, startWindow) else {
      return .failure(.otherWindow)
    }
    guard budget.admit(window) else {
      return .failure(
        budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted)
    }
    let windowTitle = ax.title(of: window, budget: budget)
    if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
    guard windowTitle == startTitle else { return .failure(.titleChanged) }
    let valueRead = Self.readText(
      of: candidate, using: .value, ax: ax, admit: budget.admit,
      onError: { budget.noteAXError($0) })
    if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
    guard case .text(let value) = valueRead else {
      return .failure(.unreadable)
    }
    // Every replacement confirmation in `.textMarkers` mode must observe an actual whitespace-empty
    // marker read before matching collapsed `AXValue` or placeholder/description attributes.
    if target.reader == .textMarkers {
      let markerRead = Self.readText(
        of: candidate, using: .textMarkers, ax: ax, admit: budget.admit,
        onError: { budget.noteAXError($0) })
      if budget.refusal == .timeoutNotInstalled { return .failure(.timeoutNotInstalled) }
      if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
      guard case .text(let marker) = markerRead else {
        return .failure(.unreadable)
      }
      guard marker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return .failure(.notEmpty)
      }
    }
    // Preserve space-only refusal on `.value`/`.range` (`replacedBoxRefusals`) while trimming
    // whitespace-and-newlines for `.textMarkers`.
    let trimSet: CharacterSet =
      target.reader == .textMarkers ? .whitespacesAndNewlines : .newlines
    let shown = value.trimmingCharacters(in: trimSet)
    if shown.isEmpty { return .success(role) }

    for attribute in [kAXPlaceholderValueAttribute as CFString, kAXDescriptionAttribute as CFString] {
      guard budget.admit(candidate) else {
        return .failure(
          budget.refusal == .timeoutNotInstalled ? .timeoutNotInstalled : .budgetExhausted)
      }
      let placeholder = ax.placeholderAttribute(of: candidate, attribute: attribute, budget: budget)
      if budget.isExhaustedOrRefused { return .failure(.budgetExhausted) }
      if let placeholder, !placeholder.isEmpty,
        placeholder.trimmingCharacters(in: trimSet) == shown
      {
        return .success(role)
      }
    }
    return .failure(.notEmpty)
  }

  /// #3368: focus is mid-way through a rebuilt composer: check again shortly instead of counting
  /// this read, within `boxTransitionChecks`. Returns false when the allowance is spent.
  private func deferBoxCheck(generation gen: UInt64) -> Bool {
    guard let w = watch, w.generation == gen,
      w.boxTransitionChecksUsed < PastedRegionTiming.boxTransitionChecks
    else { return false }
    watch?.boxTransitionChecksUsed += 1
    watch?.boxRecheck?.cancel()
    watch?.boxRecheck = scheduler.schedule(afterMs: PastedRegionTiming.boxTransitionRecheckMs) {
      [weak self] in
      guard let self, self.watch?.generation == gen else { return }
      self.watch?.boxRecheck = nil
      self.evaluate(generation: gen, checkIdentity: true, source: "box_transition")
    }
    return true
  }

  /// Why `replacedBoxRole` kept today's path; a closed set for the log line, never text.
  private enum ReplacedBoxRefusal: String, Error {
    case startWindowUnknown = "start_window_unknown"
    case noFocus = "no_focus"
    case sameElement = "same_element"
    case timeoutNotInstalled = "timeout_not_installed"
    case budgetExhausted = "budget_exhausted"
    case otherProcess = "other_process"
    case secure
    case notATextBox = "not_a_text_box"
    case otherWindow = "other_window"
    case titleChanged = "title_changed"
    case unreadable
    case notEmpty = "not_empty"
  }

  /// Focus is off the watched element inside the same application: the first
  /// such tick starts the grace clock; later ticks compare against it. The
  /// element itself is still read (a popup does not change its value), so a
  /// fix typed through an autocomplete popup is observed normally.
  private func focusAwayTooLong(generation gen: UInt64) -> Bool {
    guard let w = watch, w.generation == gen else { return true }
    let since = w.focusAwayAtMs ?? scheduler.nowMs
    if w.focusAwayAtMs == nil { watch?.focusAwayAtMs = since }
    return scheduler.nowMs - since >= PastedRegionTiming.focusGraceMs
  }

  /// Transient failures are counted; the policy ends the watch after
  /// `maxConsecutiveReadFailures`. A permission code ends it at once. A failed
  /// read is never "unchanged": it cancels the pending quiet interval, which a
  /// later good read restarts.
  /// `permitsLostBoxFlush` is the closed classification of failure sources: a
  /// failed, absent or non-text read OF THE WATCHED BOX is evidence the box
  /// went away; an `unstable` read (a person still typing) and a failed focus
  /// query (the box was never read) are not.
  private func recordReadFailure(
    error: AXError?, kind: String, permitsLostBoxFlush: Bool, generation gen: UInt64
  ) -> Observation {
    guard watch?.generation == gen else { return .ended }
    if let error, Self.endReason(forQueryFailure: error) == .permissionLost {
      end(.permissionLost)
      return .ended
    }
    watch?.settle?.cancel()
    watch?.settle = nil
    watch?.consecutiveReadFailures += 1
    watch?.readFailureKinds.append(kind)
    if !permitsLostBoxFlush { watch?.failureRunPermitsLostBoxFlush = false }
    let failures = watch?.consecutiveReadFailures ?? 0
    log?(
      "learn_read_failed n=\(failures)/\(PastedRegionTiming.maxConsecutiveReadFailures) kind=\(kind) pending_fix=\(watch?.changedSinceSettled ?? false)"
    )
    if failures >= PastedRegionTiming.maxConsecutiveReadFailures {
      // A box that stopped answering right after a good read saw the fix is
      // a send in another shape (see `flushesPendingEdit`).
      end(.captureUnsupported, lostBoxFlush: watch?.failureRunPermitsLostBoxFlush ?? false)
      return .ended
    }
    return .failed
  }

  /// Settling is a fresh observation, not a memory: the timer re-validates
  /// the deadline, permission, process, active application, focused element
  /// and the value, and settles only when that read still equals the text it
  /// was armed for. A newer change re-arms with a newer revision, so an
  /// obsolete timer that still fires settles nothing.
  private func armSettle(generation gen: UInt64, revision: UInt64) {
    watch?.settle?.cancel()
    watch?.settle = scheduler.schedule(afterMs: PastedRegionTiming.settleMs) { [weak self] in
      guard let self, let w = self.watch, w.generation == gen, w.changeRevision == revision,
        w.changedSinceSettled
      else { return }
      // This timer has fired; a fresh interval must be armed explicitly.
      self.watch?.settle = nil
      let settleBudget = PasteLandingPrepareBudget(scheduler: self.scheduler, ax: self.ax)
      guard
        self.evaluate(
          generation: gen, checkIdentity: true, source: "settle", budget: settleBudget)
          == .unchanged,
        let fresh = self.watch, fresh.generation == gen, fresh.changeRevision == revision,
        fresh.changedSinceSettled
      else { return }
      if self.endIfPastDeadline(generation: gen) { return }
      let trigger = self.settleTrigger(generation: gen, budget: settleBudget)
      // The caret read is another pair of AX calls: the ceiling may have
      // passed meanwhile (Codex r32).
      if self.endIfPastDeadline(generation: gen) { return }
      guard let trigger else {
        // Still editing (caret inside or right after the changed span, or a
        // selection over it): the quiet interval is re-armed, bounded by
        // `caretCapMs` from the first deferral of this revision.
        self.armSettle(generation: gen, revision: revision)
        return
      }
      self.watch?.changedSinceSettled = false
      self.watch?.caretDeadlineMs = nil
      self.watch?.settle?.cancel()
      self.watch?.settle = nil
      self.watch?.weakSettleAwaitingUpgrade = trigger.evidence == .weak
      self.log?("learn_settle trigger=\(trigger.rawValue)")
      fresh.onEvent(.settled(region: fresh.lastRegion, evidence: trigger.evidence))
    }
  }

  /// Why a quiet interval was allowed to settle; nil means "still editing,
  /// wait". Internal, for tests and the log line; no telemetry (Codex r30).
  package enum SettleTrigger: String, Sendable, Equatable {
    /// The caret (or selection) is outside the changed span.
    case caretLeft
    /// `caretCapMs` elapsed since the first deferral of this revision.
    case cap
    /// The selected range could not be used: unavailable, negative,
    /// overflowing or past the field's last good length. Today's quiet-only
    /// rule. (Focus elsewhere or a failed focus query WAIT instead.)
    case fallbackQuiet

    /// #3101: only a caret that left the edit says the edit is finished.
    package var evidence: SettleEvidence {
      switch self {
      case .caretLeft: return .strong
      case .cap, .fallbackQuiet: return .weak
      }
    }
  }

  /// The decision table (Codex r30 §D), evaluated when the quiet interval has
  /// elapsed and the value read unchanged. The focused element is resolved
  /// AGAIN and the range read from that fresh handle: a stored handle can
  /// report a stale zero (accessibility-macos.md). Focus temporarily on
  /// another element of the same app (an autocomplete popup), no focus, or a
  /// failed second focus query all wait; the existing focus grace ends the
  /// watch if focus stays away, and `caretCapMs` bounds every wait.
  private func settleTrigger(
    generation gen: UInt64, budget: PasteLandingPrepareBudget
  ) -> SettleTrigger? {
    guard let w = watch, w.generation == gen else { return nil }
    let now = scheduler.nowMs
    if let deadline = w.caretDeadlineMs, now >= deadline { return .cap }
    var resolvedTrigger: SettleTrigger? = nil
    var deferStillEditing = false
    if budget.isExhaustedOrRefused {
      deferStillEditing = true
    } else {
      switch ax.focusedElement(pid: w.target.pid, application: w.target.application, budget: budget) {
      case .element(let focused)
      where !budget.isExhaustedOrRefused && CFEqual(focused, w.target.element):
        guard budget.admit(focused) else {
          deferStillEditing = true
          break
        }
        let range = ax.selectedRange(of: focused, using: w.target.reader, budget: budget)
        if budget.isExhaustedOrRefused {
          deferStillEditing = true
          break
        }
        switch range {
        case .unavailable:
          resolvedTrigger = .fallbackQuiet
        case .range(let location, let length):
          // A foreign implementation's range: negative, overflowing or past the
          // field's last good length is malformed, never "outside".
          guard location >= 0, length >= 0 else {
            resolvedTrigger = .fallbackQuiet
            break
          }
          let (selectionEnd, overflow) = location.addingReportingOverflow(length)
          guard !overflow, selectionEnd <= w.lastValueUTF16Count else {
            resolvedTrigger = .fallbackQuiet
            break
          }
          let envelope = PastedRegionLocator.changedEnvelope(
            pasted: w.target.renderedText, region: w.lastRegion)
          let spanStart = w.lastRegionStart + envelope.lowerBound
          let spanEnd = w.lastRegionStart + envelope.upperBound
          let stillEditing: Bool
          if length == 0 {
            // A caret inside the span, or immediately after it (typing appends there).
            stillEditing = location >= spanStart && location <= spanEnd
          } else {
            // A selection that overlaps the span.
            stillEditing = location < spanEnd && selectionEnd > spanStart
          }
          if stillEditing {
            deferStillEditing = true
          } else {
            resolvedTrigger = .caretLeft
          }
        }
      case .element, .noFocus:
        // Focus is elsewhere in the same app for now (a popup): wait; the poll's
        // focus grace decides whether it stays away.
        deferStillEditing = true
      case .queryFailed(let error):
        if error == .cannotComplete { budget.noteAXError(error) }
        deferStillEditing = true
      }
    }
    if let resolvedTrigger { return resolvedTrigger }
    guard deferStillEditing else { return nil }
    // The AX calls above took time: re-sample before deciding/initializing the cap so repeated
    // exhausted ticks never bypass `caretCapMs`.
    let afterCaretRead = scheduler.nowMs
    if let deadline = w.caretDeadlineMs, afterCaretRead >= deadline { return .cap }
    if w.caretDeadlineMs == nil {
      watch?.caretDeadlineMs = afterCaretRead + PastedRegionTiming.caretCapMs
    }
    return nil
  }

  package func finish(_ reason: PastedRegionEndReason) {
    guard let w = watch else { return }
    // One fresh read before the flush: on a poll-only host the cached region
    // can be half a word typed since the last poll (cloud review of #3090).
    // The read may itself end the watch (the box emptied, the region gone);
    // then that end, already delivered, stands and there is nothing to do.
    _ = evaluate(generation: w.generation, checkIdentity: true, source: "finish")
    guard watch != nil else { return }
    end(reason)
  }

  /// A pending edit (changed, not yet settled) is flushed as one `.settled`
  /// before the `.ended` when the reason `flushesPendingEdit` and the edit is
  /// at least `reason.minimumPendingEditAgeMs` old, so a fix typed and sent
  /// inside the quiet interval is still judged while a half-typed word caught
  /// by a poll right before an app switch is not. The watcher keeps answering a burst after `.ended` (it drops
  /// answers only for a cancelled or superseded watch), which is what makes
  /// the flush worth emitting.
  /// `lostBoxFlush` is the observer's own send-shaped verdict for
  /// `captureUnsupported` (three failed reads of the box after a good read
  /// saw the fix); every other reason decides by `flushesPendingEdit` alone.
  /// A lost box is weaker evidence than an emptied one (three failures can
  /// also be a wedged host under a person still typing), so it carries the
  /// same `flushMinQuietMs` floor as a focus change; poll-driven failures
  /// take about 2.25 s, well past it (Codex r28).
  private func end(_ reason: PastedRegionEndReason, lostBoxFlush: Bool = false) {
    guard let w = watch else { return }
    let minimumAgeMs =
      lostBoxFlush ? PastedRegionTiming.flushMinQuietMs : reason.minimumPendingEditAgeMs
    let flush =
      (reason.flushesPendingEdit || lostBoxFlush) && w.changedSinceSettled && !w.lastRegion.isEmpty
      && w.lastRegion != w.target.renderedText
      && scheduler.nowMs - w.lastChangeAtMs >= minimumAgeMs
    // #3101: text a WEAK settle already delivered, unchanged since, now ends in
    // a strong way (a send, the next dictation): deliver it again as strong.
    // Every strong end upgrades, including a removed, doubled or rewritten
    // region: a chat send that leaves the composer's placeholder (Discord)
    // arrives as regionRemoved or editDistanceExceeded. When it was a rewrite
    // instead, the upgrade saves only what main already saved at the weak
    // settle, so it is never worse than main (cloud review of PR #3333).
    let upgrade =
      !flush && w.weakSettleAwaitingUpgrade && !w.changedSinceSettled
      && reason.pendingEvidence == .strong && !w.lastRegion.isEmpty
    stop()
    if lostBoxFlush {
      log?(
        "learn_lost_box reason=\(reason.rawValue) flushed=\(flush) reads=\(w.readFailureKinds.joined(separator: ","))"
      )
    }
    // A lost box is three failed reads, not a proven send: weak (#3101).
    let evidence: SettleEvidence? = lostBoxFlush ? .weak : reason.pendingEvidence
    if flush, let evidence { w.onEvent(.settled(region: w.lastRegion, evidence: evidence)) }
    if upgrade {
      log?("learn_settle_upgraded reason=\(reason.rawValue)")
      w.onEvent(.settled(region: w.lastRegion, evidence: .strong))
    }
    w.onEvent(.ended(reason))
  }
}

// MARK: - Production seams

/// `Task`-backed one-shot timers on the main actor.
@MainActor
package final class TaskPastedRegionScheduler: PastedRegionScheduling {
  package init() {}

  @MainActor private final class Work: PastedRegionScheduledWork {
    var task: Task<Void, Never>?
    func cancel() { task?.cancel() }
  }

  private let epoch = ContinuousClock.now

  package var nowMs: Int {
    let elapsed = ContinuousClock.now - epoch
    return Int(elapsed.components.seconds) * 1000
      + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
  }

  package func schedule(afterMs: Int, _ action: @escaping @MainActor () -> Void)
    -> any PastedRegionScheduledWork
  {
    let work = Work()
    work.task = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(afterMs))
      guard !Task.isCancelled else { return }
      action()
    }
    return work
  }
}

/// The real Accessibility calls. Every read is bounded by the messaging timeout
/// the caller set on the handle; nothing here mutates the destination except
/// the documented Electron opt-in.
@MainActor
package final class LivePastedRegionAXOperations: PastedRegionAXOperations {
  package struct ObserverOperations {
    package var onCreateAttempt: (@MainActor () -> Void)?
    package var onAddAttempt: (@MainActor () -> Void)?
    package var beforeRemoveHook: (@Sendable () -> Void)?

    package init(
      onCreateAttempt: (@MainActor () -> Void)? = nil,
      onAddAttempt: (@MainActor () -> Void)? = nil,
      beforeRemoveHook: (@Sendable () -> Void)? = nil
    ) {
      self.onCreateAttempt = onCreateAttempt
      self.onAddAttempt = onAddAttempt
      self.beforeRemoveHook = beforeRemoveHook
    }
  }

  private let observerOperations: ObserverOperations

  package init(observerOperations: ObserverOperations = ObserverOperations()) {
    self.observerOperations = observerOperations
  }

  package func isTrusted() -> Bool { AXIsProcessTrusted() }

  package func isProcessRunning(_ pid: pid_t) -> Bool {
    // `kill(pid, 0)` answers "does this pid exist and may I signal it" without
    // sending anything. ESRCH is the only "gone" answer; EPERM is alive.
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    // -1 with EPERM is a live process we may not signal; ESRCH is gone.
    return errno == EPERM
  }

  package func applicationElement(pid: pid_t) -> AXUIElement {
    AXUIElementCreateApplication(pid)
  }

  package func focusedElement(pid: pid_t) -> PastedRegionFocus {
    switch PasteService.focusedElement(pid: pid) {
    case .element(let element): return .element(element)
    case .none: return .noFocus
    case .queryFailed(let error): return .queryFailed(error)
    }
  }

  package func focusedElement(
    pid: pid_t, application: AXUIElement, budget: PasteLandingPrepareBudget
  ) -> PastedRegionFocus {
    guard budget.admit(application) else { return .queryFailed(.cannotComplete) }
    return focusedElement(ofApplication: application, budget: budget)
  }

  package func setMessagingTimeout(_ element: AXUIElement, seconds: Double) -> Bool {
    AXUIElementSetMessagingTimeout(element, Float(seconds)) == .success
  }

  /// The front application's pid: a local `NSWorkspace` read, no Accessibility call. Private: no
  /// decision reads it except through `destinationActivity` (#3423).
  private static func frontPID() -> pid_t? {
    NSWorkspace.shared.frontmostApplication?.processIdentifier
  }

  /// The applications that may hold keyboard input now, front first, then the confirmed focus
  /// owner (#3423). The learning watcher's supplier; at most one bounded focus read per call, and
  /// none when the front app is the destination's.
  package static func activeApplications(destinationBundleID: String?) -> [ActiveApplication] {
    let front = NSWorkspace.shared.frontmostApplication.map {
      ActiveApplication(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, isFocusOwner: false)
    }
    return DestinationActivityEvaluator.activeApplications(
      front: front, destinationBundleID: destinationBundleID,
      focus: {
        PasteService.readKeyboardFocus(cap: PasteService.keyboardFocusReadCapSeconds, admit: nil)
      },
      application: { pid in
        NSRunningApplication(processIdentifier: pid).map {
          ActiveApplication(pid: pid, bundleID: $0.bundleIdentifier, isFocusOwner: true)
        }
      })
  }

  /// One bounded system-wide read (`PasteService.readKeyboardFocus`): at most
  /// `keyboardFocusReadCapSeconds`, less when `budget` has less left; a spent budget reads nothing.
  package func keyboardFocusRead(budget: PasteLandingPrepareBudget?) -> KeyboardFocusRead {
    var admit: (@MainActor (AXUIElement, Double) -> Bool)?
    if let budget {
      admit = { handle, cap in budget.admit(handle, cappedAt: cap) }
    }
    return PasteService.readKeyboardFocus(
      cap: PasteService.keyboardFocusReadCapSeconds, admit: admit,
      onFailure: { error in budget?.noteAXError(error) })
  }

  package func destinationActivity(
    pid: pid_t, capturedElement: AXUIElement?, mode: DestinationActivityMode,
    budget: PasteLandingPrepareBudget?
  ) -> DestinationActivity {
    DestinationActivityEvaluator.evaluate(
      pid: pid, capturedElement: capturedElement, mode: mode, front: Self.frontPID,
      focus: { self.keyboardFocusRead(budget: budget) })
  }

  package func destinationSwitchToken(pid: pid_t, budget: PasteLandingPrepareBudget?)
    -> DestinationSwitchToken
  {
    DestinationActivityEvaluator.switchToken(
      pid: pid, front: Self.frontPID, focus: { self.keyboardFocusRead(budget: budget) })
  }

  package func subrole(of element: AXUIElement) -> SelectionReader.SubroleOutcome {
    subrole(of: element, budget: nil)
  }

  package func subrole(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> SelectionReader.SubroleOutcome
  {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &ref)
    if error == .cannotComplete { budget?.noteAXError(error) }
    return SelectionReader.resolveSubrole(error: error, value: ref)
  }

  // The Electron opt-in has one owner (#3986); this adapter keeps the seam its tests fake.
  package func supportsManualAccessibility(_ application: AXUIElement) -> Bool? {
    supportsManualAccessibility(application, budget: nil)
  }

  package func supportsManualAccessibility(
    _ application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> Bool? {
    let result = AccessibilityWake.supportsManualAccessibilityResult(application)
    if result.error == .cannotComplete { budget?.noteAXError(result.error) }
    return result.supported
  }

  package func enableManualAccessibility(_ application: AXUIElement) -> Bool {
    enableManualAccessibility(application, budget: nil)
  }

  package func enableManualAccessibility(
    _ application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> Bool {
    let result = AccessibilityWake.enableManualAccessibilityResult(application)
    if result.error == .cannotComplete { budget?.noteAXError(result.error) }
    return result.enabled
  }

  package func selectedRange(of element: AXUIElement) -> PastedRegionSelectedRange {
    selectedRange(of: element, budget: nil)
  }

  package func selectedRange(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> PastedRegionSelectedRange
  {
    guard
      let range = PasteService.selectedRange(
        of: element, onError: { error in budget?.noteAXError(error) })
    else { return .unavailable }
    return .range(location: range.location, length: range.length)
  }

  static let selectedTextMarkerRangeAttribute = "AXSelectedTextMarkerRange" as CFString

  package func selectedRange(
    of element: AXUIElement, using reader: PastedRegionTextReader,
    budget: PasteLandingPrepareBudget?
  ) -> PastedRegionSelectedRange {
    switch reader {
    case .value, .range:
      return selectedRange(of: element, budget: budget)
    case .textMarkers:
      return selectedMarkerRange(of: element, budget: budget)
    }
  }

  /// Reads the caret or selection directly in `.textMarkers` UTF-16 coordinates (`#5791`).
  /// Never falls back to `kAXSelectedTextRangeAttribute`, which reflects collapsed `AXValue`.
  private func selectedMarkerRange(
    of element: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> PastedRegionSelectedRange {
    func markerRange(_ value: CFTypeRef?) -> AXTextMarkerRange? {
      guard let value, CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
      return unsafeDowncast(value, to: AXTextMarkerRange.self)
    }
    guard budget?.admit(element) ?? true else { return .unavailable }
    let wholeBefore: AXTextMarkerRange
    switch textMarkerRange(of: element) {
    case .range(let ref):
      guard let range = markerRange(ref) else { return .unavailable }
      wholeBefore = range
    case .absent:
      return .unavailable
    case .failed(let error):
      budget?.noteAXError(error)
      return .unavailable
    }

    guard budget?.admit(element) ?? true else { return .unavailable }
    var selectedRef: CFTypeRef?
    let selectedError = AXUIElementCopyAttributeValue(
      element, Self.selectedTextMarkerRangeAttribute, &selectedRef)
    if selectedError == .cannotComplete { budget?.noteAXError(selectedError) }
    guard selectedError == .success, let selRange = markerRange(selectedRef) else {
      return .unavailable
    }

    let docStart = AXTextMarkerRangeCopyStartMarker(wholeBefore)
    let selStart = AXTextMarkerRangeCopyStartMarker(selRange)
    let selEnd = AXTextMarkerRangeCopyEndMarker(selRange)

    let location: Int
    if CFEqual(docStart, selStart) {
      location = 0
    } else {
      guard budget?.admit(element) ?? true else { return .unavailable }
      let prefixRange = AXTextMarkerRangeCreate(nil, docStart, selStart)
      switch string(of: element, textMarkerRange: prefixRange) {
      case .text(let prefix):
        location = prefix.utf16.count
        guard location <= PastedRegionTiming.maxValueUTF16 else { return .unavailable }
      case .failed(let error):
        budget?.noteAXError(error)
        return .unavailable
      case .absent, .notText, .tooLong, .unstable:
        return .unavailable
      }
    }

    let length: Int
    if CFEqual(selStart, selEnd) {
      length = 0
    } else {
      guard budget?.admit(element) ?? true else { return .unavailable }
      switch string(of: element, textMarkerRange: selRange) {
      case .text(let selected):
        length = selected.utf16.count
        let (selectionEnd, overflow) = location.addingReportingOverflow(length)
        guard !overflow, selectionEnd <= PastedRegionTiming.maxValueUTF16 else {
          return .unavailable
        }
      case .failed(let error):
        budget?.noteAXError(error)
        return .unavailable
      case .absent, .notText, .tooLong, .unstable:
        return .unavailable
      }
    }

    guard budget?.admit(element) ?? true else { return .unavailable }
    switch textMarkerRange(of: element) {
    case .range(let wholeAfter):
      guard CFEqual(wholeAfter, wholeBefore) else { return .unavailable }
    case .absent:
      return .unavailable
    case .failed(let error):
      budget?.noteAXError(error)
      return .unavailable
    }

    return .range(location: location, length: length)
  }

  package func readValue(of element: AXUIElement) -> PastedRegionValueRead {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref)
    switch error {
    case .success:
      guard let value = ref else { return .absent }
      guard CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String else {
        return .notText
      }
      return .text(text)
    case .noValue, .attributeUnsupported:
      return .absent
    default:
      return .failed(error)
    }
  }

  package func characterCount(of element: AXUIElement) -> PastedRegionCountRead {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(
      element, kAXNumberOfCharactersAttribute as CFString, &ref)
    switch error {
    case .success:
      // A foreign implementation may answer with anything; only a number counts.
      guard let value = ref, CFGetTypeID(value) == CFNumberGetTypeID(),
        let count = value as? Int
      else { return .absent }
      return .count(count)
    case .noValue, .attributeUnsupported, .notImplemented:
      // `.notImplemented` here is the host not implementing THIS attribute:
      // a process without Accessibility never reaches a range read, because
      // the focus query before it would have failed (second-pass review of
      // #3073). The value read keeps its older mapping.
      return .absent
    default:
      return .failed(error)
    }
  }

  package func string(of element: AXUIElement, location: Int, length: Int)
    -> PastedRegionValueRead
  {
    guard location >= 0, length >= 0 else { return .absent }
    var range = CFRange(location: location, length: length)
    guard let rangeValue = AXValueCreate(.cfRange, &range) else { return .absent }
    var ref: CFTypeRef?
    let error = AXUIElementCopyParameterizedAttributeValue(
      element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &ref)
    switch error {
    case .success:
      guard let value = ref else { return .absent }
      guard CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String else {
        return .notText
      }
      return .text(text)
    case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented:
      return .absent
    default:
      return .failed(error)
    }
  }

  package func title(of element: AXUIElement) -> String? {
    title(of: element, budget: nil)
  }

  package func title(of element: AXUIElement, budget: PasteLandingPrepareBudget?) -> String? {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &ref)
    if error == .cannotComplete { budget?.noteAXError(error) }
    guard error == .success, let value = ref, CFGetTypeID(value) == CFStringGetTypeID()
    else { return nil }
    return value as? String
  }

  package func placeholderTexts(of element: AXUIElement) -> [String] {
    [kAXPlaceholderValueAttribute as CFString, kAXDescriptionAttribute as CFString].compactMap {
      placeholderAttribute(of: element, attribute: $0, budget: nil)
    }
  }

  package func placeholderAttribute(
    of element: AXUIElement, attribute: CFString, budget: PasteLandingPrepareBudget?
  ) -> String? {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, attribute, &ref)
    if error == .cannotComplete { budget?.noteAXError(error) }
    guard error == .success, let value = ref, CFGetTypeID(value) == CFStringGetTypeID()
    else { return nil }
    return value as? String
  }

  package func role(of element: AXUIElement) -> String? {
    role(of: element, budget: nil)
  }

  package func role(of element: AXUIElement, budget: PasteLandingPrepareBudget?) -> String? {
    switch roleRead(of: element) {
    case .role(let value):
      return value
    case .failed(let error):
      if error == .cannotComplete { budget?.noteAXError(error) }
      return nil
    }
  }

  package func roleRead(of element: AXUIElement) -> PastedRegionRoleRead {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &ref)
    switch error {
    case .success:
      guard let value = ref, CFGetTypeID(value) == CFStringGetTypeID() else {
        return .role(nil)
      }
      return .role(value as? String)
    case .noValue, .attributeUnsupported, .notImplemented:
      return .role(nil)
    default:
      return .failed(error)
    }
  }

  static let textMarkerRangeForElementAttribute = "AXTextMarkerRangeForUIElement" as CFString
  static let stringForTextMarkerRangeAttribute = "AXStringForTextMarkerRange" as CFString

  package func textMarkerRange(of element: AXUIElement) -> PastedRegionMarkerRangeRead {
    var ref: CFTypeRef?
    let error = AXUIElementCopyParameterizedAttributeValue(
      element, Self.textMarkerRangeForElementAttribute, element, &ref)
    switch error {
    case .success:
      guard let range = ref else { return .absent }
      return .range(range)
    case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented:
      return .absent
    default:
      return .failed(error)
    }
  }

  package func string(of element: AXUIElement, textMarkerRange: CFTypeRef)
    -> PastedRegionValueRead
  {
    var ref: CFTypeRef?
    let error = AXUIElementCopyParameterizedAttributeValue(
      element, Self.stringForTextMarkerRangeAttribute, textMarkerRange, &ref)
    switch error {
    case .success:
      guard let value = ref else { return .absent }
      guard CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String else {
        return .notText
      }
      return .text(text)
    case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented:
      return .absent
    default:
      return .failed(error)
    }
  }

  package func focusedElement(ofApplication application: AXUIElement) -> PastedRegionFocus {
    focusedElement(ofApplication: application, budget: nil)
  }

  package func focusedElement(
    ofApplication application: AXUIElement, budget: PasteLandingPrepareBudget?
  ) -> PastedRegionFocus {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(
      application, kAXFocusedUIElementAttribute as CFString, &ref)
    if error == .cannotComplete { budget?.noteAXError(error) }
    // The same mapping as `PasteService.focusedElement`: `.noValue` is the ordinary unfocused
    // answer; a successful call with nothing usable is an absence, not a failure.
    if PasteService.isUnfocusedResponse(error) { return .noFocus }
    guard error == .success else { return .queryFailed(error) }
    guard let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .noFocus }
    return .element(value as! AXUIElement)
  }

  package func pid(of element: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    return AXUIElementGetPid(element, &pid) == .success ? pid : nil
  }

  package func window(of element: AXUIElement) -> PastedRegionWindowRead {
    window(of: element, budget: nil)
  }

  package func window(of element: AXUIElement, budget: PasteLandingPrepareBudget?)
    -> PastedRegionWindowRead
  {
    let result = Self.windowRead(element, attribute: kAXWindowAttribute as CFString)
    if case .failed(let error) = result, error == .cannotComplete { budget?.noteAXError(error) }
    return result
  }

  package func focusedWindow(of application: AXUIElement) -> PastedRegionWindowRead {
    Self.windowRead(application, attribute: kAXFocusedWindowAttribute as CFString)
  }

  private static func windowRead(_ handle: AXUIElement, attribute: CFString)
    -> PastedRegionWindowRead
  {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(handle, attribute, &ref)
    switch error {
    case .success:
      guard let value = ref else { return .absent }
      guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return .notElement }
      return .window(value as! AXUIElement)
    case .noValue, .attributeUnsupported:
      return .absent
    default:
      return .failed(error)
    }
  }

  package func registerLanding(
    pid: pid_t, element: AXUIElement?, application: AXUIElement,
    admit: @MainActor (AXUIElement) -> Bool,
    handler: @escaping @MainActor (PastedRegionAXNotification, AXUIElement) -> Void
  ) -> (any PastedRegionAXRegistration)? {
    Registration.make(
      pid: pid, element: element, admit: admit,
      observerOperations: observerOperations, handler: handler)
  }

  /// One `AXObserver` per watch. The C callback receives the registration as
  /// its refcon and hops to the main actor; the run-loop source is added to
  /// the MAIN run loop, so callbacks arrive on the main thread.
  package func register(
    pid: pid_t, element: AXUIElement, application: AXUIElement,
    handler: @escaping @MainActor (PastedRegionAXNotification) -> Void
  ) -> (any PastedRegionAXRegistration)? {
    register(
      pid: pid, element: element, application: application,
      admit: { self.setMessagingTimeout($0, seconds: PasteService.axMessagingTimeoutSeconds) },
      handler: handler)
  }

  package func register(
    pid: pid_t, element: AXUIElement, application: AXUIElement,
    admit: @MainActor (AXUIElement) -> Bool,
    handler: @escaping @MainActor (PastedRegionAXNotification) -> Void
  ) -> (any PastedRegionAXRegistration)? {
    Registration.make(
      pid: pid, element: element, admit: admit,
      observerOperations: observerOperations, handler: { kind, _ in handler(kind) })
  }

  private struct ObserverRemovalPayload: @unchecked Sendable {
    let observer: AXObserver
    let removals: [(AXUIElement, CFString)]
    let beforeRemoveHook: (@Sendable () -> Void)?
  }

  @MainActor
  final class Registration: PastedRegionAXRegistration {
    private static let teardownQueue = DispatchQueue(
      label: "com.enviouswispr.ax-observer-teardown", qos: .userInitiated)

    private let observer: AXObserver
    private var handler: (@MainActor (PastedRegionAXNotification, AXUIElement) -> Void)?
    private var registered: [(AXUIElement, CFString)] = []
    private var sourceAdded = false
    private let beforeRemoveHook: (@Sendable () -> Void)?

    private init(observer: AXObserver, beforeRemoveHook: (@Sendable () -> Void)?) {
      self.observer = observer
      self.beforeRemoveHook = beforeRemoveHook
    }

    /// `admit` is asked before each `AXObserverAddNotification` using registration-owned handles
    /// so teardown never shares a handle with a subsequent watch. If a distinct field handle cannot
    /// be verified within budget, element notifications are skipped in favor of app-only partial
    /// registration + polling.
    static func make(
      pid: pid_t, element: AXUIElement?,
      admit: @MainActor (AXUIElement) -> Bool,
      observerOperations: ObserverOperations = ObserverOperations(),
      handler: @escaping @MainActor (PastedRegionAXNotification, AXUIElement) -> Void
    ) -> Registration? {
      let registrationApp = AXUIElementCreateApplication(pid)
      guard admit(registrationApp) else { return nil }
      var registrationField: AXUIElement? = nil
      if let sourceElement = element, admit(registrationApp) {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
          registrationApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
          let focusedValue = focusedRef,
          CFGetTypeID(focusedValue) == AXUIElementGetTypeID()
        {
          // swift-format-ignore: NeverForceUnwrap — guarded by CFGetTypeID check above.
          let candidate = focusedValue as! AXUIElement
          if CFEqual(candidate, sourceElement), candidate !== sourceElement {
            registrationField = candidate
          }
        }
      }
      guard admit(registrationApp) else { return nil }
      observerOperations.onCreateAttempt?()
      var observerRef: AXObserver?
      let created = AXObserverCreate(pid, Registration.callback, &observerRef)
      guard created == .success, let observer = observerRef else { return nil }
      let registration = Registration(
        observer: observer, beforeRemoveHook: observerOperations.beforeRemoveHook)
      registration.handler = handler
      let refcon = Unmanaged.passUnretained(registration).toOpaque()
      let wanted = PastedRegionRegistrationPlan.wanted(
        element: registrationField, application: registrationApp)
      registration.registered = PastedRegionRegistrationPlan.register(wanted, admit: admit) {
        target, kind in
        observerOperations.onAddAttempt?()
        return AXObserverAddNotification(observer, target, Self.name(of: kind), refcon) == .success
      }.map { ($0.0, Self.name(of: $0.1)) }
      guard !registration.registered.isEmpty else { return nil }
      CFRunLoopAddSource(
        CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), CFRunLoopMode.defaultMode)
      registration.sourceAdded = true
      return registration
    }

    private static let callback: AXObserverCallback = { _, element, notification, refcon in
      guard let refcon else { return }
      guard let kind = Registration.kind(of: notification as String) else { return }
      // The source lives on the main run loop, so this is the main thread. The
      // pointer is handed across the isolation boundary once, here, and read
      // only inside the main-actor block (`extract-before-assumeisolated`).
      nonisolated(unsafe) let opaque = refcon
      nonisolated(unsafe) let named = element
      MainActor.assumeIsolated {
        let registration = Unmanaged<Registration>.fromOpaque(opaque).takeUnretainedValue()
        registration.handler?(kind, named)
      }
    }

    var registeredNotifications: Set<PastedRegionAXNotification> {
      Set(registered.compactMap { Self.kind(of: $0.1 as String) })
    }

    private static func kind(of name: String) -> PastedRegionAXNotification? {
      switch name {
      case kAXValueChangedNotification: .valueChanged
      case kAXUIElementDestroyedNotification: .elementDestroyed
      case kAXFocusedUIElementChangedNotification: .focusedElementChanged
      default: nil
      }
    }

    private static func name(of kind: PastedRegionAXNotification) -> CFString {
      switch kind {
      case .valueChanged: kAXValueChangedNotification as CFString
      case .elementDestroyed: kAXUIElementDestroyedNotification as CFString
      case .focusedElementChanged: kAXFocusedUIElementChangedNotification as CFString
      }
    }

    func invalidate() {
      guard handler != nil || sourceAdded || !registered.isEmpty else { return }
      // Detach the run-loop source and clear `handler` synchronously on @MainActor FIRST so no
      // queued or future callback can dereference the retired watch. Remote Mach IPC removal then
      // runs asynchronously on `teardownQueue` using strongly owned detached handles (#5015
      // ENVIOUSWISPR-BX).
      handler = nil
      if sourceAdded {
        CFRunLoopRemoveSource(
          CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), CFRunLoopMode.defaultMode)
        sourceAdded = false
      }
      let removals = registered
      registered.removeAll()
      guard !removals.isEmpty else { return }
      let payload = ObserverRemovalPayload(
        observer: observer, removals: removals, beforeRemoveHook: beforeRemoveHook)
      Self.teardownQueue.async {
        payload.beforeRemoveHook?()
        for (target, name) in payload.removals {
          _ = AXObserverRemoveNotification(payload.observer, target, name)
        }
      }
    }
  }
}
