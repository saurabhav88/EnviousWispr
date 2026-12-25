import SwiftUI

// MARK: - Self-Learning Dictionary: the Settings row's presentation (#996 §3.9)

/// The status words and the copy of the Learn from card, one owner for its views and tests.
enum LearnFromEditsSettingsPresentation {
  /// The short status word after a Learn from switch's "?" (#5006). One owner
  /// for both switches: `learningStatus` and `fixingStatus` decide it.
  enum StatusWord: Equatable, Sendable {
    case ready, off, paused, notAvailable

    var text: String {
      switch self {
      case .ready:
        String(localized: "Ready", comment: "Dictionary, Learn from: status word after a switch: it works now.")
      case .off:
        String(localized: "Off", comment: "Dictionary, Learn from: status word after a switch: the switch is off.")
      case .paused:
        String(
          localized: "Paused",
          comment: "Dictionary, Learn from: status word after Fix words it learned: Enable Dictionary is off.")
      case .notAvailable:
        String(
          localized: "Not available",
          comment: "Dictionary, Learn from: status word after a switch: it cannot work now.")
      }
    }
  }

  /// Founder copy 2026-09-21, verbatim. The row says what the feature does
  /// and how to take a word back; where it works, how the judge runs and
  /// what reaches a cloud polish provider live in the help article behind
  /// `learnMoreURL`, so the row never has to carry a privacy claim that a
  /// settings change elsewhere could make untrue.
  static let rowTitleResource = LocalizedStringResource("Learn new words",
    comment: "Your Words, Learn from: the self-learning dictionary row: the feature's name.")
  static var rowTitle: String { String(localized: rowTitleResource) }

  static let fixesTitle = LocalizedStringResource(
    "Fix words it learned", comment: "Dictionary: the switch that applies learned corrections.")
  static let fixesHelp = LocalizedStringResource(
    "Use learned words in new recordings and imports. Turn this off to keep using words you added yourself without applying learned corrections.",
    comment: "Dictionary: explains when the learned word fixing switch applies.")

  /// #3338 (founder 2026-10-01): a badge after the name so people know the
  /// feature is still improving.
  static let betaBadge = String(
    localized: "Beta",
    comment:
      "Your Words, Learn from: the self-learning dictionary row: a small badge after the feature's name saying the feature is still improving."
  )
  static let rowCopyResource =
    LocalizedStringResource(
      "Automatically detects when you correct a dictation and adds the corrected word to your dictionary. Undo it from the notification, or remove it later in Your Words.",
      comment:
        "Your Words, Learn from: the self-learning dictionary row: what the feature does. Your Words is a page name."
    )
  static var rowCopy: String { String(localized: rowCopyResource) }
  static let learningSwitchHelp = String(
    localized: "Add words when you correct your dictation. Turn this off to stop learning new words. Words you already taught can still be fixed.",
    comment: "Dictionary: explains the switch that collects learned words.")
  static let learnMoreLabelResource = LocalizedStringResource("Learn more",
    comment: "Your Words, Learn from: the self-learning dictionary row: link to the help article.")
  static var learnMoreLabel: String { String(localized: learnMoreLabelResource) }
  static let learnMoreURL = "https://enviouswispr.com/help/self-learning-dictionary/"
  static let learnMoreAccessibilityLabel = LocalizedStringResource(
    "Learn more about the Self-Learning Dictionary",
    comment: "Dictionary, Learn from: spoken name of the help article link inside the Learn new words help.")

  // #5006: the tighter Learn from card and the Blocked words list.
  static let sectionTitle = LocalizedStringResource(
    "Self-Learning Dictionary",
    comment: "Dictionary, Learn from: heading over the Learn new words and Fix words it learned switches.")
  static let memoryTitle = LocalizedStringResource(
    "Learning memory",
    comment: "Dictionary, Learn from: the row that opens the list of blocked fixes.")
  static let memoryHelp = LocalizedStringResource(
    "When you undo or delete the same learned fix twice, EnviousWispr blocks it and never learns it again. In the list, unblock one to let it be learned again, or reset the learning memory.",
    comment: "Dictionary, Learn from: help for the Learning memory row.")
  static func blockedCount(_ count: Int) -> String {
    String(
      localized: "\(count) blocked",
      comment: "Dictionary, Learn from: button on the Learning memory row that opens the blocked list. %lld is the number of blocked fixes.")
  }
  static func blockedCountAccessibility(_ count: Int) -> String {
    String(
      localized: "Blocked words: \(count), open list",
      comment: "Dictionary, Learn from: spoken name of the button that opens the blocked list. %lld is the number of blocked fixes.")
  }
  static let blockedTitle = LocalizedStringResource(
    "Blocked words", comment: "Blocked words window: title.")
  static let blockedSearch = LocalizedStringResource(
    "Search blocked words", comment: "Blocked words window: placeholder and spoken name of the search field.")
  static let blockedClose = LocalizedStringResource(
    "Close", comment: "Blocked words window: spoken name of the close button.")
  static let nothingBlocked = LocalizedStringResource(
    "Nothing is blocked.", comment: "Blocked words window: the list is empty.")
  static func noMatch(_ query: String) -> String {
    String(
      localized: "No blocked words match “\(query)”.",
      comment: "Blocked words window: no line matches the search. %@ is what the user typed.")
  }
  static func canLearnAgain(_ word: String) -> String {
    String(
      localized: "“\(word)” can be learned again.",
      comment: "Blocked words window: shown after Remove. %@ is the fixed word.")
  }
  static let undoTitle = LocalizedStringResource(
    "Undo", comment: "Blocked words window: puts back the fix just removed.")
  static let undoExpired = LocalizedStringResource(
    "Undo is no longer available.",
    comment: "Blocked words window: Undo cannot put the fix back because the learning memory changed.")
  static let undoFailed = LocalizedStringResource(
    "Couldn’t undo. Try again.", comment: "Blocked words window: Undo could not save.")
  static let doneTitle = LocalizedStringResource(
    "Done", comment: "Blocked words window: closes the window.")

  // #3975 plan §3.4: the learning memory row, shown only while the memory
  // holds something. Forget deletes the file and every corrupt copy.
  static let forgetMemoryTitleResource = LocalizedStringResource(
    "Reset learning memory…",
    comment:
      "Your Words, Learn from: the self-learning dictionary row: the action that deletes what the app remembers about the user's fixes (refused, undone and blocked words).")
  static let cancelTitle = String(
    localized: "Cancel",
    comment: "Your Words, Learn from: the Reset learning memory confirmation: keeps the memory.")

  /// Learn new words (#5673): Ready means "can answer", also before the model loaded, because a
  /// question waits for the load. Not available wins over Off: the switch cannot be operated then.
  static func learningStatus(isAvailable: Bool, isOn: Bool) -> StatusWord {
    !isAvailable ? .notAvailable : isOn ? .ready : .off
  }

  /// Fix words it learned (#5673): the same for every polish choice. Off is the person's own
  /// choice and wins; then Enable Dictionary off; then a model that failed to load.
  static func fixingStatus(isAvailable: Bool, isOn: Bool, isDictionaryOn: Bool) -> StatusWord {
    !isOn ? .off : !isDictionaryOn ? .paused : isAvailable ? .ready : .notAvailable
  }
}

/// Whether the dictionary model can answer in this run of the app (#5673). The one value that the
/// watcher's `selectJudge`, the word check and both Settings rows read, so Settings never promises
/// a feature that the pipeline refuses. Only a failed load changes it.
@Observable @MainActor
final class LearnFromEditsAvailability {
  private(set) var isAvailable = true

  func judgeBecameUnavailable() { isAvailable = false }
}
