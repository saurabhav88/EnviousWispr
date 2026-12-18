import EnviousWisprCore
import SwiftUI

// MARK: - SetupLipsState

/// #5456: what the Setup lips are doing, one case per row of the approved moves
/// table (`docs/mockups/2026-12-17-setup-lips-moves/README.md`).
enum SetupLipsState: Hashable, Sendable {
  case welcome
  case languageTyping
  /// Plays once while the greeting bubble shows; the bubble clearing returns to Typing.
  case languageGreeting(beats: Int)
  case speechFast
  case speechAccurate
  case polish
  case downloadsDownloading
  case downloadsProblem
  case permissionsWaiting
  case permissionsMicOn
  case permissionsBothOn
  case keyWaiting
  case keyHeld
  case gettingReady
  case practiceWaiting
  /// The live microphone, exactly as the recording pill shows it.
  case practiceListening
  case practiceWorking
  case practiceWorked
  case practiceNoSpeech
  case practiceTryAgain
  case filmDictating
  case filmPolishing
  case filmDone

  /// The routine for this state; nil only for the live microphone.
  var routine: RainbowLipsRoutine? {
    switch self {
    case .welcome: return RainbowLipsRoutine([(.talk, 2.4), (.bigGrin, 1.6), (.hum, 2.4)])
    case .languageTyping: return RainbowLipsRoutine([(.hum, 3), (.smirk, 1.2), (.still, 0.8)])
    case .languageGreeting(let beats):
      return RainbowLipsRoutine(
        [(.greeting(beats: beats), 1.1), (.smile, 1.6), (.still, 0.6)], playsOnce: true)
    case .speechFast: return RainbowLipsRoutine([(.zip, 1), (.zip, 1), (.bigGrin, 1.4)])
    case .speechAccurate: return RainbowLipsRoutine([(.sing, 3.2), (.smile, 1.2)])
    case .polish: return RainbowLipsRoutine([(.thinking, 2.2), (.chefsKiss, 1.4), (.still, 0.6)])
    case .downloadsDownloading: return RainbowLipsRoutine([(.drumroll, 2.4), (.thinking, 2)])
    case .downloadsProblem: return RainbowLipsRoutine([(.oops, 1.8), (.still, 1.6)])
    case .permissionsWaiting:
      return RainbowLipsRoutine([(.still, 1.6), (.yawn, 2.6), (.hum, 2)])
    case .permissionsMicOn: return RainbowLipsRoutine([(.gasp, 1.2), (.smile, 1.6)])
    case .permissionsBothOn: return RainbowLipsRoutine([(.laugh, 1.5), (.dance, 2.5)])
    case .keyWaiting: return RainbowLipsRoutine([(.doubleTap, 2.6), (.smirk, 1.2)])
    case .keyHeld: return RainbowLipsRoutine([(.talk, 3)])
    case .gettingReady:
      return RainbowLipsRoutine([(.drumroll, 2), (.thinking, 2), (.slowWave, 2)])
    case .practiceWaiting: return RainbowLipsRoutine([(.doubleTap, 2.6), (.whisper, 2)])
    case .practiceListening: return nil
    case .practiceWorking: return RainbowLipsRoutine([(.thinking, 1.8), (.slowWave, 2)])
    case .practiceWorked:
      return RainbowLipsRoutine([(.laugh, 1.5), (.dance, 2.4), (.bigGrin, 1.2)])
    case .practiceNoSpeech: return RainbowLipsRoutine([(.huh, 1.6), (.still, 1)])
    case .practiceTryAgain: return RainbowLipsRoutine([(.oops, 1.4), (.smile, 1.4)])
    case .filmDictating: return RainbowLipsRoutine([(.talk, 3)])
    case .filmPolishing: return RainbowLipsRoutine([(.thinking, 1.4), (.chefsKiss, 1.4)])
    case .filmDone: return RainbowLipsRoutine([(.cheer, 1.4), (.dance, 2)])
    }
  }

  /// Every looping page state, for tests and the bounds check (greeting at the
  /// mockup's three beats).
  static let allRoutineStates: [SetupLipsState] = [
    .welcome, .languageTyping, .languageGreeting(beats: 3), .speechFast, .speechAccurate,
    .polish, .downloadsDownloading, .downloadsProblem, .permissionsWaiting, .permissionsMicOn,
    .permissionsBothOn, .keyWaiting, .keyHeld, .gettingReady, .practiceWaiting, .practiceWorking,
    .practiceWorked, .practiceNoSpeech, .practiceTryAgain, .filmDictating, .filmPolishing,
    .filmDone,
  ]
}

// MARK: - SetupLipsView

/// #5456: the Setup window's lips. The recording pill's own lips view
/// (`RainbowLipsMotionView`) plays the state's routine on Core Animation, so
/// the lips keep moving while the app is busy. Listening follows the live
/// microphone exactly as the pill does. Under Reduce Motion: the still logo,
/// and while listening the pill's glow.
struct SetupLipsView: View {
  let state: SetupLipsState
  var size: CGFloat = SetupMetrics.screenLips
  /// The live microphone reading, polled only while `state` is listening.
  var voiceSample: (@MainActor () -> AudioLevelSample)? = nil

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  @State private var sample: AudioLevelSample = .none

  private var motion: RainbowLipsMotionView.Motion {
    if let routine = state.routine { return .routine(routine) }
    return .voice(sample)
  }

  var body: some View {
    RainbowLipsMotionView(size: size, motion: motion, reduceMotion: reduceMotion)
      .frame(width: size, height: size)
      .accessibilityHidden(true)
      // The pill's poll loop (`RecordingOverlayView`): one reading every 50 ms.
      .task(id: state == .practiceListening) {
        guard state == .practiceListening, let voiceSample else { return }
        while !Task.isCancelled {
          sample = voiceSample()
          await RecordingPollCadence.live.wait()
        }
      }
  }
}
