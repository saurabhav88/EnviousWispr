import EnviousWisprCore
import SwiftUI

// MARK: - SetupLipsState

/// #5456: what the Setup lips are doing. Every page rests on one calm motion,
/// the recording pill's soft rail; only three moments play a move, once, then
/// settle back into it (founder review 2026-12-18: page-by-page routines pulled
/// the eye off the text).
enum SetupLipsState: Hashable, Sendable {
  /// The soft rail: every page and state not listed below.
  case calm
  /// Practice listening: the live microphone, exactly as the recording pill shows it.
  case listening
  /// A newly matched language says its greeting. A new `take` replays it.
  case greeting(beats: Int, take: Int)
  /// The person picked another speech or AI polish model. A new `take` replays
  /// it, from wherever the mouth is, even mid-ripple.
  case ripple(take: Int)
  /// Practice "It worked": one big grin.
  case worked

  /// The move played once before the soft rail; empty for calm, nil only for
  /// the live microphone.
  var routine: RainbowLipsRoutine? {
    switch self {
    case .calm: return RainbowLipsRoutine([])
    case .listening: return nil
    case .greeting(let beats, _): return RainbowLipsRoutine([(.greeting(beats: beats), 1.1)])
    case .ripple: return RainbowLipsRoutine([(.ripple, 0.8)])
    case .worked: return RainbowLipsRoutine([(.bigGrin, 1.2)])
    }
  }

  /// Which play of the one-shot this is: a change replays it.
  var take: Int {
    switch self {
    case .calm, .listening, .worked: return 0
    case .greeting(_, let take), .ripple(let take): return take
    }
  }

  /// The state for a selection counter: calm until the first change, then one
  /// ripple per change. The page's first appearance never ripples.
  static func selection(changes: Int) -> SetupLipsState {
    changes > 0 ? .ripple(take: changes) : .calm
  }
}

// MARK: - SetupLipsView

/// #5456: the Setup window's lips. The recording pill's own lips view
/// (`RainbowLipsMotionView`) plays the state's one-shot and the soft rail on
/// Core Animation, so the lips keep moving while the app is busy. Listening
/// follows the live microphone exactly as the pill does. Under Reduce Motion:
/// the still logo, and while listening the pill's glow.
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
    if let routine = state.routine { return .oneShot(routine, take: state.take) }
    return .voice(sample)
  }

  var body: some View {
    RainbowLipsMotionView(size: size, motion: motion, reduceMotion: reduceMotion)
      .frame(width: size, height: size)
      .accessibilityHidden(true)
      // The pill's poll loop (`RecordingOverlayView`): one reading every 50 ms.
      .task(id: state == .listening) {
        guard state == .listening, let voiceSample else { return }
        while !Task.isCancelled {
          sample = voiceSample()
          await RecordingPollCadence.live.wait()
        }
      }
  }
}
