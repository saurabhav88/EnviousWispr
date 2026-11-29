import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5047. The menu bar copy of a persistent overlay card.
///
/// **Product Outcome.** When these fail, a keyboard-only or VoiceOver user sees a
/// card's choices missing from the menu bar menu, sees choices that do not match
/// the card's buttons, or sees a menu section for a pill that has no lasting
/// choices.
@Suite(.tags(.productOutcome))
struct OverlayCardMenuTests {

  private static func definition(_ content: OverlayContent) -> PillDefinition {
    PillDefinition(
      id: PresentationID(rawValue: UUID()), content: content, expiry: .untilReplaced,
      requestedWidth: .fixed(400), reservesFixedHeight: nil)
  }

  @Test("each persistent card lists its own buttons, in the card's order")
  func cardsListTheirChoices() throws {
    let model = PolishSetupCardModel(problem: .cloudNoModel(.claude))
    let polish = Self.definition(.polishSetupCard(model))
    let menu = try #require(OverlayCardMenu.make(from: polish))
    #expect(menu.presentation == polish.id)
    #expect(menu.title == model.title)
    #expect(
      menu.choices == [
        .init(title: try #require(model.primaryLabel), action: .finishPolishSetup),
        .init(title: model.dismissLabel, action: .dismissPolishSetup),
      ])

    let meeting = try #require(
      OverlayCardMenu.make(from: Self.definition(.meetingSummaryLimit(.egOne))))
    #expect(meeting.title == MeetingSummaryLimitCopy.cardTitle)
    #expect(
      meeting.choices.map(\.action) == [.chooseMeetingSummaryEngine, .dismissMeetingSummaryLimit])

    let bluetooth = try #require(OverlayCardMenu.make(from: Self.definition(.bluetoothAwareness)))
    #expect(bluetooth.title == BluetoothTipsCopy.cardTitle)
    #expect(
      bluetooth.choices.map(\.action) == [.acknowledgeBluetoothAwareness, .openBluetoothSettings],
      "the x is pointer-only; Got it gives the same visible result")
  }

  @Test("a card with no primary button offers only its dismiss choice")
  func cardWithoutPrimary() throws {
    let stop = OutsideStopContext(provider: .egOne, generation: 1, memoryPressure: .warning)
    let model = PolishSetupCardModel(outsideStop: stop, variant: .first)
    #expect(model.primaryLabel == nil)
    let menu = try #require(OverlayCardMenu.make(from: Self.definition(.polishSetupCard(model))))
    #expect(menu.choices == [.init(title: model.dismissLabel, action: .dismissPolishSetup)])
  }

  @Test("timed pills and empty slots get no menu section")
  func otherContentHasNoSection() {
    #expect(OverlayCardMenu.make(from: nil) == nil)
    #expect(
      OverlayCardMenu.make(from: Self.definition(.escapeRecovery(transcriptID: UUID()))) == nil)
  }
}
