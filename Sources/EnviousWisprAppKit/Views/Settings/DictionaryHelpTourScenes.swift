import SwiftUI

/// The three ways the Dictionary Help tour shows (#5268 §3.2): words it learns by itself, a word
/// added by hand, and Quick Add from any app.
enum HelpTourWay: Int, CaseIterable, Sendable {
  case learns = 1
  case addWord = 2
  case quickAdd = 3
}

/// What a tour scene draws at one moment: its phase and, while a word is being typed, how many of
/// its letters are on screen. A scene is a view of this value only (§3.2), so a picture never
/// needs a clock.
struct HelpTourFrame: Equatable, Sendable {
  var phase: Int
  var typed: Int
}

/// One step of a scene's timetable: the frame it shows from `at` (measured from the start of the
/// pass), and whether the change animates. Phase changes animate; typed letters and the opening
/// picture appear at once, as typing does.
struct HelpTourBeat: Equatable, Sendable {
  let at: Duration
  let frame: HelpTourFrame
  let animates: Bool
}

/// The tour's one timing authority (#5268 §3.4 E2, E3): every scene plays once in under 5 s, then
/// rests on its last picture. The player, the step strip's progress line and the bold caption all
/// read these tables; nothing else holds a time.
enum HelpTourScript {
  /// The whole pass, last animation frame included, ends by this (WCAG 2.2.2).
  static let budget: Duration = .seconds(5)
  /// Length of a phase change's animation: `DesignMotion.standard`'s 0.3 s.
  static let animationLength: Duration = .milliseconds(300)
  /// The gap between typed letters.
  static let letterGap: Duration = .milliseconds(90)

  /// The timetable for one way, in time order.
  static func beats(for way: HelpTourWay) -> [HelpTourBeat] {
    switch way {
    case .learns: learnsBeats
    case .addWord: addWordBeats
    case .quickAdd: quickAddBeats
    }
  }

  /// The picture a scene rests on: its last beat.
  static func finalFrame(for way: HelpTourWay) -> HelpTourFrame {
    beats(for: way).last?.frame ?? HelpTourFrame(phase: 0, typed: 0)
  }

  /// When the last beat's animation finishes.
  static func lastFrameEnd(for way: HelpTourWay) -> Duration {
    (beats(for: way).last?.at ?? .zero) + animationLength
  }

  /// The index of the latest beat due at `elapsed`; nil before the first one.
  static func dueIndex(for way: HelpTourWay, at elapsed: Duration) -> Int? {
    beats(for: way).lastIndex { $0.at <= elapsed }
  }

  // MARK: - Timetables (§3.4 E3)

  /// S1 It learns by itself: heard, pasted with "twist", "twist" selected, "Tuist" typed, the
  /// learned pill.
  private static let learnsBeats: [HelpTourBeat] =
    [
      beat(0, phase: 0),
      beat(500, phase: 1),
      beat(2_400, phase: 2),
      beat(3_300, phase: 3),
    ]
    + typing(at: 4_000, phase: 4, letters: 5)
    + [beat(4_600, phase: 5, typed: 5)]

  /// S2 Add a word yourself: the list, the sheet, "Tuist" typed, Brand chosen, "twist" typed as a
  /// mishearing, Save and the new row.
  private static let addWordBeats: [HelpTourBeat] =
    [
      beat(0, phase: 0),
      beat(700, phase: 1),
    ]
    + typing(at: 1_000, phase: 2, letters: 5)
    + [beat(2_200, phase: 3, typed: 5)]
    + typing(at: 2_800, phase: 4, letters: 5)
    + [beat(4_400, phase: 5, typed: 5)]

  /// S3 Add from any app: the selection, the shortcut, the panel, the spelling row chosen, the
  /// confirmation.
  private static let quickAddBeats: [HelpTourBeat] = [
    beat(0, phase: 0),
    beat(700, phase: 1),
    beat(1_700, phase: 2),
    beat(3_000, phase: 3),
    beat(4_300, phase: 4),
  ]

  /// A phase change at `milliseconds`; the opening picture (time 0) does not animate.
  private static func beat(_ milliseconds: Int, phase: Int, typed: Int = 0) -> HelpTourBeat {
    HelpTourBeat(
      at: .milliseconds(milliseconds), frame: HelpTourFrame(phase: phase, typed: typed),
      animates: milliseconds > 0)
  }

  /// A phase that starts typing a word: the phase change, then one letter every `letterGap`.
  private static func typing(at milliseconds: Int, phase: Int, letters: Int) -> [HelpTourBeat] {
    [beat(milliseconds, phase: phase)]
      + (1...letters).map { count in
        HelpTourBeat(
          at: .milliseconds(milliseconds) + letterGap * count,
          frame: HelpTourFrame(phase: phase, typed: count), animates: false)
      }
  }
}

/// Plays one way once (#5268 §3.4 E2). Every beat is due at an absolute time from one start, so
/// sleeps never add up; a late wake shows only the latest due frame (with its typed count); a
/// phase change animates for at most the time left before 5 s; at or after 5 s the last picture
/// appears without animation and the pass ends. Nothing is scheduled after the last beat.
///
/// Before every write the player checks that its task is not cancelled and that its pass is still
/// the current one, with no suspension between the check and the write, so an old pass never
/// paints over a new one. The tour owns the frame; the player only hands it frames.
@MainActor
struct HelpTourPlayer {
  let way: HelpTourWay
  /// Time since this pass started.
  let elapsed: @MainActor () -> Duration
  /// Suspends until `elapsed()` reaches the given time; throws when cancelled.
  let sleepUntil: @MainActor (Duration) async throws -> Void
  /// Whether this pass is still the one the tour wants (its playback key unchanged).
  let isCurrent: @MainActor () -> Bool
  /// Shows a frame; `animation` is the animation length, nil to show it at once.
  let publish: @MainActor (HelpTourFrame, _ animation: Duration?) -> Void

  /// A player on the real monotonic clock, starting now.
  static func live(
    way: HelpTourWay, isCurrent: @escaping @MainActor () -> Bool,
    publish: @escaping @MainActor (HelpTourFrame, Duration?) -> Void
  ) -> HelpTourPlayer {
    let clock = ContinuousClock()
    let start = clock.now
    return HelpTourPlayer(
      way: way, elapsed: { start.duration(to: clock.now) },
      sleepUntil: { try await clock.sleep(until: start.advanced(by: $0)) },
      isCurrent: isCurrent, publish: publish)
  }

  func run() async {
    let beats = HelpTourScript.beats(for: way)
    guard let last = beats.indices.last else { return }
    var shown: Int?
    while true {
      guard !Task.isCancelled, isCurrent() else { return }
      let now = elapsed()
      if now >= HelpTourScript.budget {
        if shown != last { publish(beats[last].frame, nil) }
        return
      }
      if let due = HelpTourScript.dueIndex(for: way, at: now), due != shown {
        let beat = beats[due]
        let left = HelpTourScript.budget - now
        publish(beat.frame, beat.animates ? min(HelpTourScript.animationLength, left) : nil)
        shown = due
      }
      let next = (shown ?? -1) + 1
      guard next <= last else { return }
      do {
        try await sleepUntil(beats[next].at)
      } catch {
        return
      }
    }
  }
}
