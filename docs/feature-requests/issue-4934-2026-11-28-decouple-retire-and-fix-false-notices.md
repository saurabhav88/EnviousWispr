# Issue #4934 — Decouple stuck microphone release, eliminate built-in false notices, and harden stale AUHAL hygiene — 2026-11-28

GitHub issue: `#4934` (folds `#4631` built-in false `mic_not_responding`). Parent / epic: `#317` (user-visible reliability bug; ownership & module placement also cross-checked against `docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md`). Tier: `LARGE` (touches `EnviousWisprAudio`, `EnviousWisprPipeline`, `EnviousWisprServices`, `EnviousWisprAppKit`, telemetry registry, and 9 unit-test suites; includes Architecture DoD). Status: `DRAFT` (Gate 1 APPROVED by founder 2026-11-28; production + local baselines locked; self-audit clean; ready for Step 4 Coverage + Step 5 Grounded Review).

## Preface — Lane + Live UAT declaration

**Lane:** Code

**Live UAT:** Y. On the freshly built Dev app from this worktree, verify before-vs-after against the unmodified `main` (`1dbbdbf51`) baseline:
1. Heart-path dictation succeeds on both Parakeet and Whisper under `warmEnginePolicy = .seconds30` and `warmEnginePolicy = .off` with real synthesized audio, zero `mic_not_responding` notices, zero `audio.core_audio_read_stuck` rows, and start latency within baseline band.
2. Fault injection (`EW_FAULT_INJECTION=1`): arm `force_core_audio_stall(10,unit:retire)`, complete take 1 with `warmEnginePolicy = .off` so its release stalls for 10 s on `retireQueue`, then start take 2 while take 1's release is still stuck. Before fix (`main`), take 2 is refused with `AudioCaptureManager.route.lane_wedged` and shows the "can't reach your microphone" notice; after fix, take 2 opens a fresh AUHAL unit after at most the 1.0 s healthy-path grace window (0 ms wait once retire age >= 1.0 s), records, and pastes the expected transcript cleanly, while `audio.core_audio_read_stuck` still logs the slow release's `timed_out` + `recovered` (`release_step`, `refused_while_stuck = 0`, `stop_os_status`).
3. User-style quit check (`Cmd+Q` / Cocoa `applicationWillTerminate` during an active/idle capture) exits within the termination budget and next launch records cleanly.

## Preface — User Rubric

1. **Who is this user in this moment?** Priya (staff engineer) or Marcus (sales lead) dictating back-to-back messages in Slack, Linear, or Mail on an Apple Silicon MacBook Air/Pro using the built-in microphone (including users with Keep engine warm set to Off, like User A on MacBook Air M3 / macOS 27.2.1). Thirty seconds ago they finished dictating a reply; thirty seconds from now they want to press their shortcut again and speak the next message without interruption.
2. **Why would they want this?** "When I press my shortcut on my MacBook's built-in mic, it should just record, not tell me to restart my Mac when nothing is wrong with my mic."
3. **How would they invoke this?** Reactive on every normal dictation press (Push-to-Talk or Toggle) after a prior take's teardown, after a slow model-install/recovery preflight, or after waking their Mac from sleep/lock.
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

All seven personas (Priya, Marcus, Diana, Dr. Vasquez, Aaron, Meera, Frank) unanimously want zero false "microphone not responding" lockouts and zero main-thread UI stalls; none want a new setting or changed notice wording. Bluetooth headset users (Marcus, Diana) specifically require that healthy Bluetooth HFP/SCO teardowns (typically 150-600 ms) remain strictly sequential before the next open so Bluetooth SCO profiles do not collide; the age-based 1.0 s grace window satisfies this with zero tension against built-in mic users (Priya, Frank) who need >1.0 s stuck releases never to block new starts.

---

## 0. TL;DR

Production telemetry from `v2.6.1` and `v2.6.2` (`34,989` starts across `12` Sentry `ENVIOUSWISPR-9G` events / `3` installs and `11` `microphone_release` timeouts across `6` installs, all on macOS 27.x built-in mics) proves three concrete causes behind false "microphone not responding" failures: (1) 100% of `v2.6.2` `microphone_release` timeouts hang in `AudioOutputUnitStop` for macOS's exact 15.0 s `HALC_ProxyIOContext` StopIO timeout (`15,018-15,073 ms`), wedging the single serial `AudioUnitLane` and refusing every subsequent dictation press until app relaunch (`AudioCaptureManager.route.lane_wedged`, 10/12 Sentry events); (2) `MicrophoneStartBudget` (5 s) starts before non-microphone preflight awaits (`isSelectedModelInstalled`, `warmUpFromCache`, `makeSessionConfig`), causing false `HALDeviceInputSource.prepare.timed_out` with 0 `read_stuck` rows (User C), while telemetry-only `route_resolve` / `default_input_uid` sit on `AudioUnitLane` and four `@MainActor` sites still call synchronous CoreAudio reads; and (3) warm AUHAL units are never retired on system sleep/screen lock or `coreaudiod` restart/`IOStoppedAbnormally`, while `HALCaptureLivenessFlag` is shared across `rebuild()`. This LARGE-tier plan decouples retirement onto a dedicated serial `retireQueue` with an age-based 1.0 s healthy-path grace window, max-4 unretired-unit safety cap, timeout-only skip of stacked `Uninitialize`/`Dispose`, preflight budget shifting, cached `AudioDeviceSnapshot` elimination of `route_resolve`/`default_input_uid` and `@MainActor` HAL calls, proactive stale-unit hygiene, and `OSStatus`/`OpenResult` recovery telemetry — validated against locked production and local unmodified-`main` baselines.

---

## 1. Problem

### 1.1 Production Forensic Evidence (`v2.6.1` + `v2.6.2`)

Locked production baseline artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md` (window `2026-11-20 18:58:00 UTC` to `2026-11-28 20:30:00 UTC`, macOS prod, dev & Android excluded; audio analysis artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132117-4934-audio-analysis-9cb9/analysis.md`; CoreAudio research artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-150745-4934-coreaudio-research-e0b9/REPORT.md`).

1. **Stuck `AudioOutputUnitStop` wedges the entire audio-unit lane (10/12 `ENVIOUSWISPR-9G` events):**
   - Across `v2.6.1 + v2.6.2` (`34,989` starts), `11` `microphone_release` `timed_out` rows hit `6` installs (`0.314 / 1k` starts). `6/6` installs are on macOS 27.x + `built_in` mic.
   - `100%` of `v2.6.2` `microphone_release` timeouts (`2/2` installs after PR `#5011` instrumentation) name **`release_step = "stop"`** (`AudioOutputUnitStop`).
   - All `6/6` recovered episodes returned in **`15,018–15,073 ms`** — the exact 15.0 s macOS `HALC_ProxyIOContext` StopIO Mach-IPC timeout (remaining `5/11` quit before 15 s).
   - Because `AudioUnitLane.shared` (`Sources/EnviousWisprAudio/AudioUnitLane.swift:214`) runs `retire`, `open`, and `run` on ONE serial `DispatchQueue`, a single 15 s `AudioOutputUnitStop` sets `state.running.exceeded = true` at 5 s and rejects every subsequent press with `.wedged` (`AudioCaptureManager.route.lane_wedged`) — User A (`01a19967`, M3 MBA 8 GB, macOS `27.2.1`, `built_in`, `warmEnginePolicy = .off`) hit this `10` times and had to relaunch the app repeatedly.
   - By `warm_engine_policy` (per `1k` gap-estimated teardowns): `off` = `1.462 / 1k` (`8/5,473`, excl. User A `0.621 / 1k`), `seconds10` = `0.298 / 1k` (`1/3,356`), `seconds30` = `0.119 / 1k` (`2/16,742`).

2. **Built-in mic false notices from preflight budget drain & telemetry-only lane reads (User C + install `01a02dc1`, `#4631`):**
   - **User C (`01a1fc2c`, `v2.6.2`, `built_in`, PTT):** hit `HALDeviceInputSource.prepare.timed_out` in `3.084 s` (Sentry) / `1.620 s` (PostHog) with **zero** `audio.core_audio_read_stuck` rows. Why: `RecordingStarter.swift:398` stamps `pressOrigin` before `await isSelectedModelInstalled()` (`:481`), `RecordingSessionKernel.preWarm` awaits `adapter.warmUpFromCache()` (`:1563`), and `RecordingStarter.swift:597` / `:859` awaits `makeSessionConfig(armRecovery: true)`. Non-microphone preflight work consumed 2–3.5 s of the 5 s `MicrophoneStartBudget` before `AudioOutputUnitStart` ever ran.
   - **Install `01a02dc1` (`v2.6.1`, `built_in`, `warm=off`):** hit `pipeline.failed{mic_not_responding}` from a 1 s `microphone_probe` timeout (recovered in `3,060 ms`, dictated successfully 12 s later). `route_resolve` (`AudioCaptureManager.swift:1291`) runs on `AudioUnitLane.shared` before every start solely to read the default *output* device for telemetry (it always returns `.halDeviceInput`), and `default_input_uid` (`HALDeviceInputSource.swift:857`) runs on `AudioUnitLane.shared` on every capture start solely for optional stall-watchdog diagnostics.
   - **Four `@MainActor` synchronous CoreAudio reads remain:** `AudioCaptureFailureExtras.swift:20` (called synchronously on MainActor inside the `micNotResponding` failure reporter itself!), `ResolvedRouteTransports.swift:61-129` (called synchronously on MainActor by `AudioCaptureManager.adoptRouteDecision` `:350` and `refreshResolvedRoute` `:358`, calling `transportLabel(forUID:)` which enumerates `allInputDevices()`), `KernelLifecycleTelemetrySink.swift:1140`, and `RecordingSessionKernel.swift:4284, 4711`.

3. **Stale-unit & concurrent-retire hygiene gaps:**
   - `HALCaptureLivenessFlag` (`HALDeviceInputSource.swift:569`) is an instance property shared across `rebuild()` instead of scoped per `HALUnitResources`, and `HALRenderContext.drainAndForward()` (`:270`) calls `liveness.markReceived()` without re-checking `!stopped.isSet()` after `forward()` — a latent race once `retireQueue` runs concurrently with a fresh `open`.
   - `HALUnitResources.retire()` (`:2221-2237`) removes HAL device listeners *before* `AudioOutputUnitStop` + `Dispose` instead of after.
   - Zero handlers exist anywhere in `Sources/` for system sleep (`NSWorkspace.willSleepNotification`), display sleep (`NSWorkspace.screensDidSleepNotification`), screen lock (`com.apple.screenIsLocked`), `kAudioHardwarePropertyServiceRestarted` (`coreaudiod` restart), or `kAudioDevicePropertyIOStoppedAbnormally`, allowing stale warm AUHAL handles to survive across sleep/daemon restarts and trigger 15 s StopIO hangs on subsequent teardown.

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
   - Age-based **1.0 s healthy-path grace window** (`retireStartedAt + 1.0 s`) before `open` proceeds, keeping healthy built-in, USB, Continuity, and Bluetooth HFP/SCO teardowns 100% sequential while imposing **0 ms wait** once an in-flight retire is >= 1.0 s old.
   - Strict **max-4 unretired-unit safety cap** (`inFlightRetires + permanentlyUnretiredUnits < 4`) gating `.open` admission.
   - Bounded quit barrier (`stopSynchronously(deadline:)`) waiting for both any in-flight abandoned open and `retireQueue` within the single termination deadline.
   - Late open disposals (`disposeLate`) and failed-open cleanups (`failedOpenError` from `HALUnitNative.open`) routed onto `retireQueue`, never blocking `openQueue`.
   - Skip stacked `AudioUnitUninitialize` + `AudioComponentInstanceDispose` **only** when `AudioOutputUnitStop` returns a timeout status (`ETIMEDOUT` `60` or `MACH_RCV_TIMED_OUT` `0x10004003`), keeping callback storage intact (`stop == noErr && dispose == noErr`) and preserving full disposal on hot-unplug errors (`!dev`, `!obj`, `-50`).
2. **Eliminate both built-in-mic false-notice classes and all remaining `@MainActor` HAL reads:**
   - Shift `MicrophoneStartBudget` past non-microphone preflight awaits (`isSelectedModelInstalled`, `warmUpFromCache`, `makeSessionConfig`) on both PTT (`start()`) and Toggle (`toggle(source:)`) while preserving `isStartAbandoned` refusal semantics.
   - Remove telemetry-only `route_resolve` and diagnostic-only `default_input_uid` from `AudioUnitLane.shared`.
   - Extend `AudioDeviceSnapshot` (`CoreAudioQueryLane`) with `defaultInputDeviceUID`, `defaultOutputDeviceID`, and `defaultOutputDeviceTransport`, and route `CaptureRouteResolver`, `ResolvedRouteTransports`, `HALDeviceInputSource` stall watchdog, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, and `RecordingSessionKernel` through that single cached snapshot authority — zero synchronous CoreAudio reads on `@MainActor`.
3. **Proactive stale-unit hygiene:**
   - Scope `HALCaptureLivenessFlag` per `HALUnitResources` and guard `drainAndForward()` `:270` on `!stopped.isSet()`.
   - Reorder `HALUnitResources.retire()` to run `AudioObjectRemovePropertyListenerBlock` after `AudioOutputUnitStop` + `AudioUnitUninitialize` + `AudioComponentInstanceDispose`.
   - Tear down idle warm AUHAL units on system sleep (`willSleepNotification`), display sleep (`screensDidSleepNotification`), and screen lock (`com.apple.screenIsLocked`).
   - Subscribe to `kAudioHardwarePropertyServiceRestarted` (`coreaudiod` restart) and `kAudioDevicePropertyIOStoppedAbnormally` (per-device abnormal IO stop) off MainActor, retiring stale warm units immediately or interrupting dead active captures cleanly.
4. **Slow-recovery telemetry:**
   - Emit `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose` (on `microphone_release` `recovered`) and `open_outcome`, `open_step`, `open_os_status` (on `microphone_start` `recovered`) on `audio.core_audio_read_stuck` + Sentry `core_audio_lane` breadcrumb; update `scripts/telemetry-emitter-registry.txt` (row 31) and `.claude/knowledge/posthog-events.md` (row 13).
5. **Before/After Baseline Comparison Protocol:**
   - Lock production (`PROD-BASELINE-SCOREBOARD.md`) and local (`baseline-before.md`) baselines and define exact post-fix pass/fail comparison gates.
6. **Chunked Build Map:**
   - Deliver a 5-chunk build plan with strictly disjoint file ownership per chunk and zero edits to `Project.swift` `criticalTestSources` or `EnviousWispr-Critical`.

### 2.2 Non-goals

- Do NOT change `AudioUnitLane.openLimit` (stays `5 s`), `retireLimit` (stays `5 s`), `readLimit` (stays `1 s`), or `MicrophoneStartBudget.duration` (stays `5 s`).
- Do NOT change user-facing copy or localizations for `TerminalNoticeReason.micNotResponding`.
- Do NOT add settings, toggles, or UI surfaces.
- Do NOT rewrite capture onto `CoreAudioProcessTap` or re-introduce an audio XPC helper.
- Do NOT touch `Project.swift` `criticalTestSources` or modify `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.
- Do NOT change `warmEnginePolicy` defaults or stop-sound behavior.

---

## 2.5 Grounding brief (MANDATORY before §3 Design)

### 1. Trace producer → owner → consumer end to end

**Path A — Microphone open & retire serialization (`AudioUnitLane`):**
1. **Producer:** User hotkey press enters `@MainActor RecordingStarter.start()` (`Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingStarter.swift:392`) or `toggle(source:)` (`:750`) -> `KernelDictationDriver` -> `RecordingSessionKernel.preWarm` (`Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:1541`) / `runForwardPath` (`:1630`) -> `AudioCaptureManager.preWarm` (`Sources/EnviousWisprAudio/AudioCaptureManager.swift:1076`) / `startEnginePhase` (`:453`).
2. **Owner:** `AudioCaptureManager.resolveSource(deadline:)` (`:1322`) resolves route (`laneRouteDecision` `:1286`, currently submitting `"route_resolve"` to `AudioUnitLane.shared`), checks warm reuse (`isRunningOnLane` `:1355`, `warmBindCompatibleOnLane` `:1381`), and constructs `HALDeviceInputSource` (`:1458`). `HALDeviceInputSource.prepare()` (`Sources/EnviousWisprAudio/HALDeviceInputSource.swift:1307`) submits `"microphone_start"` via `lane.open(...)` on `AudioUnitLane.shared`. On stop/idle-teardown (`AudioCaptureManager.performEngineTeardown` `:1189` -> `source.rebuild()` -> `HALDeviceInputSource.teardownUnit()` `:1402` -> `queueRelease` `:1122`), `HALUnitResources.retire(progress:)` (`:2216`) runs on `AudioUnitLane.shared` via `lane.retire(...)`. At app quit, `WisprBootstrapper.applicationWillTerminate()` (`Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:4165`) -> `meetingCoordinator.prepareForTermination(deadline:)` (`:4184`) -> `MeetingRecorder` (`Sources/EnviousWisprAudio/MeetingRecorder.swift:857`) -> `HALDeviceInputSource.stopSynchronously(deadline:)` (`:961`) -> `lane.retireAndWait(deadline:)` (`Sources/EnviousWisprAudio/AudioUnitLane.swift:308`).
3. **Consumer:** `AudioUnitLane.Hooks` installed at launch (`WisprBootstrapper.swift:316`) via `AudioUnitLaneReporting.hooks()` (`Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift:82`) -> `TelemetryService.shared.coreAudioReadStuck(...)` (`Sources/EnviousWisprServices/TelemetryService.swift:792`) -> Sentry breadcrumb (`core_audio_lane` / `read_stuck`) + PostHog `audio.core_audio_read_stuck`. Failures bubble as `AudioError.microphoneNotResponding(source:)` to `RecordingStarter.swift:559` (preWarm) or `RecordingSessionKernel.swift:1760/1824` (in-session) -> `TerminalNoticeReason.micNotResponding` + `AudioCaptureFailureExtras.build(...)` (`Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift:6`) -> Sentry `ENVIOUSWISPR-9G` + PostHog `pipeline.failed` + `dictation.terminal`.

**Path B — Cached HAL device facts (`AudioDeviceSnapshot` -> `AudioCaptureManager` / Pipeline):**
1. **Producer:** CoreAudio system/device events fire `AudioDeviceMonitor` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:537`) and `AudioSystemEventReporter` (`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift:109`, wired to `requestDeviceRefresh` at `AppLifecycleCoordinator.swift:411`).
2. **Owner:** `AudioDeviceList.requestRefresh()` (`Sources/EnviousWisprAppKit/App/AudioDeviceList.swift:84`) runs `AudioDeviceSnapshotReader.read()` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:739`) on `CoreAudioQueryLane` (off MainActor, isolated from `AudioUnitLane`) and stores `snapshot: AudioDeviceSnapshot?` on `@MainActor AudioDeviceList` (`:16`).
3. **Consumer (planned):** `WisprBootstrapper` wires `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshot }`. `AudioCaptureManager` feeds that snapshot synchronously into `CaptureRouteResolver.resolve(preferredInputDeviceUID:snapshot:)`, `ResolvedRouteTransports.derive(..., snapshot:)`, `HALDeviceInputSource.cachedDefaultInputDeviceUID`, and `AudioCaptureInterface.cachedSystemDefaultInputDeviceUID`, which replaces all 4 `@MainActor` `AudioDeviceEnumerator.defaultInputDeviceUID()` calls (`AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`) and `HALDeviceInputSource.swift:857`.

**Path C — Sleep/lock & CoreAudio daemon/device abnormal stop:**
1. **Producer:** macOS `NSWorkspace.willSleepNotification`, `NSWorkspace.screensDidSleepNotification`, `DistributedNotificationCenter("com.apple.screenIsLocked")`, CoreAudio `kAudioHardwarePropertyServiceRestarted` (system object), and `kAudioDevicePropertyIOStoppedAbnormally` (bound input device).
2. **Owner:** `AppLifecycleCoordinator` (`Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift`) owns workspace/distributed notification tokens (removed in `runWillTerminate()`); `AudioSystemEventReporter` (`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift`) owns system-object HAL listeners (removed in `deinit`); `HALUnitNative` / `HALUnitResources` (`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`) owns per-device HAL listeners (removed in `HALUnitResources.retire()`).
3. **Consumer:** `AudioCaptureManager.tearDownWarmEngineForSystemSleep()` (retires idle warm unit), `AudioCaptureManager.handleAudioServiceRestarted()` (retires idle warm unit or interrupts live capture with `.engineLost`), and `HALDeviceInputSource.handleIOStoppedAbnormally(deviceID:generation:)` (retires idle warm unit or interrupts live capture with `.engineLost`).

### 2. Find the existing authority before proposing one

- **Audio-unit serialization:** `AudioUnitLane` (`Sources/EnviousWisprAudio/AudioUnitLane.swift:31`) is the sole owner of AUHAL open/probe/retire serialization; we extend it with a second internal serial `retireQueue` rather than introducing a second lane type.
- **Cached CoreAudio device inventory:** `AudioDeviceSnapshot` / `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:621, 709`) + `AudioDeviceList` (`Sources/EnviousWisprAppKit/App/AudioDeviceList.swift:13`) on `CoreAudioQueryLane` already own off-main cached HAL device reads; we extend `AudioDeviceSnapshot` with 3 fields instead of creating a second cache.
- **System-object CoreAudio listeners:** `AudioSystemEventReporter` (`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift:40`) already owns `kAudioHardwarePropertyDefaultInputDevice` & `kAudioHardwarePropertyDefaultOutputDevice` on `kAudioObjectSystemObject` and already receives `audioCapture` + `onAudioDeviceEvent`; we add `kAudioHardwarePropertyServiceRestarted` there.
- **Per-device CoreAudio listeners:** `HALUnitNative` (`Sources/EnviousWisprAudio/HALDeviceInputSource.swift:2022-2084`) already owns `kAudioDevicePropertyDeviceIsAlive`, `kAudioDevicePropertyStreamFormat`, and `kAudioDevicePropertyNominalSampleRate` on `deviceID` via `HALUnitResources.addListener`; we add `kAudioDevicePropertyIOStoppedAbnormally` there.
- **Sleep/screen-lock observers:** Negative capability grep below proves **no existing owner** observes `willSleepNotification`, `screensDidSleepNotification`, or `com.apple.screenIsLocked`. `AppLifecycleCoordinator` already owns process-lifecycle observer installation (`runDidFinishLaunching`) and cleanup (`runWillTerminate`), so it is the existing lifecycle authority (no new coordinator proposed).

### 3. Read prior attempts and live direction

- **PR `#4628` (`docs/feature-requests/issue-4601-2026-11-15-mic-start-release-off-main.md`):** Moved AUHAL open/probe/retire off `@MainActor` onto `AudioUnitLane.shared`, added `HALUnitResources` single-owner teardown (`stop == noErr && dispose == noErr` callback-storage safety rule), and introduced `MicrophoneStartBudget` (`5 s`). Settled decisions that remain binding: never block `@MainActor` on CoreAudio; never free `HALRenderContext` / `scratch` unless `stop == noErr && dispose == noErr`; keep `openLimit = 5 s` and `micNotResponding` copy unchanged.
- **PR `#5011` (`docs/feature-requests/issue-4934-2026-11-26-release-stuck-step.md`, shipped in `v2.6.2`):** Added `ReleaseStep` (`ReleaseProgress`) and `refused_while_stuck` to `audio.core_audio_read_stuck`. Proved in production that 100% (2/2) of `v2.6.2` stuck releases hang in `release_step = "stop"` (`AudioOutputUnitStop`) for ~15 s.
- **Gate 1 founder decision (2026-11-28):** Approved all 4 technical pillars + mandatory before-vs-after baseline comparison protocol + Chunked Build Map; folded `#4631` (built-in false `mic_not_responding`) into `#4934`.

### 4. Name the lifecycle, trust, and process boundaries a naive design would miss

| Boundary | Current behavior | Planned behavior |
|---|---|---|
| `retireQueue` vs `openQueue` ordering (healthy BT/USB vs stuck StopIO) | Single serial queue: 15 s hung `AudioOutputUnitStop` wedges every `open` until app relaunch | Separate serial `retireQueue`; `.open` waits at most `retireGraceWindow` (1.0 s from head retire's start/enqueue), so healthy teardowns (<1 s) stay 100% sequential while stuck retires (>=1 s) impose 0 ms wait |
| Unbounded zombie AUHALs vs safety cap | Serial lane refused after 1 stuck retire | `maxUnretiredUnits = 4` counts `inFlightRetires + permanentlyUnretiredUnits` (units whose `dispose` was skipped or failed); 5th `.open` fails closed with `.wedged` |
| Quit (`applicationWillTerminate`) during stuck open or stuck retire | Single queue barrier in `retireAndWait(deadline:)` | Barrier checks if an `.open` is active on `queue` (chains `queue` -> `retireQueue` so late open's `disposeLate` is also covered) or posts directly to `retireQueue`, all under the single shared `deadline` |
| `AudioOutputUnitStop` timeout vs hot-unplug error | Always calls `Uninitialize` + `Dispose` even after 15 s StopIO timeout (stacking more 15 s hangs on `retireQueue`) | Skips `Uninitialize` + `Dispose` **only** when `stopStatus == ETIMEDOUT (60)` or `MACH_RCV_TIMED_OUT (0x10004003)`; hot-unplug errors (`!dev`, `!obj`, `-50`) still dispose normally; callback storage stays leaked whenever `!(stop == noErr && dispose == noErr)` |
| `MicrophoneStartBudget` preflight shift vs `isStartAbandoned` | `pressOrigin` stamped before `isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig`, draining 5 s budget | Shift deadline by each non-mic await duration **only when** `!audioCapture.isStartAbandoned(startDeadline: deadline)` — preserves abandonment proof (`pressOrigin + shift <= now <= startsAbandonedAt`) |
| Stale retiring consumer thread vs new unit's `captureLiveness` | `HALCaptureLivenessFlag` lives on `HALDeviceInputSource`, shared across `rebuild()` | Per-`HALUnitResources` `HALCaptureLivenessFlag` + `!stopped.isSet()` guard before `liveness.markReceived()` in `drainAndForward()` |
| Snapshot unavailable at cold launch (`AudioDeviceSnapshot == nil`) | Synchronous HAL reads on MainActor / `AudioUnitLane` | Pure fallback (`btOutputActive = false`, `outputTransport = "unknown"`, `defaultInputDeviceUID = nil`); capture still opens `.halDeviceInput` with zero HAL calls on MainActor |
| `coreaudiod` restart / sleep / abnormal IO stop while recording vs idle | Unobserved; stale warm AUHAL lingers across sleep/restart | Sleep/lock retires idle warm unit only (`!isCapturing && startsInFlight == 0`); `ServiceRestarted` & `IOStoppedAbnormally` retire idle warm unit OR interrupt active capture via `.engineLost` (generation-guarded) |

### 5. Prove the high-risk premises (code-reality evidence)

All commands below were executed verbatim in the worktree at HEAD `1dbbdbf51`.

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

$ grep -En "func adoptRouteDecision|func refreshResolvedRoute|func laneRouteDecision|func resolveSource|func performEngineTeardown|func scheduleWarmEngineTeardown|func abortPreWarm|func preWarm\(|func startEnginePhase\(|func abandonPendingStart\(" Sources/EnviousWisprAudio/AudioCaptureManager.swift
342:  private func adoptRouteDecision(
356:  private func refreshResolvedRoute(actualBoundTransport: String?) {
453:  public func startEnginePhase(startDeadline: ContinuousClock.Instant) async throws {
1008:    func resolveSourceForTesting(
1076:  public func preWarm(startDeadline: ContinuousClock.Instant) async throws {
1124:  public func abortPreWarm() {
1132:  public func abandonPendingStart() {
1159:  private func scheduleWarmEngineTeardown() {
1189:  private func performEngineTeardown() {
1286:  private func laneRouteDecision(
1322:  private func resolveSource(deadline: ContinuousClock.Instant) async throws -> (

$ grep -En "struct AudioDeviceSnapshot|enum AudioDeviceSnapshotReader|defaultOutputDeviceID|defaultInputDeviceUID|defaultInputDeviceID" Sources/EnviousWisprAudio/AudioDeviceManager.swift
232:  public static func defaultInputDeviceID() -> AudioDeviceID? {
287:  public static func defaultInputDeviceUID() -> String? {
308:  public static func defaultOutputDeviceID() -> AudioDeviceID? {
621:package struct AudioDeviceSnapshot: Sendable, Equatable {
709:package enum AudioDeviceSnapshotReader {
717:    package var defaultInputDeviceID: @Sendable () -> AudioDeviceID?
740:    let defaultID = reads.defaultInputDeviceID()
817:    defaultInputDeviceID: { defaultInputDeviceID() }

$ grep -En "let readForOperation|func hooks|func report|func coreAudioReadStuck" Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift Sources/EnviousWisprServices/TelemetryService.swift
Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift:12:  static func hooks() -> CoreAudioQueryLane.Hooks {
Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift:45:  static func report(
Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift:70:  static let readForOperation: [String: CoreAudioReadTelemetry.Read] = [
Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift:82:  static func hooks() -> AudioUnitLane.Hooks {
Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift:116:  static func report(
Sources/EnviousWisprServices/TelemetryService.swift:792:  package func coreAudioReadStuck(
```

**2. Every module-import claim respects `Package.swift` dependency direction:**
```
$ grep -A8 'name: "EnviousWisprAudio"' Package.swift
      name: "EnviousWisprAudio",
      dependencies: [
        "EnviousWisprCore",
        "FluidAudio",
        "CWebRTCAEC",
      ],
      path: "Sources/EnviousWisprAudio"
    ),

$ grep -A8 'name: "EnviousWisprServices"' Package.swift
      name: "EnviousWisprServices",
      dependencies: [
        "EnviousWisprCore",
        "EnviousWisprObservabilityCore",
        .product(name: "PostHog", package: "posthog-ios"),
        .product(name: "Sentry", package: "sentry-cocoa"),
      ],
      path: "Sources/EnviousWisprServices",

$ grep -A8 'name: "EnviousWisprPipeline"' Package.swift
      name: "EnviousWisprPipeline",
      dependencies: [
        "EnviousWisprCore",
        "EnviousWisprASR",
        "EnviousWisprAudio",
        "EnviousWisprLLM",

$ grep -A8 'name: "EnviousWisprAppKit"' Package.swift
      name: "EnviousWisprAppKit",
      dependencies: [
        "EnviousWisprCore",
        "EnviousWisprStorage",
        "EnviousWisprModelDelivery",
        ... (depends on EnviousWisprAudio, EnviousWisprPipeline, EnviousWisprServices)

$ git grep -n "import AppKit" Sources/EnviousWisprAudio/ || echo "NONE"
NONE
```
No new module dependency edges are added. `EnviousWisprAudio` stays AppKit-free and telemetry-free (AppKit sleep/lock observers live in `AppLifecycleCoordinator`, telemetry mapping lives in `CoreAudioLaneReporting`).

**3. Process/initialization boundary verified:**
```
$ git grep -n "AudioUnitLane\.shared\.installHooks\|audioDeviceList = AudioDeviceList\|audioCaptureManager = AudioCaptureManager" Sources/EnviousWisprAppKit/
Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:316:    AudioUnitLane.shared.installHooks(AudioUnitLaneReporting.hooks())
Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:320:    let audioDeviceList = AudioDeviceList(lane: coreAudioLane, choices: microphoneChoices)
Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift:359:    let audioCaptureManager = AudioCaptureManager()
```
Capture, `AudioUnitLane.shared`, `AudioDeviceList`, `AppLifecycleCoordinator`, and `AudioSystemEventReporter` all run in-process in the host app (`WisprBootstrapper`).

**4. Constants / literals / remaining `@MainActor` `defaultInputDeviceUID()` call sites verified:**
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
Confirmed: zero handlers exist anywhere in `Sources/` for any of these five signals.

**6. Architecture Definition of Done (LARGE tier):**
- Affected responsibilities: `AudioUnitLane` (two-queue isolation + grace window + cap), `HALUnitResources` / `HALDeviceInputSource` (per-unit liveness, timeout-only skip, listener reorder, abnormal IO stop), `AudioDeviceSnapshot` (cached default input UID + default output transport), `AudioCaptureManager` (snapshot-backed route/transports + sleep/service-restart hooks), `RecordingStarter` / `RecordingSessionKernel` (preflight budget shift), `AppLifecycleCoordinator` / `AudioSystemEventReporter` (sleep/lock + service-restarted forwarding), `CoreAudioLaneReporting` / `TelemetryService` (slow-recovery details).
- Zero new dependency edges; zero additions to `AppState`; zero new coordinators/managers.

---

## 3. Design

### 3.1 Pillar 1 — Decoupled serial `retireQueue` in `AudioUnitLane` + timeout-only skip in `HALUnitResources`

#### A. Two serial queues in `AudioUnitLane` (`Sources/EnviousWisprAudio/AudioUnitLane.swift`)

Replace single-queue serialization of `retire` ahead of `open`/`read` with two serial GCD queues sharing one `OSAllocatedUnfairLock<State>`:
- `queue: DispatchQueue` (`label`, QoS `.userInitiated`): executes `.open` and `.read(_)` jobs only.
- `retireQueue: DispatchQueue` (`"\(label).retire"`, QoS `.userInitiated`): executes `.retire` jobs (unit retirements, `disposeLate`, `failedOpenError` cleanups, quit barriers) only.

Constants:
- `package static let readLimit: Duration = .seconds(1)` (unchanged)
- `package static let openLimit: Duration = .seconds(5)` (unchanged)
- `package static let retireLimit: Duration = .seconds(5)` (unchanged)
- `package static let retireGraceWindow: Duration = .seconds(1)` (**new**)
- `package static let maxUnretiredUnits: Int = 4` (**new**)

`State` tracks both queues independently:
- Open/read queue state: `outstanding: [UInt64: Job]`, `running: Job?`, `isOpenQueueWedged: Bool { running?.exceeded == true }`.
- Retire queue state:
  - `retireOutstanding: [UInt64: Job]`
  - `retireRunning: Job?`
  - `retireRunningStartedAt: ContinuousClock.Instant?` (stamped when head retire begins on `retireQueue`)
  - `retireOldestEnqueuedAt: ContinuousClock.Instant?` (stamped on enqueue when `retireOutstanding` transitions empty -> non-empty, updated to next oldest on finish, so a retire enqueued 1 ms before `open` still triggers the 1.0 s grace window even before `retireQueue` dequeues it)
  - `inFlightRetireUnits: Int` (incremented on unit-retire admission, decremented on finish; barriers use `countsAsUnit: false`)
  - `permanentlyUnretiredUnits: Int` (incremented when a unit retire finishes with `progress.unitDisposed == false`, i.e., `dispose` was skipped after `AudioOutputUnitStop` timeout or `dispose` returned non-`noErr`)
  - `unretiredUnitCount: Int { inFlightRetireUnits + permanentlyUnretiredUnits }`
  - `retireIdleWaiters: [UInt64: @Sendable () -> Void]` (woken when `retireOutstanding.isEmpty`)
  - `isIdle: Bool { outstanding.isEmpty && retireOutstanding.isEmpty }` (preserves `whenAvailable` / `drainForTesting()` waiting for BOTH queues!)

#### B. Admission & `isWedged` semantics

- **`read` (`.read(name)`):** Refused with `.wedged` **only** when `state.isOpenQueueWedged` is `true`. Probes do not allocate AUHAL units and are never blocked by `retireQueue` or the unretired-unit cap.
- **`open` (`.open`):** Refused with `.wedged` when:
  1. `state.isOpenQueueWedged == true` (increments `state.running?.refusedWhileStuck`), **OR**
  2. `state.unretiredUnitCount >= Self.maxUnretiredUnits` (increments `state.retireRunning?.refusedWhileStuck` when a retire is currently stuck past `retireLimit`).
  - When `retireQueue` has 1, 2, or 3 stuck retires (`unretiredUnitCount < 4`) and `openQueue` is healthy, `.open` is **ADMITTED**.
- **`isWedged` property:** Returns `state.isOpenQueueWedged || state.unretiredUnitCount >= Self.maxUnretiredUnits`.

#### C. Age-based 1.0 s healthy-path grace window on `.open`

Inside `runJob` on `queue`, for `job.operation == .open` ONLY (before starting `openLimit` timer and before invoking `work()`):
1. Under `state.withLock`:
   - If `state.retireOutstanding.isEmpty`, no wait -> proceed immediately.
   - Otherwise compute `headStart = state.retireRunningStartedAt ?? state.retireOldestEnqueuedAt ?? now()`, `age = now() - headStart`.
   - If `age >= Self.retireGraceWindow` (1.0 s) -> **0 ms wait**, proceed immediately! (Also covers newer retires queued behind an already-stuck head retire: `headStart` is the stuck head's start time, so age >= 1.0 s -> 0 ms wait.)
   - If `age < Self.retireGraceWindow`:
     - Compute `graceRemaining = Self.retireGraceWindow - age`.
     - If `let callerDeadline = job.callerDeadline`: clamp `waitDelay = min(graceRemaining, max(callerDeadline - now(), .zero))`.
     - If `waitDelay <= .zero`, skip wait (deadline check immediately catches expired caller).
     - Otherwise create a local `DispatchSemaphore(value: 0)` wrapped in a one-shot wake closure (`OSAllocatedUnfairLock<Bool>` guard so `signal()` fires at most once), store it in `state.retireIdleWaiters[job.id]` AND on `job.graceWake` (so `terminate(job)` wakes it immediately on cancel/abandon/deadline!), then release the lock.
2. Outside the lock:
   - Call `schedule(waitDelay) { wakeOnce() }` (uses the lane's injectable `schedule`, making unit tests with `ManualTimers` 100% deterministic with zero wall-clock sleeps!).
   - Block `queue` on `semaphore.wait()`.
3. Upon waking (retire drained, 1.0 s grace elapsed, or caller cancelled/abandoned/expired):
   - Under `state.withLock`, remove `state.retireIdleWaiters[job.id]` and clear `job.graceWake = nil`.
   - Re-check `job.callerGone` and `expiredDelivery(job)`: if the caller left during the grace wait, mark `.finished`, remove from `outstanding`, call `finishWaiters()`, and run **zero** native `work()`.
   - Otherwise start the `openLimit` (5 s) timer from `now()` and run `work()`.

#### D. `disposeLate`, `failedOpenError`, and quit barrier (`retireAndWait`)

- **`disposeLate` routing:** In `AudioUnitLane.submitAwaiting`, when `!handOver` on an `.open` job, BEFORE removing the open job from `state.outstanding` (so `isIdle` cannot flicker `true`), enqueue `disposeLate(value)` onto `retireQueue` via `submitDetached("microphone_release", countsAsUnit: false)` (or in `HALDeviceInputSource.prepare`, `disposeLate` calls `guard let resources = handoff.take() else { return }; let p = ReleaseProgress(); lane.retire(progress: p) { resources.retire(progress: p) }` — to avoid double-hop and ensure `countsAsUnit: true` + `ReleaseProgress` only when a unit actually exists, `AudioUnitLane.submitAwaiting` runs `disposeLate(value)` inside a lightweight `retireQueue` task tracked in `retireOutstanding` with `countsAsUnit: false` when `operation == .open`, while `HALDeviceInputSource.prepare` passes `handoff.take()` straight into `resources.retire(progress:)` on `retireQueue` OR exposes `disposeLate: { _ in guard let u = handoff.take() else { return }; lane.retire(progress: p) { u.retire(progress: p) } }`! Let's pick ONE clean single-hop mechanism:
  - **Chosen single-hop mechanism:** `AudioUnitLane.open` adds optional `disposeProgress: ReleaseProgress? = nil` and runs `disposeLate(value)` directly on `retireQueue` as a tracked `retire` job (with `countsAsUnit: true` if `disposeProgress != nil` else `false` — or even cleaner, `open` invokes `disposeLate(value)` on `queue` ONLY as a fast dispatcher when `HALDeviceInputSource` calls `lane.retire(...)`? Wait: if a test passes a blocking `disposeLate` directly to `lane.open(...)`, running `disposeLate(value)` on `retireQueue` guarantees `queue` is NEVER blocked even for direct callers!). Therefore: `AudioUnitLane.open` ALWAYS dispatches `disposeLate(value)` onto `retireQueue` (before removing the open job from `outstanding`, under `state.withLock`, as a tracked retire job using `retireLimit` + optional `lateDisposeProgress`!), and `HALDeviceInputSource.prepare` passes `lateDisposeProgress: ReleaseProgress()` so `handoff.take()?.retire(progress: lateDisposeProgress)` executes directly on `retireQueue` with ONE hop, full `ReleaseStep` tracking, and `unretiredUnitCount` accounting (decremented immediately if `handoff.take()` was nil because `open` failed or quit already took it).
- **`failedOpenError` routing:** Add `retireOnLane: @Sendable (HALUnitResources) -> Void` to `HALUnitNative.OpenRequest` (wired by `HALDeviceInputSource.prepare` to enqueue `resources.retire(progress:)` on `lane`'s `retireQueue`). `HALDeviceInputSource.failedOpenError(retiring:failure:retire:)` defaults `retire` to `{ $0.retire() }` (keeping `HALUnitOwnershipTests.failedOpenKeepsSetupFailure` synchronous and green), while `HALUnitNative.open` passes `request.retireOnLane` so failed-open cleanup NEVER blocks `openQueue`.
- **Quit barrier (`retireAndWait(deadline:)`):**
  - Under `state.withLock`: check whether any `.open` job is currently queued or running on `queue` (`hasInFlightOpen = state.outstanding.values.contains { $0.operation == .open }`).
  - If `!hasInFlightOpen`: enqueue the barrier closure `{ work(); done.signal() }` directly on `retireQueue` (`countsAsUnit: false`, no `retireLimit` telemetry).
  - If `hasInFlightOpen`: enqueue a lightweight hop on `queue` that, once all in-flight opens complete (and enqueue any `disposeLate` onto `retireQueue` before returning), enqueues `{ work(); done.signal() }` onto `retireQueue`!
  - Wait on `done.wait(timeout: .now() + Self.seconds(remaining))` against the single shared `deadline`.
  - Preserves ALL four quit tests in `HALSourceLaneReadTests.swift` (`quitHealthyReleaseFinishes`, `quitExpiredWaitKeepsTheRelease`, `quitAfterHandoverBeforeCommit`, `quitDuringStuckOpen`)!

#### E. Skip stacked `Uninitialize`/`Dispose` ONLY on `AudioOutputUnitStop` timeout (`HALDeviceInputSource.swift`)

In `HALUnitResources`:
```swift
static let machRcvTimedOut: OSStatus = 0x1000_4003 // MACH_RCV_TIMED_OUT
static func isStopTimeoutStatus(_ status: OSStatus) -> Bool {
  status == OSStatus(ETIMEDOUT) || status == Self.machRcvTimedOut
}
```
In `HALUnitResources.retire(progress:)`:
1. `context?.stopped.set()` (first, before any native call).
2. If `stage >= .started`: `progress?.mark(.stop)`; `stopStatus = native.stop(unit)`.
3. Check `let stopTimedOut = stopStatus.map(Self.isStopTimeoutStatus) ?? false`.
4. If `!stopTimedOut`:
   - If `stage >= .initialized`: `progress?.mark(.uninitialize)`; `uninitializeStatus = native.uninitialize(unit)`.
   - `progress?.mark(.dispose)`; `disposeStatus = native.dispose(unit)`.
   Else (`stopTimedOut == true`):
   - **Skip** `native.uninitialize` and `native.dispose` (`uninitializeStatus = nil`, `disposeStatus = nil`, `skippedDispose = true`).
5. Listener removal runs **after** stop/dispose (Pillar 3 item 2 below):
   - If `!listeners.isEmpty`: `progress?.mark(.listenerRemoval)`; remove all listeners.
6. `progress?.mark(.cleanup)`.
7. `let safe = (stopStatus ?? noErr) == noErr && disposeStatus == noErr` (always `false` when `stopTimedOut == true`, so callback storage `unmanaged` + `scratch` is kept until process exit — zero UAF risk!).
8. Signal `context?.semaphore.signal()`, release storage only if `safe`, clear `consumerThread = nil`.
9. Record final detail into `progress?.recordResult(stop: stopStatus, uninitialize: uninitializeStatus, dispose: disposeStatus, skippedDispose: stopTimedOut, unitDisposed: disposeStatus == noErr)`.
   - On `stopTimedOut == true` or `disposeStatus != noErr`: `unitDisposed == false`, so `AudioUnitLane` increments `permanentlyUnretiredUnits` toward the max-4 cap.
   - On hot-unplug (`!dev`, `!obj`, `-50`): `isStopTimeoutStatus` is `false`, so `Uninitialize` + `Dispose` still run (preserving `HALUnitOwnershipTests.unsafeRetirementKeepsStorage` and fast hot-unplug disposal).

---

### 3.2 Pillar 2 — Eliminate built-in-mic false notices + `@MainActor` HAL stalls

#### A. `MicrophoneStartBudget` preflight accounting (`RecordingStarter.swift`, `RecordingSessionKernel.swift`)

Adopt the exact abandonment-safe deadline-shift idiom already proven in `RecordingSessionKernel.swift:1708-1710`:
```swift
private func shiftBudget(_ deadline: inout ContinuousClock.Instant, past start: ContinuousClock.Instant) {
  if !audioCapture.isStartAbandoned(startDeadline: deadline) {
    deadline += ContinuousClock.now - start
  }
}
```
Proof that `isStartAbandoned` (`startDeadline - 5s <= startsAbandonedAt`) stays sound across shifts:
- If `abandonPendingStart()` fired at `t_ab` BEFORE the shift (`t0 <= t_ab <= t2`), then at `t2` `deadline - 5s == t0 <= t_ab`, so `isStartAbandoned` is `true` and no shift occurs -> `requireNotAbandoned` still refuses the start.
- If `abandonPendingStart()` fires AFTER the shift (`t3 >= t2`), then after shifting by `(t2 - t1)` where `t1 >= t0`, `newDeadline - 5s == t0 + (t2 - t1) <= t2 <= t3 == startsAbandonedAt`, so `isStartAbandoned` still returns `true`!

Apply at all three non-mic preflight awaits:
1. **`RecordingStarter.start()` (`RecordingStarter.swift:398, 480-493, 536, 597-625`):**
   - Mint `var microphoneStartDeadline = MicrophoneStartBudget.deadline(from: pressOrigin)` at `:398`.
   - After `await isSelectedModelInstalled()` (`:481`): shift `microphoneStartDeadline` past `installationGateEntered`.
   - Pass `microphoneStartDeadline` to `active.handle(event: .preWarm(microphoneStartDeadline: microphoneStartDeadline))`.
   - Before `await makeSessionConfig(..., armRecovery: true, ...)` (`:597`): capture `let armStarted = ContinuousClock.now`; after `:597`, shift `microphoneStartDeadline` past `armStarted`.
   - Pass shifted `microphoneStartDeadline` to `active.handle(event: .toggleRecording(config, microphoneStartDeadline: microphoneStartDeadline))`.
2. **`RecordingStarter.toggle(source:)` (`RecordingStarter.swift:750, 820-833, 854, 859-895`):**
   - Mint `var microphoneStartDeadline = MicrophoneStartBudget.deadline(from: pressOrigin)` at `:750`.
   - When `isStartingFromIdle`: shift past `installationGateEntered` after `await isSelectedModelInstalled()` (`:821`), and shift past `armStarted` after `await makeSessionConfig(..., armRecovery: true, ...)` (`:859`).
   - Pass shifted `microphoneStartDeadline` to `.toggleRecording(config, microphoneStartDeadline: microphoneStartDeadline)`.
3. **`RecordingSessionKernel.preWarm(microphoneStartDeadline:)` (`RecordingSessionKernel.swift:1541-1611`):**
   - Capture `let cacheWarmStarted = ContinuousClock.now` before `try? await adapter.warmUpFromCache()` (`:1563`).
   - After `:1563` and reentrancy guard `:1570`, shift `microphoneDeadline` past `cacheWarmStarted` when `!audioCapture.isStartAbandoned(startDeadline: microphoneDeadline)`.
   - Pass shifted `microphoneDeadline` to `audioCapture.preWarm(startDeadline: microphoneDeadline)`.

Note: `preWarm` + `startEnginePhase` + one format-stabilization rebuild STILL share the same microphone-start budget — no budget renewal occurs for microphone work.

#### B. Extend `AudioDeviceSnapshot` & remove `route_resolve`, `default_input_uid`, and ALL `@MainActor` HAL reads

1. **Extend `AudioDeviceSnapshot` & `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:621-819`):**
   - Add to `AudioDeviceSnapshotReader.PropertyReads` (defaulted so existing snapshot tests compile cleanly or updated cleanly):
     - `var defaultOutputDeviceID: @Sendable () -> AudioDeviceID?` (live: `{ defaultOutputDeviceID() }`)
   - In `AudioDeviceSnapshotReader.read(_:)`:
     - Read `defaultOutputID = reads.defaultOutputDeviceID()` and `defaultOutputTransport = defaultOutputID.flatMap(reads.transport)`.
     - Compute `defaultInputUID: String?`: look up in `devices.first { $0.id == defaultID }?.uid` first (0 extra HAL calls on the healthy path!), falling back to `defaultID.flatMap(reads.uid)` only when the default input wasn't in `devices`.
   - Store on `AudioDeviceSnapshot`:
     - `package let defaultInputDeviceUID: String?`
     - `package let defaultOutputDeviceID: AudioDeviceID?`
     - `package let defaultOutputDeviceTransport: UInt32?`
     - Helpers:
       - `package var defaultOutputIsBluetooth: Bool { Self.isBluetooth(defaultOutputDeviceTransport) }`
       - `package var defaultOutputTransportLabel: String? { AudioDeviceEnumerator.transportLabel(forTransportType: defaultOutputDeviceTransport) }`
       - `package func transportLabel(forDeviceID id: AudioDeviceID) -> String?` (checks `devices`, `defaultDeviceID`, `defaultOutputDeviceID`).
   - Already refreshed off MainActor on `CoreAudioQueryLane` at launch, on every `AudioDeviceMonitor` event, AND on every `kAudioHardwarePropertyDefaultOutputDevice` / `kAudioHardwarePropertyDefaultInputDevice` change via `AudioSystemEventReporter` -> `requestDeviceRefresh()` (`AppLifecycleCoordinator.swift:411`).

2. **Wire snapshot provider once at composition root (`WisprBootstrapper.swift:359`):**
   - On `AudioCaptureManager`: add `package var deviceSnapshotProvider: (@MainActor () -> AudioDeviceSnapshot?) = { nil }`.
   - In `WisprBootstrapper.swift` right after constructing `audioCaptureManager` (`:359`):
     `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshot }`

3. **Remove `route_resolve` from `AudioUnitLane.shared` (`CaptureRouteResolver.swift`, `AudioCaptureManager.swift`):**
   - Add pure method `CaptureRouteResolver.resolve(preferredInputDeviceUID: String, btOutputActive: Bool) -> CaptureRouteDecision` (and convenience `resolve(preferredInputDeviceUID: String, snapshot: AudioDeviceSnapshot?) -> CaptureRouteDecision` using `snapshot?.defaultOutputIsBluetooth ?? false`). Keep existing `resolve(preferredInputDeviceUID:)` only if needed by `CaptureRouteResolverTests` (or migrate `CaptureRouteResolverTests` to inject `btOutputActive` / `snapshot`!).
   - In `AudioCaptureManager.resolveSource(deadline:)`:
     - Check `try requireNotAbandoned(deadline)` and `guard ContinuousClock.now < deadline else { throw AudioError.microphoneNotResponding(source: "AudioCaptureManager.route.timed_out") }`.
     - Compute `let snapshot = deviceSnapshotProvider()` and `let decision = routeResolver.resolve(preferredInputDeviceUID: preferred, snapshot: snapshot)` **synchronously with zero HAL calls and zero `AudioUnitLane` hop!**
     - Delete `laneRouteDecision(...)` (`AudioCaptureManager.swift:1286-1304`) and `"route_resolve"` from `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:79`).

4. **Remove `@MainActor` HAL reads from `ResolvedRouteTransports.derive` (`ResolvedRouteTransports.swift`, `AudioCaptureManager.swift:326-361`):**
   - In `AudioCaptureManager.resolvedRouteTransports(for:preferred:actualBoundTransport:)` (`:326`), pass closures reading **only** from `let snapshot = deviceSnapshotProvider()`:
     - `defaultInputDeviceID: { snapshot?.defaultDeviceID }`
     - `defaultOutputDeviceID: { snapshot?.defaultOutputDeviceID }`
     - `transportLabelForDevice: { id in snapshot?.transportLabel(forDeviceID: id) }`
     - `transportLabelForUID: { uid in snapshot?.transportLabel(forUID: uid) }`
   - Remove the live `AudioDeviceEnumerator.*` default arguments from `ResolvedRouteTransports.derive` (replace with `{ nil }` defaults or require explicit snapshot/closures) so NO `@MainActor` caller can ever accidentally invoke synchronous CoreAudio through `derive()`! (Update `ResolvedRouteTransportsGridTests.swift:42, 62, 71` if needed — note those 3 tests only check `routeReason`, `routeFallbackReason`, `inputSelectionMode`, `selected == "unknown"`, `routeResolutionSource`, `!effective.isEmpty`, all of which hold with `{ nil }` -> `"unknown"`!)

5. **Remove `default_input_uid` from `AudioUnitLane.shared` (`HALDeviceInputSource.swift:852-863`):**
   - Add `var cachedDefaultInputDeviceUID: (@MainActor () -> String?)?` to `HALDeviceInputSource` (wired in `AudioCaptureManager.buildSource` `:1271` to `{ [weak self] in self?.cachedSystemDefaultInputDeviceUID }`).
   - In `HALDeviceInputSource.armCaptureStallWatchdog()` (`:852-862`): replace the `Task { await lane.run("default_input_uid") { ... } }` with `stallDefaultInputUID = cachedDefaultInputDeviceUID?()` synchronously on `@MainActor`!
   - Delete `"default_input_uid"` from `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:76`).

6. **Remove all 4 remaining `@MainActor` `AudioDeviceEnumerator.defaultInputDeviceUID()` calls in `EnviousWisprPipeline`:**
   - Add defaulted property to `AudioCaptureInterface` (`Sources/EnviousWisprAudio/AudioCaptureInterface.swift`):
     ```swift
     var cachedSystemDefaultInputDeviceUID: String? { get }
     ```
     with `public extension AudioCaptureInterface { var cachedSystemDefaultInputDeviceUID: String? { nil } }` (zero edits to `FakeAudioCapture.swift` or the 8 other test conformers!).
   - Implement on `AudioCaptureManager`: `public var cachedSystemDefaultInputDeviceUID: String? { deviceSnapshotProvider()?.defaultInputDeviceUID }`.
   - Replace `AudioDeviceEnumerator.defaultInputDeviceUID()` with `audioCapture.cachedSystemDefaultInputDeviceUID` at all 4 sites:
     1. `Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift:20`
     2. `Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift:1140`
     3. `Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:4284`
     4. `Sources/EnviousWisprPipeline/RecordingSessionKernel.swift:4711`
   - Extend `Tests/EnviousWisprTests/Architecture/AudioUnitLaneCallSiteTests.swift` to ALSO guard `ResolvedRouteTransports.swift`, `AudioCaptureFailureExtras.swift`, `KernelLifecycleTelemetrySink.swift`, and `RecordingSessionKernel.swift` against direct `AudioDeviceEnumerator` reads.

---

### 3.3 Pillar 3 — Proactive stale-unit hygiene

1. **Per-`HALUnitResources` `HALCaptureLivenessFlag` + `!stopped.isSet()` guard (`HALDeviceInputSource.swift`):**
   - Remove instance-level `private let captureLiveness = HALCaptureLivenessFlag()` (`:569`) from `HALDeviceInputSource` and remove `captureLiveness` from `HALUnitNative.OpenRequest` (`:1614`).
   - Allocate `let liveness = HALCaptureLivenessFlag()` inside `HALUnitNative.open` (`:1887`) and store it on `HALRenderContext` (exposed via `HALUnitResources.captureLiveness` or `renderContext?.liveness`).
   - `HALDeviceInputSource.startCapture()` (`:799`) calls `renderContext?.liveness.reset()`.
   - `HALDeviceInputSource.captureStallWatchdogFired()` (`:884`) checks `guard !(renderContext?.liveness.wasReceived() ?? false) else { return }`.
   - In `HALRenderContext.drainAndForward()` (`:268-271`):
     ```swift
     case .routed:
       if !stopped.isSet() { liveness.markReceived() }
     ```
   - Result: an old retiring unit's consumer thread can NEVER pollute a newly opened unit's liveness flag.

2. **Move `AudioObjectRemovePropertyListenerBlock` after `AudioOutputUnitStop` + `Dispose` (`HALDeviceInputSource.swift:2221-2238`):**
   - New native order in `HALUnitResources.retire(progress:)`:
     1. `context?.stopped.set()`
     2. `stop` (if `stage >= .started`)
     3. `uninitialize` (if `stage >= .initialized` and `!stopTimedOut`)
     4. `dispose` (if `!stopTimedOut`)
     5. `listenerRemoval` (if `!listeners.isEmpty`)
     6. `cleanup` (wake consumer, release callback storage iff `safe`).
   - Update `HALUnitOwnershipTests.startedUnitRetiresInOrder()` (`:57-60`) to expect `["stop", "uninitialize", "dispose", "removeListener(1)", "removeListener(2)", "storageReleased"]`.

3. **Sleep / Screen-Lock warm AUHAL teardown (`AppLifecycleCoordinator.swift`, `AudioCaptureInterface.swift`, `AudioCaptureManager.swift`):**
   - Add defaulted method to `AudioCaptureInterface`:
     ```swift
     func tearDownWarmEngineForSystemSleep()
     func handleAudioServiceRestarted()
     ```
     with empty no-op defaults in `public extension AudioCaptureInterface` (zero edits to `FakeAudioCapture.swift` or test conformers).
   - Implement `AudioCaptureManager.tearDownWarmEngineForSystemSleep()`:
     - Guards `!isCapturing && startsInFlight == 0` (never disrupts an active recording or in-flight open).
     - Cancels `warmEngineTeardownTask` (`warmEngineTeardownTask = nil`), logs `"System sleep/lock — tearing down warm engine"`, and calls `performEngineTeardown()` (off-main `retireQueue`, never blocks MainActor).
   - In `AppLifecycleCoordinator`:
     - Register three observers in `runDidFinishLaunching()` and remove them in `runWillTerminate()`:
       1. `NSWorkspace.shared.notificationCenter` -> `NSWorkspace.willSleepNotification`
       2. `NSWorkspace.shared.notificationCenter` -> `NSWorkspace.screensDidSleepNotification`
       3. `DistributedNotificationCenter.default()` -> `Notification.Name("com.apple.screenIsLocked")`
     - Each hops to `@MainActor` (via `Task { @MainActor [weak self] in self?.audioCapture.tearDownWarmEngineForSystemSleep() }`).

4. **`kAudioHardwarePropertyServiceRestarted` (`AudioSystemEventReporter.swift`, `AudioCaptureManager.swift`):**
   - In `AudioSystemEventReporter.registerCoreAudioListeners()` (`:109`), register a third system-object listener for `kAudioHardwarePropertyServiceRestarted` (`kAudioObjectPropertyScopeGlobal`, `kAudioObjectPropertyElementMain`, dedicated background queue `Self.listenerQueue` so it never blocks MainActor) and store `serviceRestartedListener` for removal in `deinit`.
   - When it fires: hop to `@MainActor`:
     1. Emit breadcrumb `"coreAudio.serviceRestarted"` + call `onAudioDeviceEvent()` (triggers `AudioDeviceList.requestRefresh()`).
     2. Call `audioCapture.handleAudioServiceRestarted()`.
   - Implement `AudioCaptureManager.handleAudioServiceRestarted()`:
     - Always cancels `warmEngineTeardownTask`.
     - If `isCapturing`: tears down the dead source via `performEngineTeardown()`, sets `isCapturing = false`, and invokes `onEngineInterrupted?(.engineLost)` (so the kernel transitions cleanly instead of recording dead silence).
     - Else if `startsInFlight == 0`: calls `performEngineTeardown()` (retires the stale warm unit immediately so the next press opens a fresh AUHAL against the restarted `coreaudiod`).
     - Else (`startsInFlight > 0`): leaves the in-flight open to complete or fail cleanly on `AudioUnitLane` (same invariant as `reconcileWarmEnginePolicy`).

5. **`kAudioDevicePropertyIOStoppedAbnormally` (`HALDeviceInputSource.swift`):**
   - Add `ioStoppedAbnormally: @Sendable (AudioDeviceID, UInt64) -> Void` to `HALUnitNative.ListenerSink` (`:1563`), wired on `HALDeviceInputSource` to hop to `@MainActor` and call `handleIOStoppedAbnormally(deviceID:generation:)`.
   - In `HALUnitNative`: add `registerIOStoppedAbnormallyListener(deviceID:resources:sink:)` (sibling of `registerDeviceIsAliveListener` `:2022` and `registerFormatChangeListeners` `:2052`, on `kAudioDevicePropertyIOStoppedAbnormally`, `kAudioObjectPropertyScopeGlobal`, `kAudioObjectPropertyElementMain`, `listenerQueue`, registered in `resources.addListener(...)` so `HALUnitResources.retire()` cleans it up).
   - Call it inside `HALUnitNative.open` right after `registerFormatChangeListeners` (`:1935`).
   - In `@MainActor HALDeviceInputSource.handleIOStoppedAbnormally(deviceID:generation:)`:
     - Guard `generation == liveResources?.generation` (ignores late callbacks from superseded/retiring units).
     - Log `"HALDeviceInputSource: kAudioDevicePropertyIOStoppedAbnormally fired for device \(deviceID) capturing=\(isCapturing)"`.
     - If `isCapturing`: call `teardownUnit()` and `onInterrupted?(.engineLost)`.
     - Else (idle warm unit): call `rebuild()` (retires the broken warm unit proactively on `retireQueue` before the next dictation press).

---

### 3.4 Pillar 4 — Telemetry on slow recoveries (`AudioUnitLane.swift`, `CoreAudioLaneReporting.swift`, `TelemetryService.swift`)

Add structured recovery diagnostics to `audio.core_audio_read_stuck` (`phase == "recovered"` ONLY — never on `timed_out`, no PII, no device names/UIDs):

1. **Carry type in `AudioUnitLane` (`Sources/EnviousWisprAudio/AudioUnitLane.swift`):**
   - `package enum OpenOutcome: String, Sendable, Equatable { case opened, failed }`
   - `package struct RecoveryDetail: Sendable, Equatable`:
     - `package var stopStatus: Int32?`
     - `package var uninitializeStatus: Int32?`
     - `package var disposeStatus: Int32?`
     - `package var skippedDispose: Bool`
     - `package var openOutcome: OpenOutcome?`
     - `package var openStep: String?`
     - `package var openStatus: Int32?`
   - `ReleaseProgress` stores `private struct State { var step: ReleaseStep = .notStarted; var detail: RecoveryDetail? = nil; var unitDisposed: Bool = true }` under its existing `OSAllocatedUnfairLock`. `HALUnitResources.retire(progress:)` records the final `RecoveryDetail` and `unitDisposed` before returning.
   - `AudioUnitLane.open` adds optional defaulted parameter `recoveryDetail: @escaping @Sendable (Value) -> RecoveryDetail? = { _ in nil }`. In `HALDeviceInputSource.prepare`, extracts `.opened` or `.failed` + normalized fixed step suffix (`HALDeviceInputSource.prepare.<step>` -> `<step>`, mapped to closed vocabulary in `CoreAudioLaneReporting`) + `diagnosticOSStatus`.
   - `AudioUnitLane.Hooks.operationRecovered` appends `_ detail: RecoveryDetail?` (defaulted no-op in `Hooks.init`).

2. **Closed vocabularies & emitter (`CoreAudioLaneReporting.swift`, `TelemetryService.swift`):**
   - Add `CoreAudioReadTelemetry.OpenOutcome` (`opened`, `failed`) and `CoreAudioReadTelemetry.OpenStep` (`find_component`, `instance_new`, `enable_input`, `disable_output`, `set_device`, `query_native_format`, `native_format`, `converter`, `stream_format`, `set_callback`, `initialize`, `start`, `no_microphone_found`, `other`).
   - Add optional parameters to `TelemetryService.coreAudioReadStuck(...)`:
     - `stopOSStatus: Int? = nil`
     - `uninitializeOSStatus: Int? = nil`
     - `disposeOSStatus: Int? = nil`
     - `skippedDispose: Bool? = nil`
     - `openOutcome: CoreAudioReadTelemetry.OpenOutcome? = nil`
     - `openStep: CoreAudioReadTelemetry.OpenStep? = nil`
     - `openOSStatus: Int? = nil`
   - Emitted **only** when `phase == .recovered` and non-nil (for `skippedDispose`, emitted only when `true`):
     - `stop_os_status` (Int), `uninitialize_os_status` (Int), `dispose_os_status` (Int), `skipped_dispose` (Bool, `true` only)
     - `open_outcome` (String), `open_step` (String), `open_os_status` (Int)
   - Both PostHog `audio.core_audio_read_stuck` and Sentry `core_audio_lane` / `read_stuck` breadcrumb receive the exact same `props` dictionary.
   - Update `scripts/telemetry-emitter-registry.txt` row 31 (in PR commit) and `.claude/knowledge/posthog-events.md` row 13 (main checkout local knowledge doc).

---

## 3a. Metric Definition, Baseline & Before/After Comparison Protocol, and Earliest Failure Point

### 3a.1 Locked Production Baseline & Post-Fix Comparison Table

Source artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md` (locked window `2026-11-20 18:58:00 UTC` – `2026-11-28 20:30:00 UTC`, macOS production, dev installs & Android excluded).

**Post-fix evaluation gate:** Run Query A, Query B, and Query C from `PROD-BASELINE-SCOREBOARD.md` once the release carrying `#4934` reaches `>= 7 days` AND `>= 5,000` production starts.

#### Primary `#4934` Target Metrics (Must Improve)

| Metric (exact definition in `PROD-BASELINE-SCOREBOARD.md`) | Baseline `v2.6.1` (`29,163` starts) | Baseline `v2.6.2` (`5,826` starts) | Combined Baseline (`34,989` starts) | Post-Fix Target (`<NEXT_RELEASE>`) |
|---|---:|---:|---:|---|
| Sentry `ENVIOUSWISPR-9G` (`audio.microphone_not_responding`) | `10` / `2` inst (`3.43 / 10k`) | `2` / `2` inst (`3.43 / 10k`) | **`12` / `3` inst (`3.43 / 10k`)** | **`0` `lane_wedged`** from stuck release; **`0` preflight-budget** `prepare.timed_out` |
| `dictation.terminal{reason=mic_not_responding}` | `10` / `2` inst (`3.43 / 10k`) | `2` / `2` inst (`3.43 / 10k`) | **`12` / `3` inst (`3.43 / 10k`)** | Drop toward `0` on `built_in` mics |
| `pipeline.failed{error_code=mic_not_responding}` | `13` / `4` inst (`4.46 / 10k`) | `3` / `3` inst (`5.15 / 10k`) | **`16` / `6` inst (`4.57 / 10k`)** | Sharp drop; **`0`** from `microphone_probe` or `lane_wedged` |
| `audio.core_audio_read_stuck` `microphone_release` `timed_out` | `9` / `5` inst (`0.309 / 1k`) | `2` / `2` inst (`0.343 / 1k`, 2/2 `stop`) | **`11` / `6` inst (`0.314 / 1k`)** | OS 15 s stop may still occur, but **`refused_while_stuck = 0`** & **`lane_wedged = 0`**; `stop_os_status` / `skipped_dispose` populated on recovery |
| `audio.core_audio_read_stuck` `microphone_probe` `timed_out` | `1` / `1` inst (`0.34 / 10k`) | `0` (`0.00 / 10k`) | **`1` (`0.29 / 10k`)** | **`0`** from `route_resolve` / `default_input_uid` (removed) |
| `audio.core_audio_read_stuck` `microphone_start` `timed_out` | `9` / `5` inst (`3.09 / 10k`) | `6` / `1` inst (`10.30 / 10k`) | **`15` / `6` inst (`4.29 / 10k`)** | No rise; `open_outcome` / `open_step` / `open_os_status` populated on recovery |

#### Heartpath Reliability & Latency Regression Guardrails (Must Not Regress)

| Guardrail Metric | `v2.6.0` Control (`19,747` starts) | Combined `v2.6.1+v2.6.2` (`34,989` starts) | Post-Fix Regression Red Line |
|---|---:|---:|---|
| Dictation completion rate (`term_completed / starts`) | `89.48%` | **`91.47%`** | Stay `>= 90%` |
| Missing terminal gap (`(starts - terminals) / starts`) | `0.005%` | **`0.020%`** | Stay `< 0.10%` |
| `mic_would_not_open` (`pipeline.failed` / `10k`) | `2.03 / 10k` | **`0.29 / 10k`** | Do not exceed `1.94 / 10k` |
| `no_audio_captured` (`dictation.terminal` / `10k`) | `2.53 / 10k` | **`2.29 / 10k`** | Must not spike (guards `captureLiveness` / premature retire) |
| `zero_signal` (`dictation.terminal` / `10k`) | `47.60 / 10k` | **`24.01 / 10k`** | Stay within `~24 / 10k` band |
| `asr_empty_despite_audio` (`dictation.terminal` / `10k`) | `83.56 / 10k` | **`85.46 / 10k`** | Stay `<= 90 / 10k` |
| `audio_interrupted` (`dictation.terminal` / `10k`) | `0.00 / 10k` | **`0.29 / 10k`** | Must not rise (guards overlapping AUHAL contention) |
| `built_in` `start->inv` p50 / p95 / p99 (`ms`) | — | **`113 / 452 / 645`** (`off`: `159 / 568 / 994`) | No regression > +50 ms p50 / +150 ms p95 |
| `usb` `start->inv` p50 / p95 / p99 (`ms`) | — | **`103 / 504 / 767`** | No regression > +50 ms p50 / +150 ms p95 |
| `bluetooth` `start->inv` p50 / p95 / p99 (`ms`) | — | **`92 / 473 / 873`** | No regression > +50 ms p50 / +150 ms p95 |
| `built_in` `vad_first_chunk` p50 / p95 / p99 (`ms`) | — | **`103.1 / 308.1 / 314.4`** | No regression |

### 3a.2 Local Before-vs-After Comparison Table (Worktree UAT)

Source artifact: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-152810-4934-baseline-before-a290/baseline-before.md`.

| Check | Baseline (`main` `1dbbdbf51`, `@baseline-runner` #32) | After Fix (this branch) | Pass Criterion |
|---|---|---|---|
| Filtered `scripts/xcode-test.sh` (20 audio/telemetry/starter suites on `enviousm1`) | **191 / 191 `@Test` funcs (`218` cases) PASS in `8.171s`** | All existing + new tests pass | 0 failures, 0 timeouts |
| Healthy dictation (`seconds30`, 3 takes + idle teardown, `enviousm6` `BlackHole 2ch`, Parakeet) | **3/3 `completed`**, cold `PTT=42ms` (`prepare=28ms`), warm `PTT=15ms`, `Pipeline=0.119–0.159s`, idle teardown `26ms`, 0 `read_stuck` | 3/3 pass (Parakeet + Whisper), clean transcript, 0 `read_stuck` | Latency & accuracy parity (no regression > +25 ms) |
| Healthy dictation (`off`, 3 back-to-back takes, `enviousm6` `BlackHole 2ch`, Parakeet) | **3/3 `completed`**, cold `PTT=46–50ms` (`prepare=30–34ms`), `Pipeline=0.114–0.136s`, stop-to-retire `20–23ms`, 0 `read_stuck` | 3/3 pass (Parakeet + Whisper), clean transcript, 0 `read_stuck` | Latency & accuracy parity (healthy teardown stays sequential inside 1.0 s grace) |
| `force_core_audio_stall(10,unit:retire)` + press during stall (`warm=off`, `EW_FAULT_INJECTION=1`) | **REFUSED at `+6.51s`** — `activeDriver = {state: "error", reason: "mic_not_responding"}`, 0 capture; recovered only after `+10s` (`Take 3 PTT=49ms`) | Press at `~+0.2s` opens after `<= 1.0 s` grace; press at `+6.5s` opens with **0 ms grace wait**; both transcribe & paste cleanly; `read_stuck` `recovered` carries `stop_os_status=0` & `refused_while_stuck=0` | **0 refusals**, both takes complete |
| User-style quit (`applicationWillTerminate`) | Clean exit, **0 crashes**, stock relaunch clean | Exits cleanly within quit budget, **0 crashes**, next launch dictates cleanly | Clean relaunch & dictation |

### 3a.3 Earliest Failure Point

1. **Build-time (Layer 2):** Swift 6 strict concurrency (`Sendable` checks on `AudioUnitLane`, `HALUnitResources`, `AudioDeviceSnapshot`, `RecoveryDetail`), protocol conformance checks on `AudioCaptureInterface`, and exhaustive switch checks on `CoreAudioReadTelemetry` enums.
2. **Local test-time (Layer 3):** Deterministic `ManualTimers`/`ManualClock` unit tests in `AudioUnitLaneTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `CoreAudioReadTelemetryTests`, `AudioUnitLaneCallSiteTests`, `AudioCaptureManagerResolutionTests`, `RecordingStarterStartPathTests`, `KernelMicrophoneStartBudgetTests` catch queue coupling, grace-window timing, max-4 cap, timeout-only dispose skip, liveness isolation, telemetry schema drift, and any `@MainActor` HAL call regression in seconds without hardware.
3. **Local Live UAT (Layer 3.5):** `force_core_audio_stall(10,unit:retire)` on real Dev app + `AudioRig` TTS verifies real CoreAudio AUHAL teardown/reopen and user-style quit before push.

---

## 3b. Ownership justification

- **Owners touched (existing classes only; zero new coordinators/managers):**
  1. `AudioUnitLane` (`Sources/EnviousWisprAudio/AudioUnitLane.swift`): owns both `queue` (open/probe) and `retireQueue` (retire), the 1.0 s grace window, and the max-4 unretired cap. Heart-path serialization already lives here.
  2. `HALUnitResources` & `HALDeviceInputSource` (`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`): own native AUHAL lifecycle, per-unit `HALCaptureLivenessFlag`, timeout-only dispose skip, listener order, and per-device `kAudioDevicePropertyIOStoppedAbnormally`.
  3. `AudioDeviceSnapshot` / `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift`): already the single off-main cached HAL device snapshot on `CoreAudioQueryLane`; gains 3 tiny fields (`defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`).
  4. `AudioCaptureManager` (`Sources/EnviousWisprAudio/AudioCaptureManager.swift`): reads `deviceSnapshotProvider` for route/transports/cached default UID and exposes `tearDownWarmEngineForSystemSleep()` + `handleAudioServiceRestarted()`.
  5. `AppLifecycleCoordinator` (`Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift`) & `AudioSystemEventReporter` (`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift`): already own process-lifecycle notifications and system-object HAL listeners, respectively; forward sleep/lock and `ServiceRestarted` to `audioCapture`.
- **Why not `AppState` or a new coordinator?** None of this is UI or shared app state (`AppState` gains 0 properties). Every concern belongs directly on the existing owner that already holds its lifecycle boundary.

### Active-epic cross-check

1. **Parent epic file path:** `docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md` (alongside `#317` user-visible bugs).
2. **Direction signal for the proposed owners:** Epic `#319` (`§0.3`, Phase E `#502` / Phase F `#503` / PR-B.4 `#763`) actively shrinks central state bags (`AppState`) by keeping audio/lifecycle responsibilities inside domain modules (`EnviousWisprAudio`) and thin composition-root forwarders (`AppLifecycleCoordinator`, `AudioSystemEventReporter`). It does not shrink `AudioUnitLane`, `HALUnitResources`, or `AudioDeviceSnapshot`, which were purposefully extracted by `#4021` and `#4601` to keep CoreAudio off MainActor.
3. **Consistency with that direction:** Aligned with direction — `AppState` gains zero properties, `EnviousWisprAudio` stays AppKit-free and telemetry-free, and all four remaining `@MainActor` CoreAudio reads are consolidated onto the existing `AudioDeviceSnapshot` authority.

---

## 3c. Single-authority check

1. **Cached system-default input UID & route/output transport facts:** Previously read synchronously in 6 scattered sites (`AudioCaptureManager.swift:1291` via `AudioUnitLane`, `HALDeviceInputSource.swift:857` via `AudioUnitLane`, `ResolvedRouteTransports.swift:65-69` on `@MainActor`, `AudioCaptureFailureExtras.swift:20` on `@MainActor`, `KernelLifecycleTelemetrySink.swift:1140` on `@MainActor`, `RecordingSessionKernel.swift:4284, 4711` on `@MainActor`). Existing authority: `AudioDeviceSnapshot` / `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift:621, 709`) driven by `AudioDeviceList` on `CoreAudioQueryLane`. **Consolidation:** strengthen `AudioDeviceSnapshot` with `defaultInputDeviceUID`, `defaultOutputDeviceID`, and `defaultOutputDeviceTransport`, and delete/replace all 6 scattered direct reads (enforced by extending `AudioUnitLaneCallSiteTests.swift`).
2. **Microphone-start budget preflight shifting:** `RecordingSessionKernel.swift:1708-1710` already established the abandonment-safe shift rule (`if !isStartAbandoned { deadline += elapsed }`). Applying the exact same helper across the 3 remaining non-mic awaits (`RecordingStarter.start()`, `RecordingStarter.toggle(source:)`, `RecordingSessionKernel.preWarm`) unifies all preflight waits under one rule.
3. **AUHAL retirement & stale-unit teardown:** Single authority remains `HALUnitResources.retire(progress:)` on `AudioUnitLane.retireQueue` — all 5 triggers (normal stop/idle, rebuild, sleep/lock, `ServiceRestarted`, `IOStoppedAbnormally`, late open, failed open) route through it.
4. **Reason-to-change guardrail:** `CoreAudioQueryLane` (cached idle device snapshots) and `AudioUnitLane` (active AUHAL open/probe vs decoupled `retireQueue`) remain deliberately separate because their latency and failure domains differ (a stuck driver property read on `CoreAudioQueryLane` must never block microphone open, and a stuck 15 s `AudioOutputUnitStop` on `retireQueue` must never block a new microphone open).

§3c-answer: partial-consolidation via AudioDeviceSnapshot and AudioUnitLane

---

## 4. Contract deltas

1. **`AudioUnitLane` (`Sources/EnviousWisprAudio/AudioUnitLane.swift`):**
   - **What changed:** Added internal serial `retireQueue`; added `retireGraceWindow = .seconds(1)` and `maxUnretiredUnits = 4`; added `OpenOutcome` (`opened`, `failed`) and `RecoveryDetail`; extended `ReleaseProgress` with `recordResult(...)` and `unitDisposed`; added defaulted `recoveryDetail` and `lateDisposeProgress` parameters to `open(...)`; appended `RecoveryDetail?` to `Hooks.operationRecovered`.
   - **Semantics:** Decoupling / fault isolation. A stuck `microphone_release` is still a **Failure** of that release (still reported via `operationTimedOut` / `operationRecovered`), NOT a wedge of `openQueue` unless `unretiredUnitCount >= 4` (hard safety cap **Failure**).
   - **Invariants:** Callers of `open(...)` must still supply a `disposeLate` safe to run on `retireQueue`; callers of `retireAndWait(deadline:)` must never call it on `@MainActor` with an unbounded deadline; `whenAvailable` / `drainForTesting()` resolves only when BOTH `outstanding` and `retireOutstanding` are empty.
   - **Legacy data compatibility:** Not persisted.

2. **`HALUnitResources.retire(progress:)` (`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`):**
   - **What changed:** Skips `AudioUnitUninitialize` + `AudioComponentInstanceDispose` ONLY when `stopStatus` is `ETIMEDOUT (60)` or `MACH_RCV_TIMED_OUT (0x10004003)`; moves `AudioObjectRemovePropertyListenerBlock` after `stop`/`uninitialize`/`dispose`; adds `skippedDispose: Bool` to `RetirementReport`.
   - **Semantics:** **Bypass** of stacked teardown calls after an already-timed-out StopIO RPC, preserving safety (`storageReleased == false`, callback storage kept until exit). Hot-unplug errors (`!dev`, `!obj`, `-50`) are NOT bypassed.
   - **Invariants:** Callback storage is freed ONLY when `(stopStatus ?? noErr) == noErr && disposeStatus == noErr`. `unitDisposed` is `true` ONLY when `disposeStatus == noErr`.
   - **Legacy data compatibility:** Not persisted.

3. **`AudioDeviceSnapshot` & `AudioDeviceSnapshotReader` (`Sources/EnviousWisprAudio/AudioDeviceManager.swift`):**
   - **What changed:** Added `defaultInputDeviceUID: String?`, `defaultOutputDeviceID: AudioDeviceID?`, `defaultOutputDeviceTransport: UInt32?`, `defaultOutputIsBluetooth`, `defaultOutputTransportLabel`, `transportLabel(forDeviceID:)`.
   - **Semantics:** Cached **Fallback** observation (nil before first snapshot completes, or stale while `CoreAudioQueryLane` is stuck — never blocks `@MainActor`).
   - **Invariants:** Read-only value type; `AudioDeviceSnapshotReader.read()` must only run on `CoreAudioQueryLane`.
   - **Legacy data compatibility:** Not persisted.

4. **`AudioCaptureInterface` (`Sources/EnviousWisprAudio/AudioCaptureInterface.swift`):**
   - **What changed:** Added defaulted `cachedSystemDefaultInputDeviceUID: String? { get }`, `tearDownWarmEngineForSystemSleep()`, `handleAudioServiceRestarted()`.
   - **Semantics:** Observation (`cachedSystemDefaultInputDeviceUID`) + lifecycle commands (idempotent no-ops when idle/empty).
   - **Invariants:** Safe to call on `@MainActor`; never blocks on CoreAudio. Default implementations in `extension AudioCaptureInterface` keep all 9 test conformers (including `FakeAudioCapture.swift`) source-compatible without edits.
   - **Legacy data compatibility:** Not persisted.

5. **`audio.core_audio_read_stuck` telemetry (`CoreAudioLaneReporting.swift`, `TelemetryService.swift`):**
   - **What changed:** Removed `"route_resolve"` and `"default_input_uid"` from `AudioUnitLaneReporting.readForOperation`. Added optional `recovered`-only fields: `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose` (`true` only), `open_outcome` (`opened`/`failed`), `open_step` (closed enum), `open_os_status`.
   - **Semantics:** Diagnostic metadata on rare-failure recovery rows. Omitted on `timed_out` and whenever nil (never zero-filled).
   - **Invariants:** Closed vocabulary only; zero device names, UIDs, or free-text error descriptions.
   - **Legacy data compatibility:** Additive optional PostHog/Sentry properties; existing dashboards and HogQL queries reading `read`, `phase`, `bound_ms`, `returned_after_ms`, `release_step`, `refused_while_stuck` are 100% backward-compatible.

---

## 5. E2E state & lifecycle audit

| Population to enumerate | Named counterexample (`file:line`) — or authority + enumeration proving none |
|---|---|
| Conditions already present **before entry into the first state** | (1) `AudioDeviceList.snapshot == nil` in first ~50 ms of launch (`AudioDeviceList.swift:16`): `CaptureRouteResolver` uses `btOutputActive = false`, `ResolvedRouteTransports` reports `"unknown"`, `cachedSystemDefaultInputDeviceUID` is `nil`, capture opens `.halDeviceInput` normally. (2) Pre-existing stuck retire on `retireQueue` (`age >= 1.0 s`): new `.open` pays 0 ms grace wait if `unretiredUnitCount < 4`, or returns `.wedged` if `>= 4`. (3) Start already abandoned before reaching `AudioCaptureManager` (`startsAbandonedAt >= pressOrigin`, `AudioCaptureManager.swift:272`): preflight budget shift checks `!isStartAbandoned` first and does not shift. |
| Live / new item — reachable in production? | Every new path is live-wired in `WisprBootstrapper.swift` (`deviceSnapshotProvider`, `AudioUnitLaneReporting.hooks()`), `AppLifecycleCoordinator.swift` (sleep/lock observers), `AudioSystemEventReporter.swift` (`ServiceRestarted`), and `HALUnitNative.open` (`IOStoppedAbnormally`). DEBUG-only seam `force_core_audio_stall(N,unit:retire)` remains `#if DEBUG`. |
| Saved / reloaded item | None persisted on disk (enumerated: `AudioUnitLane`, `HALUnitResources`, `AudioDeviceSnapshot`, `RecoveryDetail` are all in-memory process-lifetime types; `warmEnginePolicy` setting meaning is unchanged). |
| Retry or re-run (sequential, not concurrent) | (1) Kernel format-stabilization rebuild (`RecordingSessionKernel.swift:1813`): reuses the shifted `microphoneStartDeadline` (never mints a fresh 5 s budget). (2) Take N+1 after Take N's `retire` hung in `stop`: `HALCaptureLivenessFlag` is fresh per `HALUnitResources`, `resolveRequestID` increments (`AudioCaptureManager.swift:1325`), old unit stays isolated on `retireQueue`. |
| Background / async completion arriving **after** the state moved | (1) Late `open` returning after deadline/abandon (`AudioUnitLane.swift:448`): routed to `retireQueue` via `disposeLate`, `handoff.take()` guarantees single retirement. (2) Late `IOStoppedAbnormally` or `DeviceIsAlive` callback from a retiring unit (`HALDeviceInputSource.swift:2031`): checked against `generation == liveResources?.generation`, dropped as no-op. (3) Late retiring consumer thread draining last ring slot (`HALDeviceInputSource.swift:269`): blocked by `!stopped.isSet()` AND isolated on the old unit's own `HALCaptureLivenessFlag`. |
| Every **user command** available during **each** in-flight state | (1) PTT release / Cancel during `isSelectedModelInstalled` (`RecordingStarter.swift:489, 829`): returns `.noRecording` immediately, no mic open. (2) Release / Cancel during 1.0 s grace wait on `queue`: `terminate(job)` signals `job.graceWake?()`, waking `queue` immediately without running `work()`. (3) Release / Cancel during `makeSessionConfig` (`RecordingStarter.swift:610, 872`): aborts pre-warm, cleans up recovery arm, returns cleanly. (4) Toggle stop while `ServiceRestarted` / `IOStoppedAbnormally` fires: `isCapturing` guard + kernel terminal latch ensure first terminal wins. |
| Every **lifecycle / preemption event** without user command | (1) App quit (`WisprBootstrapper.applicationWillTerminate` `:4165`): `AppLifecycleCoordinator.runWillTerminate()` removes sleep/lock observers and tears down `AudioSystemEventReporter`; `meetingCoordinator.prepareForTermination(deadline:)` runs `stopSynchronously(deadline:)` which chains `queue` (if open in flight) -> `retireQueue` under one deadline. (2) System sleep / display sleep / screen lock: `tearDownWarmEngineForSystemSleep()` retires idle warm AUHAL (`!isCapturing && startsInFlight == 0`). (3) `coreaudiod` restart (`kAudioHardwarePropertyServiceRestarted`): retires idle warm unit or interrupts live capture with `.engineLost`, refreshes `AudioDeviceList`. (4) Abnormal IO stop (`kAudioDevicePropertyIOStoppedAbnormally`): retires idle warm unit or interrupts live capture with `.engineLost`. (5) Device hot-unplug: `stop` returns `!dev`/`!obj` (NOT timeout) -> `uninitialize` + `dispose` still run normally. |
| Every **async completion** absent, duplicate, late, or superseded | (1) `AudioOutputUnitStop` never returns (process exits first): bounded by quit deadline; callback storage never freed. (2) Duplicate `retire()` on same `HALUnitResources` (`HALDeviceInputSource.swift:2217`): returns cached `report`, no-op. (3) Superseded `resolveSource`: `resolveRequestID` check (`AudioCaptureManager.swift:1279`) drops stale `isRunningOnLane` / `warmBindCompatibleOnLane` completions. (4) `retireGraceWindow` wake racing retire completion: `OSAllocatedUnfairLock<Bool>` one-shot latch ensures `semaphore.signal()` fires at most once. |
| User command **after** completion | Switching `warmEnginePolicy` to `.off` while idle (`AudioCaptureManager.swift:1212`): calls `performEngineTeardown()` -> `retireQueue`; switching input device or starting next take checks `warmBindCompatibleOnLane` on `queue` (unaffected by `retireQueue`). |

### Closed-set async edge-case enumeration (`code-design-rules.md` RULE: async-edge-case-enumeration)

| Event class | `open` waiting in 1.0 s grace | `open` running native start | `retire` stuck in `AudioOutputUnitStop` | Preflight await (`isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig`) |
|---|---|---|---|---|
| **Interrupted** (cancel / abandon / quit) | `terminate(job)` fires `graceWake`; exits before `work()`, zero native call | Caller gets `.abandoned`; late unit routed to `retireQueue` via `disposeLate`; quit chains `queue` -> `retireQueue` | Quit `retireAndWait(deadline:)` returns `false` at deadline; storage stays alive until exit | `RecordingStarter` early-returns; `isStartAbandoned` blocks budget shift |
| **Deleted** (device hot-unplugged) | Grace completes or expires -> `open` resolves fresh device list | `AudioUnitSetProperty`/`Start` returns `!dev` -> `failedOpenError` routes cleanup to `retireQueue` | `stop` returns `!dev` (not timeout) -> `Uninitialize` + `Dispose` run normally; `unitDisposed = true` | Next `prepare()` resolves against current live devices |
| **Mutated** (settings / mic / warm policy changed mid-flight) | `resolveSource` already snapshotted `preferred` + `channelMap` before `prepare()` | `startsInFlight > 0` blocks `reconcileWarmEnginePolicy` from dropping opening source | New take opens against new settings on `queue`; old unit finishes retiring on `retireQueue` | `reconcileSelectedBackendIfNeeded()` re-runs after `isSelectedModelInstalled` (`:495, :834`) |
| **Concurrent** (2nd press / simultaneous sleep / simultaneous retire) | Second press cancels 1st `Attempt` -> wakes grace immediately; `maxUnretiredUnits = 4` checked atomically under `state` lock | `AudioUnitLane` duplicate-attempt lock admits at most 1 open per `Attempt` | `retireQueue` is serial; 2nd retire queues behind 1st; `open` sees head age >= 1 s -> 0 ms wait (until cap 4) | `RecordingStarter` `beginMinting()` / `active.state.isActive` serializes starts |
| **Nil** (`snapshot == nil`, `handoff.take() == nil`, `renderContext == nil`) | `retireRunningStartedAt == nil` falls back to `retireOldestEnqueuedAt` | `handoff.take() == nil` in `disposeLate` is a clean no-op (does not increment `permanentlyUnretiredUnits`) | `context == nil` skips `stopped.set()` / storage release cleanly | `cachedSystemDefaultInputDeviceUID` returns `nil` (omitted in telemetry) |
| **Stale** (old generation / superseded `resolveRequestID` / old `HALCaptureLivenessFlag`) | Caller deadline re-checked under lock after grace wake | `pendingAttempt !== attempt` routes handed unit to `retireQueue`, throws `CancellationError` | Old unit's listeners check `generation == liveResources?.generation`; old `HALCaptureLivenessFlag` is per-unit | `guard isCurrent(sid)` after `warmUpFromCache` (`:1570`); `endedDuringStartUp` after preflight |

**Pre-terminal ordering:** `context?.stopped.set()` ALWAYS precedes any native teardown call; `AudioOutputUnitStop` ALWAYS precedes `Uninitialize` / `Dispose` / `listenerRemoval` / `storageReleased`; `disposeLate` enqueue ALWAYS precedes clearing the open job from `state.outstanding` (so `isIdle` never flickers); `AudioCaptureManager` clears `activeSource` synchronously before queuing `retire` on `retireQueue`.

**Upstream sources traced backward from `audio.microphone_not_responding`:** `RecordingStarter.start()` (PTT) + `RecordingStarter.toggle(source:)` (Toggle) + `MeetingRecorder` (`Sources/EnviousWisprAudio/MeetingRecorder.swift:403, 650`) + `AudioCaptureManager.startCapture()` (single-phase) + `DebugFaultEndpoint.force_core_audio_stall` (`#if DEBUG`) + unit-test harnesses.

**Durability and restart:** Zero persistent state modified. If process dies mid-retire or mid-open, macOS reclaims all Mach ports and AUHAL resources on process exit; crash-recovery audio spool cleanup is untouched.

**Concurrency guard:** `AudioUnitLane.state` (`OSAllocatedUnfairLock<State>`) guards all queue/cap/grace/waiter transitions; `HALUnitResources.generation` (`UInt64`) guards HAL listener hops to `@MainActor`; `AudioCaptureManager.resolveRequestID` guards superseded resolutions; `HALUnitResources` single-owner handoff via `HALUnitNative.Handoff` guarantees at-most-once retirement.

---

## 6. Downstream consumer matrix

Discovery method: `git grep` across `Sources/` and `Tests/` for every touched symbol (`AudioUnitLane`, `readForOperation`, `route_resolve`, `default_input_uid`, `defaultInputDeviceUID`, `ResolvedRouteTransports`, `MicrophoneStartBudget`, `AudioCaptureInterface`, `HALUnitResources.retire`, `failedOpenError`) plus external telemetry consumers (`scripts/telemetry-emitter-registry.txt`, `.claude/knowledge/posthog-events.md`, `PROD-BASELINE-SCOREBOARD.md`).

| Contract delta | Consumer | Current behavior | Required behavior | Code change? | Verified by |
|---|---|---|---|---|---|
| `AudioUnitLane` decoupled `retireQueue` + 1 s grace + cap 4 | `HALDeviceInputSource` (`prepare`, `teardownUnit`, `stopSynchronously`) | Shares single queue with `open`/`probe` | `retire`, `disposeLate`, `failedOpenError` run on `retireQueue`; quit waits on in-flight open + `retireQueue` | Yes | `AudioUnitLaneTests`, `HALSourceLaneReadTests` |
| `AudioUnitLane` decoupled `retireQueue` | `MeetingRecorder` (`MeetingRecorder.swift:857`) | Calls `source.stopSynchronously(deadline:)` on quit | Same call; now drains both in-flight open and `retireQueue` within deadline | No | `MeetingRecorderTests`, `HALSourceLaneReadTests` |
| `AudioUnitLane` `Hooks.operationRecovered` arity + `RecoveryDetail` | `AudioUnitLaneReporting.hooks()` (`CoreAudioLaneReporting.swift:82`) | Passes 6 args (`id, name, after, limit, step, refused`) | Passes 7th arg `detail: RecoveryDetail?` -> maps to `TelemetryService.coreAudioReadStuck` | Yes | `CoreAudioReadTelemetryTests` |
| `AudioUnitLane` `Hooks.operationRecovered` arity | `AudioUnitLaneTests` & `StuckReleaseStepTests` (`AudioUnitLaneTests.swift:132, 631`) | Expects 6-arg closure; `StuckReleaseStepTests` expects stuck retire to wedge reads | Update closure arity + update `StuckReleaseStepTests` to verify non-wedging under cap & wedging at cap 4 | Yes | `AudioUnitLaneTests`, `StuckReleaseStepTests` |
| `HALUnitResources.retire` listener order + stop-timeout skip | `HALUnitOwnershipTests` (`HALUnitOwnershipTests.swift:57, 119, 147`) | Asserts `removeListener` before `stop`; tests `stop: -50` still disposes | Update `startedUnitRetiresInOrder` to expect `removeListener` after `dispose`; add stop-timeout (`60`, `0x10004003`) skip tests | Yes | `HALUnitOwnershipTests` |
| Remove `route_resolve` & `default_input_uid` from `AudioUnitLane` | `AudioUnitLaneReporting.readForOperation` (`CoreAudioLaneReporting.swift:70-80`) | Lists 8 operation names | Lists 6 operation names (removes `route_resolve`, `default_input_uid`) | Yes | `CoreAudioReadTelemetryTests.everyLaneJobNameIsMapped` |
| Remove `route_resolve` & `default_input_uid` | `DebugFaultEndpoint.audioUnitStallOperation` (`DebugFaultEndpoint.swift:662`) | Validates `unit:read:<name>` against `readForOperation` | Automatically refuses `unit:read:route_resolve` / `default_input_uid`; update `CrashQualificationEndpointTests.swift:95` to `unit:read:running_probe` | Yes (test) | `CrashQualificationEndpointTests` |
| Remove `route_resolve` | `AudioCaptureManagerResolutionTests.swift` | 7 tests use `FirstReadGate` on `routeResolver` as pause point | Update cold-start tests to pause at `prepare()` or assert 0 lane reads; update warm tests to pause at `isRunningOnLane` / `warmBindCompatibleOnLane` | Yes (test) | `AudioCaptureManagerResolutionTests` |
| Remove `route_resolve` | `AudioUnitLaneCallSiteTests.swift:40` | Scans `HALDeviceInputSource` + `AudioCaptureManager` | Also scan `ResolvedRouteTransports`, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel` for banned `AudioDeviceEnumerator` calls | Yes (test) | `AudioUnitLaneCallSiteTests` |
| `ResolvedRouteTransports.derive` snapshot-backed | `AudioCaptureManager.swift:331` & `ResolvedRouteTransportsGridTests.swift` | Calls live `AudioDeviceEnumerator` on `@MainActor` | Reads `deviceSnapshotProvider()` only; no live defaults on `derive` | Yes | `ResolvedRouteTransportsGridTests`, `AudioUnitLaneCallSiteTests` |
| `AutoInputDeviceAuthorityFreezeTests` | `AutoInputDeviceAuthorityFreezeTests.swift:41` | Lists `ResolvedRouteTransports.swift` in `permitted` | Remove `ResolvedRouteTransports.swift` from `permitted` once it no longer calls `defaultInputDeviceID(` | Yes (test) | `AutoInputDeviceAuthorityFreezeTests` |
| `AudioCaptureInterface` defaulted additions | `FakeAudioCapture.swift` (`criticalTestSources`) + 8 other test conformers | Conform to `AudioCaptureInterface` | Compile unchanged via `extension AudioCaptureInterface` defaults; **0 lines changed in `FakeAudioCapture.swift`** | No | Build + `EnviousWispr-Critical` |
| `MicrophoneStartBudget` preflight shift | `RecordingStarterStartPathTests.swift:1790` (`preflightWaitSpendsTheBudget`) | Asserts `isSelectedModelInstalled` spends budget | Update test to assert non-mic preflight waits (`isSelectedModelInstalled`, `makeSessionConfig`, `warmUpFromCache`) do NOT spend budget while abandonment still refuses | Yes (test) | `RecordingStarterStartPathTests`, `KernelMicrophoneStartBudgetTests` |
| `audio.core_audio_read_stuck` new `recovered` properties | PostHog dashboards / HogQL queries / Sentry breadcrumbs / `telemetry-emitter-registry.txt` / `posthog-events.md` | Reads existing 6 keys (`read`, `phase`, `bound_ms`, `returned_after_ms`, `release_step`, `refused_while_stuck`) | Additive optional keys on `recovered` only; existing queries keep working; update registry row 31 & `posthog-events.md` row 13 | Yes (docs/registry) | `CoreAudioReadTelemetryTests`, `telemetry-registry` CI check |

---

## 7. Failure-mode × caller table

| Failure mode | Origin | Caller | Expected UX | Expected persisted state | Expected metadata stamp | Expected retry |
|---|---|---|---|---|---|---|
| `AudioOutputUnitStop` hangs 15 s (`unretiredUnitCount < 4`) | `HALUnitResources.retire` on `retireQueue` | Background teardown (`AudioCaptureManager.performEngineTeardown`) | **None** — next dictation press succeeds after `<= 1.0 s` grace (0 ms once age >= 1 s) | None | `audio.core_audio_read_stuck` `timed_out` (`release_step=stop`) at 5 s; `recovered` at 15 s with `refused_while_stuck=0`, `stop_os_status`, `skipped_dispose=true` | Automatic (decoupled open succeeds immediately) |
| `AudioOutputUnitStop` returns `ETIMEDOUT` (`60`) or `MACH_RCV_TIMED_OUT` (`0x10004003`) | `HALUnitResources.retire` | `retireQueue` | None; callback storage leaked safely until exit | None | `stop_os_status=60` (or `268451843`), `skipped_dispose=true`, `uninitialize_os_status`/`dispose_os_status` omitted; `permanentlyUnretiredUnits += 1` | Next 3 opens allowed until cap 4 |
| `unretiredUnitCount >= 4` (4 stuck or zombie units) | `AudioUnitLane.open` admission | `HALDeviceInputSource.prepare` -> `RecordingStarter` / `RecordingSessionKernel` | Existing `TerminalNoticeReason.micNotResponding` notice ("can't reach your microphone. Try restarting your Mac") | None | `AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.lane_wedged")`; Sentry `ENVIOUSWISPR-9G`; `refused_while_stuck += 1` if retire stuck | User relaunches app (reclaims all zombie AUHALs) |
| `microphone_start` hangs > 5 s on `openQueue` | `AudioUnitLane.open` | `HALDeviceInputSource.prepare` | Existing `micNotResponding` notice | None | `audio.core_audio_read_stuck` `timed_out` (`microphone_start`); on late return: `recovered` with `open_outcome`, `open_step`, `open_os_status`; late unit retired on `retireQueue` | Automatic once `openQueue` recovers |
| Preflight await (`isSelectedModelInstalled` / `warmUpFromCache` / `makeSessionConfig`) takes 2-4 s | `RecordingStarter` / `RecordingSessionKernel` | Dictation start | Recording starts normally with full 5 s mic budget (no false `mic_not_responding`) | Normal take | None (healthy start) | N/A |
| `AudioDeviceSnapshot == nil` at cold start or stale while `CoreAudioQueryLane` is stuck | `AudioDeviceList.snapshot` | `AudioCaptureManager`, `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel` | Dictation starts normally (zero MainActor block) | Normal take | `route_reason` defaults to `noBT*`, `output_transport = "unknown"`, `input_device_uid_system_default` omitted when nil | Refreshes asynchronously once `CoreAudioQueryLane` finishes |
| `kAudioHardwarePropertyServiceRestarted` while idle vs capturing | `AudioSystemEventReporter` | `AudioCaptureManager.handleAudioServiceRestarted()` | Idle: silent warm teardown (next press opens fresh). Capturing: clean interruption (`.engineLost`) | Idle: none. Capturing: interrupted terminal | Sentry breadcrumb `coreAudio.serviceRestarted`; refreshes `AudioDeviceList` | Next press opens fresh unit against restarted `coreaudiod` |
| `kAudioDevicePropertyIOStoppedAbnormally` while idle vs capturing | `HALUnitNative` listener | `HALDeviceInputSource.handleIOStoppedAbnormally` | Idle: silent `rebuild()`. Capturing: clean interruption (`.engineLost`) | Idle: none. Capturing: interrupted terminal | `btRouteLog` + existing `.engineLost` interruption telemetry | Next press opens fresh unit |
| System sleep / display sleep / screen lock | `AppLifecycleCoordinator` | `AudioCaptureManager.tearDownWarmEngineForSystemSleep()` | Silent (idle only; active capture untouched) | None | `btRouteLog` `"System sleep/lock — tearing down warm engine"` | Next press after wake opens fresh unit |
| Partial / ambiguous lookup: pinned UID not found in `AudioDeviceSnapshot` | `ResolvedRouteTransports.derive` | `AudioCaptureManager` | No UX change (telemetry-only) | None | `selected = "unknown"`, `effective` falls back to `snapshot.defaultDeviceID`'s transport or `"unknown"` | Overwritten with `actualBoundTransport` (`helper_reported`) once `prepare()` commits |

---

## 8. Caller-visible signals audit

| Signal | Producer / write | Consumers (§6 rows) | Meanings to distinguish | Falsifying case + `file:line` |
|---|---|---|---|---|
| Snapshot / last-known value | `AudioDeviceList.snapshot` (`AudioDeviceList.swift:16`) via `AudioCaptureManager.deviceSnapshotProvider` | `CaptureRouteResolver`, `ResolvedRouteTransports`, `AudioCaptureFailureExtras.swift:20`, `KernelLifecycleTelemetrySink.swift:1140`, `RecordingSessionKernel.swift:4284, 4711`, `HALDeviceInputSource.swift:857` | Current device topology vs pre-first-snapshot (`nil`) or briefly stale while `CoreAudioQueryLane` is busy | `nil` snapshot must NOT block capture or fabricate `""` UID (`AudioCaptureFailureExtras.swift:20` omits key when nil; `CaptureRouteResolver` still returns `.halDeviceInput` with user's `effectiveDeviceUID`). |
| Identity-bearing field | `HALUnitResources.generation` (`HALDeviceInputSource.swift:2031`) & `AudioCaptureManager.resolveRequestID` (`:1325`) | `handleDeviceMayHaveVanished`, `handleFormatMayHaveChanged`, new `handleIOStoppedAbnormally`, `requireCurrent` | Current live unit vs retiring/superseded unit on same `deviceID` | Retiring unit fires `IOStoppedAbnormally` on same `deviceID` after newer unit opened -> `generation != liveResources?.generation` must drop it (`HALDeviceInputSource.swift:1213`). |
| Null / unknown / zero / rounded value | `TelemetryService.coreAudioReadStuck` (`TelemetryService.swift:792`) `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `open_os_status`, `open_step` | PostHog queries, Sentry breadcrumbs, `CoreAudioReadTelemetryTests` | `0` (`noErr` success!) vs absent (`nil` = step never ran or was skipped) | `stop_os_status = 0` IS valid (`noErr`), whereas skipped `dispose` MUST omit `dispose_os_status` (never emit `0`) and set `skipped_dispose = true`. `timed_out` MUST omit all recovery-only keys (`CoreAudioReadTelemetryTests.swift:150`). |
| Boolean lifecycle marker | `HALCaptureLivenessFlag` (moved onto `HALRenderContext` / `HALUnitResources`), `HALStoppedFlag`, `AudioUnitLane.isWedged` | `captureStallWatchdogFired` (`HALDeviceInputSource.swift:884`), `drainAndForward` (`:270`), `AudioUnitLaneTests` | Live unit received routed audio vs old retiring unit drained tail; `openQueue` wedged / cap hit vs `retireQueue` busy | Old retiring unit draining a slot must NOT mark the new unit's `HALCaptureLivenessFlag` (`HALDeviceInputSource.swift:270`); 1 stuck retire must NOT set `lane.isWedged == true` (`AudioUnitLane.swift:334`). |
| Pipeline state used as UI-ready | `AudioCaptureManager.isCapturing` & `startsInFlight` (`AudioCaptureManager.swift:281`) | `tearDownWarmEngineForSystemSleep()`, `handleAudioServiceRestarted()`, `reconcileWarmEnginePolicy()` | Idle warm engine safe to tear down vs active capture or open in flight | Screen lock / sleep firing while `startsInFlight > 0` or `isCapturing == true` must NOT drop the opening/active source (`AudioCaptureManager.swift:1204`). |
| Telemetry presence/suppression pair | `audio.core_audio_read_stuck` (`timed_out` + `recovered`) vs `dictation.terminal{mic_not_responding}` | Post-fix scoreboard (`PROD-BASELINE-SCOREBOARD.md`), Sentry `ENVIOUSWISPR-9G` | OS 15 s stop timeout still visible on `audio.core_audio_read_stuck` while user-facing `mic_not_responding` & `refused_while_stuck` drop to 0 | Decoupling `retireQueue` must NOT suppress `audio.core_audio_read_stuck` for stuck `microphone_release` jobs (`AudioUnitLane.swift:548, 567`) — we still need fleet visibility into macOS 27.x StopIO hangs! |

---

## 9. Fallback source-of-truth audit

| Failure branch (§7 row) | Exact candidate expression | Source path | Why authoritative for this caller | Acceptance predicate | If none qualifies | Consumer (§6 row) |
|---|---|---|---|---|---|---|
| `AudioDeviceSnapshot == nil` during route resolution | `deviceSnapshotProvider()?.defaultOutputIsBluetooth ?? false` | `AudioDeviceList.snapshot` (populated on `CoreAudioQueryLane`) | Output BT flag is telemetry-only (`CaptureSourceType` is always `.halDeviceInput`) | Non-nil `AudioDeviceSnapshot` | `false` (`noBTAutoInput` / `noBTUserSelectedDevice`); capture unaffected | `AudioCaptureManager.resolveSource` |
| `AudioDeviceSnapshot == nil` or missing UID during `ResolvedRouteTransports.derive` | `snapshot?.transportLabel(forUID: preferredInputDeviceIDOverride)` / `snapshot?.defaultDeviceID.flatMap { snapshot?.transportLabel(forDeviceID: $0) }` | `AudioDeviceList.snapshot` | Pre-bind estimate superseded by `actualBoundTransport` once `prepare()` commits | Non-empty transport label from snapshot | `"unknown"` (already the documented fallback in `ResolvedRouteTransports.swift:82, 106, 118`) | `AudioCaptureManager.currentResolvedRoute` -> Sentry & PostHog |
| `AudioDeviceSnapshot == nil` when reporting `inputDeviceUIDSystemDefault` | `audioCapture.cachedSystemDefaultInputDeviceUID` (`deviceSnapshotProvider()?.defaultInputDeviceUID`) | `AudioDeviceList.snapshot` | Diagnostic-only telemetry field; calling live CoreAudio on `@MainActor` during a mic-stuck failure risks freezing the UI | Non-nil non-empty `String` from `AudioDeviceSnapshot` | `nil` (key omitted from Sentry extras & `CaptureStallContext` / `NoAudioContext` / `ZeroPeakContext`) | `AudioCaptureFailureExtras`, `KernelLifecycleTelemetrySink`, `RecordingSessionKernel`, `HALDeviceInputSource` |
| `AudioOutputUnitStop` returns `ETIMEDOUT` or `MACH_RCV_TIMED_OUT` | Skip `Uninitialize` + `Dispose`; keep `unmanaged` + `scratch` | `HALUnitResources.isStopTimeoutStatus(stopStatus)` | Avoids stacking a second/third 15 s Mach-IPC timeout on `retireQueue` while guaranteeing zero UAF if a render callback survives | `stopStatus == OSStatus(ETIMEDOUT) \|\| stopStatus == HALUnitResources.machRcvTimedOut` | Run full `Uninitialize` + `Dispose`; free callback storage iff `(stopStatus ?? noErr) == noErr && disposeStatus == noErr` | `HALUnitResources.retire` -> `AudioUnitLane` cap counter |
| `retireRunningStartedAt == nil` while `retireOutstanding` non-empty (grace window) | `state.retireRunningStartedAt ?? state.retireOldestEnqueuedAt ?? now()` | `AudioUnitLane.State` | Handles the microsecond window between `retire()` enqueue and `retireQueue` block start | Non-nil `ContinuousClock.Instant` | `now()` (applies full 1.0 s grace window defensively) | `AudioUnitLane.open` grace wait |

---

## 10. File-by-file changes & Chunked Build Map (Step 8)

### 10.1 Chunked Build Map (Strictly Disjoint File Ownership)

Chunks are ordered by dependency; **no file appears in more than one chunk**. Chunks 1, 2, and 3 can be built sequentially or in parallel once their tiny interfaces are agreed (Chunk 1 -> Chunk 2 -> Chunk 3 -> Chunk 4 -> Chunk 5 is cleanest; Chunks 2 & 3 are mutually disjoint and independent of Chunk 1 except Chunk 3 consumes `AudioDeviceSnapshot` from Chunk 2 and Chunk 4 wires `CoreAudioLaneReporting` against Chunk 1's `AudioUnitLane` types).

| Chunk | Goal | Owned Files (disjoint) | Depends on | Per-Chunk Verification |
|---|---|---|---|---|
| **Chunk 1: Decoupled `retireQueue`, Grace Window, Cap 4, Quit Barrier, Stop-Timeout Skip, Per-Unit Liveness & Listener Reorder** | Pillar 1 + Pillar 3 items 1-2 + `IOStoppedAbnormally` + `RecoveryDetail` producer | `Sources/EnviousWisprAudio/AudioUnitLane.swift`<br>`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`<br>`Tests/EnviousWisprTests/Audio/AudioUnitLaneTests.swift`<br>`Tests/EnviousWisprTests/Audio/HALUnitOwnershipTests.swift`<br>`Tests/EnviousWisprTests/Audio/HALSourceLaneReadTests.swift` | None | `AudioUnitLaneTests`, `StuckReleaseStepTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `HALPrepareLifecycleTests` |
| **Chunk 2: Cached `AudioDeviceSnapshot`, Remove `route_resolve`, Eliminate `@MainActor` HAL Reads & Sleep/Restart Manager Hooks** | Pillar 2 items 2-3 + Pillar 3 manager hooks | `Sources/EnviousWisprAudio/AudioDeviceManager.swift`<br>`Sources/EnviousWisprAudio/CaptureRouteResolver.swift`<br>`Sources/EnviousWisprAudio/ResolvedRouteTransports.swift`<br>`Sources/EnviousWisprAudio/AudioCaptureInterface.swift`<br>`Sources/EnviousWisprAudio/AudioCaptureManager.swift`<br>`Tests/EnviousWisprTests/Audio/AudioDeviceSnapshotReaderTests.swift`<br>`Tests/EnviousWisprTests/Audio/CaptureRouteResolverTests.swift`<br>`Tests/EnviousWisprTests/Audio/ResolvedRouteTransportsGridTests.swift`<br>`Tests/EnviousWisprTests/Audio/AudioCaptureManagerResolutionTests.swift` | Chunk 1 (for `HALDeviceInputSource.cachedDefaultInputDeviceUID` wiring — or keep that 1-line setter in Chunk 1 & wire in Chunk 2!) | `AudioDeviceSnapshotReaderTests`, `CaptureRouteResolverTests`, `ResolvedRouteTransportsGridTests`, `AudioCaptureManagerResolutionTests`, `AudioCaptureManagerRetireFenceTests`, `AudioCaptureManagerStopFenceTests` |
| **Chunk 3: Pipeline `@MainActor` HAL Removal & `MicrophoneStartBudget` Preflight Shift** | Pillar 2 items 1 & 3 (Pipeline + Starter) | `Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift`<br>`Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift`<br>`Sources/EnviousWisprPipeline/RecordingSessionKernel.swift`<br>`Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingStarter.swift`<br>`Tests/EnviousWisprTests/Pipeline/AudioCaptureFailureExtrasTests.swift`<br>`Tests/EnviousWisprTests/Pipeline/KernelMicrophoneStartBudgetTests.swift`<br>`Tests/EnviousWisprTests/App/RecordingStarterStartPathTests.swift` | Chunk 2 (`cachedSystemDefaultInputDeviceUID`) | `AudioCaptureFailureExtrasTests`, `KernelMicrophoneStartBudgetTests`, `RecordingStarterStartPathTests`, `KernelLifecycleTelemetrySinkTests` |
| **Chunk 4: AppKit Wiring (Sleep/Lock, `ServiceRestarted`, Snapshot Provider) + Slow-Recovery Telemetry & Registry** | Pillar 3 items 3-4 (AppKit) + Pillar 4 | `Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift`<br>`Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift`<br>`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift`<br>`Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift`<br>`Sources/EnviousWisprServices/TelemetryService.swift`<br>`scripts/telemetry-emitter-registry.txt`<br>`Tests/EnviousWisprTests/App/CoreAudioReadTelemetryTests.swift`<br>`Tests/EnviousWisprTests/App/CrashQualificationEndpointTests.swift` | Chunks 1 & 2 | `CoreAudioReadTelemetryTests`, `CrashQualificationEndpointTests`, `AudioEventRouterTests`, `AudioDeviceListSnapshotTests` |
| **Chunk 5: Structural Drift Guards & Local Knowledge Update** | Lock zero `@MainActor` HAL regression + local docs | `Tests/EnviousWisprTests/Architecture/AudioUnitLaneCallSiteTests.swift`<br>`Tests/EnviousWisprTests/Architecture/AutoInputDeviceAuthorityFreezeTests.swift`<br>*(local main checkout, gitignored)* `.claude/knowledge/posthog-events.md` | Chunks 1–4 | `AudioUnitLaneCallSiteTests`, `AutoInputDeviceAuthorityFreezeTests`, `TestInventoryFreezeTests` |

*(Explicit check: `Project.swift` and `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift` are NOT in any chunk and MUST NOT be edited.)*

### 10.2 File-by-file summary

- **`Sources/EnviousWisprAudio/AudioUnitLane.swift`**: Add serial `retireQueue`, `retireGraceWindow = .seconds(1)`, `maxUnretiredUnits = 4`, `OpenOutcome`, `RecoveryDetail`, `ReleaseProgress.recordResult`/`unitDisposed`, age-based grace wait on `.open` (interruptible via `job.graceWake`), `disposeLate` routing to `retireQueue`, quit barrier chaining `queue` -> `retireQueue` when an open is in flight, and `RecoveryDetail?` parameter on `Hooks.operationRecovered`.
- **`Sources/EnviousWisprAudio/HALDeviceInputSource.swift`**: Scope `HALCaptureLivenessFlag` per `HALUnitResources` and guard `drainAndForward()` `:270` on `!stopped.isSet()`; skip `Uninitialize`+`Dispose` in `HALUnitResources.retire()` ONLY on `ETIMEDOUT (60)` / `MACH_RCV_TIMED_OUT (0x10004003)`; move `removeListener` after `stop`/`uninitialize`/`dispose`; record `RecoveryDetail` + `unitDisposed` on `ReleaseProgress`; route `failedOpenError` from `HALUnitNative.open` and `prepare()` `disposeLate` onto `retireQueue`; replace `lane.run("default_input_uid")` (`:857`) with `cachedDefaultInputDeviceUID`; subscribe to `kAudioDevicePropertyIOStoppedAbnormally` with generation-guarded `handleIOStoppedAbnormally`.
- **`Sources/EnviousWisprAudio/AudioDeviceManager.swift`**: Add `defaultOutputDeviceID` read to `AudioDeviceSnapshotReader.PropertyReads` and store `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport` + transport helpers on `AudioDeviceSnapshot`.
- **`Sources/EnviousWisprAudio/CaptureRouteResolver.swift`**: Add pure `resolve(preferredInputDeviceUID:snapshot:)` / `resolve(preferredInputDeviceUID:btOutputActive:)`.
- **`Sources/EnviousWisprAudio/ResolvedRouteTransports.swift`**: Remove live `AudioDeviceEnumerator` default closures from `derive(...)` (default to `{ nil }`) so no caller can hit live CoreAudio on `@MainActor`.
- **`Sources/EnviousWisprAudio/AudioCaptureInterface.swift`**: Add defaulted `cachedSystemDefaultInputDeviceUID`, `tearDownWarmEngineForSystemSleep()`, `handleAudioServiceRestarted()`.
- **`Sources/EnviousWisprAudio/AudioCaptureManager.swift`**: Add `deviceSnapshotProvider`; delete `laneRouteDecision` (`route_resolve` off `AudioUnitLane`); feed cached snapshot into `CaptureRouteResolver`, `ResolvedRouteTransports.derive`, `cachedSystemDefaultInputDeviceUID`, and `HALDeviceInputSource.cachedDefaultInputDeviceUID`; implement `tearDownWarmEngineForSystemSleep()` and `handleAudioServiceRestarted()`.
- **`Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift`**, **`KernelLifecycleTelemetrySink.swift`**, **`RecordingSessionKernel.swift`**: Replace all 4 `@MainActor` `AudioDeviceEnumerator.defaultInputDeviceUID()` calls with `audioCapture.cachedSystemDefaultInputDeviceUID`; shift `microphoneDeadline` past `adapter.warmUpFromCache()` in `RecordingSessionKernel.preWarm` when `!audioCapture.isStartAbandoned(...)`.
- **`Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingStarter.swift`**: Shift `microphoneStartDeadline` past `isSelectedModelInstalled()` and `makeSessionConfig(armRecovery: true)` in both `start()` and `toggle(source:)` when `!audioCapture.isStartAbandoned(...)`.
- **`Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift`**: Wire `audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in audioDeviceList?.snapshot }`.
- **`Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift`**: Register & remove `willSleepNotification`, `screensDidSleepNotification`, and `com.apple.screenIsLocked` observers calling `audioCapture.tearDownWarmEngineForSystemSleep()`.
- **`Sources/EnviousWisprAppKit/App/AudioSystemEventReporter.swift`**: Register & remove `kAudioHardwarePropertyServiceRestarted` listener on a background queue, forwarding to `audioCapture.handleAudioServiceRestarted()` + `onAudioDeviceEvent()`.
- **`Sources/EnviousWisprAppKit/App/CoreAudioLaneReporting.swift`** & **`Sources/EnviousWisprServices/TelemetryService.swift`**: Remove `route_resolve` & `default_input_uid` from `readForOperation`; map `RecoveryDetail` onto closed `OpenOutcome`/`OpenStep` + `stop_os_status`/`uninitialize_os_status`/`dispose_os_status`/`skipped_dispose`/`open_os_status` on `recovered` rows only.
- **`scripts/telemetry-emitter-registry.txt`** & *(local)* **`.claude/knowledge/posthog-events.md`**: Document the new `recovered`-only diagnostic properties on `audio.core_audio_read_stuck`.

---

## 11. Testing

### Mandatory upfront answers (`.claude/rules/testing-philosophy.md`)

1. **Class of every touched/new suite:**
   - `.productOutcome`: `AudioUnitLaneTests`, `HALUnitOwnershipTests`, `HALSourceLaneReadTests`, `AudioCaptureManagerResolutionTests`, `RecordingStarterStartPathTests`, `KernelMicrophoneStartBudgetTests`, `AudioDeviceSnapshotReaderTests` — when these fail, the user sees a false "can't reach your microphone" lockout, a stuck mic after sleep/restart, a crash/UAF on teardown, or a hung quit.
   - `.observabilityContract`: `StuckReleaseStepTests`, `CoreAudioReadTelemetryTests`, `AudioCaptureFailureExtrasTests`, `ResolvedRouteTransportsGridTests` — when these fail, PostHog/Sentry loses slow-recovery `OSStatus`/`OpenStep` visibility or leaks PII/forbidden keys.
   - `.driftGuard`: `AudioUnitLaneCallSiteTests`, `AutoInputDeviceAuthorityFreezeTests`, `CrashQualificationEndpointTests` — when these fail, a synchronous `@MainActor` CoreAudio read or unmapped lane job silently re-enters the codebase.
   - Zero new untagged suites (satisfies `TestInventoryFreezeTests`).
2. **Real boundary:** Touches real CoreAudio capture lifecycle (`HALDeviceInputSource` / `AudioUnitLane` / `AudioCaptureManager`). Relies on the existing `.realBoundary` capture suites (`AudioCaptureManagerLiveInputTests`) plus the mandatory **Live UAT** on real macOS hardware (`§11.1`) exercising real AUHAL start/stop, `force_core_audio_stall(10,unit:retire)`, Parakeet + Whisper, and real Cocoa quit.
3. **Cases NOT written, and why:**
   - Intel x86_64 or macOS 13 AudioUnit/HAL behavior (unsupported; target is macOS 14+ Apple Silicon).
   - Real 15-second kernel/Mach `HALC_ProxyIOContext` StopIO fault injection inside unit tests (non-deterministic OS kernel state; tested deterministically via injected `HALNativeCalls` returning `ETIMEDOUT`/`MACH_RCV_TIMED_OUT` in `HALUnitOwnershipTests` and via `force_core_audio_stall(10,unit:retire)` in Live UAT).
   - Editing or adding cases to `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift` or `Project.swift` `criticalTestSources` (frozen per `testing-philosophy.md RULE: cloud-critical-tests-are-fixed`).

### Unit test matrix & `keep-tests-short` budget

Estimated net product LOC: ~420 lines. Estimated net test LOC: ~320 lines (strictly `<=` net product LOC per `testing-philosophy.md RULE: keep-tests-short`).

| Test file | Suite class | New / updated test cases |
|---|---|---|
| `Tests/EnviousWisprTests/Audio/AudioUnitLaneTests.swift` | `.productOutcome` & `.observabilityContract` | (1) Stuck retire (`age >= 1.0 s`) allows `.open` with 0 ms wait while `unretiredUnitCount < 4`; (2) Fresh healthy retire (`age < 1.0 s`) sequences `.open` until retire completes or 1.0 s grace expires (deterministic `ManualTimers`); (3) Cancel/abandon during 1.0 s grace wakes immediately without running native open; (4) 4 stuck or un-disposed retires hit `maxUnretiredUnits` cap and refuse 5th `.open` with `.wedged`; (5) `disposeLate` runs on `retireQueue` without blocking next `.open`; (6) `StuckReleaseStepTests` verifies `release_step = stop`, `refused_while_stuck = 0` under cap, `refused_while_stuck = 1` at cap, and `RecoveryDetail` propagation. |
| `Tests/EnviousWisprTests/Audio/HALUnitOwnershipTests.swift` | `.productOutcome` | (1) Update `startedUnitRetiresInOrder` for `removeListener` after `dispose`; (2) `stop` returning `ETIMEDOUT (60)` or `MACH_RCV_TIMED_OUT (0x10004003)` skips `uninitialize` & `dispose`, sets `skippedDispose = true`, keeps callback storage; (3) Hot-unplug `stop` (`-50`, `!dev`) still runs `uninitialize` & `dispose`; (4) Per-unit `HALCaptureLivenessFlag` + `!stopped.isSet()` guard prevents retiring consumer drain from marking new unit live. |
| `Tests/EnviousWisprTests/Audio/HALSourceLaneReadTests.swift` | `.productOutcome` | Verify all 4 quit tests still pass with decoupled `retireQueue`; add `IOStoppedAbnormally` test (idle warm -> retires; live -> interrupts `.engineLost`; stale generation -> ignored). |
| `Tests/EnviousWisprTests/Audio/AudioDeviceSnapshotReaderTests.swift` | `.productOutcome` | Verify `defaultInputDeviceUID`, `defaultOutputDeviceID`, `defaultOutputDeviceTransport`, and `defaultOutputIsBluetooth` populate from single snapshot pass. |
| `Tests/EnviousWisprTests/Audio/AudioCaptureManagerResolutionTests.swift` | `.productOutcome` | Verify cold `resolveSource` submits 0 reads to `AudioUnitLane` (succeeds even while `retire` is blocked); update paused-resolution tests to gate `isRunningOnLane`/`prepare()`; add `tearDownWarmEngineForSystemSleep` (idle tears down; capturing/opening ignored) and `handleAudioServiceRestarted` (idle tears down; capturing interrupts `.engineLost`). |
| `Tests/EnviousWisprTests/Audio/ResolvedRouteTransportsGridTests.swift` | `.observabilityContract` | Verify snapshot-backed derivation with zero live CoreAudio defaults. |
| `Tests/EnviousWisprTests/Pipeline/AudioCaptureFailureExtrasTests.swift` | `.observabilityContract` | Verify `inputDeviceUIDSystemDefault` reads `audioCapture.cachedSystemDefaultInputDeviceUID` (nil omits key, non-nil stamps key). |
| `Tests/EnviousWisprTests/Pipeline/KernelMicrophoneStartBudgetTests.swift` & `Tests/EnviousWisprTests/App/RecordingStarterStartPathTests.swift` | `.productOutcome` | Verify `isSelectedModelInstalled`, `warmUpFromCache`, and `makeSessionConfig` do NOT spend the 5 s `MicrophoneStartBudget`, while an already-abandoned start still refuses and `preWarm` + `startEnginePhase` + rebuild still share one budget. |
| `Tests/EnviousWisprTests/App/CoreAudioReadTelemetryTests.swift` | `.observabilityContract` | Update `everyLaneJobNameIsMapped` (`>= 6`, without `route_resolve`/`default_input_uid`); verify `stop_os_status`, `uninitialize_os_status`, `dispose_os_status`, `skipped_dispose`, `open_outcome`, `open_step`, `open_os_status` appear ONLY on `recovered` and never on `timed_out`. |
| `Tests/EnviousWisprTests/App/CrashQualificationEndpointTests.swift` | `.driftGuard` | Update `unit:read:route_resolve` -> `unit:read:running_probe`; assert `unit:read:route_resolve` is now refused (`ERR bad_arg`). |
| `Tests/EnviousWisprTests/Architecture/AudioUnitLaneCallSiteTests.swift` & `AutoInputDeviceAuthorityFreezeTests.swift` | `.driftGuard` | Extend `AudioUnitLaneCallSiteTests` to scan `ResolvedRouteTransports.swift`, `AudioCaptureFailureExtras.swift`, `KernelLifecycleTelemetrySink.swift`, and `RecordingSessionKernel.swift`; remove `ResolvedRouteTransports.swift` from `AutoInputDeviceAuthorityFreezeTests.permitted`. |

### 11.1 Live UAT spec (Before-vs-After Comparison)

- **Subsystem touched:** Heart path (audio capture lifecycle, `AudioUnitLane`, `HALDeviceInputSource`, `AudioCaptureManager`, `RecordingStarter`).
- **Driver:** `Tests/RuntimeUAT/wispr_eyes.py` (`test_recording()` / `test_ptt()`) + `AudioRig` + OpenAI echo TTS + `Tests/RuntimeUAT/faultInjection.py` (`force_core_audio_stall(10,unit:retire)`).
- **Input sentence (exact text):** `"I checked the metrics from this morning and the error rate looks flat."`
- **Expected token:** `"metrics"` and `"flat"` in `observed_transcript`.
- **Preconditions:** Worktree freshly built (`scripts/build-dev-app.sh`), running PID/executable path verified from this worktree, Dev-app lock claimed, front-door preflight & audio routing verified under `.claude/rules/code-uat.md` RULE: uat-starts-at-the-front-door.
- **Core acceptance criterion:** Heart path succeeds on BOTH Parakeet and Whisper under `warmEnginePolicy = .seconds30` (3 takes + idle teardown) and `warmEnginePolicy = .off` (3 back-to-back takes) — raw transcript lands in clipboard, no crash, no overlay-stuck, start latency within baseline table (`§3a.2`).
- **Feature acceptance criterion (before-vs-after proof):**
  1. Launch worktree Dev app with `EW_FAULT_INJECTION=1` and `warmEnginePolicy = .off`.
  2. Arm `force_core_audio_stall(10,unit:retire)`.
  3. Complete Take 1 -> triggers `microphone_release` on `retireQueue` which stalls for 10 s.
  4. Immediately (~0.2 s after Take 1 stop) start Take 2 with `"I checked the metrics from this morning and the error rate looks flat."` -> **Take 2 succeeds** (opens after `<= 1.0 s` grace, zero `mic_not_responding` notice, transcript contains `"metrics"` and `"flat"`).
  5. At ~3 s into the stall, start Take 3 -> **Take 3 succeeds with 0 ms grace wait** (head retire age >= 1.0 s).
  6. After 10 s, verify Dev app log / telemetry shows `audio.core_audio_read_stuck` `timed_out` (at 5 s) and `recovered` (at ~10 s) with `read = microphone_release`, `refused_while_stuck = 0`, and `stop_os_status = 0`.
  7. Run user-style Cocoa quit (`Cmd+Q` / `applicationWillTerminate`) -> app exits cleanly within termination budget, next launch dictates cleanly.
  8. Restore `warmEnginePolicy = .seconds30` and normal launch; release Dev-app lock.
- **Evidence:** Record exact before-vs-after scoreboard (`baseline-before.md` vs `uat-after.md`), spoken sentences, expected tokens, observed transcripts, latency numbers, telemetry payloads, and app path in the PR body.

### 11.2 Other test obligations

- Full local filtered `scripts/xcode-test.sh` across all affected suites during chunk build, plus `scripts/xcode-test.sh` full push proof (Step 5 of `phase3-validation.md`) before PR push.
- Verify `scripts/check-dependency-direction.sh` passes (zero forbidden module imports).
- No manual founder hardware test required beyond Live UAT above; post-release production comparison (`PROD-BASELINE-SCOREBOARD.md` Queries A/B/C) runs after `>= 7 days` & `>= 5,000` starts.

---

## 12. Blast radius & rollback

- **Modules touched:** `EnviousWisprAudio`, `EnviousWisprPipeline`, `EnviousWisprServices`, `EnviousWisprAppKit`, `scripts/telemetry-emitter-registry.txt`, `Tests/EnviousWisprTests`.
- **Modules NOT touched:** `EnviousWisprCore`, `EnviousWisprASR`, `EnviousWisprLLM`, `EnviousWisprLocalPolish`, `EnviousWisprLlamaEngine`, `EnviousWisprEG1Engine`, `EnviousWisprPostProcessing`, `EnviousWisprStorage`, `EnviousWisprWordCheck`, `EnviousWisprLivePreview`, `EnviousWisprDesktopEffects`, `EnviousWisprObservabilityCore`, `Project.swift`, `Package.swift`, `Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift`.
- **App text:** None (zero new or changed UI strings; no localization catalog edits required).
- **Rollback plan:** Single clean `git revert <merge-sha>`. All telemetry changes are additive optional properties on `audio.core_audio_read_stuck` (no schema migration, no persisted state, no breaking API change).

---

## 13. Ship criteria

- [x] Local unmodified-`main` baseline (`@baseline-runner` #32) and production baseline (`@telemetry-reader` #27) locked and recorded in §1.2 and §3a.
- [ ] Codex Step 4 Coverage (once) and Step 5 Grounded Review reach `PROCEED-AS-PLANNED`; Gate 2 approved.
- [ ] All 5 chunks implemented with strictly disjoint ownership; zero edits to `Project.swift` `criticalTestSources` or `FakeAudioCapture.swift`.
- [ ] All filtered and full local `scripts/xcode-test.sh` suites pass, including `AudioUnitLaneCallSiteTests`, `CoreAudioReadTelemetryTests`, `AutoInputDeviceAuthorityFreezeTests`, and `TestInventoryFreezeTests`.
- [ ] `scripts/check-dependency-direction.sh` passes.
- [ ] Live UAT (`§11.1`) passes on Parakeet + Whisper (`seconds30` + `off`), proves before-vs-after fix under `force_core_audio_stall(10,unit:retire)`, and passes user-style quit check.
- [ ] Whole-diff Codex review clean; all findings adjudicated and resolved.
- [ ] Zero em-dashes / en-dashes in human-facing content (no UI strings added/changed).
- [ ] Architecture DoD satisfied (`§2.5` item 6, `§3b`, `§3c`, zero new dependency edges, zero `AppState` growth).
- [ ] Post-release production verification scheduled via `PROD-BASELINE-SCOREBOARD.md` Queries A/B/C after `>= 7 days` & `>= 5,000` starts.

---

## 14. Open questions

None blocking Gate 2. Explicit ask for `@codex-reviewer`:
1. Verify the `retireQueue` 1.0 s age-based grace window (`headStart = retireRunningStartedAt ?? retireOldestEnqueuedAt`) + interruptible `job.graceWake` + `retireAndWait` quit-barrier chaining (`queue` -> `retireQueue` when an open is in flight) for any subtle deadlock, lock inversion, or `whenAvailable` / `isIdle` flicker.
2. Verify the `MicrophoneStartBudget` preflight shift proof (`!isStartAbandoned` guard before shifting past `isSelectedModelInstalled`, `warmUpFromCache`, and `makeSessionConfig`) against all PTT + Toggle abandonment and supersession paths.
3. Verify the `HALUnitResources.retire()` stop-timeout skip (`ETIMEDOUT` `60` / `MACH_RCV_TIMED_OUT` `0x10004003` only) and `removeListener` reorder preserve `storageReleased == false` safety and hot-unplug disposal.

---

## 15. Related

- GitHub issues: `#4934` (primary), `#4631` (folded — built-in false `mic_not_responding`), `#4601` (predecessor — audio-unit lane), `#4021` (predecessor — `CoreAudioQueryLane` & `AudioDeviceSnapshot`), `#317` (user-visible bugs), `#319` (`docs/feature-requests/issue-319-2026-04-18-q2-hardening-epic.md`).
- Predecessor plans: `docs/feature-requests/issue-4601-2026-11-15-mic-start-release-off-main.md`, `docs/feature-requests/issue-4934-2026-11-26-release-stuck-step.md` (PR `#5011`).
- Investigation & baseline artifacts:
  - Audio analysis: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132117-4934-audio-analysis-9cb9/analysis.md`
  - Production baseline scoreboard: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-132033-4934-telemetry-2e66/PROD-BASELINE-SCOREBOARD.md`
  - Competitor audit: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-150349-4934-competitor-audio-b0d6/REPORT.md`
  - CoreAudio research: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-150745-4934-coreaudio-research-e0b9/REPORT.md`
  - Local baseline receipt: `/Users/m4pro_sv/Developer/AgentArtifacts/enviouswispr/runs/2026/11/20261128-152810-4934-baseline-before-a290/baseline-before.md`
