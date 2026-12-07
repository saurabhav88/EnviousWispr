import SwiftUI

/// The Dictionary page's tabs, in strip order (#2492; top strip since #5007). One owner for each
/// tab's name, symbol, search description and Settings Map identity: the strip, Settings search
/// and analytics (`SettingsView` sends the raw value) all read it here, so a new tab is one case.
/// The raw values are what analytics receives; #5007 retired `learnFrom` (now `selfLearning` and
/// `contacts`) and `quickAdd` (now `help`).
enum DictionaryTab: String, CaseIterable, Identifiable {
  case yourWords
  case vocabularyPacks
  case selfLearning
  case contacts
  case help

  var id: Self { self }

  /// The tab's Settings Map identity (#3482). Exhaustive, so a new tab must be given a node.
  var mapID: SettingsMapID {
    switch self {
    case .yourWords: .dictionaryTabYourWords
    case .vocabularyPacks: .dictionaryTabVocabularyPacks
    case .selfLearning: .dictionaryTabSelfLearning
    case .contacts: .dictionaryTabContacts
    case .help: .dictionaryTabHelp
    }
  }

  /// The tab's name, shared by the strip and its Settings Map node (#3482).
  var labelResource: LocalizedStringResource {
    switch self {
    case .yourWords:
      LocalizedStringResource("Your Words", comment: "Your Words: a tab in the side rail.")
    case .vocabularyPacks:
      LocalizedStringResource("Vocabulary Packs", comment: "Your Words: a tab in the side rail.")
    case .selfLearning:
      LocalizedStringResource(
        "Self-Learning",
        comment: "Dictionary: a tab at the top of the page, for the self-learning dictionary switches.")
    case .contacts:
      LocalizedStringResource(
        "Contacts",
        comment: "Dictionary: a tab at the top of the page, for importing names from the Contacts app.")
    case .help:
      LocalizedStringResource(
        "Help",
        comment: "Dictionary: a tab at the top of the page that explains how the dictionary works.")
    }
  }

  var label: String { String(localized: labelResource) }

  var icon: String {
    switch self {
    case .yourWords: "text.book.closed"
    case .vocabularyPacks: "shippingbox"
    case .selfLearning: "sparkle.magnifyingglass"
    case .contacts: "person.crop.circle"
    case .help: "questionmark.circle"
    }
  }

  /// One short line naming what the tab holds: its Settings Map description, read by search.
  /// The strip shows names only. The first three keep the reviewed side-rail taglines.
  var searchDescriptionResource: LocalizedStringResource {
    switch self {
    case .yourWords:
      LocalizedStringResource(
        "Words you added",
        comment:
          "Your Words: a tab in the side rail: the line under Your Words. Keep it short, about 16 characters.")
    case .vocabularyPacks:
      LocalizedStringResource(
        "Ready-made lists",
        comment:
          "Your Words: a tab in the side rail: the line under Vocabulary Packs. Keep it short, about 16 characters.")
    case .selfLearning:
      LocalizedStringResource(
        "Learn as you go",
        comment:
          "Your Words: a tab in the side rail: the line under Learn from. Keep it short, about 16 characters.")
    case .contacts:
      LocalizedStringResource(
        "Names from Contacts",
        comment: "Dictionary, Contacts tab: a short description that Settings search shows for the tab.")
    case .help:
      LocalizedStringResource(
        "How the dictionary works",
        comment: "Dictionary, Help tab: a short description that Settings search shows for the tab.")
    }
  }
}
