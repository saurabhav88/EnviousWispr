import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// History's one-time notice that translation moved to the Record and translate keybind (#5005
/// §3.8), for upgrades that had a language chosen in the old AI Polish picker
/// (`SettingsManager.showsTranslationMovedNotice`). Same layout as `RecordingDisclosureBanner`,
/// placed right after it. Open Keybinds reveals the row and does not dismiss; the close glyph
/// acknowledges for good.
struct TranslationMovedBanner: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(NavigationCoordinator.self) private var navigation

  var body: some View {
    if settings.showsTranslationMovedNotice {
      HStack(alignment: .top, spacing: DesignSpacing.lg) {
        Image(systemName: "character.bubble")
          .foregroundStyle(.stAccent)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: DesignSpacing.sm) {
          Text(verbatim: TranslationMovedCopy.title)
            .font(.stRowTitle)
            .foregroundStyle(.stTextPrimary)
          Text(
            verbatim: TranslationMovedCopy.body(target: settings.translateKeyTarget)
          )
          .font(.stBody)
          .foregroundStyle(.stTextPrimary)
          .fixedSize(horizontal: false, vertical: true)
          Button {
            TranslationMovedCopy.openKeybinds(navigation)
          } label: {
            EnviousButtonLabel(verbatim: TranslationMovedCopy.openKeybindsTitle)
          }
          .settingsButton(.quiet, size: .medium, isEnabled: true)
          .accessibilityIdentifier("history.translationMoved.openKeybinds")
          .padding(.top, DesignSpacing.xs)
        }
        Spacer(minLength: 0)
        Button {
          TranslationMovedCopy.acknowledge(settings)
        } label: {
          EnviousCloseGlyph()
        }
        .buttonStyle(.plain)
        .help(TranslationMovedCopy.dismiss)
        .accessibilityLabel(Text(verbatim: TranslationMovedCopy.dismiss))
        .accessibilityIdentifier("history.translationMoved.dismiss")
      }
      .padding(DesignSpacing.xl)
      .background(Color.stAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: DesignRadius.lg))
      .accessibilityElement(children: .contain)
      .padding(.horizontal, DesignSpacing.xl)
      .padding(.top, DesignSpacing.md)
    }
  }
}

/// The banner's words and its one action.
enum TranslationMovedCopy {
  static var title: String {
    String(
      localized: "Translation moved to Keybinds",
      comment: "History: title of the one-time notice that translation now has its own keybind.")
  }

  /// `language` is the key's saved language, such as Spanish.
  static func body(language: String) -> String {
    String(
      localized:
        "Your normal record key no longer translates. To translate one dictation, set a key for Record and translate in Keybinds. Your language, \(language), is already chosen.",
      comment:
        "History: the one-time translation notice. Record and translate is the name of a keybind; Keybinds is a Settings page. %@ is a language, such as Spanish."
    )
  }

  /// The notice sentence for the key's saved language, exactly as the banner shows it: the
  /// language list's name (`listName`, injectable for tests) in the sentence's letter case.
  static func body(
    target: DictationTranslationTarget,
    appLanguage: String? = Bundle.main.preferredLocalizations.first,
    listName: (String) -> String = { LanguageCatalog.entry(for: $0).displayName }
  ) -> String {
    body(
      language: sentenceLanguageName(
        code: target.rawValue, listName: listName(target.rawValue), appLanguage: appLanguage))
  }

  /// The language's name as it reads inside the notice sentence. The language list capitalizes
  /// every name, but French, Spanish and many other languages write a language name in lower
  /// case mid-sentence ("Votre langue, anglais, ..."). macOS's own name for `code` in the app's
  /// language has the right letter case, so it replaces `listName` when the two differ only by
  /// letter case; any other difference keeps the translated `listName`. German keeps "Englisch".
  static func sentenceLanguageName(
    code: String, listName: String,
    appLanguage: String? = Bundle.main.preferredLocalizations.first
  ) -> String {
    guard let appLanguage else { return listName }
    let locale = Locale(identifier: appLanguage)
    // Whisper's `jw` is Javanese, whose ISO code is `jv` (as `DictationTranslationTarget`).
    guard
      let systemName = locale.localizedString(forLanguageCode: code == "jw" ? "jv" : code),
      systemName.compare(listName, options: .caseInsensitive, range: nil, locale: locale)
        == .orderedSame
    else { return listName }
    return systemName
  }

  static var openKeybindsTitle: String {
    String(
      localized: "Open Keybinds",
      comment:
        "History: button on the translation notice that opens the Record and translate keybind.")
  }

  /// The app's shared "Dismiss" string; its catalog entry and comment stay as they are.
  static var dismiss: String { String(localized: "Dismiss") }

  /// One reveal of the Record and translate row; it does not dismiss the notice.
  @MainActor
  static func openKeybinds(_ navigation: NavigationCoordinator) {
    navigation.requestExternalReveal(.recordTranslatedKeybind)
  }

  /// The close glyph's action: acknowledge the notice for good.
  @MainActor
  static func acknowledge(_ settings: SettingsManager) {
    settings.acknowledgeTranslationMovedNotice()
  }
}
