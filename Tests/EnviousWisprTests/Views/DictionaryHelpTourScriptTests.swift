import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5268: the Dictionary Help tour plays each way once, in under 5 s, and rests on the right
/// picture.
///
/// `.productOutcome`: when this fails the user sees a tour that moves past 5 s, skips or repeats
/// a step, ends on the wrong picture, or an old pass paints over the way they just picked.
@MainActor
@Suite("Dictionary Help tour timing (#5268)", .tags(.productOutcome))
struct DictionaryHelpTourScriptTests {

  /// A clock moved by hand: each sleep records its deadline and returns at once, at the next
  /// scripted wake time or on the deadline.
  @MainActor
  final class Timeline {
    var now: Duration = .zero
    var wakes: [Duration] = []
    var requested: [Duration] = []
    var published: [(frame: HelpTourFrame, animation: Duration?, at: Duration)] = []
    var current = true
    var duringSleep: (@MainActor (Timeline) -> Void)?
    var throwOnSleep = false

    func run(_ way: HelpTourWay) async {
      await HelpTourPlayer(
        way: way, elapsed: { self.now },
        sleepUntil: { deadline in
          self.requested.append(deadline)
          self.now = self.wakes.isEmpty ? deadline : self.wakes.removeFirst()
          self.duringSleep?(self)
          if self.throwOnSleep { throw CancellationError() }
        },
        isCurrent: { self.current },
        publish: { frame, animation in self.published.append((frame, animation, self.now)) }
      ).run()
    }
    var frames: [HelpTourFrame] { published.map(\.frame) }
  }

  static func ms(_ values: Int...) -> [Duration] { values.map { .milliseconds($0) } }
  static func f(_ phase: Int, _ typed: Int = 0) -> HelpTourFrame {
    .init(phase: phase, typed: typed)
  }

  @Test("Timetables: approved phase and letter times, rising beats, last picture, ends by 5 s")
  func timetables() {
    func starts(_ way: HelpTourWay) -> [Duration] {
      HelpTourScript.beats(for: way).reduce(into: [(Int, Duration)]()) { out, beat in
        if out.last?.0 != beat.frame.phase { out.append((beat.frame.phase, beat.at)) }
      }.map(\.1)
    }
    func letters(_ way: HelpTourWay, _ phase: Int) -> [Duration] {
      HelpTourScript.beats(for: way).filter { $0.frame.phase == phase && $0.frame.typed > 0 }
        .map(\.at)
    }
    #expect(starts(.learns) == Self.ms(0, 500, 2_400, 3_300, 4_000, 4_600))
    #expect(starts(.addWord) == Self.ms(0, 700, 1_000, 2_200, 2_800, 4_400))
    #expect(starts(.quickAdd) == Self.ms(0, 700, 1_700, 3_000, 4_300))
    // "Tuist" in way 1; "Tuist" then "twist" in way 2: five letters, 0.09 s apart.
    #expect(letters(.learns, 4) == Self.ms(4_090, 4_180, 4_270, 4_360, 4_450))
    #expect(letters(.addWord, 2) == Self.ms(1_090, 1_180, 1_270, 1_360, 1_450))
    #expect(letters(.addWord, 4) == Self.ms(2_890, 2_980, 3_070, 3_160, 3_250))
    #expect(HelpTourScript.finalFrame(for: .learns) == Self.f(5, 5))
    #expect(HelpTourScript.finalFrame(for: .addWord) == Self.f(5, 5))
    #expect(HelpTourScript.finalFrame(for: .quickAdd) == Self.f(4))
    #expect(HelpTourWay.allCases.map(HelpTourScript.lastFrameEnd) == Self.ms(4_900, 4_700, 4_600))
    for way in HelpTourWay.allCases {
      let times = HelpTourScript.beats(for: way).map(\.at)
      #expect(times.first == .zero && zip(times, times.dropFirst()).allSatisfy { $0 < $1 })
    }
  }

  @Test("An on-time pass shows every beat once, animates all but the opening, then stops")
  func normalPass() async {
    for way in HelpTourWay.allCases {
      let timeline = Timeline()
      await timeline.run(way)
      let beats = HelpTourScript.beats(for: way)
      #expect(timeline.frames == beats.map(\.frame), "\(way)")
      #expect(timeline.published.map(\.at) == beats.map(\.at), "\(way)")
      #expect(
        timeline.published.map(\.animation) == [nil]
          + Array(repeating: .milliseconds(300), count: beats.count - 1))
      #expect(
        timeline.requested == Array(beats.map(\.at).dropFirst()), "no sleep after the last beat")
    }
  }

  @Test("A late wake across several beats shows only the latest due frame, with its typed count")
  func lateWake() async {
    let timeline = Timeline()
    timeline.wakes = Self.ms(4_200)  // asked for 0.5 s, woke at 4.2 s: letters 1 and 2 are due
    await timeline.run(.learns)
    #expect(Array(timeline.frames.prefix(2)) == [Self.f(0), Self.f(4, 2)])
    #expect(timeline.published[1].animation == .milliseconds(300))
    #expect(timeline.frames.last == Self.f(5, 5))
  }

  @Test("Near 5 s a change animates only for the time left; at or after 5 s the last picture snaps")
  func clampAndSnap() async {
    let clamped = Timeline()
    clamped.wakes =
      Array(HelpTourScript.beats(for: .learns).map(\.at).dropFirst().dropLast())
      + Self.ms(4_800)
    await clamped.run(.learns)
    #expect(clamped.published.last?.frame == Self.f(5, 5))
    #expect(clamped.published.last?.animation == .milliseconds(200))

    for wake in Self.ms(5_000, 5_300) {
      let late = Timeline()
      late.wakes = [wake]
      await late.run(.addWord)
      #expect(late.frames == [Self.f(0), Self.f(5, 5)])
      #expect(late.published.last?.animation == nil)
      #expect(late.requested.count == 1, "no sleep after the snap")
    }
  }

  @Test("A pass that is no longer current writes nothing more: at start, mid-pass, or at the snap")
  func stalePass() async {
    let atStart = Timeline()
    atStart.current = false
    await atStart.run(.quickAdd)
    #expect(atStart.published.isEmpty && atStart.requested.isEmpty)

    let midPass = Timeline()
    midPass.duringSleep = { if $0.requested.count == 2 { $0.current = false } }
    await midPass.run(.quickAdd)
    #expect(midPass.frames == [Self.f(0), Self.f(1)])

    let atSnap = Timeline()
    atSnap.wakes = Self.ms(6_000)
    atSnap.duringSleep = { $0.current = false }
    await atSnap.run(.learns)
    #expect(atSnap.frames == [Self.f(0)])
  }

  @Test("Cancelling the task stops the pass, whether the sleep throws or returns")
  func cancellation() async {
    let thrown = Timeline()
    thrown.throwOnSleep = true
    await thrown.run(.addWord)
    #expect(thrown.frames == [Self.f(0)])

    let returned = Timeline()
    returned.duringSleep = { _ in withUnsafeCurrentTask { $0?.cancel() } }
    await Task { @MainActor in await returned.run(.addWord) }.value
    #expect(returned.frames == [Self.f(0)] && returned.requested.count == 1)
  }
}
