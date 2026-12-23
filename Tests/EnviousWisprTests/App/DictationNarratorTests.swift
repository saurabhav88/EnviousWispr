import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline

/// #1558 (E1) / #1564 (E2). Freezes the copy contract: `DictationNarrator` is
/// the SOLE author of the founder-locked sentences and processing labels, no
/// reason leaks raw internal detail, and every processing phase keeps its exact
/// byte form across the three render surfaces.
@Suite struct DictationNarratorTests {

  // MARK: - Terminal notices (E1)

  @Test("every reason maps to its exact founder-locked sentence")
  func everyReasonMapsToLockedCopy() {
    let expected: [TerminalNoticeReason: String] = [
      // Audio capture error bucket (our-fault start / capture).
      .prepareFailed: "Audio capture error. Try again.",
      .modelWedged: "Audio capture error. Try again.",
      .modelLoadFailed: "Audio capture error. Try again.",
      .captureStartFailed: "Audio capture error. Try again.",
      .micWouldNotOpen: "Audio capture error. Try again.",
      .captureStalled: "Audio capture error. Try again.",
      .zeroSignal: "Audio capture error. Try again.",
      // Transcription error bucket (our-fault transcribe).
      .asrFailed: "Transcription error. Try again.",
      .asrWedged: "Transcription error. Try again.",
      .asrInterrupted: "Transcription error. Try again.",
      .noAudioCaptured: "Transcription error. Try again.",
      .asrEmptyWithSpeech: "Transcription error. Try again.",
      .emptyAfterProcessing: "Transcription error. Try again.",
      .unknown: "Transcription error. Try again.",
      // User-actionable.
      .permissionDenied: "Microphone access is off.",
      .noMicrophoneFound: "No microphone found. Please connect one.",
      // #4601 (founder 2026-11-15): the microphone start was not answered.
      .micNotResponding:
        "EnviousWispr can't reach your microphone. Another app's audio driver may be stuck. Restarting your Mac usually fixes this.",
      // Informational interruptions.
      .deviceRemoved: "Microphone disconnected.",
      .engineLost: "Recording interrupted.",
      .unknownInterruption: "Recording interrupted.",
    ]
    // The map must cover EVERY case — a new reason with no expected entry fails
    // here rather than silently defaulting.
    for reason in TerminalNoticeReason.allCases {
      guard let want = expected[reason] else {
        Issue.record("no expected copy for \(reason) — add it to the locked set")
        continue
      }
      #expect(DictationNarrator.copy(for: reason) == want)
    }
  }

  /// #4601: "How to fix" lands on the help section, not the top of the page. The help site makes
  /// each section's anchor from its heading (github-slugger), so this pins the heading and the
  /// app's fragment together: renaming either one alone fails here.
  @Test("the How to fix link targets the help section's heading anchor")
  func microphoneHelpLinkTargetsTheSection() throws {
    let url = DictationNarrator.microphoneNotRespondingHelpURL
    #expect(url.host() == "enviouswispr.com")
    #expect(url.path() == "/help/choosing-your-microphone/")
    #expect(url.fragment() == "when-enviouswispr-cant-reach-your-microphone")
    let article = try String(
      contentsOf: RepoRoot.url.appending(
        path: "website/src/content/help/choosing-your-microphone.md"),
      encoding: .utf8)
    #expect(article.contains("\n### When EnviousWispr can't reach your microphone\n"))
  }

  // MARK: - Processing phases (E2, #1564)

  /// The active-pill / main-window form uses three ASCII periods and the
  /// 60-minute cap prefix. Byte-exact — these must match today's literals.
  @Test("processing pill copy is byte-exact ASCII")
  func processingPillCopyByteExact() {
    #expect(DictationNarrator.copy(for: .transcribing) == "Transcribing...")
    #expect(DictationNarrator.copy(for: .polishing) == "Polishing...")
    #expect(
      DictationNarrator.copy(for: .transcribingMaxDurationReached)
        == "60-minute limit reached. Transcribing...")
    // Guard the ASCII vs Unicode distinction explicitly: the pill must NOT carry
    // the single Unicode ellipsis the badge uses.
    #expect(!DictationNarrator.copy(for: .transcribing).contains("\u{2026}"))
  }

  /// The toolbar status-badge form uses ONE Unicode ellipsis (`\u{2026}`),
  /// preserving today's `StatusBadge` bytes — NOT the ASCII pill form.
  @Test("processing status-badge copy keeps the Unicode ellipsis")
  func processingBadgeCopyKeepsUnicodeEllipsis() {
    #expect(DictationNarrator.statusBadgeCopy(for: .transcribing) == "Transcribing\u{2026}")
    #expect(DictationNarrator.statusBadgeCopy(for: .polishing) == "Polishing\u{2026}")
    // The max-duration case collapses to the plain transcribing badge (Channel B
    // never emits it, but the switch must be total and byte-stable).
    #expect(
      DictationNarrator.statusBadgeCopy(for: .transcribingMaxDurationReached)
        == "Transcribing\u{2026}")
    // Must NOT be the ASCII three-period form.
    #expect(!DictationNarrator.statusBadgeCopy(for: .transcribing).contains("..."))
  }

  /// The tight sidebar chip form uses no ellipsis at all.
  @Test("processing short copy has no ellipsis")
  func processingShortCopyHasNoEllipsis() {
    #expect(DictationNarrator.shortCopy(for: .transcribing) == "Transcribing")
    #expect(DictationNarrator.shortCopy(for: .polishing) == "Polishing")
    #expect(DictationNarrator.shortCopy(for: .transcribingMaxDurationReached) == "Transcribing")
    for phase in [
      ProcessingPhase.transcribing, .polishing, .transcribingMaxDurationReached,
      .loadingModel(engineLabel: "Whisper"),
    ] {
      let short = DictationNarrator.shortCopy(for: phase)
      #expect(
        !short.contains("...") && !short.contains("\u{2026}"), "\(phase) short copy has an ellipsis"
      )
    }
  }

  // MARK: - Post-completion + advisory warnings (E3, #1567)

  /// Every `RecordingWarningReason` maps to its founder-locked sentence. The
  /// four interrupted-tail cells and the interpolated reasons are pinned
  /// byte-exact; the two cleanups (model-not-downloaded, polish-failed) are the
  /// only strings that changed from today.
  @Test("warning reasons map to their exact founder-locked sentences")
  func warningReasonsMapToLockedCopy() {
    #expect(
      DictationNarrator.copy(for: .modelNotDownloaded(engineLabel: "Parakeet"))
        == "Parakeet isn't downloaded yet. Open Settings to download it.")
    #expect(
      DictationNarrator.copy(for: .modelRequiresExplicitRetry(engineLabel: "Parakeet"))
        == "Parakeet couldn't load. Choose Try Again in Settings > Dictation Settings > Engine.")
    #expect(DictationNarrator.copy(for: .polishFailed) == "Pasted without AI polish.")
    #expect(
      DictationNarrator.copy(
        for: .historySaveFailed(reason: HistorySaveErrorClass.fullDisk.userMessage))
        == "Couldn't save to history: disk is full")
    #expect(
      DictationNarrator.copy(for: .salvagedBeginning)
        == "Beginning of dictation was unclear and was skipped")
    #expect(
      DictationNarrator.copy(
        for: .interruptedTail(disclosure: .deviceRemoved, alsoTrimmedLead: false))
        == "Microphone disconnected. Text may be cut short.")
    #expect(
      DictationNarrator.copy(
        for: .interruptedTail(disclosure: .deviceRemoved, alsoTrimmedLead: true))
        == "Microphone disconnected. Words may be missing.")
    #expect(
      DictationNarrator.copy(
        for: .interruptedTail(disclosure: .otherInterruption, alsoTrimmedLead: false))
        == "Recording interrupted. Text may be cut short.")
    #expect(
      DictationNarrator.copy(
        for: .interruptedTail(disclosure: .otherInterruption, alsoTrimmedLead: true))
        == "Recording interrupted. Words may be missing.")
  }

  /// #2648's shared-resource refusal. **These three are NOT founder-locked** —
  /// they are new copy shipped with the engine claim, pinned here so a later
  /// edit is a deliberate one. Every holder is covered, from the enum itself
  /// rather than from a list written by hand, because the sentence a user reads
  /// depends on WHICH job is using the engine.
  @Test(
    "every shared-engine holder has its own sentence, and none of them mentions a slot",
    arguments: SharedEngineHolder.allCases)
  func sharedEngineBusyCopy(_ holder: SharedEngineHolder) {
    let expected: [SharedEngineHolder: String] = [
      .fileImport: "Transcribing a file. Please wait.",
      .crashRecovery: "Finishing a take. Please wait.",
      .dictation: "Already recording.",
      // #2787: the decode the user stopped waiting for still owns the engine.
      .abandonedDecode: "A take is stuck. Restart the app.",
      // #4052: founder-chosen wording.
      .meeting: "Transcribing a meeting. Please wait.",
    ]
    let sentence = DictationNarrator.copy(for: .sharedEngineBusy(holder: holder))
    #expect(sentence == expected[holder])
    // **The pill truncates rather than wrapping. Live UAT determines whether each sentence
    // fits; this character limit is a conservative editing heuristic, not a measured
    // width limit.** An earlier version of this note called it MEASURED, which one sentence
    // fitting cannot establish. Corrected by Codex.
    //
    // The old ceiling was 46, taken from the longest sentence shipped in the same catalog
    // entry ("Microphone disconnected. Text may be cut short.", 47). That was a guess
    // dressed as a measurement: a NEIGHBOUR's length says nothing about what fits, and the
    // neighbour may itself be cut off. It was. Live UAT on 2026-09-10 pressed the record key
    // during a real import and photographed the pill:
    //
    //   41 characters rendered as "A file is being transcribed. Pleas..." — TRUNCATED
    //   33 characters rendered in full
    //
    // 34 is that bracket. The same sweep found the crash-recovery sentence at 42, shipped
    // and cut off in the same place for the same reason; it is now 30.
    //
    // **This is still a proxy and the bracket is still the evidence.** A character count
    // cannot see a proportional font, and a sentence of 34 wide glyphs may yet overflow. The
    // instrument that decides is the screenshot; this cap only stops an obvious regression
    // between screenshots. Do not raise it without a new photograph.
    //
    // #4052 (2026-10-24): raised to 36 on a new photograph. Settings > Diagnostics > Pill
    // Preview played "Transcribing a meeting. Please wait." (36 characters) and the dev build's
    // pill rendered it in full with margin (`docs/feature-requests/4052-uat-evidence/
    // pill-meeting-en-crop.png`, main checkout). The bracket is now 36 shown in full versus 41
    // cut off.
    #expect(
      sentence.count <= 36,
      "\(sentence.count) characters will be cut off in the pill: \(sentence)")
    // The user has never heard of an inference slot, a lease or a claim; the
    // words name the job to wait for instead.
    //
    // **Matched as WORDS, not as substrings.** Substring matching incorrectly rejects
    // "please" because it contains "lease", which is how it refused the founder's own
    // chosen sentence. Token matching rejects standalone engineering words, including
    // hyphen-separated ones, without rejecting that innocent word.
    //
    // An earlier version of this note claimed the substring check would have ACCEPTED
    // "Engine-busy". It would have rejected it: that string contains "engine". Corrected by
    // Codex.
    func words(in text: String) -> Set<String> {
      Set(
        text.lowercased()
          .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
          .map(String.init))
    }
    // Two-way control THROUGH the tokenizer, because a matcher I just wrote is a hypothesis.
    // The first version built unrelated sets by hand, so it would still have passed with the
    // tokenizer broken. Found by Codex.
    #expect(words(in: "Engine-busy").contains("engine"))
    #expect(!words(in: "Please wait.").contains("lease"))
    let sentenceWords = words(in: sentence)
    for jargon in ["slot", "lease", "claim", "engine", "resource"] {
      #expect(
        !sentenceWords.contains(jargon),
        "the refusal sentence for \(holder) leaked the mechanism: \(sentence)")
    }
  }

  // MARK: - In-panel recording notices (E3, #1567)

  @Test("recording notices map to their exact founder-locked sentences")
  func recordingNoticesMapToLockedCopy() {
    #expect(
      DictationNarrator.copy(for: RecordingNoticeReason.approachingCap)
        == "Recording auto-stops in under a minute (60-minute cap)")
    #expect(
      DictationNarrator.copy(for: RecordingNoticeReason.autoStopUnavailable)
        == "Auto-stop on silence is unavailable right now")
    // #3544 P4: names no app, and does not claim a password field was observed.
    #expect(
      DictationNarrator.copy(for: RecordingNoticeReason.secureInputActive)
        == "Secure Input is on, so some keyboard features are paused")
    // #4841: founder-approved silent-mic copy, calm then strong.
    #expect(
      DictationNarrator.copy(for: RecordingNoticeReason.micSilent(.calm))
        == "We’re not hearing anything from your microphone.")
    #expect(
      DictationNarrator.copy(for: RecordingNoticeReason.micSilent(.strong))
        == "Your microphone isn’t sending sound. Stop and check it in Settings.")
  }

  // MARK: - Spoken announcements + fixed status copy (E4, #1569)

  /// Every `OverlayIntent` case maps to its exact spoken announcement — the words
  /// VoiceOver reads, byte-identical to the panel's retired inline literals. The
  /// three message-bearing cases compose the narrator's own reason copy.
  @Test("every overlay intent maps to its exact spoken announcement")
  func announcementsAreByteExact() {
    let chip = LanguageChipPayload(
      lang: "es", displayName: "Spanish", state: .askToLock, generation: 0)
    let cases: [(OverlayIntent, String)] = [
      (.hidden, "Recording complete"),
      (.recording(audioLevel: 0.5), "Recording started"),
      (.processing(phase: .transcribing), "Processing transcription"),
      (
        .processing(phase: .loadingModel(engineLabel: "Whisper")),
        "Transcribing in a moment. Whisper is warming up."
      ),
      (.clipboardFallback, "Text copied to clipboard"),
      (.accessibilityToast, "Accessibility permission needed for auto-paste"),
      (.warning(reason: .polishFailed), "Warning: Pasted without AI polish."),
      (.error(reason: .prepareFailed), "Error: Audio capture error. Try again."),
      (.interruption(reason: .deviceRemoved), "Interruption: Microphone disconnected."),
      (.passiveChip(payload: chip), "Detected Spanish"),
      (.cachingModel(engineLabel: "Parakeet"), "Getting dictation ready, one moment"),
      (.engineReady, "Dictation ready. Press to start."),
      (
        .recoveringLastRecording,
        "Recovering your last recording. Press Discard to skip."
      ),
      (.recoverySucceeded, "Recovered your last recording. Saved to History."),
      (
        .bluetoothAwareness,
        "Bluetooth microphone detected. Wait a moment before speaking on a cold start."
      ),
      (
        .escapeRecovery(transcriptID: UUID()),
        "Dictation cancelled. Press Undo to get it back, or find it in History."
      ),
    ]
    for (intent, want) in cases {
      #expect(DictationNarrator.announcement(for: intent) == want)
    }
  }

  /// #2087: the Escape Recovery announcement must not be spoken as a failure.
  ///
  /// This is #1891's lesson applied to a new intent: a screen-reader user who
  /// hears "Error:" or "Warning:" in front of a sentence saying their recording
  /// was KEPT is told the exact opposite of what happened, and the words after
  /// the prefix cannot undo it. Nothing went wrong on this path — the app did
  /// what the user asked, and is offering the result back.
  ///
  /// Also asserts the announcement names History. The pill dwells for 3 seconds
  /// and the whole feature exists for people who were not watching, so the
  /// spoken form must carry the unhurried door, not only the fast one.
  @Test("the escape-recovery announcement is not spoken as a failure")
  func escapeRecoveryAnnouncementIsNotAFailure() {
    let spoken = DictationNarrator.announcement(for: .escapeRecovery(transcriptID: UUID()))

    #expect(!spoken.hasPrefix("Error:"), "nothing failed on this path")
    #expect(!spoken.hasPrefix("Warning:"), "nothing failed on this path")

    // The word "cancel" USED to be forbidden here, on the reasoning that the
    // take was kept rather than cancelled. Founder decision 2026-08-18 reverses
    // that: the copy now names the event the user caused — they did cancel —
    // and then offers the reversal. Naming the act is not the same as
    // announcing a loss, which is what this path must never do.
    //
    // So the guard moves from the WORD to the CLAIM. Saying "cancelled" is
    // allowed; saying the text is gone is not, because it would be false and it
    // is the one thing a listener cannot check for themselves.
    for lie in ["discarded", "deleted", "lost", "thrown away"] {
      #expect(
        !spoken.lowercased().contains(lie),
        "the text was kept — the announcement must never say it was \(lie)")
    }

    #expect(
      spoken.contains(DictationNarrator.escapeRecoveryPillAction),
      "the one action must be named, and named the same as the button")
    #expect(spoken.contains("History"), "the 24-hour door must be named, not only the pill")
  }

  /// The fixed status-pill / window / badge / sidebar copy is byte-identical to
  /// today's retired renderer literals (founder-locked 2026-07-15).
  @Test("fixed status copy accessors are byte-exact")
  func fixedStatusCopyByteExact() {
    #expect(DictationNarrator.coldStartTitle == "Getting dictation ready…")
    #expect(
      DictationNarrator.coldStartSubtitle(engineLabel: "Parakeet")
        == "Parakeet is warming up")
    #expect(DictationNarrator.readyTitle == "Ready — press to dictate")
    #expect(DictationNarrator.clipboardFallbackText == "Copied. Press \u{2318}V to paste")
    #expect(DictationNarrator.accessibilityToastText == "Auto-paste needs Accessibility")
    #expect(DictationNarrator.recoveryTitle == "Recovering your last recording…")
    #expect(DictationNarrator.recoverySubtitle == "Anything saved lands in History")
    #expect(DictationNarrator.recoveryAccessibilityLabel == "Recovering your last recording")
    #expect(DictationNarrator.recoverySucceededTitle == "Recovered your last recording")
    #expect(DictationNarrator.recoverySucceededSubtitle == "Saved to History")
    #expect(
      DictationNarrator.recoverySucceededText == "Recovered your last recording. Saved to History.")
    #expect(DictationNarrator.loadingModelStatus == "Loading model...")
    #expect(DictationNarrator.loadingModelBadge == "Loading model\u{2026}")
    #expect(DictationNarrator.loadingModelSidebar == "Loading Model")
    #expect(DictationNarrator.recordingStatus == "Recording")
    #expect(DictationNarrator.errorStatus == "Error")
  }

  /// #1897 — the IN-PROGRESS recovery subtitle must not assert the outcome the
  /// SUCCESS subtitle asserts. The byte-exact test above pins today's wording;
  /// this one pins the founder's 2026-08-12 decision ("stop promising"), so a
  /// future rewording cannot quietly reintroduce a promise while staying green.
  ///
  /// The check is a substring test rather than a word list because the defect
  /// had exactly that shape: the old subtitle was "Saved to History when it's
  /// done", which CONTAINS the success claim "Saved to History" verbatim and
  /// merely appends a timing clause. So this assertion is a genuine two-way
  /// control — it fails against the string this issue removed, and passes
  /// against the conditional one that replaced it. Verified in both directions.
  ///
  /// A recovery can end without producing text, so the in-progress pill cannot
  /// know that anything will be saved. Only the success pill, which fires after
  /// text has landed, may say so. Rates and what an empty result does and does
  /// not establish are owned by the `recoveryEmptyText` doc comment in
  /// `SentryBreadcrumb`; deliberately not restated here, because four review
  /// rounds on this change killed four restatements.
  ///
  /// **What this test does NOT catch, stated so nobody trusts it further than it
  /// goes.** It is a REVERT guard, not a promise detector. The first fix for this
  /// issue shipped "Anything found goes to History", which passes here and was
  /// still a promise — it conditions on speech being found while silently
  /// asserting the save, and `transcriptStore.save` can throw. Cloud review
  /// caught that; this assertion could not have. A differently-worded promise
  /// will pass. The durable check is the reasoning recorded on
  /// `DictationNarrator.recoverySubtitle`: enumerate every link that can defeat
  /// delivery, and condition on the LAST one.
  @Test("the in-progress recovery subtitle never asserts the success claim")
  func recoveryInProgressSubtitleMakesNoPromise() {
    #expect(
      !DictationNarrator.recoverySubtitle.contains(DictationNarrator.recoverySucceededSubtitle))
    // Guard the control itself: if the success subtitle ever stopped making an
    // unconditional save claim, the assertion above would pass vacuously.
    #expect(DictationNarrator.recoverySucceededSubtitle == "Saved to History")
  }

  /// #4069: founder-chosen wording (2026-10-24, option A). The longer instruction lives in the
  /// switch's help line. 36 is the approved editing limit from `sharedEngineBusyCopy`, not a
  /// measured width; the rendered fit is checked by screenshot in Live UAT.
  @Test("dictation turned off during meetings has its own short sentence")
  func dictationOffDuringMeetingCopy() {
    let sentence = DictationNarrator.copy(for: .dictationOffDuringMeeting)
    #expect(sentence == "Dictation is off during meetings.")
    #expect(
      sentence.count <= 36, "\(sentence.count) characters is over the 36-character editing limit")
    #expect(
      DictationNarrator.announcement(for: .warning(reason: .dictationOffDuringMeeting))
        == "Warning: Dictation is off during meetings.")
  }
}
