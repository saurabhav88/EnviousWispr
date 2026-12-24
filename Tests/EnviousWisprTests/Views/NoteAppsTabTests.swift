import AppKit
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprNoteApps

/// #5652: when these fail, the Note Apps tab says something else than what is set up, or a
/// sixth tab is squeezed or cut off in a small window.
@MainActor
@Suite("Note Apps tab (#5652)", .tags(.productOutcome))
struct NoteAppsTabTests {
  init() { _ = NSApplication.shared }

  private static let vault = NotePlace.obsidian(
    vaultPath: "/Users/x/Documents/Work", bookmark: nil, folder: "Meetings")
  private static let folder = NotePlace.appleNotes(
    accountID: "a", folderID: "f", name: "Meetings", account: "iCloud")
  private static let page = NotePlace.notion(pageID: "p", name: "Meetings")

  @Test("an app that is off, or that sends nothing, keeps the usual line")
  func off() {
    for place in [Self.vault, Self.page, Self.folder] {
      #expect(NoteAppsCopy.onLine(.init(isOn: false, parts: NoteParts(), meetings: place)) == nil)
      let nothing = NoteParts(summary: false, ownNotes: false, transcript: false)
      #expect(NoteAppsCopy.onLine(.init(isOn: true, parts: nothing, meetings: place)) == nil)
    }
    #expect(String(localized: NoteAppsCopy.obsidianShort) == "Choose the vault for your notes.")
    #expect(String(localized: NoteAppsCopy.notionShort) == "Sign in with your Notion account.")
    #expect(String(localized: NoteAppsCopy.appleNotesShort) == "Your Mac asks for permission once.")
  }

  @Test(
    "an app that is on names the vault, the page or the folder, and each set of parts",
    arguments: [
      (true, true, false, "Sends the summary and your notes."),
      (true, false, false, "Sends the summary."),
      (false, true, false, "Sends your notes."),
      (false, false, true, "Sends the full transcript."),
      (true, false, true, "Sends the summary and the full transcript."),
      (false, true, true, "Sends your notes and the full transcript."),
      (true, true, true, "Sends the summary, your notes and the full transcript."),
    ])
  func on(summary: Bool, ownNotes: Bool, transcript: Bool, line: String) {
    let parts = NoteParts(summary: summary, ownNotes: ownNotes, transcript: transcript)
    #expect(
      NoteAppsCopy.onLine(.init(isOn: true, parts: parts, meetings: Self.vault))
        == "Work vault. \(line)")
    #expect(
      NoteAppsCopy.onLine(.init(isOn: true, parts: parts, meetings: Self.page))
        == "Meetings page. \(line)")
    #expect(
      NoteAppsCopy.onLine(.init(isOn: true, parts: parts, meetings: Self.folder))
        == "Meetings folder. \(line)")
  }

  private static let signedInAt = Date(timeIntervalSince1970: 1_790_000_000)
  private static let acme = NotionWorkspace(id: "w", name: "Acme")

  private func notionRow(
    isOn: Bool = true, _ status: NotionSessionStatus?, now: Date = Self.signedInAt,
    locale: String = "en_GB"
  ) throws -> NotionRowState {
    NotionRowState(
      app: .init(isOn: isOn, parts: NoteParts(), meetings: Self.page), status: status, now: now,
      locale: Locale(identifier: locale), timeZone: try #require(TimeZone(identifier: "GMT")))
  }

  @Test("Notion without a sign-in that works offers Sign in, and does not say that it sends")
  func notionSignInIsOver() throws {
    for status in [NotionSessionStatus.ended(Self.acme), .signedOut] {
      let row = try notionRow(status)
      #expect(row.line == "Sign in to Notion again to send notes.")
      #expect(row.hasSignIn)
      #expect(row.showsOn == false)
    }
    let unreadable = try notionRow(.unreadable)
    #expect(unreadable.line == "We cannot read your Notion sign-in right now.")
    #expect(unreadable.showsOn)
    #expect(unreadable.hasSignIn == false)
  }

  @Test("the Notion sign-in is asked for again in its last 14 days, with its last day")
  func notionSignInEndsSoon() throws {
    // 180 days after 21 September 2026.
    let end = Self.signedInAt.addingTimeInterval(180 * 86_400)
    let status = NotionSessionStatus.signedIn(Self.acme, since: Self.signedInAt)
    let early = try notionRow(status, now: end.addingTimeInterval(-15 * 86_400))
    #expect(early.line == "Meetings page. Sends the summary and your notes.")
    #expect(early.showsOn)
    #expect(early.hasSignIn == false)

    let soon = end.addingTimeInterval(-14 * 86_400)
    let row = try notionRow(status, now: soon)
    #expect(row.line == "Sign in again by 20 March.")
    #expect(row.showsOn)
    #expect(row.hasSignIn)
    #expect(try notionRow(status, now: soon, locale: "en_US").line == "Sign in again by March 20.")
  }

  @Test("Notion that is off, or whose sign-in is not read yet, asks for no sign-in")
  func notionAsksForNothing() throws {
    let off = try notionRow(isOn: false, .ended(Self.acme))
    #expect(off.line == nil)
    #expect(off.hasSignIn == false)
    let unknown = try notionRow(nil)
    #expect(unknown.line == "Meetings page. Sends the summary and your notes.")
    #expect(unknown.hasSignIn == false)
  }

  @Test("a damaged file and a newer file each show one sentence, a good file none")
  func stateNotices() throws {
    #expect(NoteAppsCopy.stateNotice(.ready) == nil)
    let damaged = try #require(NoteAppsCopy.stateNotice(.needsSetupAgain))
    let newer = try #require(NoteAppsCopy.stateNotice(.readOnly))
    #expect(damaged.contains("Set up your apps again"))
    #expect(newer.contains("newer version"))
  }

  @Test("Notion has its row between Obsidian and Apple Notes")
  func rows() {
    #expect(NoteAppsTab.apps == [.obsidian, .notion, .appleNotes])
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
  }
}
