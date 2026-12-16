import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation
import os
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline

#if DEBUG
  @MainActor
  @Suite("Crash qualification endpoint", .tags(.harnessContract, .localParallel))
  struct CrashQualificationEndpointTests {
    private func makeEndpoint(
      action: @escaping (DebugFaultEndpoint.QualificationAction) -> Void = { _ in },
      child: (@MainActor () async -> LocalPolishProcessManager.QualificationChildSignal?)? = nil,
      coreAudioStall: ((Duration) -> Void)? = nil,
      audioUnitStall: ((AudioUnitLane.Operation, Duration) -> Void)? = nil
    ) -> DebugFaultEndpoint {
      let clock = FakeClock()
      let engine = FakeEngine(behavior: .batchSuccess(text: "x"), clock: clock)
      let steps = LimbSteps(
        snippetExpansion: SnippetExpansionStep(),
        wordCorrection: WordCorrectionStep(),
        learnedWordCheck: LearnedWordCheckStep(),
        fillerRemoval: FillerRemovalStep(),
        emojiFormatter: EmojiFormatterStep(),
        inverseTextNormalization: InverseTextNormalizationStep(),
        englishSpelling: EnglishSpellingStep(target: .text),
        llmPolish: LLMPolishStep(
          keychainManager: KeychainManager(), localPolishers: .llamaForTests),
        englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
        emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
      func makeDriver() -> KernelDictationDriver {
        let kernel = RecordingSessionKernel(
          adapter: engine,
          audioCapture: FakeAudioCapture(),
          vad: FakeVADSignalSource(),
          currentTick: { 0 }, sleepTicks: { _ in },
          processText: { raw, _ in raw },
          store: { _, _, _ in }, deliver: { _, _ in .pasted },
          engineMutationScope: .alwaysAllowedForTesting,
          minimumRecordingTicks: 0)
        let observer = KernelHeartPathTelemetryObserver(
          kernel: kernel, audioCapture: FakeAudioCapture(),
          emitter: HeartPathTelemetryEmitter(
            backend: .parakeet, captureTelemetry: CaptureTelemetryState()),
          emitLifecycleEvent: { _ in })
        return KernelDictationDriver(
          kernel: kernel, observer: observer,
          outcome: KernelFinalizationOutcome(), context: KernelSessionContext(),
          steps: steps, adapter: engine,
          engineMutationScope: .alwaysAllowedForTesting)
      }
      return DebugFaultEndpoint(
        audioCapture: nil,
        drivers: DictationDriverRoster(parakeet: makeDriver(), whisper: makeDriver()),
        activeBackend: { .parakeet }, qualificationAction: action, qualificationChildTrap: child,
        coreAudioStall: coreAudioStall, audioUnitStall: audioUnitStall)
    }

    // MARK: - #4601 §3.9: the audio-unit stall selector

    final class StallSpy {
      var query: [Duration] = []
      var unit: [(AudioUnitLane.Operation, Duration)] = []
    }

    private func stallEndpoint(_ spy: StallSpy) -> DebugFaultEndpoint {
      makeEndpoint(
        coreAudioStall: { spy.query.append($0) },
        audioUnitStall: { spy.unit.append(($0, $1)) })
    }

    @Test("the legacy command still arms the query lane, and only it")
    func legacyStallArmsTheQueryLane() async {
      let spy = StallSpy()
      let endpoint = stallEndpoint(spy)
      #expect(await endpoint.handleForTesting(command: "force_core_audio_stall(5)") == "OK")
      #expect(spy.query == [.seconds(5)])
      #expect(spy.unit.isEmpty)
    }

    @Test(
      "a unit selector arms exactly that audio-unit lane operation",
      arguments: [
        ("unit:open", AudioUnitLane.Operation.open), ("unit:retire", .retire),
        ("unit:read:running_probe", .read("running_probe")),
        ("unit:read:warm_bind_check", .read("warm_bind_check")),
      ])
    func unitSelectorArmsItsOperation(_ input: (String, AudioUnitLane.Operation)) async {
      let spy = StallSpy()
      let endpoint = stallEndpoint(spy)
      let reply = await endpoint.handleForTesting(command: "force_core_audio_stall(20,\(input.0))")
      #expect(reply == "OK")
      #expect(spy.unit.map(\.0) == [input.1])
      #expect(spy.unit.map(\.1) == [.seconds(20)])
      #expect(spy.query.isEmpty, "a unit arm never falls back to the query lane")
    }

    @Test(
      "a bad duration or selector arms nothing",
      arguments: [
        "force_core_audio_stall(0,unit:open)", "force_core_audio_stall(31,unit:open)",
        "force_core_audio_stall(x,unit:open)", "force_core_audio_stall(5,open)",
        "force_core_audio_stall(5,unit:start)", "force_core_audio_stall(5,unit:read:)",
        "force_core_audio_stall(5,unit:read:not_a_lane_read)",
        "force_core_audio_stall(5,unit:read:route_resolve)",
        "force_core_audio_stall(5,unit:read:default_input_uid)",
        "force_core_audio_stall(5,unit:read:microphone_start)",
        "force_core_audio_stall(5,unit:open,extra)", "force_core_audio_stall(0)",
      ])
    func badStallCommandsArmNothing(_ command: String) async {
      let spy = StallSpy()
      let endpoint = stallEndpoint(spy)
      #expect(await endpoint.handleForTesting(command: command) == "ERR bad_arg")
      #expect(spy.unit.isEmpty && spy.query.isEmpty)
    }

    @Test("a unit command with no unit lane wired says so and arms nothing")
    func unitStallWithoutDependency() async {
      var queried = false
      let endpoint = makeEndpoint(coreAudioStall: { _ in queried = true })
      #expect(
        await endpoint.handleForTesting(command: "force_core_audio_stall(5,unit:open)")
          == "ERR no_dependency")
      #expect(queried == false)
    }

    @Test(arguments: ["qualification_trap", "qualification_abort"])
    func actionWaitsForSuccessfulReply(command: String) async {
      var actions: [DebugFaultEndpoint.QualificationAction] = []
      let endpoint = makeEndpoint { actions.append($0) }
      let request = await endpoint.qualificationRequestForTesting(command: command)
      #expect(request.reply == "OK qualification_armed")
      #expect(request.armID != nil)
      #expect(actions.isEmpty)
      endpoint.completeQualificationReply(id: request.armID, succeeded: true)
      #expect(actions == [command == "qualification_trap" ? .trap : .abort])
      endpoint.completeQualificationReply(id: request.armID, succeeded: true)
      #expect(actions.count == 1)
      #expect(
        await endpoint.handleForTesting(command: command) == "ERR qualification_already_armed")
    }

    @Test func failedReplyCancelsOnlyItsArm() async {
      var actions: [DebugFaultEndpoint.QualificationAction] = []
      let endpoint = makeEndpoint { actions.append($0) }
      let first = await endpoint.qualificationRequestForTesting(command: "qualification_trap")
      endpoint.completeQualificationReply(id: first.armID, succeeded: false)
      #expect(actions.isEmpty)
      let second = await endpoint.qualificationRequestForTesting(command: "qualification_abort")
      #expect(second.reply == "OK qualification_armed")
      #expect(second.armID != first.armID)
      endpoint.completeQualificationReply(id: first.armID, succeeded: true)
      #expect(actions.isEmpty)
      endpoint.completeQualificationReply(id: second.armID, succeeded: true)
      #expect(actions == [.abort])
    }

    @Test func rejectedRequestsCannotStealPendingAction() async {
      var actions: [DebugFaultEndpoint.QualificationAction] = []
      let endpoint = makeEndpoint { actions.append($0) }
      let first = await endpoint.qualificationRequestForTesting(command: "qualification_trap")
      let duplicate = await endpoint.qualificationRequestForTesting(command: "qualification_abort")
      let unknown = await endpoint.qualificationRequestForTesting(command: "qualification_typo")
      let unauthenticated = await endpoint.qualificationRequestForTesting(
        command: "qualification_abort", authenticated: false)
      #expect(duplicate.reply == "ERR qualification_already_armed")
      #expect(unknown.reply == "ERR unknown_command")
      #expect(unauthenticated.reply == "ERR auth")
      for rejected in [duplicate, unknown, unauthenticated] {
        #expect(rejected.armID == nil)
        endpoint.completeQualificationReply(id: rejected.armID, succeeded: false)
      }
      #expect(actions.isEmpty)
      endpoint.completeQualificationReply(id: first.armID, succeeded: true)
      #expect(actions == [.trap])
    }

    @Test func unauthenticatedAndUnknownRequestsCannotArm() async {
      var actions: [DebugFaultEndpoint.QualificationAction] = []
      let endpoint = makeEndpoint { actions.append($0) }
      let wrongToken = await endpoint.qualificationRequestForTesting(
        command: "qualification_trap", authenticated: false)
      let unknown = await endpoint.qualificationRequestForTesting(command: "qualification_trapp")
      #expect(wrongToken.reply == "ERR auth")
      #expect(unknown.reply == "ERR unknown_command")
      #expect(wrongToken.armID == nil)
      #expect(unknown.armID == nil)
      endpoint.completeQualificationReply(id: wrongToken.armID, succeeded: true)
      endpoint.completeQualificationReply(id: unknown.armID, succeeded: true)
      #expect(actions.isEmpty)
    }

    @Test func stopCancelsPendingReply() async {
      var actions: [DebugFaultEndpoint.QualificationAction] = []
      let endpoint = makeEndpoint { actions.append($0) }
      let request = await endpoint.qualificationRequestForTesting(command: "qualification_trap")
      #expect(request.reply == "OK qualification_armed")
      #expect(request.armID != nil)
      #expect(actions.isEmpty)
      endpoint.stop()
      endpoint.completeQualificationReply(id: request.armID, succeeded: true)
      #expect(actions.isEmpty)
    }

    @Test func ownedChildSignalDispatchesOnceWithFixedFacts() async {
      var calls = 0
      let endpoint = makeEndpoint(child: {
        calls += 1
        return LocalPolishProcessManager.QualificationChildSignal(pid: 4242, generation: 7)
      })
      let request = await endpoint.qualificationRequestForTesting(
        command: "qualification_child_trap")
      #expect(
        request.reply
          == "OK qualification_child_signal pid=4242 generation=7 role=local_polish_server")
      #expect(request.armID == nil)
      #expect(calls == 1)
    }

    @Test func ownedChildMissingDependencyAndRefusalAreDistinct() async {
      let absent = makeEndpoint()
      #expect(
        await absent.handleForTesting(command: "qualification_child_trap") == "ERR no_dependency")
      var calls = 0
      let refused = makeEndpoint(child: {
        calls += 1
        return nil
      })
      #expect(
        await refused.handleForTesting(command: "qualification_child_trap")
          == "ERR no_owned_ready_process")
      #expect(calls == 1)
    }

    @Test func ownedChildUnauthenticatedAndUnknownRequestsCannotDispatch() async {
      var calls = 0
      let endpoint = makeEndpoint(child: {
        calls += 1
        return LocalPolishProcessManager.QualificationChildSignal(pid: 4242, generation: 7)
      })
      let unauthorized = await endpoint.qualificationRequestForTesting(
        command: "qualification_child_trap", authenticated: false)
      #expect(unauthorized.reply == "ERR auth")
      #expect(
        await endpoint.handleForTesting(command: "qualification_child_trap pid=99")
          == "ERR unknown_command")
      #expect(calls == 0)
      #expect(
        await endpoint.handleForTesting(command: "qualification_child_trap")
          == "OK qualification_child_signal pid=4242 generation=7 role=local_polish_server")
      #expect(calls == 1)
    }

    @Test func delayedChildReplyCannotClaimHostFatalArm() async throws {
      var actions: [DebugFaultEndpoint.QualificationAction] = []
      let signals = SignalPipelineLogger()
      var release: CheckedContinuation<Void, Never>?
      var finished = false
      var childResult: (reply: String, armID: UUID?)?
      var currentFact = LocalPolishProcessManager.QualificationChildSignal(pid: 4242, generation: 7)
      let endpoint = makeEndpoint(
        action: { actions.append($0) },
        child: {
          guard finished == false else { return nil }
          let observed = currentFact
          await withCheckedContinuation { continuation in
            release = continuation
            // Publish the releasable gate before announcing entry.
            Task { @MainActor in
              await signals.log("child entered", level: .info, category: "Qualification")
            }
          }
          return observed
        })
      let childTask = Task { @MainActor in
        guard Task.isCancelled == false else { return }
        childResult = await endpoint.qualificationRequestForTesting(
          command: "qualification_child_trap")
        // Completion belongs to the actual subject, not the injected stub.
        await signals.log("child completed", level: .info, category: "Qualification")
      }
      defer {
        finished = true
        let pending = release
        release = nil
        pending?.resume()
        childTask.cancel()
      }
      _ = try await signals.waitForEntry(matching: { $0.message == "child entered" })
      let continuation = try #require(release)
      let host = await endpoint.qualificationRequestForTesting(command: "qualification_trap")
      #expect(host.reply == "OK qualification_armed")
      #expect(host.armID != nil)
      currentFact = LocalPolishProcessManager.QualificationChildSignal(pid: 4343, generation: 8)
      release = nil
      continuation.resume()
      _ = try await signals.waitForEntry(matching: { $0.message == "child completed" })
      let child = try #require(childResult)
      #expect(
        child.reply
          == "OK qualification_child_signal pid=4242 generation=7 role=local_polish_server")
      #expect(child.armID == nil)
      endpoint.completeQualificationReply(id: child.armID, succeeded: true)
      #expect(actions.isEmpty)
      endpoint.completeQualificationReply(id: host.armID, succeeded: true)
      #expect(actions == [.trap])
    }

    @Test func missingChildEntryDeadlineFailsFast() async {
      let signals = SignalPipelineLogger()
      do {
        // test-fixture-timer: exercise the existing waiter's no-signal deadline.
        _ = try await signals.waitForEntry(
          matching: { $0.message == "never sent" }, timeout: .milliseconds(10))
        Issue.record("A missing child entry unexpectedly satisfied the waiter")
      } catch {
        #expect(error is TimeoutError)
      }
    }


    // #4021 Live UAT seam (lives here because this suite already builds a full endpoint): the
    // `force_core_audio_stall(N)` command arms the shared Core Audio lane for 1...30 seconds and
    // refuses anything else without arming.
    @Test("force_core_audio_stall arms the lane for N seconds; bad arguments and a missing lane refuse")
    func coreAudioStallCommand() async {
      let armed = OSAllocatedUnfairLock(initialState: [Duration]())
      let endpoint = makeEndpoint(coreAudioStall: { stall in armed.withLock { $0.append(stall) } })
      #expect(await endpoint.handleForTesting(command: "force_core_audio_stall(5)") == "OK")
      #expect(armed.withLock { $0 } == [.seconds(5)])
      for bad in ["force_core_audio_stall(0)", "force_core_audio_stall(31)", "force_core_audio_stall(x)",
        "force_core_audio_stall(nan)", "force_core_audio_stall()"]
      {
        #expect(await endpoint.handleForTesting(command: bad) == "ERR bad_arg", "\(bad)")
      }
      #expect(armed.withLock { $0 } == [.seconds(5)], "a refused command arms nothing")
      #expect(
        await makeEndpoint().handleForTesting(command: "force_core_audio_stall(5)")
          == "ERR no_dependency")
    }
  }
#endif
