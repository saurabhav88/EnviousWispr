import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5582. Product Outcome: when these fail, the star card shows more than once, shows too early,
/// takes the screen from a dictation, or opens a browser while the person dictates.
@MainActor
@Suite("Star card (#5582)", .tags(.productOutcome))
struct StarPartyTests {

  /// The real presenter on the real pill system; only the window, the clock, the browser and
  /// History are stand-ins.
  @MainActor
  final class Rig {
    let defaults: UserDefaults
    let overlay: OverlayDirector
    let host: WindowlessOverlayHost
    var now = Date(timeIntervalSince1970: 1_790_000_000)
    var isSetupComplete = true
    var isMeetingActive = false
    var isDictationIdle = true
    var reducesMotion = false
    var savedWords: Int? = 1240
    var pagesOpened = 0
    var confettiStarts = 0
    /// Runs in place of each wait, so a test can act while the card waits.
    var duringWait: @MainActor (Duration) -> Void = { _ in }
    private(set) var presenter: StarPartyPresenter!

    init(isSetupComplete: Bool = true, defaults: UserDefaults? = nil) throws {
      self.defaults = try defaults ?? #require(TestDefaults.suite("star-\(UUID().uuidString)"))
      (overlay, host) = OverlayTestDouble.headlessDirectorWithHost()
      self.isSetupComplete = isSetupComplete
      presenter = StarPartyPresenter(
        overlay: overlay, ledger: ledger,
        inputs: .init(
          isSetupComplete: { [unowned self] in self.isSetupComplete },
          isMeetingActive: { [unowned self] in self.isMeetingActive },
          isDictationIdle: { [unowned self] in self.isDictationIdle },
          savedWords: { [unowned self] in self.savedWords },
          reducesMotion: { [unowned self] in self.reducesMotion },
          openStarPage: { [unowned self] in self.pagesOpened += 1 },
          startConfetti: { [unowned self] in self.confettiStarts += 1 },
          stopConfetti: {},
          now: { [unowned self] in self.now },
          wait: { [unowned self] in self.duringWait($0) }))
    }

    var ledger: StarPartyLedger {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = .gmt
      return StarPartyLedger(defaults: defaults, calendar: calendar)
    }

    var card: StarPartyCardModel? {
      guard case .starParty(let model)? = overlay.visiblePresentation?.content else { return nil }
      return model
    }

    /// One dictation of three words that starts `gap` after the last one ended.
    func dictate(after gap: TimeInterval = 10, lasting length: TimeInterval = 5) async {
      now += gap
      presenter.recordingStarted()
      now += length
      presenter.dictationCompleted(text: "one two three")
      await presenter.attempt?.value
    }

    func dictate(times: Int) async { for _ in 0..<times { await dictate() } }

    func press(_ action: PillAction) async throws {
      try host.sendCurrentUserActionThroughRoot(action)
      await presenter.opening?.value
    }
  }

  private static let day: TimeInterval = 24 * 60 * 60

  // MARK: - When it shows

  @Test("a current user sees the card after the 10th dictation, and never again")
  func currentUserSeesItOnce() async throws {
    let rig = try Rig()
    await rig.dictate(times: 9)
    #expect(rig.card == nil)
    await rig.dictate()
    #expect(rig.card == StarPartyCardModel(words: 1240, animates: true))
    #expect(rig.confettiStarts == 1)

    try await rig.press(.dismissStarParty)
    #expect(rig.card == nil)
    #expect(rig.ledger.snapshotValue == "no_thanks")
    await rig.dictate(times: 12)
    #expect(rig.card == nil)

    // The app starts again on the same Mac.
    let restarted = try Rig(defaults: rig.defaults)
    await restarted.dictate(times: 12)
    #expect(restarted.card == nil)
    #expect(restarted.host.presented.isEmpty)
  }

  @Test("a new user sees the card on day 4 or later, after 10 dictations and a break")
  func newUserNeedsDaysCountAndBreak() async throws {
    let rig = try Rig(isSetupComplete: false)
    await rig.dictate(times: 3)
    #expect(rig.ledger.progress?.dictations == 0, "Setup's practice does not count")
    rig.isSetupComplete = true

    await rig.dictate(times: 12)
    await rig.dictate(after: Self.day)
    await rig.dictate(after: Self.day)
    #expect(rig.card == nil, "three days are not enough")
    await rig.dictate(after: Self.day)
    #expect(rig.card != nil, "the first dictation of day 4 follows a break")
  }

  @Test("a new user in the middle of a run of dictations is not interrupted")
  func newUserInARunWaitsForABreak() async throws {
    let rig = try Rig(isSetupComplete: false)
    rig.isSetupComplete = true
    for _ in 0..<4 { await rig.dictate(after: Self.day) }
    #expect(rig.card == nil, "four days, but only four dictations")
    await rig.dictate(times: 7)
    #expect(rig.card == nil, "11 dictations, but no break")
    await rig.dictate(after: 10, lasting: 600)
    #expect(rig.card == nil, "a long recording is not a break")
    await rig.dictate(after: 300)
    #expect(rig.card != nil)
  }

  @Test("an answer this version does not know still means the card was shown")
  func unknownOutcomeCountsAsShown() async throws {
    let rig = try Rig()
    rig.defaults.set("later_version", forKey: StarPartyLedger.outcomeKey)
    await rig.dictate(times: 12)
    #expect(rig.card == nil)
    #expect(rig.ledger.snapshotValue == "shown")
  }

  // MARK: - One showing, and dictation first

  @Test("the showing is saved before the card is drawn")
  func showingIsSavedBeforeTheDraw() async throws {
    let rig = try Rig()
    await rig.dictate(times: 9)
    #expect(rig.ledger.hasShown == false)
    let before = rig.host.presented.count
    // The draw asks the last question first. A meeting that started meanwhile stops both.
    rig.duringWait = { _ in rig.isMeetingActive = true }
    await rig.dictate()
    #expect(rig.host.presented.count == before)
    #expect(rig.ledger.hasShown == false, "nothing was drawn, so nothing is spent")

    rig.duringWait = { _ in }
    rig.isMeetingActive = false
    await rig.dictate()
    #expect(rig.card != nil)
    #expect(rig.ledger.snapshotValue == "shown", "spent without any press")
  }

  @Test("another pill keeps its place, and the next dictation asks again with a fresh total")
  func busySlotKeepsTheShowing() async throws {
    let rig = try Rig()
    await rig.dictate(times: 9)
    let warning = try #require(rig.overlay.present(.clipboardFallback))
    await rig.dictate()
    #expect(rig.card == nil)
    #expect(rig.ledger.hasShown == false)

    rig.overlay.dismissIfCurrent(warning)
    rig.savedWords = 0  // The person deleted History in between.
    await rig.dictate()
    #expect(rig.card?.words == 33, "the 11 dictations counted here")
  }

  @Test("a notice about the same dictation delays the card and does not stop it")
  func noticeOnlyDelaysTheCard() async throws {
    let rig = try Rig()
    await rig.dictate(times: 9)
    let copied = try #require(rig.overlay.present(.clipboardFallback))
    var waits = 0
    rig.duringWait = { time in
      guard time == StarPartyPresenter.retryTime else { return }
      waits += 1
      if waits == 5 { rig.overlay.dismissIfCurrent(copied) }
    }
    await rig.dictate()
    #expect(waits == 5)
    #expect(rig.card != nil)
  }

  @Test("a recording that starts while the card waits cancels the card, not the showing")
  func newRecordingCancelsTheWait() async throws {
    let rig = try Rig()
    await rig.dictate(times: 9)
    rig.duringWait = { _ in rig.presenter.recordingStarted() }
    await rig.dictate()
    #expect(rig.card == nil)
    #expect(rig.ledger.hasShown == false)
  }

  // MARK: - Star

  @Test("Star on GitHub thanks the person, then opens the page one time")
  func starOpensThePageOnce() async throws {
    let rig = try Rig()
    await rig.dictate(times: 10)
    var openedDuringThanks = 0
    rig.duringWait = { time in
      #expect(time == StarPartyPresenter.thanksTime)
      openedDuringThanks = rig.pagesOpened
      try? rig.host.sendCurrentUserActionThroughRoot(.starOnGitHub)
      try? rig.host.sendCurrentUserActionThroughRoot(.dismissStarParty)
    }
    try await rig.press(.starOnGitHub)
    #expect(openedDuringThanks == 0)
    #expect(rig.pagesOpened == 1)
    #expect(rig.card == nil)
    #expect(rig.ledger.snapshotValue == "star")
  }

  @Test("no browser comes forward over a dictation that starts during Thank you!")
  func dictationDuringThanksStopsTheBrowser() async throws {
    let starting = try Rig()
    await starting.dictate(times: 10)
    starting.duringWait = { _ in starting.isDictationIdle = false }
    try await starting.press(.starOnGitHub)
    #expect(starting.pagesOpened == 0, "a dictation was starting")

    let recording = try Rig()
    await recording.dictate(times: 10)
    recording.duringWait = { _ in recording.presenter.recordingStarted() }
    try await recording.press(.starOnGitHub)
    #expect(recording.pagesOpened == 0, "a recording took over")
  }

  @Test("Reduce Motion: a still card, no confetti, and the page opens at once")
  func reduceMotionIsStill() async throws {
    let rig = try Rig()
    rig.reducesMotion = true
    await rig.dictate(times: 10)
    #expect(rig.card?.animates == false)
    #expect(rig.confettiStarts == 0)
    rig.duringWait = { _ in Issue.record("nothing animates, so nothing waits") }
    try await rig.press(.starOnGitHub)
    #expect(rig.pagesOpened == 1)

    let changed = try Rig()
    await changed.dictate(times: 10)
    changed.reducesMotion = true
    changed.duringWait = rig.duringWait
    try await changed.press(.starOnGitHub)
    #expect(changed.pagesOpened == 1, "turned on while the card was open")
  }

  // MARK: - The number

  @Test("the number counts dictations only, in any language")
  func wordsCountDictationsOnly() {
    let history = [
      Transcript(text: "raw", polishedText: "four words are here"),
      Transcript(text: "an imported file", importedFileName: "talk.m4a"),
      Transcript(text: "a meeting", meetingID: UUID()),
    ]
    #expect(StarPartyWords.total(in: history) == 4)
    #expect(StarPartyWords.count(in: "今日は天気がいいですね") > 1, "a language without spaces")
  }

  @Test(
    "the page line is left out when the words fill less than half a page",
    arguments: [(124, false), (125, true), (1240, true)])
  func pageLine(words: Int, shows: Bool) {
    #expect((StarPartyCopy.pagesLine(words: words) != nil) == shows)
  }
}
