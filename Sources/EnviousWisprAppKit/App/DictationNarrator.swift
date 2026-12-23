import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPipeline
import Foundation

/// #1567 (heartpath E3): a typed fact for an in-panel recording notice rendered
/// through `RecordingOverlayPanel.flashRecordingNotice`. Distinct from
/// `.warning`: these appear inside the LIVE recording panel, not as a
/// post-completion pill, so they carry their own family rather than a
/// `RecordingWarningReason`. Lives in AppKit — the panel and its callers are the
/// only code that touches it; it never crosses into Pipeline.
enum RecordingNoticeReason: Equatable, Sendable {
  /// Within the last minute before the 60-minute cap. Persistent (nil dismiss).
  case approachingCap
  /// The VAD model can't load, so silence auto-stop is off. Timed (4 s dismiss).
  case autoStopUnavailable
  /// #3544 P4 (D4): a bare push-to-talk dictation started while Secure Input is on, so some
  /// keyboard features (the other-key rule) are paused. Timed (5 s dismiss). Names no app: macOS
  /// gives no reliable way to tell which app turned it on.
  case secureInputActive
  /// #4841: the microphone has been sending exact digital silence. Persistent
  /// (nil dismiss) until sound returns or the take ends; `.calm` at 5 s
  /// mid-take (6 s silent since start), `.strong` at 15 s. Never posted with
  /// `.none` (that level clears the notice instead).
  case micSilent(MicSilenceLevel)

  /// One kind per family, so calm and strong are the same notice for clearing.
  var kind: RecordingNoticeKind {
    switch self {
    case .approachingCap: .approachingCap
    case .autoStopUnavailable: .autoStopUnavailable
    case .secureInputActive: .secureInputActive
    case .micSilent: .micSilent
    }
  }
}

/// #4841: the family of an in-panel notice, independent of its level.
enum RecordingNoticeKind: Equatable, Sendable {
  case approachingCap
  case autoStopUnavailable
  case secureInputActive
  case micSilent
}

/// #1558 (E1) / #1564 (E2). The single, stateless authority that turns the
/// engine's typed facts into the customer-facing words shown on the pill, the
/// main window, the toolbar badge, and the sidebar status chip.
///
/// This is the "what we say" half of the one-voice split: the engine emits the
/// fact (`TerminalNoticeReason` for terminal failures/interruptions,
/// `ProcessingPhase` for the transcribe/polish stages), this narrator — and
/// ONLY this narrator — authors the English. It lives in AppKit because the
/// engine modules that produce the facts sit below AppKit and cannot author UI
/// copy without inverting dependency direction. Stateless (an `enum` with
/// static funcs): neither stored nor environment-injected. Promote to an
/// injected instance only if a test ever needs to swap the mapping.
///
/// Renamed from `TerminalNoticePresenter` in E2 once it began authoring more
/// than terminal notices. As of E4 (#1569) it is the SOLE voice (heartpath
/// step 6, "one voice" COMPLETE): every recording-lifecycle status/notice
/// literal — spoken announcements, status pills, the window/badge/sidebar status
/// words, and the recovery container AX label — is authored here and nowhere
/// else. The renderers (panel, main window, sidebar) are pure presenters.
enum DictationNarrator {

  // MARK: - Microphone not responding (#4601)

  /// The help section the "How to fix" button opens. One owner for the pill, the meeting notice
  /// and Setup. The fragment is the id the help site generates from the section heading
  /// "When EnviousWispr can't reach your microphone" (github-slugger, as Astro and the help
  /// catalog use); renaming that heading moves the anchor, so change both together.
  static let microphoneNotRespondingHelpURL = URL(
    string:
      "https://enviouswispr.com/help/choosing-your-microphone/#when-enviouswispr-cant-reach-your-microphone"
  )!

  /// The button on the "can't reach your microphone" notice (pill and meeting).
  static var microphoneHelpButtonLabel: String {
    String(
      localized: "How to fix",
      comment:
        "Button on the notice that the microphone did not answer: opens the help page with steps to fix it.")
  }

  /// What VoiceOver says for that button, because "How to fix" alone does not say what opens.
  static var microphoneHelpAccessibilityLabel: String {
    String(
      localized: "Open microphone troubleshooting help",
      comment:
        "VoiceOver label for the How to fix button on the microphone-not-responding notice. It opens a help page in the browser.")
  }

  // MARK: - Terminal failures / interruptions (E1)

  /// The six sentences are founder-LOCKED (issue #1558, 2026-07-15). The design
  /// rule: `[Category] error. Try again.` = our bug, just retry (a deliberate
  /// self-triage channel — a user reporting "Transcription error" names the
  /// stage with no logs); a plain sentence = a true event that happened. Raw
  /// internal detail never reaches here — it stays owned by the producer's
  /// Sentry site.
  static func copy(for reason: TerminalNoticeReason) -> String {
    switch reason {
    // Our-fault start / capture failures → retry.
    case .prepareFailed, .modelWedged, .modelLoadFailed, .captureStartFailed,
      .micWouldNotOpen, .captureStalled, .zeroSignal:
      return String(
        localized: "Audio capture error. Try again.",
        comment:
          "Pill after a failed dictation: the recording could not start or capture audio. The user should retry."
      )
    // Our-fault transcribe failures (incl. "couldn't catch that") → retry.
    case .asrFailed, .asrWedged, .asrInterrupted, .noAudioCaptured,
      .asrEmptyWithSpeech, .emptyAfterProcessing, .unknown:
      return String(
        localized: "Transcription error. Try again.",
        comment:
          "Pill after a failed dictation: speech could not be turned into text. The user should retry."
      )
    // User-actionable.
    case .permissionDenied:
      return String(
        localized: "Microphone access is off.",
        comment: "Pill: macOS microphone permission is off for the app.")
    case .noMicrophoneFound:
      return String(
        localized: "No microphone found. Please connect one.",
        comment: "Pill: no input device is available.")
    // #4601 (founder 2026-11-15): the start was not answered. The cause is unknown to the app,
    // so the sentence says "may be"; never a diagnosis.
    case .micNotResponding:
      return String(
        localized:
          "EnviousWispr can't reach your microphone. Another app's audio driver may be stuck. Restarting your Mac usually fixes this.",
        comment:
          "Pill and meeting notice: the microphone did not answer when recording started. The cause is unknown; another app's audio driver is only a possibility, so keep 'may'. Restarting the Mac is the usual fix.")
    // Informational interruptions (audio was saved).
    case .deviceRemoved:
      return String(
        localized: "Microphone disconnected.",
        comment: "Pill: the microphone was unplugged during recording. The audio so far was saved.")
    case .engineLost, .unknownInterruption:
      return String(
        localized: "Recording interrupted.",
        comment: "Pill: recording stopped unexpectedly. The audio so far was saved.")
    }
  }

  // MARK: - Processing / phase labels (E2, #1564)

  // The processing words are founder-LOCKED unchanged (2026-07-15). Three
  // byte-distinct render forms are preserved: the active pill and main window
  // use three ASCII periods; the toolbar status badge uses ONE Unicode ellipsis
  // (`\u{2026}`); the tight sidebar chip uses no ellipsis. They are three
  // presentation forms of one authority, not three authorities.

  /// Active-pill / main-window form: three ASCII periods, plus the 60-minute
  /// cap prefix on the max-duration variant.
  static func copy(for phase: ProcessingPhase) -> String {
    switch phase {
    case .transcribing:
      return String(
        localized: "Transcribing...",
        comment: "Pill and main window while speech is turned into text. Three ASCII periods.")
    case .polishing:
      return String(
        localized: "Polishing...",
        comment: "Pill and main window while AI polish rewrites the text. Three ASCII periods.")
    case .transcribingMaxDurationReached:
      return String(
        localized: "60-minute limit reached. Transcribing...",
        comment: "Pill when a recording hit the 60-minute cap and is now being transcribed.")
    case .loadingModel:
      // #5636 (founder 2026-12-23): not `coldStartTitle`, which means "that press did not record".
      return String(
        localized: "Transcribing in a moment…",
        comment:
          "Pill title after the user stopped talking, while the speech engine is still loading. The recording is finished and will be transcribed next."
      )
    }
  }

  /// Toolbar status-badge form: one Unicode ellipsis (preserves today's bytes).
  static func statusBadgeCopy(for phase: ProcessingPhase) -> String {
    switch phase {
    case .transcribing, .transcribingMaxDurationReached, .loadingModel:
      return String(
        localized: "Transcribing\u{2026}",
        comment: "Toolbar status badge while speech is turned into text. One ellipsis character.")
    case .polishing:
      return String(
        localized: "Polishing\u{2026}",
        comment: "Toolbar status badge while AI polish rewrites the text. One ellipsis character.")
    }
  }

  /// Tight sidebar status chip: no ellipsis (max-duration collapses to the
  /// plain word — Channel B never emits the max-duration case anyway).
  static func shortCopy(for phase: ProcessingPhase) -> String {
    switch phase {
    case .transcribing, .transcribingMaxDurationReached, .loadingModel:
      return String(
        localized: "Transcribing",
        comment:
          "Sidebar status chip while speech is turned into text. Very short space, no ellipsis.")
    case .polishing:
      return String(
        localized: "Polishing",
        comment:
          "Sidebar status chip while AI polish rewrites the text. Very short space, no ellipsis.")
    }
  }

  /// #1891 (epic #1876 Phase 2b) — THE SEVENTH SENTENCE, founder-approved
  /// verbatim 2026-07-31. Do not reword without a founder decision: #1558
  /// locked the six, and this adds exactly one.
  ///
  /// It is a PLAIN SENTENCE, not `[Category] error. Try again.`, and that is
  /// the whole point. Under the design rule at the top of this file the error
  /// form means "our bug, just retry" — which is false here and, worse,
  /// sends the user to do the one thing that cannot help. Capture worked. It
  /// recorded exactly what the microphone sent, which was nothing usable.
  ///
  /// Both reasons share one sentence deliberately: the user cannot act on the
  /// difference between a digitally silent channel and a signal floor below
  /// every dead-air threshold, and the founder's model gives capture endings
  /// exactly two customer buckets rather than one per cause.
  ///
  /// The three causes are offered with "may" because we genuinely cannot tell
  /// them apart from the samples, and the app never claims a mute it cannot
  /// substantiate (#1876 product decision 1).
  static func copy(for reason: TerminalAdvisoryReason) -> String {
    switch reason {
    case .zeroSignal, .vadGateNoSpeech, .noTransport:
      return String(
        localized:
          "Audio isn't capturing. Your lid may be closed, your headset muted, or there may be a hardware issue. Please check your microphone settings.",
        comment: "Pill when the microphone delivered only silence.")
    }
  }

  /// #2664. The same advisory when the take came from a multi-input audio
  /// interface: it names the device and points at the one setting that fixes
  /// the common cause (the microphone is on a socket other than Input 1). Sentence
  /// FOUNDER-LOCKED at Gate 2, 2026-09-05; no dashes. A nil hint is the locked
  /// seventh sentence above, byte for byte, so every existing caller is unchanged.
  /// #3385: the approved Settings move supersedes only the locked route wording
  /// with Settings > Dictation Settings > Microphone. The device-specific
  /// remedy and the nil-hint sentence keep the #2664 contract above.
  static func copy(for reason: TerminalAdvisoryReason, hint: MultiInputAdvisoryHint?) -> String {
    guard let hint else { return copy(for: reason) }
    return String(
      localized:
        "Audio isn't capturing from \(hint.deviceName). Try a different input under Settings > Dictation Settings > Microphone.",
      comment:
        "Pill when a multi-input audio interface delivered only silence. %@ is the device name. Settings > Dictation Settings > Microphone is a place in this app."
    )
  }

  // MARK: - Post-completion + advisory warnings (E3, #1567)

  /// Founder-LOCKED 2026-07-15. Unchanged from today EXCEPT two approved
  /// cleanups: model-not-downloaded drops a banned em-dash and polish-failed
  /// drops a literal `--` — each becomes a clean two-sentence form.
  static func copy(for reason: RecordingWarningReason) -> String {
    switch reason {
    case .modelNotDownloaded(let engineLabel):
      return String(
        localized: "\(engineLabel) isn't downloaded yet. Open Settings to download it.",
        comment: "Pill: the chosen speech engine is not downloaded. %@ is the engine's name.")
    case .modelRequiresExplicitRetry(let engineLabel):
      return String(
        localized:
          "\(engineLabel) couldn't load. Choose Try Again in Settings > Dictation Settings > Engine.",
        comment:
          "Dictation warning and file import notice when the installed speech engine needs a manual retry. %@ is the engine name. Try Again and the settings path are app labels.")
    case .polishFailed:
      return String(
        localized: "Pasted without AI polish.",
        comment: "Pill: AI polish failed, so the unpolished text was pasted.")
    case .translationFailed(let message):
      return message
    case .clipboardPolishFailed(let copied, let reason):
      return copied ? String(localized: "Copied without AI polish. \(reason)") : reason
    case .historySaveFailed(let reason):
      // #3142: `reason` is already the whole translated sentence
      // (`HistorySaveErrorClass.userMessage`), so the pill shows it as is.
      return reason
    // #2087. States the OUTCOME the user has to act on — the words are gone —
    // rather than the mechanism, which is a crash-recovery file they never
    // heard of. No dash characters, per the content rules.
    case .escapeRecoveryUnavailable:
      return String(
        localized: "Couldn't keep this recording. It was discarded.",
        comment:
          "Pill after the user pressed Escape and the recording could not be kept for recovery.")
    case .salvagedBeginning:
      return String(
        localized: "Beginning of dictation was unclear and was skipped",
        comment: "Pill: the start of the recording was unusable and left out.")
    case .interruptedTail(let disclosure, let alsoTrimmedLead):
      switch (disclosure, alsoTrimmedLead) {
      case (.deviceRemoved, true):
        return String(
          localized: "Microphone disconnected. Words may be missing.",
          comment: "Pill: the microphone was unplugged; words at the start and end may be missing.")
      case (.deviceRemoved, false):
        return String(
          localized: "Microphone disconnected. Text may be cut short.",
          comment: "Pill: the microphone was unplugged; the end of the text may be missing.")
      case (.otherInterruption, true):
        return String(
          localized: "Recording interrupted. Words may be missing.",
          comment: "Pill: recording was interrupted; words may be missing.")
      case (.otherInterruption, false):
        return String(
          localized: "Recording interrupted. Text may be cut short.",
          comment: "Pill: recording was interrupted; the end of the text may be missing.")
      }
    case .dictationOffDuringMeeting:
      // #4069: founder-chosen wording (2026-10-24, option A). The full sentence, with how to turn
      // dictation back on, is the switch's help line on the EnviousMeet General tab.
      return String(
        localized: "Dictation is off during meetings.",
        comment:
          "Pill: the user turned on Turn off dictation during meetings and a meeting is recording, so the dictation key recorded nothing. Keep it short: a long sentence may not fit the pill, and its fit is checked on screen."
      )
    // #2648. Says what the user has to act on: nothing was recorded, and when
    // to try again. The mechanism is a single inference slot they have never
    // heard of, so the words name the JOB that is using it instead.
    //
    // **Length is a constraint, not a preference.** This renders in the 280x44
    // single-line notification pill (`PillCatalog.swift:210-216`), which
    // TRUNCATES rather than wrapping. Live UAT on 2026-09-09 showed the first
    // draft on screen as "A file is being transcribed. Try ag..." — the half
    // telling the user what to do was the half that got cut. The shipped
    // neighbours in this same pill top out around 46 characters
    // ("Microphone disconnected. Text may be cut short."), so these stay under
    // that. `DictationNarratorTests` holds the ceiling.
    case .sharedEngineBusy(let holder):
      switch holder {
      case .fileImport:
        // #2772 finding 8b: the founder chose this shorter wording. His first phrasing was
        // 58 characters and this pill truncates rather than wrapping. The character-count
        // test is a heuristic; live overlay UAT verifies fit. The earlier version of this
        // comment quoted the exact truncated string, which nobody had observed.
        return String(
          localized: "Transcribing a file. Please wait.",
          comment:
            "Pill: a file is being transcribed, so dictation must wait. Must fit a small single-line pill (about 40 characters)."
        )
      case .crashRecovery:
        // 42 characters, and MEASURED truncating in the same pill on 2026-09-10 by the
        // sweep that caught the file-import one. Pre-existing, shipped, and cut off in
        // exactly the same place. 30 fits.
        return String(
          localized: "Finishing a take. Please wait.",
          comment:
            "Pill: a previous recording is being recovered, so dictation must wait. Must fit a small single-line pill (about 40 characters)."
        )
      case .dictation:
        return String(
          localized: "Already recording.",
          comment: "Pill: a dictation is already in progress.")
      case .abandonedDecode:
        // #2787: the decode the user stopped waiting for still owns the engine.
        // Say what will actually work, not "try again soon" — on the machine
        // this was written for, soon never came.
        // 33 characters. #2787 shipped this at 45 against a 46 "ceiling" that #2772
        // photographed cutting a 41-character sentence short; the two met at the merge.
        return String(
          localized: "A take is stuck. Restart the app.",
          comment:
            "Pill: an earlier dictation is stuck and holds the speech engine. Must fit a small single-line pill (about 40 characters)."
        )
      case .meeting:
        // #4052: founder-chosen wording (2026-10-24).
        return String(
          localized: "Transcribing a meeting. Please wait.",
          comment:
            "Pill: a meeting transcript is being written on the speech engine, so dictation must wait. Must fit a small single-line pill (about 40 characters)."
        )
      }
    }
  }

  // MARK: - In-panel recording notices (E3, #1567)

  /// Founder-LOCKED unchanged (2026-07-15). Authored here even though these
  /// render through `flashRecordingNotice` (a live-panel banner), not the
  /// `.warning` pill — one voice, two render paths.
  static func copy(for reason: RecordingNoticeReason) -> String {
    switch reason {
    case .approachingCap:
      return String(
        localized: "Recording auto-stops in under a minute (60-minute cap)",
        comment: "Banner inside the recording panel in the last minute before the 60-minute limit.")
    case .autoStopUnavailable:
      return String(
        localized: "Auto-stop on silence is unavailable right now",
        comment:
          "Banner inside the recording panel: stopping automatically on silence is not available.")
    case .secureInputActive:
      return String(
        localized: "Secure Input is on, so some keyboard features are paused",
        comment:
          "Banner inside the recording panel: macOS Secure Input (often a password field) is on, so some of the app's keyboard features are paused. The dictation itself keeps recording. Names no app on purpose.")
    case .micSilent(.strong):
      return String(
        localized: "Your microphone isn’t sending sound. Stop and check it in Settings.",
        comment:
          "Notice next to the recording pill after 15 seconds in which the microphone sent only digital silence. The recording keeps going; it asks the user to stop and check the microphone in the app's Settings.")
    case .micSilent(.calm), .micSilent(.none):
      // `.none` is never posted (the tracker clears instead); falling back to the
      // calm sentence keeps the switch exhaustive without inventing copy.
      return String(
        localized: "We’re not hearing anything from your microphone.",
        comment:
          "Notice next to the recording pill after about 5 seconds in which the microphone sent only digital silence. The recording keeps going.")
    }
  }

  // MARK: - Spoken announcements (E4, #1569) — the app's VoiceOver voice.

  /// The single authority for every VoiceOver announcement the recording overlay
  /// posts. The panel keeps choosing the AX priority + target element; the words
  /// live here. Words byte-identical to today (founder-locked 2026-07-15).
  /// #2664: `hint` reaches only the `.advisory` arm; every other intent ignores it,
  /// and a nil hint keeps every spoken string byte-identical.
  static func announcement(for intent: OverlayIntent, hint: MultiInputAdvisoryHint? = nil)
    -> String
  {
    switch intent {
    case .hidden:
      return String(
        localized: "Recording complete",
        comment: "VoiceOver announcement from the recording overlay: recording ended.")
    case .recording(audioLevel: _):
      return String(
        localized: "Recording started",
        comment: "VoiceOver announcement from the recording overlay: recording began.")
    case .processing(phase: .loadingModel(let engineLabel)):
      return String(
        localized: "Transcribing in a moment. \(engineLabel) is warming up.",
        comment:
          "VoiceOver announcement from the recording overlay: recording ended and the speech engine is still loading. %@ is the engine's name."
      )
    case .processing(phase: _):
      return String(
        localized: "Processing transcription",
        comment:
          "VoiceOver announcement from the recording overlay: speech is being turned into text.")
    case .clipboardFallback, .remoteClipboardFallback:
      return String(
        localized: "Text copied to clipboard",
        comment:
          "VoiceOver announcement from the recording overlay: the text was copied instead of pasted."
      )
    case .screenSharingClipboardNotice(let verifiedOff):
      return screenSharingClipboardNoticeText(verifiedOff: verifiedOff)
    case .accessibilityToast:
      return accessibilityToastAnnouncement
    case .accessibilityToastUntranslated:
      // #5005: what the toast shows also says the translation fact; VoiceOver says it too.
      return sentences(accessibilityToastAnnouncement, PolishNotice.translationFailureText)
    case .warning(let reason):
      return String(
        localized: "Warning: \(copy(for: reason))",
        comment:
          "VoiceOver announcement from the recording overlay: %@ is the warning sentence shown on the pill."
      )
    case .error(let reason):
      return String(
        localized: "Error: \(copy(for: reason))",
        comment:
          "VoiceOver announcement from the recording overlay: %@ is the error sentence shown on the pill."
      )
    // #1891: NO "Error: " prefix. A screen-reader user would otherwise hear
    // the exact opposite of what the sentence says. This arm is the reason the
    // advisory is a separate intent rather than a suppression flag on `.error`.
    case .advisory(let reason): return copy(for: reason, hint: hint)
    case .interruption(let reason):
      return String(
        localized: "Interruption: \(copy(for: reason))",
        comment:
          "VoiceOver announcement from the recording overlay: %@ is the interruption sentence shown on the pill."
      )
    case .passiveChip(let payload):
      return String(
        localized: "Detected \(payload.displayName)",
        comment:
          "VoiceOver announcement from the recording overlay: a language was detected. %@ is the language name."
      )
    case .cachingModel(engineLabel: _):
      return String(
        localized: "Getting dictation ready, one moment",
        comment: "VoiceOver announcement from the recording overlay: the speech engine is loading.")
    case .engineReady:
      return String(
        localized: "Dictation ready. Press to start.",
        comment:
          "VoiceOver announcement from the recording overlay: the speech engine finished loading.")
    case .recoveringLastRecording:
      return String(
        localized: "Recovering your last recording. Press Discard to skip.",
        comment:
          "VoiceOver announcement from the recording overlay: a recording interrupted by a crash is being recovered. Discard is a button."
      )
    case .recoverySucceeded: return recoverySucceededText
    case .bluetoothAwareness:
      return String(
        localized: "Bluetooth microphone detected. Wait a moment before speaking on a cold start.",
        comment: "VoiceOver announcement from the recording overlay: the Bluetooth tip.")
    // #2087: no "Warning: " or "Error: " prefix — nothing went wrong. The
    // sentence names what happened and the one action, matching the pill's
    // copy (`Dictation cancelled` · Undo, see `escapeRecoveryPillTitle`). History
    // is named because a VoiceOver user who misses a 3-second dwell needs the
    // unhurried door, and the pill must never be the only way back to the text.
    case .escapeRecovery:
      return String(
        localized: "Dictation cancelled. Press Undo to get it back, or find it in History.",
        comment:
          "VoiceOver announcement from the recording overlay: the user pressed Escape. Undo is a button; History is the app's list of past dictations."
      )
    }
  }

  // MARK: - Fixed status-pill + window/badge/sidebar copy (E4, #1569). Byte-identical.

  /// #2087, founder-locked (revised 2026-08-18 after hand-testing the build); noun revised
  /// again by the founder's vocabulary decision of 2026-09-11 (#2807).
  ///
  /// Names the EVENT the user just caused, then offers the reversal. The earlier
  /// pair — "Recording kept" · Paste — announced our internal outcome and named
  /// a mechanism; the user's own act was cancelling, and "Undo" is the word for
  /// taking that back. It also stops the button reading as a second, competing
  /// paste beside History's, which does something different: History pastes
  /// wherever you are NOW, this returns the text to where you were dictating.
  ///
  /// #2807: a take made with the keybind is a Dictation and a file put through Transcribe
  /// a File is a Transcript, everywhere the app speaks. What was cancelled here is a
  /// dictation, so the pill says so. The verb, the Undo action and the announcement's
  /// shape are the 2026-08-18 lock, unchanged.
  static let escapeRecoveryPillTitle = String(
    localized: "Dictation cancelled",
    comment: "Pill title after the user pressed Escape during a dictation.")
  static let escapeRecoveryPillAction = String(
    localized: "Undo", comment: "Pill button after Escape: brings the cancelled dictation back.")

  static let coldStartTitle = String(
    localized: "Getting dictation ready…",
    comment: "Pill title while dictation is getting ready.")
  static func coldStartSubtitle(engineLabel: String) -> String {
    String(
      localized: "\(engineLabel) is warming up",
      comment: "Pill subtitle while the speech engine is preparing. %@ is the engine's name.")
  }
  // MARK: #3546 A3 Parakeet Ultra upgrade pills (founder-approved mocks, 2026-10-12)

  static func parakeetUpgradeTitle(for phase: ParakeetUpgradePillModel.Phase) -> String {
    switch phase {
    case .downloading:
      return String(
        localized: "Downloading Parakeet Ultra",
        comment: "Pill title when the Parakeet Ultra speech model starts downloading in the background.")
    case .installing:
      return String(
        localized: "Installing Parakeet Ultra…",
        comment: "Pill title when the user presses record while Parakeet Ultra is being loaded.")
    case .ready:
      return String(
        localized: "Parakeet Ultra is ready",
        comment: "Pill title once Parakeet Ultra has loaded and dictation uses it.")
    }
  }

  static func parakeetUpgradeSubtitle(for phase: ParakeetUpgradePillModel.Phase) -> String {
    switch phase {
    case .downloading:
      return String(
        localized: "Keep dictating. We’ll switch when it’s ready.",
        comment: "Pill line under Downloading Parakeet Ultra: dictation keeps working meanwhile.")
    case .installing:
      return String(
        localized: "Ready in a few seconds",
        comment: "Pill line under Installing Parakeet Ultra.")
    case .ready:
      return String(
        localized: "Press to dictate",
        comment: "Pill line under Parakeet Ultra is ready: press the dictation shortcut to start.")
    }
  }

  /// The spoken sentence: the title (without its ellipsis) and the line, as one.
  static func parakeetUpgradeAnnouncement(for phase: ParakeetUpgradePillModel.Phase) -> String {
    let title = parakeetUpgradeTitle(for: phase)
    let spokenTitle = title.hasSuffix("…") ? String(title.dropLast()) : title
    return "\(spokenTitle). \(parakeetUpgradeSubtitle(for: phase))"
  }

  // MARK: #4845 LIFE-5 AI polish download complete (founder-approved, 2026-11-22)

  static let polishDownloadCompleteTitle = String(
    localized: "AI polish download complete",
    comment: "Pill title once a downloaded AI polish model is loaded and ready for dictation.")

  static func polishDownloadCompleteSubtitle(modelName: String) -> String {
    String(
      localized: "\(modelName) is on for your next dictation.",
      comment:
        "Pill line under AI polish download complete. %@ is the AI polish model's name, such as EG-1 Mini.")
  }

  /// The spoken sentence: the title and the line, as one.
  static func polishDownloadCompleteAnnouncement(modelName: String) -> String {
    "\(polishDownloadCompleteTitle). \(polishDownloadCompleteSubtitle(modelName: modelName))"
  }

  // dash kept (founder 2026-07-15)
  static let readyTitle = String(
    localized: "Ready — press to dictate",
    comment: "Pill title when the speech engine finished loading.")
  static let clipboardFallbackText = String(
    localized: "Copied. Press \u{2318}V to paste",
    comment: "Pill when the text was copied instead of pasted. ⌘V is the paste shortcut.")
  /// Shortcut-neutral copied notice shared by History Paste and remote desktop copy-only fallbacks
  /// so Windows and Linux guests are never told to press Command-V (#1070).
  static let remoteCopiedText = String(
    localized: "Copied. Paste it yourself.",
    comment: "History: Paste could not press Command-V; the text is on the clipboard.")
  static let screenSharingClipboardOffText = String(
    localized: "Copied. Turn on Shared Clipboard in Screen Sharing",
    comment:
      "Pill when pasting into Apple Screen Sharing was skipped because Edit > Use Shared Clipboard is turned off."
  )
  static let screenSharingClipboardUnreadableText = String(
    localized: "Copied. Couldn't check Shared Clipboard in Screen Sharing",
    comment:
      "Pill when pasting into Apple Screen Sharing was skipped because EnviousWispr could not verify whether Shared Clipboard is turned on."
  )
  static func screenSharingClipboardNoticeText(verifiedOff: Bool) -> String {
    verifiedOff ? screenSharingClipboardOffText : screenSharingClipboardUnreadableText
  }
  static let accessibilityToastText = String(
    localized: "Auto-paste needs Accessibility",
    comment: "Pill: macOS Accessibility permission is needed to paste.")
  private static var accessibilityToastAnnouncement: String {
    String(
      localized: "Accessibility permission needed for auto-paste",
      comment:
        "VoiceOver announcement from the recording overlay: macOS Accessibility permission is needed to paste."
    )
  }
  /// #5005 §3.7: the Accessibility toast for a Record and translate take that ended
  /// untranslated: the toast's sentence, then the existing translation sentence.
  static var accessibilityToastUntranslatedText: String {
    sentences(accessibilityToastText, PolishNotice.translationFailureText)
  }
  /// #5005 §3.7: the copied notice drawn in that toast's place when the toast is not shown this
  /// session: the copied sentence, then the existing translation sentence.
  static var clipboardFallbackUntranslatedText: String {
    sentences(clipboardFallbackText, PolishNotice.translationFailureText)
  }
  /// Joins two sentences, ending the first with a full stop when it has no closing mark.
  private static func sentences(_ first: String, _ second: String) -> String {
    guard let last = first.last, !".!?。！？".contains(last) else { return "\(first) \(second)" }
    return "\(first). \(second)"
  }
  static let discardRecoveringRecordingLabel = String(
    localized: "Discard recovering recording",
    comment: "VoiceOver label of the Discard button on the recovery pill.")
  static let recoveryTitle = String(
    localized: "Recovering your last recording…",
    comment: "Pill title while a recording interrupted by a crash is recovered.")
  /// #1897 — CONDITIONAL, and it must stay that way. This read "Saved to History
  /// when it's done", which asserts an outcome the app cannot know yet, and a
  /// recovery that ends without text says nothing at all — so the pill had
  /// already promised something that never arrived.
  ///
  /// Founder decision 2026-08-12, given the choice between adding a failure
  /// notice and removing the promise: *"stop promising, just close the loop
  /// quietly."* The defect was only ever the promise. `OverlayIntent` therefore
  /// keeps exactly its two recovery cases and gains NO failure case, which is
  /// what this issue's body originally proposed and what that decision
  /// explicitly declines.
  ///
  /// **An announcement would be wrong because the cause is UNKNOWN, not because
  /// it is known-benign.** The single authority on what an empty recovery result
  /// does and does not establish is the `recoveryEmptyText` doc comment in
  /// `SentryBreadcrumb` — read it there rather than trusting any restatement,
  /// including this one. Its consequence for copy: a recogniser miss on real
  /// speech and a person who chose not to speak are indistinguishable here, so
  /// any sentence naming a reason asserts one of two possibilities we cannot
  /// tell apart.
  ///
  /// **Four review rounds on this one string each killed a different unsupported
  /// claim in this comment** — a promised delivery, a promise conditioned on the
  /// wrong link, an invented cause, and a statistic quoted with the wrong
  /// denominator. Every one was a fact restated here that is owned somewhere
  /// else. Hence the rule this block now follows: state the DECISION and point at
  /// the owner; do not reproduce its numbers or its reasoning. If you find
  /// yourself adding a figure here, put it where the contract lives instead.
  ///
  /// The quiet close needs no code: this pill is a transient notice with a 6s
  /// auto-dismiss (`RecordingOverlayPanel`), so a recovery that yields nothing
  /// already ends by the pill simply going away.
  ///
  /// **MORE THAN ONE link can defeat delivery, and a fix that closes only one
  /// is the same defect again.** This shipped as "Anything found goes to History" and
  /// cloud review killed it: conditioning on *found* still asserts the save.
  /// `RecoverySpoolReplayer` can produce text and then have
  /// `transcriptStore.save` throw (disk full, History unwritable), returning
  /// `.failed(.save)`; `RecoveryCoordinator` posts its notice only for
  /// `.recovered`, so that path shows nothing and the pill has again promised an
  /// outcome that never happened. Condition on the LAST link instead: only a
  /// transcript that actually saved reaches History, and that holds by
  /// construction because `transcriptCoordinator.append` is non-throwing and runs
  /// immediately after a successful `save`.
  static let recoverySubtitle = String(
    localized: "Anything saved lands in History",
    comment: "Pill subtitle during recovery. History is the app's list of past dictations.")
  /// The recovery pill's CONTAINER accessibility label (no ellipsis — distinct
  /// bytes from `recoveryTitle`). VoiceOver reads it as the group's spoken status.
  static let recoveryAccessibilityLabel = String(
    localized: "Recovering your last recording", comment: "VoiceOver label of the recovery pill.")
  /// #1464 — the recovery SUCCESS notice (green `.recoverySucceeded` pill).
  /// Title + subtitle for the visual pill; `recoverySucceededText` is the single
  /// spoken VoiceOver sentence. No em-dash (Rule 6). Founder-approved 2026-07-16.
  static let recoverySucceededTitle = String(
    localized: "Recovered your last recording",
    comment: "Pill title after a crash recovery succeeded.")
  static let recoverySucceededSubtitle = String(
    localized: "Saved to History", comment: "Pill subtitle after a crash recovery succeeded.")
  static let recoverySucceededText = String(
    localized: "Recovered your last recording. Saved to History.",
    comment: "VoiceOver announcement after a crash recovery succeeded.")
  // main-window body (ASCII ellipsis)
  static let loadingModelStatus = String(
    localized: "Loading model...",
    comment: "Main window status while the speech model loads. Three ASCII periods.")
  // toolbar badge (Unicode ellipsis)
  static let loadingModelBadge = String(
    localized: "Loading model\u{2026}",
    comment: "Toolbar status badge while the speech model loads. One ellipsis character.")
  // sidebar row (title-case, no ellipsis)
  static let loadingModelSidebar = String(
    localized: "Loading Model",
    comment: "Sidebar status row while the speech model loads. Title case, no ellipsis.")
  /// Shared by the toolbar badge and the sidebar row — one word, one authority.
  static let recordingStatus = String(
    localized: "Recording", comment: "Toolbar badge and sidebar status while recording.")
  // sidebar row + main-window `.error` heading (single word)
  static let errorStatus = String(
    localized: "Error", comment: "Sidebar status and main window heading after a failed dictation.")
}
