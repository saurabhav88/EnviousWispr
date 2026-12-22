import CoreAudio
import Foundation
import os

/// #5416. What macOS says about Fast Bluetooth Mode now. Display only: each sound mode
/// change repeats the full checks.
package enum FastBluetoothSupport: String, Sendable {
  /// No connected headset offers the mode.
  case none
  /// A connected headset offers it, but it is not the selected microphone and sound output.
  case connected
  /// macOS does not allow it now. A Bluetooth keyboard, mouse or game controller can cause this.
  case blocked
  case ready
}

/// #5416. The driver answers this at each read. The app never saves it and has no brand list.
package enum FastBluetoothKind: String, Sendable {
  /// macOS offers a call mode with good sound in both directions. It can be entered early.
  case twoWay = "two_way"
  /// Each other headset with a microphone. Its call mode always makes music sound worse,
  /// so the connection stays open only after a dictation and only while nothing plays.
  case ordinary
}

package struct FastBluetoothCapability: Sendable, Equatable {
  package var support = FastBluetoothSupport.none
  package var kind = FastBluetoothKind.twoWay
  /// The product code, the same for each unit of a model. Never a name or an address.
  package var model: String?
  /// The answer is about a connected headset that is not the selected microphone.
  package var otherHeadset = false
}

/// #5416. Evidence about an already chosen device. Never use this to select the microphone.
/// Keep the peer identifiers local to the format interval.
struct BluetoothHeadsetSnapshot: Sendable, Equatable {
  enum Mode: UInt32, Sendable {
    case music = 0x7461_636C  // tacl
    case call = 0x7473_636F  // tsco
  }

  enum Activity: Sendable { case idle, own, foreign }

  let input: AudioDeviceID
  let output: AudioDeviceID
  let inputUID: String
  let outputUID: String
  let mode: Mode
  let kind: FastBluetoothKind
  /// The rate that brings an ordinary headset back to music mode. nil when it lists none.
  let musicHz: Double?
  let inputHz: Double
  let outputHz: Double
  let stereo: Bool
  /// macOS permits a new entry now. Read only in music mode: a held headset that macOS
  /// blocks later must stay readable, so that its music can come back.
  let entry: Bool
  let activity: Activity
  let muted: Bool
  let left: Float?
  let right: Float?
  let master: Float?

  var high: Bool { mode == .call && inputHz == 48_000 && outputHz == 48_000 && stereo }

  /// The silent connection can hold this call mode. It carries no sound, so the rate of an
  /// ordinary headset does not matter.
  var linkable: Bool { kind == .ordinary ? mode == .call : high }

  var eligible: Bool { mode == .music && entry && activity == .idle && coherentControls }

  /// #5416. Already in call mode with no other client on the mic. This can continue
  /// or adopt an interval. It never authorizes the write that enters call mode.
  var resumable: Bool { mode == .call && activity != .foreign && coherentControls }

  var coherentControls: Bool {
    // An ordinary headset never gets the entry command, and its maker decides which volume
    // controls it has. The return still waits for two equal readings.
    if kind == .ordinary {
      return [left, right, master].compactMap { $0 }.allSatisfy { (0...1).contains($0) }
    }
    return switch (mode, left, right, master) {
    case (.music, let l?, let r?, nil): (0...1).contains(l) && (0...1).contains(r)
    case (.call, nil, nil, let level?): (0...1).contains(level)
    default: false
    }
  }

  /// The oldest system with a passed live check. Each headset answers for itself in `stereo`.
  static let isSupportedSystem: Bool = {
    if #available(macOS 26, *) { return true }
    return false
  }()

  // Keep the client list only long enough to subscribe to those exact clients.
  // Membership is not part of pair equality and never survives in the interval.
  typealias Reading = (pair: BluetoothHeadsetSnapshot, clients: HeadsetClients)

  /// Both endpoints must be the live physical defaults. The microphone resolver may
  /// legitimately choose something else, in which case there is nothing to switch.
  static func read(input: AudioDeviceID) -> Reading? {
    guard isSupportedSystem, !Thread.isMainThread else { return nil }
    return read(input: input, using: .live)
  }

  struct Reads {
    var word: (AudioObjectID, AudioObjectPropertySelector) -> UInt32?
    var string: (AudioObjectID, AudioObjectPropertySelector) -> String?
    var devices: () -> [AudioDeviceID]?
    var related: (AudioDeviceID) -> [AudioDeviceID]?
    var liveRate: (AudioDeviceID, AudioObjectPropertyScope, Int) -> Double?
    var stereo: (AudioDeviceID) -> FastBluetoothSupport
    var musicRate: (AudioDeviceID) -> Double?
    var mute: (AudioDeviceID) -> Bool?
    /// A missing control is distinct from an unreadable control.
    var level: (AudioDeviceID, UInt32) throws -> Float?
    var clients: (AudioDeviceID, AudioDeviceID) -> HeadsetClients?

    static var live: Self {
      .init(
        word: HeadsetHAL.word, string: HeadsetHAL.string,
        devices: { AudioDeviceEnumerator.systemDeviceIDs(requireComplete: true) },
        related: { HeadsetHAL.list($0, kAudioDevicePropertyRelatedDevices) },
        liveRate: HeadsetHAL.liveRate, stereo: HeadsetHAL.stereo, musicRate: HeadsetHAL.musicRate,
        mute: { HeadsetHAL.flag($0, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput) },
        level: HeadsetHAL.level,
        clients: HeadsetClients.read)
    }
  }

  fileprivate static func endpoints(input: AudioDeviceID, using hw: Reads)
    -> (output: AudioDeviceID, inputUID: String, outputUID: String)?
  {
    let system = HeadsetHAL.system
    guard input != kAudioObjectUnknown,
      hw.word(system, kAudioHardwarePropertyDefaultInputDevice) == input,
      let output = hw.word(system, kAudioHardwarePropertyDefaultOutputDevice),
      output != kAudioObjectUnknown, input != output
    else { return nil }

    let models = [input, output].compactMap { id -> String? in
      guard hw.word(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBluetooth
      else { return nil }
      return hw.string(id, kAudioDevicePropertyModelUID)
    }
    guard models.count == 2, !models[0].isEmpty, models[0].utf8.elementsEqual(models[1].utf8)
    else { return nil }

    // The verified headset reports disjoint self-only lists. Reject a third
    // endpoint or contradictory relationships, even for identical models.
    guard let inRelated = hw.related(input), let outRelated = hw.related(output),
      (inRelated == [input] && outRelated == [output])
        || (inRelated.count == 2 && outRelated.count == 2
          && Set(inRelated) == [input, output] && Set(outRelated) == [input, output]),
      let ids = hw.devices(), ids.contains(input), ids.contains(output)
    else { return nil }
    var identities = [AudioDeviceID: String]()
    var unique = Set<String>()
    for id in ids {
      guard id != kAudioObjectUnknown, identities[id] == nil,
        let uid = hw.string(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty,
        unique.insert(uid).inserted
      else { return nil }
      identities[id] = uid
    }
    guard let i = identities[input], let o = identities[output],
      i.hasSuffix(":input"), o.hasSuffix(":output"), i.utf8.count > 6,
      i.utf8.dropLast(6).elementsEqual(o.utf8.dropLast(7)),
      hw.word(system, kAudioHardwarePropertyDefaultInputDevice) == input,
      hw.word(system, kAudioHardwarePropertyDefaultOutputDevice) == output
    else { return nil }
    return (output, i, o)
  }

  /// One answer for the screen. A selected pair can be ready or blocked. Any other
  /// capable output only shows that the person has such a headset.
  static func capability(input: AudioInputDevice?, using hw: Reads) -> FastBluetoothCapability {
    if let input, let pair = endpoints(input: input.id, using: hw),
      pair.inputUID.utf8.elementsEqual(input.uid.utf8)
    {
      let support = hw.stereo(pair.output)
      if support == .ready || support == .blocked {
        return .init(support: support, model: product(pair.output, hw))
      }
      // macOS offers no two-way mode here. The connection can still stay open after a dictation.
      if support == .none, hw.word(pair.output, HeadsetHAL.profile) != nil {
        return .init(support: .ready, kind: .ordinary, model: product(pair.output, hw))
      }
    }
    var other: FastBluetoothCapability?
    for id in hw.devices() ?? []
    where hw.word(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBluetooth {
      guard let uid = hw.string(id, kAudioDevicePropertyDeviceUID), uid.hasSuffix(":output"),
        hw.stereo(id) != .none
      else { continue }
      var found = FastBluetoothCapability(support: .connected, model: product(id, hw))
      guard let input, !input.uid.utf8.dropLast(6).elementsEqual(uid.utf8.dropLast(7)) else {
        return found
      }
      found.otherHeadset = true
      other = other ?? found
    }
    return other ?? .init()
  }

  /// The model UID is "<product> <maker>", for example "2027 4c" for Apple. Only these two
  /// numbers can leave this function, never a name.
  private static func product(_ output: AudioDeviceID, _ hw: Reads) -> String {
    let parts = hw.string(output, kAudioDevicePropertyModelUID)?.split(separator: " ") ?? []
    guard parts.count == 2, let code = UInt16(parts[0], radix: 16),
      let maker = UInt16(parts[1], radix: 16)
    else { return "other" }
    let product = String(code, radix: 16)
    return maker == 0x4c ? product : "\(String(maker, radix: 16)):\(product)"
  }

  /// The call rates of Bluetooth headsets: narrow, wide and super wide band, and Apple's 24 kHz.
  private static let ordinaryRates: [Double] = [8_000, 16_000, 24_000, 32_000, 48_000]

  static func read(input: AudioDeviceID, using hw: Reads) -> Reading? {
    let system = HeadsetHAL.system
    guard let (output, i, o) = endpoints(input: input, using: hw),
      let profile = hw.word(output, HeadsetHAL.profile), let mode = Mode(rawValue: profile),
      case let offer = hw.stereo(output),
      case let kind = offer == .none ? FastBluetoothKind.ordinary : .twoWay,
      case let rates = kind == .ordinary ? ordinaryRates : [16_000, 24_000, 48_000],
      let inputHz = hw.liveRate(input, kAudioObjectPropertyScopeInput, 1),
      case let stereoHz = hw.liveRate(output, kAudioObjectPropertyScopeOutput, 2),
      let outputHz = stereoHz
        ?? (mode == .call ? hw.liveRate(output, kAudioObjectPropertyScopeOutput, 1) : nil),
      // A released mic can still report 48 kHz in the music profile.
      rates.contains(inputHz), (mode == .call ? rates : [44_100, 48_000]).contains(outputHz),
      let muted = hw.mute(output), let clients = hw.clients(input, output),
      clients.input == input, clients.output == output, let activity = clients.activity,
      let sample = try? Self(
        input: input, output: output, inputUID: i, outputUID: o, mode: mode, kind: kind,
        musicHz: kind == .ordinary ? hw.musicRate(output) : nil,
        inputHz: inputHz, outputHz: outputHz, stereo: stereoHz != nil,
        entry: mode == .music && offer == .ready, activity: activity, muted: muted,
        left: hw.level(output, 1), right: hw.level(output, 2), master: hw.level(output, 0)),
      sample.coherentControls,
      hw.word(output, HeadsetHAL.profile) == profile,
      hw.string(input, kAudioDevicePropertyDeviceUID)?.utf8.elementsEqual(i.utf8) == true,
      hw.string(output, kAudioDevicePropertyDeviceUID)?.utf8.elementsEqual(o.utf8) == true,
      hw.word(system, kAudioHardwarePropertyDefaultInputDevice) == input,
      hw.word(system, kAudioHardwarePropertyDefaultOutputDevice) == output
    else { return nil }
    return (sample, clients)
  }
}

extension BluetoothFormatSession {
  /// Display eligibility only. Preparation always repeats the full hardware,
  /// speaker and client checks before issuing a command.
  nonisolated package static func fastBluetoothCapability(_ selected: AudioInputDevice?)
    -> FastBluetoothCapability
  {
    guard BluetoothHeadsetSnapshot.isSupportedSystem, !Thread.isMainThread else { return .init() }
    return BluetoothHeadsetSnapshot.capability(input: selected, using: .live)
  }
}

// MARK: - Checked native reads, performed only off the main and audio threads

private enum HeadsetHAL {
  static let system = AudioObjectID(kAudioObjectSystemObject)
  static let profile: UInt32 = 0x6176_6370  // avcp
  /// The voice connection opened or closed. A notice only, it has no value to read.
  static let voice: UInt32 = 0x7363_6F6E  // scon
  static let global = kAudioObjectPropertyScopeGlobal

  static func address(_ key: UInt32, _ scope: UInt32 = global, _ element: UInt32 = 0)
    -> AudioObjectPropertyAddress
  {
    .init(mSelector: key, mScope: scope, mElement: element)
  }

  private static func read<T: BitwiseCopyable>(
    _ id: AudioObjectID, _ property: AudioObjectPropertyAddress, _ initial: T
  ) -> T? {
    var property = property
    var value = initial
    var bytes = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
      AudioObjectGetPropertyData(id, &property, 0, nil, &bytes, $0)
    }
    return status == noErr && bytes == MemoryLayout<T>.size ? value : nil
  }

  static func word(_ id: AudioObjectID, _ key: UInt32) -> UInt32? {
    read(id, address(key), UInt32(0))
  }

  static func flag(_ id: AudioObjectID, _ key: UInt32, _ scope: UInt32 = global) -> Bool? {
    guard let value = read(id, address(key, scope), UInt32(0)), value <= 1 else { return nil }
    return value == 1
  }

  static func string(_ id: AudioObjectID, _ key: UInt32) -> String? {
    var property = address(key)
    var value: Unmanaged<CFString>?
    let bytes = UInt32(MemoryLayout.size(ofValue: value))
    var size = bytes
    guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr,
      size == bytes, let value
    else { return nil }
    let text = value.takeRetainedValue()
    guard CFGetTypeID(text) == CFStringGetTypeID() else { return nil }
    return text as String
  }

  static func list(_ id: AudioObjectID, _ key: UInt32, _ scope: UInt32 = global) -> [UInt32]? {
    AudioDeviceEnumerator.objectIDs(of: id, selector: key, scope: scope, requireComplete: true)
  }

  static func liveRate(_ id: AudioDeviceID, _ scope: UInt32, _ channels: Int) -> Double? {
    guard CoreAudioDeviceLiveness.classify(deviceID: id, requireBoolean: true) == .alive,
      AudioDeviceEnumerator.channelCount(for: id, scope: scope, requireComplete: true) == channels,
      let nominal = read(id, address(kAudioDevicePropertyNominalSampleRate), Double.zero),
      let stream = read(
        id, address(kAudioDevicePropertyStreamFormat, scope), AudioStreamBasicDescription()),
      stream.mSampleRate == nominal, stream.mChannelsPerFrame == channels
    else { return nil }
    return nominal
  }

  /// The block comes first: a headset that macOS moved to a lower quality can lose its
  /// stereo channels. A driver without the block property allows the mode.
  static func stereo(_ output: AudioDeviceID) -> FastBluetoothSupport {
    var offered = address(0x7368_7370)  // shsp
    guard AudioObjectHasProperty(output, &offered) else { return .none }
    // An unreadable answer is not an ordinary headset. It would get the wrong way back to music.
    guard let offers = flag(output, offered.mSelector) else { return .connected }
    guard offers else { return .none }
    var allowed = address(0x7368_616C)  // shal
    if AudioObjectHasProperty(output, &allowed), flag(output, allowed.mSelector) != true {
      return .blocked
    }
    var format = address(0x6274_666F)  // btfo
    var settable: DarwinBoolean = false
    guard
      list(output, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        == [1, 2],
      AudioObjectIsPropertySettable(output, &format, &settable) == noErr, settable.boolValue
    else { return .connected }
    return .ready
  }

  /// The highest listed output rate of music quality. The headset lists it also in call mode.
  static func musicRate(_ output: AudioDeviceID) -> Double? {
    var property = address(kAudioDevicePropertyAvailableNominalSampleRates)
    var bytes: UInt32 = 0
    let size = MemoryLayout<AudioValueRange>.size
    guard AudioObjectGetPropertyDataSize(output, &property, 0, nil, &bytes) == noErr,
      bytes > 0, Int(bytes).isMultiple(of: size)
    else { return nil }
    var ranges = [AudioValueRange](repeating: .init(), count: Int(bytes) / size)
    guard AudioObjectGetPropertyData(output, &property, 0, nil, &bytes, &ranges) == noErr,
      Int(bytes) == ranges.count * size
    else { return nil }
    return ranges.map(\.mMaximum).filter { [44_100, 48_000].contains($0) }.max()
  }

  private enum ControlError: Error { case unreadable }

  static func level(_ output: AudioDeviceID, _ element: UInt32) throws -> Float? {
    var property = address(
      kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, element)
    guard AudioObjectHasProperty(output, &property) else { return nil }
    guard let level = read(output, property, Float.zero), level.isFinite else {
      throw ControlError.unreadable
    }
    return level
  }

  static func localProcess() -> AudioObjectID? {
    var pid = getpid()
    var object: UInt32 = 0
    var bytes = UInt32(MemoryLayout<UInt32>.size)
    var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
    let status = withUnsafePointer(to: &pid) {
      AudioObjectGetPropertyData(
        system, &property, UInt32(MemoryLayout<pid_t>.size), $0, &bytes, &object)
    }
    guard status == noErr, bytes == MemoryLayout<UInt32>.size, object != kAudioObjectUnknown,
      word(object, kAudioProcessPropertyPID) == UInt32(pid)
    else { return nil }
    return object
  }
}

// MARK: - Input ownership

/// Reading the device flag alone misses clients joining an already running mic.
/// Reading IsRunningInput alone misses clients with no active input stream.
struct HeadsetClients: Sendable {
  struct Process: Sendable {
    let running: Bool
    let recording: Bool
    let playing: Bool
    let inputs: Set<AudioDeviceID>
    let outputs: Set<AudioDeviceID>

    var idle: Bool {
      !running && !recording && !playing && inputs.isEmpty && outputs.isEmpty
    }
  }

  let input: AudioDeviceID
  let output: AudioDeviceID
  let running: Bool
  let local: AudioObjectID?
  let processes: [AudioObjectID: Process]

  var playing: Bool { processes.values.contains { $0.playing && $0.outputs.contains(output) } }

  /// Our own start and stop sounds do not count. They would end each fast repeat.
  var playingElsewhere: Bool {
    processes.contains { $0.key != local && $0.value.playing && $0.value.outputs.contains(output) }
  }

  var activity: BluetoothHeadsetSnapshot.Activity? {
    activity(duringOutputChangeOf: nil)
  }

  /// Only an in-flight player's own output notice can use this narrower
  /// check. Entry, command and settlement snapshots always use strict reads.
  fileprivate func activity(duringOutputChangeOf player: AudioObjectID?)
    -> BluetoothHeadsetSnapshot.Activity?
  {
    guard !processes.isEmpty else { return nil }
    var localInput = false
    var localOutputOverlap = false
    for (id, process) in processes {
      // The output flags and output device list are separate HAL reads.
      // During an output restart they may describe opposite sides of a stop.
      if id == player, !running, !process.recording, process.inputs.isEmpty,
        process.outputs.isEmpty || process.outputs == [output]
      {
        continue
      }
      if process.inputs.contains(input) {
        guard id == local, process.inputs == [input] else { return .foreign }
        // A local device can remain attached through the final stream stop.
        // Keep it occupied until membership AND the running flag have cleared.
        guard !running || process.running else { return nil }
        localInput = true
      } else if !process.inputs.isEmpty && process.outputs.contains(output) {
        // A call can keep using the laptop mic and move just its speakers
        // onto this headset. A pure music player has no attached mic.
        guard id == local else { return .foreign }
        localOutputOverlap = true
      }
      // #5416. A recorder of system sound names no device at all. A mic inside a private
      // aggregate is still listed for its client, so this row is not on the headset.
      // The device flag below still vetoes a running mic that no listed client explains.
      if process.running, process.recording, !process.playing, process.inputs.isEmpty,
        process.outputs.isEmpty
      {
        continue
      }
      guard process.running || (!process.recording && !process.playing),
        !process.recording || !process.inputs.isEmpty,
        !process.playing || !process.outputs.isEmpty,
        !process.running || !process.inputs.isEmpty || !process.outputs.isEmpty
      else { return nil }
    }
    guard !running || localInput else { return nil }
    return localInput || localOutputOverlap ? .own : .idle
  }

  static func read(input: AudioDeviceID, output: AudioDeviceID) -> Self? {
    let system = HeadsetHAL.system
    let selector = kAudioHardwarePropertyProcessObjectList
    guard let ids = HeadsetHAL.list(system, selector), !ids.isEmpty else { return nil }
    var processes = [AudioObjectID: Process]()
    var unrelated = Set<AudioDeviceID>()
    for id in ids {
      guard id != kAudioObjectUnknown, processes[id] == nil,
        let io = HeadsetHAL.flag(id, kAudioProcessPropertyIsRunning),
        let recording = HeadsetHAL.flag(id, kAudioProcessPropertyIsRunningInput),
        let playing = HeadsetHAL.flag(id, kAudioProcessPropertyIsRunningOutput),
        let inputs = devices(id, kAudioObjectPropertyScopeInput),
        let outputs = devices(id, kAudioObjectPropertyScopeOutput),
        !inputs.contains(output), !outputs.contains(input)
      else { return nil }
      // A stale handle or aggregate can hide either side of the headset.
      // An output-only player needs no extra disjoint-device checks.
      let routes = inputs.isEmpty ? inputs : inputs.union(outputs)
      for other in routes
      where other != input && other != output && unrelated.insert(other).inserted {
        guard
          AudioDeviceEnumerator.isAllowedPhysicalInputTransport(
            HeadsetHAL.word(other, kAudioDevicePropertyTransportType)),
          CoreAudioDeviceLiveness.classify(deviceID: other, requireBoolean: true) == .alive,
          let related = HeadsetHAL.list(other, kAudioDevicePropertyRelatedDevices),
          !related.contains(input), !related.contains(output)
        else { return nil }
      }
      processes[id] = Process(
        running: io, recording: recording, playing: playing, inputs: inputs, outputs: outputs)
    }
    let local = HeadsetHAL.localProcess()
    guard HeadsetHAL.list(system, selector) == ids,
      let running = HeadsetHAL.flag(input, kAudioDevicePropertyDeviceIsRunningSomewhere)
    else { return nil }
    return Self(input: input, output: output, running: running, local: local, processes: processes)
  }

  private static func devices(_ id: AudioObjectID, _ scope: UInt32) -> Set<AudioDeviceID>? {
    guard let ids = HeadsetHAL.list(id, kAudioProcessPropertyDevices, scope) else { return nil }
    let unique = Set(ids)
    guard !unique.contains(kAudioObjectUnknown), unique.count == ids.count else { return nil }
    return unique
  }
}

// MARK: - One uninterrupted observation interval

final class BluetoothHeadsetObservation: Sendable {
  private enum Change: Sendable {
    case invalidate, profile, format, processes, running, client, voice
  }

  private struct Key: Hashable, Sendable {
    let object: AudioObjectID
    let selector: UInt32
    let scope: UInt32

    var isOutput: Bool {
      scope == kAudioObjectPropertyScopeOutput || selector == kAudioProcessPropertyIsRunningOutput
    }

    func attached(_ process: HeadsetClients.Process) -> Bool {
      !process.inputs.isEmpty && (!isOutput || !process.outputs.isEmpty)
    }
  }

  private struct State: Sendable {
    var stopped = false
    var invalid = false
    var pending = 0
    var occupied = false
    // One HAL callback carries an array of changed properties. Neither its
    // length nor the number of deliveries tells us the sequence of values.
    var profiles = 0
    var mode = BluetoothHeadsetSnapshot.Mode.music
    var expected: BluetoothHeadsetSnapshot.Mode?
    var sawProfileNotice = false
    var voiceChanged = false

    func canBegin(after count: Int) -> Bool {
      !stopped && !invalid && !occupied && pending == 0 && expected == nil
        && profiles == count && (count == 0 || count == 1)
    }

    var inputRunning = false
    var verifiedStandby: AudioObjectID?
    // A list notification invalidates a snapshot. It does not count clients.
    enum Roster { case settled, pending, repeated }
    var roster = Roster.settled
    // Any stream, device or running notice revokes the proof of continued inactivity.
    var idleArrivals = Set<AudioObjectID>()
    // Only players verified on the headset on BOTH sides of listener setup.
    // Once a client acquires an input or disappears it loses this evidence.
    var players = Set<AudioObjectID>()
    // Independent history per selector. A device-list notice cannot consume
    // an input-stream stop that has not yet reached the delivery queue.
    var held = Set<Key>()
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let delivery = DispatchQueue(
    label: "com.enviouswispr.headset.events", qos: .userInitiated)
  private let worker: DispatchQueue
  private let native: HALNativeCalls
  private let clients: @Sendable () -> HeadsetClients?
  private let readProfile: @Sendable () -> BluetoothHeadsetSnapshot.Mode?
  private let changed: @Sendable () -> Void
  // Exact ObjC block handles, confined to worker. No HAL call inside the lock.
  private let registrations = OSAllocatedUnfairLock(
    uncheckedState: [HALUnitResources.ListenerRegistration]())

  var invalidated: Bool { state.withLock { $0.invalid || $0.stopped } }
  var profileEvents: Int { state.withLock { $0.profiles } }
  var sawProfileNotice: Bool { state.withLock { $0.sawProfileNotice } }
  var voiceChanged: Bool { state.withLock { $0.voiceChanged } }

  func setVerifiedStandby(_ local: AudioObjectID?) {
    state.withLock { $0.verifiedStandby = local }
  }
  var pendingActivity: Bool { state.withLock { $0.pending > 0 } }

  func permitsCommand(profileEvents expected: Int) -> Bool {
    state.withLock { $0.canBegin(after: expected) }
  }

  /// The session calls this inside its ticket decision. Take one coherent
  /// measurement without invoking callbacks or reentering Core Audio.
  func beginCommand(profileEvents expected: Int) -> Bool {
    state.withLock { state in
      guard state.canBegin(after: expected) else { return false }
      state.sawProfileNotice = false
      state.expected = expected == 0 ? .call : .music
      return true
    }
  }

  /// Close the observation window atomically with the final stable sample.
  /// Any further profile notice outside a submitted switch revokes authority.
  func confirmChange(profileEvents goal: Int) -> Bool {
    state.withLock { state in
      guard !state.stopped, !state.invalid, !state.occupied, state.pending == 0,
        state.profiles == goal, state.mode == state.expected
      else { return false }
      state.expected = nil
      return true
    }
  }

  convenience init?(
    initial: BluetoothHeadsetSnapshot.Reading, changed: @escaping @Sendable () -> Void
  ) {
    let pair = initial.pair
    guard BluetoothHeadsetSnapshot.isSupportedSystem, !Thread.isMainThread else { return nil }
    self.init(
      initial: initial, native: .live,
      worker: DispatchQueue(label: "com.enviouswispr.headset.clients", qos: .userInitiated),
      clients: { HeadsetClients.read(input: pair.input, output: pair.output) },
      readProfile: {
        HeadsetHAL.word(pair.output, HeadsetHAL.profile).flatMap {
          BluetoothHeadsetSnapshot.Mode(rawValue: $0)
        }
      },
      changed: changed)
  }

  init?(
    initial: BluetoothHeadsetSnapshot.Reading, native: HALNativeCalls, worker: DispatchQueue,
    clients: @escaping @Sendable () -> HeadsetClients?,
    readProfile: @escaping @Sendable () -> BluetoothHeadsetSnapshot.Mode?,
    changed: @escaping @Sendable () -> Void
  ) {
    self.native = native
    self.worker = worker
    self.clients = clients
    self.readProfile = readProfile
    self.changed = changed
    let pair = initial.pair
    if pair.resumable {
      // The entry is already behind this observer. It can only witness the return.
      state.withLock {
        $0.profiles = 1
        $0.mode = .call
        $0.occupied = pair.activity == .own
        $0.inputRunning = initial.clients.running
      }
    }
    guard pair.eligible || pair.resumable, worker.sync(execute: { install(initial) }), !invalidated
    else {
      stop()
      return nil
    }
  }

  deinit { stop() }

  func stop() {
    let remove = state.withLock { state in
      guard !state.stopped else { return false }
      state.stopped = true
      return true
    }
    guard remove else { return }
    // This runs after any in-flight add, including a late success. No reference
    // to self escapes deinit and an already queued callback has no authority.
    worker.async { [registrations, native] in
      let old = registrations.withLockUnchecked {
        let old = $0
        $0.removeAll()
        return old
      }
      for item in old.reversed() {
        _ = native.removeListener(item.object, item.address, item.queue, item.block)
      }
    }
  }

  private func install(_ initial: BluetoothHeadsetSnapshot.Reading) -> Bool {
    let (pair, roster) = initial
    let system = HeadsetHAL.system
    for selector in [
      kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
      kAudioHardwarePropertyDevices, kAudioHardwarePropertyServiceRestarted,
    ] {
      guard add(system, selector, .invalidate) else { return false }
    }
    for id in [pair.input, pair.output] {
      for selector in [
        kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceUID,
        kAudioDevicePropertyModelUID, kAudioDevicePropertyRelatedDevices,
        kAudioDevicePropertyTransportType, kAudioDevicePropertyIOStoppedAbnormally,
      ] {
        guard add(id, selector, .invalidate) else { return false }
      }
      let scope =
        id == pair.input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
      guard add(id, kAudioDevicePropertyNominalSampleRate, .format),
        add(id, kAudioDevicePropertyStreamConfiguration, .format, scope),
        add(id, kAudioDevicePropertyStreamFormat, .format, scope)
      else { return false }
    }
    // Only a faster answer. Without it, the silence at the end of a dictation still tells us.
    if pair.kind == .ordinary { _ = add(pair.output, HeadsetHAL.voice, .voice) }
    return add(pair.output, HeadsetHAL.profile, .profile)
      && add(pair.output, kAudioDevicePropertyDeviceIsRunningSomewhere, .format)
      && add(pair.output, kAudioObjectPropertyControlList, .format)
      && add(pair.output, kAudioDevicePropertyMute, .format, kAudioObjectPropertyScopeOutput)
      && add(pair.input, kAudioDevicePropertyDeviceIsRunningSomewhere, .running)
      && add(pair.input, kAudioDevicePropertyStreams, .format, kAudioObjectPropertyScopeInput)
      && add(system, kAudioHardwarePropertyProcessObjectList, .processes)
      // Reconcile installs the listeners and then reads the entire list again.
      // A client joining or acquiring the mic during installation blocks entry.
      && roster.input == pair.input && roster.output == pair.output
      && roster.activity == pair.activity
      && reconcile(roster)
  }

  private func add(
    _ id: AudioObjectID, _ selector: UInt32, _ change: Change,
    _ scope: UInt32 = kAudioObjectPropertyScopeGlobal
  ) -> Bool {
    guard !invalidated else { return false }
    let property = HeadsetHAL.address(selector, scope)
    let key = Key(object: id, selector: selector, scope: scope)
    let block: HALUnitResources.ListenerBlock = { [weak self] count, addresses in
      // HAL may include other properties on this object in the same delivery.
      let matches = UnsafeBufferPointer(start: addresses, count: Int(count)).reduce(into: 0) {
        if $1.mSelector == selector && $1.mScope == scope && $1.mElement == property.mElement {
          $0 += 1
        }
      }
      guard matches > 0 else {
        self?.receive(.invalidate, key: key, count: 0)
        return
      }
      self?.receive(change, key: key, count: matches)
    }
    guard native.addListener(id, property, delivery, block) == noErr else { return false }
    registrations.withLockUnchecked {
      $0.append(.init(object: id, address: property, queue: delivery, block: block))
    }
    return true
  }

  /// Fast delivery never reads the driver. Fence issuance until a process
  /// or profile change has been positively attributed on the separate worker.
  private func receive(_ change: Change, key: Key, count: Int) {
    let scan = state.withLock { state -> Bool? in
      guard !state.stopped else { return nil }
      switch change {
      case .invalidate: state.invalid = true
      case .profile:
        if state.expected == nil { state.invalid = true }
        // Delivery alone can start a fresh settlement check. Only the
        // verified profile value on the worker can confer return authority.
        if state.expected != nil { state.sawProfileNotice = true }
        state.pending += 1
        return true
      case .format: break
      case .voice: state.voiceChanged = true
      case .processes:
        guard !state.invalid else { return nil }
        // Multiple deliveries can describe one change. Only group them until
        // the first full read returns, never through the confirming read.
        guard state.roster == .settled else {
          state.roster = .repeated
          return nil
        }
        state.roster = .pending
        state.pending += 1
        return true
      case .client, .running:
        guard !state.invalid else { return nil }
        if case .client = change { state.idleArrivals.remove(key.object) }
        state.pending += 1
        return true
      }
      return false
    }
    guard let scan else { return }
    guard scan else {
      #if DEBUG
        if case .invalidate = change {
          worker.async {
            AudioCaptureManager.btRouteLog("Headset observation: invalid selector=\(key.selector)")
          }
        }
      #endif
      changed()
      return
    }
    worker.async { [weak self] in
      guard let self else { return }
      let verified: Bool
      if case .profile = change {
        // Every delivery is independently corroborated off the callback queue.
        // Equal readbacks only corroborate the in-flight target. A reversal,
        // unrecognized profile or stray notice cannot authorize another write.
        let sample = self.readProfile()
        verified = self.state.withLock { state in
          guard let sample else { return false }
          if state.mode != sample {
            state.profiles += 1
            state.mode = sample
          }
          return sample == state.expected
        }
        #if DEBUG
          AudioCaptureManager.btRouteLog(
            "Headset observation: matches=\(count) profile=\(sample?.rawValue ?? 0) verified=\(verified)")
        #endif
      } else {
        // Queued callbacks after an earlier veto are not new read failures.
        verified = !self.invalidated && self.refresh(change, key: key)
      }
      let notify = self.state.withLock { state in
        if !verified { state.invalid = true }
        state.pending -= 1
        return !state.stopped
      }
      if notify { self.changed() }
    }
  }

  private static let processProperties: [(UInt32, UInt32)] = [
    (kAudioProcessPropertyIsRunning, kAudioObjectPropertyScopeGlobal),
    (kAudioProcessPropertyIsRunningInput, kAudioObjectPropertyScopeGlobal),
    (kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal),
    (kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput),
    (kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput),
  ]

  private func refresh(_ change: Change, key: Key?) -> Bool {
    func reject(_ reason: String) -> Bool {
      #if DEBUG
        AudioCaptureManager.btRouteLog(
          "Headset observation: veto=\(reason) selector=\(key?.selector ?? 0) scope=\(key?.scope ?? 0)")
      #endif
      return false
    }
    guard let current = clients() else { return reject("unreadable") }
    let repeated: Bool
    if case .processes = change {
      repeated = state.withLock { state in
        defer { state.roster = .settled }
        return state.roster == .repeated
      }
    } else {
      repeated = false
    }
    let player = state.withLock { state -> AudioObjectID? in
      // Keep missing IDs only until reconcile checks the departure against the subscriptions.
      state.idleArrivals = state.idleArrivals.filter { current.processes[$0]?.idle != false }
      state.players = state.players.filter { id in
        guard let process = current.processes[id] else { return false }
        return !process.recording && process.inputs.isEmpty
          && (process.outputs.isEmpty || process.outputs == [current.output])
      }
      guard case .client = change, let key, state.expected != nil,
        key.isOutput || key.selector == kAudioProcessPropertyIsRunning,
        state.players.contains(key.object)
      else { return nil }
      return key.object
    }
    // Never relax a write-time snapshot or a veto from another process.
    // The exception is scoped to this one covered playback row.
    let activity: BluetoothHeadsetSnapshot.Activity
    if let strict = current.activity {
      activity = strict
    } else if let player,
      Set(current.processes.keys) == subscribedClients(),
      let observed = current.activity(duringOutputChangeOf: player)
    {
      activity = observed
    } else {
      return reject("ambiguous")
    }
    guard activity != .foreign else { return reject("foreign") }
    state.withLock { $0.occupied = activity == .own }
    if activity == .own, let local = current.local {
      // Device, stream and membership notices can arrive in any order. Any
      // confirmed local attachment witnesses the start for all three.
      state.withLock { state in
        state.held.insert(
          Key(
            object: local, selector: kAudioProcessPropertyIsRunningInput,
            scope: kAudioObjectPropertyScopeGlobal))
        state.held.insert(
          Key(
            object: local, selector: kAudioProcessPropertyDevices,
            scope: kAudioObjectPropertyScopeInput))
      }
    }
    switch change {
    case .processes:
      if repeated {
        return reconcile(current, idleChangesOnly: true) || reject("roster-batch")
      }
      return reconcile(current) || reject("roster")
    case .client:
      guard let key, let process = current.processes[key.object] else { return reject("missing") }
      guard key.selector != kAudioProcessPropertyIsRunning else { return true }
      let covered = state.withLock { state in
        // A player can close and reopen its output during a switch. Its
        // output notice must never credit or consume an input event.
        if key.isOutput, process.inputs.isEmpty || key.object == current.local {
          state.held.remove(key)
          return true
        }
        // A short acquisition may already be over. Do not let a quiet
        // sample erase a foreign start/stop without a known device.
        if key.attached(process) {
          state.held.insert(key)
          return true
        }
        return state.held.remove(key) != nil
      }
      return covered || reject("unexplained")
    case .running:
      let covered = state.withLock { state in
        guard current.running != state.inputRunning else { return false }
        state.inputRunning = current.running
        return true
      }
      return covered || reject("running")
    case .invalidate, .profile, .format, .voice:
      return false
    }
  }

  private func subscribedClients() -> Set<AudioObjectID> {
    registrations.withLockUnchecked {
      Set($0.filter { $0.address.mSelector == kAudioProcessPropertyIsRunning }.map(\.object))
    }
  }

  /// Subscribe before accepting a new roster. If membership moves again
  /// during registration there is no continuous evidence for this interval.
  private func reconcile(_ current: HeadsetClients, idleChangesOnly: Bool = false) -> Bool {
    let ids = Set(current.processes.keys)
    let previous = subscribedClients()
    // A client could have come and gone before this notice was examined.
    // An unchanged list cannot attribute that activity to another input.
    guard ids != previous else { return false }
    let gone = previous.subtracting(ids)
    let added = ids.subtracting(previous)
    // #5416. One idle client produced two notices, two produced three.
    // Grouped notices need a one-way change during local recording or verified standby.
    // Departures require uninterrupted idle evidence since initial setup or a later arrival.
    func covered(_ clients: HeadsetClients) -> Bool {
      guard idleChangesOnly else { return true }
      guard clients.running,
        let local = current.local, clients.local == local,
        let mic = clients.processes[local], mic.running, mic.inputs == [current.input],
        mic.recording || state.withLock({ $0.verifiedStandby == local })
      else { return false }
      if !gone.isEmpty {
        return added.isEmpty && state.withLock { gone.isSubset(of: $0.idleArrivals) }
      }
      return added.allSatisfy { clients.processes[$0]?.idle == true }
    }
    guard covered(current) else { return false }
    if previous.isEmpty || (current.running && current.activity == .own) {
      // Seed idle clients from the initial roster and new arrivals during our I/O.
      // Record before subscribing so a notice can revoke the candidate. The second
      // scan below keeps only clients still idle after all listeners are installed.
      let idle = added.filter { current.processes[$0]?.idle == true }
      state.withLock { $0.idleArrivals.formUnion(idle) }
    }
    if !gone.isEmpty {
      let removed = registrations.withLockUnchecked { items in
        let removed = items.filter { gone.contains($0.object) }
        items.removeAll { gone.contains($0.object) }
        return removed
      }
      state.withLock { $0.held = $0.held.filter { !gone.contains($0.object) } }
      for item in removed {
        _ = native.removeListener(item.object, item.address, item.queue, item.block)
      }
    }
    for id in added {
      guard let process = current.processes[id] else { return false }
      for (selector, scope) in Self.processProperties {
        guard add(id, selector, .client, scope) else { return false }
        let key = Key(object: id, selector: selector, scope: scope)
        if key.attached(process) {
          _ = state.withLock { $0.held.insert(key) }
        }
      }
    }
    guard let after = clients(), Set(after.processes.keys) == ids,
      let activity = after.activity, activity == current.activity, covered(after)
    else { return false }
    @Sendable func playing(_ client: HeadsetClients.Process?) -> Bool {
      guard let client else { return false }
      return client.running && client.playing && !client.recording
        && client.inputs.isEmpty && client.outputs == [current.output]
    }
    let players = added.filter {
      playing(current.processes[$0]) && playing(after.processes[$0])
    }
    state.withLock { state in
      state.idleArrivals = state.idleArrivals.filter { after.processes[$0]?.idle == true }
      state.players = state.players.filter { playing(after.processes[$0]) }
      state.players.formUnion(players)
    }
    return true
  }
}
