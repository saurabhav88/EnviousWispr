import Foundation

/// #1988: canonical copy for the "Live preview" setting.
///
/// Mirrors `LiveTranscriptionCopy` and `SpokenPunctuationCopy` in shape: one home
/// for every user-facing string, frozen by a test so a change is a conscious act.
///
/// **The description's job is to prevent the misunderstanding that prompted this
/// issue.** A real user turned on the setting called "Live transcription",
/// expected words to appear as he spoke, saw nothing, and asked whether the
/// feature was broken. So this copy says plainly what the preview is (something to
/// look at) and what it is not (the text you get). Anyone who reads it should not
/// be able to arrive at the wrong expectation.
///
/// Brand rule: no em-dashes or en-dashes in user-facing copy.
enum LivePreviewSettingsCopy {
  /// **The feature's name, settled 2026-08-18.**
  ///
  /// This said "On-screen Preview" while the sidebar and page title said
  /// "Live Preview" (`SettingsPage.swift`), so the page called itself two
  /// things. The older draft gave up the word "live" to avoid colliding with the
  /// "Live transcription" setting, which is the confusion #1988 was filed about
  /// — but the nav had already taken the word back, in the two most visible
  /// places on the page, where the copy guard could not see it.
  ///
  /// Founder decision: Live Preview everywhere. The collision is answered by
  /// renaming the OTHER setting to "Faster Transcription" (#2155, ships
  /// immediately after this), not by this one staying nameless.
  static let sectionHeaderResource = LocalizedStringResource("Live Preview",
    comment: "Live Preview settings: section header.")

  /// #3385: the visible name of the switch again (the Live Preview tab has no
  /// page header to say what it does), worded as the founder's design has it.
  static let toggleLabelResource = LocalizedStringResource("Show words while you speak",
    comment: "Live Preview settings: toggle label.")
  static var toggleLabel: String { String(localized: toggleLabelResource) }

  // MARK: - Language packs (#2080)

  static let packsHeaderResource = LocalizedStringResource("Languages",
    comment: "Live Preview settings: packs header.")
  static var packsHeader: String { String(localized: packsHeaderResource) }

  /// Explains the thing a user is otherwise left to infer: their Mac has only some
  /// of these, the missing ones are a download, and we will not take that decision
  /// for them. No size promise beyond "about" — Apple reports none, and the figure
  /// below is ours, measured, not theirs.
  static let packsDescription =
    String(
      localized:
        "Apple provides the speech for the on-screen preview. Your Mac already has some languages; the rest are about 140 MB each and download only when you ask. Nothing downloads on its own.",
      comment: "Live Preview settings: packs description.")

  static let packInstall = String(
    localized: "Download",
    comment: "Live Preview settings: pack install.")
  static let packInstalling = String(
    localized: "Downloading",
    comment: "Live Preview settings: pack installing.")
  static let packRetry = String(
    localized: "Try again",
    comment: "Live Preview settings: pack retry.")

  // MARK: - Kept languages (#5123)

  /// The kept section's title. macOS deletes a downloaded language unless an app keeps it, so the
  /// sheet lists what this app keeps, against the live limit (4 on a typical Mac).
  static func keptHeader(count: Int, limit: Int) -> String {
    limit > 0
      ? String(
        localized: "Installed (\(count) of \(limit))",
        comment: "Live Preview languages sheet: kept section title, kept count and limit.")
      : String(
        localized: "Installed (\(count))",
        comment: "Live Preview languages sheet: kept section title when no more can be kept.")
  }
  static let packRemove = String(
    localized: "Remove",
    comment: "Live Preview languages sheet: stop keeping a downloaded language.")
  static func packRemoveLabel(_ name: String) -> String {
    String(
      localized: "Remove \(name)",
      comment: "Live Preview languages sheet: accessibility label of a kept language's Remove button.")
  }
  static let packRemoving = String(
    localized: "Removing",
    comment: "Live Preview languages sheet: a Remove in progress.")
  static let packWaiting = String(
    localized: "Waiting",
    comment: "Live Preview languages sheet: a pressed Download or Remove waiting for the one running.")
  static let packDownloadAgain = String(
    localized: "Download again",
    comment: "Live Preview languages sheet: download a kept language macOS removed.")
  static let keptUnsecured = String(
    localized: "macOS may remove this language. If it does, download it again.",
    comment: "Live Preview languages sheet: a kept language the app could not hold.")
  static let keptMissing = String(
    localized: "Deleted by macOS. It still uses one place.",
    comment: "Live Preview languages sheet: a kept language macOS deleted.")
  static func unsecuredNotice(_ name: String) -> String {
    String(
      localized: "\(name) downloaded, but macOS may remove it. If it does, download it again.",
      comment: "Live Preview languages sheet: a download the app could not hold. The argument is the language name.")
  }
  static let keptFull = String(
    localized: "To download another language, remove one first.",
    comment: "Live Preview languages sheet: the kept limit is reached.")
  static func skippedAtLimit(_ name: String) -> String {
    String(
      localized: "\(name) was not downloaded because the list was full. You can download it now.",
      comment: "Live Preview languages sheet: a queued download refused at the kept limit, after a place was freed. The argument is the language name.")
  }
  static let keptZeroCapacity = String(
    localized: "This Mac can't keep more languages right now.",
    comment: "Live Preview languages sheet: macOS allows no kept languages right now.")
  static let packNoFreeSlot = String(
    localized: "macOS has no free place for another language right now. Try again later.",
    comment: "Live Preview languages sheet: Apple refused another language claim.")
  static let packDownloadInProgress = String(
    localized: "That language is already downloading.",
    comment: "Live Preview languages sheet: the language is downloading from another place.")
  /// #5282: the meeting language window lists the kept languages with Remove.
  static let meetingKeptFull = String(
    localized: "All installed languages are in use. Remove one under Installed to download another.",
    comment: "Meetings live words card: the kept-language limit is reached.")

  /// Placeholder and empty state for the language search. Wording matches `LanguageLockSheet`
  /// verbatim: the app already has a language search and a second phrasing for the same job would
  /// read as a different feature.
  static let packsSearchPlaceholder = String(
    localized: "Search by name or code",
    comment: "Live Preview settings: packs search placeholder.")
  static let packsNoSearchMatch = String(
    localized: "No language matches your search.",
    comment: "Live Preview settings: packs no search match.")

  /// Shown while the list is being read, which is two local inventory reads and moves
  /// no bytes over the network.
  ///
  /// **Deliberately NOT `packInstalling`.** Reusing "Downloading" here made every
  /// supported Mac open this page announcing a download that was not happening, which
  /// contradicts the promise three lines above it. A spinner is not a transfer, and a
  /// page that cries download while idle teaches the user to disbelieve the word when
  /// it is true.
  static let packsLoading = String(
    localized: "Checking which languages are on this Mac",
    comment: "Live Preview settings: packs loading.")

  /// Shown when the list itself could not be read. Distinct from an empty list on
  /// purpose: "we could not ask your Mac" and "your Mac supports none" are
  /// different facts, and showing an empty list for the first would be a lie.
  static let packsUnavailable =
    String(
      localized: "Could not read the language list from macOS. Reopen this page to try again.",
      comment: "Live Preview settings: packs unavailable.")

  /// Shown when one download fails. Says what to do rather than what went wrong,
  /// because the causes (offline, disk, Apple's servers) all have the same remedy.
  static let packInstallFailed =
    String(
      localized: "That download did not finish. Check your connection and try again.",
      comment: "Live Preview settings: pack install failed.")

  /// In the recording pill when the chosen language has no pack yet.
  ///
  /// Follows the precedent already shipping in `DictationNarrator.modelNotDownloaded`
  /// ("... isn't downloaded yet. Open Settings to download it."), so the app says
  /// this the same way twice rather than inventing a second phrasing. Names the
  /// language, because "a language" sends the user hunting through 54 rows.
  ///
  /// Length is a MEASUREMENT, not a guess: the pill caps this state at two lines
  /// (`RecordingOverlayPanel`), and every one of the 54 languages has to fit. See
  /// the plan's §14.
  static func previewNeedsLanguagePack(_ languageName: String) -> String {
    String(
      localized: "livePreview.languagePackNotDownloaded",
      defaultValue: "\(languageName) isn't downloaded yet. Open Settings to download it.",
      comment:
        "Recording pill and Live Preview: a language pack is missing. %@ is the language's name.")
  }

  // MARK: - Status card (#2154)

  /// The card's right column, one label + one detail per state.
  /// `LivePreviewStatusMapping` owns which one is shown; this owns the words.
  ///
  /// **Every label here claims READINESS and none claims that words are on
  /// screen.** A correctly configured preview still shows nothing when the user
  /// speaks a language it is not set to (`live-preview.md`
  /// RULE: a-language-mismatch-shows-NOTHING-not-garbage), so "showing your
  /// words" would be a promise this page cannot keep.

  static let statusActiveLabel = String(
    localized: "Activated",
    comment: "Live Preview settings: status active label.")
  static let statusActiveDetail = String(
    localized: "Ready to show your words while you speak.",
    comment: "Live Preview settings: status active detail.")

  static let statusOffLabel = String(
    localized: "Off",
    comment: "Live Preview settings: status off label.")
  /// **Deliberately promises nothing about what happens next.** The off state is
  /// checked BEFORE any engine detail, so switching on can land straight on
  /// "needs a download" or a missing language pack. An earlier draft said
  /// "switch it on to see your words while you speak", which is a promise this
  /// card cannot keep for every user who reads it.
  static let statusOffDetail =
    String(
      localized: "Switch it on and this bar will show whether anything else is needed.",
      comment: "Live Preview settings: status off detail.")

  // `statusUnavailableLabel` / `statusUnavailableDetail` were DELETED by #2154's
  // final sweep, not merely unused. "Not available on this Mac" was returned
  // from a guard reached by an OR of two independent causes — an old macOS and a
  // defective app package — so it could not name either, and it accused the
  // user's hardware for a build we shipped wrong. Each engine now answers with
  // its own reason. Do not reintroduce a generic both-unavailable sentence: the
  // condition that would produce it has no single honest wording.

  static let statusNeedsMacOS26Label = String(
    localized: "Apple's engine needs macOS 26",
    comment:
      "Live Preview settings: status needs mac os26 label. Apple's engine is the Apple speech engine."
  )
  /// Two details, for the same reason `statusUnsupportedLanguageDetail` has two:
  /// pointing at the Universal card is only useful when that card can actually
  /// help. A build shipped without its files makes the advice a dead end.
  static let statusNeedsMacOS26Detail =
    String(
      localized: "Pick the Universal engine below, which works on macOS 14 and later.",
      comment:
        "Live Preview settings: status needs mac os26 detail. Universal is the name of the other preview engine."
    )
  static let statusNeedsMacOS26DetailNoAlternative =
    String(
      localized: "Dictation itself works normally. Only the on-screen preview is unavailable.",
      comment: "Live Preview settings: status needs mac os26 detail no alternative.")

  static let statusCheckingLabel = String(
    localized: "Checking",
    comment: "Live Preview settings: status checking label.")
  static let statusCheckingDetail = String(
    localized: "Reading which languages are on this Mac.",
    comment: "Live Preview settings: status checking detail.")
  /// Shown while a language download is running, when the resolved language is
  /// stale by construction. True whichever language is downloading, which is
  /// what lets the card say it without knowing.
  static let statusInstallInFlightDetail =
    String(
      localized: "A language download is in progress. This updates when it finishes.",
      comment: "Live Preview settings: status install in flight detail.")
  /// Shown when the dictation language changed while a download was running, so
  /// the resolved language describes the previous choice. Says what is true
  /// without pretending to know the new answer yet.
  static let statusLanguageChangedDetail =
    String(
      localized:
        "Working out what your new language needs. This updates when the download finishes.",
      comment: "Live Preview settings: status language changed detail.")

  static func statusNeedsLanguageLabel(_ languageName: String) -> String {
    String(
      localized: "\(languageName) isn't downloaded yet",
      comment:
        "Live Preview settings, status card: a language pack is missing. %@ is the language's name."
    )
  }
  static let statusNeedsLanguageDetail =
    String(
      localized: "Use Browse downloads below to get it and start the preview.",
      comment: "Live Preview settings: status needs language detail.")

  static let statusUnsupportedLanguageLabel = String(
    localized: "Apple can't preview this language",
    comment: "Live Preview settings: status unsupported language label.")
  /// **Two details, because the advice is only true when the other engine
  /// exists.** This state is reached with Apple selected and supported, which
  /// says nothing about whether the universal engine is composable in this
  /// build. Recommending it unconditionally would point a user at a card that
  /// cannot help them. Found by enumerating the class after two review rounds,
  /// not by either round.
  static let statusUnsupportedLanguageDetail =
    String(
      localized: "Dictation still works normally. Try the Universal engine instead.",
      comment: "Live Preview settings: status unsupported language detail.")
  static let statusUnsupportedLanguageDetailNoAlternative =
    String(
      localized:
        "Dictation still works normally. Only the on-screen preview is unavailable for it.",
      comment: "Live Preview settings: status unsupported language detail no alternative.")

  static let statusNeedsDownloadLabel = String(
    localized: "Needs a download",
    comment: "Live Preview settings: status needs download label.")
  static let statusNeedsDownloadDetail = String(
    localized: "Get the Universal engine from the card below.",
    comment:
      "Live Preview settings: status needs download detail. Universal is the name of the other preview engine."
  )

  /// #4325: Universal chosen but not downloaded, while Apple's preview works on this Mac.
  static let statusNeedsDownloadAppleMeanwhile = String(
    localized: "Apple shows Live Preview in your Live Preview language until Universal is downloaded.",
    comment:
      "Live Preview settings: status detail when Universal is chosen but not downloaded and Apple's speech recognition shows the live words meanwhile, in the language chosen for Live Preview. Apple and Universal are engine names."
  )

  static let statusGettingReadyLabel = String(
    localized: "Getting ready",
    comment: "Live Preview settings: status getting ready label.")
  /// **State-neutral on purpose.** This label covers downloading, preparing AND
  /// verifying, and the last two can be pure local work on files already on
  /// disk. Saying "downloading" there announces a transfer that is not
  /// happening, which is the same defect `packsLoading` was split out to fix.
  static let statusGettingReadyDetail = String(
    localized: "The Universal engine is being prepared.",
    comment:
      "Live Preview settings: status getting ready detail. Universal is the name of the other preview engine."
  )

  /// The label only. **The DETAIL comes from `ModelDeliveryCopy.message`**,
  /// because the right remedy depends on the reason: a full disk needs space
  /// freed, not a connection checked. One owner for that mapping, not two.
  static let statusDownloadFailedLabel = String(
    localized: "Download did not finish",
    comment: "Live Preview settings: status download failed label.")

  static let statusBuildCannotRunLabel = String(
    localized: "Can't run that engine",
    comment: "Live Preview settings: status build cannot run label.")
  static let statusBuildCannotRunDetail =
    String(
      localized: "This version of EnviousWispr is missing that engine's files. Pick Apple instead.",
      comment: "Live Preview settings: status build cannot run detail.")
  /// **The same defect with no fallback to offer, and it must not blame the
  /// Mac.** Reached on macOS 14 or 15 with the universal engine selected and its
  /// files missing: that Mac is perfectly capable of running this engine, and
  /// the only thing wrong is the package we shipped. Saying "not available on
  /// this Mac" there accuses the user's hardware for our mistake, and sends them
  /// looking for an upgrade that would not help.
  static let statusBuildCannotRunDetailNoAlternative =
    String(
      localized:
        "This version of EnviousWispr is missing that engine's files. Updating the app should restore it.",
      comment: "Live Preview settings: status build cannot run detail no alternative.")

  /// **One of exactly TWO strings permitted to name the other feature** (with
  /// `statusPausedDetail` below), the closed exception in
  /// `liveOnlyAppearsInApprovedProductNames`'s allowlist.
  ///
  /// It names Faster Transcription as the REASON for the pause rather than
  /// calling this preview by that name, which is the distinction the guard
  /// draws. When #2155 renames that setting to "Faster Transcription", this
  /// string and the test's exception change together, in that PR.
  ///
  /// Why the pause exists: the universal preview refuses to run while the heart
  /// decodes continuously, because concurrent decode was measured costing
  /// transcription 1.50x. Yielding is the design, not a defect.
  ///
  /// #3735: "works during recording", because the toggle being on is not the
  /// condition: Whisper on Auto-detect transcribes after you stop, and the preview
  /// runs (`WhisperPreviewDeliveryWiring.heartIsStreaming`).
  static let pausedForFasterTranscription = String(
    localized: "Paused while Faster Transcription works during recording",
    comment: "Live Preview settings: paused for faster transcription.")
  static let statusPausedDetail =
    String(
      localized:
        "Your dictation keeps its full speed. Turn Faster Transcription off to see the preview.",
      comment: "Live Preview settings: status paused detail.")

  /// **The claim that may not be dropped, moved rather than deleted (#2436).**
  ///
  /// This is `heroBody`'s third sentence, and its own doc comment is explicit that
  /// the pasted-text half "is the load-bearing one and may not be dropped by any
  /// future rewording: a user who concludes the preview IS the pasted text will file
  /// a bug that is not one, because the preview is measurably less accurate than the
  /// engine that produces the paste." The privacy half is here because #1988 asked
  /// for it in writing.
  ///
  /// **It renders under the status bar, not under the Languages block.** The
  /// Languages block is gated on `showsApplePacks`, so putting it there would delete
  /// the sentence on the universal engine and on every Mac too old for Apple's —
  /// while this is the only surface a user reads before deciding whether to switch
  /// on something that watches them speak.
  static let previewPrivacyFooter =
    String(
      localized:
        "It stays on your Mac, is discarded when the recording ends, and never changes a character of what gets pasted.",
      comment: "Live Preview settings: preview privacy footer.")

  // MARK: - Pack catalogue sheet (#2436)

  /// **An empty FILTER is not a failed SEARCH.** With every pack installed, the default
  /// "Not on this Mac" half is empty and no search has happened, so
  /// `packsNoSearchMatch` would blame a query the user never typed.
  static let catalogNothingToInstall = String(
    localized: "Every language Apple offers is already on this Mac.",
    comment: "Live Preview settings: catalog nothing to install.")
  /// The bar's one remedy, named for where it goes rather than what it fetches: the
  /// catalogue is the only thing that can resolve a display name to an installable pack.
  static let browseDownloadsButtonResource = LocalizedStringResource("Browse downloads",
    comment: "Live Preview settings: browse downloads button.")
  static var browseDownloadsButton: String { String(localized: browseDownloadsButtonResource) }

  /// The Languages row's trailing button, and the row's own summary.
  // `packsBrowseButton` ("Browse") was DELETED, not left unused. The Languages
  // row IS the button now, so the word had nothing to label — and a second name
  // for one action is what made "Browse" versus "Install new languages" a
  // question in the first place (founder, 2026-08-26). A trailing chevron says
  // "this opens something" without needing a word that must then agree with the
  // title above it.

  /// **The Languages row names its action, not an inventory.** It read
  /// "N of 54 on this Mac" — a count of something the reader was not asking about
  /// and could not act on, which the sheet then restated as two filter chips
  /// (founder, 2026-08-26: "remove on this mac part because that is the confusing
  /// part - they can see what is on the mac on the top of the live preview page").
  /// What is already installed is answered by the language control at the top of
  /// the page, which lists exactly the languages you can switch to.
  static let packsInstallRowTitleResource = LocalizedStringResource("Install new languages",
    comment: "Live Preview settings: packs install row title.")

  // `packInstalled` ("Ready"), `packInUse` ("In use"), `packsInstalledSummary`,
  // `catalogFilterAvailable`, `catalogFilterInstalled` and `catalogNoneInstalled`
  // were DELETED here, not left unused. All six existed to describe the installed
  // half of the catalogue, which this sheet no longer renders. Kept strings would
  // have read as available vocabulary for a surface that cannot show them, and the
  // copy-coverage test would have gone on asserting words nothing displays.
  //
  // The facts they carried are still stated where they are true: which language is
  // previewing NOW is the status bar's, and what is installed is the language
  // control's, which lists exactly what you can switch to.
  static let catalogDoneButton = String(
    localized: "Done",
    comment: "Live Preview settings: catalog done button.")

  /// The close control carries no visible text, so this IS its name for
  /// VoiceOver. "Close" rather than "Done": both leave, and only one of them
  /// implies something was committed — nothing in this sheet is.
  static let catalogCloseLabel = String(
    localized: "Close",
    comment: "Live Preview settings: catalog close label.")

  // MARK: - Status-bar language chip (#2436)

  /// The universal engine's "language", which is the absence of one.
  ///
  /// It resolves per utterance rather than committing to a locale in advance, so
  /// there is no single language to name and "Any" is the honest noun.
  /// "Automatic", not "Any language": the universal engine supports a finite set, so
  /// "any" is a claim wider than the code (`LanguageLockOptions` restricts the lockable
  /// set to the backend's own). This names the SETTING, which is what the chip is for.
  static let languageAnyLanguage = String(
    localized: "Automatic",
    comment:
      "Live Preview settings: language any language. Shown as the language when the preview follows automatic detection."
  )

  /// **Where the language came from — CONFIGURATION only, never activity.**
  ///
  /// `languageProvenanceDetected` was "detected as you speak" and that was a readiness
  /// claim wearing a provenance label: the chip renders in every state, so it asserted
  /// live detection while the preview was off, paused, downloading or failed. "automatic"
  /// describes the SETTING, which is true whether or not anything is running. Found by
  /// chunk review on #2436, and `chipNeverPromisesOutput` missed it because its forbidden
  /// list did not contain "detect" — the guard and the defect had the same blind spot.
  ///
  /// **The Auto asymmetry is stated in `pickerAppleCaveat`, not here** — and only there,
  /// because it is Apple's asymmetry alone; `pickerUniversalCaveat` is the universal
  /// engine's own sentence and must never repeat Apple's.
  ///
  /// Dictation on Auto detects what you actually speak. Apple's preview cannot: it
  /// is built for one locale chosen before the first word, so it uses the Mac's.
  /// A bilingual user on Auto therefore gets correct dictation and a preview in the
  /// wrong language, and naming the Mac as the source is what makes that legible
  /// instead of a bug report. the deleted `activeSource` carried the same distinction in
  /// sentence form; these are its two-word shoulders for the status bar.
  static let languageProvenanceFromMac = String(
    localized: "from your Mac",
    comment:
      "Live Preview settings: language provenance from mac. A caption under the language: where it came from."
  )
  static let languageProvenanceUserPicked = String(
    localized: "you picked this",
    comment:
      "Live Preview settings: language provenance user picked. A caption under the language: where it came from."
  )
  /// "automatic", not "auto-detect": the guard forbids activity words and "detect" is
  /// one, even inside a setting's name. Arguing the matcher into an exception would
  /// have traded a real guard for one word — and the word is not load-bearing, since
  /// the picker this chip opens calls the same setting Automatic.
  static let languageProvenanceDetected = String(
    localized: "no language pinned",
    comment:
      "Live Preview settings: language provenance detected. A caption under the language: where it came from."
  )

  /// Says the consequence out loud. Picking a language here is not a
  /// preview-only setting: it sets the DICTATION language, on a different page.
  /// A button that silently edits another page's setting is how a user loses
  /// auto-detect without noticing.
  /// **Re-homed by #2436 from a help line under a Change button to the picker's own
  /// subtitle.** It states a CONSEQUENCE of the action, so it belongs where the action
  /// is taken rather than under a button nobody has pressed yet. `activeSummary`'s
  /// reason for it is carried verbatim in `LivePreviewSettingsView`: one language in
  /// one place, because two settings that can disagree hand the user a mismatch they
  /// cannot diagnose.
  /// **Two caveats, because one sentence cannot describe both engines.**
  ///
  /// The Auto asymmetry is APPLE'S: its preview must commit to a locale before the first
  /// word, so on Auto it goes by the Mac while dictation still hears whatever is spoken.
  /// The universal engine has no such constraint — it works the language out per
  /// utterance — so telling a universal user their preview "uses your Mac's language" is
  /// false about their own engine. A single shared string shipped exactly that for one
  /// review round, and the test that guarded it had no engine variable, so it validated
  /// the Apple sentence and passed while Universal displayed it.
  /// **Shortened 2026-08-26 — "too wordy and too small to read" (founder).** Three
  /// lines of the smallest type, above a search box it was flush against, on a
  /// sheet somebody opened to press one row. The first sentence is the one that
  /// changes behaviour and it leads; the Auto asymmetry follows in half the words.
  ///
  /// **What could NOT be cut: that Apple's preview uses the MAC's language on
  /// Auto.** A bilingual user on Auto gets correct dictation and a preview in the
  /// wrong language, and naming the source is what makes that legible instead of a
  /// bug report.
  static let pickerAppleCaveat =
    String(
      localized:
        "This changes dictation too, not just the preview. On Automatic, dictation follows what you speak, but the preview must pick one language up front and uses your Mac's.",
      comment: "Live Preview settings: picker apple caveat.")

  /// #5508: the Apple caveat for a Cohere dictation model, which makes no promise about what
  /// dictation does on Automatic.
  static let pickerAppleCohereCaveat =
    String(
      localized:
        "Choosing a language here also changes dictation. On Automatic, Apple Live Preview uses your Mac's language.",
      comment: "Live Preview settings: picker and help text when Cohere is the dictation model.")

  static let pickerUniversalCaveat =
    String(
      localized:
        "This changes dictation too, not just the preview. On Automatic, this engine works the language out as you speak.",
      comment: "Live Preview settings: picker universal caveat.")
}
