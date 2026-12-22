import Foundation

/// The menu bar menu's copy of a persistent overlay card (#5047).
///
/// The pill window can never take the keyboard (it is borderless and
/// non-activating so it never steals typing focus), so a keyboard-only or
/// VoiceOver user cannot press a card's buttons. While a card that stays until
/// answered is on screen, the menu bar menu shows its title and its choices; a
/// choice goes through `OverlayDirector.perform(_:on:)`, the same path as a click.
///
/// Labels are read from the card's own copy owners, never written here, so the
/// menu and the card cannot drift apart.
struct OverlayCardMenu: Equatable {
  struct Choice: Equatable {
    let title: String
    let action: PillAction
  }

  let presentation: PresentationID
  let title: String
  let choices: [Choice]

  /// The menu section for `definition`, or nil when it is not a persistent card
  /// with choices. The short Bluetooth confirmation also keeps Undo reachable
  /// from the menu that enabled it. Other timed pills leave on their own.
  static func make(from definition: PillDefinition?) -> OverlayCardMenu? {
    guard let definition else { return nil }
    switch definition.content {
    case .polishSetupCard(let model):
      var choices: [Choice] = []
      if let primary = model.primaryLabel {
        choices.append(Choice(title: primary, action: .finishPolishSetup))
      }
      if let secondary = model.secondaryLabel {
        choices.append(Choice(title: secondary, action: .choosePolishSetupModel))
      }
      choices.append(Choice(title: model.dismissLabel, action: .dismissPolishSetup))
      return OverlayCardMenu(presentation: definition.id, title: model.title, choices: choices)
    case .meetingSummaryLimit:
      return OverlayCardMenu(
        presentation: definition.id, title: MeetingSummaryLimitCopy.cardTitle,
        choices: [
          Choice(
            title: MeetingSummaryLimitCopy.cardChooseEngine, action: .chooseMeetingSummaryEngine),
          Choice(title: MeetingSummaryLimitCopy.cardNotNow, action: .dismissMeetingSummaryLimit),
        ])
    case .bluetoothAwareness(let name, let confirmed):
      if let name, confirmed {
        return OverlayCardMenu(
          presentation: definition.id, title: BluetoothTipsCopy.enabled(name),
          choices: [
            Choice(title: BluetoothTipsCopy.undo, action: .undoFastBluetooth),
            Choice(title: BluetoothTipsCopy.adjustSettingsButton, action: .openBluetoothSettings),
          ])
      }
      if let name {
        return OverlayCardMenu(
          presentation: definition.id, title: BluetoothTipsCopy.offerIntro(name),
          choices: [
            Choice(title: BluetoothTipsCopy.enable, action: .enableFastBluetooth),
            Choice(title: BluetoothTipsCopy.notNow, action: .deferFastBluetooth),
          ])
      }
      // The card's x (`.closeBluetoothAwareness`) is not repeated: in a menu it
      // would be a third item with the same visible result as Got it. Its own
      // telemetry reason stays with the pointer surface.
      return OverlayCardMenu(
        presentation: definition.id, title: BluetoothTipsCopy.cardTitle,
        choices: [
          Choice(title: BluetoothTipsCopy.gotItButton, action: .acknowledgeBluetoothAwareness),
          Choice(title: BluetoothTipsCopy.adjustSettingsButton, action: .openBluetoothSettings),
        ])
    case .starParty:
      return OverlayCardMenu(
        presentation: definition.id, title: StarPartyCopy.askLine,
        choices: [
          Choice(title: StarPartyCopy.starLabel, action: .starOnGitHub),
          Choice(title: StarPartyCopy.noThanksLabel, action: .dismissStarParty),
        ])
    case .recording, .notice, .languageChip, .parakeetUpgrade, .polishDownloadComplete,
      .remoteDesktopDiscovery, .escapeRecovery, .correctionLearned, .correctionLearnedSaveError,
      .retainedClipboardFallback:
      return nil
    }
  }

  /// The sentence VoiceOver adds after a persistent card's own announcement.
  static var menuHint: String {
    String(
      localized: "Its choices are also in the EnviousWispr menu bar menu.",
      comment:
        "VoiceOver, after a card in the floating pill is read out: the card's buttons can also be chosen from the app's menu bar menu."
    )
  }
}
