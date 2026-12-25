import CryptoKit
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Every PostHog emitter declares how often it fires and what the volume policy does with
/// it, and this suite is what enforces it (#2987).
///
/// Owner: `.claude/rules/telemetry-contract.md` RULE: new-telemetry-checklist.
///
/// A feature session built an emitter that would have sent hundreds of thousands of rows a
/// month, and only a manual "is this efficient?" caught it (founder, 2026-09-15). The rule
/// asks the questions before the code is written; this suite refuses what slipped through:
/// an emitter with no registry row, a row naming no emitter, a cadence outside the closed
/// set (so `per_chunk` cannot be written down at all), a `sampled` treatment that
/// `TelemetryVolumePolicy.swift` does not implement, and a grandfather count that rises.
///
/// WHAT THIS GUARDS AGAINST, so review rounds do not chase it forever: a session that FORGETS
/// the volume question. Every direct route to PostHog is closed structurally (an unregistered
/// name, a swapped grandfather row, a capture in another file, a stored or re-instantiated
/// singleton, the SDK named as a type, `capture` taken as a function value, a comment inside
/// the receiver, two sites on one line, a defaulted forwarder argument, a shadowing binding of
/// any kind, a second call site for a registered name). What a syntax scan cannot see is a
/// feature calling an EXISTING `TelemetryService` wrapper from a hot path; the rule and code
/// review own that, and an author working to evade this suite is a review finding, not a
/// scanner gap.
///
/// Same shape as `TestInventoryFreezeTests`: `SwiftParser` over every file under `Sources/`
/// (so a capture added outside `TelemetryService.swift` is seen), a text registry under `scripts/`, an equality invariant in
/// both directions, and a ceiling that only ratchets down.
/// `.serialized` for the same RESOURCE reason as `TestInventoryFreezeTests`: three members
/// read the whole-tree scan, and one cached scan run once beats three concurrent parses of
/// every file under `Sources/` on a constrained CI runner.
@Suite("Telemetry emitter registry (#2987)", .serialized, .tags(.driftGuard, .localParallel))
struct TelemetryEmitterRegistryTests {

  // MARK: - Model

  /// Every Swift file under here is scanned. `TelemetryService.swift` is the only caller
  /// today; scanning the tree is what keeps a capture added elsewhere from going unseen.
  static let sourcesDir = "Sources"
  static let policyFile = "Sources/EnviousWisprServices/TelemetryVolumePolicy.swift"
  /// The PostHog lane (#4930): its single SDK capture forwards caller names and is not a site.
  static let laneFile = "Sources/EnviousWisprServices/PostHogLane.swift"
  static let registryFile = "scripts/telemetry-emitter-registry.txt"

  /// Grandfathered rows at the freeze. The count must EQUAL this: grade a row, lower the
  /// number in the same change. Slack here is a free `ungraded` slot for a new emitter.
  static let ungradedCeiling = 103
  /// SHA-256 of the sorted, newline-joined `ungraded` event names. The count alone lets a
  /// retired row be swapped for a new `ungraded` one; the fingerprint pins the IDENTITIES.
  /// The failure message prints the new value; paste it only when grading or retiring.
  /// SHA-256 of `name<TAB>file<TAB>function<TAB>count` for every call site, sorted. A second
  /// or MOVED call site for an already registered name (a per-buffer path reusing
  /// `dictation.completed`) changes the cadence without touching the registry; the fingerprint
  /// makes that a visible edit here.
  /// #3038: `llmPolishCompleted` gained two parameters (`validatorGuard`, `symbolTokens`), which
  /// changes the enclosing-function identity of the same single `llm.polish_completed` site. No
  /// new site, no new event, same per-take cadence; two properties on the existing row (checklist
  /// items 4-8: existing row, shape not content, Int on the wire, `take_id` unchanged, registry
  /// row unchanged).
  /// #996: seven `custom_words.learn_*` sites (one emitter each in `TelemetryService`, all through
  /// `emitLearnEvent`): the watcher's `learn_skipped`, `learn_observation_ended`, `learn_judged`
  /// and the auto-learn coordinator's `learn_save_failed`, `learn_added`, `learn_undo_shown`,
  /// `learn_undone` (2026-09-21 plan; the ask-first flow's five were retired with it). #3069
  /// added one new site: `file_import_completed` via `TelemetryService.trackFileImportCompleted`.
  /// #3106 added one new site: `dictation.last_reused` via `TelemetryService.lastDictationReused`
  /// (per_user_action, keep; checklist: one row per deliberate Paste/Copy Last invocation, three
  /// closed string fields, no content, reader the "Last dictation reuse" insight).
  /// #3106 step 1 added one new site: `paste.landing_observed` via
  /// `TelemetryService.pasteLandingObserved` (per_take, sampled; checklist: one row per committed
  /// arrival session (PR A), closed enums, Int durations, no text or bundle id, reader the "Paste landing"
  /// insight). Derived by removing that one line from the printed site list: the rest hashes to
  /// the previous value.
  /// #3106 PR A: the same single `paste.landing_observed` site gained two parameters
  /// (`lateCheckStatus`, `lateFoundMs`), which changes its enclosing-function identity. No new site,
  /// no new event, same per-take cadence; the row's vocabulary changed under telemetry policy 5
  /// (checklist: existing row, shape not content, Int on the wire, `take_id` unchanged, registry
  /// reader updated for the policy-5 floor).
  /// #3106 PR B: one NEW event, `paste.landing_retained`, one site in `pasteLandingRetained`
  /// (checklist: new registry row, per_take, kept whole, shape only with no text, Bool
  /// `pill_shown`, `take_id` in TAKE_KEYED_EVENTS, reader the #3106 release review).
  /// #3124: the single `dictation.completed` site in `dictationCompleted` gained two parameters
  /// (`englishSpelling`, `spellingSwaps`), which changes its enclosing-function identity. No new
  /// site, no new event, same per-take cadence; two optional properties on the existing
  /// (ungraded) row, present only on English (UK) takes: a closed string and an Int count, no
  /// text, `take_id` unchanged, registry row unchanged.
  /// #2450: the same single `dictation.completed` site in `dictationCompleted` gained four parameters
  /// (`punctuationStatus`, `punctuationRulesFired`, `punctuationLanguage`,
  /// `punctuationResolutionSource`), which changes its enclosing-function identity. Verified from the
  /// diff of `TelemetryService.swift`: the hunks are a forwarded argument group, the signature and
  /// the property writes, none a `capture` call, so no new site and no event moved. No new event, same
  /// per-take cadence; four optional properties on the existing row: closed strings and an Int count,
  /// no text, `take_id` unchanged, registry row unchanged. The status and count are absent on the
  /// English route; the language is `en` there, which `cleanup_language` cannot say when the
  /// language was never resolved (a nil language on a non-LID engine runs English).
  /// #3105: `learnObservationEnded` gained `unfinishedEdits`, which changes the enclosing-function
  /// identity of the same single `custom_words.learn_observation_ended` site. No new site, no new
  /// event, same once-per-watched-paste cadence; one Int count on the existing row (checklist items
  /// 4-8: existing row, a count not content, Int on the wire, registry row unchanged).
  /// #3105 PR 4: `LearnedCheckTerminalFacts` adds checker identity and status to the existing
  /// `dictation.terminal` site (its absence reason left in #5673). Checklist: one row per accepted
  /// take already emitted; no new row/month, same take_id, content-free enums and signed revision;
  /// the Auto Dictionary readiness query reads it. That site did not move, so sitesFingerprint
  /// stays unchanged; its registry row is now graded as the folded terminal summary.
  /// #3195 PR B: `llmPolishCompleted` gains `afmPrewarm:` (closed hit/miss_key/none) on the
  /// existing `llm.polish_completed` site. Checklist: per_take, only on a completed live Apple
  /// polish, no new row/month, same take_id, content-free enum; reader is Apple polish
  /// latency by `afm_prewarm` at release. The site did not move; its function signature did.
  /// #3105 PR 1 (founder 2026-09-26, capture coverage per app): `learnSkipped`,
  /// `learnObservationEnded` and `learnJudged` gained `takeID`, and `learnObservationEnded` also
  /// `regionDetail`, which changes the enclosing-function identity of those three existing sites.
  /// No new site, no new event, same cadences (checklist: existing rows; `take_id` is the join key
  /// already on every take row and the three events join TAKE_KEYED_EVENTS; the loss detail is
  /// counts and one closed side token, Int or String on the wire, no text; registry readers updated).
  /// #3289 §8b: one NEW site, `app.idle_memory` in `appIdleMemory`, per_launch (at most one row per
  /// process, after 12 idle minutes; 4,838 production launches in the 14 days to 2026-09-29, so at
  /// most about 10.4k rows a month: about 0.9% of the modeled 1.14M-row monthly budget, and under
  /// 0.5% of the about 2.7M production rows observed that fortnight). Numbers and booleans only,
  /// launch-scoped (no
  /// join key); registry row `keep`, reader the median idle footprint by version and
  /// `word_check_wanted`.
  /// #3275: one new site, `helpCheckTerminal` for the new `feedback.help_check_terminal` row.
  /// Checklist: per_user_action (one per completed in-app help check, a few per install per
  /// year); no existing feedback row to fold into; reader: analytics-operations.md help-check
  /// review; counts, closed outcome/reason enums and version stamps only, no message or card
  /// text; Int/Bool/Double on the wire; launch-scoped (no take_id); registry row added.
  /// #3101: `learnJudged` gained `evidence`, which changes that site's enclosing-function
  /// identity. No new site, no new event, same cadence; one closed token (`strong`/`weak`),
  /// String on the wire, no text or score; registry row updated.
  /// #1851: `audioInputResolution` gained `prepareFailedStep:`, `prepareFailedOSStatus:` and
  /// `prepareFailedOSStatusFourCC:`, which changes the enclosing-function identity of the same
  /// single `audio.input_resolution` site. No new site, no new event, same once-per-cold-prepare
  /// cadence and the same treatment (failures are never sampled out). Checklist: existing row, the
  /// three properties ride only on a failed cold attempt and are omitted when unknown; a fixed
  /// producer step label, a signed Int and a four-character String, no content; reader is the
  /// #1851 failure query grouped by `prepare_failed_os_status`; registry row unchanged.
  /// #3423: `dictationCompleted` gained `focusOwnerState:`, which changes the enclosing-function
  /// identity of the same single `dictation.completed` site. No new site, no new event, same
  /// per-take cadence and treatment. Checklist (plan section 8): existing row, +0 rows, one closed
  /// five-value String omitted when unknown, no content; reader is the #3423 seven-day query
  /// (`analytics-operations.md` FACT: app-posthog-events); registry row unchanged.
  /// #3438: one NEW event, `polish_setup.prompt`, one site in `polishSetupPrompt`
  /// (per_user_action, keep; checklist: one row per setup warning shown (leave dialog, card) or
  /// button pressed, only for people whose chosen AI polish model is not set up; closed surface,
  /// action, problem tag and provider enum name as String, no key, model name or text; `take_id`
  /// on card rows only and listed in TAKE_KEYED_EVENTS; reader the "Polish setup prompts"
  /// funnel). Derived by removing that one line from the printed site list: the rest hashes to
  /// the previous value (the #3423 value after the rebase onto it).
  /// #3437 (rebased onto #3438): `pasteLandingObserved` and `pasteLandingRetained` gained
  /// `origin:`, which changes the enclosing-function identity of those two existing sites. No new site, no new event, same
  /// cadences and treatments. Checklist: existing rows, +0 rows; one closed String
  /// (`escape_recovery_undo`) present only on an Escape Recovery Undo restore and omitted for
  /// dictation, no content; reader separates restores from dictation landings; registry rows
  /// unchanged.
  /// #3482: one NEW event, `settings.search_finished`, one site in `settingsSearchFinished`
  /// (per_user_action, keep; checklist: one row per finished Settings search attempt, deduplicated
  /// at the terminal and gated on "Share usage metrics"; closed outcome, ended_by, app language,
  /// page/tab raw values on sidebar navigation, result count, optional meaning time; the filtered
  /// query only on zero_results and sidebar_bypass; no take_id; reader the "Settings search gaps"
  /// review).
  /// #3534: `hotkeyPressed` gained `windowTiming:`, which changes the enclosing-function identity
  /// of the same single `hotkey.pressed` site. No new site, no new event, same per-press cadence
  /// and treatment. Checklist: existing row; one closed String, `rescued`/`on_time` on lock rows
  /// and `after_stop_timer` on a start or ignored_processing press that lost to the lone-tap stop
  /// (kept whole by policy 6), omitted otherwise, no content; the new `late_after_window`
  /// press_action is one more value on the same row for a second press just past the window (one
  /// row per such press); reader named on the (still ungraded) registry row.
  /// #3544 P3: new `hotkey.listener_health` site (`hotkeyListenerHealth`). Checklist: rare_failure;
  /// one row per completed troubled listener installation (ended after an OS disable) and one per
  /// install that succeeded after failed attempts; a healthy launch sends none. Rows can occur
  /// without any dictation: volume follows listener lifecycle, not takes. Bound: installations end
  /// at stop/quit, suspend (shortcut recorder opened), a storm (at most one per 60 s cooldown) or a
  /// reinstall, and only troubled ones report, so a launch sends 0 in the normal case and at most
  /// about one per minute in a pathological storm loop. Launch-scoped, no take_id; counts and
  /// closed terminal/reason strings only, Int on the wire; no existing row ends with an
  /// installation; reader named on its graded registry row.
  /// #3544 P6: no new site or event. `hotkey.listener_health` gains three event-time reasons
  /// (`tap_reenabled`, at most one per listener installation; `stale_key_cleared` with an optional closed `stale_kind`, at most one per listener installation
  /// per kind; `secure_input_notice`, at most one per observed Secure Input period), so its cadence
  /// moves to per_change; `hotkey.pressed` gains `press_action=refused_key_held`, one row per
  /// refused bare-modifier push-to-talk press, kept whole. No content, no ordinary-key identity;
  /// readers named on both registry rows.
  /// #3546 §3.7 T1: no new site or event. Fourteen emitters gain a `model:` parameter (the
  /// five `asr_model*` properties on rows that already fire, at their existing cadence), which
  /// moves the function signatures this fingerprint names.
  /// #3546 §3.7 T2: new `parakeet_upgrade.activation` site (`parakeetUpgradeActivation`).
  /// Checklist: per_change, keep; one row per Parakeet Ultra upgrade outcome, each outcome sent at
  /// most once per target per install (`deferred_disk`, `cleanup_failed` once per target per app
  /// version), deduplicated by `ParakeetUpgradeTelemetry`'s ledger, which records only rows handed
  /// to a running PostHog. Bound: eight outcomes per target per install plus the two
  /// version-scoped repeats; one row per install in the expected case. No take_id; our manifest's
  /// model names and an 8-character revision, closed outcome and fallback strings, Int attempts
  /// and load_ms, a Bool. No existing row describes an upgrade transition. Reader named on its
  /// graded registry row (a PostHog query on request; no standing report).
  /// #3546 A3: a new `coldstart.press_blocked` site (four in all),
  /// `ColdPressGuard.reconcileParakeetUpgrade`, for a press that lands during the in-session
  /// Ultra activation. Same meaning and cadence as
  /// the existing sites (one row per press that minted no session, `warmup_in_flight: true`),
  /// same properties; the activation runs once per install, so it adds at most a few rows. The
  /// event's row stays `ungraded`, unchanged.
  /// #3735: `settingsChangeBlocked`'s `whisperKitState:` parameter is `whisperState:` (the
  /// property is `whisper_state`). Same event, site count, cadence and meaning.
  /// #3834: `vadGateNoSpeech` gains an `advisoryEligible:` parameter (property
  /// `advisory_eligible`). Same event, one site, cadence `per_take`, same population (every
  /// dead-air exit); the row stays `ungraded`, unchanged.
  /// #3292: one rare_failure feedback.report_refused site, keep whole; status/count and
  /// closed kind/size only, no take key or content. Reader: founder release review, then on request;
  /// metrics-off observations are absent, duplicates/losses prevent unique-report/rate claims.
  /// #3972 R11: one per_user_action meeting.ended site (`trackMeetingEnded`), keep whole; one
  /// row per meeting attempt at its terminal, shape only (outcome, buckets, track statuses,
  /// counts, RTF). Reader: founder adoption and quality query at the first release review.
  /// #3972 R48, R54: one per_user_action meeting.summary_finished site
  /// (`trackMeetingSummaryFinished`), keep whole; one row per summary attempt at its end, two
  /// closed enums (outcome, provider_kind), no text, model or id. meeting.ended cannot carry it:
  /// the summary ends after the transcript-ready row. Reader: founder summary query at the first
  /// release review.
  /// #3975: `learnAdded` gains `via:` and `learnUndone` gains `via:`/`memory:`, which changes the
  /// enclosing-function identity of those two existing sites (same events, same cadences; closed
  /// string fields, `memory` omitted unless a committed "no"). Two NEW sites:
  /// `custom_words.learn_refused_by_user` in `learnRefusedByUser` (per_user_action, keep; one row
  /// per committed user "no", closed source/result, no text) and `custom_words.learn_blocked_seen`
  /// in `learnBlockedSeen` (per_take, keep; once per distinct blocked pair per watched paste,
  /// only `take_id`, in TAKE_KEYED_EVENTS). Readers: the #3975 plan §3a release review.
  /// #2481, #3986: `quickAddOpened` gains `modifierReleaseMilliseconds:` and `bringBack:`
  /// (properties `modifier_release_ms` Int and `bring_back` closed string, both omitted when the
  /// step did not run), which changes that one site's enclosing-function identity. Same event, same
  /// single site, same per_user_action cadence, no content; the event's row stays unchanged.
  /// Reader: the #3986 plan §3a release review.
  /// #3988: `childProcessFailed` gains `stopKind:` and `memoryPressure:` (properties `stop_kind`
  /// and `memory_pressure`, closed strings on server rows only) and `polishSetupPrompt` gains
  /// `variant:` (closed `first`/`escalated` on outside-stop card rows only), which changes those
  /// two sites' enclosing-function identities. Same events, same single sites, same cadences
  /// (`rare_failure`, `per_user_action`), no content; both rows are updated in place.
  /// Reader: the #3988 plan §3a release review.
  /// #4017 R8: one per_user_action meeting.setup site (`trackMeetingSetup`), keep whole; one row
  /// per visit to EnviousMeet's setup that finished or left (closed outcome, screen and
  /// per-permission answers, seconds), about 1 to 3 rows per install lifetime, no content.
  /// Reader: founder EnviousMeet setup funnel at the first release review.
  /// #4012 c1 C3: one per_user_action meeting.call_prompt site (`trackMeetingCallPrompt`), keep
  /// whole; one row per answered, timed-out or auto-started call prompt (closed call_app,
  /// answer, mode), no window, address or room. Reader: founder call-detection accuracy review.
  /// #4121: one per_change meeting.call_sound_capture site (`trackMeetingCallSoundCapture`),
  /// keep whole; one row per call-sound rebuild or stop, capped at 24 per meeting with the rest
  /// counted on meeting.ended (`call_reports_omitted`). Closed outcome and reason vocabularies,
  /// rates and a transport class; no device name or UID. Reader: Claude's weekly EnviousMeet
  /// launch check. The meeting.ended site did not move; it gained four optional keys.
  /// #3862: one new per_user_action settings.help_observed site, kept whole. At most
  /// request plus terminal per help click, or one completed hover summary; typed metadata
  /// only. Reader: exact OS/build help-lifetime investigation after the carrying release.
  /// Removing this one scanner-reported site reproduces the prior fingerprint exactly.
  /// #4355 PR C: one new per_user_action speaker_labels.load_check site
  /// (`trackSpeakerLabelsLoadCheck`), kept whole; one row per completed Speaker labels load
  /// check (a stopped check sends nothing): a closed outcome and the bundled model revision.
  /// Reader: the weekly-digest Live speaker labels section. The meeting.ended site did not move;
  /// it gained seven optional live_* keys.
  /// #4426: `pasteLandingObserved` gains `patienceMs:` (property `patience_ms`, Int, on every
  /// row), which changes that one site's enclosing-function identity. Same event, same single
  /// site, same per_take cadence and sampling, no new row per month, same take_id join, no
  /// content (a number of milliseconds); the event's row stays unchanged. Reader: the #4426 plan
  /// release review of patience by app class and the late-hit rate split by version.
  /// #4473: `llmPolishCompleted` (`modelSize:`, `localDecode:`), `polishSkipped` and
  /// `polishFailed` (`modelSize:`) and `trackFileImportCompleted` (`polishModelSize:`) gained
  /// parameters, which changes the enclosing-function identity of their existing sites. No new
  /// site or event: optional content-free properties on existing rows (a closed size name, an
  /// engine name and counts).
  /// #4528 F1: four new single sites (`onboardingScreenViewed`, `onboardingChoiceMade`,
  /// `onboardingDownloadFinished`, `onboardingFilmFinished`), each a graded registry row with its
  /// checklist answered (per_user_action, keep, about 10-12k rows/month total at 427 installs per
  /// 30 days); `onboardingCompleted` gained the optional `summary:` parameter, which changes its
  /// existing site's identity (same event, same once-per-visit cadence, optional content-free
  /// fields: closed typed values and one Bool). F1 repair (M65): `onboardingChoiceMade` and
  /// `onboardingDownloadFinished` take typed values (`OnboardingTelemetry.Choice`,
  /// `DownloadModel`), which changes those two sites' identities only; same events and rows.
  /// F2b (M68): `onboardingChoiceMade` takes `followedRecommendation: Bool?` (unknown agreement
  /// is omitted, never sent as false); that one site's identity only, same event and row.
  /// D6b (M84): step_completed gains optional polish_ran on the existing Practice result;
  /// one content-free boolean, same event and once-per-visit cadence.
  /// #4578 C6: `appLaunched` gains the optional `speechModelsInstalled:` parameter (closed
  /// `parakeet`/`whisper`/`both`/`none`, omitted while unknown), which changes its existing
  /// site's identity only; same event, same per_launch cadence, no new row.
  /// #4021: one NEW site, `coreAudioReadStuck` for the new `audio.core_audio_read_stuck` row.
  /// Checklist: rare_failure (zero rows on a healthy Mac; at most one `timed_out` and one
  /// `recovered` per abandoned Core Audio lane read, because the lane refuses new reads while one
  /// is stuck; no daily cap is claimed). No existing row carries it: it fires between takes, with
  /// no take. Reader: the #4021 post-release check (timed_out per install per day, recovered
  /// separately, beside the #4599 app-hang outcome metric). Closed `read`/`phase` String tokens
  /// and Int milliseconds only, no device names or UIDs; launch-scoped (no `take_id`); registry
  /// row `keep`.
  /// #4601 C5A: `audioInputResolution` takes `defaultPresent: Bool?`, `enumerationOutcome:
  /// String?` and `bindOutcome: String?` (unknown at a timed-out or refused start is omitted,
  /// never sent as false or `not_attempted`); that one site's identity only, same event, same
  /// per-cold-attempt cadence, no new row or field.
  /// #4601 C8A: `audioInputResolution` takes `skippedDefaultTransport: String?` (a closed
  /// transport label, only when Auto bypassed a proven non-microphone default; omitted
  /// otherwise); that one site's identity only, same event and cadence, no new row. The
  /// audio-unit lane's stuck jobs reuse the existing `coreAudioReadStuck` site (new closed
  /// `read` tokens), so no new site.
  /// #4845: one new event, `onboarding.skip_ahead`, at one site (`TelemetryService.onboardingSkipAhead`),
  /// graded in its own registry row (per_user_action, keep; at most 3 per Setup visit, latched by
  /// OnboardingCoordinator). No existing site moved. Then `onboarding.abandoned`'s one site
  /// (`TelemetryService.onboardingAbandoned`) gained the optional `skipAhead:` summary argument:
  /// same site, same once-per-visit cadence, two more properties (`skip_ahead_offered`,
  /// `offer_to_first_delivery_seconds`, `setup_visit_id`), and `onboardingSkipAhead` gained the
  /// same `visit:` key (same site, same cadence).
  /// #5003: the #4565 `guided_tour` site (`trackGuidedTour`) was removed with the tour before any
  /// release (founder 2026-11-25); its registry row went with it.
  /// #4937: `livePreviewOutcome` gained `error:` and `unclaimed:` (existing `live_preview.outcome`
  /// site, same cadence): closed `error_domain`, Int `error_code`, Bool; registry row unchanged.
  /// #5167: `livePreviewOutcome` lost `unclaimed:` again (same site, same cadence; previews never
  /// take Apple's locale claim now); registry row unchanged.
  /// #4934: `coreAudioReadStuck` gained `releaseStep:`, `refusedWhileStuck:`, native
  /// `stop/uninitialize/disposeOSStatus`, `skippedDispose:`, and `openOutcome/Step/OSStatus:`
  /// (same single site, event, and cadence; closed strings/Int/Bool only, no device names or UIDs).
  /// #5075: `quickAddResolved` gained `saveKind:` (existing `quick_add.resolved` site, same
  /// once-per-panel cadence): optional fixed token `save_kind`; registry row unchanged.
  /// #5109: `hotkeyPressed` gained `recordRole:` and `dictationCompleted`/`dictationTerminal`
  /// gained `polishIntent:` (existing sites, same cadences; closed strings only, no key codes or
  /// content; registry rows unchanged).
  /// #4930 phase 2: `dictationCompleted`/`reportDictationCompleted` gained `historyCommitQueueMs:`
  /// and `historyCommitMs:` (existing single site, same per-take cadence; optional Int ms
  /// properties, no content or paths, `take_id` unchanged, zero new rows).
  /// #5140: two new single-site events, `live_preview.pack_install` (per_user_action) and
  /// `live_preview.pack_missing` (rare_failure, once per language per run), both `keep`.
  /// #4532: `permissionStatus` gains `healID:` (property `heal_id`, a random id per Accessibility
  /// repair, omitted when nil), which changes that one site's enclosing-function identity. Same
  /// event, same single site. New `context` values ride it, all user-triggered and bounded: the
  /// repair's `reset`/`reset_failed`, `stuck` once per stuck episode, and `relaunch`,
  /// `relaunch_refused`, `relaunch_cancelled`, `relaunch_fixed`, `relaunch_still_stuck` at most
  /// once per repair restart. No content. The row stays `ungraded`, unchanged. Reader: the #4532
  /// repair funnel query (`posthog-events.md`).
  /// #4923: `permissionStatus` gains `resolvedAfterRelaunch:` (Bool `resolved_after_relaunch`,
  /// omitted when nil), which changes that one site's enclosing-function identity again. Same
  /// event, same single site. On macOS 27.3+ only: `status` gains `limited`; `context=launch` at
  /// most once per launch (first reading limited) and `changed` per real classified change replace
  /// the raw `changed` row there; `context=limited_relaunch` at most once per limited restart. No
  /// content. The row stays `ungraded`, unchanged. Reader: the #4923 weekly query
  /// (`posthog-events.md`).
  /// #5266: `modelDeliveryEvent` gains `intProperties:` (default empty; numeric values sent as
  /// numbers), which changes that one site's enclosing-function identity. Same family, same
  /// single site, no new event. `model_delivery.attempt_completed` gains seven additive fields
  /// (five strings omitted when unknown, `resumed` an always-present String, `parallel_files` an Int); cadence unchanged, no new
  /// row/month. The row stays `ungraded`, with its reader now named (the #5266 second-CDN query).
  /// #5331: `dictationCompleted` gained `pasteCGEventFailure:` and `pasteModifierClear:`
  /// (existing single site, same per-take cadence; closed labels `paste_cgevent_failure` and
  /// `paste_modifier_clear`, omitted when nil; no content, zero new rows; registry row unchanged
  /// apart from its named reader).
  /// #5393: `llmPolishCompleted` gained `fastPolish:` (existing single site, same per-take
  /// cadence; closed labels `served`, `not_served`, `refused` in `fast_polish`, omitted when no
  /// Faster polish request was made; no content, zero new rows).
  /// #5394: two new events, `chatgpt.sign_in_completed` and `chatgpt.signed_out` (per user action,
  /// one site each, closed labels and a duration, no account data). `llmPolishCompleted` and
  /// `polishFailed` gained `openAIAuth:` (`openai_auth`, OpenAI only, same single sites and cadence).
  /// #5414: `dictationCompleted`, `reportDictationCompleted` and `engineSwitchFailed` gained defaulted parameters (`speech_model`, `asr_incomplete`,
  /// `switched_back`); same single sites and cadence, closed values, zero new rows. Also #5414:
  /// `settings.model_preparing_impression` retired with its one site.
  /// #5498: one new event, `file_import_journey` (per user action, one site, one row per
  /// Transcribe a File attempt; categories, counts, flags and seconds, no content).
  /// #5331 Phase B: `dictationCompleted` gained `pasteKeyWait:` and `pasteKeyWaitMs:` (existing
  /// single site, same per-take cadence; closed labels in `paste_key_wait` and an Int wait time,
  /// omitted when the take never asked to wait; no content, zero new rows; registry row unchanged
  /// apart from its named reader).
  /// #5652: one new per_user_action meeting.note_sent site (`trackMeetingNoteSent`), keep whole;
  /// one row per finished send, update or remove of a meeting note. Closed values and flags
  /// only, no name, folder, title, domain, path or id. No existing row can carry it:
  /// meeting.summary_finished is written before a send exists. Reader: founder and Claude, two
  /// weeks after release.
  /// #5673: `learnJudged` lost `queueWaitMs` and gained `judgeRevision`, which changes the
  /// enclosing-function identity of the same single `custom_words.learn_judged` site. No new site,
  /// no new event, same cadence; one closed token (`dj-1`), String on the wire, no text; registry
  /// row updated.
  static let sitesFingerprint =
    "9e12b933efb971e26097dcc67229e23457052e8be715edb7227314067ad26954"
  /// #4721: `api_key.validation_completed` graded (per_launch, keep) when the launch key check
  /// added `source=launch`; ceiling 106 -> 105. #4930 phase 2: `dictation.completed` graded
  /// (per_take, keep) when it gained the History commit timing fields; ceiling 105 -> 104.
  /// #5414: `settings.model_preparing_impression` retired; ceiling 104 -> 103.
  static let ungradedFingerprint =
    "d8aa6c3f90120715a9defd996dae19863bbf9d3fc7ece398db82633af5f5f565"

  /// The closed cadence vocabulary. Deliberately no `per_chunk`, `per_buffer`, `per_frame`,
  /// `per_second`: an event finer than a take folds into the take's terminal row.
  static let cadences: Set<String> = [
    "per_launch", "per_take", "per_user_action", "per_change", "rare_failure", "periodic",
    "ungraded",
  ]
  static let treatments: Set<String> = ["keep", "sampled", "folded", "ungraded"]

  struct Row: Equatable {
    let event: String
    let cadence: String
    let treatment: String
    let reader: String
    let since: String
    let line: Int
  }

  struct Emitter: Hashable {
    /// Exact event name, or `prefix.*` for an interpolated name.
    let name: String
    let file: String
    let line: Int
    /// Two captures on one line are two sites, so the column is part of the identity.
    let column: Int
    /// The enclosing function (or `<top>`): the stable site identity `sitesFingerprint` pins,
    /// so moving a capture into a different function is a visible change while re-indenting
    /// or reordering inside one is not.
    let function: String
  }

  // MARK: - Scanner

  /// Two passes over one file. Pass 1 learns which functions FORWARD a parameter into a capture
  /// (`postHogLane.capture` or `PostHogSDK.shared.capture`; `emitUpdateStage(_ name:)`); pass 2
  /// collects every direct
  /// capture with a resolvable name plus every call to a forwarder with a literal name.
  final class CaptureVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    let file: String
    /// Function names whose capture argument is one of their own parameters, with the
    /// POSITION of that parameter, so a caller's argument at the same position is read.
    var forwarders: [String: ForwardSlot]
    /// Bare names that map to conflicting positions, within this file or across files.
    var conflictingForwarders: Set<String> = []
    let collect: Bool
    private var functionStack: [FunctionDeclSyntax] = []
    var emitters: Set<Emitter> = []
    var unresolved: [(what: String, line: Int)] = []

    init(
      converter: SourceLocationConverter, file: String, forwarders: [String: ForwardSlot],
      collect: Bool
    ) {
      self.converter = converter
      self.file = file
      self.forwarders = forwarders
      self.collect = collect
      super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
      functionStack.append(node)
      return .visitChildren
    }

    override func visitPost(_ node: FunctionDeclSyntax) {
      functionStack.removeLast()
    }

    private func site(_ node: some SyntaxProtocol) -> (line: Int, column: Int) {
      let location = converter.location(for: node.positionAfterSkippingLeadingTrivia)
      return (location.line, location.column)
    }

    /// `Type.Nested.name(label:label:)`: the type path disambiguates same-named methods
    /// on different types, the labels disambiguate overloads.
    private var enclosingFunction: String {
      guard let function = functionStack.last else {
        return typeStack.joined(separator: ".") + ".<top>"
      }
      let labels = function.signature.parameterClause.parameters.map {
        $0.firstName.text + ":" + $0.type.trimmedDescription
      }
      return (typeStack + [function.name.text + "(" + labels.joined() + ")"]).joined(separator: ".")
    }

    private var typeStack: [String] = []
    private func enterType(_ name: String) -> SyntaxVisitorContinueKind {
      typeStack.append(name)
      return .visitChildren
    }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
      enterType(node.name.text)
    }
    override func visitPost(_ node: StructDeclSyntax) { typeStack.removeLast() }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
      enterType(node.name.text)
    }
    override func visitPost(_ node: ClassDeclSyntax) { typeStack.removeLast() }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
      enterType(node.name.text)
    }
    override func visitPost(_ node: ActorDeclSyntax) { typeStack.removeLast() }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
      enterType(node.name.text)
    }
    override func visitPost(_ node: EnumDeclSyntax) { typeStack.removeLast() }
    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
      // #4930: lane members reached from another file (`Self.shared`, an implicit `capture`)
      // are routes this scan does not follow; the lane stays in its own file.
      if collect, file != TelemetryEmitterRegistryTests.laneFile,
        node.extendedType.trimmedDescription == "PostHogLane"
      {
        unresolved.append(("the PostHog lane extended outside its file", site(node).line))
      }
      return enterType(node.extendedType.trimmedDescription)
    }
    override func visitPost(_ node: ExtensionDeclSyntax) { typeStack.removeLast() }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
      let at = site(node)
      let arguments = Array(node.arguments)
      // #4930: the lane file names no events. Its SDK calls only forward the name a caller
      // passed to `postHogLane.capture`, where that site is counted. Every other capture-shaped
      // call there (any receiver, or a bare `capture(...)`) is reported.
      if file == TelemetryEmitterRegistryTests.laneFile, Self.isCaptureShaped(node.calledExpression)
      {
        if collect, !Self.isLaneForward(node) {
          unresolved.append(
            ("the PostHog lane names no events; capture from TelemetryService", at.line))
        }
        return .visitChildren
      }
      if Self.isPostHogCapture(node.calledExpression) {
        if let first = arguments.first?.expression {
          handleCaptureArgument(first, at: at)
        } else if collect {
          unresolved.append(("`PostHogSDK.shared.capture` called with no event name", at.line))
        }
      } else if collect, let (callee, receiver) = Self.forwarderName(node.calledExpression),
        let slot = forwarders[callee]
      {
        // A forwarder reached through another object (`telemetry.emit(...)`) cannot be
        // attributed by name alone; reported rather than skipped.
        guard receiver == nil else {
          unresolved.append(
            ("forwarder \(callee) called through `\(receiver!)`; call it on self", at.line))
          return .visitChildren
        }
        // The event argument is found by LABEL when the parameter has one, by position
        // otherwise; a defaulted event parameter left out is reported, never assumed.
        let argument: LabeledExprSyntax?
        if let label = slot.label {
          argument = arguments.first { $0.label?.text == label }
        } else if slot.position < arguments.count, arguments[slot.position].label == nil {
          argument = arguments[slot.position]
        } else {
          argument = nil
        }
        if let argument, let name = Self.literalName(argument.expression) {
          emitters.insert(
            Emitter(
              name: name, file: file, line: at.line, column: at.column,
              function: enclosingFunction))
        } else {
          unresolved.append(
            ("forwarder \(callee) called without a literal event name", at.line))
        }
      }
      return .visitChildren
    }

    private func handleCaptureArgument(_ argument: ExprSyntax, at: (line: Int, column: Int)) {
      let line = at.line
      if let name = Self.literalName(argument) {
        if collect {
          emitters.insert(
            Emitter(
              name: name, file: file, line: line, column: at.column, function: enclosingFunction))
        }
        return
      }
      guard let reference = argument.as(DeclReferenceExprSyntax.self),
        let function = functionStack.last
      else {
        if collect { unresolved.append(("capture name is not a literal or identifier", line)) }
        return
      }
      let identifier = reference.baseName.text
      let parameters = Array(function.signature.parameterClause.parameters)
      if let position = parameters.firstIndex(where: {
        ($0.secondName ?? $0.firstName).text == identifier
      }) {
        // A parameter that is ALSO bound locally (`let event = ...` in a nested scope) is
        // not a forwarder any scan can attribute; fail closed rather than guess.
        if Self.localLiteral(named: identifier, in: function) != .none {
          if collect {
            unresolved.append(("`\(identifier)` is a parameter shadowed by a local binding", line))
          }
          return
        }
        // A forwarder: its callers carry the literal and are counted in pass 2.
        let name = function.name.text
        let label = parameters[position].firstName.text
        let slot = ForwardSlot(label: label == "_" ? nil : label, position: position)
        if forwarders[name] == .conflicting { return }  // marked by pass 1
        if let known = forwarders[name], known != slot { conflictingForwarders.insert(name) }
        forwarders[name] = slot
        return
      }
      switch Self.localLiteral(named: identifier, in: function) {
      case .one(let name):
        if collect {
          emitters.insert(
            Emitter(
              name: name, file: file, line: line, column: at.column, function: enclosingFunction))
        }
      case .none:
        if collect {
          unresolved.append(("`\(identifier)` is not a local `let` string literal", line))
        }
      case .ambiguous:
        if collect {
          unresolved.append(("`\(identifier)` is bound more than once, or is a `var`", line))
        }
      }
    }

    /// A call to a forwarder, bare (`emitUpdateStage(...)`) or on `self` / `Self`
    /// (`self.emitUpdateStage(...)`). Any other receiver is not a forwarder call.
    /// The called name and, when it is reached through something other than `self` /
    /// `Self`, the receiver's spelling (so the caller can refuse it).
    static func forwarderName(_ callee: ExprSyntax) -> (name: String, receiver: String?)? {
      if let reference = callee.as(DeclReferenceExprSyntax.self) {
        return (reference.baseName.text, nil)
      }
      if let member = callee.as(MemberAccessExprSyntax.self) {
        let base = member.base?.trimmedDescription
        let name = member.declName.baseName.text
        if base == nil || base == "self" || base == "Self" { return (name, nil) }
        return (name, base)
      }
      return nil
    }

    /// The singleton may only ever be the receiver of a member access (`.capture`, `.flush`,
    /// `.register`, ...). Stored, passed or returned, it becomes an alias whose `.capture`
    /// calls this scan cannot attribute, so the escape itself is reported.
    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
      guard collect else { return .visitChildren }
      if Self.isSingleton(ExprSyntax(node)), node.parent?.is(MemberAccessExprSyntax.self) != true {
        unresolved.append(
          ("`PostHogSDK.shared` escapes into an alias; call it directly", site(node).line))
      }
      // Module-qualified `PostHog.PostHogSDK` used other than as the base of `.shared`.
      if node.declName.baseName.text == "PostHogSDK", Self.isSDKType(ExprSyntax(node)),
        node.parent?.as(MemberAccessExprSyntax.self)?.declName.baseName.text != "shared"
      {
        unresolved.append(("`PostHogSDK` used other than through `.shared`", site(node).line))
      }
      if file == TelemetryEmitterRegistryTests.laneFile, node.declName.baseName.text == "capture",
        node.base != nil, node.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.id != node.id
      {
        unresolved.append(("a `capture` method used as a value in the PostHog lane", site(node).line))
      }
      if let base = node.base, Self.isLane(base), node.declName.baseName.text == "capture",
        node.parent?.is(FunctionCallExprSyntax.self) != true
      {
        unresolved.append(("lane `capture` used as a function value", site(node).line))
      }
      if Self.isLane(ExprSyntax(node)), Self.laneEscapes(node) {
        unresolved.append(("the PostHog lane escapes into an alias; call it directly", site(node).line))
      }
      // `PostHogSDK.shared.capture` as a VALUE (stored, passed) is a capture path whose
      // later calls carry no literal; only the callee position of a call is recognised.
      if let base = node.base, Self.isSingleton(base),
        node.declName.baseName.text == "capture",
        node.parent?.is(FunctionCallExprSyntax.self) != true
      {
        unresolved.append(
          ("`PostHogSDK.shared.capture` used as a function value", site(node).line))
      }
      return .visitChildren
    }

    /// `PostHogSDK.shared` matched by TOKENS (trivia such as a comment between them is
    /// ignored), never by source text.
    static func isSingleton(_ expression: ExprSyntax) -> Bool {
      guard let member = expression.as(MemberAccessExprSyntax.self),
        member.declName.baseName.text == "shared",
        let base = member.base
      else { return false }
      return isSDKType(base)
    }

    /// `PostHogSDK` bare, or module-qualified `PostHog.PostHogSDK`.
    static func isSDKType(_ expression: ExprSyntax) -> Bool {
      if let reference = expression.as(DeclReferenceExprSyntax.self) {
        return reference.baseName.text == "PostHogSDK"
      }
      if let member = expression.as(MemberAccessExprSyntax.self),
        member.declName.baseName.text == "PostHogSDK",
        let module = member.base?.as(DeclReferenceExprSyntax.self)
      {
        return module.baseName.text == "PostHog"
      }
      return false
    }

    /// The SDK named in TYPE position (`typealias Client = PostHogSDK`, `let x: PostHogSDK`)
    /// is a second route to the singleton this scan does not follow, so it is reported.
    override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
      if collect, node.name.text == "PostHogLane", file != TelemetryEmitterRegistryTests.laneFile,
        !Self.namesStoredLane(node)
      {
        unresolved.append(("the PostHog lane named as a type outside its stored property", site(node).line))
      }
      if collect, node.name.text == "PostHogSDK" {
        unresolved.append(
          (
            "`PostHogSDK` named as a qualified type; only `PostHogSDK.shared.capture` is scanned",
            site(node).line
          ))
      }
      return .visitChildren
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
      // #4930: outside its file the lane type may be named only where the stored lane is
      // declared or injected (`postHogLane: PostHogLane`); any other binding is an alias.
      if collect, node.name.text == "PostHogLane", file != TelemetryEmitterRegistryTests.laneFile,
        !Self.namesStoredLane(node)
      {
        unresolved.append(("the PostHog lane named as a type outside its stored property", site(node).line))
      }
      if collect, node.name.text == "PostHogSDK" {
        unresolved.append(
          (
            "`PostHogSDK` named as a type; only `PostHogSDK.shared.capture` is scanned",
            site(node).line
          ))
      }
      return .visitChildren
    }

    /// Any other spelling of the SDK type as a value (`PostHogSDK()`, `PostHogSDK.self`, a
    /// second instance) is a capture path this scan cannot see, so it is reported too.
    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
      // #4930: a bare `capture` method value inside the lane (`let send = capture`).
      if collect, file == TelemetryEmitterRegistryTests.laneFile, node.baseName.text == "capture",
        node.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.id != node.id,
        node.parent?.as(MemberAccessExprSyntax.self)?.declName.id != node.id
      {
        unresolved.append(("a `capture` method used as a value in the PostHog lane", site(node).line))
      }
      if collect, node.baseName.text == "postHogLane",
        node.parent?.as(MemberAccessExprSyntax.self)?.declName.id != node.id,
        Self.laneEscapes(node)
      {
        unresolved.append(("the PostHog lane escapes into an alias; call it directly", site(node).line))
      }
      if collect, node.baseName.text == "PostHogSDK" {
        let parent = node.parent?.as(MemberAccessExprSyntax.self)
        // As the MEMBER of `PostHog.PostHogSDK` this node is owned by the member-access
        // visitor above; only a bare base reference is judged here.
        let isMemberName = parent?.base?.as(DeclReferenceExprSyntax.self)?.id != node.id
        let viaShared = parent?.declName.baseName.text == "shared"
        if parent == nil || (!isMemberName && !viaShared) {
          unresolved.append(("`PostHogSDK` used other than through `.shared`", site(node).line))
        }
      }
      return .visitChildren
    }

    /// `PostHogSDK.shared.capture`, spelled exactly as the sanitizer seam expects, or the
    /// `TelemetryService` lane every app capture goes through since #4930 (`postHogLane.capture`,
    /// bare or on `self`).
    static func isPostHogCapture(_ callee: ExprSyntax) -> Bool {
      guard let member = callee.as(MemberAccessExprSyntax.self),
        member.declName.baseName.text == "capture",
        let base = member.base
      else { return false }
      return isSingleton(base) || isLane(base)
    }

    /// `postHogLane`, `<anything>.postHogLane` or `PostHogLane.shared`, matched by tokens.
    static func isLane(_ expression: ExprSyntax) -> Bool {
      if let reference = expression.as(DeclReferenceExprSyntax.self) {
        return reference.baseName.text == "postHogLane"
      }
      if let member = expression.as(MemberAccessExprSyntax.self) {
        let name = member.declName.baseName.text
        // The stored lane reached through ANY receiver (`self`, `self?`,
        // `TelemetryService.shared`, another instance) is the lane.
        if name == "postHogLane", member.base != nil { return true }
        // `self.postHogLane`, or `self?.postHogLane` inside a `[weak self]` closure.
        let receiver =
          member.base?.as(DeclReferenceExprSyntax.self)
          ?? member.base?.as(OptionalChainingExprSyntax.self)?.expression.as(
            DeclReferenceExprSyntax.self)
        // `EnviousWisprServices.PostHogLane.shared`, the module-qualified singleton.
        if name == "shared", let typeAccess = member.base?.as(MemberAccessExprSyntax.self),
          typeAccess.declName.baseName.text == "PostHogLane",
          typeAccess.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "EnviousWisprServices"
        {
          return true
        }
        guard let receiver else { return false }
        return (name == "postHogLane" && receiver.baseName.text == "self")
          || (name == "shared" && receiver.baseName.text == "PostHogLane"
            && member.base?.is(DeclReferenceExprSyntax.self) == true)
      }
      return false
    }

    /// The lane may only be the receiver of a member call (`.capture`, `.flush`, `.sync`,
    /// `.async`). Anywhere else (bound, assigned, passed, returned) it becomes an alias whose
    /// `.capture` calls this scan cannot attribute, so it is reported. The one allowed shape is
    /// setting the stored lane in an initializer. This guard is for a session that forgets,
    /// not one that evades on purpose; review owns deliberate evasion.
    static func laneEscapes(_ node: some SyntaxProtocol) -> Bool {
      if let member = node.parent?.as(MemberAccessExprSyntax.self),
        member.base?.id == node.id
      {
        return false
      }
      return !isLaneStoreAssignment(node)
    }

    /// The type of `postHogLane` in a stored-property binding or a parameter of that name.
    static func namesStoredLane(_ node: some TypeSyntaxProtocol) -> Bool {
      if let binding = node.parent?.as(TypeAnnotationSyntax.self)?.parent?.as(PatternBindingSyntax.self) {
        return binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "postHogLane"
      }
      if let parameter = node.parent?.as(FunctionParameterSyntax.self) {
        return (parameter.secondName ?? parameter.firstName).text == "postHogLane"
      }
      return false
    }

    /// `x.capture(...)` on any receiver, or a bare `capture(...)`.
    static func isCaptureShaped(_ callee: ExprSyntax) -> Bool {
      if let member = callee.as(MemberAccessExprSyntax.self) {
        return member.declName.baseName.text == "capture"
      }
      return callee.as(DeclReferenceExprSyntax.self)?.baseName.text == "capture"
    }

    /// The lane's forwarding shape: the call's first argument is the first parameter of either
    /// the closure passed as `capture:` (the `SDK.live` seam) or the lane's own `capture`
    /// method, with the call as the only statement of every closure in between and no local
    /// rebinding of that name in the method.
    static func isLaneForward(_ call: FunctionCallExprSyntax) -> Bool {
      guard let name = call.arguments.first?.expression.as(DeclReferenceExprSyntax.self)?
        .baseName.text
      else { return false }
      var ancestor = call.parent
      while let current = ancestor {
        if let closure = current.as(ClosureExprSyntax.self) {
          guard closure.statements.count == 1,
            closure.statements.first?.item.as(FunctionCallExprSyntax.self)?.id == call.id
          else { return false }
          guard let signature = closure.signature else {
            ancestor = current.parent  // a bare hop such as `queue.async { ... }`, no capture list
            continue
          }
          guard signature.capture == nil, let clause = signature.parameterClause else {
            return false
          }
          guard closure.parent?.as(LabeledExprSyntax.self)?.label?.text == "capture" else {
            return false
          }
          switch clause {
          case .simpleInput(let names):
            return names.first?.name.text == name
          case .parameterClause(let parameters):
            return parameters.parameters.first.map { ($0.secondName ?? $0.firstName).text } == name
          @unknown default:
            return false
          }
        }
        if let function = current.as(FunctionDeclSyntax.self) {
          guard function.name.text == "capture",
            let first = function.signature.parameterClause.parameters.first,
            (first.secondName ?? first.firstName).text == name
          else { return false }
          return localLiteral(named: name, in: function) == .none
        }
        ancestor = current.parent
      }
      return false
    }

    /// The stored lane being set in an initializer: `postHogLane = <value>` or
    /// `self.postHogLane = <value>`, where `node` is the assigned name or the whole value.
    static func isLaneStoreAssignment(_ node: some SyntaxProtocol) -> Bool {
      // The elements of `a = b` sit in an `ExprListSyntax` under the `SequenceExprSyntax`.
      guard node.parent?.is(ExprListSyntax.self) == true,
        let sequence = node.parent?.parent?.as(SequenceExprSyntax.self)
      else { return false }
      let elements = Array(sequence.elements)
      guard elements.count == 3, elements[1].is(AssignmentExprSyntax.self) else { return false }
      let target = elements[0]
      let storesLane =
        target.as(DeclReferenceExprSyntax.self)?.baseName.text == "postHogLane"
        || (target.as(MemberAccessExprSyntax.self).map {
          $0.declName.baseName.text == "postHogLane"
            && $0.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "self"
        } ?? false)
      guard storesLane, node.id == elements[0].id || node.id == elements[2].id else { return false }
      var ancestor = sequence.parent
      while let current = ancestor {
        if current.is(InitializerDeclSyntax.self) { return true }
        ancestor = current.parent
      }
      return false
    }

    /// The event name from a string literal. Segments after the first interpolation are
    /// dropped and the name becomes a family (`eg1.*`); a leading interpolation is
    /// unresolvable and returns nil.
    static func literalName(_ expression: ExprSyntax) -> String? {
      guard let literal = expression.as(StringLiteralExprSyntax.self) else { return nil }
      var prefix = ""
      for segment in literal.segments {
        switch segment {
        case .stringSegment(let text):
          prefix += text.content.text
        case .expressionSegment:
          guard prefix.hasSuffix(".") else { return nil }
          return prefix + "*"
        @unknown default:
          return nil
        }
      }
      return prefix.isEmpty ? nil : prefix
    }

    /// Positional, in declaration order, so an index here is an argument index at a call.
    static func parameterNames(of function: FunctionDeclSyntax) -> [String] {
      function.signature.parameterClause.parameters.map {
        ($0.secondName ?? $0.firstName).text
      }
    }

    enum LocalBinding: Equatable {
      case one(String)
      case none
      /// Bound more than once in the function, or bound with `var`: which value reaches the
      /// capture is a data-flow question this syntax-only scan refuses to guess.
      case ambiguous
    }

    /// Exactly one `let <identifier> = "<literal>"` in the function body.
    static func localLiteral(named identifier: String, in function: FunctionDeclSyntax)
      -> LocalBinding
    {
      guard let body = function.body else { return .none }
      let finder = LocalLiteralFinder(identifier: identifier)
      finder.walk(body)
      if finder.bindings > 1 || finder.mutable { return .ambiguous }
      // One binding whose initializer is not a literal (`let event = makeEvent()`) is a
      // binding all the same: never `.none`, which would let a parameter of the same name
      // be read as a forwarder.
      if finder.bindings == 1 { return finder.found.map { .one($0) } ?? .ambiguous }
      return .none
    }

    final class LocalLiteralFinder: SyntaxVisitor {
      let identifier: String
      var found: String?
      var bindings = 0
      var mutable = false
      init(identifier: String) {
        self.identifier = identifier
        super.init(viewMode: .sourceAccurate)
      }
      /// EVERY binding of the identifier counts: `let`, `var`, `for ... in`, `if let`,
      /// `case let`, a closure parameter. Only a lone `let` with a literal initializer
      /// resolves; anything else is ambiguous.
      override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        guard node.identifier.text == identifier else { return .visitChildren }
        bindings += 1
        guard let binding = node.parent?.as(PatternBindingSyntax.self),
          let declaration = binding.parent?.parent?.as(VariableDeclSyntax.self)
        else {
          mutable = true  // a `for`, `if let`, `case let` or other non-declaration binding
          return .visitChildren
        }
        if declaration.bindingSpecifier.tokenKind != .keyword(.let) { mutable = true }
        if let value = binding.initializer?.value,
          let name = CaptureVisitor.literalName(value)
        {
          found = name
        }
        return .visitChildren
      }
      override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == identifier {
          bindings += 1
          mutable = true
        }
        return .visitChildren
      }
      override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind {
        if (node.secondName ?? node.firstName).text == identifier {
          bindings += 1
          mutable = true
        }
        return .visitChildren
      }
    }
  }

  /// Where a forwarder's event parameter sits: its label (nil for `_`) and its position.
  struct ForwardSlot: Equatable {
    let label: String?
    let position: Int
    static let conflicting = ForwardSlot(label: nil, position: Int.max)
  }

  struct Unresolved {
    let file: String
    let line: Int
    let what: String
  }

  /// Pass 1 over every file learns the forwarders; pass 2 over every file collects with the
  /// union, so a forwarder declared in one file and called from another still resolves.
  static func scan(
    sources: [(file: String, source: String)], preparedTrees: [String: SourceFileSyntax] = [:]
  ) -> (
    emitters: Set<Emitter>, unresolved: [Unresolved]
  ) {
    let parsed = sources.map {
      (file: $0.file, tree: preparedTrees[$0.file] ?? CachedSwiftParser.parse(source: $0.source))
    }
    var forwarders: [String: ForwardSlot] = [:]
    var conflictingForwarders: Set<String> = []
    for (file, tree) in parsed {
      let discovery = CaptureVisitor(
        converter: SourceLocationConverter(fileName: file, tree: tree), file: file,
        forwarders: [:], collect: false)
      discovery.walk(tree)
      // Two forwarders sharing a bare name with the event in different positions: no
      // syntax-only attribution is safe, so every call to that name is reported.
      conflictingForwarders.formUnion(discovery.conflictingForwarders)
      for (name, slot) in discovery.forwarders {
        if let known = forwarders[name], known != slot { conflictingForwarders.insert(name) }
        forwarders[name] = slot
      }
    }
    for name in conflictingForwarders {
      forwarders[name] = .conflicting  // no argument satisfies it: every call is unresolved
    }
    var emitters: Set<Emitter> = []
    var unresolved: [Unresolved] = []
    for (file, tree) in parsed {
      let collector = CaptureVisitor(
        converter: SourceLocationConverter(fileName: file, tree: tree), file: file,
        forwarders: forwarders, collect: true)
      collector.walk(tree)
      emitters.formUnion(collector.emitters)
      unresolved.append(
        contentsOf: collector.unresolved.map {
          Unresolved(file: file, line: $0.line, what: $0.what)
        })
    }
    return (emitters, unresolved)
  }

  /// Run once per process and shared by every member that reads the tree.
  static let cachedScan: Result<(emitters: Set<Emitter>, unresolved: [Unresolved]), Error> =
    Result { try scanSources() }

  static func scanSources() throws -> (emitters: Set<Emitter>, unresolved: [Unresolved]) {
    let root = RepoRoot.url.path
    let dir = RepoRoot.sourceURL(sourcesDir)
    // A traversal error or a symlink would otherwise be a silent hole in the scan: the
    // walker skips what it cannot read and does not follow links, and every registered
    // emitter it did reach would keep the suite green. Both are recorded as failures.
    guard
      let walker = FileManager.default.enumerator(
        at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey],
        errorHandler: { url, error in
          Issue.record("cannot enumerate \(url.path): \(error)")
          return true
        })
    else {
      Issue.record("cannot enumerate \(dir.path)")
      return ([], [])
    }
    var sources: [(file: String, source: String)] = []
    var preparedTrees: [String: SourceFileSyntax] = [:]
    for case let url as URL in walker {
      let relative = String(url.path.dropFirst(root.count + 1))
      if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
        Issue.record("\(relative) is a symlink; the scan does not follow links, so it refuses one")
        continue
      }
      guard url.pathExtension == "swift" else { continue }
      let prepared = try CachedSwiftParser.snapshot(at: url)
      sources.append((relative, prepared.source))
      preparedTrees[relative] = prepared.tree
    }
    return scan(sources: sources.sorted { $0.file < $1.file }, preparedTrees: preparedTrees)
  }

  /// The event names `TelemetryVolumePolicy.sampledDecision` switches on: string literals
  /// used as `case` patterns inside THAT function's body only. A name in a comment, an
  /// unrelated constant, or another switch (`decide`) is not a sampling case.
  static func policyCaseNames() throws -> Set<String> {
    let source = try String(contentsOf: RepoRoot.sourceURL(policyFile), encoding: .utf8)
    let locator = FunctionBodyLocator(name: "sampledDecision")
    locator.walk(CachedSwiftParser.parse(source: source))
    guard let body = locator.body else {
      Issue.record("\(policyFile) must declare `sampledDecision`")
      return []
    }
    // Discovery and collection are separate visitors on purpose: the collector never sees
    // anything outside the located body, so a switch in an initializer, an accessor or a
    // closure elsewhere in the file cannot contribute a case.
    let collector = CaseLiteralFinder(viewMode: .sourceAccurate)
    collector.walk(body)
    return collector.names
  }

  final class FunctionBodyLocator: SyntaxVisitor {
    let name: String
    var body: CodeBlockSyntax?
    init(name: String) {
      self.name = name
      super.init(viewMode: .sourceAccurate)
    }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
      if node.name.text == name, body == nil { body = node.body }
      return .skipChildren
    }
  }

  /// Only the cases of the `switch` whose subject is `event` count: a nested switch on a
  /// property value (`case "success"`) inside one arm is not an event name.
  final class CaseLiteralFinder: SyntaxVisitor {
    var names: Set<String> = []
    override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
      guard node.subject.as(DeclReferenceExprSyntax.self)?.baseName.text == "event" else {
        return .skipChildren
      }
      for element in node.cases {
        guard let switchCase = element.as(SwitchCaseSyntax.self),
          let label = switchCase.label.as(SwitchCaseLabelSyntax.self)
        else { continue }
        for item in label.caseItems {
          if let expression = item.pattern.as(ExpressionPatternSyntax.self),
            let name = CaptureVisitor.literalName(expression.expression)
          {
            names.insert(name)
          }
        }
      }
      return .skipChildren
    }
  }

  // MARK: - Registry

  static func registryRows() throws -> [Row] {
    let source = try String(contentsOf: RepoRoot.sourceURL(registryFile), encoding: .utf8)
    var rows: [Row] = []
    for (index, raw) in source.components(separatedBy: "\n").enumerated() {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty || line.hasPrefix("#") { continue }
      let columns = raw.components(separatedBy: "\t")
      guard columns.count == 5 else {
        let message =
          "\(registryFile):\(index + 1) has \(columns.count) tab-separated columns, expected 5 "
          + "(event, cadence, treatment, reader, since)"
        Issue.record(Comment(rawValue: message))
        continue
      }
      rows.append(
        Row(
          event: columns[0], cadence: columns[1], treatment: columns[2], reader: columns[3],
          since: columns[4], line: index + 1))
    }
    return rows
  }

  static let checklist = """
    A new PostHog emitter needs a row in \(registryFile) (event, cadence, treatment, reader, \
    since) and the checklist in .claude/rules/telemetry-contract.md answered first: how often \
    per install, rows per month against the live budget, who reads it, whether an existing row \
    can carry it, numbers as numbers, privacy, take_id. Cadence finer than per_take is not a \
    value: fold it into the take's terminal row.
    """

  // MARK: - Tests

  @Test("the scanner resolves literal, local-let, interpolated and forwarded names")
  func scannerPositiveControl() {
    let source = """
      enum Fixture {
        func a() { PostHogSDK.shared.capture("one.literal", properties: [:]) }
        func b() {
          let event = "two.local"
          PostHogSDK.shared.capture(event, properties: [:])
        }
        func c(name: String) { PostHogSDK.shared.capture("three.\\(name)") }
        func forward(_ name: String, v: String) { PostHogSDK.shared.capture(name) }
        func d() { forward("four.forwarded", v: "x") }
        func e() { forward(dynamic, v: "x") }
        func f() { Other.shared.capture("not.posthog") }
        func g() { self.forward("five.self_forwarded", v: "x") }
        func second(v: String, event: String) { PostHogSDK.shared.capture(event) }
        func h() { second(v: "not_the_event", event: "six.second_position") }
        func i() {
          let event = "seven.shadowed"
          if true { let event = "seven.other" }
          PostHogSDK.shared.capture(event)
        }
        func j() {
          var event = "eight.mutable"
          PostHogSDK.shared.capture(event)
        }
        func m() {
          let client = PostHogSDK.shared
          client.capture("hidden.alias")
        }
        func n() { PostHogSDK().capture("hidden.instance") }
        func o() { PostHogSDK.shared.flush() }
        func p() { let f = PostHogSDK.shared.capture; f("hidden.value") }
        typealias Client = PostHogSDK
        typealias Qualified = PostHog.PostHogSDK
        func q() { PostHogSDK /* c */ .shared.capture("eleven.trivia") }
        func r() { PostHogSDK.shared.capture("twelve.a"); PostHogSDK.shared.capture("twelve.a") }
        func defaulted(_ name: String = "hidden.default") { PostHogSDK.shared.capture(name) }
        func s() { defaulted() }
        func t() {
          let event = "thirteen.registered"
          for event in ["hidden.loop"] { PostHogSDK.shared.capture(event) }
        }
        func u() { PostHog.PostHogSDK.shared.capture("fourteen.qualified") }
        func v() { let c = PostHog.PostHogSDK.shared; c.capture("hidden.qualified_alias") }
        func clash(v: String, event: String) { PostHogSDK.shared.capture(event) }
        func w() { clash(v: "x", event: "hidden.conflict_a") }
        func y() { other.forward("hidden.foreign", v: "x") }
        func emit(event: String = "hidden.default_labelled", source: String) {
          PostHogSDK.shared.capture(event)
        }
        func z() { emit(source: "x"); emit(event: "fifteen.labelled", source: "y") }
        func shadowed(event: String) {
          if true { let event = "hidden.shadow"; PostHogSDK.shared.capture(event) }
        }
        func aa() { shadowed(event: "hidden.through_shadow") }
        func computed(event: String) {
          if true { let event = makeEvent(); PostHogSDK.shared.capture(event) }
        }
        func ab() { computed(event: "hidden.through_computed") }
        func ac() { postHogLane.capture("sixteen.lane"); self.postHogLane.capture("seventeen.self") }
        func ad() { PostHogLane.shared.capture("eighteen.lane_shared") }
        func ae() { let lane = postHogLane; lane.capture("hidden.lane_alias") }
        func af() { var lane: PostHogLane; lane = PostHogLane.shared; lane.capture("hidden.assign") }
        func ag() { let lane: PostHogLane = .shared; lane.capture("hidden.typed") }
        func ah() { let lane: EnviousWisprServices.PostHogLane = .shared; lane.capture("hidden.qualified") }
        func ai() { Task { [weak self] in self?.postHogLane.capture("twentytwo.weak_self") } }
        func aj() { EnviousWisprServices.PostHogLane.shared.capture("twentythree.qualified_call") }
        static func ak() { TelemetryService.shared.postHogLane.capture("twentyfour.via_shared") }
      }
      struct Twin {
        func clash(event: String, v: String) { PostHogSDK.shared.capture(event) }
        func x() { clash(event: "hidden.conflict_b", v: "x") }
        init() { let lane = PostHogLane.shared; lane.capture("hidden.init_alias") }
      }
      extension PostHogLane {
        func elsewhere() { capture("hidden.extension") }
      }
      """
    let other = """
      enum Elsewhere {
        func k() { self.forward("nine.cross_file", v: "x") }
        func l() { PostHogSDK.shared.capture("ten.other_file") }
      }
      """
    let laneSource = """
      final class PostHogLane {
        private static let live = SDK(capture: { event, timestamp in PostHogSDK.shared.capture(event) })
        func capture(_ event: String) { queue.async { sdk.capture(event, nil, t) } }
        func batch(_ events: [String]) { events.forEach { event in PostHogSDK.shared.capture(event) } }
        func extra() { PostHogSDK.shared.capture("hidden.lane_literal") }
        func local() { let event = "hidden.lane_local"; PostHogSDK.shared.capture(event) }
        func adapter() { sdk.capture("hidden.lane_adapter", nil, Date()); sdk.capture(event, nil, t) }
        static let other = SDK(capture: { event, t in
          if event == "a" { let event = "hidden.renamed"; PostHogSDK.shared.capture(event) }
        })
        func startup() { capture("hidden.implicit") }
        func send() { let send = sdk.capture; send("hidden.method_value", nil, t) }
        func bare() { let send = capture; send("hidden.bare_value", nil) }
        func capture(_ event: String, _ x: Int) { queue.async { [event = normalize(event)] in sdk.capture(event, nil, t) } }
      }
      """
    let result = Self.scan(sources: [
      (file: "Fixture.swift", source: source), (file: "Elsewhere.swift", source: other),
      (file: Self.laneFile, source: laneSource),
    ])
    #expect(
      Set(result.emitters.map(\.name)) == [
        "one.literal", "two.local", "three.*", "four.forwarded", "five.self_forwarded",
        "six.second_position", "nine.cross_file", "ten.other_file", "eleven.trivia",
        "twelve.a", "fourteen.qualified", "fifteen.labelled", "sixteen.lane", "seventeen.self",
        "eighteen.lane_shared", "twentytwo.weak_self", "twentythree.qualified_call",
        "twentyfour.via_shared",
      ])
    #expect(
      result.emitters.filter { $0.name == "twelve.a" }.count == 2,
      "two captures on one line are two sites")
    #expect(
      result.emitters.first { $0.name == "ten.other_file" }?.file == "Elsewhere.swift",
      "an emitter reports the file it lives in")
    #expect(
      result.emitters.first { $0.name == "one.literal" }?.function == "Fixture.a()",
      "the site identity is the type path plus the function and its labels")
    let unresolvedMessage =
      "`forward(dynamic)`, the shadowed `event`, the `var event`, the stored singleton, the "
      + "second instance, the function value, the typealias, the defaulted forwarder and the "
      + "loop-shadowed `event` and the aliased lane must be reported, not dropped or guessed: "
      + "\(result.unresolved)"
    #expect(result.unresolved.count == 35, Comment(rawValue: unresolvedMessage))
    #expect(
      result.unresolved.filter { $0.what.hasPrefix("the PostHog lane names no events") }.count == 8,
      "every capture in the lane file except its two forwarding calls is reported")
    #expect(
      !result.emitters.contains { $0.name.hasPrefix("hidden.") },
      "an aliased capture is never counted as a registered emitter")
  }

  @Test("every capture name under Sources resolves")
  func everyCaptureNameResolves() throws {
    let result = try Self.cachedScan.get()
    #expect(
      result.unresolved.isEmpty,
      """
      \(result.unresolved.count) capture(s) whose event name this suite cannot read. Pass a \
      string literal, a local `let` literal, or a forwarder parameter:
      \(result.unresolved.map { "  \($0.file):\($0.line) \($0.what)" }.joined(separator: "\n"))
      """)
    #expect(
      result.emitters.count > 80,
      "found \(result.emitters.count) emitters; refusing to treat that as the whole tree")
  }

  @Test("every emitter has a registry row, and every row names a live emitter")
  func registryMatchesEmitters() throws {
    let emitters = try Self.cachedScan.get().emitters
    let rows = try Self.registryRows()
    let emitted = Set(emitters.map(\.name))
    let registered = Set(rows.map(\.event))

    let unregistered = emitters.filter { !registered.contains($0.name) }.sorted {
      $0.line < $1.line
    }
    #expect(
      unregistered.isEmpty,
      """
      \(unregistered.count) emitter(s) with no registry row:
      \(unregistered.map { "  \($0.file):\($0.line) \($0.name)" }.joined(separator: "\n"))

      \(Self.checklist)
      """)

    let stale = rows.filter { !emitted.contains($0.event) }
    #expect(
      stale.isEmpty,
      """
      \(stale.count) registry row(s) name no live emitter. Retiring an event means deleting its \
      row (and marking its knowledge row RETIRED):
      \(stale.map { "  \(Self.registryFile):\($0.line) \($0.event)" }.joined(separator: "\n"))
      """)

    let duplicates = Dictionary(grouping: rows, by: \.event).filter { $0.value.count > 1 }
    #expect(duplicates.isEmpty, "duplicate rows: \(duplicates.keys.sorted())")

    // A mistyped or renamed `case` in `sampledDecision` would silently sample nothing and
    // retain the real event at 100%; every policy case must name a live emitter.
    let orphanCases = try Self.policyCaseNames().subtracting(emitted).sorted()
    #expect(
      orphanCases.isEmpty,
      "\(Self.policyFile) samples \(orphanCases), which no emitter sends; fix the case")
  }

  @Test("every row is well formed and its treatment is real")
  func rowsAreWellFormed() throws {
    let rows = try Self.registryRows()
    let policyCases = try Self.policyCaseNames()
    #expect(
      policyCases.contains("hotkey.pressed"),
      "positive control: the policy's own `case \"hotkey.pressed\"` must be readable")
    for row in rows {
      let at = "\(Self.registryFile):\(row.line) \(row.event)"
      let cadenceMessage =
        "\(at): cadence `\(row.cadence)` is not one of \(Self.cadences.sorted()). Finer than "
        + "per_take is not a value; fold into the take's terminal row."
      #expect(Self.cadences.contains(row.cadence), Comment(rawValue: cadenceMessage))
      #expect(
        Self.treatments.contains(row.treatment),
        "\(at): treatment `\(row.treatment)` is not one of \(Self.treatments.sorted())")
      #expect(
        (row.cadence == "ungraded") == (row.treatment == "ungraded"),
        "\(at): `ungraded` applies to cadence and treatment together")
      if row.cadence != "ungraded" {
        #expect(
          !row.reader.isEmpty && row.reader != "-",
          "\(at): a graded row names its reader, or `none: <why>`")
        #expect(
          row.since.hasPrefix("#"), "\(at): `since` names the issue that graded the row")
      }
      if row.treatment == "sampled" {
        #expect(
          policyCases.contains(row.event),
          "\(at): declared sampled, but \(Self.policyFile) has no `case` for it")
      }
      if row.cadence != "ungraded", policyCases.contains(row.event) {
        #expect(
          row.treatment == "sampled",
          "\(at): \(Self.policyFile) samples this event, so a graded row must say `sampled`")
      }
      #expect(
        row.event.hasSuffix(".*") || !row.event.contains("*"),
        "\(at): a family row is `prefix.*` and nothing else")
    }
  }

  @Test("the number of call sites per event is frozen; a new site re-answers the checklist")
  func callSitesAreFrozen() throws {
    let emitters = try Self.cachedScan.get().emitters
    // Identity is (event, file, enclosing function, count within that function): a capture
    // MOVED into a hotter function changes it, a line or column shuffle does not.
    let counts = Dictionary(
      grouping: emitters, by: { "\($0.name)\t\($0.file)\t\($0.function)" }
    ).mapValues(\.count)
    let lines = counts.map { "\($0.key)\t\($0.value)" }
    let actual = Self.fingerprint(lines)
    #expect(
      actual == Self.sitesFingerprint,
      """
      The set of (event, file, function, site count) changed. A new or moved call site for a \
      registered event fires at that site's cadence, which the registry row does not \
      describe: answer the checklist for the site (or fold it), then set `sitesFingerprint` \
      to \(actual).
      Sites now: \(lines.sorted().joined(separator: ", "))
      """)
  }

  static func fingerprint(_ names: [String]) -> String {
    let joined = names.sorted().joined(separator: "\n")
    return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  @Test("the grandfathered set is frozen by count and by identity, and only shrinks")
  func ungradedOnlyRatchetsDown() throws {
    let names = try Self.registryRows().filter { $0.cadence == "ungraded" }.map(\.event)
    #expect(
      names.count == Self.ungradedCeiling,
      """
      \(names.count) ungraded rows, ceiling \(Self.ungradedCeiling). A NEW emitter is never \
      ungraded: give it a cadence, a treatment, a reader and its issue. When you grade an old \
      row, lower `ungradedCeiling` to match in the same change; slack is a free slot.
      """)
    let actual = Self.fingerprint(names)
    #expect(
      actual == Self.ungradedFingerprint,
      """
      The set of ungraded event names changed (same count or not). Swapping a retired row for \
      a new `ungraded` row is not grading. If this change GRADES or RETIRES an old row, set \
      `ungradedFingerprint` to \(actual) and `ungradedCeiling` to \(names.count).
      """)
  }
}
