# Issue #4934 — Decouple stuck microphone release, eliminate built-in false notices, and harden stale AUHAL hygiene — 2026-11-28

GitHub issue: `#4934` (folds `#4631` built-in false `mic_not_responding`). Parent / epic: `#317` (user-visible reliability bug; ownership & module placement also cross-checked against `docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md`). Tier: `LARGE` (touches `EnviousWisprAudio`, `EnviousWisprPipeline`, `EnviousWisprServices`, `EnviousWisprAppKit`, telemetry registry, and unit-test suites; includes Architecture DoD). Status: `DRAFT` (Gate 1 APPROVED by founder 2026-11-28; production + local baselines locked; revised after Codex Step 4 Coverage + Step 5 Grounded Review R1 — ready for Round 2).

## Preface — Lane + Live UAT declaration

**Lane:** Code

**Live UAT:** Y. On ONE freshly built Dev app from this worktree (run AFTER whole-diff Codex review is clean, per `codex-clean-gates-runtime-uat`), verify before-vs-after against the unmodified `main` (`1dbbdbf51`) baseline (`baseline-before.md`):
1. **Like-for-like heart-path baseline (Parakeet + `BlackHole 2ch` on `enviousm6`, plus separate Whisper and physical-mic reference):** `warmEnginePolicy = .seconds30` (3 takes + idle teardown) and `warmEnginePolicy = .off` (3 back-to-back takes) complete cleanly with real synthesized audio, pasted text verified in destination app, zero `mic_not_responding` notices, zero `audio.core_audio_read_stuck` rows, and start latency within baseline band. Also verify first-run Onboarding/Practice cold-state + quick PTT release.
2. **Separate fault-injection passes (`EW_FAULT_INJECTION=1`, `warmEnginePolicy = .off`, re-arming `force_core_audio_stall(10,unit:retire)` fresh for each pass):**
   - **Pass A (`+0.2 s` press):** After Take 1 stop arms the 10 s retire stall, press at `+0.2 s`. Verify Take 2 opens after `<= 1.0 s` grace, records, and pastes expected tokens in destination app.
   - **Pass B (`+6.51 s` press — apples-to-apples with `baseline-before.md`):** Before fix (`main`), Press 2 at `+6.51 s` was refused with `activeDriver = {state: "error", reason: "mic_not_responding"}`. After fix, Press 2 opens with **0 ms grace wait**, records, and pastes expected tokens in destination app; verify Dev PostHog + Sentry payloads (`audio.core_audio_read_stuck` `timed_out` with `release_step = "not_started"` — because the injector delays before native `stop` — and `recovered` with `refused_while_stuck = 0`, `stop_os_status = 0`).
   - **Pass C (Cocoa quit during active retire stall):** Re-arm `force_core_audio_stall(10,unit:retire)`, trigger Take 1 stop, invoke user-style Cocoa quit (`applicationWillTerminate`) while the retire stall is active; verify bounded termination, 0 crash reports, and clean dictation on next launch.
3. **Transport & wake overlap checks:** Document built-in, Bluetooth HFP/SCO (noting 1.0 s grace sequences teardowns `<= 1.0 s`; teardowns `> 1.0 s` overlap), USB unplug, Continuity Camera rebind (including after wake), and meeting-vs-dictation reopen/quit.

## Preface — User Rubric

1. **Who is this user in this moment?** Priya (staff engineer) or Marcus (sales lead) dictating back-to-back messages in Slack, Linear, or Mail on an Apple Silicon MacBook Air/Pro using the built-in microphone (including users with Keep engine warm set to Off, like User A on MacBook Air M3 / macOS 27.2.1). Thirty seconds ago they finished dictating a reply; thirty seconds from now they want to press their shortcut again and speak the next message without interruption.
2. **Why would they want this?** "When I press my shortcut on my MacBook's built-in mic, it should just record, not tell me to restart my Mac when nothing is wrong with my mic."
3. **How would they invoke this?** Reactive on every normal dictation press (Push-to-Talk or Toggle) after a prior take's teardown, after a slow model-install/recovery preflight, during Onboarding Practice, or after waking their Mac from sleep/lock.
4. **What app are they in?** Any dictation destination (Slack, Chrome/Linear, Mail, Cursor/VS Code, Notes). The failure currently blocks capture before text ever reaches the target app.
5. **What is their natural input?**
   - "Hey, can you take a look at the deploy logs before we cut the release?"
   - "Let's push the customer call to Thursday afternoon so we have the updated numbers."
   - "I checked the metrics from this morning and the error rate looks flat."
   - "Sure, I'll send over the draft right after lunch."
   - "Remind me to follow up with Legal about the renewal terms tomorrow."
6. **What does success feel like?** They notice nothing at all — the recording pill appears on press, captures their voice immediately, and pastes their text cleanly even if macOS CoreAudio took 15 seconds to finish stopping the previous take's audio unit or their laptop just woke from sleep.
7. **What does wrong-not-broken look like?** A healthy MacBook with a working built-in microphone pops up "EnviousWispr can't reach your microphone. Try restarting your Mac" because an old teardown is still waiting inside macOS `AudioOutputUnitStop` or because non-microphone preflight work ate the 5-second microphone budget, forcing the user to quit and relaunch the app.
8. **What would a power user hack around this to get?** Force-quitting and relaunching EnviousWispr every time dictation locks up (observed 3+ times in User A's Sentry/PostHog sessions within 10-20 seconds of each refusal), or giving up and switching back to typing / a competitor.
9. **What level of control would the user want?** Fully automatic (no new setting, toggle, or prompt). Every persona expects microphone lifecycle recovery to be invisible infrastructure.

### Cross-persona check

All seven personas (Priya, Marcus, Diana, Dr. Vasquez, Aaron, Meera, Frank) unanimously want fewer false "microphone not responding" lockouts and no capture-path UI stalls; none want a new setting or changed notice wording. Bluetooth headset users (Marcus, Diana) specifically require that healthy Bluetooth HFP/SCO teardowns completing within `<= 1.0 s` (typically 150-600 ms) remain strictly sequential before the next open so SCO profiles do not collide; the age-based 1.0 s grace window preserves strict sequencing for every teardown `<= 1.0 s` while built-in mic users (Priya, Frank) pay 0 ms wait once a stuck teardown exceeds 1.0 s (note: healthy BT teardowns exceeding 1.0 s will overlap and are explicitly covered in §11.1).

---

## 0. TL;DR

Production telemetry from `v2.6.1` and `v2.6.2` (`34,989` starts, `12` Sentry `ENVIOUSWISPR-9G` events / `3` installs, `11` `microphone_release` timeouts / `6` installs, all macOS 27.x built-in mics) isolates three causes of false "microphone not responding" notices: (1) 100% of `v2.6.2` `microphone_release` timeouts hang in `AudioOutputUnitStop` for ~15.0 s (`15,018–15,073 ms`), wedging the single serial `AudioUnitLane` and refusing every later press until app relaunch (`AudioCaptureManager.route.lane_wedged`, 10/12 Sentry events); (2) `MicrophoneStartBudget` (5 s) runs across non-microphone preflight awaits (`isSelectedModelInstalled`, `warmUpFromCache`, `makeSessionConfig`), causing false `HALDeviceInputSource.prepare.timed_out` with 0 `read_stuck` rows (User C), while telemetry-only `route_resolve` / `default_input_uid` sit on `AudioUnitLane` and capture/pipeline paths still call synchronous CoreAudio reads on `@MainActor`; and (3) warm AUHAL units are not retired on sleep/lock, reconciled on wake, or invalidated/re-registered on `kAudioHardwarePropertyServiceRestarted` / `kAudioDevicePropertyIOStoppedAbnormally`, while `HALCaptureLivenessFlag` is shared across `rebuild()`. This LARGE-tier plan decouples retirement onto a dedicated serial `retireQueue` with per-unit probe-vs-dispose fencing, single-token max-4 capacity reservation, atomic quit barriers, age-based 1.0 s grace window, empirical stop-timeout (`60` / `0x10004003`) dispose bypass, one press-scoped `PressBudget` across PTT + Toggle, generation-fenced `AudioDeviceSnapshot` consolidation, full HAL restart/wake/abnormal-stop hygiene (for both dictation and meetings), and recovery `OSStatus`/`OpenResult` telemetry — organized into 5 standalone-buildable disjoint chunks and validated against locked production and local unmodified-`main` baselines.

---

## 1. Problem

### 1.1 Production Forensic Evidence (`v2.6.1` + `v2.6.2`)

Locked production baseline artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md` (window `2026-11-20 18:58:00 UTC` to `2026-11-28 20:30:00 UTC`, macOS prod, dev & Android excluded; audio analysis: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132117-4934-audio-analysis-9cb9/analysis.md`; CoreAudio research: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-150745-4934-coreaudio-research-e0b9/REPORT.md`).

1. **Stuck `AudioOutputUnitStop` wedges the entire audio-unit lane (10/12 `ENVIOUSWISPR-9G` events):**
   - Across `v2.6.1 + v2.6.2` (`34,989` starts), `11` `microphone_release` `timed_out` rows hit `6` installs (`0.314 / 1k` starts). `6/6` installs are macOS 27.x + `built_in` mic.
   - `100%` of `v2.6.2` `microphone_release` timeouts (`2/2` installs after PR `#5011`) name **`release_step = "stop"`** (`AudioOutputUnitStop`).
   - All `6/6` recovered episodes returned in **`15,018–15,073 ms`** (remaining `5/11` quit before 15 s).
   - Because `AudioUnitLane.shared` (`Sources/EnviousWisprAudio/AudioUnitLane.swift:214`) runs `retire`, `open`, and `run` on ONE serial `DispatchQueue`, a 15 s `AudioOutputUnitStop` sets `state.running.exceeded = true` at 5 s and rejects every later press with `.wedged` (`AudioCaptureManager.route.lane_wedged`) — User A (`01a19967`, M3 MBA 8 GB, macOS `27.2.1`, `built_in`, `warmEnginePolicy = .off`) hit this `10` times and relaunched repeatedly.
   - By `warm_engine_policy` (per `1k` gap-estimated teardowns): `off` = `1.462 / 1k` (`8/5,473`, excl. User A `0.621 / 1k`), `seconds10` = `0.298 / 1k` (`1/3,356`), `seconds30` = `0.119 / 1k` (`2/16,742`).

2. **Built-in mic false notices from preflight budget drain & telemetry-only lane reads (User C + install `01a02dc1`, `#4631`):**
   - **User C (`01a1fc2c`, `v2.6.2`, `built_in`, PTT):** hit `HALDeviceInputSource.prepare.timed_out` in `3.084 s` (Sentry) / `1.620 s` (PostHog) with **zero** `audio.core_audio_read_stuck` rows because `RecordingStarter.swift:398` stamps `pressOrigin` before `await isSelectedModelInstalled()` (`:481`), `RecordingSessionKernel.preWarm` awaits `adapter.warmUpFromCache()` (`:1563`), and `RecordingStarter.swift:597` / `:859` awaits `makeSessionConfig(armRecovery: true)`.
   - **Install `01a02dc1` (`v2.6.1`, `built_in`, `warm=off`):** hit `pipeline.failed{mic_not_responding}` from a 1 s `microphone_probe` timeout (recovered in `3,060 ms`, dictated 12 s later). `route_resolve` (`AudioCaptureManager.swift:1291`) sits on `AudioUnitLane.shared` purely to read default *output* device for telemetry (always returning `.halDeviceInput`), and `default_input_uid` (`HALDeviceInputSource.swift:857`) sits on `AudioUnitLane.shared` purely for optional stall-watchdog diagnostics.
   - **Capture & failure-reporting `@MainActor` synchronous CoreAudio reads:** `AudioCaptureFailureExtras.swift:20` (called inside the `micNotResponding` failure reporter itself), `ResolvedRouteTransports.swift:61-129` (called on `@MainActor` by `AudioCaptureManager.adoptRouteDecision` `:350` & `refreshResolvedRoute` `:358`, invoking `transportLabel(forUID:)` -> `allInputDevices()`), `KernelLifecycleTelemetrySink.swift:1140`, and `RecordingSessionKernel.swift:4284, 4711`.

3. **Stale-unit, restart, wake, and meeting-quit hygiene gaps:**
   - `HALCaptureLivenessFlag` (`HALDeviceInputSource.swift:569`) is shared across `rebuild()` instead of scoped per `HALUnitResources`, and `drainAndForward()` (`:270`) marks liveness without re-checking `!stopped.isSet()`.
   - `HALUnitResources.retire()` (`:2221-2237`) removes HAL device listeners *before* `AudioOutputUnitStop` + `Dispose`.
   - Zero handlers exist in `Sources/` for system sleep (`willSleepNotification`), display sleep (`screensDidSleepNotification`), screen lock (`com.apple.screenIsLocked`), `kAudioHardwarePropertyServiceRestarted` (including Apple-required listener re-registration + snapshot invalidation), or `kAudioDevicePropertyIOStoppedAbnormally`, and `MeetingRecorder.stopForQuit(deadline:)` (`MeetingRecorder.swift:697-712`) currently waits for native retire *before* settling echo and closing meeting audio files.

### 1.2 Local Unmodified-`main` Baseline (Before Fix)

Locked local baseline artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-152810-4934-baseline-before-a290/baseline-before.md` (captured on unmodified `main` `1dbbdbf51`, `v2.6.2`):
1. **Filtered Unit Tests (20 audio, telemetry & `RecordingStarter` suites via `scripts/xcode-test.sh` on `enviousm1`):** **191 / 191 `@Test` functions (`218` parameterized cases) PASS in `8.171s`**. Key suites: `AudioUnitLaneTests` (15/17, `2.146s`), `StuckReleaseStepTests` (1, `0.066s`), `HALUnitOwnershipTests` (6/8, `0.002s`), `CoreAudioReadTelemetryTests` (6, `0.009s`), `HALPrepareLifecycleTests` (12/13, `0.664s`), `HALSourceLaneReadTests` (14/15, `0.562s`), `AudioCaptureManagerResolutionTests` (16, `0.988s`), `RecordingStarterStartPathTests` (63/78, `1.904s`).
2. **Healthy Dictation Baseline (`enviousm6`, `BlackHole 2ch`, OpenAI echo TTS, Parakeet, `ropt` PTT, 7 s spacing):**
   - `warmEnginePolicy = seconds30`: **3/3 `completed`**, exact transcripts, `0` errors / `0` stuck pills. Take 1 (cold): `PTT=42ms` (`preWarm=39ms`, `prepare=28ms`), `Pipeline=0.159s`. Takes 2–3 (warm hits): `PTT=15ms` (`preWarm=10ms`), `Pipeline=0.122s / 0.119s`. Idle teardown (+31 s): `26ms` (`setPlayState Stopped`).
   - `warmEnginePolicy = off`: **3/3 `completed`**, exact transcripts, `0` errors / `0` stuck pills. Takes 1–3 (all cold): `PTT=46–50ms` (`preWarm=43–46ms`, `prepare=30–34ms`), `Pipeline=0.114–0.136s`. Immediate stop-to-retire: `20–23ms` (`setPlayState Stopped`: `23ms`, `20ms`, `22ms`).
   - *(Same-day M5 Max `BuiltInMicrophoneDevice` ordinary-use reference, `warm=30s`: cold `PTT=77–92ms`, warm hits `7–20ms`, 6/6 completed.)*
3. **Stuck-Release Reproduction (`enviousm6`, `EW_FAULT_INJECTION=1`, `warmEnginePolicy = off`, `force_core_audio_stall(10,unit:retire)`):**
   - Take 1 `completed` (`0.121s`), stop fired `fault fired: unit lane job microphone_release#22 waits 10000 ms before it runs`.
   - **Press 2 (`+6.51s`, past 5 s `retireLimit`):** **REFUSED** at lane admission — `activeDriver = {state: "error", reason: "mic_not_responding"}`, zero `Recording started` / zero capture.
   - Recovery (`+10s`) + Take 3: lane cleared (`HAL teardown quiescence: inFlightRenderCallbacks=0`); Take 3 `completed` (`PTT=49ms`, `Pipeline=0.127s`, exact transcript).
4. **Quit & Crash Check:** User-style Cocoa quit + relaunch cleanly exited with **0 crashes**.

---

## 2. Goals & non-goals

### 2.1 Goals

1. **Decouple `retire` from `open`/`probe` in `AudioUnitLane`** via a dedicated serial `retireQueue` with:
   - Per-unit native probe-vs-dispose fencing (`HALUnitResources` probe gate) so a running `AudioUnitGetProperty` probe on `queue` can NEVER race `AudioComponentInstanceDispose` on `retireQueue`.
   - Age-based **1.0 s healthy-path grace window** (`headStart + 1.0 s`) before `.open` proceeds, keeping teardowns `<= 1.0 s` sequential while imposing **0 ms wait** once an in-flight retire is `>= 1.0 s` old (interruptible on cancellation/abandonment/deadline/retire-drain).
   - Strict **single-token max-4 capacity reservation** across allocating opens, retiring units, and permanently unretired units — preventing queued opens from bypassing the cap, zero double-charging, and zero slots consumed by empty handoffs or barriers; distinct refusal source (`HALDeviceInputSource.prepare.retire_cap_reached`) at admission.
   - Atomic quit barrier (`retireAndWait(deadline:)`) waiting for in-flight opens/probes + their cleanup + `retireQueue` under ONE shared deadline; in `MeetingRecorder.stopForQuit(deadline:)`, place the wait for unrelated native retire work AFTER echo settle and meeting file closes so meeting audio files are never truncated.
   - Late open disposals (`disposeLate`) and failed-open cleanups (`failedOpenError` from `HALUnitNative.open`) routed onto `retireQueue` via one lock-held registration helper (zero lock re-entrancy, zero callbacks invoked under lock).
   - Skip stacked `AudioUnitUninitialize` + `AudioComponentInstanceDispose` **only** on empirical StopIO timeout return codes (`ETIMEDOUT` `60` or `MACH_RCV_TIMED_OUT` `0x10004003` — never on lane timeout or elapsed duration alone), still running exact-tuple listener removal on `retireQueue`, keeping callback storage intact (`stop == noErr && dispose == noErr`), and preserving full disposal on hot-unplug errors (`!dev`, `!obj`, `-50`).
2. **Eliminate built-in-mic false notices & capture-path `@MainActor` HAL stalls:**
   - Carry ONE press-scoped `MicrophoneStartBudget.PressBudget` (immutable `pressOrigin` + effective `deadline`) across PTT (`start()` -> `.preWarm` -> `.toggleRecording`) and Toggle (`toggle(source:)` -> `.toggleRecording`), excluding `isSelectedModelInstalled`, `warmUpFromCache`, and `makeSessionConfig` after existing guards while preserving abandonment refusal and shared budget across `preWarm` + `startEnginePhase` + format rebuild.
   - Remove telemetry-only `route_resolve` and diagnostic-only `default_input_uid` from `AudioUnitLane.shared`.
   - Extend `AudioDeviceSnapshot` (`CoreAudioQueryLane`) with `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, and `SnapshotFreshness` (`missing`/`current`/`stale` + refresh generation in `AudioDeviceList`), and route `CaptureRouteResolver`, `ResolvedRouteTransports`, `HALDeviceInputSource` stall watchdog, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, and `RecordingSessionKernel` through explicit cached snapshot inputs — eliminating synchronous `@MainActor` CoreAudio reads across all verified capture & failure-reporting paths (enforced by updated `AudioUnitLaneCallSiteTests`).
3. **Proactive stale-unit, restart, wake & abnormal-stop hygiene:**
   - Scope `HALCaptureLivenessFlag` per `HALUnitResources` and guard `drainAndForward()` `:270` on `!stopped.isSet()`.
   - Reorder `HALUnitResources.retire()` to run `AudioObjectRemovePropertyListenerBlock` after `AudioOutputUnitStop` + `AudioUnitUninitialize` + `AudioComponentInstanceDispose`.
   - Sleep/lock (`willSleepNotification`, `screensDidSleepNotification`, `com.apple.screenIsLocked`) retires idle warm capture; wake (`didWakeNotification`) reconciles cached state + lifecycle generation.
   - `kAudioHardwarePropertyServiceRestarted` re-registers HAL property listeners off-main on both `AudioSystemEventReporter` and `AudioDeviceMonitor` (idempotently, with checked `OSStatus`), invalidates cached snapshot immediately, fences pending opens/warm reuse/prepare-to-capture by lifecycle generation, delivers live dictation loss through the existing identity-checked interruption path (preserving stop metadata, spool, salvage), and routes into `MeetingRecorder`'s existing `microphoneLost` reopen path.
   - `kAudioDevicePropertyIOStoppedAbnormally` latches on pending (pre-commit) units so an early callback cannot publish a dead unit, retires idle warm units, and delivers live loss once through the existing identity-checked interruption path.
4. **Slow-recovery telemetry:**
   - Emit `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose` (on `microphone_release` `recovered`) and `open_outcome`, `open_step`, `open_os_status` (on `microphone_start` `recovered`) on `audio.core_audio_read_stuck` + Sentry `core_audio_lane` breadcrumb; update `scripts/telemetry-emitter-registry.txt` (row 31) and `.claude/knowledge/posthog-events.md` (row 13). Keep diagnostic UIDs out of PostHog.
5. **Before/After Baseline Comparison Protocol:**
   - Lock production (`PROD-BASELINE-SCOREBOARD.md`) and local (`baseline-before.md`) baselines with statistically honest post-fix comparison rules (`90.97%` completion floor, OS build × transport × warm policy slices, with/without User A, press-to-first-audio p99 + missing/`>10 s` bucket, like-for-like Parakeet/`BlackHole 2ch` comparison + separate Whisper/physical-mic references).
6. **5-Chunk Standalone-Buildable Disjoint Build Map:**
   - Every chunk compiles and passes its tests standalone; zero edits to `Project.swift` `criticalTestSources` or `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.

### 2.2 Non-goals

- Do NOT change `AudioUnitLane.openLimit` (`5 s`), `retireLimit` (`5 s`), `readLimit` (`1 s`), or `MicrophoneStartBudget.duration` (`5 s`).
- Do NOT change user-facing copy or localizations for `TerminalNoticeReason.micNotResponding`.
- Do NOT add settings, toggles, or UI surfaces.
- Do NOT rewrite capture onto `CoreAudioProcessTap` or re-introduce an audio XPC helper.
- Do NOT touch `Project.swift` `criticalTestSources` or modify `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.
- Do NOT modify out-of-scope non-capture bootstrap closures (`WisprBootstrapper.swift:2045` `OtherAudioHold` and `:2976-2980` `DevControlDispatcher` debug helpers).
- Do NOT add new PostHog event names (only additive optional properties on existing `audio.core_audio_read_stuck`, plus existing `capture.error_source` / `prepare_failed_step` failure reporting).

---

## 2.5 Grounding brief (MANDATORY before §3 Design)

### 1. Trace producer → owner → consumer end to end

**Path A — Microphone open, probe & retire lifecycle (`AudioUnitLane` + `HALDeviceInputSource` + `MeetingRecorder`):**
1. **Producers:** PTT `RecordingStarter.start()` (`RecordingStarter.swift:392`), Toggle `RecordingStarter.toggle(source:)` (`:750`), `MeetingRecorder.openMicrophone` / `microphoneLost` reopen (`MeetingRecorder.swift:403, 621-658`), `AudioCaptureManager.startCapture()` (`AudioCaptureManager.swift:714`).
2. **Owners:** `RecordingStarter` -> `KernelDictationDriver` (`PipelineVocabulary.swift:122-130`, `KernelDictationDriver.swift:1350-1452`) -> `RecordingSessionKernel.preWarm` (`RecordingSessionKernel.swift:1541`) / `runForwardPath` (`:1630`) -> `AudioCaptureManager.preWarm` (`:1076`) / `startEnginePhase` (`:453`) -> `resolveSource(deadline:)` (`:1322`) -> `HALDeviceInputSource.prepare()` (`HALDeviceInputSource.swift:1307`) & `isRunningOnLane` (`:423`) / `warmBindCompatibleOnLane` (`:672`) on `AudioUnitLane.shared`. Teardown flows through `AudioCaptureManager.performEngineTeardown` (`:1189`) -> `HALDeviceInputSource.teardownUnit()` (`:1402`) -> `queueRelease` (`:1122`) -> `HALUnitResources.retire(progress:)` (`:2216`). Quit flows through `WisprBootstrapper.applicationWillTerminate()` (`WisprBootstrapper.swift:4165`) -> `meetingCoordinator.prepareForTermination(deadline:)` (`:4184`) -> `MeetingRecorder.stopForQuit(deadline:)` (`MeetingRecorder.swift:697-712`) -> `HALMeetingMicrophone.stopNow(deadline:)` (`:853-858`) -> `HALDeviceInputSource.stopSynchronously(deadline:)` (`:961`) -> `AudioUnitLane.retireAndWait(deadline:)` (`AudioUnitLane.swift:308`).
3. **Consumers:** `AudioUnitLane.Hooks` installed at `WisprBootstrapper.swift:316` via `AudioUnitLaneReporting.hooks()` (`CoreAudioLaneReporting.swift:82`) -> `TelemetryService.shared.coreAudioReadStuck(...)` (`TelemetryService.swift:792`) -> Sentry breadcrumb (`core_audio_lane`/`read_stuck`) + PostHog `audio.core_audio_read_stuck`. Refusals/timeouts bubble as `AudioError.microphoneNotResponding(source:)` to `RecordingStarter.swift:559` or `RecordingSessionKernel.swift:1762, 1824` -> `TerminalNoticeReason.micNotResponding` + `AudioCaptureFailureExtras.build` (`AudioCaptureFailureExtras.swift:6`) -> Sentry `ENVIOUSWISPR-9G` + PostHog `pipeline.failed` + `dictation.terminal`.

**Path B — Cached HAL device snapshot (`AudioDeviceSnapshot` -> `AudioDeviceList` -> Capture & Pipeline):**
1. **Producers:** `AudioDeviceMonitor` (`AudioDeviceManager.swift:537`) and `AudioSystemEventReporter` (`AudioSystemEventReporter.swift:109`, wired via `requestDeviceRefresh` at `AppLifecycleCoordinator.swift:411`).
2. **Owner:** `AudioDeviceList.requestRefresh()` (`AudioDeviceList.swift:84`) runs `AudioDeviceSnapshotReader.read()` (`AudioDeviceManager.swift:739`) on `CoreAudioQueryLane` (off MainActor, decoupled from `AudioUnitLane`) and publishes `snapshot` + freshness under monotonic `refreshGeneration`.
3. **Consumers:** `WisprBootstrapper` wires `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshotState }`. `AudioCaptureManager` passes explicit snapshot inputs into `CaptureRouteResolver.resolve(preferredInputDeviceUID:snapshot:)`, `ResolvedRouteTransports.derive(..., snapshot:)`, `HALDeviceInputSource.cachedDefaultInputDeviceUID`, and `AudioCaptureInterface.cachedSystemDefaultInputDeviceUID` (consumed by `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`).

**Path C — Sleep/lock/wake, `ServiceRestarted`, and `IOStoppedAbnormally`:**
1. **Producers:** `NSWorkspace.willSleepNotification`, `NSWorkspace.screensDidSleepNotification`, `DistributedNotificationCenter("com.apple.screenIsLocked")`, `NSWorkspace.didWakeNotification`, `kAudioHardwarePropertyServiceRestarted`, `kAudioDevicePropertyIOStoppedAbnormally`.
2. **Owners:** `AppLifecycleCoordinator` (workspace/distributed notification tokens, removed in `runWillTerminate()`); `AudioSystemEventReporter` (system-object HAL listeners on background queue, re-registered off-main on `ServiceRestarted`, removed in `deinit`); `AudioDeviceMonitor` (devices/default-input HAL listeners on background queue, re-registered off-main on `ServiceRestarted`); `HALUnitNative` / `HALUnitResources` (per-device `IOStoppedAbnormally` listener with pre-commit atomic latch, removed in `retire()`).
3. **Consumers:** `AudioCaptureManager` (`tearDownWarmEngineForSystemSleep`, `reconcileAfterSystemWake`, `handleAudioServiceRestarted` with lifecycle-generation fence and identity-checked live interruption), `AudioDeviceList` (`handleAudioServiceRestarted` invalidating snapshot + re-registering monitor + refreshing), `MeetingCoordinator` / `MeetingRecorder` (`handleAudioServiceRestarted` -> `microphoneLost`), `HALDeviceInputSource` (`handleIOStoppedAbnormally` -> idle `rebuild()` or live `onInterrupted?(.engineLost)`).

### 2. Find the existing authority before proposing one

- **Audio-unit serialization:** `AudioUnitLane` (`AudioUnitLane.swift:31`) — extended with internal `retireQueue`, capacity reservation, grace window, and atomic quit barrier.
- **Per-unit native lifetime:** `HALUnitResources` (`HALDeviceInputSource.swift:2137`) — extended with `probeGate` (probe-vs-dispose mutual exclusion) and `ioStoppedAbnormallyLatched`.
- **Cached HAL inventory:** `AudioDeviceSnapshot` / `AudioDeviceSnapshotReader` (`AudioDeviceManager.swift:621, 709`) + `AudioDeviceList` (`AudioDeviceList.swift:13`) — extended with default input UID, default output transport, freshness state, and refresh generation.
- **System-object HAL listeners:** `AudioSystemEventReporter` (`AudioSystemEventReporter.swift:40`) & `AudioDeviceMonitor` (`AudioDeviceManager.swift:537`) — extended with `kAudioHardwarePropertyServiceRestarted` and off-main idempotent re-registration.
- **Per-device HAL listeners:** `HALUnitNative` (`HALDeviceInputSource.swift:2022-2084`) — extended with `kAudioDevicePropertyIOStoppedAbnormally`.
- **Process power/lock lifecycle:** Negative capability grep below confirms zero existing owners for sleep/lock/`ServiceRestarted`/`IOStoppedAbnormally`. `AppLifecycleCoordinator` already owns process-lifecycle observer registration/removal (`runDidFinishLaunching`/`runWillTerminate`); no new coordinator is introduced.

### 3. Read prior attempts and live direction

- **PR `#4628` (`docs/feature-requests/issue-4601-2026-11-15-mic-start-release-off-main.md`):** Moved AUHAL open/probe/retire off `@MainActor` onto `AudioUnitLane.shared`, added `HALUnitResources` single-owner teardown (`stop == noErr && dispose == noErr` callback-storage safety), and introduced 5 s `MicrophoneStartBudget`. Binding invariants: never block `@MainActor` on CoreAudio; never free `HALRenderContext`/`scratch` unless `stop == noErr && dispose == noErr`; keep `openLimit = 5 s` and notice copy unchanged.
- **PR `#5011` (`docs/feature-requests/issue-4934-2026-11-26-release-stuck-step.md`, shipped `v2.6.2`):** Added `ReleaseStep` and `refused_while_stuck` to `audio.core_audio_read_stuck`, proving 2/2 `v2.6.2` release timeouts hang in `release_step = "stop"`.
- **Gate 1 founder decision (2026-11-28):** Approved all 4 technical pillars + mandatory before-vs-after baseline comparison protocol + Chunked Build Map; folded `#4631` into `#4934`.

### 4. Lifecycle, trust, and process boundaries

| Boundary | Current behavior | Planned behavior |
|---|---|---|
| Same-unit `running_probe` (`queue`) vs `dispose` (`retireQueue`) | Serialized implicitly by single queue | Explicit `HALUnitResources` `probeGate` (`OSAllocatedUnfairLock<ProbeGateState>`): closing probe admission on retire claim; active probe completes before deferred retire dispatches; zero lock held across native calls or waits |
| `retireQueue` vs `openQueue` ordering | Single serial queue: 15 s hung `AudioOutputUnitStop` wedges every `open` until relaunch | Separate `retireQueue`; `.open` waits `<= 1.0 s` from head retire start/enqueue (sequences teardowns `<= 1.0 s`; 0 ms wait once head age `>= 1.0 s`); wakeable on cancel/abandon/deadline/drain |
| Capacity accounting across queued opens, empty handoffs, and permanent zombies | Refused after 1 stuck retire | Single-token reservation: 1 slot reserved at open admission & rechecked before native work; transferred to actual resource on fail/abandon/retire; released on `dispose == noErr`, permanent charge on skipped/failed dispose; empty handoffs & barriers consume 0 slots |
| Quit (`applicationWillTerminate`) & `MeetingRecorder.stopForQuit` | Single queue barrier; meeting waited for native retire BEFORE echo settle & file close | Atomic `retireAndWait` chains `queue` -> `retireQueue` whenever `queue` has outstanding open/probe work (single shared deadline); `MeetingRecorder.stopForQuit` stops admission synchronously, settles echo & closes BOTH audio files FIRST, then waits on remaining quit budget for native retire |
| `AudioOutputUnitStop` timeout vs hot-unplug | Always calls `Uninitialize` + `Dispose` even after 15 s StopIO timeout | Empirical match ONLY on `stopStatus == 60 (ETIMEDOUT)` or `0x10004003 (MACH_RCV_TIMED_OUT)` skips `Uninitialize` + `Dispose` (never triggered by lane timeout/duration alone); exact-tuple listener removal still runs on `retireQueue`; hot-unplug errors (`!dev`, `!obj`, `-50`) still dispose; callback storage kept whenever `!(stop == noErr && dispose == noErr)` |
| Press-scoped `MicrophoneStartBudget` across PTT preWarm -> toggleRecording | Value-type deadline passed separately; kernel cache-warm shift lost before PTT `.toggleRecording` | Single reference-type `MicrophoneStartBudget.PressBudget` (`pressOrigin` immutable + effective `deadline`) carried across PTT preWarm -> toggleRecording & Toggle; shifts applied only after existing stop/cancel/supersession/session guards and `!isStartAbandoned` |
| `ServiceRestarted` / wake / `IOStoppedAbnormally` during pending open or live capture | Unobserved; early pre-commit callback could be dropped; naive teardown before `onEngineInterrupted` would bypass stop metadata/spool/salvage | Off-main idempotent HAL listener re-registration (`AudioSystemEventReporter` + `AudioDeviceMonitor`); immediate snapshot invalidation + wake reconciliation; lifecycle-generation fence on pending opens/warm reuse/prepare-to-capture; pre-commit `ioStoppedAbnormallyLatched` flag; live loss delivered once through existing identity-checked interruption path without prematurely niling `activeSource`; meetings route to existing `microphoneLost` reopen |
| `AudioDeviceSnapshot` freshness (`missing` / `stale` / `current`) | Superseded refresh can overwrite newer state; failed refresh looks fresh; nil collapsed to `btOutputActive = false` | Monotonic `refreshGeneration` in `AudioDeviceList`; failed/timed-out/busy refresh marks existing snapshot `.stale`; route & telemetry projections explicitly distinguish missing, stale, unknown transport, and known non-Bluetooth while live `InputDeviceResolver` binding stays authoritative |

### 5. Prove the high-risk premises (code-reality evidence)

All commands executed verbatim in the worktree at HEAD `1dbbdbf51`.

**1. Every named property / method / type exists at the claimed path:**
```
$ grep -En "class AudioUnitLane|struct Hooks|enum ReleaseStep|class ReleaseProgress|func open<|func retire\(|func retireAndWait\(|func run<|let retireLimit|let openLimit|let readLimit" Sources/EnviousWisprAudio/AudioUnitLane.swift
31:package final class AudioUnitLane: Sendable {
96:  package static let readLimit: Duration = .seconds(1)
97:  package static let openLimit: Duration = .seconds(5)
98:  package static let retireLimit: Duration = .seconds(5)
101:  package enum ReleaseStep: Sendable, Equatable {
108:  package final class ReleaseProgress: Sendable {
117:  package struct Hooks: Sendable {
273:  package func run<Value: Sendable>(
285:  package func open<Value: Sendable>(
298:  package func retire(
308:  package func retireAndWait(

$ grep -En "class HALCaptureLivenessFlag|class HALUnitResources|func retire\(|func drainAndForward|captureLiveness|func failedOpenError|func stopSynchronously|func isRunningOnLane|kAudioDevicePropertyDeviceIsAlive" Sources/EnviousWisprAudio/HALDeviceInputSource.swift
10:private final class HALCaptureLivenessFlag: Sendable {
236:  func drainAndForward() {
423:  func isRunningOnLane(
569:  private let captureLiveness = HALCaptureLivenessFlag()
799:    captureLiveness.reset()
884:    guard !captureLiveness.wasReceived() else { return }
945:  func stopSynchronously() {
961:  func stopSynchronously(deadline: ContinuousClock.Instant) -> Bool {
1290:      inputChannelByDeviceUID: inputChannelByDeviceUID, captureLiveness: captureLiveness,
1614:    fileprivate let captureLiveness: HALCaptureLivenessFlag
1889:        ring: ring, stopped: stopped, liveness: request.captureLiveness, forwarder: fwd,
2026:      mSelector: kAudioDevicePropertyDeviceIsAlive,
2137:final class HALUnitResources: @unchecked Sendable {
2216:  func retire(progress: AudioUnitLane.ReleaseProgress? = nil) -> RetirementReport {
2306:  nonisolated static func failedOpenError(
2349:              mSelector: kAudioDevicePropertyDeviceIsAlive,

$ git grep -n "case preWarm\|case toggleRecording\|microphoneStartDeadline" Sources/EnviousWisprPipeline/KernelDictationDriver.swift Sources/EnviousWisprPipeline/PipelineVocabulary.swift
Sources/EnviousWisprPipeline/KernelDictationDriver.swift:1350:    case .preWarm(let microphoneStartDeadline):
Sources/EnviousWisprPipeline/KernelDictationDriver.swift:1358:      try await kernel.preWarm(microphoneStartDeadline: microphoneStartDeadline)
Sources/EnviousWisprPipeline/KernelDictationDriver.swift:1359:    case .toggleRecording(let config, let microphoneStartDeadline):
Sources/EnviousWisprPipeline/KernelDictationDriver.swift:1452:        kernel.start(config: config, microphoneStartDeadline: microphoneStartDeadline)
Sources/EnviousWisprPipeline/PipelineVocabulary.swift:122:  case preWarm(microphoneStartDeadline: ContinuousClock.Instant)
Sources/EnviousWisprPipeline/PipelineVocabulary.swift:129:  case toggleRecording(

$ git grep -n "func stopForQuit\|private func microphoneLost\|func stopNow(" Sources/EnviousWisprAudio/MeetingRecorder.swift
621:  private func microphoneLost(reason: String, stall: Bool, generation lost: Int) {
697:  public func stopForQuit(deadline: DispatchTime) -> StopReport {
851:  func stopNow() { source.stopSynchronously() }
853:  func stopNow(deadline: DispatchTime) {
```

**2. Every module-import claim respects `Package.swift` dependency direction:**
```
$ grep -A8 'name: "EnviousWisprAudio"' Package.swift
      name: "EnviousWisprAudio",
      dependencies: ["EnviousWisprCore", "FluidAudio", "CWebRTCAEC"],
$ grep -A8 'name: "EnviousWisprServices"' Package.swift
      name: "EnviousWisprServices",
      dependencies: ["EnviousWisprCore", "EnviousWisprObservabilityCore", PostHog, Sentry],
$ grep -A8 'name: "EnviousWisprPipeline"' Package.swift
      name: "EnviousWisprPipeline",
      dependencies: ["EnviousWisprCore", "EnviousWisprASR", "EnviousWisprAudio", "EnviousWisprLLM", ...],
$ git grep -n "import AppKit" Sources/EnviousWisprAudio/ || echo "NONE"
NONE
```
Zero new module dependency edges. `EnviousWisprAudio` stays AppKit-free and telemetry-free.

**3. Process/initialization boundary verified:**
```
$ git grep -n "AudioUnitLane\.shared\.installHooks\|audioDeviceList = AudioDeviceList\|audioCaptureManager = AudioCaptureManager" Sources/EnviousWisprAppKit/
Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:316:    AudioUnitLane.shared.installHooks(AudioUnitLaneReporting.hooks())
Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:320:    let audioDeviceList = AudioDeviceList(lane: coreAudioLane, choices: microphoneChoices)
Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:359:    let audioCaptureManager = AudioCaptureManager()
```

**4. Constants / literals / capture-path `@MainActor` `defaultInputDeviceUID()` call sites verified:**
```
$ git grep -n "defaultInputDeviceUID(" Sources/
Sources/EnviousWisprAudio/AudioDeviceManager.swift:287:  public static func defaultInputDeviceUID() -> String? {
Sources/EnviousWisprAudio/HALDeviceInputSource.swift:857:      let read = await lane.run("default_input_uid") { AudioDeviceEnumerator.defaultInputDeviceUID() }
Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift:20:      inputDeviceUIDSystemDefault: AudioDeviceEnumerator.defaultInputDeviceUID(),
Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift:1140:        inputDeviceUIDSystemDefault: AudioDeviceEnumerator.defaultInputDeviceUID(),
Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:4284:        inputDeviceUIDSystemDefault: AudioDeviceEnumerator.defaultInputDeviceUID(),
Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:4711:        inputDeviceUIDSystemDefault: AudioDeviceEnumerator.defaultInputDeviceUID(),
```

**5. Absence claim — no existing sleep/screen-lock warm AUHAL teardown or `ServiceRestarted` / `IOStoppedAbnormally` listeners:**
```
$ git grep -n -i -E "willSleep|screensDidSleep|screenIsLocked|screenDidLock|ServiceRestarted|IOStoppedAbnormally|AudioHardwarePropertyServiceRestarted|AudioDevicePropertyIOStoppedAbnormally" Sources/ | sort
(0 matches)
```

**6. Architecture Definition of Done (LARGE tier):**
- Affected responsibilities: `AudioUnitLane` (two-queue isolation, capacity reservation, grace window, atomic quit barrier), `HALUnitResources` / `HALDeviceInputSource` (probe-vs-dispose gate, per-unit liveness, empirical stop-timeout bypass, listener reorder, pre-commit `IOStoppedAbnormally` latch), `AudioDeviceSnapshot` / `AudioDeviceList` (cached default input UID + default output transport + freshness/generation + off-main monitor re-registration), `AudioCaptureManager` (explicit snapshot inputs, lifecycle-generation fence, sleep/wake/restart handling), `RecordingStarter` / `RecordingSessionKernel` / `KernelDictationDriver` (`PressBudget`), `AppLifecycleCoordinator` / `AudioSystemEventReporter` / `MeetingCoordinator` / `MeetingRecorder` (power/restart/meeting quit ordering), `CoreAudioLaneReporting` / `TelemetryService` (recovery details).
- Zero new dependency edges; zero additions to `AppState`; zero new coordinators/managers.

---

## 3. Design

### 3.1 Pillar 1 — Decoupled serial `retireQueue`, per-unit probe fencing, single-token cap, atomic quit barrier, and empirical stop-timeout bypass

#### A. Two serial queues & single lock-held registration path (`Sources/EnviousWisprAudio/AudioUnitLane.swift`)

Replace single-queue serialization of `retire` ahead of `open`/`read` with two serial GCD queues sharing one `OSAllocatedUnfairLock<State>`:
- `queue: DispatchQueue` (`label`, QoS `.userInitiated`): runs `.open` and `.read(_)` jobs only.
- `retireQueue: DispatchQueue` (`"\(label).retire"`, QoS `.userInitiated`): runs `.retire` jobs (unit retirements, late open disposals, failed-open cleanups, quit barriers) only.

Constants:
- `package static let readLimit: Duration = .seconds(1)` (unchanged)
- `package static let openLimit: Duration = .seconds(5)` (unchanged)
- `package static let retireLimit: Duration = .seconds(5)` (unchanged)
- `package static let retireGraceWindow: Duration = .seconds(1)` (**new**)
- `package static let maxUnretiredUnits: Int = 4` (**new**)

**Lock discipline (zero re-entrancy, zero callbacks/signals under lock):**
- All state mutations go through ONE lock-held registration helper `registerRetireLocked(_ state: inout State, name:progress:consumesUnitSlot:work:) -> @Sendable () -> Void` that mints `state.nextID` directly (never re-entering `makeJob` or `state.withLock`), inserts the job into `state.retireOutstanding`, updates `retireOldestEnqueuedAt` if needed, and returns the dispatch closure for the caller to schedule on `retireQueue` **after** releasing `state.withLock`.
- Every continuation resume, semaphore signal (`graceWake`, `done.signal()`), `whenAvailable` waiter, and hook invocation (`operationTimedOut`, `operationRecovered`, `completed`, `debugStallFired`) executes strictly **outside** `state.withLock`.

#### B. Per-unit probe-vs-dispose fencing (`HALUnitResources`, `Sources/EnviousWisprAudio/HALDeviceInputSource.swift`)

Because `running_probe` (`isRunningOnLane` on `queue`) and `retire` (on `retireQueue`) now execute on separate queues, a post-read generation check alone cannot prevent `AudioUnitGetProperty(unit, ...)` from racing `AudioComponentInstanceDispose(unit)` on the **same handle**.

Add a dedicated `OSAllocatedUnfairLock<ProbeGateState>` on `HALUnitResources` (completely independent of `AudioUnitLane.state`, **never held across any native CoreAudio call or wait**):
```swift
private struct ProbeGateState {
  var retireClaimed = false
  var activeProbes = 0
  var deferredRetire: (@Sendable () -> Void)?
}
```
1. **Probe path (`withNativeUnitForProbe(_ body: (AudioUnit) -> Bool) -> Bool`):**
   - Under `probeGate.withLock`: if `retireClaimed` -> return `false` immediately without touching `unit`. Otherwise `activeProbes += 1`.
   - Outside lock: run `let running = body(unit)`.
   - Under `probeGate.withLock`: `activeProbes -= 1`; if `activeProbes == 0`, pop `let deferred = deferredRetire; deferredRetire = nil`.
   - Outside lock: invoke `deferred?()` (dispatches the already-registered retire job onto `retireQueue`).
2. **Retire claim path (`claimRetirement(dispatch: @escaping @Sendable () -> Void)`):**
   - When `AudioUnitLane.retire(...)` registers a unit retirement in `state.retireOutstanding` (so `isIdle`, `whenAvailable`, `drainForTesting()`, and quit barriers ALL track it immediately!), it passes `{ self.retireQueue.async { runRetireJob(...) } }` to `resources.claimRetirement(dispatch:)`.
   - Under `probeGate.withLock`: set `retireClaimed = true` (closing all new probe admission). If `activeProbes == 0`, run `dispatch()` immediately outside lock; if `activeProbes > 0`, store `deferredRetire = dispatch` (invoked outside lock the instant the in-flight probe exits `body(unit)`).
- Result: zero possibility of `AudioUnitGetProperty` racing `AudioComponentInstanceDispose` on the same `AudioUnit`, zero locks held across native calls or waits, and full tracking through `drainForTesting()` and app quit.

#### C. Single-token capacity reservation (`maxUnretiredUnits = 4`) & distinct cap refusal

`AudioUnitLane.State` tracks:
- `reservedOpenSlots: Int` — 1 slot reserved per admitted allocating `.open` (prevents multiple queued opens from passing admission against the same remaining capacity).
- `inFlightRetiringUnits: Int` — real `HALUnitResources` currently queued, running, or probe-deferred for retirement.
- `permanentlyUnretiredUnits: Int` — retired units whose `dispose` was skipped or returned non-`noErr` (`unitDisposed == false`).
- `usedCapacity: Int { reservedOpenSlots + inFlightRetiringUnits + permanentlyUnretiredUnits }`

**Lifecycle of one capacity token (zero double-charging, zero empty-handoff charge):**
1. **At `.open` admission AND rechecked under `state.withLock` right before native work starts (after grace wait):**
   - If `state.isOpenQueueWedged`: refuse immediately with `.wedged` (increment `state.running?.refusedWhileStuck`).
   - Else if `state.usedCapacity >= Self.maxUnretiredUnits`: refuse immediately with `.capReached` (a new `Outcome.capReached` case — or `.wedged(reason: WedgeReason)` with `.openQueueWedged` vs `.retireCapReached`! Using `WedgeReason` lets `HALDeviceInputSource.prepare` emit distinct `AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.retire_cap_reached")` vs `".lane_wedged"`, immediately observable on Sentry `ENVIOUSWISPR-9G` and `audio.input_resolution` even when no retire is running or the user quits before recovery!). If `state.retireRunning?.exceeded == true`, also increment `state.retireRunning?.refusedWhileStuck`.
   - Otherwise reserve 1 slot (`state.reservedOpenSlots += 1`) atomically at admission.
2. **Withdrawn before native work (cancelled/abandoned/deadline while queued or in grace wait):** Release slot (`state.reservedOpenSlots -= 1`); run 0 native work.
3. **Open completes — hand-over to caller (`.value`):**
   - If open succeeded and handed a live unit to caller (`HALDeviceInputSource.prepare`), release the open reservation (`state.reservedOpenSlots -= 1`); when that committed unit later retires via `lane.retire`, `inFlightRetiringUnits += 1`.
   - If open failed before creating a unit (`HALUnitNative.open` threw before `AudioComponentInstanceNew`), release `state.reservedOpenSlots -= 1` (0 units left behind).
   - If open failed *after* creating a unit (`failedOpenError`): `HALUnitNative.open` hands the partial `HALUnitResources` to `lane.retireFromOpen(...)` which atomically **transfers** the open's reserved slot into `inFlightRetiringUnits` (1-for-1: `reservedOpenSlots -= 1; inFlightRetiringUnits += 1`, **zero double-charge**!).
4. **Open completes — caller already left (`!handOver` -> late cleanup):**
   - `AudioUnitLane.open` takes `prepareLateRetire: @escaping @Sendable (Value) -> LateRetire?` (where `HALDeviceInputSource.prepare` calls `handoff.take()` and returns `nil` when empty — e.g., open failed or quit already claimed it — or returns `(progress, claimAndRetire)` when a real unit remains).
   - Under ONE `state.withLock` (BEFORE removing the open from `state.outstanding`, so `isIdle` never flickers!):
     - If `prepareLateRetire` returned `nil` (empty handoff): release `state.reservedOpenSlots -= 1`; register **0** retire jobs and consume **0** slots!
     - If `prepareLateRetire` returned a real unit: atomically transfer `state.reservedOpenSlots -= 1; state.inFlightRetiringUnits += 1` and call `registerRetireLocked(...)` so the single tracked retire is published in `retireOutstanding` before the open leaves `outstanding`, then dispatch outside lock!
5. **When any unit retire finishes on `retireQueue`:**
   - Under `state.withLock`: `state.inFlightRetiringUnits -= 1`. If `progress?.unitDisposed == false`, `state.permanentlyUnretiredUnits += 1` (permanent charge). If `unitDisposed == true`, slot is returned to pool.
6. **Reads (`.read(name)`) and empty quit barriers (`retireAndWait {}`):** Consume **0** capacity slots and are never blocked by `maxUnretiredUnits` (reads are refused only by `isOpenQueueWedged`).
- `lane.isWedged` returns `state.isOpenQueueWedged || state.usedCapacity >= Self.maxUnretiredUnits`.

#### D. Age-based 1.0 s grace window & atomic quit barrier

- **Grace window on `.open` (in `runJob` on `queue`, before starting `openLimit` timer and before native work):**
  - Under `state.withLock`: if `!state.retireOutstanding.isEmpty`, compute `headStart = state.retireRunningStartedAt ?? state.retireOldestEnqueuedAt ?? now()`, `age = now() - headStart`.
  - If `age < Self.retireGraceWindow`: compute `waitDelay = min(Self.retireGraceWindow - age, max((job.callerDeadline ?? .distantFuture) - now(), .zero))`. If `waitDelay > .zero`, register a one-shot `OSAllocatedUnfairLock<Bool>`-guarded semaphore wake closure in `state.retireIdleWaiters[job.id]` and `job.graceWake` (signalled outside lock by `terminate(job)` on cancel/abandon/deadline AND by `retireQueue` when `retireOutstanding` drains to empty).
  - Outside lock: call `schedule(waitDelay) { wakeOnce() }` (deterministic with `ManualTimers`), then `semaphore.wait()`.
  - After wake, under `state.withLock`: remove waiter, clear `job.graceWake`, recheck `job.callerGone`, `expiredDelivery(job)`, and `state.isOpenQueueWedged` (capacity slot was already reserved at admission). If caller left, release `reservedOpenSlots -= 1`, finish job with zero native work. Otherwise start `openLimit` (5 s) timer and execute `work()`.
- **Atomic quit barrier (`retireAndWait(deadline:)`):**
  - Under ONE `state.withLock`: check `let hasQueueWork = !state.outstanding.isEmpty` (covers BOTH in-flight opens AND any active probes on `queue` that may be deferring a retire via `HALUnitResources.probeGate`!).
  - Outside lock:
    - If `!hasQueueWork`: dispatch `{ work(); done.signal() }` directly to `retireQueue.async` (0 capacity slots, no `retireLimit` telemetry).
    - If `hasQueueWork`: dispatch to `queue.async { self.retireQueue.async { work(); done.signal() } }` — because `queue` is FIFO serial, every earlier probe has exited (dispatching any deferred retire onto `retireQueue`) and every earlier open has returned (publishing any `disposeLate` onto `retireQueue`) before the hop appends `{ work(); done.signal() }` to the tail of `retireQueue`!
  - Wait on `done.wait(timeout: .now() + Self.seconds(remaining))` against the single shared `deadline`.

#### E. Empirical StopIO timeout return-code bypass (`HALUnitResources.retire`, `HALDeviceInputSource.swift`)

Treat `ETIMEDOUT` (`60`) and `MACH_RCV_TIMED_OUT` (`0x1000_4003` / `268451843`) as **empirical stop-return matches** (Apple's `AudioOutputUnitStop` docs specify `OSStatus` without a documented 15 s timeout or code contract; Chromium retains callback storage on failed stop/dispose while still calling uninitialize/dispose):
```swift
static let machRcvTimedOut: OSStatus = 0x1000_4003
static func isStopTimeoutStatus(_ status: OSStatus) -> Bool {
  status == OSStatus(ETIMEDOUT) || status == Self.machRcvTimedOut
}
```
In `HALUnitResources.retire(progress:)`:
1. `context?.stopped.set()` (first, before any native call).
2. If `stage >= .started`: `progress?.mark(.stop)`; `stopStatus = native.stop(unit)`.
3. `let stopTimedOut = stopStatus.map(Self.isStopTimeoutStatus) ?? false` — **ONLY** those two exact `stop` return codes skip `uninitialize` and `dispose`; a lane timeout or elapsed duration alone NEVER triggers the skip.
4. If `!stopTimedOut`:
   - If `stage >= .initialized`: `progress?.mark(.uninitialize)`; `uninitializeStatus = native.uninitialize(unit)`.
   - `progress?.mark(.dispose)`; `disposeStatus = native.dispose(unit)`.
   Else (`stopTimedOut == true`):
   - Skip `uninitialize` and `dispose` (`uninitializeStatus = nil`, `disposeStatus = nil`, `skippedDispose = true`).
5. **Exact-tuple listener removal still runs on `retireQueue` after stop/dispose** (Pillar 3 item 2):
   - If `!listeners.isEmpty`: `progress?.mark(.listenerRemoval)`; remove every listener registration and record `listenerRemovals: [OSStatus]` in `RetirementReport`.
6. `progress?.mark(.cleanup)`.
7. `let safe = (stopStatus ?? noErr) == noErr && disposeStatus == noErr` (always `false` when `stopTimedOut == true`, or on any failed stop/dispose, so callback storage `unmanaged` + `scratch` is retained until process exit).
8. Signal `context?.semaphore.signal()`, release callback storage iff `safe`, clear `consumerThread = nil`.
9. Record final `RecoveryDetail` and `unitDisposed = (disposeStatus == noErr)` into `progress` (logging actual `stop_os_status` on `recovered` rows so production telemetry verifies the true macOS 27.x return code empirically). Hot-unplug errors (`!dev`, `!obj`, `-50`) are NOT timeout matches, so `Uninitialize` + `Dispose` run normally.

---

### 3.2 Pillar 2 — Single press-scoped `PressBudget`, generation-fenced `AudioDeviceSnapshot`, and capture-path `@MainActor` HAL elimination

#### A. Press-scoped `MicrophoneStartBudget.PressBudget` (`AudioCaptureInterface.swift`, `PipelineVocabulary.swift`, `KernelDictationDriver.swift`, `RecordingStarter.swift`, `RecordingSessionKernel.swift`)

Introduce `@MainActor public final class PressBudget` inside `MicrophoneStartBudget` (`AudioCaptureInterface.swift`):
```swift
@MainActor
public final class PressBudget {
  public let pressOrigin: ContinuousClock.Instant
  public private(set) var deadline: ContinuousClock.Instant
  public init(pressOrigin: ContinuousClock.Instant = .now) {
    self.pressOrigin = pressOrigin
    self.deadline = MicrophoneStartBudget.deadline(from: pressOrigin)
  }
  /// The unshifted press-time deadline (`pressOrigin + 5 s`) used for immutable abandonment checks.
  public var originDeadline: ContinuousClock.Instant {
    MicrophoneStartBudget.deadline(from: pressOrigin)
  }
  /// Excludes non-microphone preflight elapsed time once, only if the press was not already abandoned.
  public func excludePreflight(_ elapsed: Duration, isAbandoned: Bool) {
    guard !isAbandoned, elapsed > .zero else { return }
    deadline += elapsed
  }
}
```
Wiring across PTT and Toggle (ZERO lost shifts by value):
1. `PipelineEvent.preWarm(microphoneStartBudget: MicrophoneStartBudget.PressBudget)` and `PipelineEvent.toggleRecording(DictationSessionConfig, microphoneStartBudget: MicrophoneStartBudget.PressBudget? = nil)` (`PipelineVocabulary.swift:122, 129`, `KernelDictationDriver.swift:1350, 1359`). Keep `RecordingSessionKernel.preWarm(microphoneStartDeadline:)` test overload wrapping into `PressBudget`.
2. **`RecordingStarter.start()` (`:398, 480-495, 536-538, 597-637`):**
   - Mint ONE `let budget = MicrophoneStartBudget.PressBudget(pressOrigin: pressOrigin)` at `:398`.
   - After `await isSelectedModelInstalled()` (`:481`) AND existing stop/cancel/supersession/backend-reconcile guards (`:489-495`): `budget.excludePreflight(ContinuousClock.now - installationGateEntered, isAbandoned: audioCapture.isStartAbandoned(startDeadline: budget.originDeadline))`.
   - Pass `budget` to `.preWarm(microphoneStartBudget: budget)`: inside `RecordingSessionKernel.preWarm`, after `try? await adapter.warmUpFromCache()` (`:1563`) AND `guard isCurrent(sid), state == .idle` (`:1570`), call `budget.excludePreflight(ContinuousClock.now - cacheWarmStarted, isAbandoned: audioCapture.isStartAbandoned(startDeadline: budget.originDeadline))`, then call `audioCapture.preWarm(startDeadline: budget.deadline)`.
   - Because `budget` is reference-shared, the `warmUpFromCache()` shift automatically carries back to `RecordingStarter.start()`!
   - After `await makeSessionConfig(triggerSource: .pttHotkey, armRecovery: true, ...)` (`:597`) AND existing release/cancel/recovery guards (`:609-628`): `budget.excludePreflight(ContinuousClock.now - armStarted, isAbandoned: audioCapture.isStartAbandoned(startDeadline: budget.originDeadline))`.
   - Pass `budget` to `.toggleRecording(config, microphoneStartBudget: budget)`.
3. **`RecordingStarter.toggle(source:)` (`:750, 820-835, 859-895`):**
   - Mint ONE `let budget = MicrophoneStartBudget.PressBudget(pressOrigin: pressOrigin)` at `:750`.
   - When `isStartingFromIdle`: exclude `isSelectedModelInstalled()` after `:829-834` guards, and exclude `makeSessionConfig(armRecovery: true)` after `:871-889` guards. Pass `budget` to `.toggleRecording(config, microphoneStartBudget: budget)`.
4. **`RecordingSessionKernel.runForwardPath` (`:1630, 1700-1710, 1750, 1813`):**
   - When cold `warmUp(sid)` runs (`:1701`), exclude `ContinuousClock.now - warmUpStarted` via `budget.excludePreflight(...)`.
   - Pass `budget.deadline` to BOTH `startEnginePhase` (`:1750`) AND the single format-stabilization rebuild (`:1813`) — never renewing the budget for microphone work.
5. **Abandonment safety proof:** `originDeadline - MicrophoneStartBudget.duration == pressOrigin` is immutable; `AudioCaptureManager.isStartAbandoned(startDeadline:)` checks `originDeadline` (and if `abandonPendingStart()` runs later at `t3 >= t2`, `pressOrigin + sum(shifts) <= t2 <= t3`, so `budget.deadline - 5 s <= startsAbandonedAt` also holds!). Zero changes to `FakeAudioCapture.swift`.

#### B. Generation-fenced `AudioDeviceSnapshot` & elimination of `route_resolve`, `default_input_uid`, and capture-path `@MainActor` HAL reads

1. **`AudioDeviceSnapshot` & `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:621-819`):**
   - Add `defaultOutputDeviceID: @Sendable () -> AudioDeviceID?` to `AudioDeviceSnapshotReader.PropertyReads` (default live: `{ defaultOutputDeviceID() }`).
   - Store on `AudioDeviceSnapshot`:
     - `package let defaultInputDeviceUID: String?` (lookup `devices.first { $0.id == defaultID }?.uid ?? defaultID.flatMap(reads.uid)` — 0 extra HAL calls on healthy path)
     - `package let defaultOutputDeviceID: AudioDeviceID?`
     - `package let defaultOutputDeviceTransport: UInt32?`
     - `package var defaultOutputBluetoothState: OutputBluetoothState` — explicit 3-way enum (`.bluetooth`, `.nonBluetooth`, `.unknown`) distinguishing unreadable/absent output transport from known non-Bluetooth!
     - `package func transportLabel(forDeviceID id: AudioDeviceID) -> String?`
   - Add `package enum SnapshotFreshness: Sendable, Equatable { case missing, current, stale }` and `package struct DeviceSnapshotState: Sendable, Equatable { package let snapshot: AudioDeviceSnapshot?; package let freshness: SnapshotFreshness }`.

2. **Refresh generation & stale tracking in `AudioDeviceList` (`Sources/EnviousWisprAppKit/App/AudioDeviceList.swift:84-127`):**
   - Add `private var refreshGeneration: UInt64 = 0` and `private(set) var snapshotFreshness: SnapshotFreshness = .missing`.
   - Expose `var snapshotState: DeviceSnapshotState { DeviceSnapshotState(snapshot: snapshot, freshness: snapshotFreshness) }`.
   - Increment `refreshGeneration &+= 1` in `requestRefresh()` and capture `let gen = refreshGeneration` before awaiting `CoreAudioQueryLane`; in `finish(_:generation:)`, discard any superseded completion (`guard gen == refreshGeneration else { return }`).
   - On `.value(let snap)` with `snap.listReadSucceeded`: apply `snap`, set `snapshotFreshness = .current`.
   - On `.listReadFailed`, `.timedOut`, or `.busy`: retain last accepted `snapshot` for UI continuity, set `snapshotFreshness = (snapshot == nil ? .missing : .stale)`.
   - Add `func handleAudioServiceRestarted()`: increments `refreshGeneration`, sets `snapshot = nil`, `snapshotFreshness = .stale` (immediately invalidating pre-restart `AudioDeviceID`s!), calls `deviceMonitor?.reRegisterListeners()` off-main, and calls `requestRefresh()`.
   - Add `func reconcileAfterSystemWake()`: marks existing snapshot `.stale` if non-nil and calls `requestRefresh()`.

3. **Pure snapshot-backed `CaptureRouteResolver` & `ResolvedRouteTransports` (no live CoreAudio defaults):**
   - `CaptureRouteResolver.resolve(preferredInputDeviceUID: String, snapshotState: DeviceSnapshotState)` is 100% pure, synchronous, zero-HAL:
     - Uses `snapshotState.snapshot?.defaultOutputBluetoothState == .bluetooth` ONLY when `snapshotState.freshness != .missing` (and carries `routeResolutionSource` / rationale noting missing or stale snapshot distinctly from known non-Bluetooth, while live `HALUnitNative.open` `InputDeviceResolver` binding remains authoritative for actual capture!).
   - Delete `laneRouteDecision` (`AudioCaptureManager.swift:1286-1304`) and `"route_resolve"` from `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:79`).
   - `ResolvedRouteTransports.derive` (`ResolvedRouteTransports.swift:61-129`): remove live `AudioDeviceEnumerator.*` default arguments (require explicit `snapshot: AudioDeviceSnapshot?` or pure injected closures defaulting to `{ nil }`) so NO `@MainActor` caller can hit live CoreAudio through `derive()`. Distinguish missing/stale/unknown (`"unknown"`) vs known non-Bluetooth vs `helper_reported` (`actualBoundTransport`).

4. **Eliminate `default_input_uid` from `AudioUnitLane.shared` & all 4 capture/pipeline `@MainActor` `defaultInputDeviceUID()` sites:**
   - Wire `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshotState ?? .init(snapshot: nil, freshness: .missing) }` in `WisprBootstrapper.swift`.
   - `HALDeviceInputSource` receives `cachedDefaultInputDeviceUID: (@MainActor () -> String?)?` from `AudioCaptureManager.buildSource`; `armCaptureStallWatchdog()` (`:852-862`) reads it synchronously instead of submitting `lane.run("default_input_uid")`. Delete `"default_input_uid"` from `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:76`).
   - Add defaulted `var cachedSystemDefaultInputDeviceUID: String? { get }` (default `nil`) to `AudioCaptureInterface`; implement on `AudioCaptureManager` returning `deviceSnapshotProvider().snapshot?.defaultInputDeviceUID` (nil when missing or invalidated after restart).
   - Replace `AudioDeviceEnumerator.defaultInputDeviceUID()` with `audioCapture.cachedSystemDefaultInputDeviceUID` at all 4 verified sites:
     1. `Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift:20`
     2. `Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift:1140`
     3. `Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:4284`
     4. `Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:4711`
   - **Scope precision (F5):** This eliminates synchronous `@MainActor` CoreAudio reads across all verified dictation capture & failure-reporting paths (`AudioCaptureManager`, `HALDeviceInputSource`, `ResolvedRouteTransports`, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel`). Out-of-scope non-capture bootstrap closures (`WisprBootstrapper.swift:2045` `OtherAudioHold` and `:2976-2980` `DevControlDispatcher`) are untouched.

---

### 3.3 Pillar 3 — Proactive stale-unit, restart, wake, abnormal-stop & meeting hygiene

1. **Per-`HALUnitResources` `HALCaptureLivenessFlag` + `!stopped.isSet()` guard (`HALDeviceInputSource.swift`):**
   - Remove instance-level `private let captureLiveness` (`:569`) and `OpenRequest.captureLiveness` (`:1614`); allocate fresh `HALCaptureLivenessFlag()` per `HALRenderContext` in `HALUnitNative.open` (`:1887`).
   - `startCapture()` resets `renderContext?.liveness.reset()`; `captureStallWatchdogFired()` reads `renderContext?.liveness.wasReceived() ?? false`.
   - In `drainAndForward()` (`:268-271`): `case .routed: if !stopped.isSet() { liveness.markReceived() }`.

2. **Listener removal after `stop`/`uninitialize`/`dispose` (`HALDeviceInputSource.swift:2221-2238`):**
   - New native order: `stopped.set()` -> `stop` -> (`uninitialize` -> `dispose`, skipped only on `60` / `0x10004003`) -> `listenerRemoval` (exact-tuple removal still attempted on `retireQueue` and recorded in `RetirementReport.listenerRemovals`) -> `cleanup` (wake consumer, release storage iff `safe`).

3. **Sleep, display sleep, screen lock & wake reconciliation (`AppLifecycleCoordinator.swift`, `AudioCaptureInterface.swift`, `AudioCaptureManager.swift`):**
   - Add defaulted methods on `AudioCaptureInterface`: `tearDownWarmEngineForSystemSleep()`, `reconcileAfterSystemWake()`, `handleAudioServiceRestarted()` (empty defaults in `extension AudioCaptureInterface` -> 0 edits to `FakeAudioCapture.swift` or test conformers).
   - `AppLifecycleCoordinator` registers 4 observers in `runDidFinishLaunching()` and removes all 4 in `runWillTerminate()`:
     1. `NSWorkspace.willSleepNotification` -> `audioCapture.tearDownWarmEngineForSystemSleep()`
     2. `NSWorkspace.screensDidSleepNotification` -> `audioCapture.tearDownWarmEngineForSystemSleep()`
     3. `DistributedNotificationCenter.default()` `Notification.Name("com.apple.screenIsLocked")` -> `audioCapture.tearDownWarmEngineForSystemSleep()`
     4. `NSWorkspace.didWakeNotification` -> `audioDeviceList.reconcileAfterSystemWake()` + `audioCapture.reconcileAfterSystemWake()`
   - Sleep/lock retires **idle warm capture only** (`!isCapturing && startsInFlight == 0`). Wake increments `audioLifecycleGeneration`, refreshes snapshot, and retires any warm unit whose generation predates wake if idle.

4. **`kAudioHardwarePropertyServiceRestarted` — off-main listener re-registration, lifecycle-generation fence & dictation/meeting fan-out:**
   - **Off-main idempotent listener re-registration (`AudioDeviceMonitor` & `AudioSystemEventReporter`):**
     - `AudioDeviceMonitor` (`AudioDeviceManager.swift:537-610`) moves registration/removal onto a dedicated serial `listenerQueue` (not `nil`), checks every `OSStatus`, and exposes `func reRegisterListeners()` (removes prior block if registered, re-adds `kAudioHardwarePropertyDevices` + `kAudioHardwarePropertyDefaultInputDevice`, logs any non-`noErr` status).
     - `AudioSystemEventReporter` (`AudioSystemEventReporter.swift:74-158`) moves all 3 listeners (`DefaultInput`, `DefaultOutput`, `kAudioHardwarePropertyServiceRestarted`) onto a dedicated background `listenerQueue` (not `nil`), checks every `OSStatus`, and implements idempotent `reRegisterCoreAudioListeners()` off-main upon every `ServiceRestarted` callback (preventing missed subsequent resets after the first `coreaudiod` crash!).
   - **On `ServiceRestarted` (`@MainActor` hop):**
     1. Emit Sentry breadcrumb `"coreAudio.serviceRestarted"`.
     2. Call `audioDeviceList.handleAudioServiceRestarted()` (invalidates cached snapshot immediately, re-registers `AudioDeviceMonitor` off-main, schedules fresh snapshot read).
     3. Call `audioCapture.handleAudioServiceRestarted()`:
        - Always increments `audioLifecycleGeneration &+= 1` and cancels `warmEngineTeardownTask`.
        - **If `isCapturing`:** Deliver live loss **once** via the existing identity-checked interruption path (`activeSource`'s `onInterrupted?(.engineLost)` — `AudioCaptureManager.swift:647-659`), **WITHOUT clearing `activeSource` ahead of the kernel's stop tail**, so `stopCaptureNow` preserves `CaptureStopMetadata`, recovery spool finalization, and partial-audio salvage!
        - **Else if `startsInFlight == 0`:** Call `performEngineTeardown()` immediately to retire the stale warm unit.
        - **If `startsInFlight > 0` (pending open or prepare-to-capture interval):** The incremented `audioLifecycleGeneration` fences `preWarm`, `startEnginePhase`, warm reuse, and `beginCapturePhase` — when the in-flight `prepare()` returns or before `beginCapturePhase` starts capture, `lifecycleGen != audioLifecycleGeneration` detects the stale open, retires that unit immediately (`source.rebuild()`, clears `activeSource`), and throws cleanly instead of publishing a dead unit!
     4. Call `meetingCoordinator.handleAudioServiceRestarted()` -> forwards to active `MeetingRecorder.handleAudioServiceRestarted()` -> routes into existing `microphoneLost(reason: "audio_service_restarted", stall: false, generation: generation)` reopen path (`MeetingRecorder.swift:621-658`).

5. **`kAudioDevicePropertyIOStoppedAbnormally` with pre-commit atomic latch (`HALDeviceInputSource.swift`):**
   - Add `private let ioStoppedAbnormallyFlag = OSAllocatedUnfairLock(initialState: false)` on `HALUnitResources` (`latchIOStoppedAbnormally()` / `wasIOStoppedAbnormally`).
   - Register `kAudioDevicePropertyIOStoppedAbnormally` (`Global` / `Main`, `listenerQueue`) inside `HALUnitNative.open` right after `registerFormatChangeListeners` (`:1935`), storing the registration tuple in `resources.addListener(...)`.
   - Inside the HAL listener block (synchronously, before hopping to `@MainActor`): call `resources.latchIOStoppedAbnormally()`, then invoke `sink.ioStoppedAbnormally(deviceID, generation)`.
   - **Pre-commit check in `HALDeviceInputSource.prepare()` (`:1365`):** Before committing `self.liveResources = opened.resources`, check `guard !opened.resources.wasIOStoppedAbnormally else { queueRelease { opened.resources }; throw AudioError.formatCreationFailed(source: "HALDeviceInputSource.prepare.io_stopped_abnormally") }` — an early callback during open can NEVER publish a dead unit!
   - **Post-commit handler (`@MainActor handleIOStoppedAbnormally(deviceID:generation:)`):**
     - Guard `generation == liveResources?.generation`.
     - If `isCapturing`: deliver live loss **once** via `onInterrupted?(.engineLost)` (letting the manager + kernel run the existing stop metadata / spool / salvage path before teardown, matching `handleDeviceMayHaveVanished`!).
     - Else (idle warm): call `rebuild()` immediately on `retireQueue`.

6. **`MeetingRecorder.stopForQuit(deadline:)` file-close protection (`MeetingRecorder.swift:697-743`):**
   - In `stopForQuit(deadline:)`:
     1. Call `stopCapture(deadline: nil)` FIRST (synchronously stops admission, cancels `reopenTask`, marks `stopped`, queues mic teardown on `retireQueue` with **0 ms block**).
     2. Run `echo?.settleAndFlush(...)` and `micWriter?.close(until: deadline)` + `callWriter?.close(until: deadline)` FIRST so meeting audio files ALWAYS get the quit budget regardless of unrelated stuck dictation retires!
     3. ONLY AFTER both files close, if time remains before `deadline`, wait on `AudioUnitLane.shared.retireAndWait(deadline: remainingDeadline) {}` for native retire cleanup.

---

### 3.4 Pillar 4 — Telemetry on slow recoveries & admission cap visibility

1. **Carry types (`Sources/EnviousWisprAudio/AudioUnitLane.swift`):**
   - `package enum WedgeReason: Sendable, Equatable { case openQueueWedged, retireCapReached }` (on `Outcome.wedged(WedgeReason)` or separate `.capReached` case — distinguishes permanent/in-flight cap-4 refusal at admission even when no retire is running or the user quits before recovery!).
   - `package enum OpenOutcome: String, Sendable, Equatable { case opened, failed }`
   - `package struct RecoveryDetail: Sendable, Equatable` (`stopStatus: Int32?`, `uninitializeStatus: Int32?`, `disposeStatus: Int32?`, `skippedDispose: Bool`, `openOutcome: OpenOutcome?`, `openStep: String?`, `openStatus: Int32?`).
   - `ReleaseProgress` stores `step`, `detail`, and `unitDisposed` under its `OSAllocatedUnfairLock`.
   - `AudioUnitLane.open` adds defaulted `recoveryDetail: @escaping @Sendable (Value) -> RecoveryDetail? = { _ in nil }`.
   - `AudioUnitLane.Hooks.operationRecovered` appends `_ detail: RecoveryDetail?`.
2. **Closed vocabularies & emitter (`CoreAudioLaneReporting.swift`, `TelemetryService.swift`):**
   - Remove `"route_resolve"` and `"default_input_uid"` from `AudioUnitLaneReporting.readForOperation` (leaving the exact 6 lane operations: `microphone_start`, `microphone_release`, `running_probe`, `warm_bind_check`, `native_rate`, `device_liveness`).
   - Add `CoreAudioReadTelemetry.OpenOutcome` (`opened`, `failed`) and `CoreAudioReadTelemetry.OpenStep` (`find_component`, `instance_new`, `enable_input`, `disable_output`, `set_device`, `query_native_format`, `native_format`, `converter`, `stream_format`, `set_callback`, `initialize`, `start`, `no_microphone_found`, `io_stopped_abnormally`, `other`).
   - Add optional `recovered`-only parameters to `TelemetryService.coreAudioReadStuck(...)`: `stopOSStatus`, `uninitializeOSStatus`, `disposeOSStatus`, `skippedDispose` (`true` only), `openOutcome`, `openStep`, `openOSStatus`. Omitted on `timed_out` and whenever nil (never zero-filled).
   - **Privacy & population labeling (C6):** Keep all device UIDs strictly out of PostHog `audio.core_audio_read_stuck` (preserving existing authorized Sentry routing in `AudioCaptureFailureExtras`). Label `refused_while_stuck` by version/population in `posthog-events.md` & `telemetry-emitter-registry.txt` (pre-`#4934` `v2.6.2` counted reads+opens behind any stuck job; post-`#4934` counts opens/reads refused while `openQueue` is wedged or opens refused at cap 4 while retire is stuck, and remains quit-censored — while admission-time cap refusals surface uncensored on Sentry `ENVIOUSWISPR-9G` `capture.error_source = HALDeviceInputSource.prepare.retire_cap_reached` and PostHog `audio.input_resolution` `prepare_failed_step`).

---

## 3a. Metric Definition, Baseline & Before/After Comparison Protocol, and Earliest Failure Point

### 3a.1 Locked Production Baseline & Post-Fix Comparison Rules

Source artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md` (locked window `2026-11-20 18:58:00 UTC` – `2026-11-28 20:30:00 UTC`, macOS prod, dev & Android excluded).

**Statistical & slicing rules (C10):**
- **Early directional read:** At baseline rate (`3.43 / 10k` starts), `5,000` starts expects only `~1.7` `ENVIOUSWISPR-9G` notices — treat `7 days / 5,000 starts` as an **early directional read**, NOT proof of zero regressions. Report exact rates, exposure (`starts`, `installs`), and binomial confidence intervals sliced by **OS build × transport × `warm_engine_policy`**, shown both **with and without User A**.
- **Next-press recovery proof:** Require observed `microphone_release` `timed_out` episodes in `<NEXT_RELEASE>` to assess whether the immediately following press succeeded without `lane_wedged` / `mic_not_responding`.
- **Latency tail completeness:** Report press-to-first-audio `p99` where observable, AND separately count missing-join and `> 10,000 ms` start attempts (so slow starts are never silently dropped by the `0..10000 ms` join filter).
- **Dev payload verification:** Before tagging release, confirm both Dev PostHog and Dev Sentry receive the exact expected schemas (zero UIDs in PostHog, exact `capture.error_source` + breadcrumb keys in Sentry).

#### Primary `#4934` Target Metrics

| Metric (`PROD-BASELINE-SCOREBOARD.md`) | Baseline `v2.6.1` (`29,163` starts) | Baseline `v2.6.2` (`5,826` starts) | Combined Baseline (`34,989` starts) | Post-Fix Evaluation (`<NEXT_RELEASE>`) |
|---|---:|---:|---:|---|
| Sentry `ENVIOUSWISPR-9G` (`audio.microphone_not_responding`) | `10` / `2` inst (`3.43 / 10k`) | `2` / `2` inst (`3.43 / 10k`) | **`12` / `3` inst (`3.43 / 10k`)** | **`0` `lane_wedged`** from stuck release (`<4` cap); **`0` preflight-budget** `prepare.timed_out`; separate `retire_cap_reached` count |
| `dictation.terminal{reason=mic_not_responding}` | `10` / `2` inst (`3.43 / 10k`) | `2` / `2` inst (`3.43 / 10k`) | **`12` / `3` inst (`3.43 / 10k`)** | Drop toward `0` on `built_in` mics (report with/without User A & CI) |
| `pipeline.failed{error_code=mic_not_responding}` | `13` / `4` inst (`4.46 / 10k`) | `3` / `3` inst (`5.15 / 10k`) | **`16` / `6` inst (`4.57 / 10k`)** | Sharp drop; **`0`** from `microphone_probe` or stuck-release `lane_wedged` |
| `audio.core_audio_read_stuck` `microphone_release` `timed_out` | `9` / `5` inst (`0.309 / 1k`) | `2` / `2` inst (`0.343 / 1k`, 2/2 `stop`) | **`11` / `6` inst (`0.314 / 1k`)** | OS 15 s stop may still occur; verify next-press recovery succeeds, `refused_while_stuck = 0` (version-labeled), and `stop_os_status` / `skipped_dispose` populated on recovery |
| `audio.core_audio_read_stuck` `microphone_probe` `timed_out` | `1` / `1` inst (`0.34 / 10k`) | `0` (`0.00 / 10k`) | **`1` (`0.29 / 10k`)** | **`0`** from removed `route_resolve` / `default_input_uid` |
| `audio.core_audio_read_stuck` `microphone_start` `timed_out` | `9` / `5` inst (`3.09 / 10k`) | `6` / `1` inst (`10.30 / 10k`) | **`15` / `6` inst (`4.29 / 10k`)** | No rise; `open_outcome` / `open_step` / `open_os_status` populated on recovery |

#### Heartpath Reliability & Latency Regression Guardrails

| Guardrail Metric | `v2.6.0` Control (`19,747` starts) | Combined `v2.6.1+v2.6.2` (`34,989` starts) | Post-Fix Regression Red Line |
|---|---:|---:|---|
| Dictation completion rate (`term_completed / starts`) | `89.48%` | **`91.47%`** | **Stay `>= 90.97%`** (`-0.50 pp` floor from `91.47%` baseline) |
| Missing terminal gap (`(starts - terminals) / starts`) | `0.005%` | **`0.020%`** | Stay `< 0.10%` |
| `mic_would_not_open` (`pipeline.failed` / `10k`) | `2.03 / 10k` | **`0.29 / 10k`** | Do not exceed `1.94 / 10k` |
| `no_audio_captured` (`dictation.terminal` / `10k`) | `2.53 / 10k` | **`2.29 / 10k`** | Must not spike (guards `captureLiveness` / premature retire) |
| `zero_signal` (`dictation.terminal` / `10k`) | `47.60 / 10k` | **`24.01 / 10k`** | Stay within `~24 / 10k` band |
| `asr_empty_despite_audio` (`dictation.terminal` / `10k`) | `83.56 / 10k` | **`85.46 / 10k`** | Stay `<= 90 / 10k` |
| `audio_interrupted` (`dictation.terminal` / `10k`) | `0.00 / 10k` | **`0.29 / 10k`** | Must not rise (guards overlapping AUHAL contention) |
| `built_in` `start->inv` p50 / p95 / p99 (`ms`) + missing/`>10 s` | — | **`113 / 452 / 645`** (`off`: `159 / 568 / 994`) | No regression > +50 ms p50 / +150 ms p95; track missing/`>10 s` separately |
| `usb` `start->inv` p50 / p95 / p99 (`ms`) | — | **`103 / 504 / 767`** | No regression > +50 ms p50 / +150 ms p95 |
| `bluetooth` `start->inv` p50 / p95 / p99 (`ms`) | — | **`92 / 473 / 873`** | No regression > +50 ms p50 / +150 ms p95 |
| `built_in` `vad_first_chunk` p50 / p95 / p99 (`ms`) | — | **`103.1 / 308.1 / 314.4`** | No regression; add press-to-first-audio p99 where observable |

### 3a.2 Local Before-vs-After Comparison Table (Worktree UAT)

Source artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-152810-4934-baseline-before-a290/baseline-before.md`. Parakeet / `BlackHole 2ch` is compared **like-for-like**; Whisper and physical-mic checks are reported in their own reference rows.

| Check | Baseline (`main` `1dbbdbf51`, `@baseline-runner` #32) | After Fix (this branch) | Pass Criterion |
|---|---|---|---|
| Filtered `scripts/xcode-test.sh` (20 suites on `enviousm1`) | **191 / 191 `@Test` funcs (`218` cases) PASS in `8.171s`** | All existing + new suites pass | 0 failures, 0 timeouts |
| Like-for-like healthy (`enviousm6`, `BlackHole 2ch`, Parakeet, `seconds30`, 3 takes + idle teardown) | **3/3 `completed`**, cold `PTT=42ms` (`prepare=28ms`), warm `PTT=15ms`, `Pipeline=0.119–0.159s`, idle teardown `26ms`, 0 `read_stuck` | 3/3 `completed`, pasted text verified in destination app, 0 `read_stuck` | Parity (no regression > +25 ms) |
| Like-for-like healthy (`enviousm6`, `BlackHole 2ch`, Parakeet, `off`, 3 back-to-back takes) | **3/3 `completed`**, cold `PTT=46–50ms` (`prepare=30–34ms`), `Pipeline=0.114–0.136s`, stop-to-retire `20–23ms`, 0 `read_stuck` | 3/3 `completed`, pasted text verified in destination app, 0 `read_stuck` | Parity (healthy teardowns `<= 1.0 s` stay sequential) |
| Separate reference: Whisper (`seconds30` + `off`) & physical built-in mic (`seconds30` reference: cold `77–92ms`, warm `7–20ms`, 6/6) | Physical built-in ref 6/6; Whisper separate ref | Whisper + physical mic complete cleanly, pasted text verified | 0 errors, clean transcripts |
| Fault Pass A (`EW_FAULT_INJECTION=1`, `off`, `force_core_audio_stall(10,unit:retire)`, press at **`+0.2 s`**) | *(Not run in baseline — new grace-window pass)* | Take 2 opens after `<= 1.0 s` grace, records, pastes expected text in destination app | Take 2 completes & pastes |
| Fault Pass B (`EW_FAULT_INJECTION=1`, `off`, fresh `force_core_audio_stall(10,unit:retire)`, press at **`+6.51 s`** — apples-to-apples!) | **REFUSED at `+6.51s`** — `activeDriver = {state: "error", reason: "mic_not_responding"}`, 0 capture | Take 2 opens with **0 ms grace wait**, records, pastes expected text in destination app; `read_stuck` `timed_out` (`release_step=not_started`, because injector delays pre-native) & `recovered` (`refused_while_stuck=0`, `stop_os_status=0`) verified in Dev PostHog + Sentry | **0 refusals**, Take 2 completes & pastes |
| Fault Pass C (Cocoa quit during fresh `force_core_audio_stall(10,unit:retire)`) | Normal quit: clean exit, 0 crashes | Bounded exit within quit deadline, **0 crashes**, next launch dictates cleanly | Clean exit & next-launch recovery |

### 3a.3 Earliest Failure Point

1. **Build-time (Layer 2):** Swift 6 strict concurrency (`Sendable`), `AudioCaptureInterface` & `MeetingRecording` conformance, exhaustive `CoreAudioReadTelemetry` switches.
2. **Local test-time (Layer 3):** Deterministic `ManualTimers`/`ManualClock` tests + parent-red proofs in each owning chunk catch probe-vs-dispose UAF, lock re-entrancy, capacity-cap bypass, lost PTT cache-warm shifts, restart listener re-registration, meeting quit ordering, schema drift, and capture-path `@MainActor` HAL calls in seconds.
3. **Local Live UAT (Layer 3.5):** Separate `+0.2 s`, `+6.51 s`, and quit-during-stall passes + Dev PostHog/Sentry payload checks verify real CoreAudio behavior before push.

---

## 3b. Ownership justification

- **Owners touched (existing classes only; zero new coordinators/managers; zero `AppState` additions):**
  1. `AudioUnitLane` (`AudioUnitLane.swift`): owns `queue` + `retireQueue`, single-token capacity reservation, 1.0 s grace window, and atomic quit barrier.
  2. `HALUnitResources` & `HALDeviceInputSource` (`HALDeviceInputSource.swift`): own `probeGate`, per-unit `HALCaptureLivenessFlag`, empirical stop-timeout bypass, listener order, and pre-commit `IOStoppedAbnormally` latch.
  3. `AudioDeviceSnapshot` / `AudioDeviceMonitor` (`AudioDeviceManager.swift`) & `AudioDeviceList` (`AudioDeviceList.swift`): own off-main cached HAL device facts, refresh generation, freshness state, and off-main monitor re-registration.
  4. `AudioCaptureManager` (`AudioCaptureManager.swift`) & `MeetingRecorder` (`MeetingRecorder.swift`): consume snapshot state / lifecycle-generation fencing and route restart/sleep/wake/quit through existing interruption & file-close authorities.
  5. `AppLifecycleCoordinator`, `AudioSystemEventReporter`, `MeetingCoordinator` (`EnviousWisprAppKit`): thin OS-notification & HAL-system-object bridges.

### Active-epic cross-check

1. **Parent epic file path:** `docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md` (alongside `#317` user-visible bugs).
2. **Direction signal for the proposed owners:** Epic `#319` (`§0.3`, Phase E `#502` / Phase F `#503` / PR-B.4 `#763`) actively shrinks central state bags (`AppState`) by placing audio/lifecycle responsibilities inside domain modules (`EnviousWisprAudio`) and thin composition-root forwarders (`AppLifecycleCoordinator`, `AudioSystemEventReporter`). It does not shrink `AudioUnitLane`, `HALUnitResources`, or `AudioDeviceSnapshot` (built under `#4021`/`#4601`).
3. **Consistency with that direction:** Aligned — `AppState` gains zero properties, `EnviousWisprAudio` stays AppKit-free and telemetry-free, and capture/failure-reporting HAL reads consolidate onto `AudioDeviceSnapshot`.

---

## 3c. Single-authority check

1. **Cached system-default input UID & route/output transport facts:** Previously read across 6 capture/pipeline sites (`AudioCaptureManager.swift:1291`, `HALDeviceInputSource.swift:857`, `ResolvedRouteTransports.swift:65-69`, `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`). Existing authority: `AudioDeviceSnapshot` / `AudioDeviceSnapshotReader` (`AudioDeviceManager.swift:621, 709`) managed by `AudioDeviceList` (`AudioDeviceList.swift:13`) on `CoreAudioQueryLane`. **Consolidation:** strengthen `AudioDeviceSnapshot` + `AudioDeviceList` (generation + freshness) and delete/replace all 6 scattered direct reads, enforced by `AudioUnitLaneCallSiteTests`.
2. **Per-press microphone budget:** Previously passed as a value-type `ContinuousClock.Instant` causing PTT `warmUpFromCache` shift loss (`RecordingStarter.swift:536, 637`). Consolidated into one `MicrophoneStartBudget.PressBudget` reference carried across PTT + Toggle + kernel rebuild.
3. **Same-handle AUHAL safety & retirement:** Consolidated in `HALUnitResources` (`probeGate` + `retire`) and `AudioUnitLane` (single lock-held `registerRetireLocked` + capacity token).
4. **Reason-to-change guardrail:** `CoreAudioQueryLane` (cached idle snapshots) and `AudioUnitLane` (`open`/`probe` vs decoupled `retireQueue`) stay separate because their latency and failure domains differ; dictation and meetings keep their own existing interruption paths (`AudioCaptureManager.onEngineInterrupted` vs `MeetingRecorder.microphoneLost`).

§3c-answer: partial-consolidation via AudioDeviceSnapshot, MicrophoneStartBudget.PressBudget, HALUnitResources and AudioUnitLane

---

## 4. Contract deltas

1. **`AudioUnitLane` (`AudioUnitLane.swift`):**
   - **Changed:** Internal serial `retireQueue`; `retireGraceWindow = .seconds(1)`; `maxUnretiredUnits = 4`; `WedgeReason` (`.openQueueWedged`, `.retireCapReached`); `OpenOutcome`, `RecoveryDetail`; `ReleaseProgress.recordResult`/`unitDisposed`; single-token capacity reservation; `open(...)` `prepareLateRetire` & `recoveryDetail`; 7-arg `Hooks.operationRecovered`.
   - **Semantics:** Fault isolation (stuck `retire` is a release **Failure**, NOT an `openQueue` wedge until cap 4). Cap-4 refusal is a hard admission **Failure** (`retire_cap_reached`).
   - **Invariants:** Zero lock re-entrancy; zero callbacks/signals under `state` lock; `whenAvailable`/`drainForTesting()` resolves only when both `outstanding` and `retireOutstanding` are empty.
   - **Legacy data compatibility:** Not persisted.

2. **`HALUnitResources` (`HALDeviceInputSource.swift`):**
   - **Changed:** `probeGate` (`withNativeUnitForProbe` / `claimRetirement`); `ioStoppedAbnormallyLatched`; empirical stop-return skip (`60` / `0x10004003` only); `removeListener` moved after `stop`/`uninitialize`/`dispose`; `RetirementReport.skippedDispose: Bool`.
   - **Semantics:** **Bypass** of stacked `Uninitialize`/`Dispose` ONLY for empirical StopIO timeout return codes; exact-tuple listener removal still runs; storage freed iff `(stopStatus ?? noErr) == noErr && disposeStatus == noErr`.
   - **Legacy data compatibility:** Not persisted.

3. **`MicrophoneStartBudget.PressBudget` (`AudioCaptureInterface.swift`, `PipelineVocabulary.swift`):**
   - **Changed:** New `@MainActor` reference type holding immutable `pressOrigin` + mutable `deadline`; carried on `PipelineEvent.preWarm` and `.toggleRecording`.
   - **Semantics:** Single shared start budget excluding non-mic preflight waits without weakening abandonment refusal.
   - **Legacy data compatibility:** Not persisted.

4. **`AudioDeviceSnapshot` / `DeviceSnapshotState` / `AudioDeviceList` / `AudioDeviceMonitor`:**
   - **Changed:** Added `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, `OutputBluetoothState`, `SnapshotFreshness` (`missing`/`current`/`stale`), `AudioDeviceList.refreshGeneration`, `handleAudioServiceRestarted()`, `reconcileAfterSystemWake()`, and `AudioDeviceMonitor.reRegisterListeners()` off-main.
   - **Semantics:** Cached **Fallback** observation with explicit freshness & generation fencing.
   - **Legacy data compatibility:** Not persisted.

5. **`AudioCaptureInterface` & `MeetingRecording`:**
   - **Changed:** Defaulted `cachedSystemDefaultInputDeviceUID`, `tearDownWarmEngineForSystemSleep()`, `reconcileAfterSystemWake()`, `handleAudioServiceRestarted()` on `AudioCaptureInterface`; defaulted `handleAudioServiceRestarted()` on `MeetingRecording`.
   - **Semantics:** Non-blocking `@MainActor` observation & lifecycle commands; all existing test conformers (including frozen `FakeAudioCapture.swift`) compile untouched.
   - **Legacy data compatibility:** Not persisted.

6. **`audio.core_audio_read_stuck` telemetry (`CoreAudioLaneReporting.swift`, `TelemetryService.swift`):**
   - **Changed:** Removed `route_resolve` and `default_input_uid` from `readForOperation` (exact 6-key set). Added optional `recovered`-only properties: `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose` (`true` only), `open_outcome`, `open_step`, `open_os_status`.
   - **Semantics:** Additive rare-failure diagnostics; zero UIDs/names in PostHog; `refused_while_stuck` population labeled by version.
   - **Legacy data compatibility:** Backward-compatible optional PostHog/Sentry properties.

---

## 5. E2E state & lifecycle audit

| Population to enumerate | Named counterexample (`file:line`) — or authority + enumeration proving none |
|---|---|
| Conditions already present **before entry into the first state** | (1) `AudioDeviceList` `snapshotFreshness == .missing` at cold launch / Onboarding Practice (`AudioDeviceList.swift:16`, `WisprBootstrapper.swift:1573-1595`): `CaptureRouteResolver` treats output BT as `.unknown` (capture still opens `.halDeviceInput` normally), `cachedSystemDefaultInputDeviceUID == nil`. (2) Pre-existing stuck retire (`age >= 1.0 s`) or permanent cap-4 zombies: `.open` pays 0 ms wait if `usedCapacity < 4`, or fails closed at admission with `.retireCapReached` if `>= 4`. (3) Start already abandoned before reaching `AudioCaptureManager` (`AudioCaptureManager.swift:272`): `PressBudget.excludePreflight` checks `originDeadline` abandonment and refuses to shift. |
| Live / new item — reachable in production? | All production paths wired in `WisprBootstrapper.swift`, `AppLifecycleCoordinator.swift`, `AudioSystemEventReporter.swift`, `MeetingCoordinator.swift`, `HALUnitNative.open`. `force_core_audio_stall` stays `#if DEBUG`. |
| Saved / reloaded item | None persisted on disk (all touched types are in-memory process-lifetime state; `warmEnginePolicy` setting unchanged). |
| Retry or re-run (sequential) | (1) Format-stabilization rebuild (`RecordingSessionKernel.swift:1813`) spends the same `PressBudget.deadline`. (2) Meeting mic reopen (`MeetingRecorder.swift:648`) mints a fresh budget on each reopen and shares `AudioUnitLane` cap cleanly. (3) Take N+1 after Take N stuck retire gets fresh per-unit `HALCaptureLivenessFlag` and `HALUnitResources.probeGate`. |
| Background / async completion arriving **after** the state moved | (1) Superseded `AudioDeviceList` refresh (`AudioDeviceList.swift:95`): dropped by `gen != refreshGeneration`. (2) Late `open` returning after abandon/deadline (`AudioUnitLane.swift:448`): single tracked retire published in `retireOutstanding` before open clears `outstanding`; empty handoff releases slot cleanly. (3) Late `IOStoppedAbnormally` / `DeviceIsAlive`: pre-commit latched on `HALUnitResources`; post-commit dropped if `generation != liveResources?.generation`. (4) Late retiring consumer draining ring (`HALDeviceInputSource.swift:269`): blocked by `!stopped.isSet()` AND isolated on old unit's `HALCaptureLivenessFlag`. (5) In-flight `prepare()` completing after `ServiceRestarted` / wake: fenced by `audioLifecycleGeneration` and retired immediately. |
| Every **user command** during **each** in-flight state | (1) PTT release / Cancel during `isSelectedModelInstalled`, `warmUpFromCache`, or `makeSessionConfig`: existing guards (`RecordingStarter.swift:489, 610, 829, 872`, `RecordingSessionKernel.swift:1570`) fire BEFORE `excludePreflight`; abandoned starts refuse. (2) Release / Cancel during 1.0 s grace wait: `terminate(job)` fires `graceWake` outside lock, releases reserved slot, runs 0 native work. (3) Quick PTT release in Onboarding Practice: abandons cleanly with no stuck overlay or leaked unit. |
| Every **lifecycle / preemption event** without user command | (1) App quit (`WisprBootstrapper.swift:4165`): `AppLifecycleCoordinator.runWillTerminate()` removes all 4 power/lock observers & tears down `AudioSystemEventReporter`; `MeetingRecorder.stopForQuit` stops admission synchronously, settles echo + closes BOTH files FIRST, then waits on remaining deadline for native retire; `AudioUnitLane.retireAndWait` atomically chains `queue` (if open/probe active) -> `retireQueue`. (2) Sleep/display-sleep/screen-lock: retires idle warm capture only. (3) Wake: invalidates/refreshes snapshot + reconciles warm unit generation. (4) `ServiceRestarted`: off-main listener re-registration (`AudioSystemEventReporter` + `AudioDeviceMonitor`), immediate snapshot invalidation, lifecycle-generation fence, dictation live interruption (preserving stop metadata/spool/salvage) + meeting `microphoneLost` reopen. (5) `IOStoppedAbnormally`: pre-commit latch rejects publish; idle `rebuild()`; live `onInterrupted?(.engineLost)`. |
| Every **async completion** absent, duplicate, late, or superseded | (1) `AudioOutputUnitStop` never returns before quit: bounded by quit deadline; storage retained. (2) Duplicate `retire()` on same `HALUnitResources` (`:2217`): returns cached `report`, idempotent. (3) Concurrent probe + retire on same handle: `probeGate` defers retire until active probe exits, then dispatches once. (4) Queued opens against remaining cap: admission-time slot reservation prevents over-admission. |
| User command **after** completion | Changing `warmEnginePolicy` to `.off` retires idle unit on `retireQueue`; persistent cap-4 error directs support/user to quit & reopen EnviousWispr (reclaims all zombie AUHALs). |

### Closed-set async edge-case enumeration (`async-edge-case-enumeration`)

| Event class | `open` in 1.0 s grace | `open` / `running_probe` on `queue` | `retire` on `retireQueue` | Preflight awaits (`PressBudget`) |
|---|---|---|---|---|
| **Interrupted** (cancel/abandon/quit) | `terminate(job)` fires `graceWake` outside lock; releases reserved slot | Open late unit transfers slot to `retireQueue`; quit chains `queue` -> `retireQueue` under one deadline | Quit returns `false` at deadline; `MeetingRecorder` closes files BEFORE native wait | Existing guards bail before shift; `originDeadline` abandonment blocks shift |
| **Deleted** (USB hot-unplug / Continuity vanish) | Grace finishes/expires -> opens current live device | `failedOpenError` transfers slot to `retireQueue` | Non-timeout error (`!dev`/`!obj`/`-50`) still runs `Uninitialize`+`Dispose`; slot freed if `dispose == noErr` | Next `prepare()` resolves fresh device list |
| **Mutated** (settings / mic / warm policy) | `resolveSource` snapshotted `preferred` + `channelMap` | `startsInFlight > 0` blocks `reconcileWarmEnginePolicy` | New take opens against new settings on `queue` | `reconcileSelectedBackendIfNeeded()` re-runs after `isSelectedModelInstalled` |
| **Concurrent** (2nd press / meeting reopen / simultaneous probe+retire) | Admission slot reservation caps queued opens at 4; 2nd press abandons 1st | `HALUnitResources.probeGate` prevents probe racing dispose on same handle | Serial `retireQueue`; head age `>= 1.0 s` gives 0 ms grace wait for new open | `beginMinting()` / `active.state.isActive` serializes starts |
| **Nil** (`snapshot == nil`, empty handoff, `context == nil`) | `retireRunningStartedAt ?? retireOldestEnqueuedAt` | Empty `handoff.take() == nil` consumes 0 retire slots and releases open reservation | `context == nil` skips storage release cleanly | `cachedSystemDefaultInputDeviceUID` returns `nil` (omitted) |
| **Stale** (old generation / superseded refresh / `ServiceRestarted`) | Rechecks caller/deadline after wake | `audioLifecycleGeneration` rejects pre-restart open before publish; `ioStoppedAbnormallyLatched` rejects dead unit | Old listeners dropped by `generation`; old `HALCaptureLivenessFlag` isolated per unit | `isCurrent(sid)` after `warmUpFromCache`; `endedDuringStartUp` after preflight |

**Pre-terminal ordering:** `context?.stopped.set()` precedes all native teardown; `probeGate.retireClaimed = true` precedes any native `stop`/`dispose`; `AudioOutputUnitStop` precedes `Uninitialize`/`Dispose`/`listenerRemoval`/`storageReleased`; single tracked late retire publishes into `retireOutstanding` before open clears `outstanding`; `MeetingRecorder.stopForQuit` settles echo and closes files before waiting on unrelated native retire; live `ServiceRestarted`/`IOStoppedAbnormally` delivers `onInterrupted?(.engineLost)` before `activeSource` is cleared.

---

## 6. Downstream consumer matrix

| Contract delta | Consumer | Current behavior | Required behavior | Code change? | Verified by |
|---|---|---|---|---|---|
| `AudioDeviceSnapshot` + `AudioDeviceList` freshness/generation + `AudioDeviceMonitor` off-main re-registration | `AudioDeviceList`, `AudioCaptureManager`, `AudioSystemEventReporter` | Single-shot listener registration; no generation guard; no stale state | Generation-fenced publish, `.missing`/`.current`/`.stale` state, off-main idempotent re-registration | Yes | `AudioDeviceSnapshotReaderTests`, `AudioDeviceListSnapshotTests` |
| `AudioUnitLane` decoupled `retireQueue`, `probeGate`, capacity token, `WedgeReason`, 7-arg `Hooks.operationRecovered` | `HALDeviceInputSource`, `CoreAudioLaneReporting`, `TelemetryService`, `AudioUnitLaneTests`, `StuckReleaseStepTests` | Single queue, 6-arg hook, stuck retire wedges reads/opens | Atomic cutover in Chunk 2: probe-safe retire, cap-4 refusal `retire_cap_reached`, 7-arg hook + recovery fields | Yes | `AudioUnitLaneTests`, `StuckReleaseStepTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `CoreAudioReadTelemetryTests` |
| Remove `route_resolve` & `default_input_uid` | `CoreAudioLaneReporting.readForOperation`, `CoreAudioReadTelemetryTests`, `CrashQualificationEndpointTests`, `AudioUnitLaneCallSiteTests`, `AudioCaptureManagerResolutionTests` | 8-entry map (`>= 8` & exact set equality); `CrashQualificationEndpointTests` has `route_resolve` in valid args (and already has `running_probe`); syntax guard flags `routeResolver.resolve` & expects `failedOpenError` exemption | Exact 6-entry map (`everyLaneJobNameIsMapped` exact equality green); move `route_resolve` & `default_input_uid` into `badStallCommandsArmNothing`; update syntax guard in same chunk (Chunk 2); update `AudioCaptureManagerResolutionTests` to gate `isRunningOnLane`/`prepare()` | Yes | `CoreAudioReadTelemetryTests`, `CrashQualificationEndpointTests`, `AudioUnitLaneCallSiteTests`, `AudioCaptureManagerResolutionTests` |
| `ResolvedRouteTransports.derive` explicit snapshot inputs | `AudioCaptureManager`, `ResolvedRouteTransportsGridTests`, `AutoInputDeviceAuthorityFreezeTests` | Live `AudioDeviceEnumerator` defaults on `@MainActor`; `ResolvedRouteTransports.swift` in freeze `permitted` | Pure snapshot/closure inputs (no live defaults); remove `ResolvedRouteTransports.swift` from `AutoInputDeviceAuthorityFreezeTests.permitted` | Yes | `ResolvedRouteTransportsGridTests`, `AutoInputDeviceAuthorityFreezeTests`, `AudioUnitLaneCallSiteTests` |
| `PressBudget` across PTT + Toggle | `PipelineVocabulary`, `KernelDictationDriver`, `RecordingStarter`, `RecordingSessionKernel`, `RecordingStarterStartPathTests`, `KernelMicrophoneStartBudgetTests` | Value-type deadline loses PTT `warmUpFromCache` shift; `preflightWaitSpendsTheBudget` asserts preflight spends budget | One `PressBudget` carried end-to-end; invert preflight test + prove PTT cache-warm shift survival, abandonment, supersession, and rebuild sharing | Yes | `RecordingStarterStartPathTests`, `KernelMicrophoneStartBudgetTests` |
| `AudioCaptureInterface` defaulted additions | `FakeAudioCapture.swift` (`criticalTestSources`) + 8 other test conformers | Conform to `AudioCaptureInterface` | Compile unchanged via `extension AudioCaptureInterface` defaults (**0 lines edited in `FakeAudioCapture.swift`**) | No | Build + critical tests |
| `ServiceRestarted` / wake / sleep-lock + `MeetingRecorder` quit ordering | `AppLifecycleCoordinator`, `AudioSystemEventReporter`, `MeetingCoordinator`, `MeetingRecorder`, `WisprBootstrapper` | No sleep/lock/restart/wake audio reconciliation; `MeetingRecorder.stopForQuit` waited for native retire before file close | Wire sleep/lock/wake + off-main restart re-registration + dictation/meeting fan-out + meeting file-close-first quit order | Yes | `MeetingRecorderTests`, `AudioEventRouterTests`, `AudioCaptureManagerResolutionTests` |
| `audio.core_audio_read_stuck` additive recovery fields | PostHog, Sentry breadcrumbs, `scripts/telemetry-emitter-registry.txt`, `.claude/knowledge/posthog-events.md` | 6 existing keys | Additive `recovered`-only fields, version-labeled `refused_while_stuck`, zero UIDs in PostHog, Dev payload verification before release | Yes (docs/registry) | `CoreAudioReadTelemetryTests`, Dev PostHog/Sentry check |

---

## 7. Failure-mode × caller table

| Failure mode | Origin | Caller | Expected UX | Expected persisted state | Expected metadata stamp | Expected retry |
|---|---|---|---|---|---|---|
| `AudioOutputUnitStop` hangs 15 s (`usedCapacity < 4`) | `HALUnitResources.retire` on `retireQueue` | Background teardown | **None** — next press succeeds after `<= 1.0 s` grace (0 ms once head age `>= 1.0 s`) | None | `audio.core_audio_read_stuck` `timed_out` (`release_step=stop`) at 5 s; `recovered` at 15 s with `refused_while_stuck=0`, `stop_os_status`, `skipped_dispose` | Automatic |
| `AudioOutputUnitStop` returns empirical match `60` (`ETIMEDOUT`) or `0x10004003` (`MACH_RCV_TIMED_OUT`) | `HALUnitResources.retire` | `retireQueue` | None; callback storage retained safely until exit; exact-tuple listener removal still attempted | None | `stop_os_status=60` (or `268451843`), `skipped_dispose=true`, `uninitialize_os_status`/`dispose_os_status` omitted; permanent slot charge (+1) | Allowed up to cap 4 |
| `usedCapacity >= 4` (in-flight or permanent zombie cap, including with 0 running retires) | `AudioUnitLane.open` admission / pre-native recheck | `HALDeviceInputSource.prepare` -> `RecordingStarter` / `RecordingSessionKernel` / `MeetingRecorder` | Existing `TerminalNoticeReason.micNotResponding` notice (support guidance: quit & reopen EnviousWispr) | None | Distinct `AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.retire_cap_reached")` on Sentry `ENVIOUSWISPR-9G` + `audio.input_resolution` `prepare_failed_step` (uncensored by quit!); `refused_while_stuck += 1` if retire stuck | User quits & reopens app |
| `openQueue` wedged (`microphone_start` or probe `> limit`) | `AudioUnitLane` | `HALDeviceInputSource.prepare` | Existing `micNotResponding` notice | None | `AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.lane_wedged")`; recovery emits `open_outcome`, `open_step`, `open_os_status` | Automatic on `openQueue` recovery |
| Preflight await (`isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig`) takes 2-4 s | `RecordingStarter` / `RecordingSessionKernel` | Dictation start (PTT & Toggle) | Starts normally with full 5 s mic budget | Normal take | None | N/A |
| `AudioDeviceSnapshot` `.missing` or `.stale` (cold launch, Onboarding Practice, or stuck `CoreAudioQueryLane`) | `AudioDeviceList.snapshotState` | `AudioCaptureManager`, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel` | Dictation starts normally (zero MainActor block; live `InputDeviceResolver` stays authoritative) | Normal take | Route/transport labels reflect explicit missing/stale/`"unknown"`; `input_device_uid_system_default` omitted when nil | Refreshes asynchronously |
| `kAudioHardwarePropertyServiceRestarted` | `AudioSystemEventReporter` | `AudioDeviceList`, `AudioCaptureManager`, `MeetingCoordinator` / `MeetingRecorder` | Idle: silent warm teardown & snapshot invalidation. Live dictation: single `.engineLost` interruption preserving stop metadata/spool/salvage. Live meeting: `microphoneLost` reopen | Live dictation: salvage/interrupted terminal. Live meeting: continuous file with gap | Sentry breadcrumb `coreAudio.serviceRestarted`; off-main listener re-registration with checked status | Next press opens fresh unit; meeting reopens automatically |
| `kAudioDevicePropertyIOStoppedAbnormally` (pre-commit vs live vs idle) | `HALUnitNative` listener | `HALDeviceInputSource` | Pre-commit: latched, rejects publish cleanly. Idle: silent `rebuild()`. Live: single `.engineLost` interruption preserving stop metadata/spool/salvage | Live: salvage/interrupted terminal | `btRouteLog` + existing `.engineLost` telemetry | Next press opens fresh unit |
| System sleep / display sleep / screen lock vs wake | `AppLifecycleCoordinator` | `AudioCaptureManager`, `AudioDeviceList` | Silent (idle warm teardown on sleep/lock; wake reconciles snapshot + generation) | None | `btRouteLog` | Next press after wake opens fresh unit |
| Partial failure: `MeetingRecorder.stopForQuit` during unrelated stuck dictation retire | `MeetingRecorder.stopForQuit` | `MeetingCoordinator.prepareForTermination` | Bounded clean quit; meeting audio files closed intact | Complete meeting audio files | Normal `StopReport` | Next launch clean |

---

## 8. Caller-visible signals audit

| Signal | Producer / write | Consumers (§6 rows) | Meanings to distinguish | Falsifying case + `file:line` |
|---|---|---|---|---|
| Snapshot / last-known value | `AudioDeviceList.snapshotState` (`AudioDeviceList.swift:16`) | `CaptureRouteResolver`, `ResolvedRouteTransports`, `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`, `HALDeviceInputSource.swift:857` | `.missing` vs `.stale` vs `.current`; `.unknown` vs known `.nonBluetooth` | Superseded refresh must not overwrite newer state (`AudioDeviceList.swift:95`); `ServiceRestarted` must invalidate cached snapshot immediately; `nil` UID must omit key (never `""`). |
| Identity-bearing field | `HALUnitResources.generation` (`HALDeviceInputSource.swift:2031`), `AudioCaptureManager.audioLifecycleGeneration`, `PressBudget.pressOrigin`, `AudioDeviceList.refreshGeneration` | Listener handlers, open/warm fences, abandonment checks, snapshot publish | Current live generation vs stale pre-restart/pre-wake/retiring generation; immutable press identity vs shifted deadline | Pre-restart open returning after `ServiceRestarted` must be retired, not published; `PressBudget.excludePreflight` must check immutable `originDeadline` (`AudioCaptureManager.swift:272`). |
| Null / unknown / zero / rounded value | `TelemetryService.coreAudioReadStuck` (`TelemetryService.swift:792`) | PostHog, Sentry breadcrumbs, `CoreAudioReadTelemetryTests` | `0` (`noErr`) vs `nil` (step skipped / never ran) | Skipped `dispose` MUST omit `dispose_os_status` (never `0`) and set `skipped_dispose = true`; `timed_out` MUST omit all recovery-only keys (`CoreAudioReadTelemetryTests.swift:150`). |
| Boolean lifecycle marker | Per-unit `HALCaptureLivenessFlag`, `HALStoppedFlag`, `ioStoppedAbnormallyLatched`, `probeGate.retireClaimed`, `AudioUnitLane.isWedged` | `drainAndForward` (`HALDeviceInputSource.swift:270`), `prepare()` (`:1365`), `isRunningOnLane` (`:429`), `AudioUnitLaneTests` | Active unit vs retiring unit; pre-commit abnormal stop vs healthy open; open-queue wedge/cap vs retire-queue busy | Old retiring consumer must NOT mark new unit live (`:270`); early `IOStoppedAbnormally` before `:1369` must latch and abort commit; 1 stuck retire must NOT set `isWedged == true`. |
| Pipeline state used as UI-ready | `AudioCaptureManager.isCapturing`, `startsInFlight` (`AudioCaptureManager.swift:281`), `activeSource` (`:647-659`) | `tearDownWarmEngineForSystemSleep`, `handleAudioServiceRestarted`, `stopCaptureNow` (`:736-762`) | Idle warm unit safe to tear down vs active capture needing stop metadata/spool/salvage | Clearing `activeSource` before `onEngineInterrupted?(.engineLost)` would bypass `stopCaptureNow` metadata & spool finalization (`AudioCaptureManager.swift:736-752`). |
| Telemetry presence/suppression pair | `audio.core_audio_read_stuck` (quit-censored recovery counts) vs Sentry `ENVIOUSWISPR-9G` `capture.error_source` & `audio.input_resolution` `prepare_failed_step` (uncensored admission counts) | `PROD-BASELINE-SCOREBOARD.md`, PostHog, Sentry | Uncensored admission cap refusal (`retire_cap_reached`) vs quit-censored recovery `refused_while_stuck` | Decoupling `retireQueue` must NOT suppress `audio.core_audio_read_stuck` on slow releases; permanent cap-4 refusal with 0 running retires MUST still emit `retire_cap_reached` at admission. |

---

## 9. Fallback source-of-truth audit

| Failure branch (§7 row) | Exact candidate expression | Source path | Why authoritative for this caller | Acceptance predicate | If none qualifies | Consumer (§6 row) |
|---|---|---|---|---|---|---|
| Snapshot `.missing` or `.stale` during route resolution | `snapshotState.snapshot?.defaultOutputBluetoothState` | `AudioDeviceList.snapshotState` (`CoreAudioQueryLane`) | Output BT flag is telemetry-only; live `InputDeviceResolver` inside `HALUnitNative.open` remains capture authority | `snapshotState.freshness == .current` and `defaultOutputBluetoothState != .unknown` | Treat as `.unknown` (route reason `noBT*` with explicit missing/stale rationale; capture opens `.halDeviceInput` normally) | `AudioCaptureManager.resolveSource` |
| Snapshot `.missing` / `.stale` / missing UID in `ResolvedRouteTransports.derive` | `snapshot?.transportLabel(forUID: preferredInputDeviceIDOverride)` / `snapshot?.defaultDeviceID.flatMap { snapshot?.transportLabel(forDeviceID: $0) }` | `AudioDeviceList.snapshotState` | Pre-bind estimate superseded by `actualBoundTransport` (`helper_reported`) on `prepare()` commit | Non-empty transport label from non-nil snapshot | `"unknown"` (`ResolvedRouteTransports.swift:82, 106, 118`) | `AudioCaptureManager.currentResolvedRoute` |
| Snapshot `.missing` / invalidated when reporting `inputDeviceUIDSystemDefault` | `audioCapture.cachedSystemDefaultInputDeviceUID` (`deviceSnapshotProvider().snapshot?.defaultInputDeviceUID`) | `AudioDeviceList.snapshotState` | Diagnostic-only telemetry; calling live CoreAudio on `@MainActor` risks UI freeze | Non-nil non-empty `String` | `nil` (key omitted) | `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel`, `HALDeviceInputSource` |
| `AudioOutputUnitStop` returns `60` or `0x10004003` | Skip `Uninitialize` + `Dispose`; retain `unmanaged` + `scratch`; still run exact-tuple `removeListener` | `HALUnitResources.isStopTimeoutStatus(stopStatus)` | Empirical StopIO timeout match avoiding stacked 15 s waits while preserving zero-UAF storage retention | `stopStatus == OSStatus(ETIMEDOUT) \|\| stopStatus == HALUnitResources.machRcvTimedOut` | Run full `Uninitialize` + `Dispose`; free callback storage iff `(stopStatus ?? noErr) == noErr && disposeStatus == noErr` | `HALUnitResources.retire` -> `AudioUnitLane` capacity counter |
| `retireRunningStartedAt == nil` while `retireOutstanding` non-empty (grace window) | `state.retireRunningStartedAt ?? state.retireOldestEnqueuedAt ?? now()` | `AudioUnitLane.State` | Covers window between retire enqueue / probe-deferral and `retireQueue` execution start | Non-nil `ContinuousClock.Instant` | `now()` (defensive full 1.0 s grace) | `AudioUnitLane.open` grace wait |

---

## 10. File-by-file changes & Chunked Build Map (Step 8)

### 10.1 Chunked Build Map (5 Standalone-Buildable, Strictly Disjoint Chunks)

Every chunk has **strictly disjoint file ownership**, **compiles cleanly**, and **passes all its tests standalone** (fixing R1 C7/F5/C8). Every chunk includes its own **parent-red -> branch-green** proof test. `Project.swift` and `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift` are NOT in any chunk and MUST NOT be edited.

| Chunk | Goal | Owned Files (strictly disjoint) | Depends on | Standalone Build/Test Gate & Parent-Red Proof |
|---|---|---|---|---|
| **Chunk 1: Snapshot Freshness, Refresh Generation & Off-Main Monitor Re-Registration** | `AudioDeviceSnapshot` new fields (`defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, `OutputBluetoothState`), `SnapshotFreshness` / `DeviceSnapshotState`, `AudioDeviceList` refresh generation + invalidation/wake, `AudioDeviceMonitor` off-main `reRegisterListeners()` | `Sources/EnviousWisprAudio/AudioDeviceManager.swift`<br>`Sources/EnviousWisprAppKit/App/AudioDeviceList.swift`<br>`Tests/EnviousWisprTests/Audio/AudioDeviceSnapshotReaderTests.swift`<br>`Tests/EnviousWisprTests/App/AudioDeviceListSnapshotTests.swift` | None | `AudioDeviceSnapshotReaderTests`, `AudioDeviceListSnapshotTests`. **Parent-red proof:** superseded older snapshot read overwrites newer state on `main`, rejected on branch; failed refresh leaves freshness `.stale`. |
| **Chunk 2: Atomic Lane / HAL / Route / Telemetry-Hook / Syntax-Guard Cutover** | `AudioUnitLane` (`retireQueue`, single-token cap 4, `WedgeReason`, 1 s grace, atomic quit barrier, single lock-held registration, `RecoveryDetail`, 7-arg hook); `HALDeviceInputSource` (`probeGate`, per-unit `HALCaptureLivenessFlag`, `!stopped.isSet()` guard, empirical `60`/`0x10004003` skip, listener reorder, pre-commit `IOStoppedAbnormally` latch, remove `default_input_uid`, `failedOpenError` transfer); `CaptureRouteResolver` + `ResolvedRouteTransports` pure snapshot inputs; `AudioCaptureInterface` defaulted additions + `PressBudget` type; `AudioCaptureManager` (remove `route_resolve`, snapshot provider, lifecycle-generation fence, sleep/wake/restart hooks); `CoreAudioLaneReporting` + `TelemetryService` (6-key exact map + recovery fields); updated syntax & freeze guards | `Sources/EnviousWisprAudio/AudioUnitLane.swift`<br>`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`<br>`Sources/EnviousWisprAudio/CaptureRouteResolver.swift`<br>`Sources/EnviousWisprAudio/ResolvedRouteTransports.swift`<br>`Sources/EnviousWisprAudio/AudioCaptureInterface.swift`<br>`Sources/EnviousWisprAudio/AudioCaptureManager.swift`<br>`Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift`<br>`Sources/EnviousWisprServices/TelemetryService.swift`<br>`Tests/EnviousWisprTests/Audio/AudioUnitLaneTests.swift`<br>`Tests/EnviousWisprTests/Audio/HALUnitOwnershipTests.swift`<br>`Tests/EnviousWisprTests/Audio/HALSourceLaneReadTests.swift`<br>`Tests/EnviousWisprTests/Audio/CaptureRouteResolverTests.swift`<br>`Tests/EnviousWisprTests/Audio/ResolvedRouteTransportsGridTests.swift`<br>`Tests/EnviousWisprTests/Audio/AudioCaptureManagerResolutionTests.swift`<br>`Tests/EnviousWisprTests/App/CoreAudioReadTelemetryTests.swift`<br>`Tests/EnviousWisprTests/App/CrashQualificationEndpointTests.swift`<br>`Tests/EnviousWisprTests/Architecture/AudioUnitLaneCallSiteTests.swift`<br>`Tests/EnviousWisprTests/Architecture/AutoInputDeviceAuthorityFreezeTests.swift` | Chunk 1 | All 10 test suites in Chunk 2 (`AudioUnitLaneTests`, `StuckReleaseStepTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `HALPrepareLifecycleTests`, `CaptureRouteResolverTests`, `ResolvedRouteTransportsGridTests`, `AudioCaptureManagerResolutionTests`, `CoreAudioReadTelemetryTests`, `CrashQualificationEndpointTests`, `AudioUnitLaneCallSiteTests`, `AutoInputDeviceAuthorityFreezeTests`). **Parent-red proofs:** (a) stuck `retire` (`age >= 1.0 s`) refuses `.open` on `main`, succeeds on branch; (b) same-unit `running_probe` vs `retire` cannot overlap `dispose`; (c) 5th queued/permanent open refuses with `.retireCapReached`; (d) exact 6-key `everyLaneJobNameIsMapped` and `route_resolve`/`default_input_uid` rejection in `CrashQualificationEndpointTests` both green. |
| **Chunk 3: Pipeline Capture-Path `@MainActor` HAL Removal & `PressBudget` Preflight Shift** | Replace all 4 pipeline `@MainActor` `defaultInputDeviceUID()` reads with `audioCapture.cachedSystemDefaultInputDeviceUID`; wire `MicrophoneStartBudget.PressBudget` through `PipelineVocabulary`, `KernelDictationDriver`, `RecordingStarter` (PTT + Toggle), and `RecordingSessionKernel` (excluding `isSelectedModelInstalled`, `warmUpFromCache`, `makeSessionConfig`, cold `warmUp`, preserving abandonment & rebuild sharing) | `Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift`<br>`Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift`<br>`Sources/EnviousWisprPipeline/PipelineVocabulary.swift`<br>`Sources/EnviousWisprPipeline/KernelDictationDriver.swift`<br>`Sources/EnviousWisprPipeline/RecordingSessionKernel.swift`<br>`Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingStarter.swift`<br>`Tests/EnviousWisprTests/Pipeline/AudioCaptureFailureExtrasTests.swift`<br>`Tests/EnviousWisprTests/Pipeline/KernelMicrophoneStartBudgetTests.swift`<br>`Tests/EnviousWisprTests/App/RecordingStarterStartPathTests.swift` | Chunk 2 | `AudioCaptureFailureExtrasTests`, `KernelMicrophoneStartBudgetTests`, `RecordingStarterStartPathTests`, `KernelLifecycleTelemetrySinkTests`, `AudioUnitLaneCallSiteTests` (pipeline scan). **Parent-red proof:** 3 s `isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig` drains 5 s budget on `main` (and PTT loses cache-warm shift before `.toggleRecording`), preserves full 5 s mic budget on branch while abandoned press still refuses. |
| **Chunk 4: AppKit Lifecycle Wiring (Sleep/Lock/Wake, Off-Main `ServiceRestarted`) & `MeetingRecorder` Quit/Restart** | Wire `audioCaptureManager.deviceSnapshotProvider` in `WisprBootstrapper`; register/remove 4 power/lock/wake observers in `AppLifecycleCoordinator`; move `AudioSystemEventReporter` listeners off-main + add `ServiceRestarted` with idempotent off-main re-registration and fan-out to `AudioDeviceList`, `AudioCaptureManager`, and `MeetingCoordinator`/`MeetingRecorder`; reorder `MeetingRecorder.stopForQuit` so echo settle + file closes precede unrelated native retire wait | `Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift`<br>`Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift`<br>`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift`<br>`Sources/EnviousWisprAppKit/App/MeetingCoordinator.swift`<br>`Sources/EnviousWisprAudio/MeetingRecorder.swift`<br>`Tests/EnviousWisprTests/Audio/MeetingRecorderTests.swift`<br>`Tests/EnviousWisprTests/App/AudioEventRouterTests.swift` | Chunks 1 & 2 | `MeetingRecorderTests`, `AudioEventRouterTests`, `LaunchSequencerTests`. **Parent-red proof:** `MeetingRecorder.stopForQuit` under a stuck unrelated retire on `main` waits for native retire before closing files, whereas on branch both audio files close first within quit budget; `ServiceRestarted` triggers `microphoneLost` reopen. |
| **Chunk 5: Telemetry Registry, Local Knowledge Docs & Final Drift Verification** | Update `audio.core_audio_read_stuck` schema & version-labeled `refused_while_stuck` notes in registry + local knowledge doc; run `check-dependency-direction.sh` & `TestInventoryFreezeTests` | `scripts/telemetry-emitter-registry.txt`<br>*(local main checkout, gitignored)* `.claude/knowledge/posthog-events.md` | Chunks 1–4 | `TestInventoryFreezeTests`, `scripts/check-dependency-direction.sh`, `CoreAudioReadTelemetryTests`. |

*(Note: `AudioUnitLaneCallSiteTests.swift` in Chunk 2 immediately guards `HALDeviceInputSource.swift`, `AudioCaptureManager.swift`, and `ResolvedRouteTransports.swift`; its pipeline-file assertions (`AudioCaptureFailureExtras.swift`, `KernelLifecycleTelemetrySink.swift`, `RecordingSessionKernel.swift`) either live in a tiny dedicated test file `PipelineMainActorHALCallSiteTests.swift` in Chunk 3 — keeping file ownership 100% disjoint between Chunk 2 and Chunk 3! — yes, putting the 3-file pipeline drift guard in `Tests/EnviousWisprTests/Architecture/PipelineMainActorHALCallSiteTests.swift` inside Chunk 3 keeps Chunk 2 and Chunk 3 100% disjoint and standalone-green!)*

---

## 11. Testing

### Mandatory upfront answers (`.claude/rules/testing-philosophy.md`)

1. **Class of every touched/new suite:**
   - `.productOutcome`: `AudioUnitLaneTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `AudioCaptureManagerResolutionTests`, `RecordingStarterStartPathTests`, `KernelMicrophoneStartBudgetTests`, `AudioDeviceSnapshotReaderTests`, `AudioDeviceListSnapshotTests`, `MeetingRecorderTests` — when these fail, the user sees a false "can't reach your microphone" lockout, a UAF crash on probe/dispose, a dead mic after sleep/restart, truncated meeting files on quit, or a hung quit.
   - `.observabilityContract`: `StuckReleaseStepTests`, `CoreAudioReadTelemetryTests`, `AudioCaptureFailureExtrasTests`, `ResolvedRouteTransportsGridTests` — when these fail, PostHog/Sentry loses slow-recovery `OSStatus`/`OpenStep` visibility or leaks PII/forbidden keys.
   - `.driftGuard`: `AudioUnitLaneCallSiteTests`, `PipelineMainActorHALCallSiteTests` (new, tagged `.driftGuard`), `AutoInputDeviceAuthorityFreezeTests`, `CrashQualificationEndpointTests` — when these fail, a synchronous `@MainActor` CoreAudio read on capture/failure paths or an unmapped lane job silently re-enters the codebase.
   - Zero untagged suites (satisfies `TestInventoryFreezeTests`).
2. **Real boundary:** Touches real CoreAudio capture lifecycle (`HALDeviceInputSource` / `AudioUnitLane` / `AudioCaptureManager` / `MeetingRecorder`). Relies on existing `.realBoundary` suites (`AudioCaptureManagerLiveInputTests`) plus mandatory **Live UAT** (`§11.1`) on real macOS hardware.
3. **Cases NOT written, and why:**
   - Intel x86_64 or macOS 13 AudioUnit/HAL behavior (unsupported; target is macOS 14+ Apple Silicon).
   - Real 15-second kernel `HALC_ProxyIOContext` StopIO fault inside unit tests (non-deterministic OS kernel state; verified deterministically via injected `HALNativeCalls` returning `60`/`0x10004003` in `HALUnitOwnershipTests`, and via `force_core_audio_stall(10,unit:retire)` in Live UAT).
   - Edits to `Project.swift` `criticalTestSources` or `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift` (frozen per `cloud-critical-tests-are-fixed`).

### Unit test matrix & `keep-tests-short` budget

Estimated net product LOC: ~560 lines. Estimated net test LOC: ~440 lines (`<=` net product LOC per `keep-tests-short`).

| Test file | Suite class | Key test cases (including parent-red proofs) |
|---|---|---|
| `Tests/EnviousWisprTests/Audio/AudioUnitLaneTests.swift` | `.productOutcome` & `.observabilityContract` | (1) Stuck retire (`age >= 1.0 s`) admits `.open` with 0 ms wait while `usedCapacity < 4`; (2) Healthy retire (`age < 1.0 s`) sequences `.open` until drain or 1.0 s `ManualTimers` expiry; (3) Cancel/abandon during 1.0 s grace wakes immediately, releases reserved slot, runs 0 native work; (4) Queued opens cannot bypass max-4 cap; 5th open (in-flight OR permanent zombie cap with 0 running retires) returns `.retireCapReached`; (5) Empty late handoff & quit barriers consume 0 slots; duplicate cleanup cannot double-charge; (6) `disposeLate` publishes into `retireOutstanding` before open leaves `outstanding` (no `isIdle` flicker); (7) `StuckReleaseStepTests` checks `release_step = stop`, `refused_while_stuck = 0` under cap, `1` at cap, and `RecoveryDetail` propagation. |
| `Tests/EnviousWisprTests/Audio/HALUnitOwnershipTests.swift` | `.productOutcome` | (1) `startedUnitRetiresInOrder` asserts `stop -> uninitialize -> dispose -> removeListener(1) -> removeListener(2) -> storageReleased`; (2) `stop` returning `60` (`ETIMEDOUT`) or `0x10004003` (`MACH_RCV_TIMED_OUT`) skips `uninitialize` & `dispose`, still runs `removeListener`, sets `skippedDispose = true`, keeps callback storage; (3) Hot-unplug `stop` (`-50`, `!dev`) still runs `uninitialize` & `dispose`; (4) `probeGate` proves in-flight `running_probe` exits before `dispose` begins, new probe after retire claim touches nothing native, and deferred retire is tracked through quit/idle; (5) Per-unit `HALCaptureLivenessFlag` + `!stopped.isSet()` isolates retiring consumer drain; (6) Pre-commit `ioStoppedAbnormallyLatched` aborts commit. |
| `Tests/EnviousWisprTests/Audio/HALSourceLaneReadTests.swift` | `.productOutcome` | All 4 quit tests pass (including `quitDuringStuckOpen` and quit during active probe deferring retire); `IOStoppedAbnormally` (idle warm -> `rebuild()`; live -> single `.engineLost` without premature `activeSource` nil; stale generation -> ignored). |
| `Tests/EnviousWisprTests/Audio/AudioDeviceSnapshotReaderTests.swift` & `App/AudioDeviceListSnapshotTests.swift` | `.productOutcome` | Snapshot populates `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, `OutputBluetoothState`; `AudioDeviceList` drops superseded `refreshGeneration`, marks failed refresh `.stale`, invalidates immediately on `handleAudioServiceRestarted()`. |
| `Tests/EnviousWisprTests/Audio/AudioCaptureManagerResolutionTests.swift` & `CaptureRouteResolverTests.swift` & `ResolvedRouteTransportsGridTests.swift` | `.productOutcome` & `.observabilityContract` | Cold `resolveSource` submits 0 reads to `AudioUnitLane`; `CaptureRouteResolver` / `ResolvedRouteTransports` distinguish `.missing`, `.stale`, `.unknown`, and known `.nonBluetooth`; `tearDownWarmEngineForSystemSleep` (idle only); `reconcileAfterSystemWake` + `handleAudioServiceRestarted` (lifecycle-generation fence on pending open/prepare-to-capture; live loss preserves `activeSource` for stop metadata/spool/salvage). |
| `Tests/EnviousWisprTests/Pipeline/AudioCaptureFailureExtrasTests.swift` | `.observabilityContract` | `inputDeviceUIDSystemDefault` reads `audioCapture.cachedSystemDefaultInputDeviceUID` (nil omits key, non-nil stamps key). |
| `Tests/EnviousWisprTests/Pipeline/KernelMicrophoneStartBudgetTests.swift` & `App/RecordingStarterStartPathTests.swift` | `.productOutcome` | `isSelectedModelInstalled`, `warmUpFromCache`, and `makeSessionConfig` do NOT spend 5 s budget on PTT or Toggle; PTT carries `warmUpFromCache` shift into `.toggleRecording` and rebuild; release/cancel during all 3 awaits, superseding press, and subsequent healthy start all pass. |
| `Tests/EnviousWisprTests/Audio/MeetingRecorderTests.swift` | `.productOutcome` | `stopForQuit` closes BOTH audio files before waiting on unrelated stuck `retireQueue`; `handleAudioServiceRestarted` routes into `microphoneLost` reopen; dictation vs meeting reopen & abandoned opens at cap. |
| `Tests/EnviousWisprTests/App/CoreAudioReadTelemetryTests.swift` & `CrashQualificationEndpointTests.swift` | `.observabilityContract` & `.driftGuard` | Exact 6-key `everyLaneJobNameIsMapped`; `recovered`-only `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose`, `open_outcome`, `open_step`, `open_os_status` (omitted on `timed_out`, zero UIDs); `CrashQualificationEndpointTests` moves `unit:read:route_resolve` & `unit:read:default_input_uid` into `badStallCommandsArmNothing`. |
| `Tests/EnviousWisprTests/Architecture/AudioUnitLaneCallSiteTests.swift`, `PipelineMainActorHALCallSiteTests.swift` (new, Chunk 3), `AutoInputDeviceAuthorityFreezeTests.swift` | `.driftGuard` | Syntax guard updated atomically in Chunk 2 (`routeResolver.resolve` pure, `failedOpenError` exemption live, `ResolvedRouteTransports.swift` guarded + removed from freeze `permitted`); `PipelineMainActorHALCallSiteTests` guards `AudioCaptureFailureExtras.swift`, `KernelLifecycleTelemetrySink.swift`, `RecordingSessionKernel.swift`. |

### 11.1 Live UAT spec (Before-vs-After Comparison — Runs AFTER Clean Whole-Diff Codex Review)

- **Subsystem touched:** Heart path (dictation capture, `AudioUnitLane`, `HALDeviceInputSource`, `AudioCaptureManager`, `RecordingStarter`, `MeetingRecorder`).
- **Driver:** `Tests/RuntimeUAT/wispr_eyes.py` + `AudioRig` + OpenAI echo TTS + `Tests/RuntimeUAT/faultInjection.py` (`force_core_audio_stall(10,unit:retire)`).
- **Input sentence (exact text):** `"I checked the metrics from this morning and the error rate looks flat."`
- **Expected token:** `"metrics"` and `"flat"` asserted in BOTH `observed_transcript` AND **pasted text in the destination app**.
- **Preconditions:** Whole-diff Codex review clean; ONE fresh Dev build (`scripts/build-dev-app.sh`) from this worktree; PID/executable verified; Dev-app lock claimed (`enviousm6` for like-for-like `BlackHole 2ch`, plus separate physical-mic host check); front-door preflight under `.claude/rules/code-uat.md`.
- **Core acceptance criteria:**
  1. **Like-for-like Parakeet / `BlackHole 2ch` (`enviousm6`):** `warmEnginePolicy = .seconds30` (3 takes + idle teardown) and `.off` (3 back-to-back takes) — 6/6 completed, pasted text verified in destination app, latency within baseline band (`§3a.2`), 0 `read_stuck`.
  2. **Separate references:** Whisper (`seconds30` + `off`) and physical built-in mic (`seconds30` + `off`, plus post-wake check if feasible on host) complete cleanly with pasted text verified.
  3. **Onboarding / Practice cold-state check:** Verify first-run Practice with cold snapshot/model + quick PTT release leaves no stuck pill, no false `mic_not_responding`, and clean subsequent take.
- **Feature acceptance criteria (3 separate fault-injection passes with `EW_FAULT_INJECTION=1`, `warmEnginePolicy = .off`):**
  1. **Pass A (`+0.2 s` press):** Arm `force_core_audio_stall(10,unit:retire)`, finish Take 1, press at **`+0.2 s`** -> Take 2 opens after `<= 1.0 s` grace, records, and pastes `"metrics"` + `"flat"` into the destination app.
  2. **Pass B (`+6.51 s` press — apples-to-apples with `baseline-before.md`):** After Pass A clears, arm a **fresh** `force_core_audio_stall(10,unit:retire)`, finish Take 1, press at **`+6.51 s`** (exact baseline timestamp where `main` returned `mic_not_responding`) -> Take 2 opens with **0 ms grace wait**, records, and pastes `"metrics"` + `"flat"` into the destination app. Verify Dev PostHog + Sentry payloads: `audio.core_audio_read_stuck` `timed_out` carries `release_step = "not_started"` (expected because the injector delays before native `stop`, while `HALUnitOwnershipTests` proves native `60`/`0x10004003` branching), `recovered` carries `refused_while_stuck = 0` and `stop_os_status = 0`, and zero UIDs appear in PostHog.
  3. **Pass C (Cocoa quit during stall):** Arm a **fresh** `force_core_audio_stall(10,unit:retire)`, finish Take 1, invoke user-style Cocoa quit (`applicationWillTerminate`) while the stall is active -> exits cleanly within quit budget, **0 crash reports**, and next normal launch dictates & pastes cleanly.
  4. **Transport & meeting matrix:** Record observed status for built-in, Bluetooth HFP/SCO (noting 1.0 s grace guarantees strict sequencing only up to 1.0 s), USB unplug, Continuity Camera rebind/wake, and meeting-vs-dictation reopen/quit; restore `warmEnginePolicy = .seconds30`, normal launch without `EW_FAULT_INJECTION`, and release Dev-app lock.
- **Evidence:** Save `uat-after.md` and record exact before-vs-after scoreboard (`baseline-before.md` vs `uat-after.md`), pasted-text receipts, Dev PostHog/Sentry payload excerpts, and app path in the PR body.

### 11.2 Other test obligations

- Targeted filtered `scripts/xcode-test.sh` per chunk during implementation.
- **ONE full unfiltered `scripts/xcode-test.sh` run immediately before push** (Step 5 of `phase3-validation.md`), after Live UAT passes.
- `scripts/check-dependency-direction.sh` passes.

---

## 12. Blast radius, rollback & customer communications

- **Modules touched:** `EnviousWisprAudio`, `EnviousWisprPipeline`, `EnviousWisprServices`, `EnviousWisprAppKit`, `scripts/telemetry-emitter-registry.txt`, `Tests/EnviousWisprTests`.
- **Modules NOT touched:** `EnviousWisprCore`, `EnviousWisprASR`, `EnviousWisprLLM`, `EnviousWisprLocalPolish`, `EnviousWisprLlamaEngine`, `EnviousWisprEG1Engine`, `EnviousWisprPostProcessing`, `EnviousWisprStorage`, `EnviousWisprWordCheck`, `EnviousWisprLivePreview`, `EnviousWisprDesktopEffects`, `EnviousWisprObservabilityCore`, `Project.swift`, `Package.swift`, `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.
- **App text:** None (zero new or changed UI strings; no localization catalog edits required).
- **Support guidance (C11):** If a user hits persistent "can't reach your microphone" notices caused by the 4-unit safety cap (`retire_cap_reached`), support instructs them to **quit and reopen EnviousWispr** (which reclaims all unretired AUHAL clients without needing a Mac reboot unless `coreaudiod` itself remains wedged).
- **Release notes framing (C11):** Honest scope — *"Reduces false 'microphone not responding' notices on built-in microphones and isolates slow macOS microphone cleanup so dictation keeps working."* (Do not claim every macOS CoreAudio hang is eliminated.)
- **Rollback plan:** Single clean `git revert <merge-sha>`. All telemetry changes are additive optional properties on `audio.core_audio_read_stuck` (no schema migration, no persisted state).

---

## 13. Ship criteria

Ordered strictly per `code-workflow.md` (`codex-clean-gates-runtime-uat`) and `phase3-validation.md`:

- [x] Production baseline (`@telemetry-reader` #27, `PROD-BASELINE-SCOREBOARD.md`) and local unmodified-`main` baseline (`@baseline-runner` #32, `baseline-before.md`) locked and recorded in §1.2 and §3a.
- [ ] Codex Step 4 Coverage (done) and Step 5 Grounded Review reach `PROCEED-AS-PLANNED`; Gate 2 approved.
- [ ] All 5 chunks implemented with strictly disjoint file ownership; zero edits to `Project.swift` `criticalTestSources` or `FakeAudioCapture.swift`.
- [ ] **Phase 3 Step 1 — Targeted tests + self-review:** All chunk-targeted `scripts/xcode-test.sh` suites (including parent-red -> branch-green proofs, `AudioUnitLaneCallSiteTests`, `PipelineMainActorHALCallSiteTests`, `CoreAudioReadTelemetryTests`, `AutoInputDeviceAuthorityFreezeTests`, `TestInventoryFreezeTests`) and `scripts/check-dependency-direction.sh` pass.
- [ ] **Phase 3 Step 2 — Whole-diff Codex review clean:** Every finding adjudicated with repo evidence and resolved; re-verified clean before Dev build.
- [ ] **Phase 3 Step 3 — ONE Dev rebuild + Live UAT (`§11.1`):** Before-vs-after comparison passes (like-for-like Parakeet/`BlackHole 2ch`, separate Whisper & physical-mic refs, Onboarding Practice cold-state/quick-PTT, separate `+0.2 s`, `+6.51 s`, and quit-during-stall fault passes with destination paste assertions, plus Dev PostHog & Sentry payload verification).
- [ ] **Phase 3 Step 4 — ONE full unfiltered `scripts/xcode-test.sh`** passes immediately before push (`phase3-validation.md` step 5).
- [ ] Zero em-dashes / en-dashes in human-facing content (no UI strings added/changed).
- [ ] Architecture DoD satisfied (`§2.5` item 6, `§3b`, `§3c`, zero new dependency edges, zero `AppState` growth).
- [ ] Post-release production comparison scheduled via `PROD-BASELINE-SCOREBOARD.md` Queries A/B/C (early directional read at `>= 7 days` & `>= 5,000` starts, sliced by OS build × transport × warm policy, with/without User A, completion floor `>= 90.97%`).

---

## 14. Open questions

None blocking Gate 2. All R1 blockers (F1, F2, F3, C2, C7) and important findings (F4, F5, C1, C3, C4, C5, C6, C8, C9, C10, C11) have been adjudicated against live repo code and incorporated into this revision for `@codex-reviewer` Round 2.

---

## 15. Related

- GitHub issues: `#4934` (primary), `#4631` (folded — built-in false `mic_not_responding`), `#4601` (predecessor — audio-unit lane), `#4021` (predecessor — `CoreAudioQueryLane` & `AudioDeviceSnapshot`), `#317` (user-visible bugs), `#319` (`docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md`).
- Predecessor plans: `docs/feature-requests/issue-4601-2026-11-15-mic-start-release-off-main.md`, `docs/feature-requests/issue-4934-2026-11-26-release-stuck-step.md` (PR `#5011`).
- Investigation, review & baseline artifacts:
  - Audio analysis: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132117-4934-audio-analysis-9cb9/analysis.md`
  - Production baseline scoreboard: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md`
  - Competitor audit: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-150349-4934-competitor-audio-b0d6/REPORT.md`
  - CoreAudio research: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-150745-4934-coreaudio-research-e0b9/REPORT.md`
  - Local baseline receipt: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-152810-4934-baseline-before-a290/baseline-before.md`
  - Step 4 Coverage & Step 5 R1 review: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-154916-4934-plan-review-c5a4/grounded-review-r1.txt.last`
