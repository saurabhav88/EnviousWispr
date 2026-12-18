import Foundation

/// The closing film's one timing table (#4528 chunk E, plan §3.6 and M79). Every second here is
/// copied from the approved mockup (run 20261111-205934-onboarding-mock-final-touches-dda1):
/// scene lengths and lips beats from `FILM` / `FILM_LIPS` in `logic.js`, element keyframes from
/// `gen_film.py`. Views read these tables and never hold a time of their own, so changing a beat
/// is one edit here. `FilmScriptTests` pins every number against the mockup.
enum FilmScene: String, CaseIterable, Sendable {
  case ready, apps, land, copied, learn, more, yours
}

/// The tour film's lips moods (#5456, mockup `FILM_LIPS`), each a routine the film plays
/// for as long as its beat lasts. The Setup pages' calm lips are `SetupLipsState`.
enum FilmLipsMood: Hashable, Sendable {
  case dictating, polishing, done

  var routine: RainbowLipsRoutine {
    switch self {
    case .dictating: RainbowLipsRoutine([(.talk, 3)])
    case .polishing: RainbowLipsRoutine([(.thinking, 1.4), (.chefsKiss, 1.4)])
    case .done: RainbowLipsRoutine([(.cheer, 1.4), (.dance, 2)])
    }
  }
}

/// One lips beat: from `at` seconds into the scene, the big lips play `state`'s routine
/// (#5456); nil is the still logo.
struct FilmLipsBeat: Equatable, Sendable {
  let at: Double
  let state: FilmLipsMood?
}

struct FilmSceneSpec: Equatable, Sendable {
  let scene: FilmScene
  /// Seconds the scene plays before the next one starts (mockup `FILM`).
  let duration: Double
  /// The big lips' beats through the scene (mockup `FILM_LIPS` times), in time order, first at 0.
  let lips: [FilmLipsBeat]
}

enum FilmScript {
  static let scenes: [FilmSceneSpec] = [
    FilmSceneSpec(scene: .ready, duration: 3.5, lips: [FilmLipsBeat(at: 0, state: .done)]),
    FilmSceneSpec(scene: .apps, duration: 4.5, lips: [FilmLipsBeat(at: 0, state: nil)]),
    FilmSceneSpec(
      scene: .land, duration: 7.5,
      lips: [
        FilmLipsBeat(at: 0, state: nil), FilmLipsBeat(at: 0.3, state: .dictating),
        FilmLipsBeat(at: 4.6, state: .polishing), FilmLipsBeat(at: 5.5, state: .done),
        FilmLipsBeat(at: 6.4, state: .done),
      ]),
    FilmSceneSpec(
      scene: .copied, duration: 6.5,
      lips: [
        FilmLipsBeat(at: 0, state: nil), FilmLipsBeat(at: 0.5, state: .dictating),
        FilmLipsBeat(at: 2.1, state: .polishing), FilmLipsBeat(at: 2.5, state: .polishing),
        FilmLipsBeat(at: 4.4, state: .done), FilmLipsBeat(at: 5.4, state: .done),
      ]),
    FilmSceneSpec(
      scene: .learn, duration: 6.0,
      lips: [
        FilmLipsBeat(at: 0, state: nil), FilmLipsBeat(at: 1.0, state: .done),
        FilmLipsBeat(at: 1.7, state: .done), FilmLipsBeat(at: 2.5, state: .done),
        FilmLipsBeat(at: 3.4, state: .dictating), FilmLipsBeat(at: 4.0, state: .done),
        FilmLipsBeat(at: 4.8, state: .done),
      ]),
    FilmSceneSpec(scene: .more, duration: 4.5, lips: [FilmLipsBeat(at: 0, state: .polishing)]),
    FilmSceneSpec(scene: .yours, duration: 3.0, lips: [FilmLipsBeat(at: 0, state: nil)]),
  ]

  /// The whole film, in seconds (35.5).
  static let length: Double = scenes.reduce(0) { $0 + $1.duration }

  /// Film seconds at which scene `index` starts.
  static func start(of index: Int) -> Double {
    scenes.prefix(max(0, min(index, scenes.count))).reduce(0) { $0 + $1.duration }
  }

  /// Which scene plays at film time `time`, and how far into it. The end of the film is the
  /// last scene's last frame (the film holds there until the person leaves).
  static func locate(_ time: Double) -> (index: Int, elapsed: Double) {
    var begin = 0.0
    for (index, spec) in scenes.enumerated() {
      if time < begin + spec.duration || index == scenes.count - 1 {
        return (index, min(spec.duration, max(0, time - begin)))
      }
      begin += spec.duration
    }
    return (0, 0)
  }

  // MARK: - Lips (#5456)

  /// One stretch of the big lips: `state`'s routine from `start` to `end` film seconds.
  /// Consecutive beats with the same state are one stretch, so the routine does not restart.
  struct LipsRun: Equatable, Sendable {
    let start: Double
    let end: Double
    let state: FilmLipsMood?

    /// Polishing plays one complete routine (thinking, then the chef's kiss and its pop)
    /// inside a shorter beat, sped up to fit (lead decision 2026-12-17); a longer beat loops it
    /// at normal speed. Every other state plays at normal speed.
    var timeScale: Double {
      guard state == .polishing, let routine = state?.routine else { return 1 }
      return min(1, (end - start) / routine.duration)
    }
  }

  static let lipsRuns: [LipsRun] = {
    var runs: [LipsRun] = []
    for (index, spec) in scenes.enumerated() {
      let begin = start(of: index)
      for (n, beat) in spec.lips.enumerated() {
        let end = begin + (n + 1 < spec.lips.count ? spec.lips[n + 1].at : spec.duration)
        if n > 0, let last = runs.last, last.state == beat.state {
          runs[runs.count - 1] = LipsRun(start: last.start, end: end, state: beat.state)
        } else {
          runs.append(LipsRun(start: begin + beat.at, end: end, state: beat.state))
        }
      }
    }
    return runs
  }()

  /// The whole film's lips as one pose track, built once: each stretch continues from where
  /// the last one left the mouth, so the lips are a pure function of film time. The film's
  /// clock (`OnboardingClock`) owns Pause, Play and Seek; the lips only read its time.
  static let lipsTrack: RainbowLipsMoves.Track = {
    var simulator = RainbowLipsMoves.Simulator()
    var frames = [simulator.pose]
    for run in lipsRuns {
      let count = RainbowLipsMoves.frameCount(run.end) - RainbowLipsMoves.frameCount(run.start)
      let routine = run.state?.routine ?? RainbowLipsRoutine([(.still, run.end - run.start)])
      frames += simulator.play(routine, frames: count, timeScale: run.timeScale)
    }
    return RainbowLipsMoves.Track(frames: frames)
  }()

  /// The big lips' pose at film time `time`.
  static func lipsPose(at time: Double) -> RainbowLipsMoves.Pose {
    lipsTrack.pose(at: min(max(time, 0), length))
  }

  static func spec(_ scene: FilmScene) -> FilmSceneSpec {
    scenes.first { $0.scene == scene } ?? scenes[0]
  }

  // MARK: - Element keyframes (gen_film.py, seconds within the scene)

  /// Caption lines that change inside a scene: 1 = shown, 0 = gone (risen away 10 points).
  /// A scene with one caption line rises it once over 0.45 s (`fRise`).
  enum Captions {
    static let single = FilmTrack.entrance(at: 0, lasting: 0.45)
    static let land = [
      FilmTrack(.scene, (0, 1), (1.45, 1), (1.6, 0)),  // fCap1
      FilmTrack(.scene, (0, 0), (1.6, 0), (1.8, 1), (4.45, 1), (4.6, 0)),  // fCap2
      FilmTrack(.scene, (0, 0), (4.6, 0), (4.8, 1)),  // fCap3
    ]
    static let copied = [
      FilmTrack(.scene, (0, 1), (2.05, 1), (2.2, 0)),  // fCapC1
      FilmTrack(.scene, (0, 0), (2.2, 0), (2.4, 1), (4.05, 1), (4.2, 0)),  // fCapC2
      FilmTrack(.scene, (0, 0), (4.2, 0), (4.4, 1)),  // fCapC3
    ]
    static let learn = [
      FilmTrack(.scene, (0, 1), (1.55, 1), (1.7, 0)),  // fCapE1
      FilmTrack(.scene, (0, 0), (1.7, 0), (1.9, 1)),  // fCapE2
    ]
  }

  /// READY: the person's three choices rise one after another (`tRowIn` .45 s, 0.1 + 0.15 i).
  enum Ready {
    static func row(_ i: Int) -> FilmTrack {
      .entrance(at: 0.1 + Double(i) * 0.15, lasting: 0.45)
    }
  }

  /// APPS: the wall of apps drifts up 36 points over the scene; a text box slides in; the
  /// pill pops in beside it.
  enum Apps {
    static let drift = FilmTrack(.linear, (0, 0), (4.5, 1))  // fDriftUp 4.5 s
    static let textBox = FilmTrack.entrance(at: 0.85, lasting: 0.65)  // fSlideIn
    static let pill = FilmTrack.entrance(at: 1.55, lasting: 0.4)  // fPopX
    /// The caret blinks once a second (`fCaret 1s steps(1)`).
    static func caretVisible(at t: Double) -> Bool {
      t.truncatingRemainder(dividingBy: 1) < 0.5
    }
  }

  /// LAND: Mail in front; hold the key; click Slack; release; Mail comes back and the email
  /// lands (#3121).
  enum Land {
    static let keyHeld = FilmTrack(.scene, (0, 0), (0.3, 1), (4.6, 1), (4.9, 0))  // fCKeyHeld
    static let pillOpacity = FilmTrack(.scene, (0, 0), (0.3, 0), (0.6, 1), (4.5, 1), (4.7, 0))
    static let pillRise = FilmTrack(.scene, (0, 0), (0.3, 0), (0.6, 1))  // fLandPill
    static let polishing = FilmTrack(.scene, (0, 0), (4.55, 0), (4.75, 1), (5.4, 1), (5.6, 0))
    static let pointer = FilmTrack(.scene, (0, 0), (1.6, 0), (2.2, 1))  // fLandPtr
    static let clickScale = FilmTrack(.easeOut, (0, 0), (2.2, 0), (2.25, 0.3), (2.7, 1.6))
    static let clickOpacity = FilmTrack(.easeOut, (0, 0.6), (2.25, 0.6), (2.7, 0))
    /// Mail's window is in front (1) or behind Slack (0) (`fMailZ`).
    static let mailFront = FilmTrack(.linear, (0, 1), (2.29, 1), (2.3, 0), (5.49, 0), (5.5, 1))
    /// Mail's traffic lights and menu-bar name (`fMailOn`, `fNameMail`); Slack's are 1 minus.
    static let mailActive = FilmTrack(.linear, (0, 1), (2.2, 1), (2.3, 0), (5.4, 0), (5.5, 1))
    /// One line of the email (`fLandLine`), each line 60 ms after the one before.
    static func line(_ i: Int) -> FilmTrack {
      FilmTrack(.soft, (0, 0), (5.5, 0), (6.0, 1)).delayed(by: Double(i) * 0.06)
    }
    static let pillSeconds: TimeInterval = 4
  }

  /// COPIED: no text box; the words wait as Copied; ⌘V in Notes; the old clipboard is back.
  enum Copied {
    static let keyHeld = FilmTrack(.scene, (0, 0), (0.5, 1), (2.1, 1), (2.4, 0))  // fCopHold
    static let keyChip = FilmTrack(.linear, (0, 1), (2.3, 1), (2.6, 0))  // fCopHoldShow
    static let pillOpacity = FilmTrack(.scene, (0, 0), (0.3, 0), (0.6, 1), (2.1, 1), (2.25, 0))
    static let pillRise = FilmTrack(.scene, (0, 0), (0.3, 0), (0.6, 1))  // fCopPill
    static let toastOpacity = FilmTrack(.scene, (0, 0), (2.2, 0), (2.5, 1), (3.7, 1), (4.0, 0))
    static let toastRise = FilmTrack(.scene, (0, 0), (2.2, 0), (2.5, 1))  // fCopToast
    static let notes = FilmTrack(.soft, (0, 0), (3.5, 0), (3.95, 1))  // fCopNotes
    static let words = FilmTrack(.soft, (0, 0), (4.5, 0), (4.9, 1))  // fCopWords
    static let clipboardRow = FilmTrack(.soft, (0, 0), (5.0, 0), (5.4, 1))  // fCopRow
    /// Finder is the front app (1) until Notes opens (`fCopFinder`; `fCopNotesName` is 1 minus).
    static let finderActive = FilmTrack(.linear, (0, 1), (3.6, 1), (3.75, 0))
    static let pointer = FilmTrack(.scene, (0, 0), (3.9, 0), (4.05, 1))  // fCopPtr
    static let clickScale = FilmTrack(.easeOut, (0, 0), (0.35, 0), (0.4, 0.3), (0.85, 1.6))
    static let clickOpacity = FilmTrack(.easeOut, (0, 0.6), (0.4, 0.6), (0.85, 0))
    static let pasteKeysOpacity = FilmTrack(
      .easeOut, (0, 0), (4.05, 0), (4.2, 1), (4.7, 1), (5.2, 0))  // fCopKeyCmd
    static let pasteKeysRise = FilmTrack(.easeOut, (0, 0), (4.05, 0), (4.2, 1))
    static let pasteKeysHeld = FilmTrack(.easeOut, (0, 0), (4.2, 0), (4.3, 1), (4.55, 1), (4.7, 0))
    static let pillSeconds: TimeInterval = 2
  }

  /// LEARN: dictation heard "twist"; you type "Tuist" once; EnviousWispr learns it.
  enum Learn {
    static let selected = FilmTrack(.easeOut, (0, 0), (0.6, 0), (0.75, 1), (1.0, 1), (1.05, 0))
    static let misheard = FilmTrack(.easeOut, (0, 0), (1.0, 0), (1.05, 1))  // fLrnSel end
    static let fix = FilmTrack(.easeOut, (0, 0), (1.0, 0), (1.5, 1))  // fLrnFix
    static let pillOpacity = FilmTrack(.easeOut, (0, 0), (1.5, 0), (1.7, 1), (5.7, 1), (5.9, 0))
    static let pillRise = FilmTrack(.easeOut, (0, 0), (1.5, 0), (1.7, 1))  // fLrnPill
    /// The Undo window running out, 0 to 1 (`fLrnRail`, drawn by the app's own rail). The live pill
    /// counts down 12 s; the film draws that countdown over this 4 s track.
    static let undoWindow = FilmTrack(.linear, (0, 0), (1.7, 0), (5.7, 1))
    static let nextTime = FilmTrack(.soft, (0, 0), (3.6, 0), (4.0, 1))  // fLrnNext
  }

  /// MORE: feature tiles rise one after another, then the wall drifts up. The drift waits for
  /// the last tile to land (0.15 + 11 x 0.11 + 0.45 = 1.81 s), so no row moves under the top
  /// fade while tiles are still rising in.
  enum More {
    static func tile(_ i: Int) -> FilmTrack {
      .entrance(at: 0.15 + Double(i) * 0.11, lasting: 0.45)
    }
    static let drift = FilmTrack(.linear, (0, 0), (1.85, 0), (4.5, 1))
  }

  /// YOURS (founder 2026-11-13): the menu bar picture, then its pointer and line, then the
  /// words import lesson; the menu-bar icon breathes.
  enum Yours {
    static let menuBar = FilmTrack.entrance(at: 0, lasting: 0.45)
    static let pointer = FilmTrack.entrance(at: 0.35, lasting: 0.45)
    static let words = FilmTrack.entrance(at: 0.8, lasting: 0.45)
    static let path = FilmTrack.entrance(at: 1.2, lasting: 0.45)
    /// `fBreath`: scale 1 → 1.06 → 1 over `period`, starting at `delay`.
    static func breath(at t: Double, period: Double, delay: Double) -> Double {
      guard t > delay else { return 1 }
      let p = (t - delay).truncatingRemainder(dividingBy: period) / period
      return 1 + 0.06 * FilmEase.scene(p < 0.5 ? p * 2 : 2 - p * 2)
    }
  }
}
