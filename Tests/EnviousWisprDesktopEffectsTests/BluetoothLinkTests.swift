import CoreAudio
import Testing
import os

@testable import EnviousWisprDesktopEffects

/// Every operation, including permission and route reads, uses this fixture.
@Suite("Fast Bluetooth connection without recording", .tags(.productOutcome))
struct BluetoothLinkTests {
  private typealias Link = LiveBluetoothLink

  enum Fault: CaseIterable {
    case denied, revoked, wrongDefault, wrongUID, empty, multiple, zeroID, output, unreadable
    case refused, partial, write, replaced, redirected, untouched, size, token, count, enabled,
      beforeStart
    case start, duringStart, lostConsent, changedAfterStart
  }

  private final class Device: Sendable {
    struct State {
      var allowed = true
      var authorized = true
      var stream: UInt32 = 17
      var currentInput: UInt32 = 7
      var calls = [String]()
      var stopError = false
      var destroyError = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let fault: Fault?
    init(_ fault: Fault? = nil) { self.fault = fault }

    // Deliberately distinct from the supplied IOProc function pointer.
    static let token: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in -1 }
    static var pointer: UnsafeMutableRawPointer {
      unsafeBitCast(token, to: UnsafeMutableRawPointer.self)
    }

    func operation(_ name: String) -> Link.Driver.Operation {
      { [state, fault] device, token in
        guard device == 7, unsafeBitCast(token, to: UnsafeMutableRawPointer.self) == Self.pointer
        else { return -1 }
        return state.withLock { s in
          s.calls.append(name)
          if name == "start" {
            if fault == .duringStart { s.allowed = false }
            if fault == .lostConsent { s.authorized = false }
            if fault == .start { return -1 }
          }
          if name == "stop" && s.stopError { return -1 }
          if name == "destroy" && s.destroyError { return -1 }
          return noErr
        }
      }
    }

    func open() throws -> (valid: @Sendable () -> Bool, stop: @Sendable () -> Bool)? {
      @Sendable func isInputUsage(_ address: AudioObjectPropertyAddress) -> Bool {
        address.mSelector == kAudioDevicePropertyIOProcStreamUsage
          && address.mScope == kAudioObjectPropertyScopeInput
          && address.mElement == kAudioObjectPropertyElementMain
      }
      let hal = Link.Driver(
        authorized: { [state, fault] in fault != .denied && state.withLock { $0.authorized } },
        defaultInput: { [state, fault] in
          fault == .wrongDefault ? 8 : state.withLock { $0.currentInput }
        },
        uid: { [fault] in $0 == 7 && fault != .wrongUID ? "a\u{301}:input" : "á:input" },
        streams: { [state, fault] id, scope in
          guard id == 7 else { return nil }
          if scope == kAudioObjectPropertyScopeOutput {
            if fault == .unreadable { return nil }
            return fault == .output ? [18] : []
          }
          guard scope == kAudioObjectPropertyScopeInput else { return nil }
          if fault == .empty { return [] }
          if fault == .multiple { return [17, 18] }
          if fault == .zeroID { return [0] }
          return [state.withLock { $0.stream }]
        },
        create: { [state, fault] id, _, token in
          guard id == 7 else { return -1 }
          state.withLock { $0.calls.append("create") }
          if fault == .refused { return -1 }
          token = Self.token
          return fault == .partial ? -1 : noErr
        },
        write: { [state, fault] id, address, value in
          guard id == 7, isInputUsage(address), value.mIOProc == Self.pointer,
            value.mNumberStreams == 1, value.mStreamIsOn == 0
          else { return -1 }
          state.withLock {
            $0.calls.append("disable")
            if fault == .replaced { $0.stream = 18 }
            if fault == .redirected { $0.currentInput = 8 }
          }
          return fault == .write ? -1 : noErr
        },
        read: { [state, fault] id, address, bytes, value in
          guard id == 7, isInputUsage(address), bytes == 16, value.mIOProc == Self.pointer,
            value.mNumberStreams == 1, value.mStreamIsOn != 0
          else { return -1 }
          let started = state.withLock { s in
            s.calls.append("verify")
            if fault == .beforeStart { s.allowed = false }
            return s.calls.contains("start")
          }
          if fault == .untouched { return noErr }
          if fault == .size { bytes -= 1 }
          if fault == .token { value.mIOProc = UnsafeMutableRawPointer(bitPattern: 0x5416)! }
          if fault == .count { value.mNumberStreams = 2 }
          value.mStreamIsOn = fault == .enabled || (started && fault == .changedAfterStart) ? 1 : 0
          return noErr
        },
        start: operation("start"), stop: operation("stop"), destroy: operation("destroy"))
      return try Link.open(
        7, "a\u{301}:input",
        { [state, fault] in fault != .revoked && state.withLock { $0.allowed } },
        using: hal)
    }
  }

  @Test("Refusal never leaves an unverified connection running", arguments: Fault.allCases)
  func refused(_ fault: Fault) throws {
    let device = Device(fault)
    #expect(try device.open() == nil)
    let calls = device.state.withLock { $0.calls }
    switch fault {
    case .denied, .revoked, .wrongDefault, .wrongUID, .empty, .multiple, .zeroID, .output,
      .unreadable:
      #expect(calls.isEmpty)
    case .refused: #expect(calls == ["create"])
    case .partial: #expect(calls == ["create", "destroy"])
    case .start, .duringStart, .lostConsent, .changedAfterStart:
      #expect(calls.filter { $0 != "verify" } == ["create", "disable", "start", "stop", "destroy"])
    default:
      #expect(calls.filter { $0 != "verify" } == ["create", "disable", "destroy"])
    }
  }

  @Test(
    "Lost consent or stream replacement invalidates the link. Shutdown is final",
    arguments: ["consent", "revoked", "stream", "stop", "destroy"])
  func release(_ reason: String) throws {
    let device = Device()
    let result = try device.open()
    let link = try #require(result)
    #expect(
      device.state.withLock { $0.calls } == ["create", "disable", "verify", "start", "verify"])
    #expect(link.valid())
    device.state.withLock {
      if reason == "consent" { $0.authorized = false }
      if reason == "revoked" { $0.allowed = false }
      if reason == "stream" { $0.stream = 18 }
      $0.stopError = reason == "stop"
      $0.destroyError = reason == "destroy"
    }
    let safe = reason != "stop" && reason != "destroy"
    if safe { #expect(link.valid() == false) }
    #expect(link.stop() == safe)
    #expect(link.stop() == safe)
    #expect(link.valid() == false)
    let exits = device.state.withLock { $0.calls.filter { $0 == "stop" || $0 == "destroy" } }
    #expect(exits == ["stop", "destroy"])
  }

  @Test("Inconclusive cleanup during open must reach the owner", arguments: [true, false])
  func uncertain(_ started: Bool) {
    let device = Device(started ? .duringStart : .write)
    device.state.withLock {
      $0.stopError = started
      $0.destroyError = !started
    }
    #expect(throws: Link.Failure.unverifiedCleanup) { try device.open() }
  }
}
