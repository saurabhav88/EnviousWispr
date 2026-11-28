# Issue #4934 — Decouple stuck microphone release, eliminate built-in false notices, and harden stale AUHAL hygiene — 2026-11-28

GitHub issue: `#4934` (folds `#4631` built-in false `mic_not_responding`). Parent / epic: `#317` (user-visible reliability bug; ownership & module placement also cross-checked against `docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md`). Tier: `LARGE` (touches `EnviousWisprAudio`, `EnviousWisprPipeline`, `EnviousWisprServices`, `EnviousWisprAppKit`, telemetry registry, and unit-test suites; includes Architecture DoD). Status: `DRAFT` (Gate 1 APPROVED by founder 2026-11-28; Gate 2 approved contingent on folding R4–R6 fixes and confirming Codex check; production + local baselines locked; revised after Codex Step 4 Coverage, Step 5 Grounded Review R1–R6, and independent Refuter class enumeration — ready for confirming Round 7).

## Preface — Lane + Live UAT declaration

**Lane:** Code

**Live UAT:** Y. On ONE freshly built Dev app from this worktree (run AFTER whole-diff Codex review is clean, per `codex-clean-gates-runtime-uat`), verify before-vs-after against the unmodified `main` (`1dbbdbf51`) baseline (`baseline-before.md`):
1. **Like-for-like heart-path baseline (Parakeet + `BlackHole 2ch` on `enviousm6`, plus separate Whisper and physical-mic references):** `warmEnginePolicy = .seconds30` (3 takes + idle teardown) and `warmEnginePolicy = .off` (3 back-to-back takes) complete cleanly with real synthesized audio, pasted text verified in destination app, zero `mic_not_responding` notices, zero `audio.core_audio_read_stuck` rows, and start latency within baseline band. Also verify first-run Onboarding/Practice cold-state + quick PTT release.
2. **Separate fault-injection passes (`EW_FAULT_INJECTION=1`, `warmEnginePolicy = .off`, re-arming `force_core_audio_stall(10,unit:retire)` fresh for each pass):**
   - **Pass A (`+0.2 s` press):** After Take 1 stop arms the 10 s retire stall, press at `+0.2 s`. Verify Take 2 opens after `<= 1.0 s` grace, records, and pastes expected tokens in destination app.
   - **Pass B (`+6.51 s` press — apples-to-apples with `baseline-before.md`):** Before fix (`main`), Press 2 at `+6.51 s` was refused with `activeDriver = {state: "error", reason: "mic_not_responding"}`. After fix, Press 2 opens with **0 ms grace wait**, records, and pastes expected tokens in destination app; verify Dev PostHog + Sentry payloads (`audio.core_audio_read_stuck` `timed_out` with `release_step = "not_started"` — because the injector delays before native `stop`, proving queue isolation — and `recovered` with `refused_while_stuck = 0`, `stop_os_status = 0`).
   - **Pass C (Cocoa quit during active retire stall):** Re-arm `force_core_audio_stall(10,unit:retire)`, trigger Take 1 stop, invoke user-style Cocoa quit (`applicationWillTerminate`) while the retire stall is active; verify bounded termination, 0 crash reports, and clean dictation on next launch.
3. **Native-overlap, transport & wake checks:** Verify audio delivery and destination paste while an actual native retire is outstanding where reproducible; record overlap and recovery by transport (built-in, Bluetooth HFP/SCO including teardown `> 1.0 s`, USB unplug, Continuity Camera rebind/wake, and meeting-vs-dictation reopen/quit). Where a real kernel StopIO hang cannot be reproduced synthetically locally, explicitly record live native overlap as **unverified locally** and track via observed production `microphone_release` `timed_out` episodes + next-press recovery in `<NEXT_RELEASE>`.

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

All seven personas (Priya, Marcus, Diana, Dr. Vasquez, Aaron, Meera, Frank) unanimously want fewer false "microphone not responding" lockouts and no capture-path UI stalls; none want a new setting or changed notice wording. Bluetooth headset users (Marcus, Diana) specifically require that healthy Bluetooth HFP/SCO teardowns completing within `<= 1.0 s` (typically 150-600 ms) remain strictly sequential before the next open so SCO profiles do not collide; the age-based 1.0 s grace window preserves strict sequencing for every teardown `<= 1.0 s` while built-in mic users (Priya, Frank) pay 0 ms wait once a stuck teardown exceeds 1.0 s (teardowns `> 1.0 s` overlap and are explicitly covered in §11.1).

---

## 0. TL;DR

Production telemetry from `v2.6.1` and `v2.6.2` (`34,989` starts, `12` Sentry `ENVIOUSWISPR-9G` events / `3` installs, `11` `microphone_release` timeouts / `6` installs, all macOS 27.x built-in mics) isolates three causes of false "microphone not responding" notices: (1) 100% of `v2.6.2` `microphone_release` timeouts hang in `AudioOutputUnitStop` for ~15.0 s (`15,018–15,073 ms`), wedging the single serial `AudioUnitLane` and refusing every later press until app relaunch (`AudioCaptureManager.route.lane_wedged`, 10/12 Sentry events); (2) `MicrophoneStartBudget` (5 s) runs across non-microphone preflight awaits (`isSelectedModelInstalled`, `warmUpFromCache`, `makeSessionConfig`), causing false `HALDeviceInputSource.prepare.timed_out` with 0 `read_stuck` rows (User C), while telemetry-only `route_resolve` / `default_input_uid` sit on `AudioUnitLane` and capture/pipeline paths still call synchronous CoreAudio reads on `@MainActor`; and (3) warm AUHAL units are not retired on sleep/lock, reconciled on wake, or invalidated/re-registered on `kAudioHardwarePropertyServiceRestarted` / `kAudioDevicePropertyIOStoppedAbnormally`, while `HALCaptureLivenessFlag` is shared across `rebuild()`. This LARGE-tier plan eliminates **Boundary-Split Invariant Drift** across every queue, async-phase, and module boundary: dedicated serial `retireQueue` with per-unit `probeGate` and tracked `deferred -> queued -> running -> finished` states, single-token max-4 capacity reservation, cutoff-based process-wide quit barrier after durable meeting saves, age-based 1.0 s grace window, empirical stop-timeout (`60` / `0x10004003`) dispose bypass, one press-scoped `PressBudget` across PTT + Toggle (with exact-deadline legacy adapters), generation-fenced `AudioDeviceSnapshot` consolidation, thread-safe off-main HAL listener re-registration + full lifecycle-generation fencing across every await, and recovery `OSStatus`/`OpenResult` telemetry — organized into 5 standalone-buildable disjoint chunks and validated against locked production and local unmodified-`main` baselines.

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
   - **Capture & failure-reporting `@MainActor` synchronous CoreAudio reads:** `AudioCaptureFailureExtras.swift:20`, `ResolvedRouteTransports.swift:61-129` (called on `@MainActor` by `AudioCaptureManager.adoptRouteDecision` `:350` & `refreshResolvedRoute` `:358`), `KernelLifecycleTelemetrySink.swift:1140`, and `RecordingSessionKernel.swift:4284, 4711`.

3. **Stale-unit, restart, wake, and quit hygiene gaps:**
   - `HALCaptureLivenessFlag` (`HALDeviceInputSource.swift:569`) is shared across `rebuild()` instead of scoped per `HALUnitResources`, and `drainAndForward()` (`:270`) marks liveness without re-checking `!stopped.isSet()`.
   - `HALUnitResources.retire()` (`:2221-2237`) removes HAL device listeners *before* `AudioOutputUnitStop` + `Dispose`.
   - Zero handlers exist in `Sources/` for system sleep (`willSleepNotification`), display sleep (`screensDidSleepNotification`), screen lock (`com.apple.screenIsLocked`), `kAudioHardwarePropertyServiceRestarted` (including Apple-required listener re-registration + snapshot invalidation), or `kAudioDevicePropertyIOStoppedAbnormally`.
   - At quit (`WisprBootstrapper.swift:4165-4215`), dictation's own live/warm/opening `HALDeviceInputSource` is never stopped before exit, and `MeetingRecorder.stopForQuit(deadline:)` (`MeetingRecorder.swift:697-712`) waits for native retire *before* echo settle, meeting file closes, and `MeetingCoordinator` durable saves (`MeetingCoordinator.swift:3186-3200`).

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
   - Per-unit native probe-vs-dispose fencing (`HALUnitResources.probeGate`) and explicit retire tracking (`deferred -> queued -> running -> finished`) so `AudioUnitGetProperty` on `queue` can NEVER race `AudioComponentInstanceDispose` on `retireQueue`, and no quit barrier can overtake a registered-but-deferred retire.
   - Age-based **1.0 s healthy-path grace window** (`headStart + 1.0 s`, using registration time while idle and worker-entry time once running) before `.open` starts native work, keeping teardowns `<= 1.0 s` sequential while imposing **0 ms wait** once an in-flight retire is `>= 1.0 s` old (interruptible on cancellation/abandonment/deadline/retire-drain).
   - Strict **4-slot ceiling (`maxUnretiredUnits = 4`) across ALL allocating, in-transit, committed, retiring, and permanently unretired units** via ONE `UnitSlotToken` per allocation carried through commit and retirement (tokenless test jobs are nonallocating and consume 0 slots), plus ONE lane-owned `OpenLease` transition combining handoff claim and lease transfer (`stageOpenedUnit` / `commitOpenLease` / `confirmNoAllocation` / `transitionOpenToRetire`, deleting the split `Handoff` lock) with in-transit tracking and cutoff inheritance; distinct admission refusal source (`HALDeviceInputSource.prepare.retire_cap_reached`).
   - Process-wide cutoff-based quit barrier (`retireAndWait(deadline:)` tracking predecessor opens, in-transit leases, their linked cleanup, and registered/deferred retires under ONE deadline) executed via a retained bootstrap quit closure in `WisprBootstrapper.applicationWillTerminate()` **after** dictation stop (appending any unfed tail and marking `.interrupted` via `retirePredecessorRecoverySpool()`), meeting echo/file closes, and `MeetingCoordinator` durable saves — running even when no meeting is active.
   - Skip stacked `AudioUnitUninitialize` + `AudioComponentInstanceDispose` **only** on empirical StopIO timeout return codes (`ETIMEDOUT` `60` or `MACH_RCV_TIMED_OUT` `0x10004003` — never on lane timeout or elapsed duration alone), still running exact-tuple listener removal on `retireQueue`, keeping callback storage intact (`stop == noErr && dispose == noErr`), and preserving full disposal on hot-unplug errors (`!dev`, `!obj`, `-50`).
2. **Eliminate built-in-mic false notices & capture-path `@MainActor` HAL stalls:**
   - Carry ONE press-scoped `MicrophoneStartBudget.PressBudget` (immutable `pressOrigin` + effective `deadline`, plus `init(exactDeadline:)` for legacy `Instant` adapters) across PTT (`start()` -> `.preWarm` -> `.toggleRecording`) and Toggle (`toggle(source:)` -> `.toggleRecording`), excluding `isSelectedModelInstalled`, `warmUpFromCache`, and `makeSessionConfig` after existing guards while preserving abandonment refusal and shared budget across `preWarm` + `startEnginePhase` + format rebuild.
   - Remove telemetry-only `route_resolve` and diagnostic-only `default_input_uid` from `AudioUnitLane.shared`.
   - Extend `AudioDeviceSnapshot` (`CoreAudioQueryLane`) with `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, `OutputBluetoothState`, and `DeviceSnapshotState` (`missing`/`current`/`stale` + non-coalescing `refreshGeneration` in `AudioDeviceList` that always clears `inFlight` and services `pendingRefresh`), and route capture & failure-reporting paths through explicit snapshot inputs (`current` facts for route/diagnostic UID, stale retained for UI display only) — eliminating synchronous `@MainActor` CoreAudio reads across all verified capture & failure-reporting paths.
3. **Proactive stale-unit, restart, wake, abnormal-stop & meeting hygiene:**
   - Scope `HALCaptureLivenessFlag` per `HALUnitResources` and guard `drainAndForward()` `:270` on `!stopped.isSet()`.
   - Reorder `HALUnitResources.retire()` to run `AudioObjectRemovePropertyListenerBlock` after `AudioOutputUnitStop` + `AudioUnitUninitialize` + `AudioComponentInstanceDispose`.
   - Sleep/lock (`willSleepNotification`, `screensDidSleepNotification`, `com.apple.screenIsLocked`) retires idle warm capture AND latches invalidation for pending work (including display-only sleep with no system wake) without interrupting live capture for sleep/lock alone; wake (`didWakeNotification`) reconciles cached state + lifecycle generation.
   - `kAudioHardwarePropertyServiceRestarted` re-registers HAL listeners off-main on both `AudioSystemEventReporter` and `AudioDeviceMonitor` (lock-guarded against `deinit`, serialized on `listenerQueue`, checked `OSStatus`), invalidates cached snapshot + `availableInputDevices` immediately, fences pending opens/warm reuse/prepare-to-capture (`audioLifecycleGeneration` revalidated after every await including `source.startCapture()`), delivers live dictation loss once via `teardownUnit()` -> `onInterrupted?(.engineLost)` (preserving `AudioCaptureManager.activeSource` for stop metadata/spool/salvage while preventing warm retention of the dead unit), and routes into `MeetingRecorder.handleAudioServiceRestarted()` (cancelling `openingMicrophone` + `reopenTask` and driving `microphoneLost`).
   - `kAudioDevicePropertyIOStoppedAbnormally` registered **before** `AudioOutputUnitStart`, latched atomically on `HALUnitResources` (checked inside `HALUnitNative.open` AND pre-commit with `#1714` `finalize?` on abort), retiring idle warm units and delivering live loss once via `teardownUnit()` -> `onInterrupted?(.engineLost)`.
4. **Slow-recovery telemetry:**
   - Emit `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose` (on `microphone_release` `recovered`) and `open_outcome`, `open_step`, `open_os_status` (on `microphone_start` `recovered`) on `audio.core_audio_read_stuck` + Sentry `core_audio_lane` breadcrumb; update `scripts/telemetry-emitter-registry.txt` (row 31) and `.claude/knowledge/posthog-events.md` (row 13). Keep diagnostic UIDs out of PostHog.
5. **Before/After Baseline Comparison Protocol:**
   - Lock production (`PROD-BASELINE-SCOREBOARD.md`) and local (`baseline-before.md`) baselines with statistically honest comparison rules (`90.97%` completion floor, OS build × transport × warm policy slices, with/without User A, press-to-first-audio p99 + missing/`>10 s` bucket, like-for-like Parakeet/`BlackHole 2ch` comparison + separate Whisper/physical-mic references).
6. **5-Chunk Standalone-Buildable Disjoint Build Map:**
   - Every chunk compiles the app AND full test bundle and passes all its tests standalone; zero edits to `Project.swift`, `criticalTestSources`, `EnviousWispr-Critical`, or `FakeAudioCapture.swift`.

### 2.2 Non-goals

- Do NOT change `AudioUnitLane.openLimit` (`5 s`), `retireLimit` (`5 s`), `readLimit` (`1 s`), or `MicrophoneStartBudget.duration` (`5 s`).
- Do NOT change user-facing copy or localizations for `TerminalNoticeReason.micNotResponding`.
- Do NOT add settings, toggles, or UI surfaces.
- Do NOT rewrite capture onto `CoreAudioProcessTap` or re-introduce an audio XPC helper.
- Do NOT touch `Project.swift`, `criticalTestSources`, `EnviousWispr-Critical`, `scripts/test-inventory-baseline.txt`, or `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.
- Do NOT modify out-of-scope non-capture bootstrap closures (`WisprBootstrapper.swift:2045` `OtherAudioHold` and `:2976-2980` `DevControlDispatcher`).
- Do NOT add new PostHog event names.

---

## 2.5 Grounding brief (MANDATORY before §3 Design)

### 1. Trace producer → owner → consumer end to end

**Path A — Microphone open, probe, retire & quit (`AudioUnitLane` + `HALDeviceInputSource` + `AudioCaptureManager` + `MeetingRecorder` + `WisprBootstrapper`):**
1. **Producers:** PTT `RecordingStarter.start()` (`RecordingStarter.swift:392`), Toggle `RecordingStarter.toggle(source:)` (`:750`), `MeetingRecorder.openMicrophone` / `microphoneLost` reopen (`MeetingRecorder.swift:403, 621-658`), `AudioCaptureManager.startCapture()` (`AudioCaptureManager.swift:714`).
2. **Owners:** `RecordingStarter` -> `KernelDictationDriver` (`PipelineVocabulary.swift:122-130`, `KernelDictationDriver.swift:1350-1452`) -> `RecordingSessionKernel.preWarm` (`RecordingSessionKernel.swift:1541`) / `runForwardPath` (`:1630`) -> `AudioCaptureManager.preWarm` (`:1076`) / `startEnginePhase` (`:453`) / `beginCapturePhase` -> `resolveSource(deadline:)` (`:1322`) -> `HALDeviceInputSource.prepare()` (`HALDeviceInputSource.swift:1307`) & `isRunningOnLane` (`:423`) / `warmBindCompatibleOnLane` (`:672`) on `AudioUnitLane.shared`. Teardown flows via `HALDeviceInputSource.teardownUnit()` (`:1402`) -> `queueRelease` (`:1122`) -> `HALUnitResources.retire(progress:)` (`:2216`). Quit flows via `WisprBootstrapper.applicationWillTerminate()` (`WisprBootstrapper.swift:4165`): dictation `closeDictationRequests()` + `audioCaptureManager.stopForTermination()` -> `meetingCoordinator.prepareForTermination(deadline:)` (`MeetingCoordinator.swift:3145-3203`: `MeetingRecorder.stopForQuit` echo settle + file closes -> durable record, notes, speaker log) -> ONE process-wide `AudioUnitLane.shared.retireAndWait(deadline:)` with remaining quit budget.
3. **Consumers:** `AudioUnitLane.Hooks` (`WisprBootstrapper.swift:316`, `CoreAudioLaneReporting.swift:82`) -> `TelemetryService.shared.coreAudioReadStuck(...)` (`TelemetryService.swift:792`) -> Sentry breadcrumb + PostHog `audio.core_audio_read_stuck`. Failures bubble as `AudioError.microphoneNotResponding(source:)` -> `TerminalNoticeReason.micNotResponding` + `AudioCaptureFailureExtras.build` (`AudioCaptureFailureExtras.swift:6`) -> Sentry `ENVIOUSWISPR-9G` + PostHog `pipeline.failed` + `dictation.terminal`.

**Path B — Cached HAL device snapshot (`AudioDeviceSnapshot` -> `AudioDeviceList` -> Capture & Pipeline):**
1. **Producers:** `AudioDeviceMonitor` (`AudioDeviceManager.swift:537`) and `AudioSystemEventReporter` (`AudioSystemEventReporter.swift:109`, wired via `requestDeviceRefresh` at `AppLifecycleCoordinator.swift:411`).
2. **Owner:** `AudioDeviceList.requestRefresh()` (`AudioDeviceList.swift:84`) runs `AudioDeviceSnapshotReader.read()` (`AudioDeviceManager.swift:739`) on `CoreAudioQueryLane` and publishes `snapshot` + `snapshotFreshness` atomically under `refreshGeneration`.
3. **Consumers:** `WisprBootstrapper` wires `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshotState ?? DeviceSnapshotState(snapshot: nil, freshness: .missing) }`. `AudioCaptureManager` passes explicit snapshot inputs (`freshness == .current` required for route BT & diagnostic UID) to `CaptureRouteResolver`, `ResolvedRouteTransports`, `HALDeviceInputSource.cachedDefaultInputDeviceUID`, and `AudioCaptureInterface.cachedSystemDefaultInputDeviceUID` (consumed by `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`).

**Path C — Sleep/lock/wake, `ServiceRestarted`, and `IOStoppedAbnormally`:**
1. **Producers:** `NSWorkspace.willSleepNotification`, `NSWorkspace.screensDidSleepNotification`, `DistributedNotificationCenter("com.apple.screenIsLocked")`, `NSWorkspace.didWakeNotification`, `kAudioHardwarePropertyServiceRestarted`, `kAudioDevicePropertyIOStoppedAbnormally`.
2. **Owners:** `AppLifecycleCoordinator` (4 power/lock/wake tokens removed in `runWillTerminate()`); `AudioSystemEventReporter` & `AudioDeviceMonitor` (lock-guarded listener tokens + `stopped: Bool`, all `Add`/`Remove` serialized on dedicated `listenerQueue`); `HALUnitNative` / `HALUnitResources` (per-device `IOStoppedAbnormally` registered BEFORE `AudioOutputUnitStart` with atomic pre-commit latch, removed in `retire()`).
3. **Consumers:** `AudioCaptureManager` (lifecycle-generation fence across every await, idle teardown on sleep/lock, wake reconciliation, live `ServiceRestarted` -> `teardownUnit()` -> `onInterrupted?(.engineLost)`), `AudioDeviceList` (`handleAudioServiceRestarted` clearing snapshot + `availableInputDevices` + re-registering monitor + refreshing), `MeetingCoordinator` / `MeetingRecorder` (`handleAudioServiceRestarted` cancelling `openingMicrophone`/`reopenTask` + `microphoneLost`), `HALDeviceInputSource` (`handleIOStoppedAbnormally` -> idle `rebuild()` or live `teardownUnit()` -> `onInterrupted?(.engineLost)`).

### 2. Find the existing authority before proposing one

- **Audio-unit serialization & quit barrier:** `AudioUnitLane` (`AudioUnitLane.swift:31`).
- **Per-unit native lifetime & probe gate:** `HALUnitResources` (`HALDeviceInputSource.swift:2137`).
- **Cached HAL inventory & refresh generation:** `AudioDeviceSnapshot` / `AudioDeviceSnapshotReader` (`AudioDeviceManager.swift:621, 709`) + `AudioDeviceList` (`AudioDeviceList.swift:13`).
- **System-object HAL listeners:** `AudioSystemEventReporter` (`AudioSystemEventReporter.swift:40`) & `AudioDeviceMonitor` (`AudioDeviceManager.swift:537`).
- **Per-device HAL listeners:** `HALUnitNative` (`HALDeviceInputSource.swift:2022-2084`).
- **Process power/lock lifecycle:** Negative capability grep below confirms zero existing owners for sleep/lock/`ServiceRestarted`/`IOStoppedAbnormally`. `AppLifecycleCoordinator` already owns process-lifecycle observer registration/removal (`runDidFinishLaunching`/`runWillTerminate`); no new coordinator is introduced.

### 3. Read prior attempts and live direction

- **PR `#4628` (`docs/feature-requests/issue-4601-2026-11-15-mic-start-release-off-main.md`):** Moved AUHAL open/probe/retire off `@MainActor` onto `AudioUnitLane.shared`, added `HALUnitResources` single-owner teardown (`stop == noErr && dispose == noErr` callback-storage safety), and introduced 5 s `MicrophoneStartBudget`. Binding invariants: never block `@MainActor` on CoreAudio; never free `HALRenderContext`/`scratch` unless `stop == noErr && dispose == noErr`; keep `openLimit = 5 s` and notice copy unchanged.
- **PR `#5011` (`docs/feature-requests/issue-4934-2026-11-26-release-stuck-step.md`, shipped `v2.6.2`):** Added `ReleaseStep` and `refused_while_stuck` to `audio.core_audio_read_stuck`, proving 2/2 `v2.6.2` release timeouts hang in `release_step = "stop"`.
- **Gate 1 founder decision (2026-11-28):** Approved all 4 technical pillars + mandatory before-vs-after baseline comparison protocol + Chunked Build Map; folded `#4631` into `#4934`.

### 4. Lifecycle, trust, and process boundaries

| Boundary | Current behavior | Planned behavior |
|---|---|---|
| Same-unit `running_probe` (`queue`) vs `dispose` (`retireQueue`) | Implicitly serialized on single queue | `HALUnitResources.probeGate` (`OSAllocatedUnfairLock<ProbeGateState>`): closes probe admission on retire claim; active probe exits before deferred retire dispatches; zero lock held across native calls or waits |
| Retire registration -> deferred -> queued -> running -> finished & quit cutoff | Single queue (`AudioUnitLane.swift:481-489`) | Every retire tracked in `retireOutstanding` from registration; grace uses registration time while idle, `retireLimit` + `retireRunningStartedAt` start on worker entry only; `retireAndWait` captures cutoff over all predecessor opens + retires (and inherits any late-retire published when a predecessor open ends) — zero raw GCD marker overtaking |
| Capacity accounting across ALL unit states & open-to-retire handoffs | Refused after 1 stuck retire | Strict 4-slot ceiling across allocating, in-transit, committed, retiring, and permanently unretired units via ONE `UnitSlotToken` carried through commit & retirement (released on `dispose == noErr`, permanent on skipped/failed dispose; 4th reservation executes, 5th refused `.retireCapReached`; tokenless test jobs are nonallocating and consume 0 slots). Taking a handoff and transferring its lease is ONE lane-owned transition (`OpenLease`, deleting split `Handoff`); an in-transit lease stays tracked until commit, confirmed no allocation, or atomic retire registration + `QuitBarrier` cutoff inheritance |
| Process-wide quit (`WisprBootstrapper.applicationWillTerminate`) & meeting durability | Dictation AUHAL unstopped (`audioCaptureManager` is local to bootstrap init); `MeetingRecorder.stopForQuit` waited for native retire BEFORE echo/files/durable saves | Bootstrap retains `stopAudioCaptureForTermination` bound to concrete `audioCaptureManager` (`:359`); `applicationWillTerminate()` invokes it (appending the unfed tail & recording `.interrupted` via existing `retirePredecessorRecoverySpool()` `:1692-1708` before clearing `capturedSamples`, 0 ms wait) -> `meetingCoordinator.prepareForTermination(deadline:)` (stops meeting mics with 0 ms wait -> echo settle -> close BOTH files -> persist record, notes, speaker log) -> ONE process-wide `AudioUnitLane.shared.retireAndWait(deadline:)` with remaining budget (runs even with no active meeting!) |
| `AudioOutputUnitStop` timeout vs hot-unplug | Always calls `Uninitialize` + `Dispose` | Empirical match ONLY on `60 (ETIMEDOUT)` or `0x10004003 (MACH_RCV_TIMED_OUT)` skips `Uninitialize` + `Dispose` (never lane timeout/elapsed duration alone); exact-tuple listener removal still runs on `retireQueue`; hot-unplug (`!dev`, `!obj`, `-50`) still disposes; callback storage kept whenever `!(stop == noErr && dispose == noErr)` |
| Press-scoped `MicrophoneStartBudget.PressBudget` vs legacy `Instant` callers | Value-type deadline loses PTT `warmUpFromCache` shift | One reference-type `PressBudget` (immutable `pressOrigin` + `originDeadline` + mutable `deadline`) across PTT + Toggle; `init(exactDeadline:)` preserves legacy `Instant`-based kernel start & prewarm entries; shifts run after existing guards |
| Sleep/display-sleep/lock, wake, `ServiceRestarted`, `IOStoppedAbnormally` across all awaits | Unobserved; early callback gap after start; `deinit` race if off-main; mutable activation identity | Lock-guarded off-main listener registration/removal on `listenerQueue` (rechecking `stopped` after `Add` and suppressing callbacks from stopped registrations); `IOStoppedAbnormally` registered BEFORE `AudioOutputUnitStart`, capturing standalone `HALAbnormalStopLatch` (no retain cycle), marking `resources.markStarted()` BEFORE inspecting latch + `#1714` `finalize?`; immutable `(requestID, captureSessionID, lifecycleGeneration, unitGeneration)` tuple captured before prewarm stabilization & `source.startCapture()` and used for BOTH activation and stale cleanup (if adopted by a newer request, old continuation exits without retiring); live loss runs `teardownUnit()` BEFORE `onInterrupted?(.engineLost)` |
| `AudioDeviceList` refresh completion, coalescing & freshness | Stale completion could strand `pendingRefresh`; coalescing or idle-start refresh could leave pre-change facts marked current; failed transport re-read | Always clear `inFlight` & service `pendingRefresh`; mark cached routing facts `.stale` immediately on any device-change refresh (including starting from idle `!inFlight`) while retaining display data until replacement; during coalesced `pendingRefresh == true` suppress `.current` publish / absence reconcile until follow-up completes (`burstCoalesces`); memoize transport reads as `[AudioDeviceID: UInt32?]` (including `nil`) and flatten via `compactMapValues` at pure `resolveAuto` boundary; `ServiceRestarted` clears `snapshot = nil` + `availableInputDevices = []` (`freshness = .missing`) |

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

$ grep -En "class HALCaptureLivenessFlag|class HALUnitResources|func retire\(|func drainAndForward|captureLiveness|func failedOpenError|func stopSynchronously|func isRunningOnLane|func teardownUnit|kAudioDevicePropertyDeviceIsAlive" Sources/EnviousWisprAudio/HALDeviceInputSource.swift
10:private final class HALCaptureLivenessFlag: Sendable {
236:  func drainAndForward() {
423:  func isRunningOnLane(
569:  private let captureLiveness = HALCaptureLivenessFlag()
799:    captureLiveness.reset()
884:    guard !captureLiveness.wasReceived() else { return }
945:  func stopSynchronously() {
961:  func stopSynchronously(deadline: ContinuousClock.Instant) -> Bool {
1290:      inputChannelByDeviceUID: inputChannelByDeviceUID, captureLiveness: captureLiveness,
1402:  private func teardownUnit() {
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

$ git grep -n "func stopForQuit\|private func microphoneLost\|func prepareForTermination" Sources/EnviousWisprAudio/MeetingRecorder.swift Sources/EnviousWisprAppKit/App/MeetingCoordinator.swift
Sources/EnviousWisprAudio/MeetingRecorder.swift:621:  private func microphoneLost(reason: String, stall: Bool, generation lost: Int) {
Sources/EnviousWisprAudio/MeetingRecorder.swift:697:  public func stopForQuit(deadline: DispatchTime) -> StopReport {
Sources/EnviousWisprAppKit/App/MeetingCoordinator.swift:3145:  func prepareForTermination(deadline: DispatchTime = .now() + 1) {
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
- Affected responsibilities: `AudioUnitLane` (two-queue isolation, explicit retire state machine, single-token capacity, cutoff quit barrier, grace window), `HALUnitResources` / `HALDeviceInputSource` (`probeGate`, per-unit liveness, empirical stop-timeout bypass, listener reorder, pre-start `IOStoppedAbnormally` with pre-commit latch), `AudioDeviceSnapshot` / `AudioDeviceMonitor` / `AudioDeviceList` (cached default input UID + output transport + freshness/generation + lock-guarded off-main listener re-registration), `AudioCaptureManager` (snapshot inputs, lifecycle-generation fence across every await, `stopForTermination()`, sleep/wake/restart hooks), `RecordingStarter` / `RecordingSessionKernel` / `KernelDictationDriver` (`PressBudget`), `WisprBootstrapper` / `AppLifecycleCoordinator` / `AudioSystemEventReporter` / `MeetingCoordinator` / `MeetingRecorder` (power/restart fan-out + process-wide quit ordering), `CoreAudioLaneReporting` / `TelemetryService` (recovery details).
- Zero new dependency edges; zero additions to `AppState`; zero new coordinators/managers.

---

## 3. Design

### 3.1 Pillar 1 — Decoupled serial `retireQueue`, per-unit `probeGate`, single-token cap, cutoff quit barrier, and empirical stop-timeout bypass

#### A. Two serial queues, explicit retire lifecycle & single lock-held registration (`Sources/EnviousWisprAudio/AudioUnitLane.swift`)

Replace single-queue serialization of `retire` ahead of `open`/`read` with two serial GCD queues sharing one `OSAllocatedUnfairLock<State>`:
- `queue: DispatchQueue` (`label`, QoS `.userInitiated`): executes `.open` and `.read(_)` jobs only.
- `retireQueue: DispatchQueue` (`"\(label).retire"`, QoS `.userInitiated`): executes `.retire` jobs only.

Constants:
- `package static let readLimit: Duration = .seconds(1)` (unchanged)
- `package static let openLimit: Duration = .seconds(5)` (unchanged)
- `package static let retireLimit: Duration = .seconds(5)` (unchanged)
- `package static let retireGraceWindow: Duration = .seconds(1)` (**new**)
- `package static let maxUnretiredUnits: Int = 4` (**new**)

**Explicit retire job states:** `enum RetirePhase { case deferred, queued, running, finished }`.
- Every retire job enters `state.retireOutstanding[job.id]` at registration time (`registeredAt = now()`).
- If `deferred` (waiting on `HALUnitResources.probeGate` for an active same-unit probe to exit), it transitions `deferred -> queued` when `probeGate` invokes the dispatch closure onto `retireQueue`, `queued -> running` on `retireQueue` worker entry, and `running -> finished` when the work closure returns.
- **Timer & grace timestamps:**
  - While no retire is `running`, the 1.0 s grace window uses the oldest active retire's `registeredAt` (`headStart = state.retireRunningStartedAt ?? oldestActiveRetireRegisteredAt ?? now()`).
  - `state.retireRunningStartedAt` and the 5 s `retireLimit` timer start **only on `retireQueue` worker entry** (`queued -> running`), never while `deferred` or `queued`.
- **Single lock-held registration helper (zero lock re-entrancy, zero callbacks under lock):**
  - `registerRetireLocked(_ state: inout State, name:progress:consumesUnitSlot:initialPhase:work:) -> (jobID: UInt64, dispatch: @Sendable () -> Void)` mints `state.nextID` directly, inserts the job in `state.retireOutstanding`, and returns the `dispatch` closure to schedule onto `retireQueue` (or pass into `probeGate.claimRetirement(dispatch:)`) **after** releasing `state.withLock`.
  - Every continuation resume, semaphore signal (`graceWake`, quit barrier), `whenAvailable` waiter, and hook invocation executes strictly **outside** `state.withLock`.

#### B. Per-unit probe-vs-dispose fencing (`HALUnitResources`, `Sources/EnviousWisprAudio/HALDeviceInputSource.swift`)

Add a dedicated `OSAllocatedUnfairLock<ProbeGateState>` on `HALUnitResources` (independent of `AudioUnitLane.state`, **never held across any native CoreAudio call or wait**):
```swift
private struct ProbeGateState {
  var retireClaimed = false
  var activeProbes = 0
  var deferredRetire: (@Sendable () -> Void)?
}
```
1. **Probe path (`withNativeUnitForProbe(_ body: (AudioUnit) -> Bool) -> Bool`):**
   - Under `probeGate.withLock`: if `retireClaimed` -> return `false` immediately without touching `unit`. Otherwise `activeProbes += 1`.
   - Outside lock: run `let running = body(unit)` (`AudioUnitGetProperty`).
   - Under `probeGate.withLock`: `activeProbes -= 1`; if `activeProbes == 0`, pop `let deferred = deferredRetire; deferredRetire = nil`.
   - Outside lock: invoke `deferred?()` (transitions the already-registered retire job `deferred -> queued` and dispatches it onto `retireQueue`).
2. **Retire claim path (`claimRetirement(dispatch: @escaping @Sendable () -> Void)`):**
   - `AudioUnitLane.retire(..., deferVia:)` registers the retire in `state.retireOutstanding` FIRST (as `.deferred` when `deferVia` is supplied, or `.queued` otherwise), then outside `state.withLock` calls `resources.claimRetirement(dispatch:)`.
   - Under `probeGate.withLock`: sets `retireClaimed = true` (closing all future probe admission). If `activeProbes == 0`, runs `dispatch()` immediately outside lock; if `activeProbes > 0`, stores `deferredRetire = dispatch`.
- Result: zero possibility of `AudioUnitGetProperty` racing `AudioComponentInstanceDispose` on the same handle, zero locks held across native calls or waits, and every deferred retire is visible to `isIdle`, `drainForTesting()`, and cutoff quit barriers from the instant of registration.

#### C. Strict 4-slot ceiling (`UnitSlotToken`) & atomic lane-owned `OpenLease` handoff (`R4-F1`, `R3-F1`, `R3-F2`)

**Strict 4-slot ceiling across ALL unit states:**
Enforce `maxUnretiredUnits = 4` across **allocating, in-transit, committed, retiring, and permanently unretired units** (`usedSlots = activeUnitSlots + permanentlyUnretiredUnits <= 4`), eliminating any possibility of a 5th permanent charge when a live meeting retires alongside 3 permanent zombies and a dictation open:
- Each allocating `.open` reserves **ONE `UnitSlotToken`** atomically at admission (`usedSlots < 4` -> `activeUnitSlots += 1`).
- That ONE `UnitSlotToken` stays with the allocation across pending handover, `HALUnitResources` commit, and retirement!
- Successful disposal (`unitDisposed == true`, i.e., `dispose == noErr`) releases the token (`activeUnitSlots -= 1`); skipped or failed disposal converts it once into a permanent charge (`activeUnitSlots -= 1; permanentlyUnretiredUnits += 1`, keeping `usedSlots` unchanged).
- An open that allocates no unit (withdrawn while queued/grace, or confirmed no allocation before `AudioComponentInstanceNew`) releases its token (`activeUnitSlots -= 1`).
- **4th reservation executes; 5th allocation is refused:** At admission, `usedSlots < 4` admits the 4th open (setting `usedSlots = 4`); at worker entry, the worker validates its own existing `OpenLease` reservation (never re-checking `usedSlots >= 4` against its own slot) while any 5th allocation sees `usedSlots == 4` and is refused immediately with `.wedged(.retireCapReached)` (`HALDeviceInputSource.prepare.retire_cap_reached`).
- **Gate 2 transparency note:** Under this strict Gate 1 max-4 cap, if 3 permanent zombies exist while an active meeting holds the 4th slot, a 5th allocation (dictation) is refused until the user quits and reopens EnviousWispr (any cap exception would require explicit founder approval).
- **Tokenless `lane.retire(...)` (test jobs only):** Nonallocating — consumes **0 unit slots** (`consumesUnitSlot: false`, never touches `activeUnitSlots` or `permanentlyUnretiredUnits`). Production `HALDeviceInputSource` always passes the unit's carried `UnitSlotToken` (via `commitOpenLease` or atomic `transitionOpenToRetire`).

**Atomic lane-owned `OpenLease` handoff (deletes split `HALUnitNative.Handoff` lock — `R4-F1`):**
Make taking a handoff and transferring its lease **ONE lane-owned transition** under `AudioUnitLane.state.withLock`, eliminating the split `HALUnitNative.Handoff` lock (`HALDeviceInputSource.swift:1573-1582`) so MainActor abandonment and worker `disposeLate` can never observe an empty handoff before retire registration acquires the lane lock:
- `AudioUnitLane.open` mints a lane-owned `package final class OpenLease: Sendable` (carrying `openJobID`, its `UnitSlotToken`, and lane-locked handoff state `.openInProgress | .inTransit(stagedRetire) | .committed | .retired | .releasedNoAllocation`) and passes the **same `lease`** to BOTH `work(lease)` AND `disposeLate(lease, value)` (plus `onLeaseMinted: (OpenLease) -> Void` before suspension so `HALDeviceInputSource` stores `pendingOpenLease` on `@MainActor`). Migrate existing `open` closure fixtures (`AudioUnitLaneTests`, `HALSourceLaneReadTests`) and the `AudioUnitLaneCallSiteTests` syntax guard atomically in Chunk 2.
- **Keep every in-transit lease tracked until commit, confirmed no allocation, or atomic retire registration + cutoff inheritance:**
  1. **Staging on native open (`stageOpenedUnit`):** Inside `work(lease)`, as soon as `HALUnitNative.open` returns `.opened(let opened)`, call `lane.stageOpenedUnit(lease: lease, resources: opened.resources)` under `state.withLock` -> stores the unit's retire/claim action directly inside `lease`, transitions `.openInProgress -> .inTransit`, and inserts `lease.openJobID` into `state.inTransitLeases`.
  2. **Confirmed no allocation (`confirmNoAllocation`):** An empty handoff alone **NEVER** proves no allocation! Only when `work(lease)` finishes without allocating a unit (e.g., `.failed` before `AudioComponentInstanceNew`, and not already retired by `failedOpenError`) does the lane/caller call `lane.confirmNoAllocation(lease)` under `state.withLock` -> iff still `.openInProgress`, transitions `.openInProgress -> .releasedNoAllocation`, releases `UnitSlotToken` (`activeUnitSlots -= 1`), and clears `lease.openJobID` from `QuitBarrier`s.
  3. **Normal commit (`commitOpenLease` on `@MainActor` when `handOver == true`):** `HALDeviceInputSource.prepare()` calls `lane.commitOpenLease(lease)` under ONE `state.withLock` -> iff `.inTransit`, atomically transitions `.inTransit -> .committed`, removes `lease.openJobID` from `state.inTransitLeases` (and `QuitBarrier.remainingInTransit`), and returns the carried `UnitSlotToken` to attach onto `HALUnitResources` (which later passes that exact token to `lane.retire(token:resources:progress:)`). If already `.retired` (e.g., quit/abandonment raced first), returns `nil` and `prepare()` throws `CancellationError`.
  4. **Atomic retire transition (`transitionOpenToRetire` — handles ALL THREE cleanup exits under ONE `state.withLock`):**
     - **Failed open (`failedOpenError` inside `work(lease)`):** calls `lane.transitionOpenToRetire(lease: lease, resources: resources, progress: progress)` -> transitions `.openInProgress -> .retired`, transfers `UnitSlotToken` 1-for-1 to a new retire job via `registerRetireLocked(...)`, and attaches the new retire ID to every `QuitBarrier` tracking `lease.openJobID` (in `remainingOpens` or `remainingInTransit`) BEFORE `lease.openJobID` leaves `outstanding`/`inTransitLeases`. (Sync `failedOpenError(retiring:failure:retire: nil)` default stays intact for `HALUnitOwnershipTests.failedOpenKeepsSetupFailure` `:147-164`.)
     - **MainActor abandonment (`abandonPendingAttempt()` after `attempt.cancel()` / invalidated `prepare()`):** calls `lane.transitionOpenToRetire(lease: pendingOpenLease, progress: progress)` -> under ONE `state.withLock`:
       - If `.inTransit`: atomically claims the staged unit, transitions `.inTransit -> .retired`, removes from `inTransitLeases`, transfers `UnitSlotToken` 1-for-1 via `registerRetireLocked(...)`, and attaches the new retire ID to every `QuitBarrier` tracking `lease.openJobID` BEFORE releasing it; outside lock runs `claimRetirement(dispatch)`.
       - If `.openInProgress` (worker has not staged a unit or confirmed no allocation yet): marks `lease.abandonRequested = true` and **keeps `lease` tracked** (never releasing the slot or concluding no allocation from an empty handoff); the worker's later `disposeLate` / `failedOpenError` / `confirmNoAllocation` resolves it atomically!
       - If already `.retired` / `.committed` / `.releasedNoAllocation`: no-op!
     - **Late open (`disposeLate(lease, value)` when `!handOver`):** passes the exact same `lease`:
       - If `value` is `.opened`: calls `lane.transitionOpenToRetire(lease: lease, progress: progress)` (atomically claiming `.inTransit -> .retired` + registering retire + inheriting `QuitBarrier`, or no-oping if MainActor abandonment ALREADY claimed `.inTransit -> .retired` and attached the retire ID to every `QuitBarrier`!).
       - If `value` is `.failed`: calls `lane.confirmNoAllocation(lease)` (no-ops if `failedOpenError` already transitioned `.openInProgress -> .retired`; otherwise releases slot cleanly with 0 retire jobs).
- **Queued `.open` termination:** In `terminate(job)` iff `job.phase == .queued`, release `lease`'s slot immediately under `state.withLock` (marking `lease` `.releasedNoAllocation` so `runJob` never decrements twice); duplicate `Attempt` refusal changes 0 counts.
- **Reads (`.read(name)`) & quit barriers:** Consume 0 slots; `lane.isWedged` returns `state.isOpenQueueWedged || state.usedSlots >= Self.maxUnretiredUnits`.

#### D. Age-based 1.0 s grace window & cutoff-based quit barrier (`R4-F1`, `R2-F1`)

- **Grace window on `.open` (on `queue`, before starting `openLimit` timer and before native work):**
  - Under `state.withLock`: if `!state.retireOutstanding.isEmpty`, compute `headStart = state.retireRunningStartedAt ?? oldestActiveRetireRegisteredAt ?? now()`, `age = now() - headStart`.
  - If `age < Self.retireGraceWindow`: compute `waitDelay = min(Self.retireGraceWindow - age, max((job.callerDeadline ?? .distantFuture) - now(), .zero))`. If `waitDelay > .zero`, register a one-shot `OSAllocatedUnfairLock<Bool>`-guarded semaphore wake closure in `state.retireIdleWaiters[job.id]` and `job.graceWake` (signalled strictly **outside** lock by `terminate(job)` on cancel/abandon/deadline AND by `retireQueue` when `retireOutstanding` drains to empty).
  - Outside lock: call `schedule(waitDelay) { wakeOnce() }`, then `semaphore.wait()`.
  - After wake, under `state.withLock`: remove waiter, clear `job.graceWake`, recheck `job.callerGone`, `expiredDelivery(job)`, `state.isOpenQueueWedged`, and `lease.holdsSlot`. If caller left, transition `lease` to `.releasedNoAllocation`, release slot, and finish with 0 native work. Otherwise start `openLimit` (5 s) timer and execute `work(lease)`.
- **Cutoff-based quit barrier (`retireAndWait(deadline:)` — deletes raw GCD queue-marker shortcut!):**
  - Called after closing capture admission and cancelling pending opens.
  - Under ONE `state.withLock`:
    - Snapshot `var remainingOpens = Set(state.outstanding.keys)`, `var remainingInTransit = Set(state.inTransitLeases.keys)` (every staged-but-not-yet-committed open!), and `var remainingRetires = Set(state.retireOutstanding.keys)` (every currently `deferred`, `queued`, or `running` retire — including registered retires not yet dispatched onto `retireQueue`!).
    - If an optional `work` closure was passed (back-compat for `AudioUnitLaneTests.retireAndWaitIsBounded`), register it via `registerRetireLocked(..., consumesUnitSlot: false)` and include its ID in `remainingRetires` (dispatch outside lock).
    - If `remainingOpens.isEmpty && remainingInTransit.isEmpty && remainingRetires.isEmpty`: return `true` immediately!
    - Otherwise append a `QuitBarrier(remainingOpens: remainingOpens, remainingInTransit: remainingInTransit, remainingRetires: remainingRetires, signal: { done.signal() })` to `state.quitBarriers`.
  - **Unified completion, cutoff & idle invariants under `state.withLock` (`R5-F1`):**
    - **Lane idle definition:** `isIdle` (and `whenAvailable` / `drainForTesting()`) holds **iff `state.outstanding.isEmpty && state.inTransitLeases.isEmpty && state.retireOutstanding.isEmpty`**.
    - **Successor publication BEFORE parent removal:**
      - Whenever an open `O` stages a unit (`stageOpenedUnit`), insert `O` into `state.inTransitLeases` and into `remainingInTransit` on every `QuitBarrier` containing `O` in `remainingOpens` **before** `O` can leave `outstanding`/`remainingOpens`.
      - Whenever an open or in-transit lease `O` transitions via `transitionOpenToRetire(lease:...)` (failed open, late open, or MainActor abandonment), insert the new retire ID `R` into `state.retireOutstanding` and into `remainingRetires` on every `QuitBarrier` containing `O` in `remainingOpens` OR `remainingInTransit` **before** removing `O` from `remainingOpens`/`remainingInTransit`.
    - **Every predecessor finishes cleanly:**
      - **Every worker finish** (plain `.read` probes AND `.open` jobs) **or pre-native withdrawal** (`terminate(job)` when `job.phase == .queued` or caller gone after grace) removes its job ID from `state.outstanding` AND from `remainingOpens` on every `QuitBarrier` (after publishing any staged-lease or retirement successor under the same lock).
      - `commitOpenLease(lease)` removes `O` from `state.inTransitLeases` and `remainingInTransit`; `confirmNoAllocation(lease)` releases its slot and removes `O` from `remainingOpens`/`remainingInTransit`; every retire completion removes `R` from `state.retireOutstanding` and `remainingRetires`.
    - **Waiter re-evaluation:** Every worker finish, pre-native withdrawal, `commitOpenLease`, `confirmNoAllocation`, and retirement completion re-evaluates **BOTH** `state.quitBarriers` (signalling any barrier whose `remainingOpens.isEmpty && remainingInTransit.isEmpty && remainingRetires.isEmpty`) AND idle `whenAvailable` waiters (resuming them iff `state.outstanding.isEmpty && state.inTransitLeases.isEmpty && state.retireOutstanding.isEmpty`), invoking ALL signals and continuations strictly **outside** `state.withLock`.
  - Wait on `done.wait(timeout: .now() + Self.seconds(remaining))` against the single shared `deadline`.
  - **Proof:** Zero race between handoff take and retire registration (both orders of MainActor abandonment vs late cleanup covered), zero hung barrier on plain probes or withdrawn queued opens, zero premature `whenAvailable` while MainActor is paused between handover and commit, zero raw GCD marker overtaking deferred retires, and complete coverage of in-flight opens + in-transit units + late disposals + active probes + deferred retires under ONE deadline.

#### E. Empirical StopIO timeout return-code bypass (`HALUnitResources.retire`, `HALDeviceInputSource.swift`)

Treat `ETIMEDOUT` (`60`) and `MACH_RCV_TIMED_OUT` (`0x1000_4003` / `268451843`) as **empirical stop-return matches** (no Apple return-code/15 s contract exists; Chromium retains callback storage on failed stop/dispose while still calling uninitialize/dispose):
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
4. If `!stopTimedOut`: run `uninitialize` (if `stage >= .initialized`) and `dispose`. Else skip both (`uninitializeStatus = nil`, `disposeStatus = nil`, `skippedDispose = true`).
5. **Exact-tuple listener removal still runs on `retireQueue` after stop/dispose** (`!listeners.isEmpty` -> `progress?.mark(.listenerRemoval)` -> `native.removeListener(...)` recorded in `RetirementReport.listenerRemovals`).
6. `progress?.mark(.cleanup)`.
7. `let safe = (stopStatus ?? noErr) == noErr && disposeStatus == noErr` (always `false` when `stopTimedOut == true` or on any failed stop/dispose -> callback storage retained until process exit).
8. Signal `context?.semaphore.signal()`, release callback storage iff `safe`, clear `consumerThread = nil`.
9. Record final `RecoveryDetail` and `unitDisposed = (disposeStatus == noErr)` into `progress` (actual `stop_os_status` logged on `recovered` rows before attributing production recoveries to this branch). Hot-unplug errors (`!dev`, `!obj`, `-50`) are NOT timeout matches and dispose normally.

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
  /// Exact-deadline adapter for legacy `Instant`-based kernel start/prewarm callers & tests.
  public init(exactDeadline: ContinuousClock.Instant) {
    self.pressOrigin = exactDeadline - MicrophoneStartBudget.duration
    self.deadline = exactDeadline
  }
  public var originDeadline: ContinuousClock.Instant {
    MicrophoneStartBudget.deadline(from: pressOrigin)
  }
  public func excludePreflight(_ elapsed: Duration, isAbandoned: Bool) {
    guard !isAbandoned, elapsed > .zero else { return }
    deadline += elapsed
  }
}
```
Wiring across PTT, Toggle, and legacy callers:
1. `PipelineEvent.preWarm(microphoneStartBudget: MicrophoneStartBudget.PressBudget)` and `PipelineEvent.toggleRecording(DictationSessionConfig, microphoneStartBudget: MicrophoneStartBudget.PressBudget? = nil)` (`PipelineVocabulary.swift:122, 129`, `KernelDictationDriver.swift:1350, 1359`).
2. **Preserve legacy `Instant`-based kernel entries (`R2-F7`, Refuter #11):** Keep `RecordingSessionKernel.start(config:microphoneStartDeadline: ContinuousClock.Instant?)` and `RecordingSessionKernel.preWarm(microphoneStartDeadline: ContinuousClock.Instant?)` wrapping non-nil deadlines via `PressBudget(exactDeadline:)` so `KernelMicrophoneStartBudgetTests` (`:27-79, 118-125`) and `RecordingSessionDriving.swift` (`:218, 462`) work without adding +5 s or losing exact-deadline fidelity.
3. **`RecordingStarter.start()` (`:398, 480-495, 536-538, 597-637`):**
   - Mint ONE `let budget = MicrophoneStartBudget.PressBudget(pressOrigin: pressOrigin)` at `:398`.
   - After `await isSelectedModelInstalled()` (`:481`) AND existing stop/cancel/supersession/backend-reconcile guards (`:489-495`): `budget.excludePreflight(ContinuousClock.now - installationGateEntered, isAbandoned: audioCapture.isStartAbandoned(startDeadline: budget.originDeadline))`.
   - Pass `budget` to `.preWarm(microphoneStartBudget: budget)`: inside `RecordingSessionKernel.preWarm`, after `try? await adapter.warmUpFromCache()` (`:1563`) AND `guard isCurrent(sid), state == .idle` (`:1570`), call `budget.excludePreflight(ContinuousClock.now - cacheWarmStarted, isAbandoned: audioCapture.isStartAbandoned(startDeadline: budget.originDeadline))`, then call `audioCapture.preWarm(startDeadline: budget.deadline)`.
   - Because `budget` is reference-shared, the `warmUpFromCache()` shift automatically carries into `RecordingStarter.start()`!
   - After `await makeSessionConfig(triggerSource: .pttHotkey, armRecovery: true, ...)` (`:597`) AND existing release/cancel/recovery guards (`:609-628`): `budget.excludePreflight(ContinuousClock.now - armStarted, isAbandoned: audioCapture.isStartAbandoned(startDeadline: budget.originDeadline))`.
   - Pass `budget` to `.toggleRecording(config, microphoneStartBudget: budget)`.
4. **`RecordingStarter.toggle(source:)` (`:750, 820-835, 859-895`):** Mint ONE `PressBudget(pressOrigin: pressOrigin)`; when `isStartingFromIdle`, exclude `isSelectedModelInstalled` (after `:829-834`) and `makeSessionConfig` (after `:871-889`); pass `budget` to `.toggleRecording`.
5. **`RecordingSessionKernel.runForwardPath` (`:1630, 1700-1710, 1750, 1813`):** Exclude cold `warmUp(sid)` via `budget.excludePreflight(...)`, and pass `budget.deadline` to BOTH `startEnginePhase` (`:1750`) AND the single format-stabilization rebuild (`:1813`).
6. Update `RecordingStarterStartPathTests.pressSharesOneDeadline` (`:1770-1788`, accounting for `makeSessionConfig` preflight exclusion) AND `preflightWaitSpendsTheBudget` (`:1790-1818`). Zero edits to `FakeAudioCapture.swift`.

#### B. Generation-fenced `AudioDeviceSnapshot` & elimination of `route_resolve`, `default_input_uid`, and capture-path `@MainActor` HAL reads

1. **`AudioDeviceSnapshot` & `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:621-819`, `R4-F3`, `R3-F5`):**
   - Add `defaultOutputDeviceID: @Sendable () -> AudioDeviceID?` (defaulting to `{ nil }` in `PropertyReads.init` so existing test initializers compile cleanly, with `.live` passing `{ defaultOutputDeviceID() }`).
   - Populate `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport` in **both** the failed-list early return (`:743-748`) and the success return (`:783-790`). Memoize EVERY transport read in `var transportMemo: [AudioDeviceID: UInt32?] = [:]` (key present even when `reads.transport` returned `nil`), look up `defaultID` and `defaultOutputID` via `if let cached = transportMemo[id] { ... } else { let val = reads.transport(id); transportMemo[id] = val; ... }` so a shared input/output ID whose transport read failed is **never re-read** (`noHiddenReReads` stays green!), and flatten the memo at the pure `resolveAuto(...)` boundary (`:786-804`) via `transportMemo.compactMapValues { $0 }` with zero extra HAL reads!
   - Add `package enum OutputBluetoothState: Sendable, Equatable { case bluetooth, nonBluetooth, unknown }`, `package enum SnapshotFreshness: Sendable, Equatable { case missing, current, stale }`, and:
     ```swift
     package struct DeviceSnapshotState: Sendable, Equatable {
       package let snapshot: AudioDeviceSnapshot?
       package let freshness: SnapshotFreshness
       package init(snapshot: AudioDeviceSnapshot?, freshness: SnapshotFreshness) {
         self.snapshot = snapshot
         self.freshness = freshness
       }
     }
     ```
     (Explicit `package init` for cross-module construction in `EnviousWisprAppKit`, closing `R2-F7`!)
   - Default the 3 new fields on `AudioDeviceSnapshot.init` to `nil` (or update `AudioDeviceListSnapshotTests.swift:154-158` in Chunk 1) for clean compilation.

2. **Refresh completion, coalescing & freshness in `AudioDeviceList` (`Sources/EnviousWisprAppKit/App/AudioDeviceList.swift:84-134`, `R4-F3`, `R3-F5`):**
   - Add `private var refreshGeneration: UInt64 = 0` and `private(set) var snapshotFreshness: SnapshotFreshness = .missing`.
   - Expose `var snapshotState: DeviceSnapshotState { DeviceSnapshotState(snapshot: snapshot, freshness: snapshotFreshness) }`.
   - **Immediate staleness on device-change refresh & coalescing rule (`R4-F3`, `burstCoalesces` preserved):** In `requestRefresh()`:
     - **Unconditionally** mark `snapshotFreshness = (snapshot == nil ? .missing : .stale)` immediately on entry — **including when starting a refresh from idle (`!inFlight`)** — retaining `snapshot` and `availableInputDevices` for UI display only until the replacement read completes so pre-change facts are never treated as `.current` during a pending device change!
     - If `inFlight`: set `pendingRefresh = true` and do **NOT** bump `refreshGeneration` (preserving `burstCoalesces` 2-read completion).
     - If `!inFlight`: bump `refreshGeneration &+= 1`, capture `let gen = refreshGeneration`, and launch the read on `CoreAudioQueryLane`.
   - **Completion rule (fixes `R2-F3` & `R3-F5`):** In `finish(_:generation:)`:
     - **ALWAYS** clear `inFlight = false` and **ALWAYS** service `pendingRefresh` (so no superseded or coalesced completion can ever strand a queued refresh!).
     - If `gen != refreshGeneration`: suppress `apply(snapshot)` and emit `onReadFinished?(.superseded)`, then fall through to `pendingRefresh` / `whenAvailable`.
     - If `gen == refreshGeneration` and `.value(let snap)` with `snap.listReadSucceeded`:
       - **If `pendingRefresh == true`** (an ordinary device change arrived while this read was in flight, so `snap` predates that change): update display facts (`snapshot` + `availableInputDevices`) while keeping `snapshotFreshness = .stale`, do **NOT** publish `.current` routing facts and do **NOT** fire `onDevicesChanged` absence reconciliation yet, and immediately launch the single coalesced follow-up read!
       - **If `pendingRefresh == false`**: set `self.snapshot = snap` AND `self.snapshotFreshness = .current` **together before** notifying `onSnapshotApplied` / `onDevicesChanged` (reconciling absence iff `snap.provesAbsence`).
     - If `.listReadFailed`, `.timedOut`, or `.busy`: keep last accepted `snapshot` + `availableInputDevices` for UI display continuity, set `snapshotFreshness = (snapshot == nil ? .missing : .stale)`.
   - **`handleAudioServiceRestarted()`:** Bump `refreshGeneration &+= 1`, clear BOTH `snapshot = nil` AND `availableInputDevices = []` (preventing pre-restart `AudioDeviceID`s in `microphoneFacts`), set `snapshotFreshness = .missing`, call `deviceMonitor?.reRegisterListeners()` off-main, and call `requestRefresh()`.
   - **`reconcileAfterSystemWake()`:** Bump `refreshGeneration &+= 1`, if `snapshot != nil` set `snapshotFreshness = .stale` (preserving display list until fresh read arrives), and call `requestRefresh()`.

3. **Pure snapshot-backed `CaptureRouteResolver` & `ResolvedRouteTransports` (strict `.current` rule + access-level hygiene):**
   - **Unified freshness rule (reconciles §3.2B & §9, closing `C5`):** Route BT classification and diagnostic default-input UID use snapshot facts **ONLY when `snapshotState.freshness == .current`**. Stale snapshots remain available for `AudioDeviceList` UI display only; when `.missing` or `.stale`, output BT is `.unknown` (distinct from known `.nonBluetooth`) and `cachedSystemDefaultInputDeviceUID` is `nil`.
   - `CaptureRouteResolver.resolve(preferredInputDeviceUID: String, snapshotState: DeviceSnapshotState)` is 100% pure, synchronous, zero-HAL, explicitly recording missing/stale/unknown vs known non-Bluetooth in `rationale` while live `HALUnitNative.open` `InputDeviceResolver` stays authoritative for capture binding.
   - Delete `laneRouteDecision` (`AudioCaptureManager.swift:1286-1304`) and `"route_resolve"` from `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:79`).
   - Restore explicit `guard ContinuousClock.now < deadline else { throw AudioError.microphoneNotResponding(source: "AudioCaptureManager.route.timed_out") }` in `resolveSource` BEFORE `buildSource` (Refuter #10, preserving `spentBudgetOpensNothing`).
   - **`ResolvedRouteTransports.derive` (`ResolvedRouteTransports.swift:61-129`, closing `R2-F7`):**
     - Keep the `public static func derive(...)` signature with pure closure defaults `{ nil }` (zero live `AudioDeviceEnumerator` defaults — never exposing `package` type `AudioDeviceSnapshot` in a `public` API!).
     - Add a **`package static func derive(decision:preferredInputDeviceIDOverride:actualBoundTransport:snapshotState:)`** overload taking `DeviceSnapshotState` (using `snapshotState.snapshot` only when `freshness == .current`, otherwise `"unknown"`).

4. **Eliminate `default_input_uid` from `AudioUnitLane.shared` & all 4 capture/pipeline `@MainActor` `defaultInputDeviceUID()` sites:**
   - Wire `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshotState ?? DeviceSnapshotState(snapshot: nil, freshness: .missing) }` in `WisprBootstrapper.swift`.
   - `HALDeviceInputSource` reads `cachedDefaultInputDeviceUID: (@MainActor () -> String?)?` synchronously in `armCaptureStallWatchdog()` (`:852-862`) instead of `lane.run("default_input_uid")`. Delete `"default_input_uid"` from `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:76`).
   - Add defaulted `var cachedSystemDefaultInputDeviceUID: String? { get }` (default `nil`) to `AudioCaptureInterface`; on `AudioCaptureManager`, return `state.freshness == .current ? state.snapshot?.defaultInputDeviceUID : nil`.
   - Replace `AudioDeviceEnumerator.defaultInputDeviceUID()` with `audioCapture.cachedSystemDefaultInputDeviceUID` at all 4 verified sites: `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284`, `RecordingSessionKernel.swift:4711`.
   - Scope precision (F5): eliminates synchronous `@MainActor` CoreAudio reads across all verified dictation capture & failure-reporting paths; out-of-scope non-capture bootstrap closures (`WisprBootstrapper.swift:2045, 2976-2980`) are untouched.

---

### 3.3 Pillar 3 — Proactive stale-unit, restart, wake, abnormal-stop & process-wide quit hygiene

1. **Per-`HALUnitResources` `HALCaptureLivenessFlag` + `!stopped.isSet()` guard (`HALDeviceInputSource.swift`):**
   - Remove instance-level `private let captureLiveness` (`:569`) and `OpenRequest.captureLiveness` (`:1614`); allocate fresh `HALCaptureLivenessFlag()` per `HALRenderContext` in `HALUnitNative.open` (`:1887`).
   - `startCapture()` resets `renderContext?.liveness.reset()`; `captureStallWatchdogFired()` reads `renderContext?.liveness.wasReceived() ?? false`.
   - In `drainAndForward()` (`:268-271`): `case .routed: if !stopped.isSet() { liveness.markReceived() }`.

2. **Listener removal after `stop`/`uninitialize`/`dispose` (`HALDeviceInputSource.swift:2221-2238`):**
   - New native order: `stopped.set()` -> `stop` -> (`uninitialize` -> `dispose`, skipped only on `60` / `0x10004003`) -> `listenerRemoval` (exact-tuple removal still attempted on `retireQueue` and recorded in `RetirementReport.listenerRemovals`) -> `cleanup`.

3. **Sleep, display sleep, screen lock & wake reconciliation with full lifecycle-generation fencing (`R2-F4`, Refuter #9):**
   - Add defaulted methods on `AudioCaptureInterface`: `tearDownWarmEngineForSystemSleep()`, `reconcileAfterSystemWake()`, `handleAudioServiceRestarted()`, `stopForTermination()` (empty defaults in `extension AudioCaptureInterface` -> 0 edits to `FakeAudioCapture.swift` or test conformers).
   - `AppLifecycleCoordinator` registers 4 observers in `runDidFinishLaunching()` and removes all 4 in `runWillTerminate()`:
     1. `NSWorkspace.willSleepNotification` -> `audioCapture.tearDownWarmEngineForSystemSleep()`
     2. `NSWorkspace.screensDidSleepNotification` -> `audioCapture.tearDownWarmEngineForSystemSleep()`
     3. `DistributedNotificationCenter.default()` `Notification.Name("com.apple.screenIsLocked")` -> `audioCapture.tearDownWarmEngineForSystemSleep()`
     4. `NSWorkspace.didWakeNotification` -> `audioDeviceList.reconcileAfterSystemWake()` + `audioCapture.reconcileAfterSystemWake()`
   - **Immutable activation tuple & full lifecycle-generation fencing (`R3-F3`, `R2-F4`, Refuter #9):**
     - `AudioCaptureManager` maintains `private var audioLifecycleGeneration: UInt64 = 0` and an immutable value tuple:
       ```swift
       private struct PreparedCaptureIdentity: Equatable {
         let requestID: UInt64
         let captureSessionID: UInt64
         let lifecycleGeneration: UInt64
         let unitGeneration: UInt64?
       }
       private var preparedCaptureIdentity: PreparedCaptureIdentity?
       ```
     - `tearDownWarmEngineForSystemSleep()` **ALWAYS** increments `audioLifecycleGeneration &+= 1` (latching invalidation for pending work even on display-only sleep with no system wake!) while **NEVER** interrupting live capture (`isCapturing == true`) for sleep/lock alone. If `!isCapturing && startsInFlight == 0`, cancels `warmEngineTeardownTask` and calls `performEngineTeardown()`.
     - `reconcileAfterSystemWake()` increments `audioLifecycleGeneration &+= 1`; if `!isCapturing && startsInFlight == 0`, retires any warm unit via `performEngineTeardown()`.
     - **Exact-tuple revalidation & unified source/identity ownership across EVERY await (`R6-F1`, `R5-F2`, `R4-F2`, `R3-F3`):**
       - Track pending cold installs explicitly alongside `preparedCaptureIdentity` via:
         ```swift
         private struct PendingPrepareOwnership: Equatable {
           let requestID: UInt64
           let captureSessionID: UInt64
           let sourceID: ObjectIdentifier
           let lifecycleGeneration: UInt64
         }
         private var pendingPrepareOwnership: PendingPrepareOwnership?
         ```
       - **Single source-ownership boundary (`R6-F1`):** At every site that detaches or rebuilds an outgoing source/unit (`resolveSource` `:1412-1420` & `:1441-1448`, `performEngineTeardown()`, `stopForTermination()`, and format-rebuild teardown invoked by `RecordingSessionKernel.swift:1792-1813`), clear BOTH `preparedCaptureIdentity = nil` AND `pendingPrepareOwnership = nil` in the **exact same `@MainActor` turn** that detaches or rebuilds the unit!
       - `resolveSource`: snapshot `let lifecycleGen = audioLifecycleGeneration` at entry; revalidate `lifecycleGen == audioLifecycleGeneration` after `isRunningOnLane` (`:1355`) and `warmBindCompatibleOnLane` (`:1381`) — if changed, do NOT reuse the stale warm unit!
         - **On warm reuse (`AudioCaptureManager.swift:1397-1403`):** clear `pendingPrepareOwnership = nil` and stamp `preparedCaptureIdentity = PreparedCaptureIdentity(requestID: request, captureSessionID: captureSessionCounter, lifecycleGeneration: lifecycleGen, unitGeneration: (existing as? HALDeviceInputSource)?.liveGeneration)` so adoption by the newer request transfers ownership away from any earlier continuation.
         - **On cold replacement (`AudioCaptureManager.swift:1436-1449`):** in the same `@MainActor` turn as `activeSource = source` (BEFORE returning and BEFORE awaiting `prepare()`), clear `preparedCaptureIdentity = nil` and record `pendingPrepareOwnership = PendingPrepareOwnership(requestID: request, captureSessionID: captureSessionCounter, sourceID: ObjectIdentifier(source), lifecycleGeneration: lifecycleGen)`.
       - **Post-cold-`prepare()` ownership confirmation (applies to BOTH `preWarm` and `startEnginePhase` — `R6-F1`, `R5-F2`):** Immediately after cold `source.prepare()` returns (BEFORE `waitForFormatStabilization` `:1110` or any bound-state publication), capture `let returnedUnitGen = (source as? HALDeviceInputSource)?.liveGeneration` and confirm pending ownership: `let expectedPending = PendingPrepareOwnership(requestID: request, captureSessionID: startCaptureSessionID, sourceID: ObjectIdentifier(source), lifecycleGeneration: lifecycleGen)`; `let ownsReturnedUnit = activeSource === source && pendingPrepareOwnership == expectedPending`:
         - **If `ownsReturnedUnit`:** clear `pendingPrepareOwnership = nil` immediately.
           - If `audioLifecycleGeneration != lifecycleGen` (sleep/lock/wake/`ServiceRestarted` fired while cold `prepare()` was parked, and this attempt still owns the returned unit): retire that exact unit via `halSource.retireIfMatching(unitGeneration: returnedUnitGen)`, clear `preparedCaptureIdentity = nil` and `activeSource = nil`, and throw `CancellationError` BEFORE stabilization or bound-state publication (zero stranded unit even with no subsequent wake or press!).
           - Else (`audioLifecycleGeneration == lifecycleGen`): capture local `let identity = PreparedCaptureIdentity(requestID: request, captureSessionID: startCaptureSessionID, lifecycleGeneration: lifecycleGen, unitGeneration: returnedUnitGen)` and publish `preparedCaptureIdentity = identity`.
         - **If `!ownsReturnedUnit`** (a newer request superseded us, replaced the source, or adopted the unit): leave the newer request's unit intact and throw `CancellationError` without retiring it!
       - `preWarm` post-stabilization: after `waitForFormatStabilization` (`:1110`), revalidate `activeSource === source && preparedCaptureIdentity == identity && audioLifecycleGeneration == identity.lifecycleGeneration`:
         - If `preparedCaptureIdentity != identity` (a newer request superseded us, including reusing the SAME warm unit!): **exit immediately with `CancellationError` WITHOUT retiring the adopted unit**!
         - Only if `preparedCaptureIdentity == identity && activeSource === source` (nobody else adopted it) and `audioLifecycleGeneration != identity.lifecycleGeneration`: retire ONLY `identity.unitGeneration` (`halSource.retireIfMatching(unitGeneration:)`), clear `preparedCaptureIdentity` + `activeSource`, and throw `CancellationError`.
       - `beginCapturePhase`: snapshot `let expected = preparedCaptureIdentity` **BEFORE** `await source.startCapture()`; verify `expected` matches current `(resolveRequestID, captureSessionCounter, audioLifecycleGeneration, halSource.liveGeneration)` and `activeSource === source` BEFORE starting capture, AND revalidate that **exact immutable `expected` tuple** **AFTER** `await source.startCapture()` before setting `isCapturing = true` or arming recovery spool! **Delete generation-only stale cleanup (`R4-F2`):** fence stale cleanup with the **EXACT SAME `(requestID, captureSessionID, lifecycleGeneration, unitGeneration)` ownership** used for activation — if `preparedCaptureIdentity != expected` (the unit has been adopted by a newer request, even with the same `unitGeneration`!), the old continuation exits immediately **WITHOUT retiring it**; only if `preparedCaptureIdentity == expected && activeSource === source` and `audioLifecycleGeneration != expected.lifecycleGeneration` does it retire `expected.unitGeneration` and clear `preparedCaptureIdentity`/`activeSource`.

4. **Thread-safe off-main `kAudioHardwarePropertyServiceRestarted` listener re-registration & dictation/meeting fan-out (`C2`, `R3-F4`, Refuter #6, #7, #13):**
   - **Lock-guarded serialized listener lifecycle (`AudioDeviceMonitor` & `AudioSystemEventReporter`):**
     - Both types guard `(registrations, stopped: Bool)` under an `OSAllocatedUnfairLock` and serialize ALL `AudioObjectAddPropertyListenerBlock` / `AudioObjectRemovePropertyListenerBlock` calls on a dedicated serial `listenerQueue` (passing the exact `listenerQueue` to both `Add` and `Remove`, checking every `OSStatus`, logging non-`noErr`).
     - **Post-add stop reconciliation & callback suppression (`R3-F4`):** After each `AudioObjectAddPropertyListenerBlock` succeeds on `listenerQueue`, recheck `stopped` under the lock — if `stop()` / `deinit` raced while `Add` was executing, immediately call `AudioObjectRemovePropertyListenerBlock` and drop the token! Every listener callback also checks `!isStopped` under the lock before forwarding, suppressing callbacks from stopped registrations.
     - In `stop()` / `deinit`, set `stopped = true` under the lock and dispatch removal of stored registrations on `listenerQueue`.
   - **On `ServiceRestarted` (`@MainActor` hop):**
     1. Emit Sentry breadcrumb `"coreAudio.serviceRestarted"` + re-register `AudioSystemEventReporter` listeners off-main.
     2. Call `audioDeviceList.handleAudioServiceRestarted()` (clears `snapshot = nil` + `availableInputDevices = []`, re-registers `AudioDeviceMonitor` off-main, requests fresh snapshot).
     3. Call `audioCapture.handleAudioServiceRestarted()`:
        - Increments `audioLifecycleGeneration &+= 1` and cancels `warmEngineTeardownTask`.
        - **If `isCapturing`:** Calls `(activeSource as? HALDeviceInputSource)?.handleLiveServiceRestarted()` which runs **`teardownUnit()` BEFORE `onInterrupted?(.engineLost)`** (matching `handleDeviceMayHaveVanished` `:1253-1254` — caches `cachedStopMetadata`, disarms `stallWorkItem`, flips `HALDeviceInputSource.isCapturing = false`, closes `forwarder`, retires `liveResources` so the dead unit can NEVER be kept warm under `.seconds30`, while keeping `AudioCaptureManager.activeSource` **non-nil** so `stopCaptureNow` preserves stop metadata, recovery spool finalization, and partial-audio salvage!).
        - **Else if `startsInFlight == 0`:** Calls `performEngineTeardown()`.
        - **If `startsInFlight > 0`:** Fenced by `audioLifecycleGeneration` + `PreparedCaptureIdentity` above.
     4. Call `meetingCoordinator.handleAudioServiceRestarted()` -> calls `public func handleAudioServiceRestarted()` on active `MeetingRecorder` -> cancels `reopenTask`, stops & clears `openingMicrophone` (covering both `.starting` and active reopen in `.running`), and routes into existing `microphoneLost(reason: "audio_service_restarted", stall: false, generation: generation)`!

5. **`kAudioDevicePropertyIOStoppedAbnormally` registered BEFORE `AudioOutputUnitStart` (`R3-F4`, `R2-F5`, Refuter #5–#6):**
   - Allocate a standalone `private final class HALAbnormalStopLatch: Sendable` (lock-backed `Bool`) stored as a property on `HALUnitResources` (`let abnormalStopLatch = HALAbnormalStopLatch()`).
   - Register `kAudioDevicePropertyIOStoppedAbnormally` (`Global` / `Main`, `listenerQueue`) inside `HALUnitNative.open` **BEFORE `AudioOutputUnitStart(unit)`** (right after `AudioUnitInitialize` `:1917`), storing the exact registration tuple in `resources.addListener(...)`.
   - **Zero retain cycle (`R3-F4`):** Capture **ONLY `let latch = resources.abnormalStopLatch`** (NEVER strongly capture `resources`!) inside the listener block; the block calls `latch.set()` synchronously before invoking `sink.ioStoppedAbnormally(deviceID, generation)`.
   - **Start-before-latch check (`R3-F4`):** After `AudioOutputUnitStart(unit) == noErr`, call **`resources.markStarted()` FIRST** BEFORE checking `if resources.abnormalStopLatch.isSet()` — so if the latch fired during start, `failOpen("HALDeviceInputSource.prepare.io_stopped_abnormally")` retires a `.started` unit and runs `AudioOutputUnitStop` before uninitialize/dispose!
   - **Pre-commit check on `@MainActor`:** In `HALDeviceInputSource.prepare()` before assigning `liveResources`, recheck `guard !opened.resources.abnormalStopLatch.isSet()` — on abort, transition via `lane.transitionOpenToRetire(...)`, call **`finalize?(progress.terminal(failedStep: "HALDeviceInputSource.prepare.io_stopped_abnormally"))`** (`#1714` exactly-once finalization), and throw `AudioError.formatCreationFailed(source: "HALDeviceInputSource.prepare.io_stopped_abnormally")`.
   - **Post-commit handler (`@MainActor handleIOStoppedAbnormally(deviceID:generation:)`):**
     - Guard `generation == liveResources?.generation`.
     - If `isCapturing`: call **`teardownUnit()` BEFORE `onInterrupted?(.engineLost)`** (matching `handleDeviceMayHaveVanished` `:1253-1254`).
     - Else (idle warm): call `rebuild()` immediately on `retireQueue`.

6. **Process-wide quit sequence (`R4-F4`, `R3-F6`, `R2-F6`, `C4`, Refuter #12–#13):**
   Because `audioCaptureManager` is initializer-local in `WisprBootstrapper.swift:359` (not a stored property), retain one narrow quit closure on `WisprBootstrapper`:
   ```swift
   private let stopAudioCaptureForTermination: @MainActor () -> Void
   ```
   bound at `WisprBootstrapper.swift:359` to `{ audioCaptureManager.stopForTermination() }`. Inside `AudioCaptureManager.stopForTermination()` (synchronous, **0 ms native wait**): close admission (`abandonPendingStart()`), cancel `warmEngineTeardownTask`, append any unfed tail and record `.interrupted` through the existing interrupted-spool owner **`retirePredecessorRecoverySpool()`** (`AudioCaptureManager.swift:1692-1708` — NOT `stopRecoverySpooling`, which writes `.cleanFinalized`!) **before** clearing `capturedSamples`, and tear down `activeSource` onto `retireQueue`.

   Exact order inside `WisprBootstrapper.applicationWillTerminate()` (`WisprBootstrapper.swift:4165-4215`), extracted into a testable `TerminationAudioSequence.run(deadline:stopDictation:prepareMeeting:waitLane:)` helper:
   1. `dictationRuntime.otherAudioHold.finishForTermination()`, `dictationRuntime.closeDictationRequests()`.
   2. `let quitDeadline = DispatchTime.now() + 1` (single shared 1-second termination budget).
   3. **`stopAudioCaptureForTermination()`** (synchronous, **0 ms native wait**, preserves unfed spool tail with `.interrupted`).
   4. `callDetection.shutDown()`, `callDetection.discovery.shutDown()`.
   5. **`meetingCoordinator.prepareForTermination(deadline: quitDeadline)`**:
      - `MeetingRecorder.stopForQuit(deadline: quitDeadline)` stops opening + committed microphones (`stopCapture()` with **0 ms native wait**), finishes `echo?.settleAndFlush(...)`, and attempts BOTH `micWriter?.close(until: quitDeadline)` and `callWriter?.close(until: quitDeadline)`.
      - `MeetingCoordinator` then persists the meeting record (`persistBounded`), flushes notes (`documents.flushForQuit`), and saves speaker logs (`saveSpeakersForQuit`) within `quitDeadline`.
   6. **ONE process-wide `AudioUnitLane.shared.retireAndWait(deadline: remainingContinuousDeadline) {}`** with whatever remains of `quitDeadline` — runs **AFTER** durable meeting saves finish, AND runs **even with no active meeting**!
   7. Remove dead `MeetingMicrophoneSource.stopNow(deadline:)` (`MeetingRecorder.swift:30, 853`) per `GR-MIGRATION-COMPLETE`; keep `MeetingRecorderTests.swift:397-421` proving recorder stop + echo + file close, and add a new tagged AppKit suite **`Tests/EnviousWisprTests/App/TerminationAudioOrderTests.swift`** (`.tags(.productOutcome)`) in Chunk 4 proving the production quit sequence preserves the unfed spool tail with `.interrupted`, closes and saves the meeting, then waits on native retirement within the shared deadline — AND proving the shared barrier still runs on quit without an active meeting.

---

### 3.4 Pillar 4 — Telemetry on slow recoveries & admission cap visibility

1. **Carry types (`Sources/EnviousWisprAudio/AudioUnitLane.swift`):**
   - `package enum WedgeReason: Sendable, Equatable { case openQueueWedged, retireCapReached }` (on `Outcome.wedged(WedgeReason)` — distinguishes permanent/in-flight cap-4 refusal at admission even with 0 running retires or quit before recovery!).
   - `package enum OpenOutcome: String, Sendable, Equatable { case opened, failed }`
   - `package struct RecoveryDetail: Sendable, Equatable` (`stopStatus: Int32?`, `uninitializeStatus: Int32?`, `disposeStatus: Int32?`, `skippedDispose: Bool`, `openOutcome: OpenOutcome?`, `openStep: String?`, `openStatus: Int32?`).
   - `ReleaseProgress` stores `step`, `detail`, and `unitDisposed` under its `OSAllocatedUnfairLock`.
   - `AudioUnitLane.open` adds defaulted `recoveryDetail: @escaping @Sendable (Value) -> RecoveryDetail? = { _ in nil }`.
   - `AudioUnitLane.Hooks.operationRecovered` appends `_ detail: RecoveryDetail?`.
2. **Closed vocabularies & emitter (`CoreAudioLaneReporting.swift`, `TelemetryService.swift`):**
   - Remove `"route_resolve"` and `"default_input_uid"` from `AudioUnitLaneReporting.readForOperation` (leaving the exact 6 lane operations: `microphone_start`, `microphone_release`, `running_probe`, `warm_bind_check`, `native_rate`, `device_liveness`).
   - Add `CoreAudioReadTelemetry.OpenOutcome` (`opened`, `failed`) and `CoreAudioReadTelemetry.OpenStep` (`find_component`, `instance_new`, `enable_input`, `disable_output`, `set_device`, `query_native_format`, `native_format`, `converter`, `stream_format`, `set_callback`, `initialize`, `start`, `no_microphone_found`, `io_stopped_abnormally`, `other`).
   - Add optional `recovered`-only parameters to `TelemetryService.coreAudioReadStuck(...)`: `stopOSStatus`, `uninitializeOSStatus`, `disposeOSStatus`, `skippedDispose` (`true` only), `openOutcome`, `openStep`, `openOSStatus`. Omitted on `timed_out` and whenever nil (never zero-filled).
   - **Privacy & population labeling (C6):** Keep all device UIDs strictly out of PostHog `audio.core_audio_read_stuck` (preserving existing authorized Sentry routing in `AudioCaptureFailureExtras`). Label `refused_while_stuck` by version/population in `posthog-events.md` & `telemetry-emitter-registry.txt`; admission-time cap refusals surface uncensored on Sentry `ENVIOUSWISPR-9G` (`capture.error_source = HALDeviceInputSource.prepare.retire_cap_reached`) and PostHog `audio.input_resolution` (`prepare_failed_step`).

---

## 3a. Metric Definition, Baseline & Before/After Comparison Protocol, and Earliest Failure Point

### 3a.1 Locked Production Baseline & Post-Fix Comparison Rules

Source artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md` (locked window `2026-11-20 18:58:00 UTC` – `2026-11-28 20:30:00 UTC`, macOS prod, dev & Android excluded).

**Statistical & slicing rules (C10):**
- **Early directional read:** At baseline rate (`3.43 / 10k` starts), `5,000` starts expects only `~1.7` `ENVIOUSWISPR-9G` notices — treat `7 days / 5,000 starts` as an **early directional read**, NOT proof of zero regressions. Report exact rates, exposure (`starts`, `installs`), and binomial confidence intervals sliced by **OS build × transport × `warm_engine_policy`**, shown both **with and without User A**.
- **Next-press recovery proof:** Require observed `microphone_release` `timed_out` episodes in `<NEXT_RELEASE>` to assess whether the immediately following press succeeded without `lane_wedged` / `mic_not_responding` (also confirming live native overlap in the wild).
- **Latency tail completeness:** Report press-to-first-audio `p99` where observable, AND separately count missing-join and `> 10,000 ms` start attempts (never silently dropped by `0..10000 ms`).
- **Dev payload verification:** Before release, confirm both Dev PostHog and Dev Sentry receive the exact expected schemas (zero UIDs in PostHog, exact `capture.error_source` + breadcrumb keys in Sentry).

#### Primary `#4934` Target Metrics

| Metric (`PROD-BASELINE-SCOREBOARD.md`) | Baseline `v2.6.1` (`29,163` starts) | Baseline `v2.6.2` (`5,826` starts) | Combined Baseline (`34,989` starts) | Post-Fix Evaluation (`<NEXT_RELEASE>`) |
|---|---:|---:|---:|---|
| Sentry `ENVIOUSWISPR-9G` (`audio.microphone_not_responding`) | `10` / `2` inst (`3.43 / 10k`) | `2` / `2` inst (`3.43 / 10k`) | **`12` / `3` inst (`3.43 / 10k`)** | **`0` `lane_wedged`** from stuck release (`<4` cap); **`0` preflight-budget** `prepare.timed_out`; separate `retire_cap_reached` count |
| `dictation.terminal{reason=mic_not_responding}` | `10` / `2` inst (`3.43 / 10k`) | `2` / `2` inst (`3.43 / 10k`) | **`12` / `3` inst (`3.43 / 10k`)** | Drop toward `0` on `built_in` mics (with/without User A & CI) |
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
| `no_audio_captured` (`dictation.terminal` / `10k`) | `2.53 / 10k` | **`2.29 / 10k`** | Must not spike |
| `zero_signal` (`dictation.terminal` / `10k`) | `47.60 / 10k` | **`24.01 / 10k`** | Stay within `~24 / 10k` band |
| `asr_empty_despite_audio` (`dictation.terminal` / `10k`) | `83.56 / 10k` | **`85.46 / 10k`** | Stay `<= 90 / 10k` |
| `audio_interrupted` (`dictation.terminal` / `10k`) | `0.00 / 10k` | **`0.29 / 10k`** | Must not rise |
| `built_in` `start->inv` p50 / p95 / p99 (`ms`) + missing/`>10 s` | — | **`113 / 452 / 645`** (`off`: `159 / 568 / 994`) | No regression > +50 ms p50 / +150 ms p95; track missing/`>10 s` separately |
| `usb` `start->inv` p50 / p95 / p99 (`ms`) | — | **`103 / 504 / 767`** | No regression > +50 ms p50 / +150 ms p95 |
| `bluetooth` `start->inv` p50 / p95 / p99 (`ms`) | — | **`92 / 473 / 873`** | No regression > +50 ms p50 / +150 ms p95 |
| `built_in` `vad_first_chunk` p50 / p95 / p99 (`ms`) | — | **`103.1 / 308.1 / 314.4`** | No regression; add press-to-first-audio p99 where observable |

### 3a.2 Local Before-vs-After Comparison Table (Worktree UAT)

Source artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-152810-4934-baseline-before-a290/baseline-before.md`. Parakeet / `BlackHole 2ch` is compared **like-for-like**; Whisper and physical-mic checks are reported in their own reference rows.

| Check | Baseline (`main` `1dbbdbf51`, `@baseline-runner` #32) | After Fix (this branch) | Pass Criterion |
|---|---|---|---|
| Filtered `scripts/xcode-test.sh` (20+ suites on `enviousm1`) | **191 / 191 `@Test` funcs (`218` cases) PASS in `8.171s`** | All existing + new suites pass | 0 failures, 0 timeouts |
| Like-for-like healthy (`enviousm6`, `BlackHole 2ch`, Parakeet, `seconds30`, 3 takes + idle teardown) | **3/3 `completed`**, cold `PTT=42ms` (`prepare=28ms`), warm `PTT=15ms`, `Pipeline=0.119–0.159s`, idle teardown `26ms`, 0 `read_stuck` | 3/3 `completed`, pasted text verified in destination app, 0 `read_stuck` | Parity (no regression > +25 ms) |
| Like-for-like healthy (`enviousm6`, `BlackHole 2ch`, Parakeet, `off`, 3 back-to-back takes) | **3/3 `completed`**, cold `PTT=46–50ms` (`prepare=30–34ms`), `Pipeline=0.114–0.136s`, stop-to-retire `20–23ms`, 0 `read_stuck` | 3/3 `completed`, pasted text verified in destination app, 0 `read_stuck` | Parity (healthy teardowns `<= 1.0 s` stay sequential) |
| Separate references: Whisper (`seconds30` + `off`) & physical built-in mic (`seconds30` ref: cold `77–92ms`, warm `7–20ms`, 6/6) | Physical built-in ref 6/6; Whisper separate ref | Whisper + physical mic complete cleanly, pasted text verified | 0 errors, clean transcripts |
| Fault Pass A (`EW_FAULT_INJECTION=1`, `off`, `force_core_audio_stall(10,unit:retire)`, press at **`+0.2 s`**) | *(New grace-window pass)* | Take 2 opens after `<= 1.0 s` grace, records, pastes expected text in destination app (proves queue isolation) | Take 2 completes & pastes |
| Fault Pass B (`EW_FAULT_INJECTION=1`, `off`, fresh `force_core_audio_stall(10,unit:retire)`, press at **`+6.51 s`** — apples-to-apples!) | **REFUSED at `+6.51s`** — `activeDriver = {state: "error", reason: "mic_not_responding"}`, 0 capture | Take 2 opens with **0 ms grace wait**, records, pastes expected text in destination app; `read_stuck` `timed_out` (`release_step=not_started`, pre-native injector) & `recovered` (`refused_while_stuck=0`, `stop_os_status=0`) verified in Dev PostHog + Sentry | **0 refusals**, Take 2 completes & pastes |
| Fault Pass C (Cocoa quit during fresh `force_core_audio_stall(10,unit:retire)`) | Normal quit: clean exit, 0 crashes | Bounded exit within quit deadline, **0 crashes**, next launch dictates cleanly | Clean exit & next-launch recovery |

### 3a.3 Earliest Failure Point

1. **Build-time (Layer 2):** Swift 6 strict concurrency (`Sendable`), `package` vs `public` visibility (`DeviceSnapshotState`, `ResolvedRouteTransports.derive`, `MeetingRecorder.handleAudioServiceRestarted`), `AudioCaptureInterface` & `MeetingRecording` conformance, exhaustive `CoreAudioReadTelemetry` switches.
2. **Local test-time (Layer 3):** Deterministic `ManualTimers`/`ManualClock` tests + parent-red proofs in each chunk catch probe-vs-dispose UAF, 4th-open off-by-one, queued cancellation slot leaks, quit cutoff races, snapshot refresh stranding, sleep/lock during open, meeting quit ordering, schema drift, and capture-path `@MainActor` HAL calls in seconds.
3. **Local Live UAT (Layer 3.5):** Separate `+0.2 s`, `+6.51 s`, and quit-during-stall passes + Dev PostHog/Sentry payload checks verify real behavior before push.

---

## 3b. Ownership justification

- **Owners touched (existing classes only; zero new coordinators/managers; zero `AppState` additions):**
  1. `AudioUnitLane` (`AudioUnitLane.swift`): owns `queue` + `retireQueue`, explicit retire state machine, single-token capacity, 1.0 s grace window, and cutoff quit barrier.
  2. `HALUnitResources` & `HALDeviceInputSource` (`HALDeviceInputSource.swift`): own `probeGate`, per-unit `HALCaptureLivenessFlag`, empirical stop-timeout bypass, listener order, and pre-start `IOStoppedAbnormally` with atomic latch.
  3. `AudioDeviceSnapshot` / `AudioDeviceMonitor` (`AudioDeviceManager.swift`) & `AudioDeviceList` (`AudioDeviceList.swift`): own cached HAL device facts, refresh generation, freshness state, and lock-guarded off-main monitor re-registration.
  4. `AudioCaptureManager` (`AudioCaptureManager.swift`) & `MeetingRecorder` (`MeetingRecorder.swift`): consume snapshot state / lifecycle-generation fencing and route restart/sleep/wake/quit through existing interruption & file-close authorities.
  5. `WisprBootstrapper`, `AppLifecycleCoordinator`, `AudioSystemEventReporter`, `MeetingCoordinator` (`EnviousWisprAppKit`): thin OS-notification, HAL-system-object, and process-wide quit orchestration.

### Active-epic cross-check

1. **Parent epic file path:** `docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md` (alongside `#317` user-visible bugs).
2. **Direction signal for the proposed owners:** Epic `#319` (`§0.3`, Phase E `#502` / Phase F `#503` / PR-B.4 `#763`) actively shrinks central state bags (`AppState`) by keeping audio/lifecycle responsibilities inside domain modules (`EnviousWisprAudio`) and thin composition-root forwarders (`AppLifecycleCoordinator`, `AudioSystemEventReporter`).
3. **Consistency with that direction:** Aligned — `AppState` gains zero properties, `EnviousWisprAudio` stays AppKit-free and telemetry-free, and capture/failure-reporting HAL reads consolidate onto `AudioDeviceSnapshot`.

---

## 3c. Single-authority check

1. **Cached system-default input UID & route/output transport facts:** Previously scattered across 6 capture/pipeline sites (`AudioCaptureManager.swift:1291`, `HALDeviceInputSource.swift:857`, `ResolvedRouteTransports.swift:65-69`, `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`). Consolidated onto existing `AudioDeviceSnapshot` / `AudioDeviceList` (`CoreAudioQueryLane`), with generation/freshness fencing and drift guards (`AudioUnitLaneCallSiteTests` + `PipelineMainActorHALCallSiteTests`).
2. **Per-press microphone budget:** Consolidated into one `MicrophoneStartBudget.PressBudget` reference across PTT + Toggle + rebuild (with `init(exactDeadline:)` adapters for legacy `Instant` callers).
3. **Same-handle AUHAL safety, capacity & quit cutoff:** Consolidated in `HALUnitResources` (`probeGate` + `retire`) and `AudioUnitLane` (explicit retire state machine + single-token slot + cutoff `QuitBarrier`), with one process-wide quit barrier in `WisprBootstrapper.applicationWillTerminate()`.
4. **Reason-to-change guardrail:** `CoreAudioQueryLane` (cached idle snapshots) and `AudioUnitLane` (`open`/`probe` vs decoupled `retireQueue`) stay separate because their latency and failure domains differ; dictation and meetings keep their own existing interruption paths.

§3c-answer: partial-consolidation via AudioDeviceSnapshot, MicrophoneStartBudget.PressBudget, HALUnitResources and AudioUnitLane

---

## 4. Contract deltas

1. **`AudioUnitLane` (`AudioUnitLane.swift`):**
   - **Changed:** Internal serial `retireQueue`; explicit retire phases (`deferred`/`queued`/`running`/`finished`); `retireGraceWindow = .seconds(1)`; `maxUnretiredUnits = 4` across all unit states (tokenless test jobs nonallocating / 0 slots); `UnitSlotToken`, lane-owned `OpenLease` (combining handoff claim + lease transfer via `stageOpenedUnit` / `commitOpenLease` / `confirmNoAllocation` / `transitionOpenToRetire`, deleting split `HALUnitNative.Handoff`); `WedgeReason` (`.openQueueWedged`, `.retireCapReached`); `OpenOutcome`, `RecoveryDetail`; `ReleaseProgress.recordResult`/`unitDisposed`; cutoff-based `QuitBarrier` in `retireAndWait` (tracking opens, in-transit leases, and retires); 7-arg `Hooks.operationRecovered`.
   - **Semantics:** Fault isolation (stuck `retire` is a release **Failure**, NOT an `openQueue` wedge until cap 4). Cap-4 refusal is a hard admission **Failure** (`retire_cap_reached`).
   - **Invariants:** Zero lock re-entrancy; zero callbacks/signals under `state` lock; `isIdle` / `whenAvailable` / `drainForTesting()` holds **iff `outstanding.isEmpty && inTransitLeases.isEmpty && retireOutstanding.isEmpty`**; every worker finish or pre-native withdrawal removes its ID from `remainingOpens` (publishing staged-lease or retirement successors under the same lock first), and commit / confirmed no allocation / retirement completion each re-evaluate both cutoff barriers and idle waiters outside the lock.
   - **Legacy data compatibility:** Not persisted.

2. **`HALUnitResources` (`HALDeviceInputSource.swift`):**
   - **Changed:** `probeGate` (`withNativeUnitForProbe` / `claimRetirement`); standalone `HALAbnormalStopLatch` (listener registered BEFORE `AudioOutputUnitStart`, capturing latch without retaining `HALUnitResources`); `resources.markStarted()` before inspecting latch; carried `UnitSlotToken`; empirical stop-return bypass (`60` / `0x10004003` only); `removeListener` moved after `stop`/`uninitialize`/`dispose`; `RetirementReport.skippedDispose: Bool`.
   - **Semantics:** **Bypass** of stacked `Uninitialize`/`Dispose` ONLY for empirical StopIO timeout return codes; exact-tuple listener removal still runs; storage freed iff `(stopStatus ?? noErr) == noErr && disposeStatus == noErr`.
   - **Legacy data compatibility:** Not persisted.

3. **`MicrophoneStartBudget.PressBudget` (`AudioCaptureInterface.swift`, `PipelineVocabulary.swift`):**
   - **Changed:** `@MainActor` reference type with immutable `pressOrigin`, `originDeadline`, mutable `deadline`, and `init(exactDeadline:)`; carried on `PipelineEvent.preWarm` and `.toggleRecording`; legacy `Instant`-based kernel start & prewarm overloads retained.
   - **Semantics:** Single shared start budget excluding non-mic preflight waits without weakening abandonment refusal.
   - **Legacy data compatibility:** Not persisted.

4. **`AudioDeviceSnapshot` / `DeviceSnapshotState` / `AudioDeviceList` / `AudioDeviceMonitor`:**
   - **Changed:** Added `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, `OutputBluetoothState`, `SnapshotFreshness`, `DeviceSnapshotState` (explicit `package init`), `AudioDeviceList` non-coalescing `refreshGeneration` + `.superseded` `ReadResult` + `handleAudioServiceRestarted()` + `reconcileAfterSystemWake()`, lock-guarded off-main `AudioDeviceMonitor.reRegisterListeners()`.
   - **Semantics:** Cached **Fallback** observation (`.current` required for route BT & diagnostic UID; `.stale` kept for UI display only).
   - **Legacy data compatibility:** Not persisted.

5. **`AudioCaptureInterface`, `MeetingRecording` & `MeetingRecorder`:**
   - **Changed:** Defaulted `cachedSystemDefaultInputDeviceUID`, `tearDownWarmEngineForSystemSleep()`, `reconcileAfterSystemWake()`, `handleAudioServiceRestarted()`, `stopForTermination()` on `AudioCaptureInterface`; defaulted `handleAudioServiceRestarted()` on `MeetingRecording` + `public func handleAudioServiceRestarted()` on `MeetingRecorder`; removed dead `MeetingMicrophoneSource.stopNow(deadline:)`.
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
| Conditions already present **before entry into the first state** | (1) `AudioDeviceList` `freshness == .missing` at cold launch / Onboarding Practice (`AudioDeviceList.swift:16`, `WisprBootstrapper.swift:1573-1595`): `CaptureRouteResolver` treats output BT as `.unknown` (capture still opens `.halDeviceInput`), `cachedSystemDefaultInputDeviceUID == nil`. (2) Pre-existing 3 permanent zombies + 4th open: `usedSlots = 3 < 4` admits 4th open and worker validates existing `OpenLease` reservation (succeeds!); 5th allocation refuses `.retireCapReached`. (3) Start already abandoned before `AudioCaptureManager` (`AudioCaptureManager.swift:272`): `PressBudget.excludePreflight` checks `originDeadline` and refuses shift. |
| Live / new item — reachable in production? | All production paths wired in `WisprBootstrapper.swift`, `AppLifecycleCoordinator.swift`, `AudioSystemEventReporter.swift`, `MeetingCoordinator.swift`, `HALUnitNative.open`. `force_core_audio_stall` stays `#if DEBUG`. |
| Saved / reloaded item | None persisted on disk (in-memory process-lifetime state only; `warmEnginePolicy` unchanged). |
| Retry or re-run (sequential) | (1) Format-stabilization rebuild (`RecordingSessionKernel.swift:1813`) spends the same `PressBudget.deadline`. (2) Meeting mic reopen (`MeetingRecorder.swift:648`) mints a fresh budget per reopen. (3) Take N+1 after Take N stuck retire gets fresh per-unit `HALCaptureLivenessFlag` and `HALUnitResources.probeGate`. |
| Background / async completion arriving **after** the state moved | (1) Superseded `AudioDeviceList` refresh (`AudioDeviceList.swift:95`): always clears `inFlight` & services `pendingRefresh`, suppresses `apply` & `.applied` only; any device-change refresh (including from idle) marks routing facts `.stale` immediately while retaining display data. (2) Late `open` after abandon/deadline (`AudioUnitLane.swift:448`): atomic lane-owned `OpenLease` (`transitionOpenToRetire` / `confirmNoAllocation`) publishes single tracked retire into `retireOutstanding` & `QuitBarrier` before open/in-transit lease clears; an empty handoff alone never proves no allocation. (3) Early `IOStoppedAbnormally` before `prepare()` commit: latched atomically (registered BEFORE `AudioOutputUnitStart`), aborts open/commit and calls `#1714` `finalize?`. (4) Late retiring consumer draining ring (`HALDeviceInputSource.swift:269`): blocked by `!stopped.isSet()` AND isolated on old unit's `HALCaptureLivenessFlag`. (5) In-flight `resolveSource`/`preWarm`/`startEnginePhase`/`beginCapturePhase` await completing after sleep/lock/wake/`ServiceRestarted` or superseding request: fenced by full `(requestID, captureSessionID, lifecycleGeneration, unitGeneration)` ownership for BOTH activation and stale cleanup (if adopted by a newer request — even reusing the same warm unit — old continuation exits without retiring). |
| Every **user command** during **each** in-flight state | (1) PTT release / Cancel during `isSelectedModelInstalled`, `warmUpFromCache`, or `makeSessionConfig`: existing guards (`RecordingStarter.swift:489, 610, 829, 872`, `RecordingSessionKernel.swift:1570`) fire BEFORE `excludePreflight`. (2) Release / Cancel during queued open or 1.0 s grace: `terminate(job)` releases slot immediately if `phase == .queued`, signals `graceWake` outside lock, runs 0 native work. (3) Quick PTT release in Onboarding Practice: abandons cleanly with no stuck overlay or leaked unit. |
| Every **lifecycle / preemption event** without user command | (1) App quit (`WisprBootstrapper.swift:4165`): `closeDictationRequests()` + `audioCaptureManager.stopForTermination()` (appending unfed spool tail & recording `.interrupted` via `retirePredecessorRecoverySpool()`, 0 ms wait) -> `meetingCoordinator.prepareForTermination(deadline:)` (stops meeting mics with 0 ms wait -> echo settle -> close BOTH files -> durable record/notes/speaker log) -> ONE process-wide cutoff `AudioUnitLane.shared.retireAndWait(deadline:)` with remaining budget (runs even with no meeting). (2) Sleep / display-only sleep / screen lock: increments `audioLifecycleGeneration` (latching invalidation for pending opens even with no wake) and retires idle warm capture only; live capture is NOT interrupted for sleep/lock alone. (3) Wake: reconciles snapshot + warm unit generation. (4) `ServiceRestarted`: lock-guarded off-main listener re-registration (`AudioSystemEventReporter` + `AudioDeviceMonitor`), clears snapshot + `availableInputDevices`, fences pending work, live dictation runs `teardownUnit()` -> `onInterrupted?(.engineLost)` (keeping `activeSource` for salvage/spool while preventing warm reuse), active meeting cancels `openingMicrophone`/`reopenTask` -> `microphoneLost`. (5) `IOStoppedAbnormally`: pre-start registration + pre-commit latch; idle `rebuild()`; live `teardownUnit()` -> `onInterrupted?(.engineLost)`. |
| Every **async completion** absent, duplicate, late, or superseded | (1) `AudioOutputUnitStop` never returns before quit: bounded by quit deadline; storage retained. (2) Duplicate `retire()` (`:2217`): returns cached `report`. (3) Same-unit `running_probe` vs `retire`: `probeGate` defers retire until active probe exits; deferred retire tracked in `retireOutstanding` + `QuitBarrier`. (4) `abandonPendingAttempt()` vs `disposeLate`: both pass the same lane-owned `OpenLease` into ONE atomic `transitionOpenToRetire` under `state.withLock` (both orders safe; empty handoff never proves no allocation). (5) `deinit` vs off-main `reRegisterListeners()`: serialized on `listenerQueue` + lock-guarded `stopped: Bool`. |
| User command **after** completion | Switching `warmEnginePolicy` to `.off` retires idle unit on `retireQueue`; persistent cap-4 error directs support/user to quit & reopen EnviousWispr. |

### Closed-set async edge-case enumeration (`async-edge-case-enumeration`)

| Event class | `open` queued / in 1.0 s grace | `open` / `running_probe` on `queue` | `retire` (`deferred -> queued -> running`) | Preflight awaits (`PressBudget`) |
|---|---|---|---|---|
| **Interrupted** (cancel/abandon/quit) | `terminate(job)` releases slot if `.queued`, fires `graceWake` outside lock; `QuitBarrier` tracks cutoff | Both `abandonPendingAttempt` & `disposeLate` call atomic lane-owned `transitionOpenToRetire(lease:)` (combining handoff claim + retire registration + `QuitBarrier` inheritance; empty handoff stays tracked until `confirmNoAllocation`) | `QuitBarrier` waits for deferred + queued + running retires & in-transit leases under remaining quit budget AFTER `.interrupted` spool tail + meeting durable saves | Existing guards bail before shift; `originDeadline` blocks shift |
| **Deleted** (USB hot-unplug / Continuity vanish) | Grace finishes/expires -> opens current live device | `failedOpenError` transfers `UnitSlotToken` 1-for-1 via `transitionOpenToRetire` (zero double-decrement) | Non-timeout error (`!dev`/`!obj`/`-50`) still runs `Uninitialize`+`Dispose`; slot freed if `dispose == noErr` | Next `prepare()` resolves fresh device list |
| **Mutated** (settings / mic / warm policy / display sleep) | `resolveSource` snapshotted `preferred` + `channelMap`; display sleep bumps `audioLifecycleGeneration` | Full `(requestID, captureSessionID, lifecycleGeneration, unitGeneration)` tuple captured before prewarm stabilization & `startCapture()` and revalidated for BOTH activation and stale cleanup (newer request adopting same warm unit is never retired) | New take opens against new settings on `queue` | `reconcileSelectedBackendIfNeeded()` re-runs after `isSelectedModelInstalled` |
| **Concurrent** (2nd press / meeting reopen / probe+retire / burst refresh) | Strict 4-slot ceiling across all unit states (4th reservation executes; 5th `.retireCapReached`; tokenless test jobs = 0 slots); duplicate attempt changes 0 counts | `HALUnitResources.probeGate` prevents probe racing dispose on same handle | Serial `retireQueue`; head age `>= 1.0 s` gives 0 ms grace wait; `AudioDeviceList` marks `.stale` immediately on any device-change refresh (incl. from idle) while retaining display data (`burstCoalesces`) | `beginMinting()` / `active.state.isActive` serializes starts |
| **Nil** (`snapshot == nil`, no unit allocated, `context == nil`) | `retireRunningStartedAt ?? oldestRegisteredAt` | `confirmNoAllocation(lease)` releases open slot once and creates 0 retire jobs (an empty handoff alone never proves no allocation) | `context == nil` skips storage release cleanly | `cachedSystemDefaultInputDeviceUID` returns `nil` (omitted) |
| **Stale** (old generation / superseded refresh / `ServiceRestarted`) | Rechecks caller/deadline after grace | Pre-start `HALAbnormalStopLatch` (after `markStarted()`) aborts open/commit with `#1714` `finalize?`; full `PreparedCaptureIdentity` ownership fence exits without retiring if adopted by a newer request | Old listeners dropped by `generation`; old `HALCaptureLivenessFlag` isolated per unit; superseded `AudioDeviceList` read still clears `inFlight` & services `pendingRefresh` | `isCurrent(sid)` after `warmUpFromCache`; `endedDuringStartUp` after preflight |

**Pre-terminal ordering:** `context?.stopped.set()` precedes all native teardown; `probeGate.retireClaimed = true` precedes any native `stop`/`dispose`; `AudioOutputUnitStop` precedes `Uninitialize`/`Dispose`/`listenerRemoval`/`storageReleased`; late retire publishes into `retireOutstanding` & active `QuitBarrier`s BEFORE open leaves `outstanding`; live `ServiceRestarted`/`IOStoppedAbnormally` runs `teardownUnit()` BEFORE `onInterrupted?(.engineLost)` (while keeping `AudioCaptureManager.activeSource` non-nil for stop metadata/spool/salvage); `applicationWillTerminate()` runs dictation stop + meeting echo/file close + meeting durable saves BEFORE the single process-wide `AudioUnitLane.shared.retireAndWait(deadline:)`.

---

## 6. Downstream consumer matrix

| Contract delta | Consumer | Current behavior | Required behavior | Code change? | Verified by |
|---|---|---|---|---|---|
| `AudioDeviceSnapshot`, `DeviceSnapshotState` (explicit `package init`), `AudioDeviceList` (`refreshGeneration`, `.superseded`, `handleAudioServiceRestarted`, `reconcileAfterSystemWake`), lock-guarded `AudioDeviceMonitor` | `AudioDeviceList`, `AudioCaptureManager`, `AudioSystemEventReporter`, `AudioDeviceSnapshotReaderTests`, `AudioDeviceListSnapshotTests` | Single-shot listener on `nil` queue; no generation guard; direct `PropertyReads` & `AudioDeviceSnapshot` test inits | Lock-guarded off-main re-registration; always clear `inFlight`/service `pendingRefresh`; non-coalescing generation; defaulted new params + test coverage | Yes (Chunk 1) | `AudioDeviceSnapshotReaderTests`, `AudioDeviceListSnapshotTests` |
| `AudioUnitLane` (`retireQueue`, explicit retire phases, single-token cap, cutoff `QuitBarrier`, `WedgeReason`, 7-arg hook), `HALUnitResources` (`probeGate`, pre-start `IOStoppedAbnormally` + latch, empirical stop-timeout bypass, listener reorder) | `HALDeviceInputSource`, `CoreAudioLaneReporting`, `TelemetryService`, `AudioUnitLaneTests`, `StuckReleaseStepTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests` | Single queue, 6-arg hook, single-queue ordering assertions (`AudioUnitLaneTests.swift:205-232, 329-341, 374-380`), sync `failedOpenError` test | Atomic cutover in Chunk 2: probe-safe retire, 4th-open & cap-4 `retire_cap_reached`, cutoff quit barrier, 7-arg hook, updated ordering tests, preserved sync `failedOpenError` default | Yes (Chunk 2) | `AudioUnitLaneTests`, `StuckReleaseStepTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `CoreAudioReadTelemetryTests` |
| Remove `route_resolve` & `default_input_uid`; pure snapshot `CaptureRouteResolver` & `package` `ResolvedRouteTransports.derive` | `CoreAudioLaneReporting.readForOperation`, `CoreAudioReadTelemetryTests` (`:146 >= 8`), `CrashQualificationEndpointTests`, `AudioUnitLaneCallSiteTests`, `AudioCaptureManagerResolutionTests`, `AudioCaptureManagerStopFenceTests`, `InputChannelReuseTests`, `AutoInputDeviceAuthorityFreezeTests` | 8-entry map (`>= 8` & exact set equality); `route_resolve` valid in `CrashQualificationEndpointTests`; syntax guard flags `routeResolver.resolve`, omits `defaultOutputDeviceID`/`allInputDevices`/`transportLabel`, lacks `transitionOpenToRetire`; `StopFence`/`ChannelReuse` call `installRouteResolverForTesting` | Exact 6-entry map (`>= 6`); move `route_resolve` & `default_input_uid` to `badStallCommandsArmNothing`; update syntax guard (`laneEntryPoints` incl. `transitionOpenToRetire`, `isHardwareCall`, live exemptions), `StopFence`/`ChannelReuse` fixtures, and freeze allowlist atomically in Chunk 2 | Yes (Chunk 2) | `CoreAudioReadTelemetryTests`, `CrashQualificationEndpointTests`, `AudioUnitLaneCallSiteTests`, `AudioCaptureManagerResolutionTests`, `AudioCaptureManagerStopFenceTests`, `InputChannelReuseTests`, `AutoInputDeviceAuthorityFreezeTests` |
| `PressBudget` (with `init(exactDeadline:)`) + capture-path pipeline `@MainActor` HAL removal | `PipelineVocabulary`, `KernelDictationDriver`, `RecordingStarter`, `RecordingSessionKernel`, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingStarterStartPathTests` (`:1770-1788` & `:1790-1818`), `KernelMicrophoneStartBudgetTests`, `AudioCaptureFailureExtrasTests`, new `PipelineMainActorHALCallSiteTests` | Value-type deadline loses PTT `warmUpFromCache` shift; `pressSharesOneDeadline` asserts exact equality across `makeSessionConfig`; 4 pipeline `@MainActor` `defaultInputDeviceUID()` calls | One `PressBudget` carried end-to-end; preserve legacy `Instant` kernel entries; update BOTH `RecordingStarterStartPathTests` tests; replace all 4 pipeline `defaultInputDeviceUID()` calls; guard with tagged `PipelineMainActorHALCallSiteTests` | Yes (Chunk 3) | `AudioCaptureFailureExtrasTests`, `KernelMicrophoneStartBudgetTests`, `RecordingStarterStartPathTests`, `KernelLifecycleTelemetrySinkTests`, `PipelineMainActorHALCallSiteTests` |
| `AudioCaptureInterface` defaulted additions | `FakeAudioCapture.swift` (`criticalTestSources`) + 8 other test conformers | Conform to `AudioCaptureInterface` | Compile unchanged via `extension AudioCaptureInterface` defaults (**0 edits in `FakeAudioCapture.swift`**) | No | Full test bundle + critical scheme |
| Process-wide quit ordering, sleep/lock/wake, lock-guarded off-main `ServiceRestarted` fan-out (`AudioDeviceList` + dictation + meetings) | `WisprBootstrapper`, `AppLifecycleCoordinator`, `AudioSystemEventReporter`, `MeetingCoordinator`, `MeetingRecorder`, `MeetingRecorderTests` (`:397-421`), `AudioEventRouterTests`, new `TerminationAudioOrderTests` | Dictation AUHAL unstopped (`audioCaptureManager` is init-local); `MeetingRecorder.stopForQuit` waited for native retire before echo/files/durable saves; `AudioSystemEventReporter` registered once on `nil` queue | Retain `stopAudioCaptureForTermination` at bootstrap (`:359`, appending unfed spool tail & marking `.interrupted` via `retirePredecessorRecoverySpool()` `:1692-1708` before clearing samples) -> `meetingCoordinator.prepareForTermination` (echo/file close + durable saves) -> ONE process-wide `retireAndWait` in `WisprBootstrapper` (even with no meeting); remove dead `stopNow(deadline:)`; `public` `MeetingRecorder.handleAudioServiceRestarted()` cancels `openingMicrophone`/`reopenTask` -> `microphoneLost`; `MeetingRecorderTests` + AppKit `TerminationAudioOrderTests` | Yes (Chunk 4) | `MeetingRecorderTests`, `TerminationAudioOrderTests`, `AudioEventRouterTests`, `LaunchSequencerTests` |
| `TestInventoryFreezeTests` & `scripts/telemetry-emitter-registry.txt` & `.claude/knowledge/posthog-events.md` | Grandfathered suites in `scripts/test-inventory-baseline.txt`; PostHog/Sentry consumers | Grandfathered suites untagged; 6 existing telemetry keys | Keep grandfathered suites untagged (tag only new `PipelineMainActorHALCallSiteTests` with `.tags(.driftGuard)`); update registry row 31 & local `posthog-events.md` row 13; confirm Dev PostHog + Sentry payloads | Yes (Chunk 5) | `TestInventoryFreezeTests`, `CoreAudioReadTelemetryTests`, `check-dependency-direction.sh` |

---

## 7. Failure-mode × caller table

| Failure mode | Origin | Caller | Expected UX | Expected persisted state | Expected metadata stamp | Expected retry |
|---|---|---|---|---|---|---|
| `AudioOutputUnitStop` hangs 15 s (`usedSlots < 4`) | `HALUnitResources.retire` on `retireQueue` | Background teardown | Below capacity, a slow retire alone does not refuse a fresh open (`<= 1.0 s` grace, 0 ms once head age `>= 1.0 s`). Actual audio delivery during a native stall remains subject to transport and OS behavior; report only observed outcomes | None | `audio.core_audio_read_stuck` `timed_out` (`release_step=stop`) at 5 s; `recovered` at 15 s with `refused_while_stuck=0`, `stop_os_status`, `skipped_dispose` | Automatic |
| `AudioOutputUnitStop` returns empirical match `60` (`ETIMEDOUT`) or `0x10004003` (`MACH_RCV_TIMED_OUT`) | `HALUnitResources.retire` | `retireQueue` | None; callback storage retained safely until exit; exact-tuple listener removal still attempted | None | `stop_os_status=60` (or `268451843`), `skipped_dispose=true`, `uninitialize_os_status`/`dispose_os_status` omitted; permanent slot charge (+1) | Allowed up to cap 4 (4th open succeeds!) |
| `usedSlots >= 4` (allocating + in-transit + committed + retiring + permanent ceiling, including with 0 running retires) | `AudioUnitLane.open` admission | `HALDeviceInputSource.prepare` -> `RecordingStarter` / `RecordingSessionKernel` / `MeetingRecorder` | Existing `TerminalNoticeReason.micNotResponding` notice (support guidance: quit & reopen EnviousWispr) | None | Distinct `AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.retire_cap_reached")` on Sentry `ENVIOUSWISPR-9G` + `audio.input_resolution` `prepare_failed_step` (uncensored by quit!); `refused_while_stuck += 1` if retire stuck | User quits & reopens app |
| `openQueue` wedged (`microphone_start` or probe `> limit`) | `AudioUnitLane` | `HALDeviceInputSource.prepare` | Existing `micNotResponding` notice | None | `AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.lane_wedged")`; recovery emits `open_outcome`, `open_step`, `open_os_status` | Automatic on `openQueue` recovery |
| Preflight await (`isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig`) takes 2-4 s | `RecordingStarter` / `RecordingSessionKernel` | Dictation start (PTT & Toggle) | Starts normally with full 5 s mic budget | Normal take | None | N/A |
| `AudioDeviceSnapshot` `.missing` or `.stale` (cold launch, Onboarding Practice, wake, or stuck `CoreAudioQueryLane`) | `AudioDeviceList.snapshotState` | `AudioCaptureManager`, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel` | Dictation starts normally (zero MainActor block; live `InputDeviceResolver` stays authoritative) | Normal take | Output BT = `.unknown` (distinct from known non-BT); `input_device_uid_system_default` omitted (`nil`); stale `availableInputDevices` retained for UI display only | Refreshes asynchronously |
| `kAudioHardwarePropertyServiceRestarted` | `AudioSystemEventReporter` | `AudioDeviceList`, `AudioCaptureManager`, `MeetingCoordinator` / `MeetingRecorder` | Idle: silent warm teardown & snapshot clear. Live dictation: single `.engineLost` via `teardownUnit()` -> `onInterrupted?` preserving stop metadata/spool/salvage. Live meeting: cancels `openingMicrophone`/`reopenTask` -> `microphoneLost` reopen | Live dictation: salvage/interrupted terminal. Live meeting: continuous file with gap | Sentry breadcrumb `coreAudio.serviceRestarted`; lock-guarded off-main listener re-registration with checked status | Next press opens fresh unit; meeting reopens automatically |
| `kAudioDevicePropertyIOStoppedAbnormally` (pre-commit vs live vs idle) | `HALUnitNative` listener (registered BEFORE `AudioOutputUnitStart`) | `HALDeviceInputSource` | Pre-commit: latched, aborts open/commit cleanly with `#1714` `finalize?`. Idle: silent `rebuild()`. Live: `teardownUnit()` -> single `.engineLost` preserving salvage/spool | Live: salvage/interrupted terminal | `btRouteLog` + `#1714` `io_stopped_abnormally` / `.engineLost` | Next press opens fresh unit |
| System sleep / display-only sleep / screen lock vs wake | `AppLifecycleCoordinator` | `AudioCaptureManager`, `AudioDeviceList` | Silent (idle warm teardown + pending-work invalidation latch; live capture NOT interrupted for sleep/lock alone; wake reconciles snapshot + generation) | None | `btRouteLog` | Next press after wake opens fresh unit |
| App quit during active meeting or unrelated stuck retire | `WisprBootstrapper.applicationWillTerminate()` | `AudioCaptureManager`, `MeetingCoordinator`, `MeetingRecorder`, `AudioUnitLane` | Bounded clean exit; dictation & meeting stopped, meeting echo + files + record + notes + speaker log persisted BEFORE shared `retireAndWait` | Complete meeting audio files, record, notes, speaker log | Normal `StopReport` | Next launch clean |

---

## 8. Caller-visible signals audit

| Signal | Producer / write | Consumers (§6 rows) | Meanings to distinguish | Falsifying case + `file:line` |
|---|---|---|---|---|
| Snapshot / last-known value | `AudioDeviceList.snapshotState` (`AudioDeviceList.swift:16`) | `CaptureRouteResolver`, `ResolvedRouteTransports`, `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`, `HALDeviceInputSource.swift:857` | `.current` (used for route BT & diagnostic UID) vs `.stale` (UI display only) vs `.missing`; `.unknown` vs known `.nonBluetooth` | Device-change refresh starting from idle (`!inFlight`) immediately marks cached facts `.stale` while retaining display data (`AudioDeviceList.swift:84-95`); superseded refresh still clears `inFlight` & services `pendingRefresh` (`:95-128`); `ServiceRestarted` clears `snapshot = nil` + `availableInputDevices = []` (`freshness = .missing`). |
| Identity-bearing field | `HALUnitResources.generation` (`HALDeviceInputSource.swift:2031`), immutable `PreparedCaptureIdentity` tuple (`requestID, captureSessionID, lifecycleGeneration, unitGeneration`), `PressBudget.pressOrigin`, `AudioDeviceList.refreshGeneration` | Listener handlers, open/warm/capture fences, abandonment checks, snapshot publish | Current live identity vs stale pre-sleep/pre-restart/overwritten attempt; immutable press identity vs shifted deadline | Newer request reusing the SAME warm `unitGeneration` (`AudioCaptureManager.swift:1397-1403`) overwrites `preparedCaptureIdentity`, so stale continuation fails the exact-tuple check AND exits WITHOUT retiring the adopted unit; prewarm captures ownership locally before stabilization; `PressBudget` abandonment uses immutable `originDeadline` (`AudioCaptureManager.swift:272`). |
| Null / unknown / zero / rounded value | `TelemetryService.coreAudioReadStuck` (`TelemetryService.swift:792`) | PostHog, Sentry breadcrumbs, `CoreAudioReadTelemetryTests` | `0` (`noErr`) vs `nil` (step skipped / never ran) | Skipped `dispose` MUST omit `dispose_os_status` (never `0`) and set `skipped_dispose = true`; `timed_out` MUST omit all recovery-only keys (`CoreAudioReadTelemetryTests.swift:150`). |
| Boolean lifecycle marker | Per-unit `HALCaptureLivenessFlag`, `HALStoppedFlag`, standalone `HALAbnormalStopLatch`, `probeGate.retireClaimed`, `OpenLease` one-shot state, `AudioUnitLane.isWedged` | `drainAndForward` (`HALDeviceInputSource.swift:270`), `prepare()` (`:1365`), `isRunningOnLane` (`:429`), `AudioUnitLane` | Active unit vs retiring unit; held `UnitSlotToken` vs transitioned/released; open-queue wedge/cap vs retire-queue busy | Old retiring consumer must NOT mark new unit live (`:270`); `HALAbnormalStopLatch` captured separately avoids retain cycle and runs `markStarted()` before checking latch; 4th reservation executes while 5th returns `.retireCapReached`. |
| Pipeline state used as UI-ready | `AudioCaptureManager.isCapturing`, `startsInFlight` (`AudioCaptureManager.swift:281`), `activeSource` (`:647-659`), `HALDeviceInputSource.isCapturing` & `liveResources` (`:1402-1435`) | `tearDownWarmEngineForSystemSleep`, `handleAudioServiceRestarted`, `handleIOStoppedAbnormally`, `stopCaptureNow` (`:736-785`) | Idle warm unit safe to tear down vs active capture needing stop metadata/spool/salvage vs dead unit that must NOT stay warm | Live loss MUST run `HALDeviceInputSource.teardownUnit()` BEFORE `onInterrupted?(.engineLost)` (`:1253-1254`) so `cachedStopMetadata` is preserved, `liveResources` is retired (never kept warm), and `AudioCaptureManager.activeSource` stays non-nil for `stopCaptureNow`. |
| Telemetry presence/suppression pair | `audio.core_audio_read_stuck` (quit-censored recovery counts) vs Sentry `ENVIOUSWISPR-9G` `capture.error_source` & `audio.input_resolution` `prepare_failed_step` (uncensored admission counts) | `PROD-BASELINE-SCOREBOARD.md`, PostHog, Sentry | Uncensored admission cap refusal (`retire_cap_reached`) vs quit-censored recovery `refused_while_stuck` | Decoupling `retireQueue` must NOT suppress `audio.core_audio_read_stuck` on slow releases; permanent cap-4 refusal with 0 running retires MUST still emit `retire_cap_reached` at admission. |

---

## 9. Fallback source-of-truth audit

| Failure branch (§7 row) | Exact candidate expression | Source path | Why authoritative for this caller | Acceptance predicate | If none qualifies | Consumer (§6 row) |
|---|---|---|---|---|---|---|
| Snapshot `.missing` or `.stale` during route resolution | `snapshotState.freshness == .current ? snapshotState.snapshot?.defaultOutputBluetoothState : .unknown` | `AudioDeviceList.snapshotState` (`CoreAudioQueryLane`) | Only `.current` snapshot facts are authoritative for telemetry classification; live `InputDeviceResolver` inside `HALUnitNative.open` stays capture authority | `snapshotState.freshness == .current` and `defaultOutputBluetoothState != .unknown` | `.unknown` (route rationale distinguishes unknown/missing/stale from known `.nonBluetooth`; capture opens `.halDeviceInput` normally) | `AudioCaptureManager.resolveSource` |
| Snapshot `.missing` / `.stale` / missing UID in `ResolvedRouteTransports.derive` | `snapshotState.freshness == .current ? snapshotState.snapshot : nil` | `AudioDeviceList.snapshotState` | Pre-bind estimate superseded by `actualBoundTransport` (`helper_reported`) on `prepare()` commit | `freshness == .current` and non-empty transport label | `"unknown"` (`ResolvedRouteTransports.swift:82, 106, 118`) | `AudioCaptureManager.currentResolvedRoute` |
| Snapshot `.missing` / `.stale` when reporting `inputDeviceUIDSystemDefault` | `snapshotState.freshness == .current ? snapshotState.snapshot?.defaultInputDeviceUID : nil` | `AudioDeviceList.snapshotState` | Diagnostic-only telemetry; calling live CoreAudio on `@MainActor` risks UI freeze and stale pre-restart UIDs must not be misreported as current | `freshness == .current` and non-nil non-empty `String` | `nil` (key omitted) | `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel`, `HALDeviceInputSource` |
| `AudioOutputUnitStop` returns `60` or `0x10004003` | Skip `Uninitialize` + `Dispose`; retain `unmanaged` + `scratch`; still run exact-tuple `removeListener` | `HALUnitResources.isStopTimeoutStatus(stopStatus)` | Empirical StopIO timeout match avoiding stacked 15 s waits while preserving zero-UAF storage retention | `stopStatus == OSStatus(ETIMEDOUT) \|\| stopStatus == HALUnitResources.machRcvTimedOut` | Run full `Uninitialize` + `Dispose`; free callback storage iff `(stopStatus ?? noErr) == noErr && disposeStatus == noErr` | `HALUnitResources.retire` -> `AudioUnitLane` capacity counter |
| No retire running while `retireOutstanding` non-empty (grace window) | `state.retireRunningStartedAt ?? oldestActiveRetireRegisteredAt ?? now()` | `AudioUnitLane.State` | Covers `deferred` and `queued` retires before worker entry | Non-nil `ContinuousClock.Instant` | `now()` (defensive full 1.0 s grace) | `AudioUnitLane.open` grace wait |

---

## 10. File-by-file changes & Chunked Build Map (Step 8)

### 10.1 Chunked Build Map (5 Standalone-Buildable, Strictly Disjoint Chunks)

Every chunk has **strictly disjoint file ownership**, **compiles the app AND full test bundle**, and **passes all its tests standalone**. Every chunk records its **parent-red -> branch-green** proof. `Project.swift`, `criticalTestSources`, `EnviousWispr-Critical`, `scripts/test-inventory-baseline.txt`, and `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift` are NOT in any chunk and MUST NOT be edited.

| Chunk | Goal | Owned Files (strictly disjoint) | Depends on | Standalone Build/Test Gate & Parent-Red Proof |
|---|---|---|---|---|
| **Chunk 1: Snapshot Freshness, Idle-to-Stale & Coalesced Display-Only State, Memoized Transport & Thread-Safe Off-Main Monitor Re-Registration** | `AudioDeviceSnapshot` new fields (in BOTH failed-list & success returns, memoizing `transportMemo: [AudioDeviceID: UInt32?]` with present `nil` keys and flattening via `compactMapValues { $0 }` at pure `resolveAuto` boundary without extra HAL reads), `OutputBluetoothState`, `SnapshotFreshness`, `DeviceSnapshotState` (explicit `package init`), lock-guarded `AudioDeviceMonitor` off-main `reRegisterListeners()` on `listenerQueue` (rechecking `stopped` post-Add & suppressing callbacks after stop), `AudioDeviceList` immediately marking cached routing facts `.stale` on any device-change refresh (including starting from idle `!inFlight`) while retaining display data until replacement, coalesced `pendingRefresh == true` suppressing `.current` publish / absence reconcile (`burstCoalesces`), always-clearing `inFlight`/`pendingRefresh` on `.superseded`, `handleAudioServiceRestarted()` (clearing `snapshot` + `availableInputDevices`), `reconcileAfterSystemWake()` | `Sources/EnviousWisprAudio/AudioDeviceManager.swift`<br>`Sources/EnviousWisprAppKit/App/AudioDeviceList.swift`<br>`Tests/EnviousWisprTests/Audio/AudioDeviceSnapshotReaderTests.swift`<br>`Tests/EnviousWisprTests/App/AudioDeviceListSnapshotTests.swift` | None | App + full test bundle build; `AudioDeviceSnapshotReaderTests` (`noHiddenReReads` incl. shared input/output ID with unreadable transport + flattened `resolveAuto` map), `AudioDeviceListSnapshotTests` (device-change refresh from idle marks `.stale` immediately while retaining display data, `burstCoalesces`, coalesced read cannot publish `.current` / reconcile absence, superseded completion drains `pendingRefresh`, restart invalidation). **Parent-red proof:** older parked read overwrites newer state / idle-started refresh leaves pre-change facts marked current on `main`, fixed on branch. |
| **Chunk 2: Atomic Lane / HAL / Route / Telemetry-Hook / Syntax-Guard Cutover** | `AudioUnitLane` (`retireQueue`, `deferred->queued->running->finished`, single lock-held `registerRetireLocked`, strict 4-slot `UnitSlotToken` ceiling across allocating/in-transit/committed/retiring/permanent units with tokenless test jobs consuming 0 slots, atomic lane-owned `OpenLease` combining handoff claim & lease transfer via `stageOpenedUnit`/`commitOpenLease`/`confirmNoAllocation`/`transitionOpenToRetire` and passing the same `lease` to `work(lease)` + `disposeLate(lease, value)`, `isIdle`/`whenAvailable` requiring `outstanding`, `inTransitLeases`, and `retireOutstanding` all empty, cutoff `QuitBarrier` removing every finished worker or pre-native withdrawal after successor publication and re-evaluating cutoff + idle waiters outside lock, `WedgeReason`, 1 s grace, `RecoveryDetail`, 7-arg hook); `HALDeviceInputSource` (delete split `HALUnitNative.Handoff`, `probeGate`, `HALAbnormalStopLatch` captured separately from `HALUnitResources`, `resources.markStarted()` before inspecting latch, pre-start `IOStoppedAbnormally` + `#1714` `finalize?`, per-unit `HALCaptureLivenessFlag` + `!stopped.isSet()`, empirical `60`/`0x10004003` skip, listener reorder, live `teardownUnit()` -> `onInterrupted?`, remove `default_input_uid`, sync `failedOpenError` test default); `CaptureRouteResolver` + `package` `ResolvedRouteTransports.derive` (pure `.current` snapshot, no live defaults); `AudioCaptureInterface` defaulted additions + `PressBudget` (`init(exactDeadline:)`); `AudioCaptureManager` (remove `route_resolve`, explicit spent-budget check before `buildSource`, clear outgoing `preparedCaptureIdentity` + record `PendingPrepareOwnership` in the same `@MainActor` turn as source detach/rebuild/cold replacement, confirm pending ownership + returned `unitGeneration` on cold `prepare()` return in both `preWarm` & `startEnginePhase`, immutable `PreparedCaptureIdentity` tuple used for BOTH activation and stale cleanup, sleep/lock/wake/restart/`stopForTermination` using existing `retirePredecessorRecoverySpool()` `.interrupted` path before clearing samples); `CoreAudioLaneReporting` + `TelemetryService` (exact 6-key map + recovery fields); migrate `open` closure fixtures & update `AudioUnitLaneCallSiteTests` (`laneEntryPoints` incl. `transitionOpenToRetire`, `laneWorkerLabels` keeping `disposeLate`, `isHardwareCall` incl. output/allInput/transportLabel, pure `routeResolver.resolve`, live `failedOpenError` exemption), `CrashQualificationEndpointTests`, `AutoInputDeviceAuthorityFreezeTests`, `AudioCaptureManagerStopFenceTests`, `InputChannelReuseTests` | `Sources/EnviousWisprAudio/AudioUnitLane.swift`<br>`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`<br>`Sources/EnviousWisprAudio/CaptureRouteResolver.swift`<br>`Sources/EnviousWisprAudio/ResolvedRouteTransports.swift`<br>`Sources/EnviousWisprAudio/AudioCaptureInterface.swift`<br>`Sources/EnviousWisprAudio/AudioCaptureManager.swift`<br>`Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift`<br>`Sources/EnviousWisprServices/TelemetryService.swift`<br>`Tests/EnviousWisprTests/Audio/AudioUnitLaneTests.swift`<br>`Tests/EnviousWisprTests/Audio/HALUnitOwnershipTests.swift`<br>`Tests/EnviousWisprTests/Audio/HALSourceLaneReadTests.swift`<br>`Tests/EnviousWisprTests/Audio/CaptureRouteResolverTests.swift`<br>`Tests/EnviousWisprTests/Audio/ResolvedRouteTransportsGridTests.swift`<br>`Tests/EnviousWisprTests/Audio/AudioCaptureManagerResolutionTests.swift`<br>`Tests/EnviousWisprTests/Audio/AudioCaptureManagerStopFenceTests.swift`<br>`Tests/EnviousWisprTests/Audio/InputChannelReuseTests.swift`<br>`Tests/EnviousWisprTests/App/CoreAudioReadTelemetryTests.swift`<br>`Tests/EnviousWisprTests/App/CrashQualificationEndpointTests.swift`<br>`Tests/EnviousWisprTests/Architecture/AudioUnitLaneCallSiteTests.swift`<br>`Tests/EnviousWisprTests/Architecture/AutoInputDeviceAuthorityFreezeTests.swift` | Chunk 1 | App + full test bundle build; all 12 Chunk 2 test suites + `HALPrepareLifecycleTests`. **Parent-red proofs:** (a) stuck `retire` (`age >= 1.0 s`) refuses `.open` on `main`, succeeds on branch; (b) 4th reservation after 3 permanent charges executes, live meeting retiring at capacity never creates a 5th charge, tokenless test jobs consume 0 slots, 5th allocation returns `.retireCapReached`; (c) BOTH orders of MainActor abandonment vs late cleanup, quit with plain probe, quit with withdrawn queued open, quit with in-transit lease, and `whenAvailable` paused between handover & commit; (d) successful prewarm followed by cold route replacement, format rebuild retry with previously prepared identity, reset/sleep while cold `prepare()` is parked (with no subsequent wake or press), AND superseding request reusing the same warm unit; (e) same-unit `running_probe` cannot overlap `dispose`; (f) exact 6-key `everyLaneJobNameIsMapped` (`>= 6`) & `CrashQualificationEndpointTests` rejections green. |
| **Chunk 3: Pipeline Capture-Path `@MainActor` HAL Removal, `PressBudget` Wiring & New Pipeline Drift Guard** | Replace all 4 pipeline `@MainActor` `defaultInputDeviceUID()` calls with `audioCapture.cachedSystemDefaultInputDeviceUID`; wire `PressBudget` through `PipelineVocabulary`, `KernelDictationDriver`, `RecordingStarter` (PTT + Toggle), and `RecordingSessionKernel` (preserving legacy `Instant`-based `start`/`preWarm` via `PressBudget(exactDeadline:)`); update `RecordingStarterStartPathTests` (`pressSharesOneDeadline` + `preflightWaitSpendsTheBudget`); add tagged `PipelineMainActorHALCallSiteTests` | `Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift`<br>`Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift`<br>`Sources/EnviousWisprPipeline/PipelineVocabulary.swift`<br>`Sources/EnviousWisprPipeline/KernelDictationDriver.swift`<br>`Sources/EnviousWisprPipeline/RecordingSessionKernel.swift`<br>`Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingStarter.swift`<br>`Tests/EnviousWisprTests/Pipeline/AudioCaptureFailureExtrasTests.swift`<br>`Tests/EnviousWisprTests/Pipeline/KernelMicrophoneStartBudgetTests.swift`<br>`Tests/EnviousWisprTests/App/RecordingStarterStartPathTests.swift`<br>`Tests/EnviousWisprTests/Architecture/PipelineMainActorHALCallSiteTests.swift` *(new, `.tags(.driftGuard)`)* | Chunk 2 | App + full test bundle build; `AudioCaptureFailureExtrasTests`, `KernelMicrophoneStartBudgetTests`, `RecordingStarterStartPathTests`, `KernelLifecycleTelemetrySinkTests`, `PipelineMainActorHALCallSiteTests`. **Parent-red proof:** slow `isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig` drains 5 s budget on `main` (and PTT drops cache-warm shift before `.toggleRecording`), preserves full 5 s mic budget on branch while abandoned press still refuses. |
| **Chunk 4: AppKit Lifecycle Wiring (Sleep/Lock/Wake, Off-Main `ServiceRestarted`), `MeetingRecorder` & Process-Wide Quit Order** | Wire `audioCaptureManager.deviceSnapshotProvider` and retained `stopAudioCaptureForTermination` closure bound to concrete `audioCaptureManager` in `WisprBootstrapper`; register/remove 4 power/lock/wake observers in `AppLifecycleCoordinator`; lock-guarded off-main `AudioSystemEventReporter` listener re-registration (rechecking `stopped` post-Add & suppressing callbacks after stop) + `ServiceRestarted` fan-out (`AudioDeviceList`, `AudioCaptureManager`, `MeetingCoordinator`); `public` `MeetingRecorder.handleAudioServiceRestarted()` cancelling `openingMicrophone`/`reopenTask` -> `microphoneLost`; reorder `WisprBootstrapper.applicationWillTerminate()` via `TerminationAudioSequence` (`stopAudioCaptureForTermination()` appending unfed spool tail & marking `.interrupted` -> `meetingCoordinator.prepareForTermination` echo/file closes + durable saves -> ONE process-wide `AudioUnitLane.shared.retireAndWait(deadline:)`); remove dead `MeetingMicrophoneSource.stopNow(deadline:)`; add AppKit `TerminationAudioOrderTests` | `Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift`<br>`Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift`<br>`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift`<br>`Sources/EnviousWisprAppKit/App/MeetingCoordinator.swift`<br>`Sources/EnviousWisprAudio/MeetingRecorder.swift`<br>`Tests/EnviousWisprTests/Audio/MeetingRecorderTests.swift`<br>`Tests/EnviousWisprTests/App/AudioEventRouterTests.swift`<br>`Tests/EnviousWisprTests/App/TerminationAudioOrderTests.swift` *(new, `.tags(.productOutcome)`)* | Chunks 1 & 2 | App + full test bundle build; `MeetingRecorderTests` (stop + echo + file close), `TerminationAudioOrderTests` (AppKit-level proof that production quit sequence preserves unfed spool tail with `.interrupted`, closes & saves the meeting, then waits on native retirement within the shared deadline — AND barrier still runs without an active meeting), `AudioEventRouterTests`, `LaunchSequencerTests`. **Parent-red proof:** stuck unrelated retire on `main` consumes quit budget before meeting file closes & durable saves and no dictation stop/barrier runs without a meeting; fixed on branch. |
| **Chunk 5: Telemetry Registry, Local Knowledge Docs & Final Drift Verification** | Update `audio.core_audio_read_stuck` schema & version-labeled `refused_while_stuck` notes in registry + local knowledge doc; run `check-dependency-direction.sh` & `TestInventoryFreezeTests` | `scripts/telemetry-emitter-registry.txt`<br>*(local main checkout, gitignored)* `.claude/knowledge/posthog-events.md` | Chunks 1–4 | `TestInventoryFreezeTests`, `scripts/check-dependency-direction.sh`, `CoreAudioReadTelemetryTests`. |

---

## 11. Testing

### Mandatory upfront answers (`.claude/rules/testing-philosophy.md`)

1. **Class of every touched/new suite (`TestInventoryFreezeTests` compliant):**
   - Already-tagged `.productOutcome` suites: `AudioUnitLaneTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `AudioCaptureManagerResolutionTests`, `KernelMicrophoneStartBudgetTests`, `AudioDeviceSnapshotReaderTests`, `AudioDeviceListSnapshotTests`, `MeetingRecorderTests`.
   - Already-tagged `.observabilityContract` suites: `StuckReleaseStepTests`, `CoreAudioReadTelemetryTests`.
   - Already-tagged `.driftGuard` suites: `AudioUnitLaneCallSiteTests`, `CrashQualificationEndpointTests`.
   - **New suites (both explicitly tagged for `TestInventoryFreezeTests`):**
     - `PipelineMainActorHALCallSiteTests` (`Tests/EnviousWisprTests/Architecture/PipelineMainActorHALCallSiteTests.swift`, `.tags(.driftGuard)`) — when this fails, a synchronous `@MainActor` CoreAudio read has re-entered `AudioCaptureFailureExtras.swift`, `KernelLifecycleTelemetrySink.swift`, or `RecordingSessionKernel.swift`.
     - `TerminationAudioOrderTests` (`Tests/EnviousWisprTests/App/TerminationAudioOrderTests.swift`, `.tags(.productOutcome)`) — when this fails, quit can block meeting durable saves behind a stuck audio release or skip retiring dictation's AUHAL when no meeting is active.
   - **Grandfathered suites in `scripts/test-inventory-baseline.txt`:** `CaptureRouteResolverTests`, `ResolvedRouteTransportsGridTests`, `RecordingStarterStartPathTests`, `AudioEventRouterTests`, `AudioCaptureManagerStopFenceTests`, `AudioCaptureFailureExtrasTests`, `AutoInputDeviceAuthorityFreezeTests` stay untagged so `TestInventoryFreezeTests` passes with zero edits to `scripts/test-inventory-baseline.txt`.
2. **Real boundary:** Touches real CoreAudio capture lifecycle (`HALDeviceInputSource` / `AudioUnitLane` / `AudioCaptureManager` / `MeetingRecorder`). Relies on existing `.realBoundary` suites (`AudioCaptureManagerLiveInputTests`) plus mandatory **Live UAT** (`§11.1`) on real macOS hardware.
3. **Cases NOT written, and why:**
   - Intel x86_64 or macOS 13 AudioUnit/HAL behavior (unsupported; target is macOS 14+ Apple Silicon).
   - Real 15-second kernel `HALC_ProxyIOContext` StopIO fault inside unit tests (non-deterministic OS kernel state; verified deterministically via injected `HALNativeCalls` returning `60`/`0x10004003` in `HALUnitOwnershipTests`, and queue isolation verified via `force_core_audio_stall(10,unit:retire)` in Live UAT).
   - Edits to `Project.swift`, `criticalTestSources`, `EnviousWispr-Critical`, or `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift` (frozen per `cloud-critical-tests-are-fixed`).

### Unit test matrix & `keep-tests-short` budget

Estimated net product LOC: ~640 lines. Estimated net test LOC: ~500 lines (`<=` net product LOC per `keep-tests-short`).

| Test file | Chunk | Key test cases (including parent-red proofs & R2/Refuter regression coverage) |
|---|---|---|
| `AudioDeviceSnapshotReaderTests.swift` & `AudioDeviceListSnapshotTests.swift` | 1 | `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, `OutputBluetoothState` in both success & failed-list paths; shared input/output ID with unreadable transport never re-reads (`noHiddenReReads`) and flattens `[AudioDeviceID: UInt32?]` via `compactMapValues` for `resolveAuto`; device-change refresh starting from idle marks `.stale` immediately while retaining display data; `burstCoalesces` green while coalesced read keeps prior facts display-only & suppresses `.current` / absence reconcile until follow-up completes; superseded completion clears `inFlight` & drains `pendingRefresh`; `handleAudioServiceRestarted` clears `snapshot` + `availableInputDevices` & re-registers off-main; `reconcileAfterSystemWake` marks `.stale` and refreshes. |
| `AudioUnitLaneTests.swift` (incl. `StuckReleaseStepTests`) | 2 | (1) Stuck retire (`age >= 1.0 s`) admits `.open` with 0 ms wait; (2) Healthy retire (`age < 1.0 s`) sequences `.open` until drain or 1.0 s `ManualTimers` expiry; (3) Cancel/abandon during queued or 1.0 s grace releases `UnitSlotToken` immediately, wakes without native work; (4) Strict 4-slot ceiling across all unit states: 4th reservation executes, live meeting retiring at capacity never produces 5th charge, tokenless test jobs consume 0 slots, 5th allocation returns `.retireCapReached`; (5) BOTH orders of MainActor abandonment vs late cleanup (`disposeLate`), failed open after caller timeout, quit with plain probe, quit with withdrawn queued open, quit with in-transit lease, and `whenAvailable` while MainActor is paused between handover and commit; (6) Quit between retire registration and dispatch waits for deferred retire; (7) Migrate `open` closure fixtures & update single-queue ordering assertions (`:205-232, 329-341, 374-380`) + `StuckReleaseStepTests` `RecoveryDetail` & cap refusals. |
| `HALUnitOwnershipTests.swift` | 2 | `startedUnitRetiresInOrder` (`stop -> uninitialize -> dispose -> removeListener(1) -> removeListener(2) -> storageReleased`); empirical `60` & `0x10004003` skip `uninitialize`/`dispose`, still run `removeListener`, set `skippedDispose = true`, keep storage; hot-unplug `-50`/`!dev` still disposes; `probeGate` (in-flight `running_probe` exits before `dispose`, new probe after retire claim touches nothing native, deferred retire tracked through quit/idle); per-unit `HALCaptureLivenessFlag` + `!stopped.isSet()`; standalone `HALAbnormalStopLatch` (no retain cycle) + `markStarted()` before inspecting latch; sync `failedOpenKeepsSetupFailure` stays green. |
| `HALSourceLaneReadTests.swift` | 2 | All 4 quit tests pass + quit during active probe deferring retire; `IOStoppedAbnormally` (pre-commit aborts with `#1714` `finalize?`; idle warm -> `rebuild()`; live -> `teardownUnit()` BEFORE `onInterrupted?(.engineLost)`; stale generation -> ignored); BOTH orders of `abandonPendingAttempt` vs `disposeLate` via atomic `OpenLease` transition produce 0 empty retire jobs & 0 double-decrements. |
| `AudioCaptureManagerResolutionTests.swift`, `CaptureRouteResolverTests.swift`, `ResolvedRouteTransportsGridTests.swift`, `AudioCaptureManagerStopFenceTests.swift`, `InputChannelReuseTests.swift` | 2 | Cold `resolveSource` submits 0 reads to `AudioUnitLane`; `spentBudgetOpensNothing` green via explicit pre-`buildSource` check; `.current` vs `.stale`/`.missing`/`.unknown` vs known non-BT; successful prewarm followed by cold route replacement succeeds cleanly (`PendingPrepareOwnership` replaces cleared outgoing identity); format rebuild retry with previously prepared identity succeeds cleanly; reset/sleep while cold `prepare()` is parked (both `preWarm` & `startEnginePhase`, with no subsequent wake or press) retires the owned unit immediately & throws `CancellationError`; superseding request reusing the SAME warm unit is NEVER retired by stale continuation (full `(requestID, captureSessionID, lifecycleGeneration, unitGeneration)` ownership fence on both activation & cleanup); live `ServiceRestarted` runs `teardownUnit()` -> `onInterrupted?(.engineLost)` preserving `activeSource` for salvage/spool; repeated reset test. |
| `CoreAudioReadTelemetryTests.swift`, `CrashQualificationEndpointTests.swift`, `AudioUnitLaneCallSiteTests.swift`, `AutoInputDeviceAuthorityFreezeTests.swift` | 2 | Exact 6-key `everyLaneJobNameIsMapped` (`>= 6`); `recovered`-only fields omitted on `timed_out`, zero UIDs; `CrashQualificationEndpointTests` rejects `unit:read:route_resolve` & `unit:read:default_input_uid`; `AudioUnitLaneCallSiteTests` guards `ResolvedRouteTransports.swift` incl. `defaultOutputDeviceID`/`allInputDevices`/`transportLabel`, `transitionOpenToRetire`, `disposeLate`, live `failedOpenError` exemption; `AutoInputDeviceAuthorityFreezeTests` updated. |
| `AudioCaptureFailureExtrasTests.swift`, `KernelMicrophoneStartBudgetTests.swift`, `RecordingStarterStartPathTests.swift`, `PipelineMainActorHALCallSiteTests.swift` (new) | 3 | `cachedSystemDefaultInputDeviceUID` nil/non-nil; `isSelectedModelInstalled`, `warmUpFromCache`, `makeSessionConfig` do NOT spend 5 s budget on PTT or Toggle; PTT carries `warmUpFromCache` shift into `.toggleRecording` and rebuild; legacy `Instant` exact-deadline fixtures pass; release/cancel during all 3 awaits, superseding press, subsequent healthy start; update `pressSharesOneDeadline` (`:1770-1788`) & `preflightWaitSpendsTheBudget` (`:1790-1818`); `PipelineMainActorHALCallSiteTests` guards all 3 pipeline files. |
| `MeetingRecorderTests.swift`, `AudioEventRouterTests.swift`, `TerminationAudioOrderTests.swift` (new, `.tags(.productOutcome)`) | 4 | `MeetingRecorderTests` (`:397-421` updated) covers recorder stop + echo settle + both file closes + `ServiceRestarted` cancelling `openingMicrophone`/`reopenTask` -> `microphoneLost`; AppKit `TerminationAudioOrderTests` proves production quit sequence appends unfed spool tail & records `.interrupted` via `retirePredecessorRecoverySpool()` before clearing samples, closes & saves the meeting (record, notes, speaker log), then waits on native retirement within the shared deadline — AND proves the shared barrier still runs on quit without an active meeting; lock-guarded `AudioSystemEventReporter` `stop()` vs `Add` reconciliation & post-stop callback suppression. |

### 11.1 Live UAT spec (Before-vs-After Comparison — Runs AFTER Clean Whole-Diff Codex Review)

- **Subsystem touched:** Heart path (dictation capture, `AudioUnitLane`, `HALDeviceInputSource`, `AudioCaptureManager`, `RecordingStarter`, `MeetingRecorder`).
- **Driver:** `Tests/RuntimeUAT/wispr_eyes.py` + `AudioRig` + OpenAI echo TTS + `Tests/RuntimeUAT/faultInjection.py` (`force_core_audio_stall(10,unit:retire)`).
- **Input sentence (exact text):** `"I checked the metrics from this morning and the error rate looks flat."`
- **Expected token:** `"metrics"` and `"flat"` asserted in BOTH `observed_transcript` AND **pasted text in the destination app**.
- **Preconditions:** Whole-diff Codex review clean; ONE fresh Dev build (`scripts/build-dev-app.sh`) from this worktree; PID/executable verified; Dev-app lock claimed (`enviousm6` for like-for-like `BlackHole 2ch`, plus separate physical-mic host check); front-door preflight under `.claude/rules/code-uat.md`.
- **Core acceptance criteria:**
  1. **Like-for-like Parakeet / `BlackHole 2ch` (`enviousm6`):** `warmEnginePolicy = .seconds30` (3 takes + idle teardown) and `.off` (3 back-to-back takes) — 6/6 completed, pasted text verified in destination app, latency within baseline band (`§3a.2`), 0 `read_stuck`.
  2. **Separate references:** Whisper (`seconds30` + `off`) and physical built-in mic (`seconds30` + `off`, plus post-wake check where feasible) complete cleanly with pasted text verified.
  3. **Onboarding / Practice cold-state check:** Verify first-run Practice with cold snapshot/model + quick PTT release leaves no stuck pill, no false `mic_not_responding`, and clean subsequent take.
- **Feature acceptance criteria (3 separate fault-injection passes with `EW_FAULT_INJECTION=1`, `warmEnginePolicy = .off`):**
  1. **Pass A (`+0.2 s` press):** Arm `force_core_audio_stall(10,unit:retire)`, finish Take 1, press at **`+0.2 s`** -> Take 2 opens after `<= 1.0 s` grace, records, and pastes `"metrics"` + `"flat"` into the destination app.
  2. **Pass B (`+6.51 s` press — apples-to-apples with `baseline-before.md`):** After Pass A clears, arm a **fresh** `force_core_audio_stall(10,unit:retire)`, finish Take 1, press at **`+6.51 s`** (exact baseline timestamp where `main` returned `mic_not_responding`) -> Take 2 opens with **0 ms grace wait**, records, and pastes `"metrics"` + `"flat"` into the destination app. Verify Dev PostHog + Sentry payloads: `audio.core_audio_read_stuck` `timed_out` carries `release_step = "not_started"` (expected because the injector delays before native `stop`, proving queue isolation; `HALUnitOwnershipTests` proves native `60`/`0x10004003` branching), `recovered` carries `refused_while_stuck = 0` and `stop_os_status = 0`, and zero UIDs appear in PostHog.
  3. **Pass C (Cocoa quit during stall):** Arm a **fresh** `force_core_audio_stall(10,unit:retire)`, finish Take 1, invoke user-style Cocoa quit (`applicationWillTerminate`) while the stall is active -> exits cleanly within quit budget, **0 crash reports**, and next normal launch dictates & pastes cleanly.
  4. **Native-overlap & transport matrix:** Verify audio delivery and destination paste while an actual native retire is outstanding where reproducible; record overlap and recovery by transport (built-in, Bluetooth HFP/SCO including teardown `> 1.0 s`, USB unplug, Continuity Camera rebind/wake, and meeting-vs-dictation reopen/quit). If native StopIO stall overlap cannot be reproduced locally, record it honestly as **unverified locally** and track via observed production `microphone_release` `timed_out` episodes in `<NEXT_RELEASE>`. Restore `warmEnginePolicy = .seconds30`, normal launch without `EW_FAULT_INJECTION`, and release Dev-app lock.
- **Evidence:** Save `uat-after.md` and record exact before-vs-after scoreboard (`baseline-before.md` vs `uat-after.md`), pasted-text receipts, Dev PostHog/Sentry payload excerpts, and app path in the PR body.

### 11.2 Other test obligations

- Targeted filtered `scripts/xcode-test.sh` + app/full-test-bundle compile per chunk during implementation.
- **ONE full unfiltered `scripts/xcode-test.sh` run immediately before push** (Step 5 of `phase3-validation.md`), after Live UAT passes.
- `scripts/check-dependency-direction.sh` passes.

---

## 12. Blast radius, rollback & customer communications

- **Modules touched:** `EnviousWisprAudio`, `EnviousWisprPipeline`, `EnviousWisprServices`, `EnviousWisprAppKit`, `scripts/telemetry-emitter-registry.txt`, `Tests/EnviousWisprTests`.
- **Modules NOT touched:** `EnviousWisprCore`, `EnviousWisprASR`, `EnviousWisprLLM`, `EnviousWisprLocalPolish`, `EnviousWisprLlamaEngine`, `EnviousWisprEG1Engine`, `EnviousWisprPostProcessing`, `EnviousWisprStorage`, `EnviousWisprWordCheck`, `EnviousWisprLivePreview`, `EnviousWisprDesktopEffects`, `EnviousWisprObservabilityCore`, `Project.swift`, `Package.swift`, `scripts/test-inventory-baseline.txt`, `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.
- **App text:** None (zero new or changed UI strings; no localization catalog edits required).
- **Support guidance (C11):** If a user hits persistent "can't reach your microphone" notices caused by the 4-unit safety cap (`retire_cap_reached`), support instructs them to **quit and reopen EnviousWispr** (reclaims all unretired AUHAL clients without needing a Mac reboot unless `coreaudiod` itself remains wedged).
- **Release notes framing (C11):** Honest scope — *"Reduces false 'microphone not responding' notices on built-in microphones and isolates slow macOS microphone cleanup so dictation keeps working."*
- **Rollback plan:** Single clean `git revert <merge-sha>`. All telemetry changes are additive optional properties on `audio.core_audio_read_stuck` (no schema migration, no persisted state).

---

## 13. Ship criteria

Ordered strictly per `code-workflow.md` (`codex-clean-gates-runtime-uat`) and `phase3-validation.md`:

- [x] Production baseline (`@telemetry-reader` #27, `PROD-BASELINE-SCOREBOARD.md`) and local unmodified-`main` baseline (`@baseline-runner` #32, `baseline-before.md`) locked and recorded in §1.2 and §3a.
- [ ] Codex Step 4 Coverage (done) and Step 5 Grounded Review reach `PROCEED-AS-PLANNED`; Gate 2 approved.
- [ ] All 5 chunks implemented with strictly disjoint file ownership; zero edits to `Project.swift`, `criticalTestSources`, `EnviousWispr-Critical`, `scripts/test-inventory-baseline.txt`, or `FakeAudioCapture.swift`.
- [ ] **Phase 3 Step 1 — Targeted tests + self-review:** Every chunk compiles the app + full test bundle and passes its targeted `scripts/xcode-test.sh` suites (including parent-red -> branch-green proofs, `AudioUnitLaneCallSiteTests`, `PipelineMainActorHALCallSiteTests`, `CoreAudioReadTelemetryTests`, `AutoInputDeviceAuthorityFreezeTests`, `TestInventoryFreezeTests`) and `scripts/check-dependency-direction.sh`.
- [ ] **Phase 3 Step 2 — Whole-diff Codex review clean:** Every finding adjudicated with repo evidence and resolved; re-verified clean before Dev build.
- [ ] **Phase 3 Step 3 — ONE Dev rebuild + Live UAT (`§11.1`):** Before-vs-after comparison passes (like-for-like Parakeet/`BlackHole 2ch`, separate Whisper & physical-mic refs, Onboarding Practice cold-state/quick-PTT, separate `+0.2 s`, `+6.51 s`, and quit-during-stall fault passes with destination paste assertions, honest native-overlap recording, plus Dev PostHog & Sentry payload verification).
- [ ] **Phase 3 Step 4 — ONE full unfiltered `scripts/xcode-test.sh`** passes immediately before push (`phase3-validation.md` step 5).
- [ ] Zero em-dashes / en-dashes in human-facing content (no UI strings added/changed).
- [ ] Architecture DoD satisfied (`§2.5` item 6, `§3b`, `§3c`, zero new dependency edges, zero `AppState` growth).
- [ ] Post-release production comparison scheduled via `PROD-BASELINE-SCOREBOARD.md` Queries A/B/C (early directional read at `>= 7 days` & `>= 5,000` starts, sliced by OS build × transport × warm policy, with/without User A, completion floor `>= 90.97%`, press-to-first-audio p99 + missing/`>10 s` attempts, and observed release-timeout next-press recovery).

---

## 14. Open questions

None blocking Gate 2. Note for founder at Gate 2 sign-off (R3-F1, acknowledged in Option A approval): enforcing Gate 1's strict max-4 ceiling across all unit states (`allocating + in-transit + committed + retiring + permanent <= 4`) means that if 3 permanent zombie units accumulate while an active meeting holds the 4th slot, a 5th allocation (dictation) is refused with `HALDeviceInputSource.prepare.retire_cap_reached` (support guidance: quit & reopen EnviousWispr). Any exception to the 4-unit ceiling would require explicit founder approval. All R1–R6 findings (`R6-F1`) and Round-3 Refuter siblings (`#1`–`#17`) are closed in this revision for `@codex-reviewer` confirming Round 7.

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
  - Step 4 Coverage, Step 5 R1/R2 reviews & Round-3 Refuter enumeration: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-154916-4934-plan-review-c5a4/`
