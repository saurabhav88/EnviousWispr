import SwiftUI

/// The Enable Dictionary row: the first row of the Your Words card, above the word count
/// (founder 2026-12-07). It is a switch row like the other Settings pages' (icon, name, "?" and
/// the switch) but with no grey line: the "?" explains it, and the row takes less room (founder
/// 2026-12-07). It replaced the DICTIONARY heading that carried the switch
/// over every tab (#3385); the tab strip already names the page. The other tabs say when it is
/// off and carry a Turn on button (`DictionaryPausedNotice`), because the switch pauses them too.
///
/// Stateless: `YourWordsTab` hands it the one binding, `settings.wordCorrectionEnabled`.
struct DictionaryEnableRow: View {
  @Binding var isEnabled: Bool

  private typealias Copy = SettingsShellCopy.Dictionary

  var body: some View {
    SettingsRow(
      map: .id(.enableDictionary), icon: "power", help: Copy.enableHelp, shortLine: .none
    ) {
      // .fixedSize(): BrandedToggleStyle's internal Spacer otherwise claims the whole row
      // (#2492 review r1). The row's visible name names the switch, so it is the track alone.
      Toggle("", isOn: $isEnabled)
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle())
        .fixedSize()
        .accessibilityLabel(Text(Copy.enableTitle))
    }
  }
}
