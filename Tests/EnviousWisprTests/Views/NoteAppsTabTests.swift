import AppKit
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5652: when these fail, the Note Apps tab says something else than what is set up, or a
/// sixth tab is squeezed or cut off in a small window.
@MainActor
@Suite("Note Apps tab (#5652)", .tags(.productOutcome))
struct NoteAppsTabTests {
  init() { _ = NSApplication.shared }

  private func setup(_ parts: NoteParts, isOn: Bool = true) -> NoteAppsSetup.AppSetup {
    .init(
      isOn: isOn, parts: parts,
      meetings: .obsidian(vaultPath: "/Users/x/Documents/Work", bookmark: nil, folder: "Meetings"))
  }

  @Test("an app that is off keeps the usual line")
  func off() {
    #expect(NoteAppsCopy.onLine(setup(NoteParts(), isOn: false)) == nil)
    #expect(String(localized: NoteAppsCopy.obsidianShort) == "Choose the vault for your notes.")
  }

  @Test(
    "an app that is on names the vault and each set of parts",
    arguments: [
      (true, true, false, "Work vault. Sends the summary and your notes."),
      (true, false, false, "Work vault. Sends the summary."),
      (false, true, false, "Work vault. Sends your notes."),
      (false, false, true, "Work vault. Sends the full transcript."),
      (true, false, true, "Work vault. Sends the summary and the full transcript."),
      (false, true, true, "Work vault. Sends your notes and the full transcript."),
      (true, true, true, "Work vault. Sends the summary, your notes and the full transcript."),
    ])
  func on(summary: Bool, ownNotes: Bool, transcript: Bool, line: String) {
    let parts = NoteParts(summary: summary, ownNotes: ownNotes, transcript: transcript)
    #expect(NoteAppsCopy.onLine(setup(parts)) == line)
  }

  @Test("a damaged file and a newer file each show one sentence, a good file none")
  func stateNotices() throws {
    #expect(NoteAppsCopy.stateNotice(.ready) == nil)
    let damaged = try #require(NoteAppsCopy.stateNotice(.needsSetupAgain))
    let newer = try #require(NoteAppsCopy.stateNotice(.readOnly))
    #expect(damaged.contains("Set up your apps again"))
    #expect(newer.contains("newer version"))
  }

  @Test("only Obsidian has a row in this build")
  func rows() {
    #expect(NoteAppsTab.apps == [.obsidian])
  }

  /// Drafts for the languages whose catalog entry comes with a later change.
  static let labels: [String: [String]] = [
    "en": ["General", "Transcription", "Summaries", "Call Apps", "Note Apps", "Permissions"],
    "de": [
      "Allgemein", "Transkription", "Zusammenfassungen", "Anruf-Apps", "Notiz-Apps",
      "Berechtigungen",
    ],
    "fr": [
      "Général", "Transcription", "Résumés", "Apps d’appel", "Apps de notes", "Autorisations",
    ],
  ]

  private final class Box { var frames: [MeetingsTab: CGRect] = [:] }

  private struct FramesKey: PreferenceKey {
    static let defaultValue: [MeetingsTab: CGRect] = [:]
    static func reduce(
      value: inout [MeetingsTab: CGRect], nextValue: () -> [MeetingsTab: CGRect]
    ) {
      value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
  }

  @Test("six tabs stay whole and apart in the 750 pt window", arguments: ["en", "de", "fr"])
  func tabStripFits(language: String) throws {
    let width: CGFloat = 468
    let words = try #require(Self.labels[language])
    let items = MeetingsTab.allCases.enumerated().map { index, tab in
      SettingsTabItem(
        id: tab, icon: tab.icon,
        label: language == "en" ? tab.label : LocalizedStringResource(stringLiteral: words[index]),
        map: tab.mapID)
    }
    try #require(items.count == words.count)
    let ideals = items.map { item in
      NSHostingView(rootView: SettingsTabButton(item: item, isSelected: false, action: {}))
        .fittingSize
    }
    let box = Box()
    let root = SettingsTabWrappingLayout {
      ForEach(items) { item in
        SettingsTabButton(item: item, isSelected: item.id == .noteApps, action: {})
          .background(
            GeometryReader { proxy in
              Color.clear.preference(
                key: FramesKey.self, value: [item.id: proxy.frame(in: .named("tabs"))])
            })
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(width: width)
    .coordinateSpace(name: "tabs")
    .onPreferenceChange(FramesKey.self) { value in
      MainActor.assumeIsolated { box.frames = value }
    }
    let host = NSHostingView(rootView: root)
    host.frame = CGRect(x: 0, y: 0, width: width, height: host.fittingSize.height)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    defer { window.contentView = nil }

    try #require(box.frames.count == MeetingsTab.allCases.count)
    for (index, tab) in MeetingsTab.allCases.enumerated() {
      let frame = try #require(box.frames[tab])
      #expect(frame.width >= ideals[index].width - 0.5, "\(language) \(tab) squeezed: \(frame)")
      #expect(frame.minX >= -0.5 && frame.maxX <= width + 0.5, "\(language) \(tab) cut: \(frame)")
      for other in MeetingsTab.allCases.dropFirst(index + 1) {
        let overlap = frame.intersection(try #require(box.frames[other]))
        #expect(overlap.isNull || overlap.width < 0.5 || overlap.height < 0.5, "\(tab) \(other)")
      }
    }
    let rows = Set(box.frames.values.map { Int($0.minY.rounded()) })
    #expect(rows.count <= 3, "\(language): \(rows.count) rows")
    print("NOTE-TABS \(language) width=\(width) rows=\(rows.count) frames=\(box.frames)")
  }
}
