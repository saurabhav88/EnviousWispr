import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation
import os

// MARK: - KernelFinalizationWiring (epic #827, PR-4 §3.3, §3.6)
//
// Assembles the kernel's post-ASR seams. `RecordingSessionKernel` takes its
// finalization as three narrow closures (`processText` / `store` / `deliver`)
// plus a logical clock (`currentTick` / `sleepTicks`). This helper builds them
// from the real text-processing / storage / paste types — the documented,
// single-unit-reviewable home for the run -> store -> deliver wiring, so the
// App's kernel construction site does not grow a 40-line closure literal.
//
// This is the sole production finalization path. Its contracts run directly
// against these closures (`TextProcessingRunner` / `TranscriptStore` /
// `PasteCascadeExecutor`) in `KernelFinalizationWiringTests`.

/// #4930 phase 2: the publication a finished dictation's History commit made. A later delivery
/// refresh of that row is valid only while its token is still the live one for the row.
package struct FinishedTakePublication: Equatable, Sendable {
  package let rowID: UUID
  package let pending: Bool
  package let token: UInt64
  /// How long this take's commit queued and ran, measured on a monotonic clock. It travels with
  /// the publication, which the wiring sets only for the originating take.
  package let timing: HistoryCommitTiming?

  package init(rowID: UUID, pending: Bool, token: UInt64, timing: HistoryCommitTiming? = nil) {
    self.rowID = rowID
    self.pending = pending
    self.token = token
    self.timing = timing
  }
}

/// #4930 phase 2: a failed commit that ran, with its measured intervals. The store step unwraps it:
/// the error keeps its own classification and the timing goes to the take's outcome.
package struct HistoryCommitFailure: Error {
  package let underlying: any Error
  package let timing: HistoryCommitTiming

  package init(underlying: any Error, timing: HistoryCommitTiming) {
    self.underlying = underlying
    self.timing = timing
  }
}

/// #4930 phase 2: the two intervals of a finished take's History commit, in whole milliseconds.
package struct HistoryCommitTiming: Equatable, Sendable {
  /// Admission to the command starting: the paste's wait behind earlier History commands.
  package let queueMs: Int
  /// The command starting to its result.
  package let commitMs: Int

  package init(queueMs: Int, commitMs: Int) {
    self.queueMs = queueMs
    self.commitMs = commitMs
  }
}

/// #4930 phase 2: what History's admitted commit answered for a finished dictation.
package enum FinishedTakeCommit: Sendable {
  case saved(FinishedTakePublication)
  case savedPending(FinishedTakePublication)
  case failed(any Error)
}

/// The app's History seam for a finished dictation: writes the row (`pending` for an Escape
/// Recovery row) as one History command and answers once it landed. Supplied by AppKit.
package typealias HistoryCommit =
  @MainActor (_ transcript: Transcript, _ pending: Bool) async -> FinishedTakeCommit

/// The polish/storage side-channel (PR-4 §3.3). The kernel's three closures
/// thread only a `String`; this reference carries the raw / polished split and
/// the polish metadata the `store` closure and the driver need. `@Observable`
/// so a driver reading `transcript` / `polishNotice` from it tracks changes.
@MainActor
@Observable
final class KernelFinalizationOutcome {
  /// The `Transcript` the `store` closure built and saved — the driver reads
  /// this as `currentTranscript`.
  var transcript: Transcript?
  /// The polish notice, or `nil` — the driver reads it as `lastPolishNotice` and its text as
  /// `lastPolishError`.
  var polishNotice: PolishNotice?
  /// The notice's text, for readers that only show it.
  var polishError: String? { polishNotice?.text }
  /// Raw ASR text (pre-polish) — `store` uses it for `Transcript.text`.
  var rawText: String?
  /// Polished text, or `nil` — `store` uses it for `Transcript.polishedText`.
  var polishedText: String?
  /// Polish provider / model identity for `Transcript`.
  var llmProvider: String?
  var llmModel: String?
  /// Polish metadata + timing — carried for the PR-4b `ExecutionMetrics`
  /// assembly (§8 polish-latency capture).
  var polishMetadata: PolishMetadata?
  var pipelineFellBackToRaw = false
  /// #1050 honest disaggregation of `pipelineFellBackToRaw`; AFM-gated downstream.
  var polishFallbackReason: String?
  /// #3038: carried straight through from the context, never re-derived here. See
  /// `TextProcessingContext`.
  var polishValidatorGuard: String?
  var symbolTokens: Int?
  /// #1914: carried straight through from the context, never re-derived here.
  /// Nil unless an Ollama polish completed. See `TextProcessingContext`.
  var polishRanRemote: Bool?
  /// #4473: carried straight through from the context, like `polishRanRemote`.
  var polishModelSize: String?
  var polishLocalDecode: LocalDecodeStats?
  /// #5393: carried straight through from the context, like `polishLocalDecode`.
  var polishFastOutcome: FastPolishOutcome?
  /// #5394: carried straight through from the context, like `polishFastOutcome`.
  var polishOpenAIAuth: OpenAIAuthMode?
  /// #3195: whether a completed live Apple polish used the session prepared at
  /// key-up, and the take it belongs to (the driver reports it only when that take
  /// is the concluded one). Carried straight through from the context.
  var afmPrewarmOutcome: AppleIntelligenceConnector.AFMPrewarmOutcome?
  var afmPrewarmTakeID: String?
  /// #3438: what this take's polish met, carrying its own take ID; the driver hands it on once,
  /// only for the concluded take.
  var polishTakeOutcome: PolishTakeOutcome?
  var pipelineStartedAtSeconds: Double?
  var pipelineEndedAtSeconds: Double?
  var asrStartedAtSeconds: Double?
  var asrEndedAtSeconds: Double?
  var streamingMode = false
  var polishDurationSeconds: Double = 0
  var pasteDurationSeconds: Double = 0
  /// #5331: the record-chord modifier clear of this take's accepted stop, read at delivery; nil
  /// when the take had no such stop, delivered nothing, or no release came in time.
  var chordModifierClear: ModifierReleaseGate.Receipt?
  /// #5331 Phase B: this take's held-key paste wait, read at delivery; nil when it never asked.
  var heldKeyWait: HeldKeyPasteWait.Outcome?
  var pasteResult: PasteDeliveryResult?
  /// The exact local editor the direct paste wrote to, if verified. Never sent to telemetry.
  var practiceVerifiedEditor: String?
  var practiceCopiedToClipboard = false
  /// #145: deterministic ITN run facts, threaded onto `dictation.completed`.
  /// Metadata only (`telemetry-privacy-boundary`). `itnFloorDelivered` is derived
  /// in `updateTranscriptMetrics` from `itnChanged` + the polish outcome.
  var itnRan = false
  var itnChanged = false
  var itnSkipReason: String?
  var itnLatencyMs: Double?
  var itnLenBefore: Int?
  var itnLenAfter: Int?
  /// #2450: what the spoken-punctuation start-word pass did for this take (`punctuation_status`,
  /// a closed vocabulary) and how many commands it rewrote. Both nil on the English route when no start word is configured. A
  /// ROUTING fact, never a precision claim. `punctuationLanguage` is the language this take's
  /// punctuation routing used (`en` on the English route, even when `cleanup_language` is nil) and
  /// `punctuationResolutionSource` the resolver rung that answered (`engine_text`: #3624, the text
  /// corrected an engine label for the punctuation routing only).
  var punctuationStatus: String?
  var punctuationRulesFired: Int?
  var punctuationLanguage: String?
  var punctuationResolutionSource: String?
  /// #2614: the language the cleanup chain resolved (a base code such as "de"),
  /// which resolver rung answered, and the text rung's confidence bucket. Read
  /// from the chain's context right after the runner returns; threaded onto
  /// `dictation.completed`. Metadata only (`telemetry-privacy-boundary`).
  var cleanupLanguage: String?
  var acceptedTranslationTarget: DictationTranslationTarget?
  var cleanupLanguageSource: String?
  var cleanupLanguageBucket: String?
  /// #996: the resolver's permissive language answer
  /// (`TextProcessingContext.learnLanguage`). Separate from `cleanupLanguage`,
  /// which stays confidence-gated because it rewrites text. Learning asks for every
  /// language and no longer reads it (#5673); `screenWithNames` does.
  var learnLanguage: String?
  /// #761: deterministic emoji-restore facts, threaded onto `dictation.completed`.
  /// Counts only (`telemetry-privacy-boundary`). Populated on a RESTORING run — AFM, plus
  /// local Ollama on the fixed L3 prompt since #1948; the optionals stay nil for cloud,
  /// hosted Ollama, EG-1 and no-polish dictations.
  var emojiRan = false
  var emojiInInput: Int?
  var emojiDropped: Int?
  var emojiRestored: Int?
  var emojiRestoreIncomplete: Bool?
  var emojiLatencyMs: Double?
  /// #3124: `.british` when this take was frozen as British, else nil; and the accepted swap
  /// count from the chain's context (nil when no spelling pass ran). Written every take, so a
  /// previous take's values cannot ride the reused `outcome`.
  var englishSpelling: EnglishSpelling?
  var spellingSwaps: Int?
  /// #1785 cursor-aware insertion. Four facts, and only four, because a
  /// wrong-case report arrives with no text attached and these are what make it
  /// answerable: was the feature even on, could the field be read, what did the
  /// repair decide, and what did the writing route actually submit.
  ///
  /// Shapes and closed-set names only, never a word of the user's document —
  /// the rule names carry the WHY (`notOrdinaryWord`, `protectedWord`,
  /// `languageNotSupported`) without carrying the word it applied to.
  var smartInsertionEnabled: Bool?
  var caretContextOutcome: String?
  var repairRules: String?
  /// #5556: how this take's screen read ended (`ScreenReader.Outcome`), and whether the text was
  /// delivered laid out as an email. Nil when the delivery never asked.
  var screenRead: String?
  var emailLayoutApplied: Bool?
  /// #5556: how many file names were delivered as the window spells them. Nil when the delivery had
  /// none to look at.
  var screenFileNames: Int?
  /// The same for the code names, and what became of the questions about them.
  var screenCodeNames: Int?
  var screenCodeNameCheck: String?
  /// The same for the other names, and what became of the questions about them
  /// (`ScreenNameEdits.Check`).
  var screenNames: Int?
  var screenNameCheck: String?
  /// #1980. Whether the delivery-time retry (record-start capture came back
  /// nil) was ATTEMPTED, independent of whether it recovered an element —
  /// combine with `caretContextOutcome` to distinguish "retried and still
  /// nothing" from "retried and recovered". `caretCaptureRetryMs` is set only
  /// when `caretCaptureRetried == true`.
  /// #1946. Populated only when the casing deadline fired; see
  /// `LanguageRepairDeadlineGate.Snapshot`, which is the sole authority these
  /// are copied from.
  var casingDeadlinePhase: String?
  var casingLanguageMs: Double?
  var casingOracleFetchMs: Double?
  var casingRepairMs: Double?
  var casingOracleClosure: String?
  var casingOracleInflightMs: Double?
  var casingOracleClosuresCompleted: Int?
  var casingOracleClosureMaxMs: Double?
  var caretCaptureRetried: Bool?
  var caretCaptureRetryMs: Double?
  /// #1921. `repairRules` says WHAT the repair decided; these say why the
  /// language question got the answer it did. Without them a fielded regression
  /// in the confidence gate is invisible: `case_skipped:language_not_supported`
  /// looks identical whether the user locked a language, the engine reported
  /// one, the recogniser was unsure, or the document vetoed.
  ///
  /// Closed-set category names only, never a language code, so this says how the
  /// gate behaved without shipping what language each user speaks.
  var languageResolutionSource: String?
  var languageConfidenceBucket: String?
  /// #1167: whether the durable history save succeeded. `false` ⟺ the save
  /// threw but delivery still proceeded (best-effort save). Default `true` (the
  /// happy path); the `store` closure sets it explicitly on each save attempt,
  /// and the driver resets it per session. The recovery-cleanup gate, the pill,
  /// the in-memory append, the success marker, and the `dictation.completed`
  /// telemetry all read this — clipboard behavior does NOT (it always reverts
  /// per the user's setting; `pipeline-mechanics.md` RULE: clipboard-restore-is-sacred).
  var historySaved = true
  /// #1167: the storage error when `historySaved == false`, else `nil`. The
  /// driver maps it to a normalized class + privacy-safe user reason via
  /// `HistorySaveErrorClass`.
  var historySaveError: Error?
  /// #3147: the row id of THIS take's ordinary permanent History save, set only after that save
  /// returned successfully. Nil for a pending Escape Recovery save, a failed save, or before any
  /// save; reset per session by the driver. The kernel's recording receipt reads it, bound to the
  /// row id it minted, so an optimistic `historySaved` or another take's row never qualifies.
  /// Not a power-loss durability guarantee.
  var permanentSaveRowID: UUID?
  /// #4930 phase 2: the publication THIS take's History commit made (ordinary or pending), set
  /// only after a successful commit for the originating take; reset per session by the driver.
  /// The delivery refresh and the Escape offer read it, so a deleted, replaced or promoted row
  /// is never touched by a stale callback.
  var historyPublication: FinishedTakePublication?
  /// #4930 phase 2: the originating take's commit intervals, set for a saved or a measured failed
  /// commit; nil when no command ran. Reset per session by the driver.
  var historyCommitTiming: HistoryCommitTiming?

  init() {}
}

/// Per-session inputs the finalization closures need but the kernel's narrow
/// closure signatures do not thread (PR-4 §3.3 — "captured by the driver and
/// threaded into the wiring"). A mutable holder shared by the driver (the
/// writer — PR-4b populates it in `handle(.toggleRecording)`) and the wiring
/// closures (the readers).
@MainActor
final class KernelSessionContext {
  /// The frozen per-recording config — VAD, decode language, paste prefs.
  var config: DictationSessionConfig?
  /// #5331: the Carbon press whose stop the kernel accepted for this take; nil for any other
  /// ending. Bound once per take (first accepted stop), cleared at the next start and at the end.
  var stopToken: ModifierReleaseGate.StopToken?
  /// #5556: process-lifetime, not per take. It holds one take's evidence and drops it at the end.
  var screenReader: ScreenReader?
  /// #5556: the words the user added, frozen with the take. Another name on screen never replaces one.
  var savedWords: [String] = []
  /// #5556: reads the pairs the user blocked (`CorrectionPairKey`); set once at composition.
  var readBlockedScreenPairs: @MainActor () -> Set<String> = { [] }
  /// This take's copy, frozen at its start. The window does not fix a blocked pair.
  var blockedScreenPairs: Set<String> = []
  /// The names on screen may hold the paste this long, all steps together. A test may set it.
  var screenNameDeadline: Duration = .milliseconds(800)
  /// #5556: process-lifetime, one for all engines. It answers whether a name that only sounds like a
  /// visible one was meant. Nil: only sure names change.
  var screenNameCheck: (any LearnedWordChecking)?
  /// Starts loading it. Called when a take really looks at the window, so never at launch.
  var prepareScreenNameCheck: (@MainActor () -> Void)?
  /// This take's `screenNameCheck`, with what it already answered during the polish. Nil: it was not asked.
  var rememberedNameCheck: RememberedNameCheck? { didSet { oldValue?.stopAskingAhead() } }
  /// The same for code names. Its model loads when a window shows the first one. Nil: none is written.
  var codeNameCheck: (any LearnedWordChecking)?
  var prepareCodeNameCheck: (@MainActor () -> Void)?
  var rememberedCodeNameCheck: RememberedNameCheck? { didSet { oldValue?.stopAskingAhead() } }
  /// The user cancelled this take with Escape Recovery on: its text is held and not pasted. Set when the
  /// text steps start.
  var holdsText = false
  /// #5331: process-lifetime, not per take: the release gate this engine's takes ask.
  var chordModifierClear: ChordModifierClearRelay?
  /// #3438: the AI polish setup this recording started under, frozen beside `config` and
  /// agreeing with its provider and model, and the app's hooks that judge and record it. Nil
  /// when no warning owner is wired (tests) or when it disagreed with `config`.
  var polishSetupContext: PolishSetupTakeContext?
  var polishSetupHooks: PolishSetupTakeHooks?
  /// The frontmost app captured at recording start, re-activated before paste.
  var targetApp: NSRunningApplication?
  /// The focused text element captured at recording start, or — if that
  /// capture failed — a delivery-time retry scoped to the same app (see
  /// `deliver`'s caret-context computation). Nil if both attempts failed or
  /// the app has no confirmed focused element. A retry-sourced value proves
  /// same APP only, never same window/tab — commit-time safety is carried
  /// separately via `PasteDeliveryRequest.targetElementIsRetried`.
  var targetElement: AXUIElement?
  /// #3304: the target app's focused standard window, recorded at record start ONLY when no field
  /// was captured (a Chromium host whose accessibility sleeps hides its focused text box). The
  /// paste raises it and refuses a key paste that would reach another window of the same app, and
  /// a delivery-time retry may adopt only a field inside it. Nil means today's behaviour.
  var targetWindow: AXUIElement?
  /// #3961: the captured field's OWN window, recorded at record start ONLY when a field was
  /// captured (so never together with `targetWindow`). An app can rebuild its text box during the
  /// take, leaving `targetElement` dead at paste time; the window gate then accepts the focused
  /// text box of that app in this window. Nil means today's behaviour. Never persisted.
  var targetFieldWindow: AXUIElement?

  /// How the keyboard-focus owner compared with the front application at record start (#3423).
  /// The raw value is the logged and reported string.
  enum FocusOwnerState: String, CaseIterable, Sendable {
    /// The focused element belongs to the front application: today's target.
    case agree
    /// Another application owns the focused element (a non-activating launcher panel); it became
    /// the target.
    case disagree
    /// Another process owns it, but it is not a regular or accessory application (a helper, an XPC
    /// or service host) or it is us: the front application stays the target.
    case disagreeKeptFront = "disagree_kept_front"
    /// The system answered that nothing is focused.
    case noElement = "no_element"
    /// The read failed, was refused, or the owner pid could not be read.
    case unreadable
  }

  /// This recording's `FocusOwnerState`; nil before the first record start.
  var focusOwnerState: FocusOwnerState?

  /// Records the recording's paste target at record start (#3304 wraps the #1980-era capture).
  ///
  /// #3423: the target is the application that OWNS the focused element when it differs from the
  /// front application and is a running regular or accessory application other than us; a
  /// non-activating launcher panel takes the keyboard focus and leaves the front app unchanged.
  /// Any other owner keeps the front application, because substituting a helper process would
  /// move bundle-keyed paste policies onto a process they were never written for. The captured
  /// element is kept in every case that has one, as before.
  ///
  /// `targetWindow` is reset first, so a previous recording's window can never survive. It is
  /// recorded only when no field was captured, Accessibility is trusted, and the app is alive;
  /// liveness is re-checked after the blocking read (a pid can be reclaimed meanwhile).
  /// `targetFieldWindow` (#3961) follows the same reset and liveness rules, recorded only when a
  /// field WAS captured, through one bounded read of that field's own window.
  ///
  /// - Returns: the owner application's bundle id when one was resolved, for the log line.
  @discardableResult
  func recordStartTarget(
    front: NSRunningApplication?, focus: KeyboardFocusRead, trusted: Bool,
    captureWindow: (pid_t) -> AXUIElement?,
    captureFieldWindow: (AXUIElement) -> AXUIElement? = { _ in nil },
    ownerApplication: (pid_t) -> NSRunningApplication? = {
      NSRunningApplication(processIdentifier: $0)
    },
    isEligibleOwner: (NSRunningApplication) -> Bool = {
      PasteService.isEligibleFocusOwner(
        activationPolicy: $0.activationPolicy, isTerminated: $0.isTerminated)
    },
    ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
  ) -> String? {
    var app = front
    var ownerBundleID: String?
    let element: AXUIElement?
    let state: FocusOwnerState
    switch focus {
    case .focused(let focused, let owner):
      element = focused
      if owner == front?.processIdentifier {
        state = .agree
        ownerBundleID = front?.bundleIdentifier
      } else {
        let ownerApp = owner == ownPID ? nil : ownerApplication(owner)
        ownerBundleID = ownerApp?.bundleIdentifier
        if let ownerApp, isEligibleOwner(ownerApp) {
          app = ownerApp
          state = .disagree
        } else {
          state = .disagreeKeptFront
        }
      }
    case .ownerUnreadable(let focused):
      element = focused
      state = .unreadable
    case .noElement:
      element = nil
      state = .noElement
    case .unreadable:
      element = nil
      state = .unreadable
    }
    targetApp = app
    targetElement = element
    targetWindow = nil
    targetFieldWindow = nil
    focusOwnerState = state
    guard trusted, let app, !app.isTerminated else { return ownerBundleID }
    if let element {
      let fieldWindow = captureFieldWindow(element)
      if !app.isTerminated { targetFieldWindow = fieldWindow }
      return ownerBundleID
    }
    let window = captureWindow(app.processIdentifier)
    if !app.isTerminated { targetWindow = window }
    return ownerBundleID
  }
  /// Canonical protected spellings, snapshotted at `processText` entry.
  ///
  /// `WordCorrectionStep.correctorVocabulary` is MUTABLE and
  /// `CustomWordsPropagator` can replace it mid-session, so reading it at
  /// delivery time would let a custom-word broadcast change a decision for a
  /// dictation already in flight. Captured once per session, before the first
  /// suspension point, and retained for that session's delivery.
  ///
  /// Canonicals only. Aliases are recognition triggers — the misheard forms we
  /// correct FROM — never protected output spellings.
  var protectedSpellings: Set<String> = []
  /// #628. True when a snippet expanded on this take, which makes the delivered text carry a
  /// span that must arrive byte-for-byte.
  ///
  /// Its neighbour above answers a DIFFERENT question and cannot be reused for this:
  /// `protectedSpellings` is a set of custom-word canonicals, and `CursorInsertionRepair`
  /// consults it only to veto LEADING RECASING. The same repair may still change seam spacing
  /// and delete a repeated leading token, so protecting an expansion through that set would be
  /// a fix that covers one third of the ways the text can move.
  var snippetExpansionFired = false
  /// #5556: whether Casual mode ran on this take, and the full stop it left off the text that is
  /// delivered. Written at the end of `processText`; cleared at its start.
  var casualModeRan = false
  var casualRemovedMark: Character?

  init() {}
}

/// Builds the kernel's `processText` / `store` / `deliver` closures + logical
/// clock from the real finalization types.
@MainActor
struct KernelFinalizationWiring {
  /// #3438: the probe for one live take, or nil when the take has no key, no frozen setup or no
  /// wired warning owner (then nothing is classified or recorded).
  static func polishSetupProbe(
    takeID: String?, context: PolishSetupTakeContext?, hooks: PolishSetupTakeHooks?
  ) -> PolishSetupTakeProbe? {
    guard let takeID, let context, let hooks else { return nil }
    return PolishSetupTakeProbe(
      takeID: takeID, context: context,
      classify: { hooks.classify($0, context) },
      recordTerminalProblem: hooks.recordTerminalProblem,
      now: hooks.now)
  }

  // MARK: Wedge-detection tuning (PR-4 §3.6)

  /// Logical-tick granularity. Parakeet load-progress ticks arrive far slower
  /// than 100 ms apart, so a healthy load refreshes the wedge watcher well
  /// within every window.
  static let tickDurationSeconds: Double = 0.1

  /// #3834: the dead-air advisory bar's duration in kernel ticks. The seconds
  /// value is owned by `RawAudioDeadAirClassifier.AdvisoryBar`; this is the one
  /// conversion to the kernel's tick unit (3.0 s / 0.1 s = 30 ticks). Both the
  /// kernel initializer default and the factory read it, so no literal exists.
  static var deadAirAdvisoryMinimumTicks: Int {
    Int(
      (RawAudioDeadAirClassifier.AdvisoryBar.minimumDurationSeconds / tickDurationSeconds)
        .rounded())
  }

  /// Wedge window in ticks: `10 x 100 ms = 1.0 s`. Above `LoadProgressWatcher`'s
  /// default 0.8 s silence floor (`silenceFloorSeconds` init default) with a
  /// 200 ms margin —
  /// the kernel's cadence detector cannot false-positive a wedge sooner than
  /// today's shipped detector is even allowed to (no arbitrary timeout; both
  /// values are precedent-derived).
  static let wedgeStallTicks: Int = 10

  // MARK: Assembled seams

  let processText:
    @MainActor (_ raw: String, _ onPolishStarted: @escaping @MainActor () -> Void)
      async throws -> String
  /// Both take the kernel's `FinalizationDisposition` (#2087).
  ///
  /// ONE kernel-owned decision read by both, rather than the kernel branching
  /// before it calls them: `store` is what BUILDS the `Transcript`, so a caller
  /// that decided pending-vs-permanent separately would leave two places that
  /// must agree about one row.
  ///
  /// `runFinalizing` orders process → store → deliver → conclude, and storage
  /// runs BEFORE delivery, which is why a delivery-only flag cannot express
  /// this: by the time delivery saw it, the row would already be in permanent
  /// History.
  let store:
    @MainActor (_ text: String, _ transcriptID: UUID, _ disposition: FinalizationDisposition)
      async throws -> Void
  let deliver:
    @MainActor (_ text: String, _ disposition: FinalizationDisposition) async ->
      KernelDeliveryOutcome
  let currentTick: @MainActor () -> UInt64
  let sleepTicks: @MainActor (Int) async -> Void

  /// `save` and `deliverPaste` are closure seams over `TranscriptStore.save`
  /// and `PasteCascadeExecutor.deliver` — the same test-seam shape
  /// this wiring exposes. The App wraps the concrete types; tests
  /// pass fakes without touching disk or the AX paste APIs.
  ///
  /// `copyToClipboard` is the clipboard-copy seam for the copy-only delivery
  /// branch (#2146), captured by the delivery closure. Production passes
  /// `PasteService.copyToClipboard`. It exists so a TEST never reaches the
  /// process-global board (the developer's own), which the copy-only branch
  /// used to overwrite on every run of every suite that constructed this wiring.
  init(
    outcome: KernelFinalizationOutcome,
    context: KernelSessionContext,
    adapter: any ASREngineAdapter,
    steps: LimbSteps,
    textProcessingRunner: TextProcessingRunner,
    // Takes the disposition so the INJECTION SITE owns which namespace a row
    // lands in. The alternative — a second `savePending` closure — makes it
    // possible to wire one and forget the other, and the failure would be a row
    // written to permanent History by a feature promising to hold it for a day.
    // #4930 phase 2: async, and answers the publication the commit made (nil for a test seam
    // with no History behind it).
    save: @escaping @MainActor (Transcript, FinalizationDisposition) async throws
      -> FinishedTakePublication?,
    deliverPaste: @escaping @MainActor (PasteDeliveryRequest) async -> PasteDeliveryResult,
    // Caret reader seam. Production reads the live focused field; tests inject
    // deterministic context so the real composition path can be driven without
    // depending on whatever field happens to be focused on the machine.
    // Caret reader seam. Production reads the live focused field, and supplies
    // the per-delivery terminal budget so a terminal read is bounded by the same
    // cumulative allowance as its later revalidation.
    readCaretContext:
      @escaping @MainActor (
        AXUIElement, TerminalResolutionBudget, ((TerminalContextRefusal) -> Void)?
      ) -> PasteService.CaretContext? = KernelFinalizationWiring.InsertionSeams.live
      .readCaretContext,
    // #1980 delivery-time retry seam. Production queries the target app's OWN
    // focused element directly, scoped to its pid by construction, so it can
    // never resolve to a different app than the one the user was dictating
    // into. Tests inject a stub so the retry's occurrence, PID routing, and
    // outcome are provable without depending on real AX focus state.
    focusedElementInTargetApp: @escaping @MainActor (pid_t) -> AXUIElement? =
      KernelFinalizationWiring.InsertionSeams.live.focusedElementInTargetApp,
    // #1980 whole-diff review (P1). Whether a retry-recovered element is a
    // usable insertion target, gating whether it is adopted at all (see the
    // `deliver` closure). Production reads the live AX role; tests inject a
    // fixed answer so both directions of this gate are provable without a
    // real focused text field in the test process.
    isRetryTargetUsable: @escaping @MainActor (AXUIElement) -> Bool =
      KernelFinalizationWiring.InsertionSeams.live.isRetryTargetUsable,
    // #3304: whether a retry-recovered field sits in the window recorded at record start. The
    // retry proves same APP only; with a recorded window, a field in ANOTHER window of that app
    // (the user switched and the host woke meanwhile) must not become the paste target. Production
    // reads the field's window under the standard bound; tests inject the answer.
    recoveredIsInRecordedWindow: @escaping @MainActor (AXUIElement, AXUIElement) -> Bool =
      KernelFinalizationWiring.InsertionSeams.live.recoveredIsInRecordedWindow,
    // Word-oracle seam. Production takes the live runtime snapshot; tests inject
    // a fixed oracle so a case never depends on the machine's dictionaries — and
    // so no test has to MUTATE the process-global runtime, which would race the
    // suites that legitimately do (local diff review, P2).
    // Takes the RESOLVED language, so it must be called after resolution, not
    // before it (grounded review r1: the snapshot used to be taken above the
    // deadline, where the language is not yet known).
    // #1946: `async @Sendable`, not `@MainActor`. The async seam exists so a
    // test can inject a closure that stalls HERE without occupying the main
    // actor. That mattered under the main-actor timer, where blocking a
    // synchronous `@MainActor` seam also blocked the timer and made the
    // hop-stall case untestable by construction (grounded r1). This site now
    // uses `withOffActorOrderedDeadline`, whose timer does not need the main
    // actor, so the seam's isolation no longer gates the timeout; it stays
    // `@Sendable` because the deadline operation is.
    // The production default no longer hops to the main actor (#1946). The hop
    // was never needed: `SeamCasingOracleRuntime.snapshot(for:)` is nonisolated
    // and does its whole job under that type's own lock, making no synchronous
    // spell-checker call. It cost exactly as long as the main thread happened to
    // be occupied, 1:1 (measured 2026-08-10,
    // issue-1946-artifacts/2026-08-10-hop-vs-pool.out).
    // The decision lease is unaffected. `snapshot(for:)` takes the lease and
    // `drain` admits a preparation under the SAME lock, so that handshake is
    // serialised by the lock and never by the main actor.
    seamCasingOracle: @escaping @Sendable (String?) async -> SeamCasingOracle =
      KernelFinalizationWiring.InsertionSeams.live.seamCasingOracle,
    // Paired with the seam above. A READY snapshot holds a lease that stops the
    // preparation drain entering the shared spell checker underneath a decision
    // already in flight; releasing is mandatory and happens in a `defer`.
    // Injected tests pass a no-op, because their oracle takes no lease.
    // #1946 chunk 2: `@Sendable`, not `@MainActor`. `releaseDecisionLease()` is
    // nonisolated and does its whole job under the runtime's own lock
    // (`SeamCasingOracleRuntime.swift:507-513`), so the hop bought nothing and
    // deferred the release until the main actor was next free — which is
    // exactly when a queued preparation for the next language could start.
    releaseOracleLease: @escaping @Sendable () -> Void =
      KernelFinalizationWiring.InsertionSeams.live.releaseOracleLease,
    // #1921 language-resolver seam. `@Sendable`, not `@MainActor`, because
    // resolution now runs INSIDE the `@Sendable` deadline operation. Defaults to
    // the real resolver, so production behaviour is identical.
    //
    // A test injects a blocking resolver to drive the REAL deadline into its two
    // reachable timeout orders. Without this the only way to reach them would be
    // to time work against the 100 ms boundary, which is a clock race.
    resolveLanguage:
      @escaping @Sendable (
        _ lockedLanguage: String?,
        _ engineDetectsLanguage: Bool,
        _ engineReportedLanguage: String?,
        _ text: String,
        _ surroundingText: String
      ) -> DictationLanguageResolver.Resolution =
      KernelFinalizationWiring.InsertionSeams.live.resolveLanguage,
    pasteCompletionRegistry: PasteCompletionRegistry?,
    // #900 clock seam — defaults to today's live expression, so production
    // behavior is identical (the closure capture adds one call). A test injects
    // a manual clock to advance logical time by hand and assert the tick rate,
    // instead of sleeping (which `tests-no-real-time-scheduling-precision` bans).
    // Trailing-defaulted so the other construction sites stay source-compatible.
    currentTime: @escaping @MainActor () -> TimeInterval =
      KernelFinalizationWiring.InsertionSeams.live.currentTime,
    // #950 — the SAME shared `KernelTelemetryState` the kernel stamps and the
    // lifecycle sink reads; the metrics builder reads the kernel-computed
    // tail-trim diagnostic from it for the PostHog `dictation.completed` event.
    // Defaulted (fresh, tail fields nil) so other construction sites stay
    // source-compatible; the factory passes the shared instance.
    telemetryState: KernelTelemetryState = KernelTelemetryState(),
    // #4930 phase 6: the snippet store's startup. Each finalization waits on it once, bounded,
    // before the chain runs; at expiry that take skips snippet expansion and carries on.
    // Defaulted to an already-ready gate for tests that are not about startup; production
    // passes the coordinator's gate through the factory inputs.
    snippetStartup: SnippetStartupGate = .alreadyReady,
    // #2146 clipboard seam. REQUIRED — deliberately not defaulted, and this is
    // the whole point of the parameter.
    //
    // A default here would read as harmless (production wants exactly that
    // value) while quietly re-opening the defect: any test constructing this
    // wiring directly with auto-copy on would inherit the real write and
    // overwrite the developer's clipboard, with no argument at the call site for
    // any reviewer or scanner to notice. That is the defaulted-argument blind
    // spot in grounding-discipline.md RULE: absence-claims-need-a-capability-grep
    // — the reaching site is a MISSING argument, so there is no token to find.
    //
    // The cost of requiring it is six call sites, one of them production. The
    // cost of defaulting it is a silent regression nobody can grep for. Two
    // tests already reached the real clipboard exactly this way and neither
    // mentions a clipboard anywhere.
    copyToClipboard: @escaping @MainActor (String, PasteService.WriteKind) -> Bool
  ) {
    // processText — run the limb chain, write the polish side-channel, return
    // the final display text. `onPolishStarted` is wired into
    // `LLMPolishStep.onWillProcess` so the limb emits and the kernel observes
    // (D18 closed for Parakeet — PR-4 §3.8).
    processText = { raw, onPolishStarted in
      // FIRST statement, before any suspension point: freeze one full vocabulary
      // for both correction steps and the protected-spellings floor. Canonicals
      // are protected spellings; aliases are misheard forms we correct FROM.
      let fixLearnedWords = context.config?.fixLearnedWords ?? true
      let frozenCorrectorVocabulary = steps.wordCorrection.correctorVocabulary
        .forLearnedFixes(fixLearnedWords)
      context.protectedSpellings = Set(
        frozenCorrectorVocabulary.terms.map(\.canonical))
      context.savedWords = frozenCorrectorVocabulary.terms.filter { $0.source == .user }
        .map(\.canonical)
      // #996: this take's languages start unknown. The four fields are
      // stamped only when the chain reaches resolution below; a take that stops
      // earlier (empty output, a thrown limb) must not carry the PREVIOUS take's
      // language into its paste-completion event, where a stale code would be
      // recorded as this take's evidence. Same shape as the
      // `languageResolutionSource` clear in `deliver`; cleared to nil, never to
      // a placeholder.
      outcome.cleanupLanguage = nil
      outcome.acceptedTranslationTarget = nil
      outcome.cleanupLanguageSource = nil
      outcome.cleanupLanguageBucket = nil
      outcome.learnLanguage = nil
      context.casualModeRan = false
      context.casualRemovedMark = nil
      steps.llmPolish.onWillProcess = { onPolishStarted() }
      context.rememberedNameCheck = nil
      context.rememberedCodeNameCheck = nil
      steps.llmPolish.onRequest = { Self.askAboutNames(in: $0, context: context) }
      // PR-5 Rung 5 (#827): wire engine LID -> polish for engines that detect.
      // Parakeet (no LID) returns nil through the cast; polish-step stays nil
      // and planner uses legacy prompt path. Whisper returns the last LID
      // result; planner reads it via `LLMPolishStep.languageDetection`.
      steps.llmPolish.languageDetection =
        (adapter as? any ASREngineLanguageIdentifying)?.lastLanguageDetection
      // #145: per-session capability hint for the ITN gate. Use the CAPABILITY,
      // never an engine-identity literal (`EngineIdentityFreezeTests` bans
      // identity reads outside the factory). Mirrors the `languageDetection`
      // wire above.
      steps.inverseTextNormalization.backendSupportsLID =
        adapter.capabilities.supportsLanguageDetection
      // #2614: the same three reads the repair path snapshots below; the runner
      // resolves them once for the whole chain. The repair keeps its own
      // snapshot because it feeds a `@Sendable` deadline closure and adds the
      // caret window.
      let evidence = LanguageEvidence(
        lockedLanguage: context.config?.lockedLanguageCode,
        engineDetectsLanguage: adapter.capabilities.supportsLanguageDetection,
        engineReportedLanguage: adapter.lastResult?.language,
        // #3124: frozen with the lock at session start; a context without a config is
        // American, today's behaviour.
        englishSpelling: context.config?.englishSpelling ?? .american)
      // #4930 phase 6: the one bounded wait for the snippet store's startup, after everything
      // this take froze above and before any text is processed. The kernel rechecks the take
      // after this closure returns; checking here as well stops a take that ended during the
      // wait from running the chain at all.
      let waitingTake = telemetryState.takeID
      let waitBegan = ContinuousClock.now
      let startup = await snippetStartup.wait()
      let waitedMs = Int((ContinuousClock.now - waitBegan) / .milliseconds(1))
      Task {
        await AppLogger.shared.log(
          "Snippet readiness: \(startup == .ready ? "ready" : "expired") after \(waitedMs)ms",
          level: .info, category: "PipelineTiming")
      }
      guard telemetryState.takeID == waitingTake else { throw CancellationError() }
      // Expired: this take runs without snippet expansion. The next one waits again, or not
      // at all once startup was published.
      let start = CFAbsoluteTimeGetCurrent()
      // #145: ITN runs BEFORE polish so it doubles as the raw-fallback floor —
      // polish-rejected/disabled both deliver the post-ITN text.
      let result = try await textProcessingRunner.run(
        rawText: raw,
        evidence: evidence,
        targetAppName: context.targetApp?.localizedName,
        steps: steps.orderedChainForLiveTake(expandingSnippets: startup == .ready),
        frozenCorrectorVocabulary: frozenCorrectorVocabulary,
        fixLearnedWords: fixLearnedWords,
        polishSetup: Self.polishSetupProbe(
          takeID: telemetryState.takeID, context: context.polishSetupContext,
          hooks: context.polishSetupHooks),
        claimsPaste: context.config?.copyOnlyByPreference != true,
        translationTarget: context.config?.translationTarget,
        // #1846: the LIVE in-flight take, not the concluded one. Polish runs before
        // the session terminal, and starting a session CLEARS `kernel.lastTakeID`,
        // so it is nil here — substituting it would emit no take key at all. Same
        // key as the completion events, read at a different point; swapping the two
        // reads would silently blank one family.
        takeID: telemetryState.takeID)
      var ctx = result.context
      // #2614: which language the chain cleaned under, and on what evidence.
      // Source and bucket only, never the score (`telemetry-privacy-boundary`).
      outcome.cleanupLanguage = ctx.language
      outcome.cleanupLanguageSource = ctx.languageSource?.rawValue
      outcome.cleanupLanguageBucket = ctx.languageConfidenceBucket?.rawValue
      outcome.learnLanguage = ctx.learnLanguage
      // #628. Mandatory, non-throwing, and it MUST be here: every read below — the outcome
      // field copy, the empty-output floor, storage, History, the paste cascade — happens
      // after this line, and any of them seeing a raw sentinel is the failure this whole
      // design exists to make impossible. A no-op when no snippet fired.
      SnippetFinalizer.finalize(&ctx)
      if ctx.polishedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
        ctx.acceptedTranslationTarget = nil
      }
      context.snippetExpansionFired = !ctx.protectedExpansions.isEmpty
      // #145: thread the ITN run outcome onto `dictation.completed` (metadata
      // only — `telemetry-privacy-boundary`). Read on the same actor right after
      // the chain; `itn_floor_delivered` is computed later in
      // `updateTranscriptMetrics` where the polish outcome is known.
      if let itn = steps.inverseTextNormalization.lastRun {
        outcome.itnRan = itn.ran
        outcome.itnChanged = itn.changed
        outcome.itnSkipReason = itn.skipReason
        outcome.itnLatencyMs = itn.latencyMs
        outcome.itnLenBefore = itn.lenBefore
        outcome.itnLenAfter = itn.lenAfter
        outcome.punctuationStatus = itn.punctuationStatus?.rawValue
        outcome.punctuationRulesFired = itn.punctuationRulesFired
        outcome.punctuationLanguage = itn.punctuationLanguage
        outcome.punctuationResolutionSource = itn.punctuationResolutionSource
      } else {
        // The outcome object is reused across takes, so a missing run must clear these rather
        // than leave the previous take's values to ride a later transcript.
        outcome.punctuationStatus = nil
        outcome.punctuationRulesFired = nil
        outcome.punctuationLanguage = nil
        outcome.punctuationResolutionSource = nil
      }
      // #761: thread the emoji-restore outcome onto `dictation.completed`
      // (counts only — `telemetry-privacy-boundary`). The always-on step stamps
      // `lastRun` only on a RESTORING provider (Apple Intelligence, plus Ollama
      // since #1948) and clears it to nil otherwise, so RESET on the nil path —
      // a prior restoring dictation's counts must never ride a later (cloud /
      // no-polish) transcript through the reused `outcome`.
      //
      // #1948 telemetry note: `emoji_ran` and its sibling counts begin appearing
      // for Ollama takes on the release boundary. That is the guard starting to
      // work, not a regression; a dashboard reading "emoji_ran ⇒ Apple
      // Intelligence" silently widens and must be re-scoped by provider.
      if let emoji = steps.emojiRestore.lastRun {
        outcome.emojiRan = emoji.ran
        outcome.emojiInInput = emoji.emojiInInput
        outcome.emojiDropped = emoji.dropped
        outcome.emojiRestored = emoji.restored
        outcome.emojiRestoreIncomplete = emoji.incomplete
        outcome.emojiLatencyMs = emoji.latencyMs
      } else {
        outcome.emojiRan = false
        outcome.emojiInInput = nil
        outcome.emojiDropped = nil
        outcome.emojiRestored = nil
        outcome.emojiRestoreIncomplete = nil
        outcome.emojiLatencyMs = nil
      }
      outcome.englishSpelling = ctx.englishSpelling == .british ? .british : nil
      outcome.spellingSwaps = ctx.englishSpellingSwaps
      outcome.rawText = ctx.text
      outcome.polishedText = ctx.polishedText
      outcome.acceptedTranslationTarget = ctx.acceptedTranslationTarget
      outcome.llmProvider = ctx.llmProvider
      outcome.llmModel = ctx.llmModel
      outcome.polishMetadata = ctx.polishMetadata
      outcome.pipelineFellBackToRaw = ctx.pipelineFellBackToRaw
      outcome.polishFallbackReason = ctx.polishFallbackReason
      outcome.polishValidatorGuard = ctx.polishValidatorGuard
      outcome.symbolTokens = ctx.symbolTokens
      outcome.polishRanRemote = ctx.polishRanRemote
      outcome.polishModelSize = ctx.polishModelSize
      outcome.polishLocalDecode = ctx.polishLocalDecode
      outcome.polishFastOutcome = ctx.polishFastOutcome
      outcome.polishOpenAIAuth = ctx.polishOpenAIAuth
      outcome.afmPrewarmOutcome = ctx.afmPrewarmOutcome
      outcome.afmPrewarmTakeID = ctx.afmPrewarmOutcome == nil ? nil : ctx.takeID
      outcome.polishNotice = result.polishNotice
      if Self.translationUndelivered(
        requested: context.config?.translationTarget, spokenLanguage: ctx.language,
        accepted: ctx.acceptedTranslationTarget, shortBypassed: ctx.polishShortBypassed)
      {
        // #5005 §3.7: decided once, here, after `SnippetFinalizer`. A provider notice keeps its
        // tone and its words (the setup and provider details); the flag only adds the
        // translation fact, so a skipped-tone notice can no longer hide it.
        if let notice = result.polishNotice {
          outcome.polishNotice = PolishNotice(
            leadIn: notice.leadIn, text: notice.text, isTranslationFailure: true)
        } else {
          outcome.polishNotice = .untranslatedOnly
        }
      }
      outcome.polishTakeOutcome = result.polishTakeOutcome
      // #3988: the first live take to meet an outside stop is its recovery take. Its stop and
      // its own polish result ride on its terminal row (zero new rows), written here because the
      // row closes before the concluded take is handed back to the app.
      if let take = result.polishTakeOutcome, let stop = take.outsideStopRecovery {
        TelemetryService.shared.recordOutsideStopRecovery(
          takeID: take.takeID, engine: stop.provider.rawValue, generation: stop.generation,
          memoryPressure: stop.memoryPressure?.rawValue ?? "unknown",
          polishResult: take.result.rawValue)
      }
      outcome.polishDurationSeconds = CFAbsoluteTimeGetCurrent() - start

      // #1358: the display text after the limb chain. `ctx.polishedText ?? ctx.text`
      // can be empty two ways for a short dictation: polish returned "" (no
      // empty guard in `validatePolishOutput` below 10 input words) with an
      // intact post-ITN floor `ctx.text`, OR a deterministic step emptied
      // `ctx.text` itself (bare filler, or word-correction on malformed data).
      // Deliver the first non-empty deterministic floor and STAMP the side-
      // channels so store()/deliver()/metrics/recovery all read ONE identical
      // value; return "" only when nothing lexical remains — the kernel routes
      // that to the quiet `.noSpeech` terminal (mirrors the #979 downgrade).
      if !(ctx.polishedText ?? ctx.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        context.casualModeRan = ctx.casualEnding != nil
        context.casualRemovedMark =
          ctx.polishedText == nil ? ctx.casualEnding?.textMark : ctx.casualEnding?.polishedMark
        return ctx.polishedText ?? ctx.text  // unchanged happy path
      }
      // #2614: the RESOLVED language and the veto, the same pair the chain's
      // filler step read, so the floor never strips a token the chain protected.
      let floor = Self.emptyOutputRecoveryFloor(
        deterministicText: ctx.text, rawASR: raw, language: ctx.language,
        englishVetoed: ctx.englishRulesVetoed)
      if !floor.isEmpty {
        outcome.rawText = floor
        outcome.polishedText = nil  // the "" polish never persists; History == clipboard
        // #1914: finalization rejected the generated output, so this polish is
        // skipped. `llm.polish_completed` derives `result` from
        // `polishedText != nil`; leaving remoteness set would emit
        // `result: "skipped"` together with `ollama_remote`.
        outcome.polishRanRemote = nil
        // #4473: the engine DID answer, but the result is reported as skipped: its report
        // (engine and draft counts) describes an answer nobody received, so it is dropped. The
        // size stays: a skipped EG-1 row still names the size that was asked.
        outcome.polishLocalDecode = nil
        // #5393: same reason: the fast-lane outcome describes an answer nobody received.
        outcome.polishFastOutcome = nil
        outcome.polishOpenAIAuth = nil
        // #3195: same reason; the rejected polish reports no prewarm outcome.
        outcome.afmPrewarmOutcome = nil
        outcome.afmPrewarmTakeID = nil
        // Preserve the invariant `(polishFallbackReason != nil) == pipelineFellBackToRaw`
        // (`TextProcessingStep.swift`). `llmProvider`/`llmModel`/`polishMetadata`
        // are retained — honest facts that a polish was attempted.
        outcome.pipelineFellBackToRaw = true
        outcome.polishFallbackReason = "empty_output_floor"
        // #3038: the floor is not a validator verdict; the token count, if Guard 4 ran, stays.
        outcome.polishValidatorGuard = nil
      }
      return floor
    }

    // store — build the Transcript from the polish side-channel
    // (raw / polished from the side-channel, ASR metadata from the adapter),
    // best-effort persist it, and hand it to the driver via the side-channel.
    //
    // #1167: the save is BEST-EFFORT. `outcome.transcript` is set BEFORE the
    // save so completion telemetry + paste metrics (which read it) populate even
    // when the save throws. A storage failure (full disk / permission / read-only)
    // is recorded on the outcome + telemetry side-channel and ABSORBED — it does
    // NOT propagate, so the kernel proceeds to deliver the already-polished text
    // and finishes `.completed`. A failed save DESTROYS the crash-recovery spool (#1740:
    // `RecoveryCoordinator.handleHistorySaveFailed`), and the failure pill tells the user the
    // text is not in History; the delivered text is theirs to keep. Clipboard
    // behavior is unchanged (`pipeline-mechanics.md` RULE: clipboard-restore-is-sacred).
    store = { text, transcriptID, disposition in
      let transcript = Transcript(
        id: transcriptID,
        text: outcome.rawText ?? text,
        polishedText: outcome.polishedText,
        language: adapter.lastResult?.language,
        duration: adapter.lastResult?.duration ?? 0,
        processingTime: adapter.lastResult?.processingTime ?? 0,
        backendType: adapter.engineIdentity.backendType,
        llmProvider: outcome.llmProvider,
        llmModel: outcome.llmModel,
        // #4611: History names the app each dictation went to (the time column and the
        // All apps filter read `metrics.targetApp`). The full metrics are attached to the
        // in-memory row after the paste; only the app is known and saved here.
        metrics: ExecutionMetrics(targetApp: context.targetApp?.bundleIdentifier),
        // #1063 PR1: link this live transcript to its crash-recovery spool (nil
        // unless recovery was armed) so the host deletes that session's spool +
        // key once this save is durable. `isRecovered` is false — this is the
        // live take, not a rescued one.
        recoverySessionID: context.config?.recoverySessionID,
        isRecovered: false,
        // #1408: the mic died mid-recording and this is the salvaged take. Read
        // from the SAME shared `KernelTelemetryState` this closure already
        // captures for `historySaveFailed` — the kernel stamped the cause before
        // the exit, and nothing clears it until the next `start(config:)`. No
        // widened `store` signature; the holder is the single home.
        //
        // `isDeviceLoss`, NOT `!= nil`. An engine that failed to recover with
        // the device still attached is salvaged too, and badging that transcript
        // with a permanent crossed-out microphone would tell the user something
        // that did not happen. This badge is durable and unfixable after the
        // fact, so it takes the strictest predicate.
        inputDeviceWasRemoved: telemetryState.interruptionCause?.isDeviceLoss == true,
        // #2087: stamped ONLY for an escape recovery, and the stamp is the
        // moment the user pressed cancel — carried on the disposition, not
        // read here. The 24-hour window the user was promised starts at the
        // keypress; a long transcription must not silently spend part of it.
        //
        // `escapeRecoveryTakeID` persists the join key because these events can
        // fire hours later, after a relaunch, when the in-memory take id is
        // long gone.
        escapeRecoveredAt: disposition.escapeRecoveryTriggeredAt,
        escapeRecoveryTakeID:
          disposition.isEscapeRecovery ? telemetryState.takeID : nil,
        // #5414: which model wrote the text and whether it covers the whole recording, as the
        // engine reported them; nil for an engine that reports no model and for a complete run.
        speechModelRaw: adapter.lastResult?.modelID?.rawValue,
        incompleteRaw: adapter.lastResult?.incomplete?.rawValue)
      outcome.transcript = transcript
      outcome.permanentSaveRowID = nil
      outcome.historyPublication = nil
      outcome.historyCommitTiming = nil
      // #4930 phase 2: the save suspends while History's worker writes. The transcript and
      // disposition above are frozen locals, and the take identity is snapshotted here; the
      // result below is applied only if this take still owns the outcome, so a later take's
      // fields are never overwritten by an earlier take's answer.
      let takeAtSave = telemetryState.takeID
      let stillOriginatingTake: @MainActor () -> Bool = {
        telemetryState.takeID == takeAtSave && outcome.transcript?.id == transcript.id
      }
      do {
        let publication = try await save(transcript, disposition)
        guard stillOriginatingTake() else { return }
        outcome.historySaved = true
        outcome.historySaveError = nil
        outcome.historyPublication = publication
        outcome.historyCommitTiming = publication?.timing
        if disposition == .ordinary { outcome.permanentSaveRowID = transcriptID }
      } catch {
        guard stillOriginatingTake() else { return }
        outcome.historySaved = false
        if let failure = error as? HistoryCommitFailure {
          outcome.historySaveError = failure.underlying
          outcome.historyCommitTiming = failure.timing
        } else {
          outcome.historySaveError = error
        }
        // Mirror the failure onto the telemetry side-channel so the lifecycle
        // sink can withhold the "transcript durably saved" success marker on a
        // degraded-save completion (#1167).
        telemetryState.historySaveFailed = true
      }
    }

    // deliver — run the paste cascade or clipboard copy per the session's
    // paste prefs, map `PasteDeliveryResult` -> `KernelDeliveryOutcome`, emit
    // the paste-completion event only on a real delivered paste
    // on a real delivered paste.
    // #3437: the Smart Insertion seams, bundled once so dictation and the Escape Recovery Undo
    // delivery run the same computation.
    let insertionSeams = InsertionSeams(
      readCaretContext: readCaretContext, focusedElementInTargetApp: focusedElementInTargetApp,
      isRetryTargetUsable: isRetryTargetUsable,
      recoveredIsInRecordedWindow: recoveredIsInRecordedWindow,
      seamCasingOracle: seamCasingOracle, releaseOracleLease: releaseOracleLease,
      resolveLanguage: resolveLanguage, currentTime: currentTime)
    // #5556: the full stop Casual mode left off this engine's last delivered dictation.
    var pendingFullStop: PendingFullStop?
    deliver = { text, disposition in
      // #5556: before the paste is timed and before the cursor is read, as if the polish took longer.
      let nameEdits = await Self.screenNameEdits(
        for: text, disposition: disposition, context: context, outcome: outcome)
      let pasteStart = CFAbsoluteTimeGetCurrent()
      let config = context.config
      let copyOnlyByPreference = config?.copyOnlyByPreference == true
      var pasteResult: PasteDeliveryResult?
      let deliveryOutcome: KernelDeliveryOutcome
      // #1921: cleared BEFORE the auto-paste branch below, because `outcome` is
      // shared and reused across sessions. Everything that describes the
      // insertion repair is written inside that branch, so a clipboard-only
      // delivery would otherwise report the PREVIOUS dictation's language
      // decision as if it were this one's — a stale reading that looks exactly
      // like a real one in the field.
      //
      // Cleared to NIL, not to `"none"`. My first version wrote `"none"` here
      // and that broke the contract these fields exist to express: `"none"`
      // means the app measured and found no answer, nil means no measurement was
      // ever attempted. A clipboard-only session never reaches the resolver at
      // all, so `"none"` would have reported a measurement that did not happen
      // (integration review).
      outcome.languageResolutionSource = nil
      outcome.languageConfidenceBucket = nil
      if disposition.isEscapeRecovery {
        // HELD, not delivered. The user pressed cancel, so nothing is pasted and
        // nothing touches the clipboard — the row is already saved to `pending/`
        // and the pill offers it.
        //
        // `.suppressed`, never `.clipboardOnly`. Reporting clipboard-only would
        // be a lie about where the text went AND can raise the clipboard
        // fallback overlay, telling the user to press paste for something that
        // was never put there.
        //
        // The epilogue below still runs. Skipping the whole closure would leave
        // `pipelineEndedAtSeconds` nil for every escape-recovered take, which
        // silently breaks latency reporting — a metric regression invisible
        // until someone queries it and finds a hole shaped like this feature.
        deliveryOutcome = .suppressed
      } else if config?.autoPasteToActiveApp == true, !copyOnlyByPreference {
        // #1980: if the record-start capture failed, retry once here, scoped
        // directly to the app the user was dictating into (`context.targetApp`'s
        // pid) — never the earlier system-wide query, which can answer for a
        // different app. Mutates `context.targetElement` in place so the paste
        // request built below (and `caretContextOutcome`'s `no_target` check)
        // both observe the recovered element too, not just this read.
        //
        // #3437: Smart Insertion (`computeInsertion`: the retry, the caret read and the repair) is
        // shared with the Escape Recovery Undo delivery, so both resolve a target and repair the
        // text the same way. The stamps below run in `afterCaret`, before the repair is awaited.
        let computation = await Self.computeInsertion(
          text: text, smartInsertion: config?.smartInsertion == true,
          targetApp: context.targetApp, targetElement: context.targetElement,
          targetWindow: context.targetWindow, seams: insertionSeams,
          pendingFullStop: context.casualModeRan ? pendingFullStop : nil,
          afterCaret: { caret in
            context.targetElement = caret.targetElement
            outcome.caretCaptureRetried = caret.retried
            outcome.caretCaptureRetryMs = caret.retryMs

            // Resolved from positive evidence, NOT read off the result.
            //
            // The earlier version of this line took `adapter.lastResult?.language`
            // and justified it as "Parakeet reports English, which is the only
            // language it transcribes". That was wrong, and our own settings
            // screen says so: Parakeet transcribes 25 European languages while
            // `ParakeetBackend` stamps `"en"` on every result. Since Parakeet is
            // the DEFAULT engine, a German dictation on the default path was being
            // recased with English rules — the exact defect the language gate was
            // built to prevent (cloud review, PR #1802).
            // Every `@MainActor` input, snapshotted BEFORE the `@Sendable` deadline
            // operation, which cannot reach a `@MainActor` seam.
            return InsertionTakeFacts(
              snippetFired: context.snippetExpansionFired,
              lockedLanguageCode: outcome.acceptedTranslationTarget?.rawValue
                ?? context.config?.lockedLanguageCode,
              engineDetectsLanguage: adapter.capabilities.supportsLanguageDetection,
              engineReportedLanguage: adapter.lastResult?.language,
              protectedSpellings: context.protectedSpellings)
          })
        let terminalBudget = computation.caret.terminalBudget
        let terminalRefusal = computation.caret.terminalRefusal
        let caretContext = computation.caret.caretContext
        let caretCaptureRetried = computation.caret.retried
        let caretCaptureRetryMs = computation.caret.retryMs
        let gate = computation.repair.gate
        let casingSnapshot = computation.repair.casingSnapshot
        let payloads = computation.repair.payloads
        let resolution = computation.repair.resolution

        // Why this dictation was or was not repaired, recorded before delivery
        // so it survives every route outcome. Names and shapes only (#1785 §8).
        outcome.smartInsertionEnabled = config?.smartInsertion
        outcome.caretContextOutcome = Self.caretContextOutcome(
          smartInsertion: config?.smartInsertion == true, targetElement: context.targetElement,
          terminalRefusal: terminalRefusal, caretContext: caretContext)
        outcome.repairRules = Self.repairRulesLabel(
          payloads, offersFullStopJoin: computation.repair.fullStopJoin != nil)
        // Every delivery attempt ends the previous one's claim; only a paste below makes a new one.
        pendingFullStop = nil
        // #1921. An auto-paste attempt records the resolver outcome here,
        // overwriting the nil defaulted at the top of `deliver`. A
        // language-stage timeout records `none` because it genuinely produced
        // no answer before the deadline. Clipboard-only delivery never reaches
        // this block at all and so stays nil, because it never attempts
        // resolution — that is the whole distinction the two values carry.
        //
        // Two earlier versions of this comment were wrong, in opposite
        // directions. The first claimed the fields were "written on EVERY path";
        // they were not, because this block sits inside the auto-paste branch.
        // The second still said the default above was `none` after it had been
        // changed to nil. A comment asserting a property the code does not have
        // is worse than none, because it stops the next reader checking.
        outcome.languageResolutionSource = (resolution?.source ?? .none).rawValue
        outcome.languageConfidenceBucket = (resolution?.confidenceBucket ?? .none).rawValue

        // #1946. Set ONLY when the deadline actually fired, so a healthy
        // dictation sends nothing and the fields' presence is itself the signal
        // that this delivery lost its casing to the clock. Absent facts are
        // omitted rather than defaulted, matching how every other optional on
        // this carrier behaves.
        if let casing = casingSnapshot {
          outcome.casingDeadlinePhase = casing.phase.rawValue
          outcome.casingLanguageMs = casing.languageMs
          outcome.casingOracleFetchMs = casing.oracleFetchMs
          outcome.casingRepairMs = casing.repairMs
          outcome.casingOracleClosure = casing.oracleInFlight
          outcome.casingOracleInflightMs = casing.oracleInFlightMs
          outcome.casingOracleClosuresCompleted = casing.oracleClosuresCompleted
          outcome.casingOracleClosureMaxMs = casing.oracleClosureMaxMs
        }

        // #1803: the repair decision has only ever gone to telemetry, so a
        // wrong-case report could not be diagnosed locally — which cost three
        // rounds of guessing during founder testing on 2026-07-26. Names and
        // shapes only, never a word of the document, so this respects the same
        // privacy boundary the telemetry does.
        // The per-step timings ride the SAME line, because the question they
        // answer is always "why did THIS outcome happen". Split across two
        // lines they would have to be correlated by timestamp, which is exactly
        // the reconstruction that made the 2026-08-04 breaker trip
        // undiagnosable. Empty when no bounded step ran, so a non-terminal app
        // does not gain a dangling ` timing=` on every dictation.
        let terminalTiming = terminalBudget.timingDescription
        // #1946. Emitted ONLY on a timeout, because that is the only time the
        // question "which step was slow" has an answer — a healthy delivery
        // would add a line to every dictation and say nothing.
        //
        // This is the line the whole change exists for. The sibling terminal
        // timer was settled in ONE session by exactly this shape
        // (`scan=114.7ms of 115.3ms total`); this path had no equivalent, which
        // is why three separate causal theories all survived contact with the
        // data. Metadata only: labels and durations, never text.
        let casingTiming = Self.casingTimingDescription(casingSnapshot ?? gate.frozenEvidence)
        await AppLogger.shared.log(
          Self.cursorRepairLine(
            app: context.targetApp?.bundleIdentifier, caretOutcome: outcome.caretContextOutcome,
            rules: outcome.repairRules, candidateOffered: payloads.repairedText != nil,
            terminalTiming: terminalTiming, casingTiming: casingTiming,
            retried: caretCaptureRetried, retryMs: caretCaptureRetryMs),
          level: .info, category: "KernelFinalizationWiring")

        // #2639. Snippet text delivers through the cascade like every other payload, line
        // breaks included.
        //
        // A newline pasted into a terminal CAN submit the line before it. That hazard is real,
        // this code does not remove it, and nothing here should be read as claiming otherwise:
        // what decides the outcome is the terminal's bracketed-paste mode, which we neither set
        // nor observe. The insertion repair has the same limitation for its own payload, and
        // refuses a newline outright when the caret context is screen-derived
        // (`CursorInsertionRepair.swift`, the `isScreenDerived` newline guard). That is a
        // SEPARATE mechanism in a different module, still live, and untouched here — which is
        // also why the site count below is scoped to the two modules it names.
        //
        // The branch removed here never addressed that hazard either, on two counts:
        //
        //   - REACHABILITY. It keyed on `snippetExpansionFired`, so it refused a newline only
        //     when a snippet produced it. `isNewline` had exactly ONE site across
        //     `EnviousWisprPipeline` and `EnviousWisprServices` — this one — so a newline
        //     arriving by any other route already reached a terminal untouched.
        //   - EQUIVALENCE. Its remedy was clipboard-only, which asks the user to press Cmd+V.
        //     That posts the same bytes to the same destination with the same bracketed-paste
        //     outcome as the `cgEvent` tier (`PasteService.swift`, `kVK_ANSI_V`). It relocated
        //     the risk to the user's hand and called that safety.
        //
        // So removing it changes no outcome a user could not already reach. A guard that
        // actually addressed the hazard would have to live where the DESTINATION is resolved —
        // `TerminalContextResolver` (Services) owns terminal eligibility and the CLI veto — and
        // would have to apply to every newline, not to the ones a snippet happened to produce.
        //
        // Founder decision 2026-09-03: a user who saved a multi-line snippet asked for a
        // multi-line snippet, and a developer pasting a code block into an editor is the
        // ordinary case rather than an accident to be policed.
        //
        // `snippetExpansionFired` still suppresses `CursorInsertionRepair` above, and that is a
        // separate decision that stands. The repair changes seam spacing and capitalisation,
        // which must never edit a saved signature — a fact about the CONTENT of an expansion,
        // not about how it is delivered.
        // The legacy payload is what a route falls back to; §6 decides per route
        // whether the candidate may be committed instead.
        let pasteText = payloads.legacyText
        // #3106: THIS take's id, read before the delivery awaits, so the arrival session that
        // reports up to 1.5 s later carries its own take and never a later one's.
        let deliveryTakeID = telemetryState.takeID
        var request = Self.deliveryRequest(
          computation: computation, targetApp: context.targetApp,
          recordedWindow: context.targetWindow, capturedFieldWindow: context.targetFieldWindow,
          takeID: deliveryTakeID,
          restoreClipboardAfterPaste: config?.restoreClipboardAfterPaste ?? false,
          keepDictationsOutOfClipboardHistory: config?.keepDictationsOutOfClipboardHistory
            ?? false,
          remoteDesktopPasteMode: config?.remoteDesktopPasteMode ?? .off,
          origin: .dictation)
        // #5331: the cascade joins this stop chord's modifier clear at entry. Only this dictation
        // route carries it; History, Paste Last and Undo never do.
        request.stopToken = context.stopToken
        // #5331 Phase B: the key paste waits for held keys only once this take is durably in
        // History (`permanentSaveRowID` is set only by this take's successful ordinary save), so
        // a wait that ends without a write never loses the take. A failed save keeps today's path.
        request.waitsForHeldKeys = outcome.permanentSaveRowID != nil
        // #5556: after the History save, so the saved row never carries a layout read off the screen.
        let screenReader = context.screenReader
        outcome.screenRead = screenReader?.outcome.rawValue
        // A box found only now (Chrome was still waking at the start) counts when it is the one read.
        if let nameEdits, let element = context.targetElement, let screenReader,
          screenReader.isBox(element)
        {
          request.screenVersion = Self.namesVersion(
            computation: computation, edits: nameEdits, isAllowed: { screenReader.isBox(element) })
        }
        if let element = context.targetElement,
          !context.snippetExpansionFired, let screenReader, screenReader.isMailBody(element),
          // Without them "Thanks, Elena" could be split in the middle of a sentence.
          let edges = Self.lineEdges(computation.caret.caretContext)
            ?? screenReader.lineEdges(of: element)
        {
          request.screenVersion = Self.emailVersion(
            of: request.screenVersion, computation: computation, edges: edges,
            languageCode: outcome.acceptedTranslationTarget?.rawValue
              ?? context.config?.lockedLanguageCode ?? resolution?.language
              // A short email rarely reaches the certainty the casing repair needs. The best guess
              // is enough here: the phrases of that language must still match.
              ?? DictationLanguageResolver.identify(text)?.language,
            isAllowed: { screenReader.isMailBody(element) },
            // Asked again right before the paste: a click while it waits can move the cursor.
            isLayoutAllowed: { screenReader.lineEdges(of: element) == edges })
        }
        let result = await deliverPaste(request)
        pasteResult = result
        let submittedNames = result.submittedScreenVersion?.hasNames == true
        outcome.emailLayoutApplied = result.submittedScreenVersion?.hasLayout == true
        if let nameEdits {
          outcome.screenFileNames = nameEdits.count.map { submittedNames ? $0 : 0 }
          outcome.screenCodeNames = nameEdits.codeCount.map { submittedNames ? $0 : 0 }
          outcome.screenCodeNameCheck = nameEdits.codeCount.map { _ in nameEdits.codeCheck.rawValue }
          outcome.screenNames = nameEdits.nameCount.map { submittedNames ? $0 : 0 }
          outcome.screenNameCheck = nameEdits.nameCount.map { _ in nameEdits.check.rawValue }
        }
        outcome.chordModifierClear = result.chordModifierClear
        outcome.heldKeyWait = result.heldKeyWait

        // WHICH payload actually went to the app, which `CURSOR_REPAIR` cannot
        // say because it is logged before the write happens.
        //
        // This is the gap that made the founder's original report
        // undiagnosable: the repair can decide `lowercased_first`, offer a
        // candidate, and the route can still commit the LEGACY text because
        // `payloadAtCommitBoundary` re-reads the caret and refuses when
        // anything changed. From the log alone those two outcomes were
        // indistinguishable — both showed `candidate=offered` and the user saw
        // the capital survive.
        //
        // A second line rather than a field on the first, only because the fact
        // does not exist until after the write. `tier` rides along so the two
        // can be matched without a timestamp join.
        // The FULL budget spend, which `CURSOR_REPAIR` structurally cannot show:
        // that line is written before the paste, and the commit-boundary
        // re-check runs after the target app is activated. On 2026-08-04 the
        // repair line reported a healthy 1.6 ms and the breaker tripped anyway,
        // because the whole overspend lived in the half no line covered.
        //
        // Everything before `|recheck|` was already on the repair line; the
        // suffix is new, and the total is what the cumulative cap is judged
        // against. That cap is `TerminalResolutionBudget.defaultTotal`, which
        // owns the current value — do not restate the number here, because a
        // second copy is what goes stale (it read "100 ms" until 2026-08-05).
        await AppLogger.shared.log(
          "CURSOR_COMMIT submitted=\(result.submittedPayload?.rawValue ?? "none") "
            + "tier=\(result.pasteTierLabel ?? "none") "
            + "timing=[\(terminalBudget.timingDescription)]",
          level: .info, category: "KernelFinalizationWiring")

        if case .delivered = result.outcome {
          // The text that actually LANDED, which is not always the one this
          // closure passed in: a route may have committed the contextual
          // candidate. `pasteCompletionRegistry`'s subscriber (#629) watches for
          // later edits to the pasted text and learns custom words from them, so
          // announcing the legacy payload after delivering the repaired one
          // would make our own spacing and casing look like the user correcting
          // us. Falls back to the legacy payload for `.legacy` and for a
          // delivered route that reported no payload at all.
          let plainText =
            switch result.submittedPayload {
            case .repaired: payloads.repairedText ?? pasteText
            case .fullStopJoin: computation.repair.fullStopJoin?.text ?? pasteText
            case .legacy, nil: pasteText
            }
          let submittedLayout =
            result.submittedScreenVersion?.hasLayout == true
            ? result.submittedPayload.flatMap { request.screenVersion?.layouts[$0] } : nil
          let namesText =
            submittedNames
            ? result.submittedPayload.flatMap { request.screenVersion?.names[$0] } : nil
          let deliveredText = submittedLayout?.text ?? namesText ?? plainText
          if let mark = context.casualRemovedMark, !context.snippetExpansionFired,
            submittedLayout?.hasSignOff != true,
            namesText == nil || nameEdits?.changesLastWord != true,
            let element = context.targetElement, let caretContext
          {
            let replaced =
              result.submittedPayload == .fullStopJoin
              ? computation.repair.fullStopJoin?.replacedLength ?? 0 : 0
            pendingFullStop = PendingFullStop(
              mark: mark, deliveredText: deliveredText,
              start: caretContext.selectionLocation - replaced, element: element)
          }
          outcome.practiceVerifiedEditor = result.verifiedPracticeEditor
          let screenEdits =
            (submittedNames ? namesText : nil).map {
              nameEdits?.appliedEdits(
                inPlain: plainText, namesText: $0, deliveredText: deliveredText) ?? []
            } ?? []
          pasteCompletionRegistry?.emit(
            PasteCompletionEvent(
              pastedText: deliveredText,
              destinationBundleID: context.targetApp?.bundleIdentifier,
              // #3106 PR A: the one post-write reader for THIS paste; #996 asks it after its
              // gates instead of capturing on its own.
              editCapture: result.arrivalCapture,
              // #3105: the join key from the learn events to this take's rows.
              takeID: deliveryTakeID,
              screenEdits: screenEdits,
              // #5716: the language of the DELIVERED text.
              isEnglish: DictationLanguageResolver.deliveredTextReadsAsEnglish(
                acceptedTranslation: outcome.acceptedTranslationTarget,
                language: outcome.cleanupLanguage, learnLanguage: outcome.learnLanguage)))
          deliveryOutcome = .pasted
        } else if case .notDelivered = result.outcome {
          // #5331 Phase B: wrote nowhere on purpose. No paste tier reaches the metrics (so no
          // Copied notice), the Escape Recovery precedent for an intentional no-write.
          pasteResult = nil
          deliveryOutcome = .suppressed
        } else {
          outcome.practiceCopiedToClipboard = result.fallbackClipboardChangeCount != nil
          deliveryOutcome = .clipboardOnly
        }
        // #3106: the committed arrival session runs AFTER the outcome above is fixed, off the
        // delivery path (nothing here or in the clipboard cleanup awaits it, and it is not counted
        // in the paste duration). Its timers hold it weakly, so this unstructured task is its
        // owner: it holds the session until the session's one report, including a potential
        // miss's full late-hit shadow, then lets it go. A later take starts its own session and
        // never cancels this one. PR A only observes: the report and its DEBUG line.
        if let arrivalCapture = result.arrivalCapture {
          Task { @MainActor in await arrivalCapture.terminated() }
        }
      } else if copyOnlyByPreference || config?.autoCopyToClipboard == true {
        // #2465: auto-copy never enters `PasteCascadeExecutor`, so it reaches the board without
        // passing any of the claim sites there. Same ownership failure as Tier 3, one layer up.
        ClipboardCleanup.deliveryClaimsBoard()
        let hideCopy = copyOnlyByPreference && config?.restoreClipboardAfterPaste == true
          && config?.keepDictationsOutOfClipboardHistory == true
        let copied = copyToClipboard(text, hideCopy ? .keptHidden : .kept)
        outcome.practiceCopiedToClipboard = copied
        // #5331: no paste follows; read or join the stop chord's key-up clear for this take's
        // report, never starting one.
        if let token = context.stopToken, let gate = context.chordModifierClear?.gate {
          outcome.chordModifierClear = await gate.awaitReceipt(for: token, mayRetry: false)
        }
        deliveryOutcome = copyOnlyByPreference ? .intentionalClipboard(copied: copied) : .clipboardOnly
      } else {
        deliveryOutcome = .clipboardOnly
      }

      let pipelineEnd = CFAbsoluteTimeGetCurrent()
      outcome.pipelineEndedAtSeconds = pipelineEnd
      outcome.pasteResult = pasteResult
      outcome.pasteDurationSeconds = pipelineEnd - pasteStart
      Self.updateTranscriptMetrics(
        outcome: outcome, context: context, telemetryState: telemetryState,
        deliveryOutcome: deliveryOutcome)
      Self.logPipelineTimingTotal(outcome: outcome)
      // PR-5 Rung 4.5 (#827): LID perf signpost `t_clipboard_write` —
      // gated on engine LID capability (NOT paste outcome). OLD pipeline
      // at `WhisperKitPipeline.swift:1079-1086` emits after finalize
      // regardless of cascade tier, including clipboard-only + auto-copy.
      // Source session id + LID-shape from `adapter.lastASRDiagnostics`
      // (per-session captured in adapter at `beginSession`).
      //
      // #2087: NOT for a suppressed delivery. This signpost names a clipboard
      // WRITE, and an escape recovery performs none — emitting it would put a
      // measurement of an event that did not happen into the timeline the
      // clipboard path is judged by. The pre-#2087 comment above is about which
      // PASTE tiers emit; every one of them wrote to the clipboard.
      if adapter.capabilities.supportsLanguageDetection, !disposition.isEscapeRecovery,
        deliveryOutcome != .suppressed
      {
        Self.emitLIDClipboardWriteSignpost(
          diagnostics: (adapter as? any ASREngineTelemetryProviding)?.lastASRDiagnostics)
      }
      return deliveryOutcome
    }

    // Logical clock — production values for the kernel's wedge detection
    // (PR-4 §3.6). `currentTick` quantizes `systemUptime` to 100 ms ticks
    // (precedent: `LoadProgressWatcher.currentTime`).
    currentTick = {
      UInt64(currentTime() / Self.tickDurationSeconds)
    }
    sleepTicks = { ticks in
      try? await Task.sleep(for: .seconds(Double(ticks) * Self.tickDurationSeconds))
    }
  }

  /// #3437: the seams Smart Insertion reads through. Dictation passes its injected ones; the Escape
  /// Recovery Undo delivery passes the live defaults.
  struct InsertionSeams {
    let readCaretContext:
      @MainActor (AXUIElement, TerminalResolutionBudget, ((TerminalContextRefusal) -> Void)?) ->
        PasteService.CaretContext?
    let focusedElementInTargetApp: @MainActor (pid_t) -> AXUIElement?
    let isRetryTargetUsable: @MainActor (AXUIElement) -> Bool
    let recoveredIsInRecordedWindow: @MainActor (AXUIElement, AXUIElement) -> Bool
    let seamCasingOracle: @Sendable (String?) async -> SeamCasingOracle
    let releaseOracleLease: @Sendable () -> Void
    let resolveLanguage:
      @Sendable (String?, Bool, String?, String, String) -> DictationLanguageResolver.Resolution
    let currentTime: @MainActor () -> TimeInterval

    /// The production seams: the ONE owner of each live default, which the wiring's initializer
    /// defaults and the Escape Recovery Undo delivery both read.
    static var live: InsertionSeams {
      InsertionSeams(
        readCaretContext: {
          PasteService.readCaretContext(element: $0, terminalBudget: $1, onTerminalRefusal: $2)
        },
        focusedElementInTargetApp: { PasteService.focusedElement(inAppWithPID: $0) },
        isRetryTargetUsable: { PasteService.isTextFieldRole($0) },
        recoveredIsInRecordedWindow: {
          PasteService.element(
            $0, isInWindow: $1, ax: LivePastedRegionAXOperations(),
            scheduler: TaskPastedRegionScheduler())
        },
        seamCasingOracle: { language in SeamCasingOracleRuntime.snapshot(for: language) },
        releaseOracleLease: { SeamCasingOracleRuntime.releaseDecisionLease() },
        resolveLanguage: {
          DictationLanguageResolver.resolve(
            lockedLanguage: $0, engineDetectsLanguage: $1, engineReportedLanguage: $2,
            text: $3, surroundingText: $4)
        },
        currentTime: { ProcessInfo.processInfo.systemUptime })
    }
  }

  /// The caret half of Smart Insertion: the field to insert into (the captured one, or the
  /// delivery-time retry's), whether the retry was attempted and how long its query took, the
  /// caret context, a terminal refusal, and the ONE terminal-resolution budget the delivery shares.
  struct InsertionCaret {
    let targetElement: AXUIElement?
    let retried: Bool
    let retryMs: Double?
    let caretContext: PasteService.CaretContext?
    let terminalRefusal: TerminalContextRefusal?
    let terminalBudget: TerminalResolutionBudget
  }

  /// The repair half of Smart Insertion: the payloads, the language resolution, the timeout's
  /// frozen snapshot (nil when the deadline did not fire) and the gate, which the caller still
  /// reads for healthy-delivery timing.
  struct InsertionRepair {
    let payloads: CursorInsertionRepair.PreparedPayloads
    let resolution: DictationLanguageResolver.Resolution?
    let casingSnapshot: LanguageRepairDeadlineGate.Snapshot?
    let gate: LanguageRepairDeadlineGate
    /// #5556: the payload that also puts back the previous dictation's full stop, or nil.
    let fullStopJoin: PasteService.FullStopJoin?
  }

  /// #5556: the previous dictation's ending, found right before the caret.
  struct FullStopJoinSeam: Sendable {
    let mark: Character
    let lastWord: PendingFullStop.LastWord
  }

  /// Both halves of one Smart Insertion computation.
  struct InsertionComputation {
    let caret: InsertionCaret
    let repair: InsertionRepair
  }

  /// #3437: Smart Insertion, the ONE entry the dictation delivery and the Escape Recovery Undo
  /// delivery share. `afterCaret` runs synchronously between the caret read and the awaited repair,
  /// so a caller's stamps and target assignment keep their place before the suspension point, and
  /// it returns the take facts the repair reads.
  static func computeInsertion(
    text: String, smartInsertion: Bool, targetApp: NSRunningApplication?,
    targetElement: AXUIElement?, targetWindow: AXUIElement?, seams: InsertionSeams,
    pendingFullStop: PendingFullStop? = nil,
    afterCaret: @MainActor (InsertionCaret) -> InsertionTakeFacts
  ) async -> InsertionComputation {
    let caret = readInsertionCaret(
      smartInsertion: smartInsertion, targetApp: targetApp, targetElement: targetElement,
      targetWindow: targetWindow, seams: seams)
    let facts = afterCaret(caret)
    let joinAfter: FullStopJoinSeam? =
      if !facts.snippetFired, let pendingFullStop, let context = caret.caretContext,
        let element = caret.targetElement,
        let lastWord = pendingFullStop.lastWord(in: context, element: element)
      {
        FullStopJoinSeam(mark: pendingFullStop.mark, lastWord: lastWord)
      } else {
        nil
      }
    let repair = await repairInsertion(
      text: text, caretContext: caret.caretContext, snippetFired: facts.snippetFired,
      lockedLanguageCode: facts.lockedLanguageCode,
      engineDetectsLanguage: facts.engineDetectsLanguage,
      engineReportedLanguage: facts.engineReportedLanguage,
      protectedSpellings: facts.protectedSpellings, seams: seams,
      joinAfter: joinAfter)
    return InsertionComputation(caret: caret, repair: repair)
  }

  /// Why a delivery was or was not repaired: the caret outcome name stamped and logged (#1785 §8).
  /// #3437: shared by the dictation delivery and the Escape Recovery Undo delivery.
  static func caretContextOutcome(
    smartInsertion: Bool, targetElement: AXUIElement?, terminalRefusal: TerminalContextRefusal?,
    caretContext: PasteService.CaretContext?
  ) -> String {
    if !smartInsertion { return "setting_off" }
    if targetElement == nil { return "no_target" }
    if let terminalRefusal { return terminalRefusal.rawValue }
    // #1932. A titled box is named separately so the field can see that
    // path working. The parser's own refusal names never get here —
    // `TerminalContextResolver` collapses all ten into
    // `terminal_screen_refused` on purpose, because that enum's raw values
    // are a shipped closed set — so a titled path that silently stopped
    // matching would be invisible without this. That is the six-week blind
    // spot #1926 sat in, and it is why declining this field on the
    // grounds that "the refusal side already shows it" was wrong.
    if caretContext?.terminalEvidence?.located.boxOpeningKind == .titled {
      return "terminal_read_titled_box"
    }
    if caretContext?.isScreenDerived == true { return "terminal_read" }
    return caretContext == nil ? "unreadable" : "read_selected"
  }

  /// The casing deadline's per-step timing for the `CURSOR_REPAIR` line, or "" when there is no
  /// evidence. #3437: shared by the dictation delivery and the Escape Recovery Undo delivery.
  static func casingTimingDescription(_ evidence: LanguageRepairDeadlineGate.Snapshot?) -> String {
    // The LOG reports healthy deliveries too; telemetry above does not.
    // Measuring the main-thread hop per target app is the open question
    // (#1946: all 9 field timeouts sit in 4 apps, and every app with a
    // native accessibility bridge is at zero), and a timeout-only trace
    // can only answer it by waiting for failures.
    guard let s = evidence else { return "" }
    func ms(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "-" }
    var parts = [
      "phase=\(s.phase.rawValue)",
      "lang=\(ms(s.languageMs))ms",
      "hop=\(ms(s.oracleFetchMs))ms",
      "repair=\(ms(s.repairMs))ms",
    ]
    if let inFlight = s.oracleInFlight {
      parts.append("stuck=\(inFlight)")
      parts.append("stuck_for=\(ms(s.oracleInFlightMs))ms")
    }
    parts.append("closures=\(s.oracleClosuresCompleted)")
    if let maxMs = s.oracleClosureMaxMs { parts.append("slowest=\(ms(maxMs))ms") }
    return parts.joined(separator: " ")
  }

  /// The `CURSOR_REPAIR` line: names and shapes only, never a word of the document. `origin` is
  /// nil for dictation and names an Escape Recovery Undo restore (#3437). Shared by both.
  static func cursorRepairLine(
    app: String?, caretOutcome: String?, rules: String?, candidateOffered: Bool,
    terminalTiming: String, casingTiming: String, retried: Bool, retryMs: Double?,
    origin: String? = nil
  ) -> String {
    "CURSOR_REPAIR app=\(app ?? "nil") "
      + "caret=\(caretOutcome ?? "nil") "
      + "rules=\(rules ?? "none") "
      + "candidate=\(candidateOffered ? "offered" : "none")"
      + (terminalTiming.isEmpty ? "" : " timing=[\(terminalTiming)]")
      + (casingTiming.isEmpty ? "" : " casing=[\(casingTiming)]")
      // #1980: local diagnostic only — production recovery-rate/latency
      // authority is the `caret_capture_retried`/`caret_capture_retry_ms`
      // telemetry (Chunk 3), which survives past this DEBUG-only log.
      + (retried ? " retry_ms=\(String(format: "%.1f", retryMs ?? 0))" : "")
      + (origin.map { " origin=\($0)" } ?? "")
  }

  /// The candidate rules as the one comma-joined label stamped and logged, or nil when none.
  static func repairRulesLabel(
    _ payloads: CursorInsertionRepair.PreparedPayloads, offersFullStopJoin: Bool = false
  ) -> String? {
    let rules = payloads.candidateRules + (offersFullStopJoin ? [.restoredFullStop] : [])
    return rules.isEmpty ? nil : rules.map(\.telemetryName).joined(separator: ",")
  }

  /// #5556: where the cursor is in its line, from the text Smart Insertion already read.
  private static func lineEdges(_ caret: PasteService.CaretContext?) -> LineEdges? {
    caret.map {
      LineEdges(
        startsLine: $0.leftWindow.last?.isNewline ?? true,
        endsLine: $0.rightWindow.first?.isNewline ?? true)
    }
  }

  /// #5556: the computed payloads laid out as an email, or nil when there is nothing to lay out.
  ///
  /// It changes the FINISHED payloads, so the seam rules run once and decide the same either way.
  ///
  /// - Parameter names: the same payloads with the names of the window. The layout is made from them.
  static func emailVersion(
    of names: PasteDeliveryRequest.ScreenVersion?, computation: InsertionComputation,
    edges: LineEdges, languageCode: String?, isAllowed: @escaping @MainActor () -> Bool,
    isLayoutAllowed: @escaping @MainActor () -> Bool
  ) -> PasteDeliveryRequest.ScreenVersion? {
    guard let language = EmailEnvelope.Language(code: languageCode) else { return names }
    func layout(_ text: String, startsLine: Bool) -> EmailEnvelope.Layout? {
      EmailEnvelope.layout(text, language: language, startsLine: startsLine, endsLine: edges.endsLine)
    }
    let repair = computation.repair
    var layouts: [PasteService.PastePayloadKind: EmailEnvelope.Layout] = [:]
    for (kind, text) in texts(of: repair) {
      // The join begins with the last word of the previous dictation, so it never opens the email.
      layouts[kind] = layout(
        names?.names[kind] ?? text, startsLine: kind != .fullStopJoin && edges.startsLine)
    }
    guard !layouts.isEmpty else { return names }
    return PasteDeliveryRequest.ScreenVersion(
      names: names?.names ?? [:], layouts: layouts, isAllowed: isAllowed,
      isLayoutAllowed: isLayoutAllowed)
  }

  private static func texts(of repair: InsertionRepair) -> [PasteService.PastePayloadKind: String] {
    var texts: [PasteService.PastePayloadKind: String] = [.legacy: repair.payloads.legacyText]
    texts[.repaired] = repair.payloads.repairedText
    texts[.fullStopJoin] = repair.fullStopJoin?.text
    return texts
  }

  // MARK: - Names on screen (#5556 part 3)

  /// The computed payloads with the names as the window spells them, or nil when nothing changes.
  static func namesVersion(
    computation: InsertionComputation, edits: ScreenNameEdits,
    isAllowed: @escaping @MainActor () -> Bool
  ) -> PasteDeliveryRequest.ScreenVersion? {
    let names = texts(of: computation.repair).compactMapValues { edits.text(in: $0) }
    return names.isEmpty
      ? nil : PasteDeliveryRequest.ScreenVersion(names: names, isAllowed: isAllowed)
  }

  /// The window that may change this text, or nil: the text is held or goes to the clipboard, a snippet
  /// supplied it, no names were read in time, or it is not English (the rules know how English sounds).
  private static func screenWithNames(
    for text: String, isHeld: Bool, hasSnippet: Bool, context: KernelSessionContext,
    translation: DictationTranslationTarget?, learnLanguage: String?
  ) -> ScreenReader? {
    guard !isHeld, !hasSnippet, let config = context.config, config.autoPasteToActiveApp,
      !config.copyOnlyByPreference, let reader = context.screenReader,
      reader.fileNames != nil || reader.codeNames != nil || reader.spelling != nil,
      let language = translation?.rawValue ?? config.lockedLanguageCode ?? learnLanguage
        ?? DictationLanguageResolver.identify(text)?.language,
      LanguageNormalizer.baseCode(language) == "en"
    else { return nil }
    return reader
  }

  /// Asks the word checks about the text that goes to the AI polish. Most questions about the final text are
  /// the same ones, so the paste finds their answers. The text itself does not change here.
  private static func askAboutNames(in request: TextProcessingContext, context: KernelSessionContext) {
    guard
      let reader = screenWithNames(
        for: request.text, isHeld: context.holdsText,
        hasSnippet: !request.protectedExpansions.isEmpty, context: context,
        translation: context.config?.translationTarget, learnLanguage: request.learnLanguage)
    else { return }
    let (text, saved) = (request.text, context.savedWords)
    if let codeNames = reader.codeNames, let check = context.codeNameCheck {
      let remembered = RememberedNameCheck(check)
      context.rememberedCodeNameCheck = remembered
      remembered.askAhead { codeNames.draft(text, saved: saved).questions }
    }
    if let spelling = reader.spelling, let check = context.screenNameCheck {
      let remembered = RememberedNameCheck(check)
      let codeNames = context.rememberedCodeNameCheck?.early
      context.rememberedNameCheck = remembered
      // One after the other, because the polish may need the processor too.
      remembered.askAhead {
        await codeNames?.value
        return spelling.draft(text, saved: saved).questions
      }
    }
  }

  /// What the window changes in this dictation, or nil when it is not asked.
  private static func screenNameEdits(
    for text: String, disposition: FinalizationDisposition, context: KernelSessionContext,
    outcome: KernelFinalizationOutcome
  ) async -> ScreenNameEdits? {
    outcome.screenFileNames = nil
    outcome.screenCodeNames = nil
    outcome.screenCodeNameCheck = nil
    outcome.screenNames = nil
    outcome.screenNameCheck = nil
    // The paste asks what is not answered yet.
    let (remembered, rememberedCode) = (context.rememberedNameCheck, context.rememberedCodeNameCheck)
    remembered?.stopAskingAhead()
    rememberedCode?.stopAskingAhead()
    guard
      let reader = screenWithNames(
        for: text, isHeld: disposition.isEscapeRecovery, hasSnippet: context.snippetExpansionFired,
        context: context, translation: outcome.acceptedTranslationTarget,
        learnLanguage: outcome.learnLanguage)
    else { return nil }
    let started = ContinuousClock.now
    let (before, saved, fileNames) = (outcome.rawText, context.savedWords, reader.fileNames)
    let fileRules: @Sendable () -> [ScreenNameEdits.Edit] = {
      fileNames?.edits(in: text, before: before, saved: saved) ?? []
    }
    let edits = await ScreenNameEdits.make(
      for: text, before: before, within: context.screenNameDeadline, codeNames: reader.codeNames,
      codeChecker: rememberedCode ?? context.codeNameCheck, spelling: reader.spelling, saved: saved,
      checker: remembered ?? context.screenNameCheck, blocked: context.blockedScreenPairs,
      fileRules: fileNames == nil ? nil : fileRules)
    let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
    let files = edits.map { String($0.count ?? 0) } ?? "late"
    let (names, questions) = (edits?.nameCount ?? 0, edits?.questionCount ?? 0)
    let (code, codeQuestions) = (edits?.codeCount ?? 0, edits?.codeQuestionCount ?? 0)
    let (check, codeCheck) = (edits?.check ?? .late, edits?.codeCheck ?? .late)
    let reused = (remembered?.reused ?? 0) + (rememberedCode?.reused ?? 0)
    Task {
      // Counts and closed values only: a name never reaches the log.
      await AppLogger.shared.log(
        "SCREEN_NAMES files=\(files) code=\(code) code_questions=\(codeQuestions) "
          + "code_check=\(codeCheck.rawValue) names=\(names) questions=\(questions) "
          + "check=\(check.rawValue) reused=\(reused) ms=\(ms)",
        level: .info, category: "KernelFinalizationWiring")
    }
    return edits
  }

  /// The cascade request for one Smart Insertion computation. #3437: shared by the dictation
  /// delivery and the Escape Recovery Undo delivery, so both submit the same fields from the same
  /// computation, including its ONE terminal-resolution budget.
  static func deliveryRequest(
    computation: InsertionComputation, targetApp: NSRunningApplication?,
    recordedWindow: AXUIElement?, capturedFieldWindow: AXUIElement?, takeID: String?,
    restoreClipboardAfterPaste: Bool, keepDictationsOutOfClipboardHistory: Bool,
    remoteDesktopPasteMode: RemoteDesktopPasteMode,
    origin: PasteDeliveryOrigin
  ) -> PasteDeliveryRequest {
    let payloads = computation.repair.payloads
    var request = PasteDeliveryRequest(
      legacyText: payloads.legacyText,
      repairedText: payloads.repairedText,
      caretContext: computation.caret.caretContext,
      // Asked of the RULES, not enumerated here. Listing the destructive
      // ones at this call site is how the first version missed
      // `.droppedTerminalPeriod` — a rule that also removes a character
      // the user dictated, found by cloud review. `deletesDictatedText`
      // is an exhaustive switch beside the enum, so a new rule cannot
      // inherit "not destructive" by being forgotten out here.
      candidateDeletesDictatedText: payloads.candidateRules.contains { $0.deletesDictatedText },
      targetApp: targetApp,
      targetElement: computation.caret.targetElement,
      // Same local boolean the outcome fields above were stamped from —
      // not re-derived from `targetElement` presence, which cannot tell
      // "retried and recovered" apart from "captured at record-start".
      targetElementIsRetried: computation.caret.retried,
      restoreClipboardAfterPaste: restoreClipboardAfterPaste,
      keepDictationsOutOfClipboardHistory: keepDictationsOutOfClipboardHistory,
      terminalBudget: computation.caret.terminalBudget,
      takeID: takeID,
      recordedWindow: recordedWindow,
      capturedFieldWindow: capturedFieldWindow)
    request.origin = origin
    request.remoteDesktopPasteMode = remoteDesktopPasteMode
    request.fullStopJoin = computation.repair.fullStopJoin
    return request
  }

  /// #3437: the caret half of Smart Insertion, shared by the dictation delivery and the Escape
  /// Recovery Undo delivery.
  static func readInsertionCaret(
    smartInsertion: Bool, targetApp: NSRunningApplication?, targetElement: AXUIElement?,
    targetWindow: AXUIElement?, seams: InsertionSeams
  ) -> InsertionCaret {
    // ONE cumulative terminal-resolution budget for this whole delivery,
    // created here and reused by every commit-boundary revalidation. A fresh
    // budget per route would let the total the user waits for grow with the
    // number of routes tried, which is the bound it exists to keep.
    let terminalBudget = TerminalResolutionBudget()

    // Read the caret ONCE, only when the frozen setting allows it and we
    // actually have a target. `readCaretContext` fails open, so a nil result
    // simply means no candidate.
    // The specific terminal refusal, so a wrong-case report can be diagnosed
    // from the log instead of guessed at. Names and shapes only.
    var terminalRefusal: TerminalContextRefusal?
    var element = targetElement
    var retried = false
    var retryMs: Double?
    let caretContext: PasteService.CaretContext? = {
      guard smartInsertion else { return nil }
      if element == nil {
        let retry = retryDeliveryTarget(
          app: targetApp, recordedWindow: targetWindow,
          currentTime: seams.currentTime,
          focusedElementInTargetApp: seams.focusedElementInTargetApp,
          isRetryTargetUsable: seams.isRetryTargetUsable,
          recoveredIsInRecordedWindow: seams.recoveredIsInRecordedWindow)
        retried = retry.retried
        retryMs = retry.queryMs
        if let recovered = retry.element { element = recovered }
      }
      guard let element else { return nil }
      return seams.readCaretContext(element, terminalBudget, { terminalRefusal = $0 })
    }()
    return InsertionCaret(
      targetElement: element, retried: retried, retryMs: retryMs, caretContext: caretContext,
      terminalRefusal: terminalRefusal, terminalBudget: terminalBudget)
  }

  /// #3437: the repair half of Smart Insertion, shared by the dictation delivery and the Escape
  /// Recovery Undo delivery.
  static func repairInsertion(
    text: String, caretContext: PasteService.CaretContext?, snippetFired: Bool,
    lockedLanguageCode: String?, engineDetectsLanguage: Bool, engineReportedLanguage: String?,
    protectedSpellings: Set<String>, seams: InsertionSeams,
    joinAfter: FullStopJoinSeam? = nil
  ) async -> InsertionRepair {
    // ONE call to the repair, which is the sole owner of the trailing-space
    // rule. Even with no context it returns today's payload, so Pipeline
    // never recreates that rule and the two can never drift apart.
    // The oracle reaches a separate spelling-service process, so this is the
    // one place on the paste path with an unbounded cross-process call. AX
    // reads here are already capped by `AXUIElementSetMessagingTimeout`
    // (0.5s); `NSSpellChecker` has no equivalent knob, so the call is bounded
    // here instead — stricter than the 0.5s we already accept.
    //
    // `withOffActorOrderedDeadline`, not bare `withDeadline`: on timeout the
    // runtime must be latched BEFORE paste resumes, so a later dictation can
    // never race an abandoned call against AppKit's one shared spell
    // checker. The OFF-ACTOR sibling, because this timeout handler touches
    // only lock-guarded state and the main-actor timer could not fire at all
    // while the main actor was blocked (#1946).
    // #628. A take that expanded a snippet takes the LEGACY payload: `repair` with no caret
    // context returns exactly that, so refusing the context here is the whole bypass and
    // needs no new branch inside the repair.
    //
    // The cost is real and was accepted at Gate 2 (plan §14.4): this take loses the
    // join-up that makes a half-typed sentence and a dictated ending read as one person's
    // writing. It is the safe answer for v1 because the repair owns seam spacing, seam
    // capitalisation and cross-seam de-duplication, any of which would silently edit a
    // saved email address, and "exactly as written" is the promise the feature is FOR.
    // Teaching the repair to treat a resolved expansion as an opaque region is filed as
    // the follow-up.
    let repairContext: CursorInsertionRepair.CaretText? =
      snippetFired
      ? nil
      : caretContext.map {
        CursorInsertionRepair.CaretText(
          left: $0.leftWindow, right: $0.rightWindow,
          // Read, not derived. This was `leftWindow.utf16.count ==
          // selectionLocation`, which is exact for a real caret and vacuous
          // for a terminal — both values come from the same string there, so
          // EVERY screen-derived context claimed to reach the start, wrapped
          // ones included. Each source now states the fact it alone knows.
          leftReachesDocumentStart: $0.leftReachesDocumentStart,
          // The narrow policy fact the repair needs. A screen-derived line is
          // ONE rendered row, so a payload carrying a line break is refused
          // rather than reasoned about — in a terminal a newline can submit
          // the command.
          isScreenDerived: $0.isScreenDerived,
          // #2258: a space anywhere in a browser's address bar blocks
          // pressing Enter to navigate. Services already did the AX work;
          // this is the same policy-fact-only handoff as `isScreenDerived`.
          isURLBarField: $0.isBrowserAddressBar)
      }

    // The caret windows we already read. A short mid-sentence continuation
    // cannot always be identified on its own, and that is exactly the
    // insertion this feature exists for.
    let surroundingText = caretContext.map { $0.leftWindow + " " + $0.rightWindow } ?? ""

    // #1921: language resolution now runs INSIDE this deadline. It used to
    // run above it, unbounded, on the paste path — a claim an earlier
    // revision of the plan asserted was already true and was not.
    //
    // One gate arbitrates both stages, because "which stage timed out" now
    // decides whether `SeamCasingOracleRuntime` may be disabled, and a
    // plain flag cannot answer it safely: cancellation here is best-effort
    // and cannot preempt a running operation, so the timeout can look, see
    // the language stage, decline to disable, and the un-preempted operation
    // can then enter the oracle anyway.
    // #3437: the `@Sendable` seams, bound to locals so the deadline operation captures them and
    // not the whole seam bundle, which also carries `@MainActor` closures.
    let resolveLanguage = seams.resolveLanguage
    let seamCasingOracle = seams.seamCasingOracle
    let releaseOracleLease = seams.releaseOracleLease
    let gate = LanguageRepairDeadlineGate()
    // The timeout path's frozen evidence. It cannot ride the operation's
    // return value, because on timeout the operation's value is discarded;
    // and `onTimeout` is `@Sendable`, so it cannot write to a captured
    // `var`. #1946 widened this from the resolution alone to the whole
    // snapshot — the gate froze it atomically, so carrying anything less
    // would reintroduce the two-source problem the gate exists to remove.
    let timedOutSnapshot =
      OSAllocatedUnfairLock<LanguageRepairDeadlineGate.Snapshot?>(initialState: nil)

    let deadlineResult = await withOffActorOrderedDeadline(
      seconds: 0.100,
      operation: {
        let resolution = resolveLanguage(
          lockedLanguageCode, engineDetectsLanguage, engineReportedLanguage,
          text, surroundingText)
        guard gate.beginRepair(resolution) else {
          // The deadline already claimed the phase, so repair must not
          // start. This return value is discarded by the deadline's own
          // single-claim rule; it exists to leave the closure, not to be read.
          // #1946: named for the DEADLINE, not the oracle — nothing here has
          // consulted one, and the old `.oracleTimedOut` asserted otherwise.
          // #2258: deliberately plain, never URL-bar-aware — see
          // `CursorInsertionRepair.legacyPayload`'s own doc comment for why.
          return (
            CursorInsertionRepair.legacyOnly(
              text: text, reason: .repairDeadlineMissed, language: resolution.language),
            resolution, nil as PasteService.FullStopJoin?
          )
        }
        // The oracle asks the gate before every consultation, which both
        // tells the timeout a genuinely stuck oracle from repair stalling
        // before it ever got there, and refuses the call outright once the
        // deadline has fired. `repair` has early exits and does spacing work
        // first, so "repair started" is not "the oracle is running"
        // (integration review); and cancellation cannot preempt a blocked
        // thread, so without the refusal an un-preempted repair would still
        // enter the real oracle after the timeout gave up (integration
        // review round 2). Every refusal keeps the capital.
        // `CursorInsertionRepair` stays unaware of the deadline: it remains
        // a pure function of the oracle it is handed.
        // Taken HERE, below resolution, because the oracle is per-language
        // now and the language is not known any earlier. A ready snapshot
        // holds a lease; `defer` releases it on every exit including the
        // discarded-on-timeout one, since the deadline cannot preempt this
        // closure and it always runs to completion.
        let oracleSnapshot = await seamCasingOracle(resolution.language)
        // Its OWN duration, because the phase cannot separate the fetch from
        // repair's own work — both sit in `.repair(oracleTouched: false)`.
        // This used to be a main-actor hop that cost exactly as long as the
        // main thread happened to be occupied, 1:1 (measured 2026-08-10,
        // issue-1946-artifacts/2026-08-10-hop-vs-pool.out). The production
        // default stopped hopping in #1946, so the mark now measures the
        // runtime's own lock-guarded fetch. It stays because an injected
        // test closure can still stall here.
        gate.mark(.oracleFetched)
        // Release ONLY IF a lease was actually taken. `snapshot(for:)` leases
        // on a ready answer and not on a refusal, so an unconditional release
        // is not merely harmless bookkeeping: leases carry no identity, so an
        // unmatched release decrements whichever decision currently holds the
        // count, and the drain may then start preparing while that decision is
        // still inside the shared spell checker — precisely the race the lease
        // exists to close. Grounded review r3, MED.
        let holdsOracleLease = oracleSnapshot.isAvailable
        defer {
          // Called directly, not queued onto the main actor (#1946 chunk 2).
          // The queued form released the lease only once the main actor was
          // next free, so a blocked main actor held the next language's
          // preparation behind a decision that had already finished.
          if holdsOracleLease { releaseOracleLease() }
        }
        let gatedOracle = oracleSnapshot.authorized(
          by: { label in gate.beginOracleUse(label) },
          didFinish: { token in gate.completeOracleUse(token) })
        let repaired = CursorInsertionRepair.repair(
          text: text,
          context: repairContext,
          protectedWords: protectedSpellings,
          language: resolution.language,
          oracle: gatedOracle)
        // #5556: the same deadline covers this second, pure pass; past it there is no join.
        let join = joinAfter.flatMap { seam in
          CursorInsertionRepair.fullStopJoin(
            text: text, mark: seam.mark, lastWord: seam.lastWord.word,
            separator: seam.lastWord.separator, right: repairContext?.right ?? "",
            protectedWords: protectedSpellings, language: resolution.language, oracle: gatedOracle
          ).map { joined in
            let replaced =
              joined.replacesLastWord
              ? (seam.lastWord.word ?? "") + seam.lastWord.separator : ""
            return PasteService.FullStopJoin(
              text: joined.text, replacedLength: replaced.utf16.count)
          }
        }
        // Immediately after repair returns and before this closure does, so
        // the window in which a FINISHED oracle still looks stuck is as
        // small as the runtime allows.
        gate.completeRepair()
        return (repaired, resolution, join)
      },
      onTimeout: {
        // One atomic freeze; everything the timeout reports comes from it.
        // Synchronous by contract (`TaskTimeout.swift:159-165`): this is one
        // lock take and adds no suspension point.
        let timeout = gate.timeOut()
        timedOutSnapshot.withLock { $0 = timeout }
        // Only a genuinely RUNNING oracle. A language-stage stall must not
        // disable an unrelated healthy component for the rest of the
        // process, and neither must one that had already succeeded.
        if timeout.shouldDisableOracle { SeamCasingOracleRuntime.disableAfterTimeout() }
      }
    )

    let casingSnapshot = timedOutSnapshot.withLock { $0 }
    let payloads =
      deadlineResult?.0
      ?? CursorInsertionRepair.legacyOnly(
        text: text,
        // #1946: the reason is now READ from what the gate froze, never
        // assumed. `oracle_timed_out` is reserved for a consultation that
        // genuinely began; every other stall says so. Reading a stale
        // `.oracleTimedOut` here is what made three causal theories
        // indistinguishable in the field.
        reason: casingSnapshot?.phase == .repairAfterOracle
          ? .oracleTimedOut : .repairDeadlineMissed,
        language: deadlineFallbackLanguage(
          frozen: casingSnapshot, lockedLanguageCode: lockedLanguageCode,
          engineDetectsLanguage: engineDetectsLanguage,
          engineReportedLanguage: engineReportedLanguage))
    let resolution = deadlineResult?.1 ?? casingSnapshot?.resolution
    return InsertionRepair(
      payloads: payloads, resolution: resolution, casingSnapshot: casingSnapshot, gate: gate,
      fullStopJoin: deadlineResult?.2)
  }

  /// #3876: the language for the payload delivered when the repair deadline fires, so a
  /// Japanese, Chinese or Thai take gets no trailing space on this path either. No
  /// recognition runs here; the deadline has already passed.
  /// - A resolution the gate froze wins, INCLUDING its nil language: the resolver abstained,
  ///   and nil keeps the spaced payload.
  /// - Otherwise a non-empty locked language, then a non-empty engine language only when the
  ///   engine detects languages (Parakeet stamps "en" on every take); otherwise nil.
  static func deadlineFallbackLanguage(
    frozen: LanguageRepairDeadlineGate.Snapshot?, lockedLanguageCode: String?,
    engineDetectsLanguage: Bool, engineReportedLanguage: String?
  ) -> String? {
    if let resolution = frozen?.resolution { return resolution.language }
    if let locked = lockedLanguageCode, !locked.isEmpty { return locked }
    if engineDetectsLanguage, let reported = engineReportedLanguage, !reported.isEmpty {
      return reported
    }
    return nil
  }

  /// What `retryDeliveryTarget` found: the adopted field (nil when nothing usable was recovered),
  /// whether the focused-element query was ATTEMPTED (true even when it returned nil or was
  /// rejected), and how long that one query took.
  struct DeliveryTargetRetry {
    let element: AXUIElement?
    let retried: Bool
    let queryMs: Double?
  }

  /// #1980 / #3304: the delivery-time retry of a record-start capture that found no field. Call it
  /// only when the captured element is nil and Smart Insertion is on; a captured element is never
  /// replaced. #3437: shared by the dictation delivery and the Escape Recovery Undo delivery.
  ///
  /// No `terminalBudget` here: that budget's own design deliberately
  /// exempts non-terminal apps from a tighter cap, and reusing it for the
  /// retry would silently reintroduce exactly that squeeze. The retry
  /// keeps the standard `PasteService.axMessagingTimeoutSeconds` bound.
  static func retryDeliveryTarget(
    app: NSRunningApplication?, recordedWindow: AXUIElement?,
    currentTime: @MainActor () -> TimeInterval,
    focusedElementInTargetApp: @MainActor (pid_t) -> AXUIElement?,
    isRetryTargetUsable: @MainActor (AXUIElement) -> Bool,
    recoveredIsInRecordedWindow: @MainActor (AXUIElement, AXUIElement) -> Bool
  ) -> DeliveryTargetRetry {
    // Whole-diff review (P2): `isTerminated` is checked before reading the
    // pid, not after. If the target app quit between record-start and
    // delivery, its pid can be reclaimed by an unrelated new process —
    // querying a dead app's OWN stored pid at that point would resolve to
    // whatever now holds it, and a coincidentally text-field-shaped
    // element there could receive the user's dictated text. A terminated
    // app can never be the one the user is dictating into.
    guard let app, !app.isTerminated else {
      return DeliveryTargetRetry(element: nil, retried: false, queryMs: nil)
    }
    let pid = app.processIdentifier
    let started = currentTime()
    let recovered = focusedElementInTargetApp(pid)
    let queryMs = (currentTime() - started) * 1000
    // Whole-diff review (P1): adopt the recovered element ONLY when it
    // is a usable text-insertion target. `context.targetElement == nil`
    // classifies as `.missing` at the paste layer, which STILL attempts
    // Tier 2 blind Cmd+V (#277's Chromium lazy-AX fallback — the reason
    // pasting itself already works today even when caret repair
    // silently no-ops). A recovered element that is NOT a text field
    // (e.g. Chrome reporting a container/AXWebArea mid-warm-up)
    // classifies as `.nonText` instead, which skips Tier 2 entirely and
    // falls to clipboard-only — turning a today-working automatic paste
    // into one requiring a manual Cmd+V. Keeping a non-text recovery
    // discarded (not adopted) preserves that existing fallback exactly.
    // Whole-diff review round 5 (P2): re-checked AFTER the query, not
    // only before it. `app.isTerminated` is bound to this specific
    // process instance (not merely a pid number), so if the app died
    // WHILE `focusedElementInTargetApp` was blocked and its pid was
    // immediately reclaimed, the pre-query check above cannot see
    // that — the query can return a real, plausible text field
    // belonging to the REPLACEMENT process. This narrows that window
    // to the query's own duration; it does not claim to close it
    // completely, matching this plan's disclosed same-app-not-same-
    // window residual-risk posture elsewhere (§2.2, §7).
    // #3304: with a recorded window, the recovered field must also be proven to sit in
    // it (an unreadable answer rejects), and liveness is re-checked after that read too.
    // A rejection keeps today's missing-target delivery, now protected by that window.
    if let recovered, !app.isTerminated, isRetryTargetUsable(recovered),
      recordedWindow.map({ recoveredIsInRecordedWindow(recovered, $0) }) ?? true,
      !app.isTerminated
    {
      return DeliveryTargetRetry(element: recovered, retried: true, queryMs: queryMs)
    }
    return DeliveryTargetRetry(element: nil, retried: true, queryMs: queryMs)
  }

  /// #145: did the user actually GET the ITN floor? True when ITN changed the
  /// text AND polish did not deliver a DISTINCT polished result — disabled /
  /// unavailable / too-short bypass (no polished text — since #1022 the
  /// "too short" skip leaves `polishedText` nil), ran-and-rejected (fell back
  /// to raw), OR ran-but-identical (polished == the post-ITN text). NOTE
  /// (corrected #1050): the ran-but-identical case ALSO sets
  /// `pipelineFellBackToRaw` (the `validatedText == context.text` arm in
  /// `LLMPolishStep`, surfaced as reason `no_change`); the explicit
  /// `polishedText == rawText` clause is a redundant safety net for any path
  /// that delivers polished == raw without the flag. In all cases the
  /// pasted text is the post-ITN text. `rawText` is the final chain text
  /// (post-ITN), set in `processText`. Internal for a direct parametric test.
  static func itnFloorDelivered(
    itnChanged: Bool,
    polishedText: String?,
    rawText: String?,
    pipelineFellBackToRaw: Bool
  ) -> Bool {
    guard itnChanged else { return false }
    return polishedText == nil || pipelineFellBackToRaw || polishedText == rawText
  }

  /// #5005 §3.7: whether a Record and translate take ends with untranslated text. `requested` is
  /// the target the take froze at its start (the session config), never the runner's
  /// `requestedTranslationTarget`, which describes what Ollama admitted, not what the user asked
  /// for. No warning for a known same-language target, a surviving accepted translation, or a
  /// true too-short take. AI Polish Off, Apple Intelligence, a local Ollama model, a timeout
  /// before admission, missing credentials and validator or snippet rejection all leave
  /// `accepted` nil and so warn. No language detector: an accepted reply is trusted as is.
  static func translationUndelivered(
    requested: DictationTranslationTarget?, spokenLanguage: String?,
    accepted: DictationTranslationTarget?, shortBypassed: Bool
  ) -> Bool {
    guard let requested, !requested.matchesSpokenLanguage(spokenLanguage) else { return false }
    return accepted == nil && !shortBypassed
  }

  /// #1358: given an EMPTY limb-chain display result, the deterministic recovery
  /// floor to deliver. First non-empty of: the post-ITN `deterministicText`
  /// (polish returned empty but the word-corrected/ITN'd text is intact — the
  /// #145 floor), else the raw ASR when it still holds lexical content after
  /// filler-stripping (a step erased a real word), else "" — which the kernel
  /// routes to the quiet `.noSpeech` terminal.
  ///
  /// The raw-ASR rank ALWAYS strips fillers (via `TextLexicalContent`) regardless
  /// of the `fillerRemovalEnabled` toggle: pasting a bare filler as a recovery
  /// floor is never desired (founder directive 2026-07-11). Pure + `@MainActor`
  /// (the filler classifier reads the shared regex). Tested parametrically.
  @MainActor
  static func emptyOutputRecoveryFloor(
    deterministicText: String, rawASR: String, language: String?, englishVetoed: Bool = false
  ) -> String {
    let deterministicFloor = deterministicText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !deterministicFloor.isEmpty { return deterministicFloor }
    if TextLexicalContent.hasLexicalContentAfterRemovingFillers(
      rawASR, language: language, englishVetoed: englishVetoed)
    {
      return rawASR.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return ""
  }

  private static func updateTranscriptMetrics(
    outcome: KernelFinalizationOutcome,
    context: KernelSessionContext,
    telemetryState: KernelTelemetryState,
    deliveryOutcome: KernelDeliveryOutcome
  ) {
    guard var transcript = outcome.transcript else { return }
    let asrLatency =
      outcome.asrStartedAtSeconds.flatMap { start in
        outcome.asrEndedAtSeconds.map { $0 - start }
      }
    let e2e =
      outcome.pipelineStartedAtSeconds.flatMap { start in
        outcome.pipelineEndedAtSeconds.map { $0 - start }
      }

    let itnFloorDelivered = Self.itnFloorDelivered(
      itnChanged: outcome.itnChanged,
      polishedText: outcome.polishedText,
      rawText: outcome.rawText,
      pipelineFellBackToRaw: outcome.pipelineFellBackToRaw)

    // The fallback fields were historically AFM-only (`polishMetadata != nil`).
    // #1358 added a provider-agnostic producer (the empty-output recovery
    // floor stamps `empty_output_floor` with no `polishMetadata`). Issue #158
    // widens this further: `outcome.llmProvider` is set on EVERY provider's
    // successful polish path (`LLMPolishStep.swift`, the AFM arm and the "all
    // other providers" arm both stamp it), so gating on its presence lets
    // every provider's `fell_back_to_raw`/`fallback_reason` through, not just
    // AFM's — a successful Claude/OpenAI/Gemini/Ollama/EG-1 call whose output
    // was later found unchanged or rejected by a post-generation guard now
    // reports honestly, matching what AFM has always reported. This is a
    // telemetry-only change: `pipelineFellBackToRaw` above (which drives
    // actual pipeline behavior) is unaffected.
    let emitFallbackFields =
      outcome.polishMetadata != nil || outcome.polishFallbackReason == "empty_output_floor"
      || outcome.llmProvider != nil

    transcript.metrics = ExecutionMetrics(
      asrLatencySeconds: asrLatency,
      llmLatencySeconds: outcome.polishDurationSeconds,
      pasteTier: outcome.pasteResult?.pasteTierLabel,
      deliveryOutcome: deliveryOutcome == .intentionalClipboard(copied: true)
        ? ExecutionMetrics.automaticPasteDisabledDelivery : nil,
      pasteLatencyMs: outcome.pasteResult?.durationMs,
      // #1785: why this dictation was or was not repaired, and which payload the
      // writing route submitted. `pastePayloadKind` stays nil when no route
      // reached a write at all, which is distinct from submitting the legacy one.
      smartInsertionEnabled: outcome.smartInsertionEnabled,
      caretContextOutcome: outcome.caretContextOutcome,
      caretCaptureRetried: outcome.caretCaptureRetried,
      caretCaptureRetryMs: outcome.caretCaptureRetryMs,
      repairRules: outcome.repairRules,
      screenRead: outcome.screenRead,
      emailLayoutApplied: outcome.emailLayoutApplied,
      screenFileNames: outcome.screenFileNames,
      screenCodeNames: outcome.screenCodeNames,
      screenCodeNameCheck: outcome.screenCodeNameCheck,
      screenNames: outcome.screenNames,
      screenNameCheck: outcome.screenNameCheck,
      pastePayloadKind: outcome.pasteResult?.submittedPayload?.rawValue,
      axDeclineReason: outcome.pasteResult?.axDeclineReason,
      axSettability: outcome.pasteResult?.axSettability,
      // #1921: carried through unchanged. Each hop transports exactly what the
      // previous one produced — no normalising, no substituting a default —
      // because a value that is quietly rewritten in transit is worse than one
      // that is dropped: the dropped one is visibly absent.
      languageResolutionSource: outcome.languageResolutionSource,
      languageConfidenceBucket: outcome.languageConfidenceBucket,
      targetApp: context.targetApp?.bundleIdentifier,
      // #3423: carried unchanged, like the fields above.
      focusOwnerState: context.focusOwnerState?.rawValue,
      coldStart: false,
      streamingMode: outcome.streamingMode,
      e2eSeconds: e2e,
      polishFilterTripped: outcome.polishMetadata?.filterTripped,
      polishFellBackToRaw: emitFallbackFields ? outcome.pipelineFellBackToRaw : nil,
      polishFallbackReason: emitFallbackFields ? outcome.polishFallbackReason : nil,
      itnRan: outcome.itnRan,
      itnChanged: outcome.itnChanged,
      itnFloorDelivered: itnFloorDelivered,
      itnSkipReason: outcome.itnSkipReason,
      itnLatencyMs: outcome.itnLatencyMs,
      itnLenBefore: outcome.itnLenBefore,
      itnLenAfter: outcome.itnLenAfter,
      punctuationStatus: outcome.punctuationStatus,
      punctuationRulesFired: outcome.punctuationRulesFired,
      punctuationLanguage: outcome.punctuationLanguage,
      punctuationResolutionSource: outcome.punctuationResolutionSource,
      // #2614: carried through unchanged, like the repair's resolution fields above.
      cleanupLanguage: outcome.cleanupLanguage,
      cleanupLanguageSource: outcome.cleanupLanguageSource,
      cleanupLanguageBucket: outcome.cleanupLanguageBucket,
      // #950 tail-trim diagnostic — kernel-computed, read from the shared
      // telemetry state (eligible Parakeet batch only; nil for streaming /
      // Whisper / non-success). Carried onto `dictation.completed`.
      tailDroppedMs: telemetryState.asrCompletedTelemetry?.droppedTailMs,
      tailHadEnergy: telemetryState.asrCompletedTelemetry?.tailHadEnergy,
      // #950 tail-preserve recovery + tuning signals.
      usedTailPreservation: telemetryState.asrCompletedTelemetry?.usedTailPreservation,
      recoveredTailMs: telemetryState.asrCompletedTelemetry?.recoveredTailMs,
      tailVoicedFraction: telemetryState.asrCompletedTelemetry?.tailVoicedFraction,
      tailRefusedReason: telemetryState.asrCompletedTelemetry?.tailRefusedReason,
      // #1232 tail-clip telemetry — kernel-computed classifier + lead signals,
      // read from the shared telemetry state. Carried onto `dictation.completed`.
      tailClipClassification: telemetryState.asrCompletedTelemetry?.tailClipClassification,
      captureTrailingSilenceMs: telemetryState.asrCompletedTelemetry?.captureTrailingSilenceMs,
      captureTail200Rms: telemetryState.asrCompletedTelemetry?.captureTail200Rms,
      captureTail200Peak: telemetryState.asrCompletedTelemetry?.captureTail200Peak,
      asrInputDurationMs: telemetryState.asrCompletedTelemetry?.asrInputDurationMs,
      asrLastTokenEndMs: telemetryState.asrCompletedTelemetry?.asrLastTokenEndMs,
      asrLastTokenGapMs: telemetryState.asrCompletedTelemetry?.asrLastTokenGapMs,
      asrChunked: telemetryState.asrCompletedTelemetry?.asrChunked,
      // #761 deterministic emoji-restore facts (counts only). Populated on a RESTORING
      // run — AFM, plus local Ollama on the fixed L3 prompt since #1948; nil for cloud,
      // hosted Ollama, EG-1, no-polish and pre-#761 records.
      emojiInInput: outcome.emojiRan ? outcome.emojiInInput : nil,
      emojiDropped: outcome.emojiRan ? outcome.emojiDropped : nil,
      emojiRestored: outcome.emojiRan ? outcome.emojiRestored : nil,
      emojiRestoreIncomplete: outcome.emojiRan ? outcome.emojiRestoreIncomplete : nil,
      emojiLatencyMs: outcome.emojiRan ? outcome.emojiLatencyMs : nil,
      // #3124: British preference and accepted swaps; both nil on every non-British take.
      englishSpelling: outcome.englishSpelling,
      spellingSwaps: outcome.englishSpelling == nil ? nil : outcome.spellingSwaps,
      // #1309 effective-path streaming telemetry — kernel-assembled from the
      // adapter's diagnostics (Whisper only; nil omitted). `streamingMode`
      // above stays the REQUESTED mode.
      streamingEffective: telemetryState.asrCompletedTelemetry?.streamingEffective,
      streamingDegradeReason: telemetryState.asrCompletedTelemetry?.streamingDegradeReason,
      streamingFinalPath: telemetryState.asrCompletedTelemetry?.streamingFinalPath,
      streamingDecodeCount: telemetryState.asrCompletedTelemetry?.streamingDecodeCount,
      whisperSilentTailDropped: telemetryState.asrCompletedTelemetry?.whisperSilentTailDropped,
      streamingCoveredSec: telemetryState.asrCompletedTelemetry?.streamingCoveredSec,
      tailDecodeSec: telemetryState.asrCompletedTelemetry?.tailDecodeSec,
      maxUnconfirmedWindowSec: telemetryState.asrCompletedTelemetry?.maxUnconfirmedWindowSec,
      stopWhileDecodeInFlight: telemetryState.asrCompletedTelemetry?.stopWhileDecodeInFlight,
      // #1914: copied without applying another policy. `LLMPolishStep` stamps
      // the per-attempt fact after generation and validation; empty-output
      // recovery above clears it when finalization reclassifies the result as
      // skipped. `emitFallbackFields` owns different telemetry.
      polishRanRemote: outcome.polishRanRemote,
      polishModelSize: outcome.polishModelSize,
      polishLocalDecode: outcome.polishLocalDecode,
      polishFastOutcome: outcome.polishFastOutcome,
      polishOpenAIAuth: outcome.polishOpenAIAuth,
      // #3038: same transport as `polishRanRemote`: stamped by `LLMPolishStep`, cleared by the
      // two non-validator fallbacks above, projected here without another policy.
      polishValidatorGuard: outcome.polishValidatorGuard,
      symbolTokens: outcome.symbolTokens
    )

    // #1946: assigned AFTER construction, not as eight more initialiser
    // arguments. With them inline the type-checker gave up on the expression
    // ("unable to type-check in reasonable time") — a real constraint of a
    // 40-argument memberwise init with mostly-optional parameters, not a style
    // choice. Same transport-unchanged rule as every other field here: copied
    // verbatim from the gate's frozen snapshot, never normalised or defaulted.
    // #5331: the key route's failure reason and the stop chord's modifier clear (paste and
    // copy-only routes alike).
    // Read from this delivery's own cascade result (nil on a copy-only take), never a field a
    // previous take could have left behind.
    transcript.metrics?.pasteCGEventFailure = outcome.pasteResult?.cgEventFailure?.rawValue
    transcript.metrics?.pasteModifierClear = outcome.chordModifierClear?.telemetryLabel
    // #5331 Phase B: the held-key wait's closed label and its waited time.
    transcript.metrics?.pasteKeyWait = outcome.heldKeyWait.map(HeldKeyPasteWait.telemetryLabel)
    transcript.metrics?.pasteKeyWaitMs = outcome.heldKeyWait?.waitedMs
    transcript.metrics?.casingDeadlinePhase = outcome.casingDeadlinePhase
    transcript.metrics?.casingLanguageMs = outcome.casingLanguageMs
    transcript.metrics?.casingOracleFetchMs = outcome.casingOracleFetchMs
    transcript.metrics?.casingRepairMs = outcome.casingRepairMs
    transcript.metrics?.casingOracleClosure = outcome.casingOracleClosure
    transcript.metrics?.casingOracleInflightMs = outcome.casingOracleInflightMs
    transcript.metrics?.casingOracleClosuresCompleted = outcome.casingOracleClosuresCompleted
    transcript.metrics?.casingOracleClosureMaxMs = outcome.casingOracleClosureMaxMs
    if let reason = outcome.pasteResult?.clipboardFallbackReason, reason != .standard {
      transcript.metrics?.clipboardFallbackReason = reason.rawValue
    }
    outcome.transcript = transcript
  }

  private static func logPipelineTimingTotal(outcome: KernelFinalizationOutcome) {
    let e2e =
      outcome.pipelineStartedAtSeconds.flatMap { start in
        outcome.pipelineEndedAtSeconds.map { $0 - start }
      } ?? 0
    let asr =
      outcome.asrStartedAtSeconds.flatMap { start in
        outcome.asrEndedAtSeconds.map { $0 - start }
      } ?? 0

    Task {
      await AppLogger.shared.log(
        "Pipeline timing TOTAL: \(String(format: "%.3f", e2e))s "
          + "(ASR=\(String(format: "%.3f", asr))s, "
          + "polish=\(String(format: "%.3f", outcome.polishDurationSeconds))s, "
          + "paste=\(String(format: "%.3f", outcome.pasteDurationSeconds))s)",
        level: .info, category: "PipelineTiming"
      )
    }
  }

  /// PR-5 Rung 4.5 (#827): LID perf signpost `t_clipboard_write` — fires
  /// when finalization completes for Whisper-mode sessions, regardless
  /// of paste outcome. Source session id + LID shape from
  /// `adapter.lastASRDiagnostics` (per-session captured in the WK adapter
  /// at `beginSession`; race-safe vs delayed emit). Matches OLD
  /// `WhisperKitPipeline.swift:1079-1086` emit format.
  private static func emitLIDClipboardWriteSignpost(
    diagnostics: KernelASRAdapterDiagnostics?
  ) {
    let id = diagnostics?.lidCaptureSessionID ?? 0
    let ts = String(format: "%.6f", CFAbsoluteTimeGetCurrent())
    var fields = [
      "lid_perf_signpost",
      "name=t_clipboard_write",
      "timestamp_s=\(ts)",
      "session_id=\(id)",
    ]
    if let voiced = diagnostics?.lidVoicedDurationSec {
      fields.append("voiced_duration_s=\(String(format: "%.3f", voiced))")
    }
    if let lidWindow = diagnostics?.lidWindowCount {
      fields.append("lid_window_count=\(lidWindow)")
    }
    if let clipKind = diagnostics?.lidClipKind {
      fields.append("clip_kind=\(clipKind)")
    }
    let message = fields.joined(separator: " ")
    Task {
      await AppLogger.shared.log(message, level: .info, category: "KernelFinalizationWiring")
    }
  }
}

extension PolishNotice {
  /// #5005 §3.7: the notice finalization creates for a Record and translate take that ended
  /// untranslated with no notice of its own (empty or echoed output, AI Polish Off, a provider
  /// that cannot translate, and the other rejections `translationUndelivered` covers). One owner,
  /// because the completion planner treats exactly this value as "no notice" on an Escape
  /// Recovery completion (`PipelineStateChangePlanner.noticeWithoutTranslationFact`): main
  /// creates no notice there, so the recovery offer must not gain a warning from it. No
  /// provider produces `translationFailureText`, so a flagged provider notice never equals it.
  static var untranslatedOnly: PolishNotice {
    PolishNotice(
      leadIn: .failed, text: PolishNotice.translationFailureText, isTranslationFailure: true)
  }
}
