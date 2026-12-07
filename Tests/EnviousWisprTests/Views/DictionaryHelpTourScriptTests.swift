import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5268: the Dictionary Help tour plays each way once, in under 5 s, and rests on the right
/// picture.
///
/// `.productOutcome`: when this fails the user sees a tour that moves past 5 s, skips or repeats
/// a step, ends on the wrong picture, or an old pass paints over the way they just picked.
///
/// The player runs against a scripted clock: each sleep returns at once with the time the test
/// chose, so no test waits for real time.
@MainActor
@Suite("Dictionary Help tour timing (#5268)", .tags(.productOutcome))
struct DictionaryHelpTourScriptTests {

  /// A clock the test moves by hand. `sleepUntil` records the requested deadline and wakes at the
  /// next scripted time, or exactly on the deadline when nothing is scripted.
  @MainActor
  final class ScriptedTimeline {
    var now: Duration = .zero
    var wakes: [Duration] = []
    var requested: [Duration] = []
    var published: [(frame: HelpTourFrame, animation: Duration?, at: Duration)] = []
    var current = true
    /// Runs inside a sleep, after the time moves: the place a test changes the world mid-pass.
    var duringSleep: (@MainActor (ScriptedTimeline) -> Void)?
    var throwOnSleep = false

    func player(_ way: HelpTourWay) -> HelpTourPlayer {
      HelpTourPlayer(
        way: way, elapsed: { self.now },
        sleepUntil: { deadline in
          self.requested.append(deadline)
          self.now = self.wakes.isEmpty ? deadline : self.wakes.removeFirst()
          self.duringSleep?(self)
          if self.throwOnSleep { throw CancellationError() }
        },
        isCurrent: { self.current },
        publish: { frame, animation in self.published.append((frame, animation, self.now)) })
    }
  }

  static func ms(_ value: Int) -> Duration { .milliseconds(value) }
  static func frame(_ phase: Int, _ typed: Int = 0) -> HelpTourFrame {
    HelpTourFrame(phase: phase, typed: typed)
  }

  // MARK: - Timetables

  @Test("Each way's last animation ends by 4.9, 4.7 and 4.6 s, inside the 5 s budget")
  func lastFrameEnds() {
    #expect(HelpTourScript.lastFrameEnd(for: .learns) == Self.ms(4_900))
    #expect(HelpTourScript.lastFrameEnd(for: .addWord) == Self.ms(4_700))
    #expect(HelpTourScript.lastFrameEnd(for: .quickAdd) == Self.ms(4_600))
    for way in HelpTourWay.allCases {
      #expect(HelpTourScript.lastFrameEnd(for: way) <= .seconds(5))
    }
  }

  @Test("Beats start at 0 and strictly increase")
  func beatsIncrease() {
    for way in HelpTourWay.allCases {
      let times = HelpTourScript.beats(for: way).map(\.at)
      #expect(times.first == .zero, "\(way)")
      #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 }, "\(way): \(times)")
    }
  }

  @Test("Phase times match the approved timetable")
  func phaseTimes() {
    func phaseStarts(_ way: HelpTourWay) -> [Duration] {
      // The first beat of each phase.
      HelpTourScript.beats(for: way)
        .reduce(into: [(Int, Duration)]()) { out, beat in
          if out.last?.0 != beat.frame.phase { out.append((beat.frame.phase, beat.at)) }
        }.map(\.1)
    }
    #expect(phaseStarts(.learns) == [0, 500, 2_400, 3_300, 4_000, 4_600].map(Self.ms))
    #expect(phaseStarts(.addWord) == [0, 700, 1_000, 2_200, 2_800, 4_400].map(Self.ms))
    #expect(phaseStarts(.quickAdd) == [0, 700, 1_700, 3_000, 4_300].map(Self.ms))
  }

  @Test("Typed words come one letter every 0.09 s and match the word lengths")
  func typingBeats() {
    func letters(_ way: HelpTourWay, phase: Int) -> [Duration] {
      HelpTourScript.beats(for: way).filter { $0.frame.phase == phase && $0.frame.typed > 0 }
        .map(\.at)
    }
    // "Tuist" in way 1; "Tuist" then "twist" in way 2: five letters each.
    #expect(letters(.learns, phase: 4) == [4_090, 4_180, 4_270, 4_360, 4_450].map(Self.ms))
    #expect(letters(.addWord, phase: 2) == [1_090, 1_180, 1_270, 1_360, 1_450].map(Self.ms))
    #expect(letters(.addWord, phase: 4) == [2_890, 2_980, 3_070, 3_160, 3_250].map(Self.ms))
    #expect(letters(.quickAdd, phase: 2).isEmpty)
  }

  @Test("Each way rests on its own last picture")
  func finalFrames() {
    #expect(HelpTourScript.finalFrame(for: .learns) == Self.frame(5, 5))
    #expect(HelpTourScript.finalFrame(for: .addWord) == Self.frame(5, 5))
    #expect(HelpTourScript.finalFrame(for: .quickAdd) == Self.frame(4))
  }

  // MARK: - One pass

  @Test("An on-time pass shows every beat once, animates only phase changes, then stops")
  func normalPass() async {
    for way in HelpTourWay.allCases {
      let timeline = ScriptedTimeline()
      await timeline.player(way).run()
      let beats = HelpTourScript.beats(for: way)
      #expect(timeline.published.map(\.frame) == beats.map(\.frame), "\(way)")
      #expect(timeline.published.map(\.at) == beats.map(\.at), "\(way)")
      #expect(
        timeline.published.map(\.animation)
          == beats.map { $0.animates ? HelpTourScript.animationLength : nil }, "\(way)")
      // One sleep per beat after the first, none after the last.
      #expect(timeline.requested == Array(beats.map(\.at).dropFirst()), "\(way)")
    }
  }

  @Test("A late wake across several beats shows only the latest due frame, with its typed count")
  func lateWake() async {
    let timeline = ScriptedTimeline()
    timeline.wakes = [Self.ms(4_200)]  // asked for 0.5 s, woke at 4.2 s
    await timeline.player(.learns).run()
    #expect(timeline.published.count >= 2)
    // 4.2 s: phase 4 began at 4.0 s and letters 1 and 2 were due at 4.09 and 4.18 s.
    #expect(timeline.published[1].frame == Self.frame(4, 2))
    #expect(timeline.published[1].animation == nil)
    #expect(!timeline.published.contains { $0.frame.phase == 1 || $0.frame.phase == 2 })
    #expect(timeline.published.last?.frame == Self.frame(5, 5))
  }

  @Test("A phase change late in the pass animates only for the time left before 5 s")
  func animationClamp() async {
    let timeline = ScriptedTimeline()
    // On time until the last beat (4.6 s), which wakes at 4.8 s.
    let beats = HelpTourScript.beats(for: .learns)
    timeline.wakes = Array(beats.map(\.at).dropFirst().dropLast()) + [Self.ms(4_800)]
    await timeline.player(.learns).run()
    #expect(timeline.published.last?.frame == Self.frame(5, 5))
    #expect(timeline.published.last?.animation == Self.ms(200))
  }

  @Test("At or after 5 s the last picture appears without animation and the pass ends")
  func deadlineSnap() async {
    for wake in [Self.ms(5_000), Self.ms(5_300)] {
      let timeline = ScriptedTimeline()
      timeline.wakes = [wake]
      await timeline.player(.addWord).run()
      #expect(timeline.published.map(\.frame) == [Self.frame(0), Self.frame(5, 5)])
      #expect(timeline.published.last?.animation == nil)
      #expect(timeline.requested.count == 1, "no sleep after the snap")
    }
  }

  // MARK: - Stale and cancelled passes

  @Test("A pass that is no longer current writes nothing, from the first frame on")
  func staleAtStart() async {
    let timeline = ScriptedTimeline()
    timeline.current = false
    await timeline.player(.quickAdd).run()
    #expect(timeline.published.isEmpty)
    #expect(timeline.requested.isEmpty)
  }

  @Test("A playback key change during a sleep stops the pass before its next write")
  func staleMidPass() async {
    let timeline = ScriptedTimeline()
    timeline.duringSleep = { if $0.requested.count == 2 { $0.current = false } }
    await timeline.player(.quickAdd).run()
    #expect(timeline.published.map(\.frame) == [Self.frame(0), Self.frame(1)])
    #expect(timeline.requested.count == 2)
  }

  @Test("A playback key change during the sleep that crosses 5 s blocks the final snap too")
  func staleBeforeSnap() async {
    let timeline = ScriptedTimeline()
    timeline.wakes = [Self.ms(6_000)]
    timeline.duringSleep = { $0.current = false }
    await timeline.player(.learns).run()
    #expect(timeline.published.map(\.frame) == [Self.frame(0)])
  }

  @Test("Cancelling the task stops the pass, whether the sleep throws or returns")
  func cancellation() async {
    let thrown = ScriptedTimeline()
    thrown.throwOnSleep = true
    await thrown.player(.addWord).run()
    #expect(thrown.published.map(\.frame) == [Self.frame(0)])

    let returned = ScriptedTimeline()
    returned.duringSleep = { _ in withUnsafeCurrentTask { $0?.cancel() } }
    let task = Task { @MainActor in await returned.player(.addWord).run() }
    await task.value
    #expect(returned.published.map(\.frame) == [Self.frame(0)])
    #expect(returned.requested.count == 1)
  }
}
