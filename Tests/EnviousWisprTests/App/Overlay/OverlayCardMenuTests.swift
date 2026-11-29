import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5047. Product Outcome: when these fail, a keyboard-only or VoiceOver user finds a card's
/// choices missing from the menu bar menu, or different from the card's own buttons.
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

    let remoteModel = RemoteDesktopDiscoveryCardModel(appName: "Citrix Viewer")
    let remote = try #require(
      OverlayCardMenu.make(from: Self.definition(.remoteDesktopDiscovery(remoteModel))))
    #expect(remote.title == remoteModel.title)
    #expect(
      remote.choices == [
        .init(
          title: RemoteDesktopDiscoveryCopy.openSettingsLabel, action: .openRemoteDesktopSettings),
        .init(
          title: RemoteDesktopDiscoveryCopy.notNowLabel, action: .dismissRemoteDesktopDiscovery),
        .init(
          title: RemoteDesktopDiscoveryCopy.dontShowAgainLabel,
          action: .dontShowRemoteDesktopDiscoveryAgain),
      ])
  }

  @Test("#1454: a secondary button is listed in the menu before the dismiss choice")
  func secondaryChoiceIsListed() throws {
    let model = PolishSetupCardModel(
      problem: .appleUnavailable(.appleIntelligenceDisabled), osMajor: 26)
    let menu = try #require(OverlayCardMenu.make(from: Self.definition(.polishSetupCard(model))))
    #expect(
      menu.choices == [
        .init(title: try #require(model.primaryLabel), action: .finishPolishSetup),
        .init(title: try #require(model.secondaryLabel), action: .choosePolishSetupModel),
        .init(title: model.dismissLabel, action: .dismissPolishSetup),
      ])
    let plain = PolishSetupCardModel(
      problem: .appleUnavailable(.appleIntelligenceDisabled), osMajor: 27)
    let plainMenu = try #require(
      OverlayCardMenu.make(from: Self.definition(.polishSetupCard(plain))))
    #expect(plainMenu.choices.map(\.action) == [.finishPolishSetup, .dismissPolishSetup])
  }

  @Test("a card with no primary button offers only its dismiss choice")
  func cardWithoutPrimary() throws {
    let stop = OutsideStopContext(provider: .egOne, generation: 1, memoryPressure: .warning)
    let model = PolishSetupCardModel(outsideStop: stop, variant: .first)
    #expect(model.primaryLabel == nil)
    let menu = try #require(OverlayCardMenu.make(from: Self.definition(.polishSetupCard(model))))
    #expect(menu.choices == [.init(title: model.dismissLabel, action: .dismissPolishSetup)])
    #expect(OverlayCardMenu.make(from: Self.definition(.escapeRecovery(transcriptID: UUID()))) == nil)
  }
}
