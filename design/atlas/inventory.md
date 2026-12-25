# Screen Atlas Inventory

One section per picture in `atlas.json`, named by its id (`## <id>`); the pictures are `pictures/<id>-light.png` and `pictures/<id>-dark.png`. Exact on-screen wording is quoted. Read `README.md` first. Written from the pictures and the Settings Map; refresh a section when its picture changes.

# Settings pages

Each picture is the whole page, top to bottom, at the 820pt window (a 578pt page area, without the sidebar; see `hand-window-dictation` for the frame). Built by `SettingsMapRenderingTests` fixtures with isolated stores, so sample data is fixed. Searchable names come from the Settings Map (`reference/settings-map.json`).

Light pictures show Sunlit: a still lavender and peach sunlight picture behind the page, with frosted cards over it (`SunlitBackdrop.swift`, DESIGN.md "Approved parts"). Dark pictures keep the solid dark page and cards.

## page-aiPolish-egOne
**AI Polish > EG-1 on this Mac.** Turns AI Polish on and picks the polish model. In this picture EG-1 runs on this Mac and you pick its size.
- **Top to bottom:** Enable AI Polish row, MODEL ("Changes apply to the next recording") with the EG-1 summary card, "CHOOSE AN EG-1 MODEL" ("This Mac · 64 GB memory") with three size cards, "Unload polish model after" row below the size cards, and WHY USE EG-1 help text.
- **Controls:** Enable AI Polish: switch (on). Size cards: EG-1 ("Best quality", pill "Best for this Mac", selected), EG-1 Mini ("Balanced speed and quality"), EG-1 Micro ("Smallest and fastest"), each "Not downloaded" at the bottom left. This fixture has no exam numbers or memory figure, so the cards show no number rows, memory bar or key. Unload polish model after: dropdown (`SettingsMenuPicker`, set to "Never").
- **Buttons:** Change (outlined, up/down chevrons), Download (filled, on EG-1), Download (outlined, on EG-1 Mini and EG-1 Micro), each at the card's bottom right. An installed card shows a More button (ellipsis) there instead, with Refresh (card in use only) and Remove.
- **Parts:** BrandedSection, BrandedToggleStyle, SettingsRow, SettingsMenuPicker, SettingsInfoButton, SettingsHelpText (AIPolishProviderPicker, EGOneSizeCard, PolishSectionHeading, PolishSectionCard).
- **Fixture state:** EG-1 chosen with a "Recommended" badge, "Not installed", no size downloaded.

## page-aiPolish-off
**AI Polish > not set up.** The AI Polish page with polish switched off.
- **Top to bottom:** the Enable AI Polish card ("Fixes grammar, punctuation and formatting") alone.
- **Controls:** Enable AI Polish: switch (off).
- **Buttons:** none.
- **Parts:** BrandedSection, BrandedToggleStyle, SettingsRow.
- **Fixture state:** AI Polish off, so the model sections are hidden.

## page-aiPolish-openAI-savedKey
**AI Polish > OpenAI with a saved key.** AI Polish set to the OpenAI cloud model, with an API key already saved.
- **Top to bottom:** Enable AI Polish row, MODEL ("Changes apply to the next recording") with the OpenAI "Cloud" summary card, "OPENAI · only for this model" card with two choice cards (ChatGPT plan, API key) and the OpenAI API Key row, then a second card with Model and Faster polish rows, and WHY USE OPENAI help text (Longer recordings, lists and code; Picking the right model; Missing models?).
- **Controls:** Enable AI Polish: switch (on). Sign-in choice cards: ChatGPT plan ("Use your Plus or Pro plan."), API key ("Use your own OpenAI API key.", selected). OpenAI API Key: secure field (dots) with eye toggle. Model: dropdown ("Refresh to load your models", disabled) ("Your key is saved. Refresh to see the models you can use."). Faster polish: switch (off), "This model has no fast mode."
- **Buttons:** Change (outlined, chevrons), Save (filled, disabled), Clear (destructive), Refresh models (filled, refresh icon), links "Get your free API key at platform.openai.com" and "OpenAI rate limits by tier".
- **Parts:** BrandedSection, BrandedToggleStyle, SettingsSectionHeading, SettingsSummaryCard, SettingsRow, SettingsRowIcon, .settingsFieldChrome, .settingsButton, SettingsDropdownField, AIPolishProviderPicker, SettingsHelpText, SettingsHelpArticleLink.
- **Fixture state:** saved key, status "Not checked", models not loaded yet.

## page-appSettings-appearance
**App Settings > Appearance.** Sets the app's theme, interface language, Dock icon and menu bar update alert.
- **Top to bottom:** two-row tab strip (Appearance, Permissions / Privacy, Recordings, Licenses; Appearance selected), APPEARANCE, UPDATES.
- **Controls:** Theme: choice bar (System, Light, Dark; System selected). App language: dropdown (`SettingsMenuPicker`) "System default". Show app in Dock: switch (on). Update alert in menu bar: switch (on). Install updates automatically: switch (off).
- **Buttons:** none besides the ? help buttons.
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedSegmentedPicker, SettingsMenuPicker, BrandedToggleStyle.

## page-appSettings-licenses
**App Settings > Licenses.** Shows the app's open source license and third-party notices.
- **Top to bottom:** tab strip (Licenses selected), ABOUT.
- **Controls:** rows "EnviousWispr · GPLv3" ("Open source under the GNU GPL version 3.") and "Third-Party Notices" ("Licenses for the tools EnviousWispr uses.").
- **Buttons:** View license (outlined), View notices (outlined).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton.

## page-appSettings-licenseReader
**App Settings > Licenses > View license.** The license text in a reader: bold title "GPL-3.0 License", the full license in monospaced text in a scrolling area, and an outlined "Done" button with rounded corners at the bottom right. `LicenseDocumentReader` (`Views/Settings/LicenseDocumentReader.swift`).

## page-appSettings-noticesReader
**App Settings > Licenses > View notices.** The same reader with the title "Third-Party Notices" and the notices text (component name, version, license, source, then the license text). `LicenseDocumentReader`.

## page-appSettings-permissions
**App Settings > Permissions.** Shows whether the app may use the microphone and Accessibility.
- **Top to bottom:** tab strip (Permissions selected), PERMISSIONS.
- **Controls:** Microphone ("Needed to record your voice.") and Accessibility ("Needed to paste text into other apps."), each with a green "Allowed" badge with rounded corners.
- **Buttons:** none besides the ? help buttons.
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton.
- **Fixture state:** both permissions allowed.

## page-appSettings-privacy
**App Settings > Privacy.** Controls usage metrics and crash reports and explains what is collected.
- **Top to bottom:** tab strip (Privacy selected), PRIVACY.
- **Controls:** Share usage metrics: switch (on). Send crash reports: switch (on). What we collect: text row ("Never your audio, text, history, snippets, dictionary or API keys. Only feedback you send and, with usage metrics on, some Settings searches.").
- **Buttons:** See details (quiet, with outward arrow).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedToggleStyle.

## page-diagnostics
**Diagnostics.** Developer tools (Debug builds only): debug switches, log files, system logging and benchmarks.
- **Top to bottom:** DEBUG MODE, PILL PREVIEW, LOG FILES, OSLOG, PERFORMANCE.
- **Controls:** Enable debug mode: switch (off). Use tuned on-device adapter (PoC): switch (on). Pill review mode: switch (off). Log path text. "Model status:" with value "Unloaded". Rows have no icons and no ? buttons.
- **Buttons:** outlined Settings buttons (`EnviousButtonLabel` + `.settingsButton`): Open Log Directory, Copy Log Path, Open Console.app, Run ASR Benchmark, Run Pipeline Benchmark; Clear Logs (destructive outlined Settings button).
- **Parts:** BrandedSection, BrandedRow, BrandedToggleStyle, .settingsButton.
- **Fixture state:** adapter note says "EW_AFM_ADAPTER_PATH not set".

## page-dictation-chimes
**Dictation > Chimes.** Turns recording chimes on and picks which chime plays.
- The tab strip sits above the Recording chimes switch, which names the saved sound even when chimes are off.
- The tab strip is two rows (Engine, Microphone, Live Preview, Recording Pill / Chimes, Clipboard). The Recording chimes row says "Plays Whisper Tick when recording starts and stops."
- CHOOSE A SOUND (with a help button) has one list card whose header reads "Selected Whisper Tick" beside one waveform. The list uses one column at the default width and two in wide windows. A check marks Whisper Tick as selected. Footer: "Play a sound to hear both cues. Select its name to save it."
- Each of the twelve rows has a play button to hear both cues and a separate button to select the sound. During dictation, the play buttons are disabled and the reason appears above the list.
- Both the switch and the sound list have help buttons. The page uses SettingsTabStrip, SettingsSectionHeading, SettingsRow, SettingsInfoButton, BrandedToggleStyle, RecordingChimeGrid and RecordingChimeWaveform.

## page-dictation-clipboard
**Dictation > Clipboard.** Sets how dictation uses and restores the clipboard.
- **Top to bottom:** tab strip (Clipboard selected), CLIPBOARD ("Changes apply to the next recording"), QUICK ADD.
- **Controls:** Paste dictations automatically: switch (on). Auto-copy to clipboard: switch (on). Restore clipboard after paste: switch (on). Hide dictations from clipboard manager apps: switch (off). Remote desktop paste: dropdown (`SettingsMenuPicker`, set to "Off (copy only)"). Smart insertion: switch (on). Use what's on screen: switch (on), with "Apps to skip" under it ("Password boxes and password apps are always skipped."). Read selections through the clipboard: switch (on).
- **Buttons:** Add app (outlined, plus sign, on Apps to skip).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedToggleStyle, SettingsMenuPicker.

## page-dictation-engine
**Dictation > Engine.** Picks the speech model and sets the spoken language and text cleanup options.
- **Top to bottom:** two-row tab strip (Engine selected), SPEECH MODEL ("Changes apply to the next recording") with the "Parakeet v3" summary card ("Fastest", green "In use"), PARAKEET V3 (bolt icon), APPLIES TO ALL MODELS.
- **Controls:** Spoken language: button "English". Faster Transcription: switch (off). Stop recording on silence: off. Remove filler words: on. Spoken emoji: on. Spoken punctuation: off. Casual mode: off. Unload model after: dropdown (`SettingsMenuPicker`) "Never".
- **Buttons:** Change (outlined, model card), English (outlined, opens the language list).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, SettingsSummaryCard, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, SettingsMenuPicker, BrandedToggleStyle, .settingsButton.

## page-dictation-livePreview
**Dictation > Live Preview.** Shows words on screen while you speak and picks the preview engine and languages.
- **Top to bottom:** two-row tab strip (Live Preview selected), LIVE PREVIEW ("Runs on this Mac. Nothing you say is sent anywhere.") with Show words while you speak and Spoken language rows, PREVIEW ENGINE with two engine cards, then a footer line "Languages 1 of 2 on this Mac".
- **Controls:** Show words while you speak: switch (on) with green "Ready" status. Spoken language: dropdown "English / you picked this" ("Applies to dictation and Live Preview."). Engine cards: Apple (selected, check mark; Requires "macOS 26+", Model "Built-in", Languages "Apple packs"; "Available") and Universal (Requires "macOS 14+", Model "270 MB", Languages "Included"; "This version of EnviousWispr cannot run that preview engine.").
- **Buttons:** Compare engines (link, outward arrow), Install new languages (link).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedToggleStyle, SettingsSummaryCard.
- **Fixture state:** Universal engine unavailable in this build.

## page-dictation-microphone
**Dictation > Microphone.** Picks the microphone and sets what media does and how long the mic stays ready. Bluetooth has its own section below the input controls.
- **Top to bottom:** two-row tab strip (Microphone selected), INPUT & BEHAVIOR (with mic icon, "Changes apply to the next recording"), BLUETOOTH (with radio waves icon).
- **Controls:** Input device: dropdown "Choose a microphone / Auto". Media during dictation: choice bar (Continue, Lower, Mute, Pause; Continue selected). Microphone readiness: choice bar (Off, 10 sec, 30 sec, 60 sec, Always; 30 sec selected), "A ready microphone starts your next recording instantly." Warn when the microphone is silent: switch (on), "Shows a notice on the pill when no sound arrives. The warning does not stop your recording." (#4841).
- **Bluetooth controls** include Fast Bluetooth Mode (off and disabled in the fixture, "Choose a compatible headset for both input and output in macOS.") and Show Bluetooth tips (on, "Show the Bluetooth reminder once per launch.").
- **Buttons:** Learn more below the two Bluetooth switches (quiet, chevron). The guide contains the explanation only.
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedSegmentedPicker, BrandedToggleStyle.

## page-dictation-pill
**Dictation > Recording Pill.** Sets where the floating recording pill sits and what it shows.
- **Top to bottom:** two-row tab strip (Recording Pill selected), RECORDING PILL.
- **Controls:** Position on screen: choice bar (Top, Bottom; Top selected). Style: three picture cards, Capsule ("A compact pill with the rainbow mark and a timer. Turns Live Preview off."), Level Rail ("A slim rail that follows your volume. Turns Live Preview off."), Reading Well ("Shows words as you speak. Turns Live Preview on."; selected with check mark).
- **Buttons:** Configure Live Preview (link).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedSegmentedPicker.

## page-dictionary-contacts
**Dictionary > Contacts.** Imports the names of people you know so dictation spells them right.
- **Top to bottom:** one card with Import from Contacts (title, line, Import button) and Keep in sync on launch below a divider.
- **Controls:** Keep in sync on launch: switch (off), "Check for new contacts each time EnviousWispr starts. Off by default."
- **Buttons:** Import (outlined). After an import is chosen, a confirm sheet lists the names (not pictured).
- **Parts:** BrandedToggleStyle, settingsButton.
- **Fixture state:** only the tab content is shown, on the page colour, without the tab strip. With Enable Dictionary off, one paused notice with a Turn on button (outlined) sits above the card (not pictured).

## page-dictionary-help
**Dictionary > Help.** A guided tour of three ways to teach words, then common questions, then a short Quick Add section (#5268).
- **Top to bottom:** the tour card "Teach EnviousWispr your words" with "1 of 3", a strip of three ways (It learns by itself, Add a word yourself, Add from any app), a picture of a Mac screen (way 1: a Notes window "Standup", "Monday 9:41", with the Dock), three numbered step captions (1 Dictate as usual, 2 Fix the wrong word, 3 It remembers) and a footer. Then QUESTIONS: a filter bar (All, Self-learning, Adding words, General) over 9 question rows, all closed. Then QUICK ADD: ADD A WORD FROM ANY APP: three step tiles (1 Highlight a word, 2 Trigger Quick Add, 3 Choose and save), the Keyboard shortcut card ("^⇧ W. Change it under Keybinds."), the Menu bar card and Watch how.
- **Controls:** the way strip (selects a way), the question filter (`BrandedSegmentedPicker`), each question row opens and closes its answer. The picture plays one pass of about 5 seconds only while it is on screen, then rests on its last frame; with Reduce Motion it shows only the last frame. The photo test shows the first frame of way 1.
- **Buttons:** Open Self-Learning (quiet; way 2 shows Open Your Words, way 3 Change the shortcut), Play again (quiet), Back (quiet; hidden on way 1), Next (filled; Start over on way 3), Keybinds (link, inside the keyboard shortcut card), Watch how (quiet; opens way 3, plays it and scrolls to the tour).
- **Parts:** DictionaryHelpTour, HelpQuestionRow, BrandedSection, BrandedSegmentedPicker; the tour picture uses the setup film's parts (FilmMacScreen, FilmWindow, FilmKeyCap, FilmRecordingPill, FilmLearnedPill).
- **Fixture state:** only the tab content is shown, on the page colour. Help never shows the paused notice.

## page-dictionary-selfLearning
**Dictionary > Self-Learning.** Turns learning new words from your corrections, and applying them, on or off.
- **Top to bottom:** Self-Learning Dictionary heading, one card with Learn new words and Fix words it learned on one line each (title, "?", status word such as Ready, Off, Paused, Not ready or Not available, switch) and, while the app remembers something, a Learning memory row with an "N blocked" button. The picture shows no learning memory, so that row is absent.
- **Controls:** Independent learning and fixing switches. Learn more sits inside the Learn new words "?", and informational reasons inside each switch's "?"; a state you must act on adds one line with its button.
- **Buttons:** "N blocked" (opens the Blocked words window: search, Remove with Undo, Forget all with a confirm; not pictured) and any action needed to restore availability.
- **Parts:** SettingsInfoButton, SettingsHelpArticleLink, BrandedToggleStyle, settingsButton.
- **Fixture state:** only the tab content is shown, on the page colour. With Enable Dictionary off, one paused notice with a Turn on button (outlined) sits above the card (not pictured).

## page-dictionary-vocabularyPacks
**Dictionary > Vocabulary Packs.** Turns on ready-made word lists for a field.
- **Top to bottom:** VOCABULARY PACKS (with icon) and intro line ("Ready-made word lists for a field..."), five pack cards.
- **Controls:** pack cards with switch (all off): Tech (76 fixes), Medical (87 fixes), Legal (32 fixes), Brands (106 fixes), Names (90 fixes), each with example words ("e.g. ...").
- **Buttons:** View words (outlined) on each card.
- **Parts:** SettingsSectionHeading, BrandedToggleStyle.
- **Fixture state:** only the tab content is shown, on the page colour. With Enable Dictionary off, one paused notice with a Turn on button (outlined) sits above the cards (not pictured).

## page-dictionary-yourWords-withWords
**Dictionary > Your Words (with words).** Lists, searches and edits the words you added to the dictionary.
- **Top to bottom:** the tab strip (Your Words selected, Vocabulary Packs, Self-Learning, Contacts, Help), fixed while the tab content scrolls. Below: "Import words from another app" card, then one card: the Enable Dictionary row (title, "?", switch; no grey line), the shared library toolbar (`LibraryToolbar`: search, Import, Export, Add word), category filter buttons with "13 words" at the row's right end, the column header (Word, Category, Mass edit) and the word table.
- **Controls:** Enable Dictionary: switch (on), with no grey line under its name. With it off, a paused notice sits above the card, with no button: the switch is in the card. Search field "Search words" (via `LibraryToolbar`). With Mass edit on (not pictured), rows show tick boxes and the column header ends in Select All, Delete N… (destructive) and Cancel (quiet). Category filter buttons (`EnviousButtonFace.roundedRectangle`): All categories (selected), General, Person, Brand, Acronym, Domain, Auto-learned. Word table rows (word, category). From a 640pt content width a "Fixes when you say" column appears between Category and Edit with each word's misheard forms; the 578pt picture is narrower, so it is absent.
- **Buttons:** Import (outlined rounded-rect), Export (outlined rounded-rect), Add word (filled rounded-rect), all medium, as on Snippets; Mass edit (outlined) in the column header, Edit (outlined) per row, Import (outlined) and Dismiss (quiet) on the import card.
- **Parts:** SettingsRow, SettingsInfoButton, SettingsTabStrip, BrandedToggleStyle, WrappingHStack, .settingsFieldChrome, .settingsButton.
- **Fixture state:** 13 sample words (API, ChatGPT, Claude, CLI, EG-1, Envious, Envious Labs, EnviousWispr, GitHub, iOS, macOS, OpenAI, VS Code).

## page-keybinds
**Keybinds.** Sets the recording mode and the keyboard shortcuts.
- **Top to bottom:** RECORDING (Recording mode, Start / stop recording, Record without AI Polish, Record and translate, Cancel recording, Escape Recovery), SHORTCUTS (Add selected word to Dictionary, Paste last dictation, Copy last dictation).
- **Controls:** Recording mode: choice bar (Push to Talk, Toggle; Push to Talk selected). Shortcut fields: Start / stop recording ("Right ⌥"), Record without AI Polish ("Not set"), Record and translate (no key field: no cloud model is chosen in AI Polish), Cancel recording ("Escape"), Add selected word to Dictionary ("^⇧ W"), Paste last dictation ("^⌘ V"), Copy last dictation ("^⌘ C"). Record and translate shows, in the key field's place and at its width, only an info notice "To turn this on, choose a cloud model in AI Polish." whose "AI Polish" is an inline link to the AI Polish page (#5374). With a cloud model chosen (not pictured) it shows its key field and, under it, "Translate into English" with a Change button, and no notice. Escape Recovery: switch (on).
- **Buttons:** Change (quiet, inside each assigned shortcut field), Set (quiet, inside unset optional shortcut field), Change (quiet, after "Translate into <language>" on Record and translate; shown only with a cloud model).
- **Parts:** SettingsSectionHeading, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedSegmentedPicker, BrandedToggleStyle, InsetNotice.

## page-meetings-callApps
**EnviousMeet > Call Apps.** Chooses which call apps EnviousMeet watches for calls.
- **Top to bottom:** two-row tab strip (General, Transcription, Summaries, Call Apps / Note Apps, Permissions; Call Apps selected), Notice calls in card, footnote "EnviousMeet checks for calls on your Mac and never sends this anywhere."
- **Controls:** Notice calls in: list of apps with switches (all on): Zoom, Microsoft Teams, FaceTime, Slack, Meetings in a browser.
- **Buttons:** none besides the ? help button.
- **Parts:** SettingsTabStrip, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedToggleStyle.

## page-meetings-general
**EnviousMeet > General.** Sets what happens when a call starts and how meetings are recorded.
- **Top to bottom:** two-row tab strip (General, Transcription, Summaries, Call Apps / Note Apps, Permissions; General selected), settings card, two note lines (audio kept until you delete it; start and stop from the menu bar), recording laws notice, footer text.
- **Controls:** When a call starts: choice bar (Off, Ask, Start by itself; Ask selected). Record only my voice: switch (off). Turn off dictation during meetings: switch (off). Leave my voice out when I'm muted: switch (on). Name meetings from my calendar: switch (off).
- **Buttons:** Change in Recordings (link), Show recordings (link).
- **Parts:** SettingsTabStrip, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedSegmentedPicker, BrandedToggleStyle, InsetNotice.

## page-meetings-models
**EnviousMeet > Transcription.** Picks the engines and languages for meeting Live Preview, transcripts and speaker labels.
- **Top to bottom:** two-row tab strip (Transcription selected), DURING THE CALL ("Live words only, not the saved transcript") with Live Preview and Live Preview language rows, AFTER THE CALL ("Changes apply to new meetings") with the transcript engine card and Transcript language row, WHO SAID WHAT with Speaker labels.
- **Controls:** Live Preview: status "Checking". Live Preview language: "Choose a language" ("Choose a Live Preview engine first."). Transcript engine card: "Parakeet v3" ("Fastest", green "In use"). Transcript language: "Automatic". Speaker labels: "Needs a download" ("One download of 199.1 MB.").
- **Buttons:** Change (outlined, on Live Preview), Change (outlined, disabled, on Live Preview language), Change (outlined, on the transcript engine), Change (outlined, on Transcript language), Download (filled rounded-rect `.settingsButton`, on Speaker labels).
- **Parts:** SettingsTabStrip, SettingsSectionHeading, EngineCard, SettingsSummaryCard, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedToggleStyle, .settingsButton.
- **Fixture state:** Live Preview "Checking", no Live Preview engine chosen, Parakeet v3 in use, Speaker labels ("Needs a download") not downloaded.

## page-meetings-permissions
**EnviousMeet > Permissions.** Shows and fixes the permissions EnviousMeet needs.
- **Top to bottom:** two-row tab strip (Permissions selected), one permissions card.
- **Controls:** the same row shape as App Settings > Permissions (#5470): name, "Needed to ..." line, and on the right the green Allowed badge or one button. Microphone ("Needed to record your voice in meetings."), Call sound ("Needed to record the other people on a call."), Calendar ("Needed to name meetings after your calendar events."), Accessibility ("Needed to notice when a call starts.").
- **Buttons:** Request Access (microphone, call sound, calendar) and Open System Settings (Accessibility), outlined Settings buttons; broken rows add the App Settings line under the purpose line ("Call sound access denied", "Calendar access denied").
- **Parts:** SettingsTabStrip, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, .settingsButton, PermissionAllowedBadge.
- **Fixture state:** Accessibility not allowed, Calendar not asked.

## page-meetings-summaries
**EnviousMeet > Summaries.** Turns meeting summaries on and picks the engine that writes them.
- **Top to bottom:** two-row tab strip (Summaries selected), Write a summary card, "No summary engine chosen" card, ABOUT YOU card.
- **Controls:** Write a summary when a meeting ends: switch (on), "Needs a summary engine below before summaries can start." "No summary engine chosen": "Choose an engine when you are ready. Meetings are not summarized until then." Your name: text field ("Alex Rivera"). Role or company: text field (placeholder "Optional, e.g. Product Lead at Acme").
- **Buttons:** Choose model (outlined, on the summary engine card).
- **Parts:** SettingsTabStrip, BrandedSection, SettingsRow, SettingsRowIcon, SettingsInfoButton, BrandedToggleStyle.
- **Fixture state:** "No summary engine chosen", engine chooser closed.

## page-snippets
**Snippets.** Saves text you paste often and inserts it when you say a keyword and trigger.
- **Top to bottom:** "Switching from another dictation app?" card, "Paste the text you type over and over, by voice" card with Keyword row, YOUR SNIPPETS ("6 snippets") with the shared library toolbar (`LibraryToolbar`) and list.
- **Controls:** Keyword: field "backslash". Search snippets: field. Snippet list rows with "Example" tag and chevron: my email, my phone, my address, my calendar, my signature, my intro.
- **Buttons:** Import (outlined rounded-rect), Export (outlined rounded-rect), Add snippet (filled rounded-rect), Dismiss (quiet) on the switching card.
- **Parts:** BrandedSection, SettingsSectionHeading, SettingsInfoButton, .settingsFieldChrome, .settingsButton, WrappingHStack.
- **Fixture state:** six example snippets.

## page-transcribeFile
**Transcribe a File.** Turns an audio or video file into a cleaned transcript. Four steps: Choose a file, Set up, Working, Done.
- **Top to bottom:** step bar (1 Choose a file, 2 Set up, 3 Working, 4 Done; the first selected), dashed drop panel with floating paper sheets, privacy band "Secure. Private. Local.", "What you get back" with three slim feature cards ("AI-Polished Text", "Speaker Labels", "Export SRT"). On a wide page they are three big cards side by side with a moving picture each.
- **Controls:** the whole drop panel is one button and also takes a dropped file. Under its button: "or drop an audio or video file here" and the file types as quiet text (m4a, mp3, wav, aiff, caf, flac, mp4, mov).
- **Buttons:** Choose a file (filled, `.hero` size, drawn inside the panel).
- **Parts:** `TranscribeFileStartPanel`, `TranscribeFileFloatingSheets`, `TranscribeFileFeatureCards`, `TranscribeFileFillLayout`.
- **Motion:** the sheets and the cards move in soft loops. They are still in this picture, under Reduce Motion and while the window cannot be seen.
- **Fixture state:** empty, no file chosen.
- **Later steps:** Set up and Done are hand photos: `hand-transcribeFile-setup`, `hand-transcribeFile-done`, and `hand-transcribeFile-done-video` for a video.

# Recording pill

The pill floats over other apps while you dictate. Three designs exist; the user picks one in Dictation > Recording Pill, where they are named Capsule, Level Rail and Reading Well (code names `.classic`, `.levelRail`, `.readingWell`). Swift: `RecordingOverlayView` (`App/Overlay/Views/RecordingOverlayView.swift`), chrome `OverlayCapsuleBackground`. Fixture for every pill picture: level 0.4, 2:07 elapsed. Only Reading Well can show words (`RecordingPillDesign.canHoldWords`).

## pill-classic-rest
**Capsule, recording.** Slim dark capsule (34 pt tall, centred in the 185pt frame): the full rainbow lips logo on the left (in the app the bars roll right to left with your voice and always settle back to the logo), then the clock in monospaced white. A thin light edge with a faint top highlight, no rainbow line (#5354 Tune-up). The picture shows the lips at rest.

## pill-classic-locked
**Capsule, locked (hands-free).** The same capsule with a small purple lock after the clock. The lips keep their size.

## pill-classic-notice
**Capsule, with a notice.** The notice sits in its own rounded dark bubble 4 pt from the capsule (below it when the pill is at the top of the screen, above it at the bottom), as wide as the capsule. The capsule itself does not change. Sample: "Secure Input is on, so some keyboard features are paused".

## pill-classic-silent
**Capsule, silent microphone (5 s).** The lips turn grey and still; the bubble below reads "We’re not hearing anything from your microphone." with a crossed-out microphone mark.

## pill-classic-silentStrong
**Capsule, silent microphone (15 s).** Same bubble; the text, the mark and a thin edge turn amber (`stWarning`): "Your microphone isn’t sending sound. Stop and check it in Settings."

## pill-classic-silentBottom
**Capsule at the bottom of the screen, silent microphone (15 s).** The bubble opens above the capsule, so the capsule stays on the screen edge.

## pill-readingWell-rest
**Reading Well, recording.** A 400pt rounded panel: clock on the left, a dotted rainbow level rail, "LISTENING" on the right. Light panel in light mode, dark in dark mode.

## pill-readingWell-locked
**Reading Well, locked (hands-free).** Same panel; "LISTENING" is replaced by a grey "HANDS-FREE" chip with a dot.

## pill-readingWell-words
**Reading Well, with words.** The panel grows downward and shows the words as you speak, in regular text under the clock row. Sample: "Let's move the design review to Thursday afternoon and invite the whole team."

## pill-readingWell-waiting
**Reading Well, words on, none yet.** The panel before the first words arrive.

## pill-readingWell-notice
**Reading Well, with a notice.** The notice is a strip inside the panel, under a hairline below the clock row.

## pill-readingWell-silent
**Reading Well, silent microphone (5 s).** The strip shows the crossed-out microphone mark and "We’re not hearing anything from your microphone."

## pill-readingWell-silentStrong
**Reading Well, silent microphone (15 s).** The strip takes a soft amber tint (`stWarningSoft`) with an amber mark; the text is dark in light mode (founder decision 2026-11-22) and amber in dark mode.

## pill-readingWell-silentBottom
**Reading Well at the bottom of the screen, silent microphone (15 s).** The strip stays inside the panel; the panel grows upward from the screen edge.

## pill-levelRail-rest
**Level Rail, recording.** A wide dark capsule: clock on the left, a dotted rainbow level rail with a purple end mark, no lips.

## pill-levelRail-locked
**Level Rail, locked.** Adds a quiet "Hands-free" tag on the right.

## pill-levelRail-notice
**Level Rail, with a notice.** The notice sits in its own rounded dark bubble 4 pt from the rail, capped at 210 pt so it reads as a bubble, not a second pill.

## pill-levelRail-silent
**Level Rail, silent microphone (5 s).** The level dots lie flat; the bubble reads "We’re not hearing anything from your microphone."

## pill-levelRail-silentStrong
**Level Rail, silent microphone (15 s).** The bubble's text, mark and a thin edge turn amber.

## pill-levelRail-silentBottom
**Level Rail at the bottom of the screen, silent microphone (15 s).** The bubble opens above the rail.

# Pill notices

Short messages that take the pill's place after or around a recording. Built from the app's own catalog (`PillCatalog`, `App/Overlay/PillCatalog.swift`), so size and wording are what users see. Leaf views live in `App/Overlay/Views/`. Other reasons reuse one of these looks with different words (`DictationNarrator` owns the sentences).

## notice-processing-transcribing
**Transcribing.** Dark capsule, spinning rainbow wheel, "Transcribing...". `PolishingOverlayView`.

## notice-processing-polishing
**Polishing.** Same look, "Polishing...". Shown while AI Polish runs.

## notice-clipboard-fallback
**Copied to clipboard.** Rainbow wheel, "Copied. Press ⌘V to paste". Shown when the text could not be pasted.

## notice-accessibility-toast
**Accessibility needed.** Orange shield icon, "Auto-paste needs Accessibility", orange "Grant" button. `AccessibilityToastView`.

## notice-warning-polish-failed
**Warning.** Orange warning triangle, "Pasted without AI polish." `NotificationOverlayView` (warning style).

## notice-error-capture
**Error.** Red x circle, "Audio capture error. Try again." `NotificationOverlayView` (error style).

## notice-advisory-zero-signal
**Advisory.** Muted microphone icon and a three-line explanation ("Audio isn't capturing. Your lid may be closed, ..."). `NotificationOverlayView` (multiline).

## notice-interruption-device-removed
**Interrupted.** Red lips and orange "Microphone disconnected." on the dark capsule with a red edge. In the app the lips and edge pulse; the picture is the still Reduce Motion frame. `DistressCapsuleBackground`.

## notice-caching-model
**Preparing a model.** Rainbow wheel, "Getting dictation ready…", subtitle "Parakeet is warming up". `ColdStartNoticeView` (spinner).

## notice-engine-ready
**Engine ready.** Green check, "Ready, press to dictate" (the app writes it with a dash). `ColdStartNoticeView` (ready).

## notice-recovering
**Recovering last recording.** Grey spinner, "Recovering your last recording...", subtitle "Anything saved lands in History", "Discard" button. `RecoveryNoticeView`.

## notice-recovery-succeeded
**Recovery succeeded.** Green check, "Recovered your last recording", subtitle "Saved to History".

## notice-bluetooth
**Bluetooth microphone.** A tall card (light in light mode, dark in dark mode): title "Bluetooth mic detected", three tips with round icons, a filled purple "Got it" button and an "Adjust settings" link, close X top right, rainbow line on the bottom edge.

## notice-escape-recovery
**Escape Recovery.** "Dictation cancelled" with an "Undo" capsule button and a short countdown line along the bottom left. `EscapeRecoveryPillFace`.

## notice-import-status
**Import status.** Arrows icon, "Importing your words now. Check progress on the Dictionary page." `ImportStatusOverlayView`.

## notice-correction-learned
**Word learned.** A pill with a round book icon, the word “Tuist” in bold over the small line "Added to dictionary", a filled "Undo" capsule button and a quiet round × button, with the rainbow countdown line along the bottom (drawn 40 percent of the way in this picture). × closes the pill and keeps the word. Stays 12 seconds, and waits while the pointer rests on it. `CorrectionLearnedPillFace` (`CorrectionLearnedPillView.swift`).

## notice-correction-learned-removed
**Word removed.** The result after Undo on an added word: one line, "“Tuist” removed", on the same pill with the book icon. No Undo, no × and no countdown line. `CorrectionLearnedPillFace`.

## notice-language-chip
**Language chip.** Globe icon, "Detected Spanish. Lock it?", a filled blue "Lock" button and a quiet "Dismiss" button. `LanguageChipView`.

## notice-correction-save-error
**Word not saved.** A small dark capsule with one red line, "Couldn’t save “Tuist”", when a learned word cannot be written to the Dictionary. `CorrectionLearnedSaveErrorView` (`CorrectionLearnedPillView.swift`).

## notice-parakeet-upgrade
**Parakeet Ultra download.** A dark capsule: blue download icon, "Downloading Parakeet Ultra", a grey line "Keep dictating. We’ll switch when it’s ready." and a thin blue progress line along the bottom. Other phases (installing, ready) reuse this look with other words. `ColdStartNoticeView`, words from `DictationNarrator`.

## notice-polish-setup-card
**AI Polish setup card.** A large card (light in light mode, dark in dark mode): bold title "Choose a model for Claude.", the line "Pasted without AI polish.", a filled purple "Select a new cloud model" button and a quiet purple "Not now" link. Other polish problems reuse this card with other words. `PolishSetupCardView`.

## notice-star-party
**Star card.** A tall card (light in light mode, dark in dark mode), shown one time only: the rainbow lips, a very large word count "1,240", "words by voice!", the grey line "That's about 5 pages you didn't type.", a divider, "Enjoying it? A star helps others find us.", a filled button with a gold star "Star on GitHub" and a quiet "No thanks" link. In the live app the lips cheer, the number counts up and confetti in the logo colors falls on both sides; the picture shows the still card that Reduce Motion shows. `StarPartyCardView`, `StarPartyConfetti`.

# Logos

Use the files in `logos/`; never redraw a mark. Each SVG names its Swift owner.

## logo-lips
**Rainbow lips, at rest: the full logo.** 9 upper and 9 lower rounded bars in the rainbow, mirrored colors. The pill's mark; in motion the bars rise from this shape and always return to it (#5354). SVG: `logos/lips.svg`. Swift: `RainbowLipsIcon` (still), `RainbowLipsMotionView` (moving), numbers in `RainbowLipsGeometry`.

## logo-logo-mark
**Logo mark.** The rainbow waveform mark in the Settings sidebar (the website favicon adds a glow; the app does not). SVG: `logos/logo-mark.svg`. Swift: `WisprLogoMark`.

## logo-envious-meet
**EnviousMeet mark.** Apple's two-people-with-sound-waves symbol (`person.2.wave.2`, semibold) filled with the rainbow gradient. Plays its iterative variable-color wave twice on appear and then rests still (captured still in the harness, #4987). Picture only. Swift: `MeetingRainbowLogo`.

## logo-menu-bar-idle
**Menu bar icon, idle.** The lips bars in one dark tone; macOS turns it light in a dark menu bar. 22pt. SVG: `logos/menu-bar-idle.svg`. Swift: `MenuBarIconAnimator`.

## logo-menu-bar-recording
**Menu bar icon, recording.** The lips bars in full rainbow. SVG: `logos/menu-bar-recording.svg`.

# Parts sheets

Every approved part on one sheet, from `DesignPartsSheets` (`Tests/EnviousWisprTests/Design/DesignPartsSheets.swift`).

## parts-structure
**Cards, rows, headings.** Section heading with icon; titled card (BrandedSection) with a settings row (icon, title, "?" help, short grey line, switch), a row with icon and help button, help text and a "Read the help article" link; a panel (BrandedPanel) with an inset notice; status chips Ready, Needs setup, Not available, Error and a headline chip; a row with the hover modifier at rest.

## parts-controls
**Tabs, choices, switches, fields, buttons.** Tab strip (Engine selected, underline), choice bars (Casual, Neutral, Formal; Always, Continue), drop-downs (a square outlined `SettingsMenuPicker` button "Until I delete them" with an up-down chevron; two `SettingsDropdownRow` menu rows "Auto / Follows macOS" with a check and "MacBook Pro Microphone / Built-in"), switches on, off, self-disabled and parent-disabled, a slider with value badge and Low/High labels, a text field and a focused field (2pt accent border); buttons filled "Download", outlined "Test", quiet "Back", destructive "Delete", each enabled, self-disabled and parent-disabled; wizard pair "Back" and large "Continue →"; outlined "Preview" with a play glyph; decorative button; close X; the round quiet "•••" More button (`MoreActionsButton`); onboarding "Onboarding continue". Settings buttons use the rounded rectangle shown in the wizard pair.

## parts-cards
**Summary and engine cards.** A summary card (bolt icon tile, "Fast Parakeet v3", description, "Change" button, "Ready" status) and two engine cards: "Fast" selected (accent border, check badge) and "All Languages" not selected, each with Model and Runs on facts. Below them, labelled "CorrectionLearnedPillFace", the learned-word pill at rest (`CorrectionLearnedPillFace`): a round book icon, "Tuist" with "Added to dictionary" under it, a filled "Undo" button, a quiet ×, and the brand countdown line along the bottom edge, drawn 40% of the way. Below that, labelled "DictionaryHelpTour", the Help tour card on its first way (`DictionaryHelpTour`): title, the three-way strip, the Notes picture, the three step captions and the footer (Open Self-Learning, Play again, Next). Last, labelled "HelpQuestionRow", two question rows (`HelpQuestionRow`) in a card: the first closed, the second open with its answer. At the bottom, labelled ".floatingCardSurface", the empty body of a card in the pill's place (`.floatingCardSurface()`): 320 pt wide, 18 pt corners, a thin accent border, no shadow.

# Setup screens

First-run Setup below its title bar (`460 x 734 pt`), in the order a person meets the steps, drawn by the photo test (`DesignSetupCaptures`) through the real `SetupWindowRoot`. The Mac is made up: English, 32 GB of memory, Apple Intelligence available, Parakeet Ultra and EG-1 picked. Welcome, Language, Speech pick and Polish pick are hand photos (`hand-setup-*`), which also show the window frame and title bar. Motion rests as under Reduce Motion, and no control has the keyboard focus ring.

Every step has the step strip at the top left (six bars: Language, Speech model, AI polish, Permissions, Your key, First dictation; Welcome and the film have none), the lips mark, a rounded title, one grey line, the content, one full-width main button (black in light, purple in dark) and underlined quiet links below it.

## setup-speechCompare
**Setup, all speech models (step strip 2 of 6).** Opened with "Compare speech models" on the Speech pick.
- **Top to bottom:** "Choose your speech model", "All of them run on your Mac.", the column names "Wait time" and "Languages", four choice cards, "Wait time: after 30 seconds of speech on an M6 Mac.", "Use Parakeet Ultra" and Back.
- **Cards:** radio dot, icon tile, name with a grey line, wait time, languages. Parakeet Ultra ("Recommended", 0.2 s, 25, selected with an accent border), Cohere Large ("Most accurate", 0.5 s, 14), Cohere Small ("Smallest", 0.3 s, 14), Whisper ("Most languages", 1.1 s, 99+). The best value of each column is green.
- **Swift:** `SetupSpeechScreen`; the facts come from `SpeechModelTable`.

## setup-polishIntro
**Setup, what AI polish does (step strip 3 of 6).** Shown between the Speech pick and the Polish pick.
- **Top to bottom:** "Cleaner writing that still sounds like you", six rows with a green check ("Fixes filler words", "Formats numbers, dates and times", "Corrects grammar", "Formats lists", "Recognizes when you misspeak", "Formats emails"), "Choose my AI polish" and Back.
- **Swift:** `SetupPolishIntroScreen`.

## setup-polishSeeAll
**Setup, all AI polish choices, On your Mac tab (step strip 3 of 6).** Opened with "See all" on the Polish pick.
- **Top to bottom:** "Choose your AI polish", "On your Mac or with your own provider.", the two-part tab bar (On your Mac, Cloud), three EG-1 size cards side by side, "Polish time for a short dictation, measured on an Apple M5 Max.", two wide choice cards, "Continue with EG-1", "Recommended options" and "Skip AI polish".
- **Cards:** EG-1 ("Best quality", "4.7 GB · 101 ms", selected, with the green tag "BEST FOR THIS MAC" on its top edge), EG-1 Mini ("Balanced speed and quality", "2.1 GB · 55 ms"), EG-1 Micro ("Smallest and fastest", "805 MB · 35 ms"); Apple Intelligence ("Built in. Ready right away.", "No download") and S1-mini ("Light and quick · By Superwhisper", "484 MB download").
- **Example values:** the tag, the preselected card and Apple Intelligence come from the made-up Mac. Sizes and times come from the bundled model files.
- **Swift:** `SetupPolishScreen`; choice rules and words in `SetupPolish`.

## setup-polishSeeAllCloud
**Setup, all AI polish choices, Cloud tab (step strip 3 of 6).** Same screen as `setup-polishSeeAll` with no key typed.
- **Top to bottom:** the tab bar with Cloud selected, three provider buttons (OpenAI selected, Google Gemini, Claude), "OpenAI API key" with a "Get a key" link, the key field ("Your OpenAI API key", an eye button at its right end), a lock line "Sends text and dictation context to OpenAI. Never audio.", "Check my key", "Recommended options" and "Add my key later".
- **Swift:** `SetupCloudPanel` inside `SetupPolishScreen`.

## setup-downloads
**Setup, Downloads (step strip 3 of 6).** The speech model is at half; the polish model waits.
- **Top to bottom:** "Downloading your models", "You can keep setting up while this runs.", two model cards, the link "Cancel downloads" at the right, "Continue setup" and "The download keeps going on every screen."
- **Cards:** SPEECH MODEL, "Parakeet Ultra" (spinner ring, "50%", accent progress bar, "Downloading · 316 MB of 632 MB"); AI POLISH, "EG-1" (empty ring, "Starts right after the speech model · 4.7 GB").
- **Swift:** `SetupGateScreen`; cards and words from `SetupGate`.

## setup-permissions
**Setup, Permissions before the first answer (step strip 4 of 6).**
- **Top to bottom:** "Two quick permissions", "macOS asks before any app can listen or type. You stay in control of both.", the Microphone card ("So EnviousWispr can hear you.", accent button "Continue", "macOS will ask you once. Choose Allow.", a lock line "Your audio never leaves this Mac."), the Accessibility card at rest ("So your words land in any app.", "STEP 2 OF 2"), "Setup continues once both permissions are on." and Back. No main button: the step moves on by itself when both are on.
- **Swift:** `SetupPermissionsScreen`; states and words in `SetupPermissions`.

## setup-permissionsAccessibility
**Setup, Permissions with the microphone allowed (step strip 4 of 6).**
- **Cards:** Microphone ("Allowed. Your audio stays on this Mac.", green check); Accessibility, now open, with the accent button "Open Settings", "Click + below the list to add EnviousWispr. We'll show you how." and four check lines.
- **Depends on the Mac that draws it:** the "Click +" line is for macOS 27.3 and later. Earlier versions show the System Settings place instead (`SetupPermissions.usesAddMenu`).
- **Swift:** `SetupPermissionsScreen`.

## setup-key
**Setup, dictation key (step strip 5 of 6).** The shipped key, Right Option.
- **Top to bottom:** "Choose your dictation key", "Which key do you want to press to start dictating?", one card with an accent border, "Try your first dictation", Back and "You can change the key any time in Settings."
- **Card:** a large key cap "Right ⌥" / "Right Option" with a purple "CHANGE" tag on its top right corner; the bottom key row of a keyboard (fn, control, option, command, space, command, option) with Right Option filled and checked; two small lessons, "Hold to dictate" and "Double-press for hands-free".
- **Swift:** `SetupShortcutScreen`, `SetupShortcutKeycap`, `SetupShortcutDemos`.

## setup-gettingReady
**Setup, Getting ready with the Skip ahead card (step strip 6 of 6).** Shown after the Key step while the models are not ready.
- **Top to bottom:** the "Downloading models" pill at the top right, "Almost ready", "About 6 minutes left. Your first dictation starts the moment this finishes.", then four cards. The page scrolls: below the picture are the main button "Try your first dictation" (off until the models are ready) and the link "Close setup. Downloads continue in the menu bar."
- **Cards:** SPEECH MODEL "Parakeet Ultra" (green check, "Ready to dictate"); AI POLISH "EG-1" (spinner ring, "34%", progress bar, "Downloading · 4.7 GB"); the Skip ahead card (accent border, "This download is taking longer than expected.", "Skip ahead" and "Keep waiting"), which shows when only the polish model is missing and the wait is longer than a minute (after "Keep waiting" one line replaces it, `OnboardingSkipOffer`); Microphone ("Allowed. Ready to hear you.").
- **Swift:** `SetupGateScreen`; `SetupSkipAheadOffer` holds the card's facts.

## setup-practice
**Setup, first dictation, before the person speaks (step strip 6 of 6).**
- **Top to bottom:** "Time for your first dictation!", "Hold Right ⌥ and say the line below. Let go when you are done.", the lavender "TRY SAYING" card ("Um, I think we should, uh, meet tomorrow morning."), an empty text field ("Your words land here"), the microphone menu ("Choose a microphone", "Auto"), "Continue" (off until a dictation works), Back and "Skip practice".
- **Swift:** `SetupPracticeScreen` through `SetupPracticeRoute`.

## setup-film
**Setup, closing film, scene 3 of 7 at its end.** The film plays by itself after the first dictation: ready, apps, land (this one), copied, learn, more, yours (`FilmScript.scenes`).
- **Top to bottom:** the lips mark (no step strip), "Your words land where you started.", "EnviousWispr brings Mail back and pastes.", a drawn Mac desktop (`404 pt` wide: menu bar, a Mail message to "Priya" over a Slack window, an Option key cap "held", a dock with seven app icons), seven progress bars (a click on one jumps to its scene) with "Pause", "Start using EnviousWispr" and "Watch again".
- **Swift:** `SetupFilmScreen` through `SetupFilmRoute`; scenes in `Views/Onboarding/Film/`.

## setup-filmEnd
**Setup, closing film, last scene.** The film stops here.
- **Top to bottom:** "You're all set.", one card with a drawn menu bar and a short line from the EnviousWispr icon ("Find EnviousWispr in your menu bar."), "Bring your words with you.", "Import your custom words from another dictation app.", "Wispr Flow · FluidVoice · Superwhisper · and more" and the line "Check out Dictionary → Import" on a lavender tile. Nothing on the card can be clicked. Then the seven full progress bars, still with "Pause", "Start using EnviousWispr" and "Watch again".
- **Swift:** `SetupFilmScreen`.

# History screens

The page card of the `1100 x 760 pt` window (`858 x 692 pt`, no sidebar), first screenful, drawn by the photo test (`DesignHistoryCaptures`) from the real `HistoryContentView`. People, file names and words are made up; the stores are temporary folders, never the History on a Mac. The dates are fixed in September 2025, so a day heading shows the full date; for new items the app writes Today or Yesterday. In light the Sunlit picture is fitted to the page here; in the app it spans the whole window.

The three tab pictures share the top: the three-part tab bar (Dictations, Transcripts, Meetings, accent text and underline on the open tab), the full-width search field, then one row with the tab's main button on the left (none on Dictations) and the outlined filters, "Select" and a round "?" on the right. Below it runs the diary: a bold day heading with a hairline, and per item the time at the left, a dot on a thin vertical line, and a card.

## history-empty
**History, Dictations tab with no dictations.** The tab bar, "Search history", "Any time", "Any app" and "Select" stay; the middle of the page shows a grey microphone, "No dictations yet" and "Press your keybind and start talking."
- **Swift:** `HistoryEmptyView` in `Views/Main/HistoryDiaryView.swift`.

## history-dictations
**History, Dictations tab.** "Wednesday, September 10, 2025" with "3 dictations" at the right end, then three cards.
- **Left of a card:** the time and, under it in grey, the app the words went to (Mail, Notes, Messages).
- **Card:** the polished text (four lines, then "Show more"), one facts line (round accent Play button, length, "Parakeet", "EG-1"), then the buttons "Show edits" (outlined; only when the polish changed words), Copy and More as quiet icon buttons. The third card is cut by the bottom of the page.
- **Swift:** `HistoryDiaryView`; the card is `HistoryDictationCard`.

## history-transcripts
**History, Transcripts tab.** Main button "Transcribe a File" (filled); filters "Any time" and "Select", no app filter.
- **Card:** the file name in bold, the first lines of the text, one facts line (length, "Parakeet", "EG-1", "2 speakers"), then "Open" with a chevron (outlined), Copy and More. A card has no Play button here; the transcript page plays it.
- **Swift:** `HistoryTranscriptCard` in `HistoryDiaryView`.

## history-meetings
**History, Meetings tab.** Main button "Record a meeting" (filled); filters "Any time", "Any app" and "Select".
- **Card:** the meeting name in bold, the first lines of the summary, one facts line (length, "Parakeet", "Summary by EG-1", "3 speakers"), then "Open", Copy and More.
- **Swift:** `HistoryMeetingCard` in `HistoryDiaryView`.

## history-transcript
**History, the page of a transcript made from a sound file.** "Book club interview.m4a", two speakers. A video adds a right column: `hand-history-transcript-video`.
- **Top:** back to "Transcripts", previous (off on the first one), next and More at the right; the name; one line with date, time, length, the speakers menu (one color dot per speaker) and the grey chips "Parakeet" and "EG-1".
- **Transcript card:** the choice bar "Polished", "Marked up", "Original", "Copy" and the transcript settings button; a hairline; then the turns, each with a colored line at the left, the speaker's name in bold and the start time in accent. The text scrolls inside the card.
- **Player card:** back 15 seconds, the large round accent Play button, forward 15 seconds, the time played, the slider, the length and the speed "1×".
- **Swift:** `HistoryTranscriptView`; the top is `HistoryDocumentHeader.swift`.

## history-meeting
**History, the page of a finished meeting.** "Community garden planning", three speakers, AI summary open.
- **Top:** as `history-transcript`, with back to "Meetings" and one outlined chip "Parakeet".
- **Left card:** the choice bar "Your notes" and "AI summary", "Edit" and "Copy"; then the summary with accent capital headings (OVERVIEW, DECISIONS, ACTION ITEMS) and bullets. "Transcript · 0:26" under a bullet jumps to that place in the transcript.
- **Right card:** "Transcript", "Copy" and the transcript settings button; then the turns, as on the transcript page.
- **Player card:** as `history-transcript`, under both cards.
- **Known fault in the picture:** the left card is drawn about 6 pt wider than its column on each side, so it starts left of the page margin and nearly touches the right card. Do not copy that into a mockup: both cards belong inside the page margins with a 12 pt gap.
- **Swift:** `HistoryMeetingAfterView`.

# Hand photos

Taken from the running dev app because the photo test cannot set these screens up. Refresh by hand.

## hand-window-dictation
**Full window, Dictation Settings > Engine.** The main window shown at its minimum width (`750 x 863 pt`). The default window size is `1100 x 760 pt` (`MainWindowPresenter`). Manual photo, refresh by hand (captured 2026-12-17 on the v2.6.3 development build). In light the Sunlit picture runs under the transparent title bar, behind both cards.
- **Title bar:** traffic lights, the small rainbow mark to the left of the EnviousWispr name, and on the right a rest-hidden status badge, a gift button (What's New menu, `WhatsNewMenuView`), a bug button on a light purple tile (Send Feedback, `FeedbackToolbarButton`) and a filled purple "Dictate" button with a microphone glyph.
- **Sidebar card (left):** logo mark, "EnviousWispr" with a "v2.6.3" tag, a "Search settings" field, then History, RECORD (Dictation Settings, Keybinds, Transcribe a File, EnviousMeet with a BETA tag), PROCESS (AI Polish, Dictionary, Snippets), SYSTEM (App Settings, Diagnostics). The selected row is a filled purple pill with white text.
- **Content card (right):** the Settings page (`page-dictation-engine`), on the page background, inset from the window edge like the sidebar card.
- **Swift:** `UnifiedWindowView` (`Views/Settings/SettingsView.swift`); the sidebar is a `ScrollView` of button rows. Frame: `SettingsLayout.windowFrameInset` and `windowCardRadius`.

## hand-menu-bar-menu
**Menu bar menu.** The menu from the lips icon in the macOS menu bar. Manual photo, refresh by hand (captured 2026-11-12 on v2.6.0; live `Info.plist` is `2.6.2`). It follows the macOS appearance, so only a dark photo exists. The last dictation preview line is blurred for privacy.
- **Items top to bottom:** engine and polish model (greyed, e.g. "Parakeet Ultra — EG-1"), "Version: 2.6.0" (greyed; live version string is `2.6.2`); Open EnviousWispr; Start Recording, Transcribe a File..., Start Meeting Recording (followed by a conditional `Auto-stop on silence: On` row when active); Add to Dictionary (^⇧W), Paste Last Dictation (^⌘V) with the last dictation's first words under it; Microphone ›, Appearance ›; Help Center, Check for Updates...; Quit EnviousWispr (⌘Q).
- **Swift:** `MenuBarController`.

## hand-transcribeFile-setup
**Transcribe a File, Set up (step 2 of 4).** The page card only (step bar to footer, no title bar or sidebar), from the window at its default `1100 x 760 pt` (`MainWindowPresenter`). Manual photo, refresh by hand (captured 2026-12-23 on a development build of the four-step pages, #5613). Sample file: a short spoken clip named `Atlas sample.m4a`, Cohere Large, EG-1 Mini polish. In light the Sunlit picture shows through the page background.
- **Top to bottom:** step bar (1 Choose a file is a filled purple check; 2 Set up selected with its underline; 3 Working and 4 Done as rings), "Ready when you are" with one helper line.
- **File card:** picture tile (waveform icon for audio, a frame of the video for video), file name, one detail line (length, size, format, sample rate, channels), "Change file" (outlined) and the close glyph, then a player row: round play button, waveform, times.
- **"HOW IT WILL RUN" card:** a 2 x 2 grid of Speech model, AI polish, Language and Speaker labels. Each cell has an icon, a small label, the value and one helper line; the first three have "Change" (outlined; Language opens a menu).
- **Under the card:** the time estimate with a clock on the left, "Dictation pauses while this runs." with a crossed microphone on the right.
- **Footer band:** shield, "Secure. Private. Local.", Back (quiet) and "Start transcription →" (filled).
- **Narrow or short window:** the grid becomes one column and the helper lines go away before anything scrolls.
- **Swift:** `TranscribeFileView.setupPage` (`Views/Settings/TranscribeFileSetupPage.swift`); page frame `Views/Settings/TranscribeFilePageShell.swift`; step state `FileImportCoordinator.step`.

## hand-transcribeFile-done
**Transcribe a File, Done (step 4 of 4).** The page card only, from the window at `1100 x 760 pt`, after the same sample file finished. Manual photo, refresh by hand (captured 2026-12-23 on a development build of the four-step pages, #5613).
- **Top to bottom:** step bar (every earlier step checked; 4 Done selected), "Your transcript is ready" with a green outlined "Saved to History" on the right, one line (name, length, words, speakers), then chips: speech model with a waveform glyph, "Polished by EG-1 Mini", the date.
- **Transcript card (left):** segmented control (Cleaned selected, Marked up, Original), "Timestamps" switch on the right, then the text by section with its time.
- **Player card (under the transcript):** time, slider, length; back 15, play (filled circle), forward 15, speed menu.
- **"TAKE IT WITH YOU" card (right):** "Copy everything" (filled), then rows Subtitles (.srt), Web subtitles (.vtt), Plain text (.txt), Share. A file with two or more speakers adds the "WHO IS TALKING" card under it.
- **Footer band:** "Secure. Private. Local.", "Change the polish" and "↑ New transcription" (both quiet).
- **Swift:** `Views/Settings/TranscribeFileDonePage.swift` and `Views/Settings/TranscribeFileDoneSide.swift`; Timestamps switch `timestampsSwitch`.

## hand-transcribeFile-done-video
**Transcribe a File, Done, for a video.** The page card only, from the window at `1100 x 760 pt`, a few seconds into the sound and paused. Manual photo, refresh by hand (captured 2026-12-24 on a development build, #5634). Sample file: a made color picture with two computer voices, named `Atlas sample.mp4`.
- **Right column, top to bottom:** the picture (`300 x 169 pt`; a press is Play or Pause, and while it stands still a `44 pt` Play sign is in its middle), then "TAKE IT WITH YOU" in its short form: "Copy everything" (filled) with "Save as..." (menu of the file kinds) and "Share..." under it, then "WHO IS TALKING", which scrolls in the room that is left.
- **Transcript card:** as in the Done photo; the turn being heard has a tinted background.
- **Half screen window (not in a photo):** the picture stands over the text on a black band `166 pt` high with "Hide" at its top right. Hidden, "Show video" stands in the row of the view switch. A window too low for the picture and every button has no video.
- **Swift:** `Views/Settings/TranscribeFileVideo.swift`; the column in `Views/Settings/TranscribeFileDoneSide.swift`; what the picture shows, `App/FileVideoFollower.swift`.

## hand-history-transcript-video
**History, the page of a transcript made from a video.** The page card only, from the window at `1100 x 760 pt`, before Play. Manual photo, refresh by hand (captured 2026-12-24 on a development build, #5655). Same sample file as `hand-transcribeFile-done-video`.
- **Top:** back to Transcripts, previous and next, More; then the name, one line (date, time, length, speakers) and the chips.
- **Transcript card (left):** segmented control, Copy, the transcript settings; then the text by speaker.
- **Right column:** the picture (`300 x 169 pt`, with the Play sign while it stands still), then "WHO IS TALKING", which scrolls in the room that is left. A sound file has no right column: its transcript card has the whole width.
- **Player card:** under both, as wide as the page.
- **Narrow window and the transcript's own window (not in a photo):** the picture stands over the text as on Done, with "Hide" and "Show video", and "Who is talking" is a menu beside Copy. A page too low for the picture has no video.
- **Swift:** `Views/Main/HistoryTranscriptVideo.swift`, on the page of `Views/Main/HistoryTranscriptView.swift`; the picture is the Done step's `Views/Settings/TranscribeFileVideo.swift`.

### Refresh these four photos
Run with the dev-app lock held, on a dev build, and restore everything after.
1. `defaults export` both `com.enviouswispr.app` and `com.enviouswispr.app.dev`.
2. Make the sample in a private scratch folder outside the checkout (never commit it): `say -v Samantha -o atlas.aiff -- "This is a sample recording for the screen atlas. It shows the set up and done steps of Transcribe a File."`, then `afconvert -f m4af -d aac atlas.aiff "Atlas sample.m4a"`. Never play it. For the video photo join any picture with two `say` voices into `Atlas sample.mp4` and play it for a few seconds.
3. Size the window to `1100 x 760 pt` through AX, open Transcribe a File, and hand the file to the app with `transcribe_file_backend(pid, path, choose_only=True)` (`Tests/RuntimeUAT/import_door.py`): it stops on Set up. Use a speech model that is already installed, and an already installed local EG-1 model or No AI polish. Never keep a cloud polisher the app remembers, and never download a model for the photos.
4. Set `appearance` to `light`, then `dark`, through `Tests/RuntimeUAT/dev_control.py settings set appearance <value> --string`, and photograph each with `screencapture -x -o -l <window id>`. Press "Start transcription", wait for "Your transcript is ready", and photograph Done in both appearances. For the History photo open the video sample's row in History, Transcripts, and do not press Play.
5. Crop to the page card, scale to 1x by dividing by the backing scale you observe (photo width in pixels over window width in points; 2 for these photos), convert to sRGB and keep only the IHDR, iCCP, pHYs, IDAT and IEND chunks.
6. Press "New transcription", delete the sample's History row (`dev_control.py history delete <id>`), set `appearance` back, restore the window size and page, and diff both defaults domains per key.

## hand-setup-welcome
**Setup, Welcome.** The whole first-run Setup window (`460 x 766 pt`: `SetupLayout.windowWidth` and `contentHeight` plus the title bar) with its frame and corners. Manual photo from the Setup UAT shell run (captured 2026-12-20 on a development build of 29528fdb9). In that run the test jumped straight to each screen (`onboarding goto`), so these photos show how a screen looks, not navigation or a person's choice. The window is active (colored traffic lights) and titled "Setup".
- **Top to bottom:** the lips mark, "Talk naturally. Capture perfectly.", "Turn spoken thoughts into polished text in the apps you use.", four cards with an icon tile each (Private, "Fast, even offline", "Polished for you", "Free and open source"), the "Set up dictation" button (black in light, purple in dark) and "Six short steps to your first dictation." No step strip on this screen.
- **Swift:** `SetupWelcomeScreen` inside `SetupWindowRoot`.

## hand-setup-language
**Setup, Language (step strip 1 of 6).** Same window, same run and build as `hand-setup-welcome`.
- **Top to bottom:** step strip (`SetupStepStrip`) with the first segment filled, the lips mark with a "Hello!" bubble, "Which language will you dictate in?", "EnviousWispr picks the best speech model for it.", the language field with its text selected and a green border, a green "English" chip, "From your Mac's language settings. Type to change it.", Continue and Back.
- **Example values:** English is the language of the capture run. Another Mac or setting can show another language.
- **Swift:** `SetupLanguageScreen`; `SetupLanguage` does the matching and greetings, and `LanguageCatalog.all` owns the language list.

## hand-setup-speechPick
**Setup, Speech pick (step strip 2 of 6).** Same window, same run and build as `hand-setup-welcome`.
- **Top to bottom:** step strip, lips mark, "Meet Parakeet Ultra", "The fastest way to dictate.", a speed card ("YOUR WORDS, TRANSCRIBED IN ABOUT", "0.2 s", "after you stop talking", a note about 30 seconds of speech on an M6 Mac, and an inner "About 2x faster than typing first drafts" card), a download row ("632 MB download", "Runs on the Neural Engine. Works offline."), "Use Parakeet Ultra", Back and "Compare speech models".
- **Example values:** Parakeet Ultra is the model the flow recommended in the capture run. The "0.2 s" is the wait time the app lists for that model, not a measurement on the capture Mac, and the "M6 Mac" line under it is fixed text. Another language or Mac can show another model, time and download size.
- **Swift:** `SetupSpeechScreen`; the recommended model comes from the flow (`OnboardingRecommended.speech`), and `SetupSpeech` shows its facts (wait time and size text included) from `SpeechModelTable`.

## hand-setup-polishPick
**Setup, Polish pick (step strip 3 of 6).** Same window, same run and build as `hand-setup-welcome`.
- **Top to bottom:** step strip, lips mark, "Choose your AI polish", "Both run on your Mac. Start right away, or download our model for the best results.", the Apple Intelligence card ("EASIEST WAY TO START", "Nothing to download", not selected), the EG-1 card ("RECOMMENDED · BEST RESULTS", "4.7 GB download", "Picked for this Mac's memory.", selected with an accent border), "Continue with EG-1", Back, See all and "Skip AI polish".
- **Example values:** the card order, labels and preselected EG-1 card are the flow's recommendation in the capture run. Another Mac can show other cards or another EG-1 size.
- **Swift:** `SetupPolishScreen`; order, labels and preselection come from the flow (`OnboardingRecommended.polishCards`), and `SetupPolish` holds the choice rules and words. It ranks no model.

### Refresh the four Setup photos
Run with the dev-app lock held on a development build made with the pinned Xcode (27B52).
1. Run `python3 Tests/RuntimeUAT/onboarding_uat.py run --artifacts <private run folder> --scenario shell`. It saves its settings, shows Setup, jumps to each screen in light and dark, writes `shots/shell-<light|dark>-<step>.png`, then quits, restores and relaunches the app.
2. Use the photos only when the receipt JSON the run writes in its run folder has `scenarios[]` "shell" with `passed` true, `restore.ok` true, empty `restore.discoveries`, no `restore.live_mismatch` and empty `crash_reports`. The runner tolerates its own listed ambient keys (`restore.ambient_changed`); any other unexpected change means do not use the run. The printed summary repeats this as `passed` and `restore_ok`.
3. Look at every picture, not its file name. Check the screen, the text and the selected state against these sections. The run also saves `permissions` and `practice`; they are not atlas photos.
4. Convert each picture without changing a pixel's look: turn its embedded profile into sRGB (keep the alpha channel so the window corners and shadow stay transparent), scale it to 1x by an exact half for a 2x photo (Lanczos, to `460 x 766`), keep the whole window frame, and do not crop or retouch.
5. Save a new PNG with only the IHDR, iCCP (sRGB), pHYs (72 dpi), IDAT and IEND chunks: no eXIf, iTXt, cICP or iDOT. Then check that `xattr` lists nothing on each file.
6. Release the dev-app lock.
