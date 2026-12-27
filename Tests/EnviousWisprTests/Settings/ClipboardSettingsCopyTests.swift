import Foundation
import SwiftParser
import Testing

@testable import EnviousWisprAppKit

/// #3385: the Clipboard tab's words. Each switch gains one short line; Auto-copy gains a help
/// sentence; the Restore, Smart insertion and Quick Add explanations move behind "?" with the
/// English the page showed before. Expected strings are typed from the approved copy table and
/// the pre-#3385 source, not read from the code under test.
@Suite("Clipboard settings copy (#3385)", .tags(.productOutcome))
struct ClipboardSettingsCopyTests {
  typealias Copy = DictationSettingsCopy.Clipboard

  static let expected: [String: (LocalizedStringResource, String)] = [
    "automaticPasteTitle": (Copy.automaticPasteTitle, "Paste dictations automatically"),
    "automaticPasteShort": (
      Copy.automaticPasteShort,
      "Turn this off to keep your latest dictation on the clipboard for manual paste."
    ),
    "autoCopyTitle": (Copy.autoCopyTitle, "Auto-copy to clipboard"),
    "autoCopyShort": (Copy.autoCopyShort, "Copies dictation when automatic pasting is skipped."),
    "autoCopyHelp": (
      Copy.autoCopyHelp,
      "Copies your dictation to the clipboard when automatic pasting is skipped. After an automatic paste, Restore clipboard after paste controls whether your earlier clipboard contents return."
    ),
    "restoreTitle": (Copy.restoreTitle, "Restore clipboard after paste"),
    "restoreShort": (Copy.restoreShort, "Puts back what was on your clipboard before pasting."),
    "restoreHelp": (
      Copy.restoreHelp,
      "Saves and restores whatever was on your clipboard before pasting your dictation."
    ),
    "keepOutOfHistoryTitle": (
      Copy.keepOutOfHistoryTitle, "Hide dictations from clipboard manager apps"
    ),
    "keepOutOfHistoryShort": (
      Copy.keepOutOfHistoryShort, "For apps like Raycast and Maccy."
    ),
    "keepOutOfHistoryHelp": (
      Copy.keepOutOfHistoryHelp,
      "Clipboard manager apps such as Raycast, Maccy, Paste, Pastebot, Clipy and Flycut save everything you copy. When this is on, they skip the text EnviousWispr puts on your clipboard while it pastes, and the clipboard it puts back. Other apps, such as Alfred, may still save it. This does not change your Mac clipboard, Cmd+C or Cmd+V. If EnviousWispr leaves a dictation on your clipboard after a missed paste, these apps can save it. Needs Restore clipboard after paste to be on."
    ),
    "remoteDesktopPasteTitle": (Copy.remoteDesktopPasteTitle, "Remote desktop paste"),
    "remoteDesktopPasteShort": (
      Copy.remoteDesktopPasteShort, "Paste into virtual machines and remote desktops."
    ),
    "remoteDesktopPasteHelp": (
      Copy.remoteDesktopPasteHelp,
      "Apple Screen Sharing pastes automatically when Shared Clipboard is turned on. Other remote desktop and virtual machine apps stay copy-only until you pick Ctrl+V or Cmd+V here, and they need guest clipboard sharing turned on (such as SPICE tools in a Linux VM). Dictations stay on your clipboard after pasting into a remote window. Paste Last and History Paste use your current choice right away."
    ),
    "smartInsertionTitle": (Copy.smartInsertionTitle, "Smart insertion"),
    "smartInsertionShort": (
      Copy.smartInsertionShort, "Fits text to the spacing and capitals around your cursor."
    ),
    "smartInsertionHelp": (
      Copy.smartInsertionHelp,
      "Matches spacing and capitalisation to the text around your cursor when you dictate into the middle of a sentence."
    ),
    "screenAwarenessTitle": (Copy.screenAwarenessTitle, "Use what’s on screen"),
    "screenAwarenessShort": (
      Copy.screenAwarenessShort, "Lays out emails. Spells names as shown on screen."
    ),
    "screenAwarenessHelp": (
      Copy.screenAwarenessHelp,
      "When you start a dictation, EnviousWispr checks the text box you are in and, in a browser, the address of the page. If it is an email, your greeting and sign-off go on their own lines. This works in English, German, French and Spanish. It also reads the visible text in the window. When you dictate in English, it uses that text to spell the names of people, companies and products. When it fixes a misspelled name and “Learn new words” is on, it can save the name in your Dictionary. A file name is spelled the way your screen shows it when you say its ending, such as “settings dot json”. In code editors, terminals and coding agent apps, names from your code are also written the way your screen shows them, such as “retryCount” when you say “retry count”. All of this needs AI polish to be on. It never sends what it reads to us, and it deletes the rest after each dictation. It takes no pictures of your screen."
    ),
    "skippedAppsTitle": (Copy.skippedAppsTitle, "Apps to skip"),
    "skippedAppsLine": (
      Copy.skippedAppsLine, "Password boxes and password apps are always skipped."
    ),
    "skippedAppsAdd": (Copy.skippedAppsAdd, "Add app"),
    "skippedAppsPanel": (Copy.skippedAppsPanel, "Choose an app to skip"),
    "skippedAppsRemove": (Copy.skippedAppsRemove, "Remove"),
    "autoCopyLocked": (Copy.autoCopyLocked, "Always on while automatic paste is off."),
    "keepOutOfHistoryLocked": (
      Copy.keepOutOfHistoryLocked, "Turn on Restore clipboard after paste first."
    ),
    "quickAddTitle": (Copy.quickAddTitle, "Read selections through the clipboard"),
    "quickAddShort": (Copy.quickAddShort, "Reads hidden selections and restores your clipboard."),
    "quickAddHelp": (
      Copy.quickAddHelp,
      "Some apps will not tell other apps what you have highlighted. In those, adding a word from your selection briefly copies it and then puts your clipboard back."
    ),
    "clipboardHeading": (Copy.clipboardHeading, "Clipboard"),
    "quickAddHeading": (Copy.quickAddHeading, "Quick Add"),
  ]

  @Test("every Clipboard string keeps its approved English")
  func approvedEnglish() {
    for (name, (resource, english)) in Self.expected {
      #expect(String(localized: resource) == english, "\(name)")
    }
  }

  @Test("each switch's short line fits under its title")
  func shortLinesFit() {
    for short in [
      Copy.autoCopyShort, Copy.restoreShort, Copy.keepOutOfHistoryShort,
      Copy.remoteDesktopPasteShort, Copy.smartInsertionShort, Copy.quickAddShort, Copy.screenAwarenessShort,
    ] {
      let line = String(localized: short)
      #expect(!line.isEmpty && line.count <= 60, "\(line) is \(line.count) characters")
    }
  }

  @Test("the test lists every Clipboard string, and the page shows every one")
  func everyStringIsCoveredAndUsed() throws {
    let copySource = try String(
      contentsOf: RepoRoot.url.appending(
        path: "Sources/EnviousWisprAppKit/Views/Settings/DictationSettingsCopy.swift"),
      encoding: .utf8)
    let declared = PillSettingsCopyTests.staticLets(inEnum: "Clipboard", source: copySource)
    #expect(declared.count >= 14, "parsed \(declared.count); the enum has moved")
    #expect(declared == Set(Self.expected.keys), "declared \(declared.sorted())")

    let page = CachedSwiftParser.parse(
      source: try String(
        contentsOf: RepoRoot.url.appending(path: ClipboardSettingsWiringTests.path), encoding: .utf8
      ))
    // #3482: the row titles and headings reach the page through the Settings Map.
    let map = CachedSwiftParser.parse(
      source: try String(
        contentsOf: RepoRoot.url.appending(
          path: "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift"),
        encoding: .utf8))
    let used = RecordingChimeCopyTests.members(
      of: ["Copy", "DictationSettingsCopy.Clipboard"], in: page)
      .union(RecordingChimeCopyTests.members(of: ["DictationSettingsCopy.Clipboard"], in: map))
    #expect(used.count > 0, "no Clipboard copy read from the page; the reader has stopped matching")
    let unused = declared.subtracting(used).sorted()
    #expect(unused.isEmpty, "declared but not shown on the page: \(unused)")
  }
}
