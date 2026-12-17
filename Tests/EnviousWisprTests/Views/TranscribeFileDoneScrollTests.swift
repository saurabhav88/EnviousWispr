import Testing

@testable import EnviousWisprAppKit

/// #5414 live review: where a short Done window's scroll opens, by value. The rules are pure
/// (`DoneOpenScroll`); the live pictures show the result.
@Suite("Done scroll opens where the person needs to look (#5414)", .tags(.productOutcome))
struct TranscribeFileDoneScrollTests {
  typealias Phase = DoneOpenScroll.Phase
  typealias Action = DoneOpenScroll.Action

  @Test("a short window with no notice opens on the transcript")
  func shortNoNoticeOpensOnTranscript() {
    let r = DoneOpenScroll.onLayout(phase: .undecided, isShort: true, hasNotice: false)
    #expect(r.0 == .openedOnTranscript && r.1 == .scrollToTranscript)
  }

  @Test("a notice keeps the top in view")
  func noticeKeepsTheTop() {
    let r = DoneOpenScroll.onLayout(phase: .undecided, isShort: true, hasNotice: true)
    #expect(r.0 == .settled && r.1 == .none)
  }

  @Test("a tall window never scrolls")
  func tallNeverScrolls() {
    for notice in [false, true] {
      let r = DoneOpenScroll.onLayout(phase: .undecided, isShort: false, hasNotice: notice)
      #expect(r.0 == .settled && r.1 == .none)
    }
  }

  @Test("after the first decision a resize across the threshold never jumps the scroll")
  func resizeNeverJumps() {
    for phase in [Phase.openedOnTranscript, .settled] {
      for short in [false, true] {
        let r = DoneOpenScroll.onLayout(phase: phase, isShort: short, hasNotice: false)
        #expect(r.0 == phase && r.1 == .none)
      }
    }
  }

  @Test("a notice that arrives later brings the top back while the scroll is where we put it")
  func lateNoticeShowsTop() {
    let r = DoneOpenScroll.onNoticeChange(
      phase: .openedOnTranscript, hasNotice: true, scrollIsOnTranscript: true)
    #expect(r.0 == .settled && r.1 == .scrollToTop)
  }

  @Test("a late notice does not move a scroll the person already moved")
  func lateNoticeKeepsThePersonsPlace() {
    let r = DoneOpenScroll.onNoticeChange(
      phase: .openedOnTranscript, hasNotice: true, scrollIsOnTranscript: false)
    #expect(r.0 == .settled && r.1 == .none)
  }

  @Test("a settled scroll ignores notices, and a notice going away does nothing")
  func settledIgnoresNotices() {
    let a = DoneOpenScroll.onNoticeChange(phase: .settled, hasNotice: true, scrollIsOnTranscript: true)
    #expect(a.0 == .settled && a.1 == .none)
    let b = DoneOpenScroll.onNoticeChange(
      phase: .openedOnTranscript, hasNotice: false, scrollIsOnTranscript: true)
    #expect(b.0 == .openedOnTranscript && b.1 == .none)
  }
}
