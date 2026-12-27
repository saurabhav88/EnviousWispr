import Foundation

/// Static "What's New" content, decoupled from the view layer.
///
/// The invariant is that the newest group MATCHES `WhatsNewConstants.currentContentVersion`,
/// not that the constant is bumped whenever entries change. Adding an entry to the
/// already-open group needs no Core edit; bumping it there would invent a release.
/// Bump only when starting a group for a version beyond the current one.
/// `WhatsNewContentTests.newestGroupIsCurrentVersion` enforces the match.
enum WhatsNewContent {
  struct Entry: Identifiable, Hashable {
    let id: String
    let icon: String
    let title: String
    let description: String
    /// Optional sub-points (#2484): a bulleted list beneath the description in the
    /// app, and indented sub-bullets under the entry's line on the GitHub release
    /// page. Empty for an entry with no list, which is every entry written before it.
    ///
    /// Spelled as a Swift array literal of direct double-quoted strings, between
    /// `description:` and `version:`, because `scripts/ci/render-release-notes.py`
    /// reads the SOURCE TEXT of this file, never a compiled value:
    ///
    ///     bullets: ["First point", "Second point"],
    ///
    /// A named constant, concatenation, interpolation or raw string inside the array
    /// makes the renderer refuse the whole entry rather than ship a shorter list, and
    /// `WhatsNewContentTests.releaseNoteRendererMatchesCompiledValues` fails the PR
    /// that introduces one. Do NOT fake a list with `\n` and bullet characters inside
    /// `description`: it renders in the app and ships the escapes visible on GitHub.
    let bullets: [String]
    let version: String

    /// Explicit so `bullets` can default to empty while staying a `let`: a `let`
    /// with a default value is dropped from the synthesised memberwise initialiser
    /// entirely, and `var` would make every entry mutable for no reason. The label
    /// order is the memberwise order with `bullets` slotted before `version`, so
    /// every existing entry, and one written without the field, compiles unchanged.
    init(
      id: String,
      icon: String,
      title: String,
      description: String,
      bullets: [String] = [],
      version: String
    ) {
      self.id = id
      self.icon = icon
      self.title = title
      self.description = description
      self.bullets = bullets
      self.version = version
    }
  }

  static let entries: [Entry] = [
    // MARK: - v2.6.5

    // v2.6.5: written by the founder 2026-12-27 from drafts that Codex checked against
    // v2.6.4..9695e5680. The size and speed in the first entry: PRs #5665, #5668 and #5686 (M1).
    Entry(
      id: "use-whats-on-screen",
      icon: "text.viewfinder",
      title: "Introducing \"Screen Awareness\"",
      description:
        "We can now match the spelling of multiple names, file names and code visible in supported applications. It’s powered by a new set of small local classifiers + screen reading. Built with a very small memory footprint (under 60 MB) and processing usually adds less than 30 ms. This reduces the need to teach EnviousWispr custom words.",
      version: "2.6.5"
    ),
    Entry(
      id: "note-apps",
      icon: "square.and.arrow.up",
      title: "Integrations with Obsidian/Notion/Apple Notes",
      description:
        "Send EnviousMeet notes straight to Obsidian, Notion, or Apple Notes. Set it up in EnviousMeet > Note Apps. Turn on automatic sending with calendar access if you want client meeting information included. Envious Labs never receives your notes.",
      version: "2.6.5"
    ),
    Entry(
      id: "fast-bluetooth-mode",
      icon: "headphones",
      title: "Introducing \"Fast Bluetooth Mode\"",
      description:
        "When using Bluetooth, voice capture feels as good as speaking into your mic. Addressed the lag, music playback and more. Still experimental but so far results look strong. Under microphone settings (macOS 26 and later).",
      version: "2.6.5"
    ),
    Entry(
      id: "transcribe-a-file-video",
      icon: "play.rectangle",
      title: "Video Playback available in Transcribe a File",
      description:
        "You can now see the video itself alongside the transcription. We’ve synced the video and transcription so you can jump around. Video file needs to be locally on your Mac for this to work.",
      version: "2.6.5"
    ),
    Entry(
      id: "self-learning-no-download",
      icon: "brain",
      title: "New Self Learning Engine",
      description:
        "One small model inside the app now handles your learned words for every polish choice. After you update, EnviousWispr removes the older dictionary downloads to free space on your Mac. This is up to about 800 MB in storage savings.",
      version: "2.6.5"
    ),
    Entry(
      id: "spoken-email-addresses",
      icon: "at",
      title: "Fixed bug with email addresses",
      description:
        "Dictating emails works again.",
      version: "2.6.5"
    ),
    Entry(
      id: "casual-mode-full-stop",
      icon: "text.bubble",
      title: "Casual Mode Improvements",
      description:
        "You can dictate back to back messages in casual mode and the punctuation is added automatically to the previous sentence.",
      version: "2.6.5"
    ),

    // MARK: - v2.6.4

    // v2.6.4: Claude drafts 2026-12-19 (fact sheet run 20261219-214047-release-v2-6-4-notes-9f72),
    // Codex claim check rounds 1-2; founder edits 2026-12-19: kept entries 1-5 and 10, deleted
    // Clearer Settings, Setup and Transcribe a File, renamed the Capsule title, folded the five
    // fixes into one entry of their headlines.
    Entry(
      id: "sign-in-with-chatgpt",
      icon: "person.crop.circle.badge.checkmark",
      title: "Introducing \"Sign in with ChatGPT\"",
      description:
        "Use your ChatGPT Plus or Pro plan for AI polish, with no API key. In Settings > AI Polish, choose OpenAI, then ChatGPT plan. One sign-in also works for Transcribe a File and EnviousMeet summaries. Polish counts toward your ChatGPT usage.",
      version: "2.6.4"
    ),
    Entry(
      id: "cohere-speech-models",
      icon: "waveform",
      title: "Introducing \"Cohere Large\" and \"Cohere Small\"",
      description:
        "Two new speech models that run on your Mac, for 14 languages. Pick one in Settings > Dictation Settings > Engine, in Transcribe a File, or for EnviousMeet transcripts.",
      version: "2.6.4"
    ),
    Entry(
      id: "faster-polish",
      icon: "hare",
      title: "Introducing \"Faster polish\"",
      description:
        "An optional switch for OpenAI and Claude that asks for faster replies, at a higher price. It works with your own API key. Find it in Settings > AI Polish, under Model.",
      version: "2.6.4"
    ),
    Entry(
      id: "install-updates-automatically",
      icon: "arrow.down.circle",
      title: "Introducing \"Install updates automatically\"",
      description:
        "Turn it on in Settings > App Settings > Appearance, and updates can install quietly while your Mac is idle and no EnviousWispr window is open. With it off, an ordinary update shows in the menu bar, and a pop-up can come when you are 2 or more versions behind.",
      version: "2.6.4"
    ),
    Entry(
      id: "sunlit-light-mode",
      icon: "sun.max",
      title: "A brighter light mode",
      description:
        "In light mode, EnviousWispr now has a soft lavender background with warm sunlight and frosted cards. Small text is easier to read in light and dark mode.",
      version: "2.6.4"
    ),
    Entry(
      id: "capsule-pill",
      icon: "waveform.badge.mic",
      title: "A redesigned overlay for our smallest lip design",
      description:
        "The Capsule recording pill is smaller and shows the rainbow lips and a timer. The Capsule lips and the Level Rail and Reading Well meters keep moving with your voice, even while the app is busy.",
      version: "2.6.4"
    ),
    Entry(
      id: "enviousmeet-calling-sites",
      icon: "person.2.wave.2",
      title: "EnviousMeet offers to record more calls",
      description:
        "On macOS 14.2 and later, EnviousMeet can now offer to record calls on 22 calling services in supported browsers, such as Google Voice, HubSpot and Aircall. On a Google Voice call, it can name the call and the other speaker.",
      version: "2.6.4"
    ),
    Entry(
      id: "paste-crash-and-name-fixes",
      icon: "wrench.and.screwdriver",
      title: "Smoother paste, a crash fix and cleaner names",
      description:
        "Smaller fixes in this release.",
      bullets: [
        "Paste works after a quiet clipboard",
        "Fixed a crash and a freeze",
        "Clean AI model names",
        "Self-Learning can learn names with 's",
        "Steadier Universal Live Preview words",
      ],
      version: "2.6.4"
    ),

    // MARK: - v2.6.3

    // All v2.6.3 entries: founder wording 2026-12-11 (walked through one by one); Codex verified the
    // drafts clause by clause (run 20261211-195423-release-v2-6-3-notes-7a84, rounds 1-3).
    // #5005 / PRs #5284, #5294, #5295. 100 targets: LanguagePickerContent.swift; cloud gate:
    // TranslationAvailability.swift.
    Entry(
      id: "record-and-translate",
      icon: "globe",
      title: "Introducing \"Record and translate\"",
      description:
        "Speak in one language and paste in another, in any of 100 languages. Set your key in Settings > Keybinds. It works with Claude, OpenAI, Gemini or an Ollama cloud model in AI Polish.",
      version: "2.6.3"
    ),

    // #4443 / PR #5290. 16 GiB gate: LLMProvider.isEGMSupported; Gemma 4 12B + egm-12b-biz-dpo-v2 adapter.
    Entry(
      id: "introducing-eg-m",
      icon: "sparkles",
      title: "Introducing \"EG-M\"",
      description:
        "A dedicated, custom-tuned local model for high-quality call summaries. It is now the main summary model in EnviousMeet on Macs with 16 GB or more memory.",
      version: "2.6.3"
    ),

    // #5044 / PR #5094. Imported files and EnviousMeet sessions only (SubtitleExporter, HistoryDeliveryActions).
    Entry(
      id: "subtitle-export",
      icon: "captions.bubble",
      title: "Introducing subtitle export",
      description:
        "Turn transcribed files and meetings into SRT or WebVTT subtitles for your videos. In History, open the transcript or meeting, then choose More > Export subtitles.",
      version: "2.6.3"
    ),

    // #1070 / PRs #5067, #5077, #5090. Third-party paste is opt-in (Remote desktop paste, default Off).
    Entry(
      id: "remote-desktop-paste",
      icon: "display.2",
      title: "Dictate into remote desktops",
      description:
        "Paste your dictations into remote desktops and virtual machines. Apple Screen Sharing can paste for you when its Shared Clipboard is on. For other apps, try Remote desktop paste in Settings > Dictation Settings > Clipboard.",
      version: "2.6.3"
    ),

    // #5109 / PR #5121. "Basic cleanup" = filler removal, custom words and formatting still run.
    Entry(
      id: "record-without-ai-polish",
      icon: "text.badge.minus",
      title: "Your words, without the AI rewrite",
      description:
        "Keep your own wording when you need it. A second record key skips AI Polish for that one dictation, and basic cleanup still runs. Set it up in Settings > Keybinds.",
      version: "2.6.3"
    ),

    // #5007, #5268 / PRs #5263, #5273, #5275, #5277. Founder wording; repair "Tab" -> "Page" (Dictionary is a Settings page).
    Entry(
      id: "redesigned-dictionary",
      icon: "book",
      title: "Redesigned Dictionary Page",
      description:
        "The dictionary page got a facelift to match the improvements in the rest of the application.",
      version: "2.6.3"
    ),

    // #1698 / PR #5088. CSV only (no .xlsx); repair "customer words" -> "custom words" (dictation).
    Entry(
      id: "custom-words-csv",
      icon: "tablecells",
      title: "New import and export options",
      description: "We now support CSV for importing and exporting custom words in the dictionary.",
      version: "2.6.3"
    ),

    // #1677 / PRs #5068, #5147. Path: DictationTab.engine label "Engine"; settings map spokenPunctuation.
    Entry(
      id: "spoken-punctuation-pl-ru-pt",
      icon: "textformat",
      title: "Spoken punctuation in Polish, Russian and Portuguese",
      description:
        "Say the start word, then a comma, period or other mark, in three more languages. You can turn this feature on in Settings > Dictation Settings > Engine > Spoken punctuation.",
      version: "2.6.3"
    ),

    // #5075 / PR #5108 (Self-Learning is the Add word default). Founder wording; dictation repair of a garbled clause.
    Entry(
      id: "add-word-self-learning",
      icon: "text.badge.plus",
      title: "Manually Add Words to Self-Learning Dictionary",
      description:
        "Forgot to fix a word before hitting Enter? You can now highlight the misspelling and add it directly to the dictionary as part of the Self-Learning system.",
      version: "2.6.3"
    ),

    // #5060 / PR #5324. Switch shows only in Toggle mode with a single Option or Control record key.
    Entry(
      id: "sticky-keys-one-tap",
      icon: "keyboard",
      title: "Works with Sticky Keys",
      description:
        "Use macOS Sticky Keys? One tap of Option or Control can now start and stop recording. Turn it on in Settings > Keybinds, with Recording mode set to Toggle.",
      version: "2.6.3"
    ),

    // Founder-approved roll-up: #4930 and related freeze fixes; #4532/#4923 permission repair;
    // #1454 Apple Intelligence card; #5123/#5130 Live Preview language claims.
    Entry(
      id: "steadier-more-helpful-app",
      icon: "checkmark.seal",
      title: "A steadier, more helpful app",
      description:
        "Fewer freezes, step-by-step help when a permission stops your dictation key, clearer Apple Intelligence notices, and Live Preview now asks macOS to keep your downloaded languages.",
      version: "2.6.3"
    ),

    // MARK: - v2.6.2

    // #3142 French and Spanish slices: founder 2026-11-26 merged the two cards into one; his wording, verbatim apart from
    // the dictation repair "NVIA's Wispr Eyes" -> "EnviousWispr" and the Settings path kept from the original cards.
    Entry(
      id: "enviouswispr-in-french",
      icon: "globe",
      title: "Now in French and Spanish",
      description:
        "The EnviousWispr app is now available in French and Spanish, natively. Choose Français or Español in Settings > App Settings > Appearance > Language, then relaunch to apply.",
      version: "2.6.2"
    ),

    // #4799 / PR #4812; save names #5001 / PR #5008. Title by the founder 2026-11-26.
    Entry(
      id: "history-save-audio",
      icon: "square.and.arrow.down",
      title: "Better audio exporting capabilities",
      description:
        "Save your dictation and meeting recordings as audio files. In History, open the ··· menu and choose Save audio…. Saved dictations are named with the app and the time.",
      version: "2.6.2"
    ),

    // #5006 / PR #5020 (and #4768). Founder wording 2026-11-26; repair: "after two dismisses" -> "after you undo or
    // delete the same fix twice" (closing the pill keeps the word; LearnFromEditsSettingsPresentation.memoryHelp).
    Entry(
      id: "blocked-words-list",
      icon: "hand.raised",
      title: "More control over your Self-Learning Dictionary",
      description:
        "The Self-Learning Dictionary blocks a word after you undo or delete the same fix twice. You can now unblock those words yourself in Settings > Dictionary > Learn from....",
      version: "2.6.2"
    ),

    // Founder wording 2026-11-26, verbatim apart from the dictation repair "admit" -> "emit".
    // #4841: exact digital silence from the microphone never ends a dictation; the pill warns at
    // 5 s mid-take (6 s silent since the start) and more strongly at 15 s. Claims checked: the
    // take keeps recording (no exact-zero exit in RecordingSessionKernel); 5 / 6 s are
    // AudioConstants.silentMicCalmMidTakeSamples / silentMicCalmSinceStartSamples; zeros carry
    // no speech; auto-stop still ends on the chosen Pause duration (SilenceDetector path
    // unchanged); the switch is on by default (SettingsDefaultValues.silentMicWarnings) and lives
    // on the Microphone tab (DictationSettingsCopy.Microphone.silentMicTitle). de/fr/es reviewed
    // by GPT and Gemini in two rounds (council session ew-4841-whatsnew-l10n-2026-11-22).
    Entry(
      id: "silent-microphone-keeps-recording",
      icon: "mic.slash",
      title: "Fixed a bug with dictations ending on their own",
      description:
        "We found out that certain microphones emit dead silence between speech, and that could trick the app into ending a dictation prematurely. We've now fixed this.",
      version: "2.6.2"
    ),

    // #4479 / PR #4775.
    Entry(
      id: "paste-dictations-automatically",
      icon: "doc.on.clipboard",
      title: "Paste it yourself if you prefer",
      description:
        "Turn off Paste dictations automatically in Settings > Dictation Settings > Clipboard, and each dictation goes to your clipboard for you to paste with Cmd+V.",
      version: "2.6.2"
    ),

    // #4429 / PR #4767.
    Entry(
      id: "meeting-custom-words",
      icon: "person.2.wave.2",
      title: "Custom Words in meeting transcripts",
      description:
        "Finished EnviousMeet transcripts now use your Custom Words, so names and terms you added are spelled your way more often.",
      version: "2.6.2"
    ),

    // #3147 PR4B / PR #4887 (about 85% smaller in the PR; no number shipped).
    Entry(
      id: "meeting-audio-smaller",
      icon: "externaldrive",
      title: "Meeting recordings take less space",
      description:
        "Finished meeting recordings now use much less disk space on your Mac. Playback and everything else work as before.",
      version: "2.6.2"
    ),

    // #4957, #4944/#4946/#4950, #4940, #4936 / #4985 / #4990.
    Entry(
      id: "meeting-speaker-labels",
      icon: "person.wave.2",
      title: "Better speaker labels in calls",
      description:
        "Speaker labels group voices better and find names in more Zoom and Teams calls.",
      version: "2.6.2"
    ),

    // #3853 / PR #4867.
    Entry(
      id: "unload-polish-model",
      icon: "memorychip",
      title: "Free memory from the polish model",
      description:
        "With EG-1 or S1-mini, choose Unload polish model after in Settings > AI Polish to free its memory when you are not dictating.",
      version: "2.6.2"
    ),

    // #4997 / PR #5002. Founder wording 2026-11-26; repairs: "2.61" -> "2.6.1", "the dictation engines" -> "the Parakeet
    // dictation engine" (only Parakeet, for people whose only copy was Ultra).
    Entry(
      id: "parakeet-ultra-after-update",
      icon: "waveform",
      title: "Fixed a bug with dictation models not working",
      description:
        "2.6.1 introduced a bug where some users were no longer able to use the Parakeet dictation engine. We've now addressed this.",
      version: "2.6.2"
    ),

    // #4842/#4848 (window close), #4919/#4924 (Whisper), #4778, #4801, #4917 (freezes). Merged per founder 2026-11-26.
    Entry(
      id: "steadier-whisper-and-settings",
      icon: "checkmark.seal",
      title: "Fixed freezes and other bugs",
      description:
        "Closing the main window no longer quits the app. We also fixed a few freezes and a case where Whisper could get stuck.",
      version: "2.6.2"
    ),

    // MARK: - v2.6.1

    // Founder-approved group, 2026-11-20 (Claude Doc "EnviousWispr 2.6.1 Release Notes"). The
    // founder wrote or edited this copy; it ships verbatim (whats-new-protocol.md). Declared repairs:
    // "Transcriptions" -> "Transcripts" (the tab's name), "big" -> "bug", "11+ international
    // languages" -> "10 more languages" (the sealed exam's ten non-English languages). Codex verified
    // the claims (run 20261120-101140-release-v2-6-1-notes-verify-11b0). Evidence kept here for the
    // claim sweep: "faster" = size cards p50 101 / 55 / 35 ms (eg1-size-facts.json) against
    // EG-1 1.2 p50 260 ms (SCORECARD.md section 10; different harnesses, so no multiplier is
    // claimed; founder chose this wording 2026-11-20 over re-measuring). "The full-size EG-1 is
    // more accurate" = pass+minor 96.8% vs 93.4% English, 86.1% vs 74.6% in ten languages, same
    // sealed exam; Micro scores below 1.2, so the claim names full size only. Playback: saved
    // dictations only (KernelFinalizationWiring
    // permanentSaveRowID); "Delete recording, keep text" is the History control. Replaces the
    // unreleased draft entries remove-either-speech-engine and calmer-self-learning-pill.
    Entry(
      id: "brand-new-history-tab-experience",
      icon: "clock.arrow.circlepath",
      title: "A Brand New History Tab Experience",
      description:
        "The UX has been redesigned to make engaging with your Dictations, Transcripts and Meetings more natural and enjoyable. We added a bunch of new functionality as well for power users.",
      version: "2.6.1"
    ),
    Entry(
      id: "play-back-your-dictations",
      icon: "waveform",
      title: "Play back your dictations",
      description:
        "Introducing dictation playback. EnviousWispr now keeps a recording of your dictations on your Mac, so you can play it back in History. Recordings stay until you delete them, or for a keep period you choose in Settings > App Settings > Recordings.",
      bullets: [
        "Turn off Save dictation recordings on that page to stop saving new recordings. Recordings you already have are not deleted.",
        "Choose Delete recording, keep text in History, or all of them with Delete all dictation recordings. The text always stays.",
      ],
      version: "2.6.1"
    ),
    Entry(
      id: "brand-new-faster-eg1",
      icon: "cpu",
      title: "Brand new, faster EG-1",
      description:
        "Brand new EG-1 models are faster, and the full-size EG-1 is more accurate, in English and 10 more languages. Pick the size that fits your Mac in Settings > AI Polish: EG-1, EG-1 Mini or EG-1 Micro. If you turned polishing off because it felt slow, give it another try.",
      version: "2.6.1"
    ),
    Entry(
      id: "enviouswispr-in-the-share-menu",
      icon: "square.and.arrow.up",
      title: "EnviousWispr is now in the Share menu",
      description:
        "Share an audio or video file from a Mac app with Transcribe with EnviousWispr to get a transcript. Turn it on once in the macOS Share menu, check your settings, then press Start transcription.",
      version: "2.6.1"
    ),
    Entry(
      id: "latest-cloud-models-and-smaller-fixes",
      icon: "sparkles",
      title: "The latest cloud AI models, plus smaller fixes",
      description: "EnviousWispr has been updated to support the latest cloud AI models.",
      bullets: [
        "Parakeet can now be uninstalled if you prefer using Whisper.",
        "More time to undo a self-learned word.",
        "Stop recording on silence can now wait up to 5 seconds of silence before it stops.",
        "Fixed a bug where Caps Lock could mess with push-to-talk.",
        "Pasting into Telegram is more reliable.",
        "Music resumes more reliably after you dictate.",
        "Fixed a bug where numbers were being added when dictated back to back.",
        "EnviousMeet catches more Teams guest calls in Brave and Chrome.",
      ],
      version: "2.6.1"
    ),

    // MARK: - v2.6.0

    // Founder-approved group, 2026-11-05 (Claude Doc "EnviousWispr 2.6.0 Release Notes"). The founder
    // wrote this copy; it ships verbatim (whats-new-protocol.md). Founder decisions recorded there:
    // "offline" and "Every recording, transcript, and note stays on your Mac" are his core-product pitch
    // (all processing runs on the Mac); cloud summaries are disclosed in the privacy policy and the
    // GitHub notes. Codex verified the claims against b49253441 (run 20261105-082632-release-v2-6-0-notes).
    // Replaces the v2.5.6 draft entries "keep-period-as-a-word" (#4230) and
    // "picking-universal-downloads-it" (#4335), which were never released.
    Entry(
      id: "introducing-enviousmeet",
      icon: "person.2.wave.2",
      title: "Introducing \"EnviousMeet\" (Beta)",
      description:
        "Meet your new AI meeting notepad: free, offline, and open source, with no awkward bots joining your calls. Jot down your own notes while EnviousMeet transcribes the conversation in the background and generates a clean summary right inside EnviousWispr. Every recording, transcript, and note stays on your Mac. Open EnviousMeet in Settings to set it up.",
      bullets: [
        "Automatic call detection: Notices Zoom, Teams, Google Meet, and Slack huddles so it can ask to record or start by itself, and can leave your voice out while you are muted in Zoom, Teams, and Meet.",
        "Live words and real speaker names: With Live Preview and the Speaker labels download, words appear as people talk and can group by speaker using participant names from supported call apps in both the live view and final transcript.",
        "100% local or bring-your-own-key: Summarize offline with Apple Intelligence, EG-1, or Ollama, or use your own OpenAI, Gemini, or Claude key. If you allow Calendar access and turn on \"Name meetings from my calendar\", the matching event's title and invitees are saved with the meeting.",
      ],
      version: "2.6.0"
    ),
    Entry(
      id: "faster-history-and-new-tabs",
      icon: "clock.arrow.circlepath",
      title: "Faster History and new tabs",
      description:
        "History opens, searches, and scrolls quickly even with a very large library, and Delete All now finishes in the background. The tabs are now A, D, T, and M for All, Dictations, Transcripts, and Meetings (hover over any tab to see its full name).",
      version: "2.6.0"
    ),
    Entry(
      id: "sticky-cloud-models-smarter-polish",
      icon: "cloud",
      title: "Sticky cloud models and smarter AI Polish",
      description:
        "Dictation, Transcribe a File, and EnviousMeet each remember your chosen model per cloud provider, add new models without an app update, and let you download any Ollama library model by exact name in AI Polish. Polishing also preserves openings like \"Sure,\" and \"Got it.\", restarts EG-1 or S1-mini on your next dictation if stopped externally, and updates Apple Intelligence status and warnings without a relaunch.",
      version: "2.6.0"
    ),
    Entry(
      id: "smarter-learning-imports-punctuation",
      icon: "text.book.closed",
      title: "Smarter word learning, imports, and punctuation",
      description:
        "Learn from edits now picks up a name spelling if you fix it a second time, stops after two undos, preserves endings like \"ChatGPT's\", and shows blocked fixes in Dictionary with a Forget button to clear them. You can also import words and snippets from another dictation app, or turn off the spoken English \"period\" command via the new Configure… button next to Spoken punctuation.",
      version: "2.6.0"
    ),
    Entry(
      id: "more-reliable-pasting",
      icon: "doc.on.clipboard",
      title: "More reliable pasting",
      description:
        "Pasting works across more apps and text boxes, including Raycast, Alfred, and Dvorak or other keyboard layouts, with fewer false \"Copied\" notices.",
      version: "2.6.0"
    ),
    Entry(
      id: "easier-mic-setup-steadier-performance",
      icon: "mic",
      title: "Easier mic setup and steadier performance",
      description:
        "Your first dictation asks for microphone access before recording, offers a quick button to fix missing permissions or microphones, and no longer ends early during pauses on certain USB webcam mics. This update also fixes a crash when quitting and resolves a macOS 14 issue where Transcribe a File could quit while finding speakers.",
      version: "2.6.0"
    ),

    // MARK: - v2.5.5

    // Draft group, 2026-10-19; the founder asked for super brief notes. Facts behind the claims:
    // - Launch crash: #3850 / #3867 (f0eb1852). The pill's hosting view resized its own window on
    //   every layout; German pill text made the loop raise NSGenericException (ENVIOUSWISPR-7F,
    //   18 users, all DE/AT/BE, v2.5.4).
    // - Quit: #3849 / #3914 fixes the Metal destructor assertion at quit after Whisper or Universal
    //   Live Preview loaded; switching away from Whisper frees its model. Memory: #3941 unloads the
    //   polish output classifier when nothing needs it (Codex claim check 2026-10-19: a crash on
    //   engine SWITCH is not established, so the entry names quitting only).
    // - Pills: #3912 / #3916 message pills wrap at one width; #3921 buttons stay on one line.
    Entry(
      id: "launch-crash-fix",
      icon: "checkmark.shield",
      title: "Fixed a Crash at Launch",
      description:
        "Fixed a crash at launch for some people using EnviousWispr in German.",
      version: "2.5.5"
    ),
    Entry(
      id: "smoother-quitting",
      icon: "memorychip",
      title: "Smoother Quitting",
      description:
        "More reliable quitting after using Whisper or Universal Live Preview, and less memory in use.",
      version: "2.5.5"
    ),
    Entry(
      id: "pills-fit-long-messages",
      icon: "text.bubble",
      title: "Pills Fit Long Messages",
      description:
        "Long pill messages now wrap across more lines.",
      version: "2.5.5"
    ),

    // MARK: - v2.5.4

    // Founder-approved group, 2026-10-16 (Claude Doc "EnviousWispr 2.5.4 Release Notes", Version 1).
    // The founder asked for test results in the engine entries, which overrides the no-measurement
    // default for this group. Facts behind the claims:
    // - Parakeet Ultra (#3546 eval, #3699): 960 recordings in 24 languages, WER 12.41% -> 10.10%
    //   (18.6% fewer); English 120 set 6.64% vs 7.09%, paired interval crosses zero, so no English
    //   claim; batch median latency equal or faster in every bucket. Background download and switch:
    //   #3699.
    // - Whisper on transcribe.cpp (#3735 Chunk 8, founder-approved 2026-10-15; #3777): average error
    //   25.36% -> 22.08% (12.9% fewer, 13 of 16 languages better); long recordings 10.5 s -> 4.4 s
    //   (2.4x); 1,836 recordings in one process at 1.38 GB peak vs WhisperKit failing after ~130.
    // - Hold plus Space: #3698/#3709. Casual mode: #3744. Spoken symbols: #3755. Clipboard history
    //   switch: #3671/#3683 (opt-in). Last entry: #3540/#3564/#3576 record key, #3763 Bottom pills
    //   above the Dock, #3805 Chrome, #3574/#3677 crashes.
    Entry(
      id: "parakeet-ultra",
      icon: "waveform",
      title: "Improved Dictation Engine: Parakeet Ultra",
      description:
        "In our tests across 24 languages, Parakeet Ultra made about 19% fewer word errors than the old Parakeet, at the same speed. It downloads and switches over on its own.",
      version: "2.5.4"
    ),
    Entry(
      id: "whisper-new-engine",
      icon: "globe",
      title: "Improved Whisper Engine",
      description:
        "Whisper now runs on a new engine built for Apple Silicon. In our tests it made about 13% fewer errors, transcribed long recordings more than twice as fast, and stayed steady through a full day of dictation.",
      version: "2.5.4"
    ),
    Entry(
      id: "hold-plus-space",
      icon: "keyboard",
      title: "Introducing \"Hold plus Space\"",
      description:
        "In Push to Talk with a modifier key such as Right Option, hold it and press Space to go hands-free.",
      version: "2.5.4"
    ),
    Entry(
      id: "casual-mode",
      icon: "text.bubble",
      title: "Introducing \"Casual mode\"",
      description:
        "Leave off the full stop at the end of each dictation.",
      version: "2.5.4"
    ),
    Entry(
      id: "say-more-symbols",
      icon: "textformat",
      title: "Say More Symbols",
      description:
        "Say brackets, quotes, ampersands and more.",
      version: "2.5.4"
    ),
    Entry(
      id: "keep-out-of-clipboard-history",
      icon: "list.clipboard",
      title: "Introducing \"Keep Out of Clipboard History\"",
      description:
        "A new switch asks clipboard history apps to skip your dictations.",
      version: "2.5.4"
    ),
    Entry(
      id: "smoother-every-day",
      icon: "sparkles",
      title: "Smoother Every Day",
      description:
        "Steadier record key, Bottom pills above the Dock, better Chrome pasting and fewer crashes.",
      version: "2.5.4"
    ),

    // MARK: - v2.5.3

    // Founder-written group, 2026-10-07 (Claude Doc "EnviousWispr 2.5.3 Release Notes"). Titles and
    // descriptions are his text. Declared repairs, approved in chat: launcher entry narrowed to
    // Raycast (Spotlight and Alfred untested, #3423); "across" -> "in more" European languages
    // (#1677 covers de, fr, es, it, pt, nl, pl, sv, uk phone/clock and it, pl, ru email); "frequency
    // weighting" dropped (#3522 changed phrase matching only); Undo copies when it cannot paste, not
    // on focus loss (#3453). His four section headers do not ship: the app has no categories (#1493).
    // Facts behind the claims: #3385/#3513 Settings + search; #3454 menu items; #3440 Raycast;
    // #3450 "Update alert in menu bar" switch; #2450 start word; #3380 EG-1 word-copying (long takes);
    // #3429 Claude Sonnet/Opus 5.5, gpt-6 models, Gemini 3.8 Flash thinking off.
    Entry(
      id: "settings-easier-to-find",
      icon: "slider.horizontal.3",
      title: "Streamlined Settings with Instant Search",
      description:
        "Completely redesigned the settings UI to eliminate clutter, featuring a new search bar to quickly jump to any configuration option.",
      version: "2.5.3"
    ),
    Entry(
      id: "menu-bar-menu-shortcuts",
      icon: "menubar.rectangle",
      title: "Modernized Menu Bar",
      description:
        "Refreshed the menu bar interface with a cleaner layout and faster access to primary controls.",
      version: "2.5.3"
    ),
    Entry(
      id: "launcher-dictation",
      icon: "command",
      title: "Launcher Support (Raycast)",
      description:
        "Dictation now works inside Raycast.",
      version: "2.5.3"
    ),
    Entry(
      id: "menu-bar-update-alert-switch",
      icon: "bell.slash",
      title: "Quiet Update Notifications",
      description:
        "Added a toggle to prevent the menu bar icon from changing states when an update is available.",
      version: "2.5.3"
    ),
    Entry(
      id: "spoken-punctuation-more-languages",
      icon: "text.quote",
      title: "Spoken Punctuation (DE, FR, ES, IT)",
      description:
        "Added spoken punctuation support for German, French, Spanish, and Italian using localized trigger words (e.g., \"Diktiere Punkt\" in German).",
      version: "2.5.3"
    ),
    Entry(
      id: "regional-formatting",
      icon: "globe",
      title: "Expanded Regional Formatting",
      description:
        "Dictated phone numbers, timestamps, and email addresses now format accurately in more European languages.",
      version: "2.5.3"
    ),
    Entry(
      id: "eg1-faster-long-dictations",
      icon: "hare",
      title: "Faster Local Polishing with EG-1",
      description:
        "Reduced latency when cleaning up and formatting longer dictations using the on-device EG-1 engine.",
      version: "2.5.3"
    ),
    Entry(
      id: "newer-ai-models",
      icon: "sparkles",
      title: "Updated Model Support",
      description:
        "Added support for Claude 5.5 and OpenAI gpt-6, alongside significant speed improvements when using Gemini 3.8 Flash.",
      version: "2.5.3"
    ),
    Entry(
      id: "self-learning-phrases",
      icon: "brain",
      title: "Smarter Self-Learning Dictionary",
      description:
        "Tuned phrase detection to apply learned vocabulary fixes more consistently.",
      version: "2.5.3"
    ),
    Entry(
      id: "undo-after-escape",
      icon: "arrow.uturn.backward",
      title: "Escape Recovery & Undo",
      description:
        "Undo after Escape now pastes your words into the field you were in, or copies them to your clipboard if it can't paste.",
      version: "2.5.3"
    ),

    // MARK: - v2.5.2

    // #3269: the two privacy switches (Settings > Permissions > Privacy, both ON by default;
    // crash-report changes apply at the next launch) and the per-report "Include diagnostics"
    // box with its exact-file preview. First release of both, so no repair copy.
    Entry(
      id: "privacy-controls",
      icon: "hand.raised",
      title: "Privacy controls",
      description:
        "Introducing \"Privacy controls\". Choose whether to share usage metrics and crash reports in Settings > Permissions. Crash report changes apply after a restart. When sending feedback, choose whether to attach diagnostics and preview the file first.",
      version: "2.5.2"
    ),

    // #3289 (Sentry ENVIOUSWISPR-5Y): Envious Word Check loads only for work that uses it
    // (recording start, Transcribe a File Start and Clean it again, a take's selection, Try
    // again), never at launch, on download or on a settings change. Its idle timer releases it
    // about 10 minutes after its last use and defers while a dictation or an import is still
    // running. Before, a Mac held it (about 500 MB of weights) with nobody dictating; no
    // measurement is quoted in the card.
    Entry(
      id: "word-check-memory",
      icon: "memorychip",
      title: "Word check loads on demand",
      description:
        "Envious Word Check now loads on demand instead of loading when EnviousWispr starts. It normally leaves memory after about 10 minutes without use; a dictation or file transcription still using it can keep it longer. EG-1 and S1-mini dictations use their own word checks.",
      version: "2.5.2"
    ),

    // Founder-reviewed group, 2026-09-30 (Claude Doc "EnviousWispr 2.5.2 Release Notes"). He
    // cut the launch-crash card (#3274) and the own-names card (#3343), moved the word-check card
    // second and wrote the clipboard title himself; the cards below are the approved text.

    // #3275 V1b (PR #3295): on Send, up to three help cards before anything is sent; the whole
    // message is always sendable. Marking parts solved and "Solved, don't send" need the on-device
    // split (Apple FoundationModels, macOS 26+); below 26 the check runs in whole-message mode,
    // which can never skip the send. Fails open to sending on any error or timeout.
    Entry(
      id: "help-before-feedback",
      icon: "lifepreserver",
      title: "Help before you send feedback",
      description:
        "When you press Send in Send Feedback, EnviousWispr now shows up to three help articles that might answer your question. Read an article, or send your message as you wrote it. On macOS 26 or later with Apple Intelligence on, you can mark each part of your message solved and choose not to send it.",
      version: "2.5.2"
    ),

    // #3273 (PRs #3277, #3281): a -9878 registration refusal for a chord this app does not hold
    // shows a row warning for all five shortcut roles. The copy says only what macOS reported;
    // the holder is unknown (#3281).
    Entry(
      id: "keybind-conflict-warning",
      icon: "keyboard",
      title: "Shortcut warning in Keybinds",
      description:
        "If macOS says a key combination is already taken, Settings > Keybinds now shows a warning under that shortcut. Choose a different key combination to fix it.",
      version: "2.5.2"
    ),

    // #3286 (PR #3301): a no_target landing never keeps the dictation on the clipboard, so a
    // sleeping Chromium host (Chrome, Brave, Edge, Vivaldi, Arc) or the ChatGPT app gets the
    // user's clipboard back. Title is the founder's.
    Entry(
      id: "clipboard-restored-in-chrome",
      icon: "doc.on.clipboard",
      title: "Fixed Clipboard regression that was introduced in 2.5.1",
      description:
        "Your clipboard now comes back after you dictate into Chrome, Brave, Edge, Vivaldi, Arc or the ChatGPT app.",
      version: "2.5.2"
    ),

    // #3304 (PR #3310): when a sleeping Chrome hides the text box, the focused standard window
    // is recorded at record start, raised at paste; a READ different front window (the first
    // was closed) keeps the words on the clipboard with the Copied notice. Tested in Chrome only.
    Entry(
      id: "paste-to-starting-chrome-window",
      icon: "macwindow.on.rectangle",
      title: "Pastes go to the Chrome window you started in",
      description:
        "If you start dictating in one Chrome window and switch to another Chrome window before you stop, EnviousWispr now goes back to the first window and pastes there. If you closed the first window, your words stay on the clipboard.",
      version: "2.5.2"
    ),

    // #3260 (Sentry ENVIOUSWISPR-5E): CorrectionLearnedPillCopy.learnedDwellSeconds 3.0 -> 4.0
    // plus a countdown rail during the learned phase.
    Entry(
      id: "longer-undo-for-learned-words",
      icon: "arrow.uturn.backward",
      title: "More time to Undo a learned word",
      description:
        "When Self-Learning saves a word, the Undo button now stays for 4 seconds instead of 3. A bar shows how much time is left.",
      version: "2.5.2"
    ),

    // #3258 (PR #3318): EditRunShape drops a join or split whose letters and digits are unchanged
    // (punctuation only). #3101 (PR #3333): weak completion evidence (caret cap, app switch, lost
    // box, watch limit) needs judge score 0.95 instead of 0.68 before a word is saved.
    Entry(
      id: "self-learning-skips-punctuation",
      icon: "brain",
      title: "Smarter Self-Learning",
      description:
        "The Self-Learning Dictionary no longer learns edits that only add punctuation, such as \"e mail\" to \"e-mail\" or \"U S\" to \"U.S.\". It also needs to be more certain before it learns from an edit that you may not have finished.",
      version: "2.5.2"
    ),

    // MARK: - v2.5.1

    // Founder-edited group, 2026-09-27 (Claude Doc "EnviousWispr 2.5.1 Release Notes"). Cards
    // 1-4 and the revised text of 10 and 12-16 are his wording; repairs declared to him in chat:
    // Copy Last Dictation has no menu item (keyboard only), the Firefox defect was a duplicate
    // insertion (#3148), the menu bar icon moves only where the user never moved it (#3154), the
    // eight-language card needs the dictation language set and covers addresses, links and codes,
    // not spoken punctuation (#3226/#3233), and only dashed dates convert (#3218). The EG-1/S1
    // word-check card and the street-address card were cut by him.

    // #996: the Self-Learning Dictionary, with its word check on every engine (#3105, #3242).
    Entry(
      id: "self-learning-dictionary",
      icon: "text.badge.checkmark",
      title: "Self-Learning Dictionary",
      description:
        "Transcription models like Parakeet and WhisperKit can occasionally mishear phonetically similar words or jargon. When you correct an output, the system now automatically detects the change and adds the intended term to your dictionary.",
      bullets: [
        "Context-aware replacement: The tool now recognizes when a standard dictionary word should be replaced with a specific term or proper noun (e.g., \"Twist\" to \"Tuist\") for more accurate future transcriptions.",
        "The Self-Learning Dictionary help article has more.",
      ],
      version: "2.5.1"
    ),

    // #3142 phases 5A/5B: German in all three catalogs; the Language panel in Appearance offers
    // System default and each shipped language, and a change asks to relaunch.
    Entry(
      id: "enviouswispr-in-german",
      icon: "character.bubble",
      title: "Now available natively in German",
      description:
        "Choose Deutsch in Settings > Appearance > Language, then relaunch to apply. System default follows your Mac's language.",
      version: "2.5.1"
    ),

    // #3106 PR A (#3110): Paste Last Dictation is a menu bar item; Control Command V pastes and
    // Control Command C copies (copy has no menu item); both rebind in Settings > Keybinds.
    Entry(
      id: "paste-last-dictation",
      icon: "doc.on.clipboard",
      title: "Paste Last Dictation",
      description:
        "Ever finish dictating only to realize your cursor wasn't focused in a text box? Or wanted to drop your exact last thought into a second app? Meet Paste Last Dictation.",
      bullets: [
        "Paste instantly: ⌃⌘V drops your most recent transcription wherever your cursor is right now.",
        "Copy to clipboard: ⌃⌘C puts it straight onto your clipboard so you can reuse it later.",
        "Paste Last Dictation is in your menu bar too, and you can customize either shortcut under Settings > Keybinds. Never lose a spoken thought to a missed click again.",
      ],
      version: "2.5.1"
    ),

    // #3121 (#3129) same-app window paste, with the words kept on the clipboard when that window
    // is gone. Founder, 2026-09-27: "all that matters to the user is that it's going to be better
    // about pasting where it's supposed to paste", so the detail (VS Code and Excel excluded from
    // #3123's retained paste, the Firefox duplicate fix #3148) is deliberately left out.
    Entry(
      id: "paste-lands-where-you-started",
      icon: "macwindow.on.rectangle",
      title: "Improvements to \"remembering initial text box\"",
      description:
        "EnviousWispr is now better at pasting where it's supposed to paste.",
      version: "2.5.1"
    ),

    // #3153 (#3164, #3182): the bug button beside Record opens the Send Feedback pop-up; the
    // draft is saved locally as the user types.
    Entry(
      id: "send-feedback",
      icon: "ladybug",
      title: "Send Feedback",
      description:
        "Introducing \"Send Feedback\". Click the bug button beside Record to tell us what works and what doesn't, with an optional email if you'd like a reply. Your draft is saved on your Mac as you type.",
      version: "2.5.1"
    ),

    // #3195 (#3207 recipe v56, #3217 session prepared at recording end). Measured on sealed_v1
    // (English, pre-cleaned), old recipe -> new: macOS 27 (M5 Max, 1,462 cases) p50 1,172 ->
    // 775 ms, the "about a third faster" the founder asked to name (2026-09-27); macOS 26.7
    // (300 cases) p50 758 -> 691 ms. The "on macOS 27" scope keeps the number on the OS it was
    // measured on; no "sub-second" (reserved for transcription).
    Entry(
      id: "apple-intelligence-polish-faster-and-cleaner",
      icon: "sparkles",  // "apple.intelligence" needs macOS 15; the floor is 14 (cloud review)
      title: "Apple Intelligence polish is faster and cleaner",
      description:
        "On macOS 26 and 27, Apple Intelligence polish now finishes sooner, up to about a third faster on macOS 27, lays out spoken lists as lists and resolves more of your spoken corrections, like \"on Tuesday, sorry, Wednesday\".",
      version: "2.5.1"
    ),

    // #1413 (#3000, relabelled in #3017): Media during dictation on the Microphone page,
    // Continue (the default) / Lower / Mute / Pause; Pause resumes only the same item.
    Entry(
      id: "media-during-dictation",
      icon: "speaker.wave.2",
      title: "Lower, mute, pause audio while dictating",
      description:
        "Choose what your music and videos do while you dictate: Continue, Lower, Mute or Pause. Pause picks the same song or video back up when you finish. It lives on the redesigned Microphone page in Settings.",
      version: "2.5.1"
    ),

    // #2997 PR-A, merged onto main after v2.5.0 shipped (tag v2.5.0 exists), so this entry
    // opens a new group per whats-new-protocol.md FACT: whats-new-grouping.
    Entry(
      id: "import-your-snippets",
      icon: "square.and.arrow.down",
      title: "Import your snippets",
      description:
        "Bring snippets in from the file you exported, a CSV, a list you paste, or straight from Wispr Flow or TypeWhisper. You review the list before anything is saved, snippets you already have are skipped, and your keyword stays as it is.",
      version: "2.5.1"
    ),

    // #3018 (#3025): {{date}}, {{time}} and {{clipboard}}, resolved when the snippet fires; the
    // clipboard is read only on a take where a clipboard snippet fired.
    Entry(
      id: "snippet-dynamic-values",
      icon: "calendar",
      title: "Dynamic variables in snippets",
      description:
        "Insert the current date, current time, or your last copied text into snippets. Dynamic values resolve instantly on trigger, and clipboard contents are read strictly when the snippet fires.",
      version: "2.5.1"
    ),

    // #3124 (#3132): English (UK) in the dictation-language picker; live dictation, Transcribe a
    // File and recovery, polish on or off.
    Entry(
      id: "english-uk-spelling",
      icon: "textformat.abc",
      title: "English (UK) spelling",
      description:
        "Choose English (UK) as your dictation language and your text comes out in British spelling, like colour, organisation and centre. It works for dictation and Transcribe a File, with polishing on or off.",
      version: "2.5.1"
    ),

    // #2480 (#3154): a Reddit user's report and the founder's Wispr Flow choice, 2026-09-24.
    // The menu bar icon starts further right only where the user never moved it.
    Entry(
      id: "dock-icon-and-window-in-front",
      icon: "dock.rectangle",
      title: "A Dock icon, and a window that opens in front",
      description:
        "Standard macOS app behavior: EnviousWispr now appears in your Dock and the ⌘⇥ (Command-Tab) app switcher, bringing its window to the front when focused.",
      bullets: [
        "Better menu bar placement: Unless you've moved it, the menu bar icon now sits further to the right near your system icons, making it quicker to spot.",
        "Menu bar only mode: Prefer a distraction-free setup? Turn off Show app in Dock under Settings > Appearance to keep EnviousWispr tucked away exclusively in your menu bar.",
      ],
      version: "2.5.1"
    ),

    // #3226, #3233. SCOPE: a take the app resolves as one of these languages (the dictation
    // language set in Speech Engine settings, or WhisperKit detecting it), never an English take.
    // Measured on 120 Azure clips per language set: 54/120 then 68/120 before, 120/120 after; a
    // word the speech engine lost is never guessed. The id keeps its #3226 name.
    Entry(
      id: "addresses-links-codes-in-four-languages",
      icon: "globe",
      title: "Addresses, links and codes in eight languages",
      description:
        "Localized spoken formatting: With your dictation language set to French, Spanish, Polish, Dutch, German, Russian, Portuguese or Italian, spoken URLs, emails and technical codes now come out written.",
      bullets: [
        "Spanish: \"maría punto lópez arroba gmail punto com\" becomes maría.lópez@gmail.com",
        "German: \"beispiel Punkt de Schrägstrich hilfe\" becomes beispiel.de/hilfe",
        "Polish: \"GPT łącznik 4\" becomes GPT-4",
      ],
      version: "2.5.1"
    ),

    // #3210 (#3218): English takes; each example is a row of the PR's before/after table. Only a
    // date said with dashes converts ("September twenty sixth" does not).
    Entry(
      id: "versions-ips-codes-whole",
      icon: "number",
      title: "Versions, IP addresses and codes come out whole",
      description:
        "Smarter technical and developer formatting: Technical patterns, network addresses, and standard data types now convert directly into clean, written notation instead of spelled-out words.",
      bullets: [
        "Semantic versions: \"version two point five point zero\" becomes version 2.5.0",
        "Hosts and ports: \"localhost colon three thousand\" becomes localhost:3000",
        "IP and web addresses: Formats full IPs, domains, and emails like john.smith@gmail.com",
        "Structured dates: Dates said with dashes, like \"twenty twenty six dash nine dash twenty six\", become 2026-09-26",
      ],
      version: "2.5.1"
    ),

    // #3038: the spoken slash left the spoken-punctuation setting; it is read in both switch
    // positions. Backslash still needs the setting.
    Entry(
      id: "say-slash-get-a-slash",
      icon: "slash.circle",
      title: "Better support for /commands",
      description:
        "Context-aware slash formatting: Spoken slash commands and shorthand now format intelligently, even with Spoken punctuation turned off.",
      bullets: [
        "Commands and flags: \"slash clear\" becomes /clear, \"command is slash wfp\" becomes command is /wfp",
        "Comparisons and alternatives: \"pros slash cons\" becomes pros/cons",
        "Idiomatic phrases: Stays as words in contexts like \"slash the budget\" (though verbs like \"slash prices\" may still resolve to a symbol)",
        "Backslash handling: Formatting a literal backslash still requires Convert spoken punctuation to be enabled.",
        "For more edge cases and examples, check out the Spoken punctuation and emoji help guide.",
      ],
      version: "2.5.1"
    ),

    // #3062: a clicking mouse wheel moved the page a few points per click in one frame
    // (reporter's video, discussion #3059).
    Entry(
      id: "mouse-wheel-scrolling-glides",
      icon: "computermouse",
      title: "Mouse wheel scrolling glides",
      description:
        "Mouse wheel scrolling now moves farther per notch with a short smooth glide, while trackpad scrolling stays unchanged.",
      version: "2.5.1"
    ),

    // MARK: - v2.5.0

    // Cut by the founder on the 2.5.0 notes page (2026-09-14): custom-word-mishearings-easier, history-dictations-and-transcripts.
    // Their code shipped; the cards are not narrated.

    // #2762 (the feature), #2786 (per-surface polisher choice), #2803 (menu bar entry),
    // #2851/#2898 (speaker sections), #2801 (the three Done views), #2897/#2918 (the
    // Working card). ONE card, the founder's copy verbatim (2026-09-14, his decision after
    // the cloud reviewer's scoping notes; he owns the product copy). Two claims he was told
    // reach past the code: the app takes one file at a time (`allowsMultipleSelection =
    // false`), and with a cloud polisher the TEXT leaves the Mac (the project's privacy
    // section: audio always stays, text goes to the user's chosen provider).
    Entry(
      id: "transcribe-a-file",
      icon: "doc.badge.ellipsis",
      title: "Introducing \"Transcribe a File\"",
      description:
        "Historically, transcribing audio locally meant settling for messy, raw text full of filler words and false starts, unless you uploaded your private recordings to cloud servers. Transcribe a File changes that by running both speech transcription and intelligent AI polishing entirely offline. Drop in a single voice memo or queue up a massive archive of files to get back clean, structured text complete with speaker detection, automatic lists, and full edit history. You get publication-ready transcripts at scale without a single byte ever leaving your machine.",
      version: "2.5.0"
    ),

    // #2796 (v39 prompt and six example turns on macOS 27; macOS 26 byte for byte
    // unchanged) and #2836 (the card shows AFM 2 / AFM 3 and the live capacity; the
    // preflight now reads the real 8,192 window on AFM 3 so long dictations are not
    // skipped). The sealed-exam numbers stay here: 70.3% to 85.0% pass, fillers 55% to
    // 95%, spoken lists 0% to 71.9%, self-corrections 21.5% to 44.7%.
    Entry(
      id: "apple-intelligence-macos-27",
      icon: "sparkles",  // "apple.intelligence" needs macOS 15; the floor is 14 (cloud review)
      title: "Apple Intelligence polish improved on macOS 27",
      description:
        "On macOS 27, Apple Intelligence now removes the opening ums, lays out spoken lists and resolves more of your self-corrections. Long dictations that fit its larger model are no longer skipped. The Apple Intelligence card in Settings shows which model is running and its capacity. On macOS 26 nothing changes.",
      version: "2.5.0"
    ),

    // #2719 and #2724 (chunks 1 and 2 of #1946). The PR says "expect much rarer, not
    // gone", so the copy says "much less often", never "no longer".
    Entry(
      id: "capitalization-stays-on",
      icon: "textformat.abc",
      title: "Improved capitalization when dictating into an existing sentence",
      description:
        "When you dictate after words you already typed, EnviousWispr matches your capitalization. If the app was busy, that matching could switch itself off until you relaunched. It now stays on in far more cases.",
      version: "2.5.0"
    ),

    // #2740. Units: "mm", "mm Hg", "Ah" per the PR body.
    Entry(
      id: "measurements-keep-their-unit",
      icon: "ruler",
      title: "Dictated measurements keep their unit",
      description:
        "Say \"the gap is 5 mm\" or \"120 mm Hg\" and the unit now comes through with the number.",
      version: "2.5.0"
    ),

    // #1908, merged onto main after v2.4.8 shipped (tag v2.4.8 exists), so this
    // entry opens a new group per whats-new-protocol.md FACT: whats-new-grouping
    // rather than joining the closed 2.4.8 group, where it would never surface an
    // unread badge. currentContentVersion bumped to match.
    //
    // "so that freeze is gone" is a structural claim, not a best-effort one: the
    // separate ASR helper process macOS could reclaim while idle is deleted, not
    // merely made less likely to be reclaimed. There is nothing left for macOS to
    // shut down behind the app's back. Measured cause before this fix, production
    // 14 days: 1.54 idle reclaims per active user-day, 48.1% of active user-days
    // affected, recovery p50 459ms / p95 1,881ms / p99 12,783ms with no on-screen
    // indicator during the wait (`capability-map.md` FACT: retired-do-not-repropose,
    // "Parakeet ASR over XPC" row).
    Entry(
      id: "no-more-freeze-after-idle",
      icon: "bolt.fill",
      title: "No more freeze after sitting idle",
      description:
        "If EnviousWispr sat idle for a while, pressing the dictate key could silently freeze for a few seconds before anything happened. The speech engine now runs directly inside EnviousWispr instead of a separate helper that macOS could shut down behind its back, so that freeze is gone.",
      version: "2.5.0"
    ),

    // #2782 (nine languages' own words for at and dot) and #2766 (26 country-code
    // domains such as .de, .nl, .fr). SCOPE, from #2766's own body: a take the app
    // resolves as a language other than English skipped the address formatter then, so
    // this reached an English dictation that contains a foreign address (#3210 later runs
    // the address pass on those takes too); and .it, .at,
    // .be, .no are deliberately excluded because they are English words. The copy
    // therefore promises the words and the domains, not "every language".
    Entry(
      id: "spoken-addresses-more-languages",
      icon: "at",
      title: "Spoken email addresses convert in more languages' own words",
      description:
        "When you dictate in English and say an address with another language's words for at and dot, such as \"marco arroba esempio punto com\", it comes back as marco@esempio.com. Addresses ending in a country domain such as .de, .nl or .fr now convert too.",
      version: "2.5.0"
    ),

    // #2767. The pill's breathe, the red flash and the pulsing lips stop; colours stay
    // and the lips still follow your voice.
    Entry(
      id: "pill-reduce-motion",
      icon: "figure.walk.motion",
      title: "The recording pill honours Reduce Motion",
      description:
        "With Reduce Motion on in macOS, the recording pill no longer breathes, flashes or pulses. The colours stay so a warning still reads as a warning, and the lips still move with your voice.",
      version: "2.5.0"
    ),

    // LAST entry, the narrow exception in RULE: whats-new-content-rules: every other
    // entry above is specifically titled, this title is written fresh for 2.5.0, and no
    // member's effect is something a user can watch happen. #2726 (Quick Add keeps
    // naming the word when nothing matches), #2742 (cancel wins a chord it shares with
    // Quick Add), #2707 (a frozen target app can no longer hold up a paste), #2717
    // (crash recovery no longer loses the key to a saved recording), #2748 (an S1-mini
    // server left over from a previous launch is cleaned up). Codex will flag the title
    // as a generic bucket; adjudicate against the four conditions in that rule.
    Entry(
      id: "small-things-that-now-just-work",
      icon: "wrench.and.screwdriver",
      title: "Small things that now just work",
      description:
        "Eight fixes across dictation, paste and History.",
      bullets: [
        "Stalled transcription recovery: Canceling a dictation that fails to finish now halts the process immediately while preserving your recorded audio.",
        "Decimal formatting: Numbers spoken digit by digit around a decimal point (e.g., \"two four oh seven point one two three\") now format properly as a single decimal number.",
        "Quick Add persistence: Quick Add continues to display the heard phrase on screen even when nothing in your list matches it.",
        "Shortcut conflict priority: When the cancel shortcut shares a key combination with Quick Add, cancel now reliably takes priority.",
        "Paste timeout protection: Bringing an unresponsive target app to the front before pasting now aborts after 500 ms instead of freezing the app.",
        "Safer crash recovery: Crash recovery retains the key to a saved recording until the audio file itself is confirmed safely removed.",
        "Process cleanup on launch: Any lingering background servers left over from an earlier session are automatically terminated on startup.",
        "History type filters: History now distinguishes between Dictations (live keybind speech) and Transcripts (imported files). A new filter switch at the top of the list lets you quickly toggle between All, Dictations, and Transcripts.",
      ],
      version: "2.5.0"
    ),

    // MARK: - v2.4.8

    // #2483, #2691 and #2697, merged fe044f6e / 85ddc26e / d49494f3. ONE user
    // story across three PRs, told once: the speech model moved into a folder of
    // our own, and everything else in those PRs is repair to a move no user has
    // run yet. Per whats-new-protocol RULE: whats-new-content-rules, a change
    // reaching users for the FIRST time carries no repair copy — nobody ran the
    // version being repaired, so #2697's fixes to #2483 are invisible by
    // construction and are not narrated.
    //
    // The measurements stay HERE rather than in the copy, where the claim sweep
    // still needs them. Measured on the founder's machine, 2026-09-07: 23 files,
    // 483,256,769 bytes, reused in 0.8-1.0 seconds by copy-on-write clone; the
    // shared FluidAudio directory byte- and inode-identical after every one of
    // eleven force-killed runs; a damaged file repaired from that directory
    // fetching under 50 MB where the same test before the fix fetched 200-600 MB.
    //
    // "reused in seconds" is the only near-numeric claim in the copy and it is
    // deliberately vague against a measured 0.8-1.0s, because the number is this
    // machine's and a slower Mac is not being promised anything.
    //
    // THE REPAIR ENTRY WAS SCOPED after cloud review (#2701). It said the repair
    // uses "what is already on your Mac", which is only true when a valid donor
    // copy exists: on a FRESH install, or once the legacy FluidAudio directory
    // has been removed, or when that directory holds the same damaged file,
    // there is no second copy and the fetch supplies the component. Both halves
    // are now stated, so the sentence is true in every case rather than in the
    // one I was picturing. The surviving claim — that only the missing piece is
    // fetched, not the whole model — holds either way and is measured.
    //
    // NOT WRITTEN, and the reasoning belongs here rather than in a review thread:
    // review asked for an entry covering the user whose Application Support is
    // unwritable, because #2697 routes the model and its metadata through
    // `StorageRoot` and that user can now get a model where 2.4.7 could not
    // create one. That is real and it is proven at the unit level. It is NOT
    // written up, because their dictation history and custom words still resolve
    // to the unwritable path and still fail (#2695 PR 2 closes that), and no end
    // to end run on such a machine exists. An entry would promise a working app
    // to someone who will still hit failures. It belongs in the release that
    // finishes the job.
    Entry(
      id: "model-lives-in-our-own-folder",
      icon: "folder.badge.gearshape",
      title: "The speech model now lives in its own folder",
      description:
        "EnviousWispr keeps its speech model somewhere that belongs to it, and leaves every other app's files alone. If the model is already on your Mac it gets reused in seconds instead of downloaded again, even if you are offline.",
      version: "2.4.8"
    ),

    Entry(
      id: "model-repairs-itself",
      icon: "arrow.triangle.2.circlepath",
      title: "A damaged speech model fixes itself",
      description:
        "If part of the speech model goes missing or gets corrupted, EnviousWispr repairs it on its own. Where a copy is already on your Mac it uses that one. Otherwise it fetches just the missing piece instead of the whole model.",
      version: "2.4.8"
    ),

    // MARK: - v2.4.7

    // **THIS GROUP IS OPEN AND 2.4.6 HAS SHIPPED** (tag v2.4.6, 2026-08-28), so
    // these entries could not live in that group. The unread badge is
    // `lastSeen != currentContentVersion`; an entry appended to a shipped group
    // raises no badge and is never seen. Owner, not restated:
    // .claude/knowledge/whats-new-protocol.md FACT: whats-new-grouping.
    //
    // THE COPY IS THE FOUNDER'S OWN TEXT, VERBATIM. He wrote these entries in a
    // review page on 2026-09-05 after rejecting two drafts of mine as
    // machine-written, and rejected a THIRD for polishing his sentences into
    // mine: "I kind of wanted my verbatim writing." Do not smooth, expand or
    // re-balance them. Seven repairs were made and every one was declared to
    // him. He then did a FINAL pass on 2026-09-06 and rewrote six of the eight
    // himself; those six are his text exactly, with three mechanical repairs,
    // each declared:
    //
    // 1. "sound settings" -> "microphone settings" in the multi-input entry.
    //    The control is `SettingsSection.audio`, titled "Microphone"; "Sound
    //    settings" is a macOS System Settings pane that does not carry it, so
    //    the sentence sent people to the wrong window.
    // 2. The `\n\n` he typed in two bodies was REMOVED, not shipped. A newline
    //    escape in `description` survives `normalise_literal` (which collapses
    //    real whitespace, never the two characters `\` `n`) and ships visible
    //    on the GitHub release page. The Snippets pair joined into one
    //    paragraph; the five-fix list moved to `bullets:`, which is the
    //    mechanism #2484 added for exactly this and which the Entry doc comment
    //    above names.
    // 3. "The rest of what changed:" is mine, five words, because `bullets:`
    //    renders beneath a description and the empty-field guard refuses a
    //    blank one.
    // 4. "your keyword followed by" was added to the Snippets sentence after
    //    the cloud reviewer raised it as a P2 on PR #2686, and it is
    //    REPRODUCIBLE, not hypothetical: `SnippetExpander` requires the keyword
    //    immediately before the trigger, so a user who followed his sentence
    //    literally and spoke only the trigger would get nothing and conclude
    //    the headline feature is broken. `SnippetsView.keywordExample` already
    //    tells users "say <keyword> <trigger>", so the note was the only
    //    surface disagreeing with the app.
    //
    // Untouched though arguable, because they are his call and not wrong:
    // "Vocab packs are fully editable" (a pack word can be switched off, have
    // aliases added or removed, and be restored; a word cannot be added to or
    // deleted from a pack), and "no more input error messages", which he ruled
    // on directly.
    // Three rulings, all of which overrode a draft of mine:
    //
    // 1. A NET-NEW thing opens `Introducing "<Name>"` and then says how it
    //    works. Everything else answers first, `voice-framework.md` Mode D.
    // 2. "POLISHING" IS THE USER'S WORD FOR EVERYTHING AFTER RAW TEXT. Do not
    //    split AI Polish from the deterministic clean-up in user copy: "I am
    //    seeing how people talk about these apps. They don't care if it's AI
    //    polish or deterministic." An earlier draft spent two sentences drawing
    //    that line and he cut it. The distinction stays in code and in these
    //    comments, never on the What's New screen.
    // 2b. REGISTER, and it governs every entry above: "it's super simple, easy
    //    to understand sentences that don't give too much detail. No one cares
    //    what was broken. They just want to understand the experience and
    //    value." So no entry narrates the defect, no entry quotes a
    //    measurement, and two to four short sentences is the whole card. Two
    //    drafts were cut for failing this before the third passed.
    // 3. Thirteen entries became eight. Five small fixes merged into the last
    //    entry at one sentence each, and the three cosmetic repairs that had
    //    been collected as "quiet-repairs-2-4-7" (#2597 toolbar overlap, #2602
    //    model grouping, #2578 built-in spellings) were CUT outright. Nothing
    //    user-visible is unmentioned except those three, which he judged not
    //    worth a line.
    Entry(
      id: "snippets",
      icon: "text.badge.plus",
      title: "Introducing \"Snippets\"",
      description:
        "Stop retyping the same information. Save your email address, LinkedIn, Calendly link, or common email templates as snippets. Speak your keyword followed by your customizable trigger phrase, and the text drops straight into your active cursor field. New installs come preloaded with six examples to help you get started. To set it up: Settings > Snippets.",
      version: "2.4.7"
    ),

    // #2547 / #2573, merged bd47b224. FOUNDER-GATED and granted 2026-09-05:
    // the bytes were published 2026-09-01 and reach no installed user until a
    // release ships, which #2547 recorded as his call.
    //
    // "IT RESTRUCTURES" IS THE FOUNDER'S CORRECTION AND IT IS RIGHT. A draft of
    // mine said 1.2 only moves the greeting and the sign-off onto their own
    // lines and does not restructure paragraphs. Measured against the SHIPPED
    // model on #2547: a paragraph break at a topic change 4/102 -> 97/102, a
    // real list built 1/114 -> 96/114, email layout 0/36 -> 31/36. The ship
    // criterion stated before the result was "keep a3's email and structure
    // gains", and 1.2 shipped, so the gains held. The greeting is
    // unconditional (32 of 32 on the 69-case real-audio bench); the sign-off
    // is NOT (29 of 37), which is why no sentence here promises one.
    // Known limit, unstated because no user surface exposes it: an EG-1 pulled
    // through Ollama carries no manifest and keeps the 1.1 instruction.
    Entry(
      id: "eg1-1-2",
      icon: "wand.and.stars",
      title: "Introducing \"Email Formatting\" for EG-1",
      description:
        "With EG-1, you can now dictate emails aloud and have them automatically converted into clean, ready-to-send formats. The model retains all its standard text-polishing capabilities, too.",
      version: "2.4.7"
    ),

    // #2649. Body is the founder's own, typo fixed. Every clause still checked:
    // "484 MB" is `LocalEngineDescriptor.s1Mini.downloadSize`, bound to the
    // delivery manifest by test; "free" and "offline" are the engine's design
    // (bundled llama-server, no key); the three dials are the
    // `S1ControlSettings` axes; the licensed spelling is asserted by
    // `S1ControlLinePromptTests.displayNameIsLicenceExact`. The space
    // comparison is real and checkable: `LocalEngineStatusCard` renders EG-1 at
    // 2.9 GB and S1-mini at 484 MB.
    Entry(
      id: "s1-mini-local-polish",
      icon: "cpu",
      title: "Introducing \"S1-mini by Superwhisper\"",
      description:
        "S1-mini, Superwhisper's custom-tuned local model, is now available for offline polishing. It is completely free, downloads in just 484 MB, and gives you three quick dials to shape your text: Tone, Structure, and Context. EG-1 is still the go-to for maximum polish quality, but S1-mini delivers solid on-device results on a much smaller footprint.",
      version: "2.4.7"
    ),

    // #2491 phases 1-4 (#2499, #2500, #2501, #2503). The founder-review repairs
    // (#2504, #2505, #2509, #2606) carry NO copy: the whole page reaches users
    // for the first time here, and RULE: whats-new-content-rules forbids repair
    // copy on a first-time surface. Claims checked against the shipped source:
    // "Dictionary" is `SettingsSection.wordCorrection.title`; the four sections
    // are `DictionaryTab.label`; the per-word switch and the alias editor are
    // `VocabularyPackDetailSheet`.
    Entry(
      id: "dictionary-page-rebuilt",
      icon: "character.book.closed",
      title: "Re-designed Your Words into Dictionary",
      description:
        "\"Your Words\" is now \"Dictionary.\" Vocab packs are fully editable, and the interface has been overhauled to make managing your custom vocabulary smoother and more intuitive.",
      version: "2.4.7"
    ),

    // #2664, merged b0136b2e. The control and its label are `InputSocketCopy`;
    // "more than one input" is the `inputChannelCount > 1` guard in
    // `MultiInputAdvisoryHint`; "we remember it" is
    // `SettingsManager.inputChannelByDeviceUID`, keyed per device UID.
    //
    // "ERROR MESSAGE" IS THE FOUNDER'S WORD AND IT STAYS. A draft of mine
    // objected that `DictationNarrator.copy(for:)` renders an advisory notice
    // rather than an error; he ruled that a person reading "Audio isn't
    // capturing" is reading an error message, and he is right about the person.
    // The "what was broken" half was then CUT entirely under his 2026-09-05
    // register ruling: "No one cares what was broken. They just want to
    // understand the experience and value." Scarlett is named because the #2664
    // report was a Focusrite Scarlett 2i2; the help centre owns the
    // per-generation wiring.
    Entry(
      id: "input-channel-selection",
      icon: "cable.connector",
      title: "Support for multi input devices",
      description:
        "Multi-input audio interfaces like the Focusrite Scarlett are now properly supported. Select your specific mic input channel in microphone settings to route your audio cleanly, with no more input error messages.",
      version: "2.4.7"
    ),

    // #2578. Title and framing are the founder's. NOT "for new installs", which
    // his first note said and he corrected himself: `SettingsManager.init`
    // reads each key with `defaults.object(forKey:) as? Bool ?? default` and a
    // `didSet` does not fire during initialization, so nothing is written back
    // at load. Anyone who never touched these three switches picks up the new
    // default on update, which is most people, not just fresh installs.
    Entry(
      id: "better-out-of-the-box-defaults",
      icon: "sparkles",
      title: "Introducing New Default Settings",
      description:
        "We're making some key functionalities on by default. They can still be toggled off in settings.",
      version: "2.4.7"
    ),

    // #2614, merged dbcf8e65. TWO founder corrections shaped this one and both
    // were right. First, it is not only a plumbing change: the release also
    // grew the protected-word table from four languages to eight (pt, sv, sl,
    // hr joined de, nl, da, no in `FillerRemovalStep.languageProtectedTokens`),
    // each row grounded by `LanguageGateBenchmarkTests` on real engine output,
    // and added a veto path that keeps the union of every row and skips the
    // number rules when the language is unknown but known not to be English.
    // Second, the copy says POLISHING, his word for everything after raw text,
    // and does not distinguish the deterministic chain from AI Polish.
    //
    // ONE WORD OF HIS WAS CHANGED AND IT IS THE ONLY FACTUAL EDIT IN THE GROUP:
    // he wrote "We've re-trained our polishing systems". Nothing was retrained.
    // #2614 resolves the language once and hands it to the chain, and grew the
    // protected-word table; the model weights are untouched by it. "taught" is
    // the smallest word that keeps his sentence and makes it true. Declared to
    // him rather than slipped in.
    // Measurement kept out of the copy on purpose: 161 of 207 staged rows
    // damaged before, 1 after. "Your real words stay put" is weaker than that,
    // which is the direction RULE: verify-every-claim-in-an-entry wants. Two
    // sentences is the whole entry, per the register ruling below.
    Entry(
      id: "language-aware-cleanup",
      icon: "globe",
      title: "Improved International Polishing",
      description:
        "We've taught our polishing systems to better recognize when to remove filler words depending on the language spoken.",
      version: "2.4.7"
    ),

    // LAST, and COLLECTED at the founder's instruction on 2026-09-05: he marked
    // these five "merge into 1 catch all note (1 sentence only)". The collective
    // title is licensed by whats-new-protocol.md RULE: whats-new-content-rules
    // on all four conditions: it is last, every other entry here is specifically
    // titled, the title is written fresh rather than reusing v2.4.6's "The
    // smaller wins", and no member is something a user goes looking for.
    // `codex review` raises this as a P2 every time because it reads the
    // prohibition literally; adjudicate against those four conditions and cite
    // that row rather than re-asking the founder, who has already ruled here.
    //
    // Members, one sentence each: #2613 (shortcut recorder), #2606/#2497 (Quick
    // Add keys), #2555/#2549 (microphone permission), #2093/#1833 (cloud polish
    // budget), #2496 (spoken labels). Every clause checked: "Control Shift W" is
    // `ShortcutRole.quickAdd`'s default; "fifteen seconds" is
    // `LLMPolishStep.cloudBaseSeconds`; "Microphone access needed" and its
    // "Open Settings" action are `PillCatalog`.
    Entry(
      id: "five-smaller-fixes-2-4-7",
      icon: "wrench.and.screwdriver",
      title: "Five smaller fixes",
      description:
        "The rest of what changed:",
      bullets: [
        "Moved Quick Add to Ctrl + Shift + W.",
        "Added clearer microphone error handling: if access is blocked, you will see an alert with a direct shortcut to your system settings.",
        "Upgraded the shortcut recorder to reliably capture entire key combos.",
        "Bumped the OpenAI and Gemini request timeout from 5 seconds to 15 seconds to give complex polishing more room to finish.",
        "Improved speech parsing so saying \"two B\" outputs as \"2B\".",
      ],
      version: "2.4.7"
    ),

    // MARK: - v2.4.6

    // Every title and every collapsed line in this group was written or edited by
    // the founder on 2026-08-28, reviewing the release-log draft line by line.
    // Where he supplied a sentence it is used verbatim; do not "improve" it.
    //
    // #2381 opens the group. Quick Add reaches users for the FIRST time here, so
    // this entry INTRODUCES the feature and deliberately carries no repair copy:
    // the clipboard fallback (#2465), the menu-bar door (#2412) and the panel
    // rebuild all landed before anyone had the feature, so describing them as
    // fixes would report a broken version no user ever ran (founder, 2026-08-28).
    //
    // The clipboard sentences STAY, and they are not repair copy. The feature
    // writes to the user's clipboard, and a user who finds two unexplained rows
    // in their clipboard history has been surprised by their own dictation app.
    // It names no app as the culprit: naming one dates the entry the moment that
    // app starts publishing a selection.
    //
    // **THIS ENTRY NAMES NO CHORD, AND THAT IS WHY.** It used to say "press Control
    // Option W", which is what 2.4.6 really shipped. When that default moved to
    // Control Shift W (#2497 follow-up, 2026-09-02) the obvious repair looked like
    // updating this sentence to the new chord — and that is the one thing a version
    // group may never do. A patch note is a permanent record OF ITS OWN RELEASE and
    // feeds the published GitHub release body from this same literal
    // (FACT: whats-new-feeds-github-release-notes), so editing it would have made
    // 2.4.6 claim it shipped a binding that did not exist until 2.4.7. Cloud review
    // caught the rewrite.
    //
    // A version-neutral phrase is the exit from that bind: it was true for 2.4.6,
    // it is true now, and it stays true through the next rebind, because the one
    // thing a reader must not be sent to is a stale chord. The MOVE is announced in
    // the 2.4.7 group above, which is the group entitled to describe it.
    //
    // **"puts your clipboard back" IS NOT QUALIFIED WITH "exactly as it was", AND
    // THAT IS DELIBERATE.** The restore is conditional, not guaranteed: when the
    // target never answers the synthetic Copy and the user copies something in
    // the same window, `settledChangeCountAfterCopy` settles on the USER'"'"'s write
    // and cannot tell whose it was, so `concluding` can restore the older payload
    // over it (SelectionAcquisition.swift). `SelectionAcquisition.swift`'"'"'s own
    // comment at the copy-answer guard says the release notes are expected to
    // STATE that window rather than promise it away, and
    // website/src/content/help/adding-a-word-from-your-selection.md already does.
    // This copy now says the same thing the help page says; where the app is
    // narrower than the note, the note is wrong.
    //
    // **AND IT NAMES THE LOST COPY, not only the wrong word.** The residue is
    // stated verbatim at `SelectionAcquisition.swift`'"'"'s known-limit block: a user
    // who copies inside this window, in an app that did not answer, "sees the
    // wrong word in the panel and loses that copy to the restore". An earlier
    // revision disclosed only the first half, which is the softer of the two and
    // the one that costs the user nothing.
    Entry(
      id: "quick-add",
      icon: "text.badge.plus",
      title: "Add a custom word to your dictionary with a click of a button",
      description:
        "Highlight a misheard word anywhere on macOS, press your Quick Add keybind, and save the right spelling without opening settings. A small panel ranks that spelling against the words you have already saved, so one Return usually finishes the job. It is also in the menu bar menu, which reads whatever you have highlighted at the moment you open it. Some apps will not tell us what you have selected, such as messaging apps built for iPad and some terminals. There, Quick Add copies your selection, reads it, and puts your clipboard back. Your clipboard history will show both, which we do not try to hide. There is a fraction of a second where a copy you make yourself can be read as the app answering. If that happens the panel shows the wrong word, and that copy of yours is lost when your clipboard is put back. A switch in Clipboard settings turns all of this off, and it turns itself off in common remote desktop and virtual machine apps. The keybind is yours to change in Keybinds settings.",
      version: "2.4.6"
    ),

    // #2376. Founder's own sentence, replacing a three sentence draft that named
    // the Level Rail, the two groups and the per-group memory. He cut all three:
    // "This all can be one sentence."
    Entry(
      id: "recording-pill-designs",
      icon: "waveform.badge.mic",
      title: "A new pill design for recording",
      description:
        "We have now added a new pill design for recording, and you can toggle between these options in the appearance section.",
      version: "2.4.6"
    ),

    // #2196. Founder's own sentence. The measured defect behind it is that 51
    // people in 90 days never once had a successful paste, but he cut the
    // number and the diagnosis, so neither is restated here.
    Entry(
      id: "onboarding-practice-dictation",
      icon: "graduationcap",
      title: "Try dictation during setup",
      description:
        "Improved the onboarding experience so that users can test dictation during the onboarding process.",
      version: "2.4.6"
    ),

    // #2436. Founder's own sentence. He dictated "light preview"; the feature is
    // named Live Preview everywhere in the app, so the name is written correctly.
    // The redesign's own follow up repairs (#2445) are omitted for the same reason
    // as Quick Add's: the page it repaired has never shipped.
    Entry(
      id: "live-preview-settings-decluttered",
      icon: "eye",
      title: "A less cluttered Live Preview settings screen",
      description:
        "Improved the Live Preview settings screen to be less cluttered.",
      version: "2.4.6"
    ),

    // #2447. 39 sites, one shared vocabulary in SettingsHover.swift. The count is
    // deliberately NOT in the copy: a published count of anything that changes
    // without touching this comment cannot stay correct.
    Entry(
      id: "settings-hover-states",
      icon: "cursorarrow.rays",
      title: "Settings respond as your pointer moves",
      description:
        "Rows, cards, the sidebar and the History list respond to your pointer across the settings window, so it is clearer what is a control and what is only text.",
      version: "2.4.6"
    ),

    // #1831. A REMOVAL, so it sits after the features and before the fixes.
    //
    // This entry exists because saying nothing about a removal is the worst
    // option: the user who deliberately turned this on will not file a bug, they
    // will notice the switch is gone and trust the app less.
    //
    // The numbers are the #1832 thinking-level run: 100 topic_shift cases from
    // type_b_parakeet, gemini-3.7-flash, arms low/medium/high, one judge. NOT the
    // 1,462-case sealed_v1 run, which compared MODELS at a fixed `low` and is
    // where 93.5% comes from. An earlier draft merged the two and cloud review
    // caught it. No dashes, per GR-NO-DASHES.
    Entry(
      id: "deep-reasoning-retired",
      icon: "slider.horizontal.3",
      title: "One less switch to think about",
      description:
        "The AI Polish page used to carry a Deep reasoning switch, which asked cloud models to think harder before polishing your text. We finally measured it, on the hundred hardest dictations we test with, using the Gemini model the app ships with. Thinking harder did not produce a difference we could tell apart from chance, and it made polishing take close to three times as long on the slower dictations. So the switch is gone. Every model now always uses the setting it was already using for virtually everyone, because it shipped off and stayed off for practically all of you. If you were one of the few who turned it on, polishing will finish noticeably sooner. Nothing else about polishing changes, and no other setting moves.",
      version: "2.4.6"
    ),

    // #2315 (stray period, leftover "dot", garbled "h slash slash"), #2297 (Return
    // in a Chromium address bar) and #2272 (trailing space). Three PRs, one thing
    // the user notices, so one entry.
    //
    // SCOPES ARE NARROW ON PURPOSE and each is a gate, not a generality. The
    // trailing-space skip requires a recognized browser AND a matching focused
    // element signature, measured against Safari, Chrome and Brave (#2272). The
    // Return fix is the Chromium address bar specifically; Safari was measured
    // unaffected and keeps the direct write (#2451). Do not widen either to
    // "browsers".
    Entry(
      id: "spoken-web-addresses",
      icon: "link",
      title: "Dictated web addresses come out ready to use",
      description:
        "Saying a web address out loud used to leave you something to fix by hand. A stray period at the end of a bare address is now dropped, while a real sentence period is kept. A leftover dot word sitting beside an address we already joined up is folded into the address. A garbled h slash slash from a half heard https is repaired before polish ever sees it. Dictating into the address bar of Safari, Chrome, Brave or Edge no longer adds a trailing space you have to delete. And in Chrome and Brave, pressing Return after dictating an address now goes there, which it did not before.",
      version: "2.4.6"
    ),

    // #2312 and #2298. Two places a saved word could swallow a domain ending:
    // the multi-word fuzzy pass and single-word custom-word correction. The
    // measured case is "international platforn.com" against a saved
    // "international platform", which corrected the spelling and deleted the
    // ".com" (PR #2406).
    Entry(
      id: "saved-words-keep-address-endings",
      icon: "textformat.abc",
      title: "Your saved words no longer eat the end of an address",
      description:
        "If you had saved a word or phrase that looked like the start of a web address, correcting it could swallow the ending, so a company name with dot com stuck on it came back as the company name alone. Both places that could happen are fixed, and the ending now survives the correction.",
      version: "2.4.6"
    ),

    // #2262. The four languages are the exact set the fix exempts, and the two
    // tokens are the colliding ones: "er" collides in all four, "um" in German.
    // Every other token and every other language is unchanged, which is why the
    // last sentence is a scope statement rather than a flourish.
    Entry(
      id: "filler-removal-respects-language",
      icon: "globe",
      title: "Real German, Dutch, Danish and Norwegian words are no longer deleted",
      description:
        "The step that strips out ums and uhs used an English list, and it ran whatever language you were dictating in. That deleted real, common words: er means he in German, there in Dutch, and is in Danish and Norwegian, and um is an ordinary German word too. Filler removal now reads the language you are dictating in and leaves those words alone. Every other word and every other language is unchanged.",
      version: "2.4.6"
    ),

    // #2319, #2110 and #2318. LAST, and the collective title is licensed by
    // whats-new-protocol.md RULE: whats-new-content-rules only because all four
    // conditions hold: it is last, every other entry here is specifically titled,
    // the title is written fresh for this release, and no member is something a
    // user goes looking for. `codex review` raises this as a P2 every time
    // because it reads the prohibition literally; adjudicate against those four
    // conditions and cite that row rather than re-asking the founder.
    Entry(
      id: "smaller-wins-2-4-6",
      icon: "wrench.and.screwdriver",
      title: "The smaller wins",
      description:
        "Delete, Cancel and Save stay visible in the custom word panel however many spellings you have saved against a word, and a long spelling wraps instead of pushing them off. Cancelling a model download you started yourself no longer stops the next automatic upgrade being offered. And if the speech engine was not ready when you finished speaking, your recording is kept and given another go rather than lost.",
      version: "2.4.6"
    ),

    // MARK: - v2.4.5
    //
    // Order is the hierarchy (whats-new-protocol.md RULE: whats-new-content-rules):
    // headline feature first, then supporting features, then fixes, then the
    // one collected entry. Founder read and edited every title in this group on
    // 2026-08-20; do not reorder without him.

    // #2087. Founder's title and body. "Are now recoverable" states a
    // CAPABILITY rather than promising we will do it, which is what keeps the
    // header true for the majority who never switch the feature on.
    Entry(
      id: "escape-recovery-cancelled-dictations",
      icon: "arrow.uturn.backward.circle",
      title: "Cancelled dictations are now recoverable!",
      description:
        "Pressing your cancel keybind used to discard your recording instantly. Turn on Escape Recovery, and your dictation is preserved instead. The app finishes transcribing and polishing, then displays a small pill offering an Undo button for three seconds, staying visible as long as your pointer rests on it. If you let it fade, the text waits in your History for 24 hours, where a Keep button makes it permanent. Only the text transcript is retained, never the audio. Escape Recovery is disabled by default. You can enable it in the Keybinds settings menu.",
      version: "2.4.5"
    ),

    // #2059, #2113, #2137, #2198. Deliberately positive per founder direction
    // 2026-08-20: lead with the ask being met, do not enumerate what the
    // feature declines to do. The closing sentence is the one he called out as
    // important — a lagging preview costs the user nothing, because the pasted
    // text is decoded from the whole recording after the stop.
    Entry(
      id: "live-preview-words-while-you-speak",
      icon: "eye",
      title: "You asked for this: see your words as you speak",
      description:
        "This is the one you have been asking for. The recording pill now shows your words as you speak them. The box starts compact and grows to five lines, then scrolls so the newest thing you said is always in view, and the pill has been rebuilt around it with a live meter, a cleaner header and the hands-free timer back where you can see it. Choose the engine that suits your Mac: Apple's is built into macOS 26 and needs no preview model, though some languages ask macOS for a language pack first, or take the universal one, a 217 MB download that runs on macOS 14 and later and covers far more languages. You pick your language on the Live Preview page, and you can switch the whole thing on or off whenever you like. Your finished text is as good as ever: when you stop, Parakeet or WhisperKit transcribes the whole recording from the very first word, then your custom words and polish run on top. So there is no need to let the preview catch up before you stop talking. Everything you said is already captured.",
      version: "2.4.5"
    ),

    // #2044. Scoped to Parakeet on the founder's correction: WhisperKit always
    // honoured the picker, so "works on both engines" would have read as though
    // both gained something. The promise is also held to what the mechanism
    // does — the filter partitions by SCRIPT, so it suppresses foreign
    // alphabets and cannot separate two languages that share one.
    Entry(
      id: "parakeet-language-selection",
      icon: "character.bubble",
      title: "Language selection now available on Parakeet",
      description:
        "If you dictate in a language other than English, telling the app which language you speak now actually does something on Parakeet, the engine most people dictate with. It could not before: Parakeet has no language detection and no way of being told, so it worked purely from the sounds. Setting your language narrows what it produces to your own alphabet, so a German dictation stops coming back with stray Greek or Cyrillic characters in it. It cannot separate languages that share an alphabet, so it will not tell German from Dutch. If you use WhisperKit you could already set this, and nothing changes for you.",
      version: "2.4.5"
    ),

    // #2051, #2054. Eight names read off the shipped source list. "Without
    // changing them" is load-bearing and true: the obvious read-only approach
    // was rejected during the build because it modified one app's files.
    Entry(
      id: "smart-import-five-more-apps",
      icon: "square.and.arrow.down",
      title: "Bring your words across from five more dictation apps",
      description:
        "Switching from another dictation app used to mean retyping your vocabulary one word at a time. EnviousWispr can now read custom words out of Vox, TypeWhisper, Spokenly, Juno and Handy, on top of FluidVoice, Superwhisper and Wispr Flow. Eight apps in all. It reads their files without changing them, and shows you every word it found before anything joins your library.",
      version: "2.4.5"
    ),

    // #2096, #2106, #2124. Figures read off the campaign record, not the issue
    // summary. The "fewer critical errors" result is deliberately ABSENT: the
    // record marks it suggestive rather than established, because the arms were
    // graded in separate runs and the gap sits inside that noise.
    Entry(
      id: "eg1-retrained-on-weakest-spots",
      icon: "sparkles",
      title: "EG-1 has been retrained on its two weakest spots",
      description:
        "We spent this cycle retraining our built-in AI cleanup on the two things it was worst at, and both moved a long way. When you announce a list out loud, EG-1 used to hand you one long line almost every time: in our testing it built a real list under 1% of the time, and it now does it 83% of the time. When you change your mind mid-sentence, saying something like \"send it to Marcus, sorry, to Priya\", it keeps what you meant and drops what you took back 78% of the time, up from 71%, which puts it level with the frontier cloud models we measure ourselves against. It is also around 14% faster than the version it replaces. Those figures come from our own testing, on cases the model never trained on. Nothing changes about how you dictate. If you already use EG-1 the new version updates itself in the background the next time you open the app, with dictation working normally throughout, and you can pause that download and pick it up later from AI Polish settings, which now also shows which version you are on.",
      version: "2.4.5"
    ),

    // #2111. "OpenAI's newer models" is deliberate scoping, not vagueness: the
    // measured arm was a newer model, and on the shipped older default the new
    // prompt does not improve things (#2112, open). A blanket "OpenAI got
    // better" would be untrue for part of the audience reading it.
    Entry(
      id: "cloud-polish-prompt-v7",
      icon: "cloud",
      title: "Cloud AI polish got a better set of instructions",
      description:
        "If you bring your own OpenAI, Claude or Gemini key, we rewrote the instructions we send along with your dictation, and it is the biggest gain we have measured on the cloud path. On our benchmark Claude went from 80% to 88%, OpenAI's newer models from 88% to 94%, and Gemini from 88% to 91%, with critical errors down by a third to a half across all three. Spoken lists moved furthest: on OpenAI, announcing a list out loud produced a real list 57% of the time before and 93% of the time now. New Gemini setups also start on 3.7 Flash, which scored highest of the three Gemini models we tested and costs about 29% less to run than the one it replaces. Nothing changes about how you dictate, and if you have already picked a model we leave your choice exactly as it is.",
      version: "2.4.5"
    ),

    // #2027, #1998. Founder retitled this on 2026-08-20; body unchanged.
    Entry(
      id: "ollama-model-recommendations-from-tests",
      icon: "checkmark.seal",
      title: "Revised Ollama recommendations",
      description:
        "Ollama model labels used to be based on model size, which did not show how well they cleaned up dictation. They now reflect our own cleanup tests and explain what went wrong. New Ollama setups now start with qwen2.5:3b, the best result among the local models we offer. There is also a new option, qwen3:0.6b, which earned a Recommended label from a download about a quarter the size, so a small download no longer means poor cleanup. Models that produced no acceptable result ask before downloading.",
      version: "2.4.5"
    ),

    // #2025. "Not one ever succeeded" is the measured production figure across
    // 2.4.0-2.4.4: 14 stall events on virtual transports, ZERO successful
    // takes. The closing sentence is the point of the entry — this is the only
    // note in the release that can reach somebody who already gave up on us.
    Entry(
      id: "virtual-microphone-silence-fixed",
      icon: "mic.badge.xmark",
      title: "If dictation was recording silence, that is fixed",
      description:
        "If your Mac's default microphone was a virtual one, the kind that Krisp, Loopback, BlackHole, an aggregate device or a meeting app installs, EnviousWispr took it at its word and recorded digital silence. Not quieter audio, nothing at all, every single time. Across the four releases we have data for, not one dictation on a device like that ever succeeded. The app now reads what the device actually is before binding to it, and picks a real microphone over one of these whenever you have one. If a virtual device is genuinely the only input on your Mac, it is still used, because refusing it would leave you with nothing to record with at all. If you tried EnviousWispr, got nothing back, and assumed it was broken: it was, and it is worth another go.",
      version: "2.4.5"
    ),

    // #2181, #2174, #2192, #2197, #2032, #2200, #2076, #1999, #2001, #2006.
    // A COLLECTED entry, permitted by whats-new-protocol.md
    // RULE: whats-new-content-rules only when it is LAST, every other entry is
    // specifically titled, and the title is written fresh. "Fixes you should
    // never notice" is spent on v2.4.4; this title is likewise now spent and
    // must NOT be reused. Its members are visible improvements rather than
    // invisible ones, so the title deliberately does not claim invisibility.
    Entry(
      id: "smaller-wins-2-4-5",
      icon: "wrench.and.screwdriver",
      title: "The smaller wins",
      description:
        "A handful of smaller improvements. The Shortcuts page is now called Keybinds, and everywhere that used to say \"hotkey\" now says \"keybind\", so one thing has one name. Live transcription is now called Faster Transcription, because changing when your text lands is what it actually does. Noisy rooms no longer eat the start of your sentence, though if you use auto-stop its timing will move in those rooms: usually stopping sooner, and on the half-second setting sometimes waiting longer or not stopping on its own at all. Pasting is around four times quicker, down from roughly 265 milliseconds to under 60 in most apps, because your dictation no longer waits on the clipboard handover before counting itself done. Dictating into a terminal no longer quietly gives up part way through a session, where the only cure used to be quitting and reopening the app. Recordings are no longer cut short as though nothing was heard, which could happen when a quiet opening ate the app's patience before you had really started. Dragging a pill no longer leaves a ghost copy of it stranded on screen. Changing your dictation keybind can no longer set a recording going by accident. A single modifier key now works as your cancel keybind, where before it would save and display and then quietly do nothing. And if you run EnviousWispr straight from your Downloads folder, its offer to move itself into Applications now actually works.",
      version: "2.4.5"
    ),

    // MARK: - v2.4.4

    Entry(
      id: "globe-key-dictation-hotkey",
      icon: "globe",
      title: "Use the Globe key, or Fn, as your dictation keybind",
      description:
        "You can now use the Globe key, marked Fn on many Macs, as your dictation keybind. Right Option stays exactly as it is unless you choose Globe. If macOS also opens emoji, switches your keyboard language, or starts its own dictation when you press it, go to System Settings, then Keyboard, then Press 🌐 key to, and choose Do Nothing.",
      version: "2.4.4"
    ),

    Entry(
      id: "ollama-cloud-models-appear-automatically",
      icon: "cloud",
      title: "Ollama Cloud models now appear automatically",
      description:
        "Ollama Cloud models used to appear in Manage Models only after you added them on that Mac. The full lineup now appears there automatically on every install and after every update. The button now says Add instead of Download because nothing is downloading, and cloud models can no longer be deleted. For 30 days after the August 5, 2026 check, the models available without a paid Ollama plan are listed first. After that the list returns to a neutral order.",
      version: "2.4.4"
    ),

    Entry(
      id: "ollama-cloud-supported-end-to-end",
      icon: "checkmark.icloud",
      title: "Ollama Cloud models are now properly supported end to end",
      description:
        "If you polish with an Ollama Cloud model, EnviousWispr used to treat it as a small model running on your Mac. It gave the model too little room to work, spent your cloud quota on warm-up calls it did not need, and when something failed it told you to start Ollama even though Ollama was already running. Cloud models are now recognised for what they are, and if you are signed out of Ollama the message says so. Models that run on your own Mac also get a prompt written for them, replacing one that was quietly working against itself on most dictations.",
      version: "2.4.4"
    ),

    Entry(
      id: "ollama-settings-stay-accurate",
      icon: "arrow.clockwise.circle",
      title: "Ollama settings and the model list now stay accurate",
      description:
        "The Ollama status in Settings could get stuck: still saying it was starting after it was ready, or still saying ready after you had quit Ollama. It now keeps itself current while you have the panel open. The model picker also showed two different models under one identical name, so there was no way to tell them apart. Each one is now labelled so you can.",
      version: "2.4.4"
    ),

    Entry(
      id: "continuation-casing-eleven-languages",
      icon: "character.book.closed",
      title: "Dictating into the middle of a sentence now works in eleven more languages",
      description:
        "When you type part of a sentence and dictate the rest, EnviousWispr matches the capitalisation you would have used yourself. Until now that only worked in English, so every other language got a capital letter dropped into the middle of your sentence. It now works in German, French, Italian, Spanish, Portuguese, Dutch, Danish, Swedish, Finnish, Russian and Turkish. Measured against real published writing, this went from right 7% of the time to right 94%. We also found several ways to make it more accurate everywhere, so it now works reliably in far more of the places you dictate.",
      version: "2.4.4"
    ),

    Entry(
      id: "fewer-transcription-errors",
      icon: "exclamationmark.bubble",
      title: "Fewer transcription errors",
      description:
        "A quick press with no dictation used to fire an error that had nothing to explain. No more. And a microphone that sent no audio at all now asks you to check your mic, instead of blaming transcription for something transcription never saw.",
      version: "2.4.4"
    ),

    Entry(
      id: "fixes-you-should-never-notice",
      icon: "checkmark.shield",
      title: "Fixes you should never notice",
      description:
        "Custom Words saves are now much more resilient to an app crash or a power cut. After an update, a leftover model file can no longer be mistaken for a good one. And the speech engine has picked up newer transcription repairs from upstream. All real, all invisible unless something goes wrong.",
      version: "2.4.4"
    ),

    // MARK: - v2.4.3

    Entry(
      id: "cursor-aware-capitalization",
      icon: "textformat",
      title: "Dictating after an incomplete sentence properly considers capitalization",
      description:
        "If you type part of a sentence and then dictate the rest, EnviousWispr now looks at the words already there before it writes. It matches the capitalization and spacing you would have used, so you no longer get a capital letter in the middle of your own sentence. If the dictation repeats a word you just typed, the duplicate is removed. This also works in your terminal when Claude Code, Codex or Gemini CLI is running.",
      version: "2.4.3"
    ),

    Entry(
      id: "spoken-punctuation-is-now-a-choice",
      icon: "text.quote",
      title: "Added a toggle to control spoken punctuation",
      description:
        "Saying \"comma\" or \"period\" used to always insert the punctuation mark, even when you meant the word. There is now a toggle for it under Speech Engine, in the Cleanup section. It is off by default, because EnviousWispr already adds punctuation for you. Turn it on if you prefer to dictate punctuation out loud, and the help icon beside it lists every word you can say.",
      version: "2.4.3"
    ),

    Entry(
      id: "parakeet-final-words",
      icon: "waveform.badge.checkmark",
      title: "Improved how Parakeet hears the last few words of your dictation",
      description:
        "Parakeet, the default speech engine, would sometimes add a word you never said at the very end of a dictation. \"I was able to\" could come back as \"I was able to do that.\" That no longer happens. Your dictation ends where you stopped speaking.",
      version: "2.4.3"
    ),

    Entry(
      id: "bluetooth-wake-grace",
      icon: "headphones",
      title: "Further improved Bluetooth performance",
      description:
        "Bluetooth microphones take a moment to start listening after you press, and EnviousWispr was giving up too early. A first press on AirPods or a headset could come back with nothing at all. It now waits for the connection to wake up, so you can press and start talking.",
      version: "2.4.3"
    ),

    Entry(
      id: "audio-error-reporting",
      icon: "exclamationmark.bubble",
      title: "Improved audio error reporting",
      description:
        "When your microphone sent nothing usable, EnviousWispr showed a generic error with a Try Again button that would fail the same way. In one case it said nothing at all. You now get a plain sentence asking you to check your microphone. And if macOS loses track of your default microphone, EnviousWispr finds another connected one and carries on.",
      version: "2.4.3"
    ),

    Entry(
      id: "help-icons-introduced",
      icon: "questionmark.circle",
      title: "Began introducing help icons within the application",
      description:
        "We've recognized there's a lot of nuance to how our software works. You might start noticing help icons next to some toggles so you can better understand the features and capabilities.",
      version: "2.4.3"
    ),

    Entry(
      id: "gemini-latest-models",
      icon: "cloud.bolt",
      title: "Updated Gemini API to support latest models",
      description:
        "Google changed how its newer Gemini models accept requests, and several models in the picker had stopped working for cloud polish. They all work now. The default Gemini model has also been updated, since Google retired the previous one.",
      version: "2.4.3"
    ),

    Entry(
      // **"Live transcription" here is CORRECT and must not be renamed.** #2155
      // renamed that setting to Faster Transcription, and every other mention in
      // the app moved with it. This one is a shipped release note describing
      // v2.4.3, when the setting WAS called Live transcription. Rewriting it
      // would make the historical record describe a name that did not exist at
      // the time — the same exclude-list discipline dated audits and changelog
      // rows get (workflow-process.md RULE: self-review-and-grep-before-codex).
      // A future sweep for the old name will find this line; leave it.
      id: "smaller-repairs-recording-settings",
      icon: "wrench.and.screwdriver",
      title: "A handful of smaller repairs across recording and settings",
      description:
        "With Live transcription switched on, the last words you said could go missing while the transcript still looked complete. Settings could say your speech engine was ready before it actually was, so recording would not start. Hands-free mode could get stuck, leaving your keybind doing nothing. Recovering a recording that was interrupted is more dependable. And the app runs more steadily on the newest Macs.",
      version: "2.4.3"
    ),

    // MARK: - v2.4.1

    Entry(
      id: "import-words-from-another-app",
      icon: "arrow.down.doc",
      title: "Bring your words over from another dictation app",
      description:
        "Switching no longer means retyping your vocabulary. Pick the app you used before and your words come across, including the misspellings you had it watch for. FluidVoice, Superwhisper and Wispr Flow are supported today, with more on the way, and only apps actually installed on your Mac are offered. Nothing on your disk is touched until you choose one, and nothing is added to your words until you review and approve it. On Macs where Apple Intelligence is available, EnviousWispr also suggests sound-alike spellings for your new words automatically, so dictation picks them up without a second pass by hand.",
      version: "2.4.1"
    ),
    Entry(
      id: "import-words-from-file-or-paste",
      icon: "square.and.arrow.down",
      title: "Import words from a file, or just paste a list",
      description:
        "Upload a words file or a plain text file, or paste a list straight in. Every route lands on the same review screen, so you see exactly what will be added, what is already yours, and what clashes, before anything changes. On Macs where Apple Intelligence is available, new words can also get automatic sound-alike suggestions.",
      version: "2.4.1"
    ),
    Entry(
      id: "export-words-backup",
      icon: "square.and.arrow.up",
      title: "Export your words to a backup you own",
      description:
        "Save your whole vocabulary to a file. Useful for a backup, for moving to a new Mac, or for sharing a set of words with someone else.",
      version: "2.4.1"
    ),
    Entry(
      id: "claude-cloud-polish-provider",
      icon: "sparkles",
      title: "Claude joins OpenAI and Gemini for cloud polish",
      description:
        "Bring your own Anthropic key and let Claude clean up your dictation, with ten models to choose from. As always, it is your key and your account, and the app tells you exactly what gets sent.",
      version: "2.4.1"
    ),
    Entry(
      id: "bulk-select-delete-words",
      icon: "checklist",
      title: "Select and delete many words at once",
      description:
        "Tidy up your list without deleting one word at a time. If you are about to remove a lot, EnviousWispr offers to export them first so nothing disappears by accident.",
      version: "2.4.1"
    ),
    Entry(
      id: "revamped-crash-recovery",
      icon: "lifepreserver",
      title: "Revamped crash recovery",
      description:
        "Our crash recovery system is smarter now. It actively tries to rescue a failed dictation wherever it can while the app is still running, not only after a crash. If the speech engine stops responding while you are still talking, EnviousWispr keeps the audio it already captured and transcribes it rather than losing the dictation.",
      version: "2.4.1"
    ),
    Entry(
      id: "cloud-polish-longer-dictations",
      icon: "text.alignleft",
      title: "Better cloud polishing for long dictations",
      description:
        "We reworked the output limits across all three cloud AI providers, so even a very long dictation has the room it needs to be polished in full.",
      version: "2.4.1"
    ),
    Entry(
      id: "two-copies-share-words-safely",
      icon: "square.on.square",
      title: "Fixed: a rare issue when the app was running twice",
      description:
        "If you happened to have two copies of EnviousWispr running at the same time, your custom words could be affected. That is now handled properly.",
      version: "2.4.1"
    ),

    // MARK: - v2.4.0

    Entry(
      id: "model-download-improvements",
      icon: "arrow.down.circle",
      title: "Download improvements",
      description:
        "We revamped how the speech and polish models download, and where they are stored on disk. Downloads are faster, resume on their own if your connection drops, and can be cancelled if they stall.",
      version: "2.4.0"
    ),
    Entry(
      id: "bluetooth-usb-audio-support",
      icon: "waveform.badge.mic",
      title: "Proper Bluetooth and USB audio support",
      description:
        "EnviousWispr now properly supports Bluetooth and USB microphones, including on Mac mini. We also rebuilt the entire infrastructure around our sound capture engine to be far more robust, so recording no longer fails quietly when a microphone misbehaves.",
      version: "2.4.0"
    ),
    Entry(
      id: "recording-sound-cues",
      icon: "speaker.wave.2",
      title: "Customizable sound cues",
      description:
        "Optional chimes when recording starts and stops. Twelve to choose from, soft to loud. Off by default.",
      version: "2.4.0"
    ),
    Entry(
      id: "recording-pill-position",
      icon: "rectangle.topthird.inset.filled",
      title: "Choose your recording pill location",
      description:
        "Move the recording pill to the top or bottom of your screen and it remembers.",
      version: "2.4.0"
    ),
    Entry(
      id: "larger-menu-bar-icon",
      icon: "menubar.arrow.up.rectangle",
      title: "Larger menu bar icon",
      description:
        "The menu bar icon is now larger and easier to spot.",
      version: "2.4.0"
    ),
    Entry(
      id: "open-source-licenses",
      icon: "doc.text",
      title: "Open Source Licenses",
      description:
        "A new screen in Settings so the open source licenses EnviousWispr is built on are always available to read in the app.",
      version: "2.4.0"
    ),
    Entry(
      id: "openai-model-support",
      icon: "sparkles",
      title: "All OpenAI models now properly supported",
      description:
        "OpenAI changed how its API calls work. We fixed them so their full library of models can be used for cloud polishing. This also includes smaller fixes, such as making sure you are notified if you forget to enter your API key.",
      version: "2.4.0"
    ),
    Entry(
      id: "recording-timer-reset",
      icon: "timer",
      title: "Timer bug addressed",
      description:
        "The timer no longer resets when you swap between screens.",
      version: "2.4.0"
    ),

    // MARK: - v2.3.2

    Entry(
      id: "chosen-microphone-recording-failure",
      icon: "mic.circle",
      title: "Fixed: recording could fail every time on a specific microphone",
      description:
        "If you picked a microphone by name instead of leaving it on Automatic, and that microphone was running at a sample rate other than the usual one, EnviousWispr could fail to record with the message \"XPC audio service is unreachable.\" It did not clear up on its own, and reinstalling or updating the app did not help, because the setting that caused it lives in macOS rather than in EnviousWispr. The app now reads the microphone's real settings before it starts listening, so recording works whatever rate your microphone is set to. If you have been stuck on this, updating is enough to fix it.",
      version: "2.3.2"
    ),

    // MARK: - v2.3.1

    Entry(
      id: "reliable-first-run-download",
      icon: "arrow.down.circle",
      title: "First-run setup downloads are far more reliable",
      description:
        "Setting up EnviousWispr downloads a speech model, and on some networks that download could stall and leave you stuck before you ever got to dictate. We rebuilt how the app fetches it: the download now resumes on its own if your connection drops, falls back to a backup source when needed, and can no longer hang forever. If setup gets interrupted, reopening the app picks up right where it left off instead of starting over.",
      version: "2.3.1"
    ),

    // MARK: - v2.3.0

    Entry(
      id: "eg1-native-polish",
      icon: "sparkles",
      title: "Meet EG-1, our new recommended polish engine",
      description:
        "EnviousWispr now ships its own AI polish model, trained specifically for dictation, and it is remarkably strong: a 94.7% pass rate across our 1,890-case benchmark, edging out the big cloud models. It shines exactly where built-in Apple Intelligence falls short: turning spoken lists into real lists, honoring your mid-sentence self-corrections, and breaking long dictations into clean paragraphs. It is fast, typically polishing a dictation in under a second, and completely offline: download it once and it runs entirely on your Mac, no account, no API key, no internet after setup. EG-1 is our recommended engine going forward.",
      version: "2.3.0"
    ),
    Entry(
      id: "whisperkit-engine-redesign",
      icon: "waveform.badge.mic",
      title: "The All Languages engine, redesigned",
      description:
        "We rebuilt the All Languages engine from the ground up to transcribe live while you speak as well as in one pass at the end of a recording. Your text now lands almost immediately when you stop, no matter how long you talked, first words come through quicker, and the redesign makes the engine more robust: fewer imagined phrases like a stray \"thank you\" during quiet moments, and no more text going missing or repeating in longer recordings. To stream live, pick a specific language in Settings; with Auto-detect on, the engine waits for the full recording so it can identify your language accurately.",
      version: "2.3.0"
    ),
    Entry(
      id: "settings-redesign",
      icon: "paintbrush",
      title: "Settings got a full visual refresh",
      description:
        "We updated the Settings page to be easier to read and navigate. Settings and History now share one polished, unified look, with roomier spacing, easier-to-read text, and a redesigned AI Polish tab where each engine has its own card with everything you need to set it up.",
      version: "2.3.0"
    ),
    Entry(
      id: "ollama-misconfig-fix",
      icon: "checkmark.seal",
      title: "Smoother behavior when Ollama polish is not set up right",
      description:
        "If Ollama polish is selected but not properly set up, say the model is missing or Ollama is not running, the app no longer misbehaves. It tells you clearly what is wrong and delivers your unpolished text right away.",
      version: "2.3.0"
    ),
    Entry(
      id: "ordinal-numbers-fix",
      icon: "textformat.123",
      title: "Smarter built-in number handling",
      description:
        "We improved the always-on, non-AI part of the pipeline that formats spoken numbers. Phrases like \"two hundredth anniversary\" and \"third-largest city\" now come out exactly right instead of turning into odd digit mixes.",
      version: "2.3.0"
    ),

    // MARK: - v2.2.1

    Entry(
      id: "tail-clip-recovery",
      icon: "waveform.badge.checkmark",
      title: "Long dictations keep every last word",
      description:
        "Fixed a long-standing bug where the end of a longer dictation could go missing if you paused mid-sentence near the finish. The speech engine now catches and recovers those moments, so your closing words always land.",
      version: "2.2.1"
    ),
    Entry(
      id: "cloud-polish-facelift",
      icon: "cloud.bolt",
      title: "Cloud AI polish got a facelift",
      description:
        "If you bring your own OpenAI or Gemini key, polish just got a major upgrade. We rewrote the prompt from the ground up and benchmarked it across 1,890 real dictation cases: pass rates jumped from about 70% to about 92%. You'll notice the difference most in paragraph breaks when you change topics, spoken lists becoming real lists, cleaner handling of mid-sentence self-corrections, grammar fixes, and emoji staying exactly where you put them.",
      version: "2.2.1"
    ),

    // MARK: - v2.2.0

    Entry(
      id: "dark-mode",
      icon: "circle.lefthalf.filled",
      title: "Dark mode has arrived",
      description:
        "EnviousWispr now has a dark mode. Match your system automatically, or pick light or dark yourself in Settings. Easier on the eyes for late-night dictation.",
      version: "2.2.0"
    ),
    Entry(
      id: "hour-long-recordings",
      icon: "clock",
      title: "Record for up to an hour at a time",
      description:
        "You can now record for up to a full hour in one go. As you near the limit you get a gentle heads-up, and recording stops cleanly on its own so you never lose what you said.",
      version: "2.2.0"
    ),
    Entry(
      id: "sharper-on-device-polish",
      icon: "wand.and.stars",
      title: "Sharper on-device polish",
      description:
        "The built-in, fully on-device polish got a real tune-up. It cleans up filler and phrasing more reliably, keeps the natural way you start a sentence, and leaves your wording alone when it should.",
      version: "2.2.0"
    ),
    Entry(
      id: "emoji-stay-put",
      icon: "face.smiling",
      title: "Your emoji stay put",
      description:
        "Dictate an emoji and it now stays exactly where you placed it after polish runs. No more emoji going missing or landing in the wrong spot.",
      version: "2.2.0"
    ),
    Entry(
      id: "clearer-polish-failure-reasons",
      icon: "exclamationmark.bubble",
      title: "Clearer reasons when polish can't finish",
      description:
        "If cloud or on-device AI polish ever cannot finish, EnviousWispr now tells you specifically what happened and what to do, instead of a vague notice. Either way, your clean transcription is always delivered.",
      version: "2.2.0"
    ),
    Entry(
      id: "crash-recovery",
      icon: "arrow.clockwise.circle",
      title: "Your words survive an unexpected quit",
      description:
        "If the app ever closes in the middle of a dictation, your recording is no longer lost. When you reopen EnviousWispr it quietly picks up where it left off and finishes turning your words into text.",
      version: "2.2.0"
    ),
    Entry(
      id: "ap-style-numbers",
      icon: "textformat.123",
      title: "Numbers written the way you would write them",
      description:
        "Numbers now come out the way you would actually type them: small ones spelled out, larger ones as digits, following the same style most newsrooms use. That means less cleanup for you.",
      version: "2.2.0"
    ),
    Entry(
      id: "no-clipped-last-words",
      icon: "waveform",
      title: "No more clipped last words",
      description:
        "We fixed a case where a quick, energetic word or two at the very end of a dictation could get trimmed off. Your full sentence now makes it through.",
      version: "2.2.0"
    ),
    Entry(
      id: "paste-never-waits-on-history",
      icon: "checkmark.circle",
      title: "Pasting never waits on saving",
      description:
        "Even if saving a dictation to your History runs into a snag, your words still land where you are typing. Delivery no longer waits on the archive.",
      version: "2.2.0"
    ),
    Entry(
      id: "voiceover-and-keyboard",
      icon: "accessibility",
      title: "Built for VoiceOver and keyboard navigation",
      description:
        "EnviousWispr now reads cleanly with VoiceOver and is fully operable from the keyboard. Its keybind recorders, buttons, and update prompts announce themselves clearly and respond to keyboard control.",
      version: "2.2.0"
    ),
    Entry(
      id: "clearer-polish-on-older-macs",
      icon: "sparkles",
      title: "Clearer polish on older Macs",
      description:
        "On Macs that cannot run Apple's on-device polish, EnviousWispr no longer shows a confusing \"polish failed\" note. It simply hands you your clean transcription, and onboarding now explains your polish options up front.",
      version: "2.2.0"
    ),
    Entry(
      id: "words-stay-out-of-diagnostics",
      icon: "lock.shield",
      title: "Your words stay out of diagnostics",
      description:
        "We added another layer to make sure your dictated words can never end up in crash reports or diagnostics. What you say stays yours.",
      version: "2.2.0"
    ),
    Entry(
      id: "open-source-and-verifiable",
      icon: "chevron.left.forwardslash.chevron.right",
      title: "Open source, and easy to verify",
      description:
        "EnviousWispr is open source under the GPLv3 license, and every download now points you straight to the full source. You can see exactly what the app does.",
      version: "2.2.0"
    ),

    // MARK: - v2.1.4

    Entry(
      id: "paste-works-in-word-excel-pages",
      icon: "doc.richtext",
      title: "Pasting now lands in Word, Excel, and more",
      description:
        "We fixed an issue where in some apps (Word, Excel, Pages, Numbers, OneNote, Sublime Text, Firefox) your dictation would say \"Copied\" but never actually paste. Your words now land in the document like everywhere else.",
      version: "2.1.4"
    ),
    Entry(
      id: "small-ui-tweaks",
      icon: "sparkles",
      title: "Small UI tweaks for a cleaner experience",
      description:
        "A tidier sidebar status card, History columns that stay readable in small windows, more reliable update delivery, and an AI badge that only appears when AI actually ran.",
      version: "2.1.4"
    ),

    // MARK: - v2.1.3

    Entry(
      id: "import-names-from-contacts",
      icon: "person.crop.circle.badge.plus",
      title: "Bring in the names of people you know",
      description:
        "One tap on \"Import from Contacts\" adds the people in your address book to your custom words, so a coworker's or friend's hard-to-spell name comes out right the first time. Everything stays on your Mac. Your contacts are never uploaded. EnviousWispr also quietly learns the common ways each name gets misheard, so it catches those too.",
      version: "2.1.3"
    ),
    Entry(
      id: "vocabulary-packs",
      icon: "books.vertical",
      title: "Vocabulary packs for brands and jargon",
      description:
        "Turn on a pack and EnviousWispr recognizes those words and capitalizes them the way they're meant to be written (AngularJS, Nivea, Acosta). Each pack has a searchable list, so you can see every word it covers and the spoken variants it catches.",
      version: "2.1.3"
    ),
    Entry(
      id: "no-swallowed-press-after-idle",
      icon: "clock.arrow.circlepath",
      title: "No more swallowed first press after a break",
      description:
        "If you left the app idle for a while, your next recording could get eaten while it flashed a \"warming up\" notice, even though it was basically ready. It now quietly re-wakes in a fraction of a second and captures your words, including the very first one.",
      version: "2.1.3"
    ),
    Entry(
      id: "simpler-settings-performance",
      icon: "slider.horizontal.3",
      title: "One less Settings tab to hunt through",
      description:
        "The \"Performance\" tab held just one control: how long to keep the engine loaded between recordings. It now sits at the bottom of the Transcription screen, right where it belongs, so Settings has one less place to look.",
      version: "2.1.3"
    ),

    // MARK: - v2.1.2

    Entry(
      id: "automatic-update-checks",
      icon: "sparkles",
      title: "EnviousWispr keeps itself current",
      description:
        "The app now looks for new versions on its own: when you open it, when you come back to it, and quietly in the background. So a waiting improvement finds you instead of you having to go looking. There's also a clear \"Check for Updates\" control in Settings if you ever want to look right now.",
      version: "2.1.2"
    ),
    Entry(
      id: "soft-and-distant-speech-captured",
      icon: "waveform",
      title: "Soft and distant speech no longer gets dropped",
      description:
        "If you spoke quietly, whispered, or sat back from your mic, EnviousWispr would sometimes capture nothing at all. It now hears those faint and far-away words and writes them down, including a soft first word that used to get clipped off the start.",
      version: "2.1.2"
    ),
    Entry(
      id: "no-false-warming-up-notice",
      icon: "bolt.badge.checkmark",
      title: "No more false \"warming up\" notice",
      description:
        "Tapping record again right after a quick tap or a \"changed my mind\" cancel could flash the \"warming up\" notice as if the app were starting cold, even though it was already warm and ready. That stray notice is gone: a warm app just records.",
      version: "2.1.2"
    ),
    Entry(
      id: "removed-recording-environment-picker",
      icon: "slider.horizontal.3",
      title: "Removed a setting that promised something it didn't do",
      description:
        "The \"Recording Environment\" choice (Quiet, Normal, Noisy) sounded like it changed how well the app hears you in different surroundings. It never did that. We removed it so Settings only shows controls that actually do what they say.",
      version: "2.1.2"
    ),

    // MARK: - v2.1.1

    Entry(
      id: "speak-naturally-see-it-written",
      icon: "textformat.123",
      title: "Speak it naturally, see it written",
      description:
        "EnviousWispr now formats what you dictate the way you actually mean it, automatically: phone numbers, money, percentages, years, dates, times, ordinals, decimals, number ranges, emails, and web addresses. Say \"five five five, one two three, four five six seven\" and you get 555-123-4567; \"eighty million dollars\" becomes $80 million; \"nineteen eighty seven\" becomes 1987. It even works when AI polish is turned off.",
      version: "2.1.1"
    ),
    Entry(
      id: "more-reliable-updates",
      icon: "arrow.triangle.2.circlepath",
      title: "More reliable updates",
      description:
        "We improved how EnviousWispr installs new versions, so updates land cleanly instead of getting stuck partway. And if an update ever has trouble, the copy you already have keeps working.",
      version: "2.1.1"
    ),

    // MARK: - v2.1.0

    Entry(
      id: "polish-keeps-your-words",
      icon: "checkmark.shield",
      title: "Polish keeps your words, not your commands",
      description:
        "Dictate something that sounds like an instruction, like \"draft a Slack to Matt about the launch\", and on-device polish used to sometimes go write that message instead of cleaning up what you said. It now recognizes the difference and keeps your actual words.",
      version: "2.1.0"
    ),
    Entry(
      id: "honest-warm-up-then-instant",
      icon: "gauge.with.dots.needle.33percent",
      title: "An honest warm-up, then instant presses",
      description:
        "Right after launch the speech engine takes a moment to warm up. You now see a clear indicator while that happens, instead of a start that looks frozen. Once it is warm, every press begins instantly with no flicker.",
      version: "2.1.0"
    ),
    Entry(
      id: "whisperkit-on-gpu",
      icon: "bolt",
      title: "Faster WhisperKit transcription",
      description:
        "We moved the WhisperKit speech engine from your Mac's Neural Engine onto its GPU. In our testing that is the faster path for WhisperKit, so transcription warms up and finishes quicker.",
      version: "2.1.0"
    ),
    Entry(
      id: "steadier-under-the-hood-2-1",
      icon: "wrench.and.screwdriver",
      title: "A steadier app under the hood",
      description:
        "We finished a major rebuild of how EnviousWispr is assembled and packaged. You won't see it directly, but it makes the app sturdier and lets us ship improvements to you faster and more safely.",
      version: "2.1.0"
    ),

    // MARK: - v2.0.3

    Entry(
      id: "spoken-emoji",
      icon: "face.smiling",
      title: "Speak an emoji",
      description:
        "Say the emoji's name followed by the word \"emoji\" while you dictate, like \"smiley face emoji\" or \"thumbs up emoji\", and EnviousWispr drops the glyph right in.",
      version: "2.0.3"
    ),
    Entry(
      id: "smart-language-detection",
      icon: "globe",
      title: "Smarter language detection",
      description:
        "On the Multi-Language speech engine, EnviousWispr now notices when you keep dictating in the same non-English language and offers to lock it in. A fixed language makes transcription both faster and more accurate.",
      version: "2.0.3"
    ),
    Entry(
      id: "newer-ai-polish-models",
      icon: "sparkles",
      title: "Newer AI Polish models",
      description:
        "AI Polish now works with the latest models. We recommend Gemini 3.5 Flash, or OpenAI 5.4 mini or nano, for the best balance of speed and quality.",
      version: "2.0.3"
    ),
    Entry(
      id: "steadier-under-the-hood",
      icon: "wrench.and.screwdriver",
      title: "A steadier app under the hood",
      description:
        "We continued a major rebuild of how the app manages itself internally. You won't see it directly, but it makes EnviousWispr more stable and quicker for us to improve.",
      version: "2.0.3"
    ),

    // MARK: - v2.0.2

    Entry(
      id: "right-option-push-to-talk",
      icon: "keyboard",
      title: "One key to talk",
      description:
        "Push-to-talk now defaults to a single tap of Right Option. Faster to reach than a two-key combo, and easier to remember. You can still remap it in Settings.",
      version: "2.0.2"
    ),
    Entry(
      id: "ai-polish-keys-in-keychain",
      icon: "lock.shield",
      title: "AI Polish keys live in your keychain",
      description:
        "Your API keys for AI Polish are now stored in your Mac's keychain, the same secure place your other passwords live. Existing keys were moved over automatically.",
      version: "2.0.2"
    ),
    Entry(
      id: "cleaner-audio-settings",
      icon: "slider.horizontal.3",
      title: "Cleaner audio settings",
      description:
        "Removed the noise suppression toggle. It wasn't doing what its name suggested, and a quieter settings panel is one less thing to wonder about.",
      version: "2.0.2"
    ),
    Entry(
      id: "update-banner-stays-put",
      icon: "arrow.down.circle",
      title: "Update reminder stays put",
      description:
        "When a new version is ready, the in-app banner now stays visible until you install. No more dismissing it and forgetting it was there.",
      version: "2.0.2"
    ),

    // MARK: - v2.0.1

    Entry(
      id: "better-error-logging",
      icon: "doc.text.magnifyingglass",
      title: "Better error logging",
      description:
        "Improved our error logging so we can spot issues and enhance your experience faster.",
      version: "2.0.1"
    ),

    // MARK: - v2.0.0

    Entry(
      id: "welcome-to-2-0",
      icon: "sparkles",
      title: "Welcome to EnviousWispr 2.0",
      description:
        "EnviousWispr 2.0 is about trust. Better text on the first try, sharper memory for your words, and fewer moments where you have to step in.",
      version: "2.0.0"
    ),
    Entry(
      id: "your-words-has-a-real-home",
      icon: "books.vertical",
      title: "\"Your Words\" has a real home now",
      description:
        "Learning, Vocab Packs, and Custom Terms each have their own section in Settings. Easier to see what EnviousWispr remembers, what you added yourself, and where to tune it.",
      version: "2.0.0"
    ),
    Entry(
      id: "afm-dual-mode-polish",
      icon: "wand.and.stars",
      title: "Apple Intelligence keeps your voice and your precision",
      description:
        "On-device polish keeps your voice and your precision. Casual notes keep your tone. Code, jargon, and careful business writing keep their precision. Six months of tuning underpins this.",
      version: "2.0.0"
    ),
    Entry(
      id: "custom-terms-survive-on-device-polish",
      icon: "tag.circle",
      title: "Your custom terms now survive on-device polish",
      description:
        "Words you teach EnviousWispr now carry through to Apple Intelligence polish, not just cloud polish. Product names, client names, and domain terms are far less likely to get cleaned into the wrong thing.",
      version: "2.0.0"
    ),
    Entry(
      id: "less-fiddling-better-polish",
      icon: "slider.horizontal.3",
      title: "Less fiddling, better polished text",
      description:
        "Formal, Standard, and Friendly are gone. They rarely changed the result and could quietly bypass smart routing on Apple Intelligence. There is now one quality-tuned default that delivers more consistently.",
      version: "2.0.0"
    ),
    Entry(
      id: "pick-polish-model-faster",
      icon: "list.bullet.rectangle",
      title: "Pick the right polish model faster",
      description:
        "Polish models are now grouped by provider with a short note on what each one is good at. Less hunting, better choices.",
      version: "2.0.0"
    ),
    Entry(
      id: "smarter-new-word-suggestions",
      icon: "quote.bubble",
      title: "Adding a new word is smarter now",
      description:
        "When you add a custom term, EnviousWispr suggests likely spellings and pronunciations to catch. Repetitive or low-quality suggestions are filtered out more aggressively.",
      version: "2.0.0"
    ),
    Entry(
      id: "cleaner-transcription-before-polish",
      icon: "waveform",
      title: "Cleaner transcription before polish",
      description:
        "The speech engine is now faster and steadier, especially on longer recordings. Fewer odd substitutions and cleaner raw text before polish even runs.",
      version: "2.0.0"
    ),
    Entry(
      id: "no-more-phantom-thank-you",
      icon: "speaker.slash",
      title: "No more phantom \"Thank you\"",
      description:
        "Silent endings used to occasionally produce a fake \"Thank you.\" That hallucination is now suppressed at the source.",
      version: "2.0.0"
    ),
    Entry(
      id: "first-word-stays",
      icon: "text.cursor",
      title: "Your first word stays in the transcript",
      description:
        "The opening word of a recording could sometimes disappear. Fixed. Dictation now starts where you start.",
      version: "2.0.0"
    ),
    Entry(
      id: "auto-language-actually-works",
      icon: "globe",
      title: "Auto language detection actually works",
      description:
        "Leave language on Auto and EnviousWispr will detect what you spoke instead of assuming English. Short clips also decide faster, so quick commands feel snappier.",
      version: "2.0.0"
    ),
    Entry(
      id: "stuck-model-loads-recover-sooner",
      icon: "arrow.clockwise.circle",
      title: "Stuck model loads recover sooner",
      description:
        "If a speech model gets wedged while loading, EnviousWispr now notices earlier and recovers without the long wait. Slow but healthy loads are left alone.",
      version: "2.0.0"
    ),
    Entry(
      id: "custom-words-fast-at-scale",
      icon: "speedometer",
      title: "Custom Words stays fast at scale",
      description:
        "Even very large custom-word lists now stay responsive during polish. Long replacements that used to get dropped now apply correctly, and a failed save no longer throws away what you typed.",
      version: "2.0.0"
    ),
    Entry(
      id: "auto-paste-clear-help",
      icon: "hand.raised",
      title: "Clear help when auto-paste needs access",
      description:
        "If Accessibility permission is missing, EnviousWispr now tells you exactly why paste could not happen and gives you a quick path to fix it. No more silent fallback to the clipboard.",
      version: "2.0.0"
    ),
    Entry(
      id: "update-when-ready",
      icon: "arrow.down.circle",
      title: "Update when you are ready",
      description:
        "New versions show up as a quiet in-app banner instead of an interrupting popup. You stay in flow, then update on your schedule.",
      version: "2.0.0"
    ),
    Entry(
      id: "stronger-privacy-by-default",
      icon: "lock.shield",
      title: "Stronger privacy, by default",
      description:
        "Cloud polish now opts out of training storage where supported. Crash reports scrub sensitive details before they leave your Mac. Stored files have tighter permissions. Gemini request logging is off. The Privacy section explains what each cloud provider keeps.",
      version: "2.0.0"
    ),

    // MARK: - v1.9.4

    Entry(
      id: "smoother-model-switching",
      icon: "arrow.triangle.swap",
      title: "Smoother model switching",
      description:
        "Switching between local AI polish models now frees up the previous model cleanly, so your Mac stays responsive and recordings keep working.",
      version: "1.9.4"
    ),
    Entry(
      id: "more-reliable-recordings",
      icon: "waveform.badge.checkmark",
      title: "More reliable recordings",
      description:
        "Fewer silent failures. The audio helper now recovers cleanly from a rare crash class, and the microphone bounces back better from bad states after long idle periods or audio interruptions.",
      version: "1.9.4"
    ),
    Entry(
      id: "ollama-download-progress",
      icon: "arrow.down.circle",
      title: "Ollama downloads show progress and can be cancelled",
      description:
        "The Manage Models row now shows a live progress bar while an Ollama model downloads, plus a Cancel button. No more wondering whether the download is stuck or how big it is.",
      version: "1.9.4"
    ),
    Entry(
      id: "faster-polish-after-pause",
      icon: "bolt.horizontal",
      title: "Faster first polish after a pause",
      description:
        "Your first dictation after a quiet stretch now gets polished faster. The pre-warm probe talks to the LLM the same way a real polish does, so the first real call doesn't pay a cold-start tax.",
      version: "1.9.4"
    ),
    Entry(
      id: "paste-chromium-electron",
      icon: "doc.on.clipboard",
      title: "Paste works in more apps",
      description:
        "Dictating into Chrome, Slack, Discord, VS Code, and other Electron-based apps now pastes cleanly even when the focused text field isn't fully reported. Previously the text would sometimes sit on the clipboard instead of landing in place.",
      version: "1.9.4"
    ),
    Entry(
      id: "gemma-3-nano",
      icon: "cpu",
      title: "Gemma 3 Nano joins the Ollama lineup",
      description:
        "Google's 4B Gemma 3 Nano is now available in the Ollama model picker. A tight on-device option for AI polish when you want speed and privacy and don't need a large model.",
      version: "1.9.4"
    ),

    // MARK: - v1.9.3

    Entry(
      id: "gemma4-polish-fixed",
      icon: "checkmark.seal",
      title: "Gemma 4 polish works again",
      description:
        "Local AI polish with Gemma 4 was quietly falling back to the raw transcript on every dictation. It now produces cleaned-up output reliably. Fillers are removed, punctuation is added, and lists are formatted, all running offline on your Mac.",
      version: "1.9.3"
    ),
    Entry(
      id: "thinking-models-supported",
      icon: "brain",
      title: "Better support for reasoning models",
      description:
        "Thinking models like Gemma 4, Qwen 3, QwQ, DeepSeek R1, and gpt-oss now have enough room to finish reasoning and still produce a clean polished answer. Smaller local models still run on the tight budget that keeps them fast and reliable.",
      version: "1.9.3"
    ),

    // MARK: - v1.9.2

    Entry(
      id: "multilingual-auto-detect",
      icon: "globe",
      title: "Dictate in 99+ languages",
      description:
        "EnviousWispr now auto-detects the language you are speaking and transcribes accordingly. German, Japanese, Arabic, Tamil, Mandarin and 95 others work out of the box with no setting change needed.",
      version: "1.9.2"
    ),
    Entry(
      id: "apple-intelligence-multilingual",
      icon: "sparkles",
      title: "Apple Intelligence polish stays in your language",
      description:
        "AI polish with Apple Intelligence now preserves the language you spoke in. German stays German, Korean stays Korean. Languages Apple Intelligence cannot handle are quietly skipped so you always get your raw transcript instead of a silent failure.",
      version: "1.9.2"
    ),
    Entry(
      id: "whisperkit-full-capture",
      icon: "text.badge.checkmark",
      title: "WhisperKit captures every word",
      description:
        "Fixed an issue where the last few words of a dictation could be silently dropped when using WhisperKit. Every word now reaches your clipboard.",
      version: "1.9.2"
    ),
    Entry(
      id: "ollama-long-dictation",
      icon: "timer",
      title: "Ollama handles long dictations",
      description:
        "Local AI polish with large models like Gemma 4 no longer times out on longer recordings. Timeout budgets now adapt to your provider.",
      version: "1.9.2"
    ),

    // MARK: - v1.9.1

    Entry(
      id: "whats-new-tab",
      icon: "sparkle.magnifyingglass",
      title: "What's New tab",
      description:
        "See what changed after every update, right here in Settings. The sidebar icon glows rainbow when there are unread notes.",
      version: "1.9.1"
    ),
    Entry(
      id: "smarter-paste-detection",
      icon: "doc.on.clipboard",
      title: "Smarter paste detection",
      description:
        "Transcribed text now pastes correctly into Slack, Discord, and other Electron apps that were previously missed.",
      version: "1.9.1"
    ),
    Entry(
      id: "clipboard-fallback-overlay",
      icon: "rectangle.on.rectangle",
      title: "Clipboard fallback overlay",
      description:
        "When no text field is selected, your transcription is copied to the clipboard and a notification tells you to press Cmd+V.",
      version: "1.9.1"
    ),

    // MARK: - v1.9.0

    Entry(
      id: "context-aware-prompts",
      icon: "brain.head.profile",
      title: "Context-aware prompts",
      description:
        "Each AI provider now gets prompts optimized for its strengths, producing better polish results.",
      version: "1.9.0"
    ),
    Entry(
      id: "apple-intelligence-guardrails",
      icon: "sparkles",
      title: "Apple Intelligence guardrails",
      description:
        "AI polish no longer over-edits your text or answers questions instead of polishing them. Five protective rules keep your words intact.",
      version: "1.9.0"
    ),
    Entry(
      id: "repolish-from-history",
      icon: "arrow.clockwise",
      title: "Re-polish from History",
      description:
        "The Enhance button on existing transcripts now works correctly for all speech engine types.",
      version: "1.9.0"
    ),
    Entry(
      id: "auto-discover-models",
      icon: "server.rack",
      title: "Auto-discover models",
      description:
        "New Ollama models appear automatically once downloaded. No more hardcoded lists.",
      version: "1.9.0"
    ),
    Entry(
      id: "warmup-indicator",
      icon: "gauge.with.dots.needle.33percent",
      title: "Warm-up indicator",
      description:
        "See when your Ollama model is loading into GPU memory with a live status spinner.",
      version: "1.9.0"
    ),
    Entry(
      id: "native-ollama-api",
      icon: "bolt.horizontal",
      title: "Native API",
      description:
        "Switched to Ollama's native API for better compatibility with reasoning models like Gemma 4.",
      version: "1.9.0"
    ),
    Entry(
      id: "instant-first-press",
      icon: "hare",
      title: "Instant first press",
      description:
        "Eliminated the delay on your very first recording. The speech engine warms up at launch.",
      version: "1.9.0"
    ),
    Entry(
      id: "no-phantom-text",
      icon: "waveform.slash",
      title: "No more phantom text",
      description:
        "Fixed the #1 reported issue: holding the record button in silence no longer produces hallucinated words.",
      version: "1.9.0"
    ),
    Entry(
      id: "whispered-speech",
      icon: "ear",
      title: "Whispered speech captured",
      description:
        "Improved whispered-speech detection. Very quiet or clipped recordings may still be misheard.",
      version: "1.9.0"
    ),
    Entry(
      id: "paste-back-fix",
      icon: "doc.on.clipboard",
      title: "Paste-back fix",
      description:
        "Fixed a macOS 14+ issue where transcribed text sometimes failed to paste into the target app.",
      version: "1.9.0"
    ),
    Entry(
      id: "configurable-engine-timeout",
      icon: "timer",
      title: "Configurable engine timeout",
      description:
        "Choose how long to keep the microphone warm between recordings: 10s, 30s, 60s, or always.",
      version: "1.9.0"
    ),
    Entry(
      id: "better-error-messages",
      icon: "exclamationmark.bubble",
      title: "Better error messages",
      description:
        "Clearer notifications when something goes wrong, with distinct warnings for partial vs. complete failures.",
      version: "1.9.0"
    ),
  ]

}
