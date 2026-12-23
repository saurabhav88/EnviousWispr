import AppKit
import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5414: the speech model table every screen that picks a model shows (Dictation Settings and
/// its Remove a model, Transcribe a File, EnviousMeet), founder's pictures 2026-12-17.
///
/// When these fail, a row offers the wrong control or a press does the wrong step, VoiceOver
/// reads a row wrongly, a screen shows Accuracy again, a column's best value is marked on the
/// wrong row, or a column is cut off or squeezed at the narrowest window.
@MainActor
@Suite("Speech model table view (#5414)", .tags(.productOutcome))
struct SpeechModelPickTableTests {
  typealias Choice = SpeechModelChoice
  typealias Install = SpeechModelChoice.Install
  typealias Layout = SpeechModelChoice.Layout

  /// The narrowest real window is 750 points; its card is the 508 point page minus two margins.
  static let narrowest: CGFloat = 508 - 2 * SettingsLayout.contentH

  @Test(
    "each install: its radio or download mark, its right-hand control and what a row press does")
  func rowsByInstall() {
    let choose: [(Install, Choice.Lead, Choice.Right, Choice.Action?)] = [
      (.ready, .radio(selected: false), .nothing, .use),
      (.inUse, .radio(selected: true), .nothing, nil),
      (.notDownloaded, .download, .button(.download), .download),
      (.downloading(percent: 42), .radio(selected: false), .progress(percent: 42), nil),
      (.paused(percent: 30), .download, .button(.resume), .resume),
      (.failed(.noInternet, saved: 30), .download, .button(.resume), .resume),
      (.failed(.connectionLost, saved: 47), .download, .button(.resume), .resume),
      (.failed(.noInternet, saved: nil), .download, .button(.tryAgain), .tryAgain),
      (.failed(.needsSpace(bytes: 1), saved: nil), .download, .button(.tryAgain), .tryAgain),
      (.failed(.enoughSpaceNow, saved: 0), .download, .button(.tryAgain), .tryAgain),
      // 2.6.3's "Speech model couldn't load.": on this Mac, so a radio, and Try Again.
      (.failed(.couldNotLoad, saved: nil), .radio(selected: false), .button(.tryAgain), .tryAgain),
    ]
    for (install, lead, right, press) in choose {
      #expect(Choice.lead(for: install, mode: .choose) == lead, "\(install)")
      #expect(Choice.right(for: install, mode: .choose) == right, "\(install)")
      #expect(Choice.rowAction(for: install, mode: .choose) == press, "\(install)")
    }
    // Remove a model: no radio; a red Remove on every row with something on this Mac.
    let remove: [(Install, Choice.Right)] = [
      (.ready, .button(.remove)),
      (.inUse, .button(.remove)),
      (.notDownloaded, .nothing),
      (.downloading(percent: 34), .nothing),
      (.paused(percent: 34), .button(.remove)),
      (.paused(percent: 0), .nothing),
      (.failed(.connectionLost, saved: 47), .button(.remove)),
      (.failed(.noInternet, saved: nil), .nothing),
      (.failed(.couldNotLoad, saved: nil), .button(.remove)),
    ]
    for (install, right) in remove {
      #expect(Choice.lead(for: install, mode: .remove) == .none, "\(install)")
      #expect(Choice.right(for: install, mode: .remove) == right, "\(install)")
      let press: Choice.Action? = right == .nothing ? nil : .remove
      #expect(Choice.rowAction(for: install, mode: .remove) == press, "\(install)")
    }
    let words = Choice.Action.allCases.map { String(localized: $0.title) }
    #expect(
      words == [
        "Use", "Download & use", "Pause", "Resume", "Try Again", "Remove", "Remove leftover files",
      ])
  }

  /// 2.6.3's "Remove leftover files" (#4578): files a stopped removal or download left on this
  /// Mac. Only Remove a model offers it, only where nothing else is offered, never mid-download.
  @Test("leftover files: Remove leftover files in Remove a model, nothing anywhere else")
  func leftoverRows() {
    let remove: [(Install, Choice.Right)] = [
      (.notDownloaded, .button(.removeLeftovers)),
      (.failed(.noInternet, saved: nil), .button(.removeLeftovers)),
      (.paused(percent: 0), .button(.removeLeftovers)),
      // Something to remove already: its own Remove deletes the leftovers with it.
      (.paused(percent: 30), .button(.remove)),
      (.ready, .button(.remove)),
      (.downloading(percent: 34), .nothing),
    ]
    for (install, right) in remove {
      #expect(Choice.right(for: install, mode: .remove, leftovers: true) == right, "\(install)")
      let press: Choice.Action? = if case .button(let a) = right { a } else { nil }
      #expect(Choice.rowAction(for: install, mode: .remove, leftovers: true) == press)
    }
    #expect(Choice.right(for: .notDownloaded, mode: .remove, leftovers: false) == .nothing)
    #expect(Choice.right(for: .notDownloaded, mode: .choose, leftovers: true) == .button(.download))
    let rows = SpeechModelTable.rows()
    let cells = SpeechModelTable.cells(
      rows, time: .wait(languageSet: false), timed: Set(rows.map(\.model)))
    let whisper = Choice.Item(
      row: SpeechModelTable.row(for: .whisper), install: .notDownloaded,
      cells: cells[.whisper] ?? [:], leftovers: true)
    #expect(Choice.needsRight([whisper], mode: .remove))
    #expect(
      Choice.accessibilityValue(for: whisper, mode: .remove, time: .wait(languageSet: false))
        == "Not downloaded, Size, 886 MB, Remove leftover files")
    var performed: [String] = []
    let actions = Choice.Actions(
      use: { _ in }, download: { _ in }, pause: { _ in }, resume: { _ in }, tryAgain: { _ in },
      remove: { performed.append("remove \($0)") },
      removeLeftovers: { performed.append("leftovers \($0)") })
    actions.perform(.removeLeftovers, on: .whisper)
    #expect(performed == ["leftovers whisper"])
  }

  @Test("the line under the name: a warning or a stopped download, else the strength")
  func statusLines() {
    let large = SpeechModelTable.row(for: .cohereLarge)
    func line(_ install: Install, _ warning: Choice.Warning? = nil, _ mode: Choice.Mode = .choose)
      -> String?
    {
      Choice.status(for: Choice.Item(row: large, install: install, warning: warning), mode: mode)?
        .text
    }
    #expect(line(.notDownloaded) == nil)
    // A download in progress says so at the right; its line keeps the strength.
    #expect(line(.downloading(percent: 34)) == nil)
    #expect(line(.paused(percent: 34)) == "Paused at 34%")
    #expect(
      line(.paused(percent: 34), .doesNotKnow(languageName: "Hindi")) == "Does not know Hindi")
    #expect(line(.ready, .doesNotKnow(languageName: "Hindi")) == "Does not know Hindi")
    #expect(line(.ready, .slowOnThisMac) == "Slower on this Mac")
    #expect(line(.failed(.noInternet, saved: nil)) == "No internet connection.")
    #expect(line(.failed(.noInternet, saved: 12)) == "No internet connection. 12% is saved.")
    #expect(line(.failed(.connectionLost, saved: 47)) == "Connection lost. 47% is saved.")
    #expect(
      line(.failed(.needsSpace(bytes: 400_000_000), saved: nil)) == "Needs 400 MB more space.")
    #expect(line(.failed(.enoughSpaceNow, saved: nil)) == "There is enough space now.")
    #expect(line(.failed(.couldNotLoad, saved: nil)) == "Speech model couldn't load.")
    #expect(
      line(.failed(.couldNotLoad, saved: nil), nil, .remove) == "Speech model couldn't load.",
      "its files are on this Mac: never Not downloaded")
    #expect(line(.inUse, nil, .remove) == "In use")
    #expect(line(.notDownloaded, nil, .remove) == "Not downloaded")
    #expect(line(.downloading(percent: 34), nil, .remove) == "Downloading 34%")
    #expect(Choice.columns(.choose) == [.time, .languages, .size])
    #expect(Choice.columns(.remove) == [.size])
  }

  /// Each row reads its name (the label), then its line, its values with their headings, its
  /// state and what a press does.
  @Test("VoiceOver on each screen: line, values, state, then what a press does")
  func voiceOverPerScreen() {
    let dictation = SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(), selected: .cohereSmall,
      installs: [
        .parakeet: .ready, .cohereSmall: .ready, .cohereLarge: .downloading(percent: 42),
      ])
    let items = SpeechModelPage.items(dictation, mode: .choose)
    func value(_ index: Int, closes: Bool = true) -> String {
      Choice.accessibilityValue(
        for: items[index], mode: .choose, time: SpeechModelPage.time(dictation),
        closesOnPress: closes)
    }
    #expect(value(0) == "Fastest, Wait time, 0.2 s, Languages, 25, Size, 632 MB, Use")
    #expect(
      value(1) == "Most accurate, Wait time, 0.5 s, Languages, 14, Size, 1.4 GB, Downloading 42%")
    #expect(value(2) == "Smallest, Wait time, 0.3 s, Languages, 14, Size, 386 MB, In use, Close")
    #expect(
      value(2, closes: false) == "Smallest, Wait time, 0.3 s, Languages, 14, Size, 386 MB, In use")
    // Automatic dictation language: Whisper's wait includes working out the language.
    #expect(
      value(3)
        == "Most languages, Wait time, 2.7 s, Languages, 99+, Size, 886 MB, Not downloaded, Download & use"
    )

    let file = TranscribeFileModelStep.Facts(
      rows: SpeechModelTable.rows(), choice: FileSpeechChoice(model: .whisper, language: .auto),
      dictationModel: .parakeet, installs: [.parakeet: .ready, .whisper: .ready],
      audioSeconds: 600)
    let fileItems = TranscribeFileModelStep.items(file)
    #expect(
      Choice.accessibilityValue(
        for: fileItems[3], mode: .choose, time: TranscribeFileModelStep.time(file))
        == "Most languages, Processing time, 12 s, Languages, 99+, Download size, 886 MB, Selected")

    var meeting = dictation
    meeting.place = .meetings
    let meetingItems = SpeechModelPage.items(meeting, mode: .choose)
    #expect(
      Choice.accessibilityValue(for: meetingItems[0], mode: .choose, time: .meeting)
        == "Fastest, Time, 9 s, Languages, 25, Size, 632 MB, Use")

    let removing = SpeechModelPage.items(dictation, mode: .remove)
    #expect(
      Choice.accessibilityValue(for: removing[2], mode: .remove, time: .wait(languageSet: false))
        == "In use, Size, 386 MB, Remove")
    #expect(
      Choice.accessibilityValue(for: removing[3], mode: .remove, time: .wait(languageSet: false))
        == "Not downloaded, Size, 886 MB")
  }

  /// Founder 2026-12-17: no Accuracy column and no percentage on any screen that picks a model.
  @Test("no screen that picks a model shows or reads accuracy")
  func noAccuracyAnywhere() throws {
    let files = [
      "Sources/EnviousWisprAppKit/Views/Settings/SpeechModelChoice.swift",
      "Sources/EnviousWisprAppKit/Views/Settings/SpeechModelPickTable.swift",
      "Sources/EnviousWisprAppKit/Views/Settings/SpeechModelTable.swift",
      "Sources/EnviousWisprAppKit/Views/Settings/SpeechModelCard.swift",
      "Sources/EnviousWisprAppKit/Views/Settings/SpeechModelPage.swift",
      "Sources/EnviousWisprAppKit/Views/Settings/TranscribeFileModelStep.swift",
      "Sources/EnviousWisprAppKit/Views/Settings/MeetingModelsTab.swift",
      "Sources/EnviousWisprAppKit/Views/Onboarding/SetupSpeech.swift",
      "Sources/EnviousWisprAppKit/Views/Onboarding/SetupSpeechScreen.swift",
    ]
    // Any string literal that speaks of accuracy, except the strength "Most accurate" and
    // Setup's pitch "The most accurate way to dictate…".
    let literal = try NSRegularExpression(
      pattern: #""[^"\n]*accura[^"\n]*""#, options: .caseInsensitive)
    for path in files {
      let text = try String(contentsOf: RepoRoot.sourceURL(path), encoding: .utf8)
      let hits = literal.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
        String(text[Range($0.range, in: text)!])
      }.filter { !$0.contains("Most accurate") && !$0.contains("most accurate way") }
      #expect(hits.isEmpty, "\(path): \(hits)")
    }
    // What every screen's rows read, in every state: no accuracy and no percentage beyond a
    // download's progress.
    let installs: [Install] = [.ready, .inUse, .notDownloaded, .downloading(percent: 5)]
    for time in [
      SpeechModelTable.TimeColumn.wait(languageSet: false), .file(audioSeconds: 90), .meeting,
    ] {
      let rows = SpeechModelTable.rows()
      let cells = SpeechModelTable.cells(rows, time: time, timed: Set(rows.map(\.model)))
      for row in rows {
        for install in installs {
          let item = Choice.Item(row: row, install: install, cells: cells[row.model] ?? [:])
          let read = Choice.accessibilityValue(for: item, mode: .choose, time: time)
          #expect(!read.localizedCaseInsensitiveContains("accura") || row.model == .cohereLarge)
          #expect(!read.contains("%") || install == .downloading(percent: 5), "\(read)")
          #expect(!read.contains("Accuracy"), "\(read)")
        }
      }
    }
  }

  @Test("the columns spread evenly at every width and fill the row exactly")
  func columnsSpread() {
    let inner = { (width: CGFloat) in width - 2 * SettingsLayout.rowPaddingH }
    for width in stride(from: Self.narrowest, through: 2_000, by: 10) {
      for needsRight in [false, true] {
        let c = Layout.columns(forListWidth: width, needsRight: needsRight)
        let used =
          c.lead + c.name + Layout.gap + 3 * c.value + (c.right > 0 ? c.right + Layout.gap : 0)
        #expect(used <= inner(width) && used > inner(width) - 4, "\(width) \(needsRight)")
        // The icon shows at every real window width, the narrowest included.
        #expect(c.showsIcon, "\(width)")
        #expect(c.rightBelow == (needsRight && width < 681), "\(width) \(needsRight)")
        #expect(c.right == (needsRight && width >= 681 ? Layout.rightWidth : 0))
        #expect(
          c.name <= Layout.maximumName && c.name >= 120 && c.value >= 72,
          "\(width): \(c.name) / \(c.value)")
      }
    }
  }

  /// Transcribe a File's bars take only the room the numbers do not need, so the row still fits
  /// exactly; a narrow list has none and keeps the plain columns.
  @Test("time bars show only where they fit, and compare the models by their real times")
  func timeBarsByRoom() throws {
    for width in stride(from: Self.narrowest, through: 2_000, by: 10) {
      for needsRight in [false, true] {
        let plain = Layout.columns(forListWidth: width, needsRight: needsRight)
        let c = Layout.columns(forListWidth: width, needsRight: needsRight, timeBars: true)
        guard c.timeBar > 0 else {
          #expect(c == plain, "\(width)")
          continue
        }
        #expect(c.timeBar >= Layout.minimumTimeBar && c.value >= Layout.minimumValue)
        #expect(3 * c.value + c.timeBar == 3 * plain.value, "\(width) \(needsRight)")
      }
    }
    #expect(
      Layout.columns(forListWidth: Self.narrowest, needsRight: false, timeBars: true).timeBar == 0)
    #expect(Layout.columns(forListWidth: 1_140, needsRight: true, timeBars: true).timeBar > 0)

    let time = SpeechModelTable.TimeColumn.file(audioSeconds: 3_600)
    let rows = SpeechModelTable.rows()
    let known: Set<SpeechModelID> = [.parakeet, .cohereLarge, .whisper]
    let cells = SpeechModelTable.cells(rows, time: time, timed: known)
    let shares = Layout.barShares(
      rows.map { Choice.Item(row: $0, install: .ready, cells: cells[$0.model] ?? [:]) }, time: time)
    // A model that does not know the language has no time, so no bar.
    #expect(Set(shares.keys) == known)
    let fast = try #require(shares[.parakeet])
    let slow = try #require(shares[.whisper])
    #expect(slow < 1 && fast > 0)
    #expect(abs(slow / fast - 404 / 48.5) < 0.001, "the bars must compare as the times do")
  }

  /// The icon and the button under the row are decided apart: a window about two thirds of the
  /// screen wide (about 1,000 points, a 710 point card) keeps both icon and button beside the
  /// values; the button goes under the row first, the icon only when it cannot fit at all.
  @Test("icons stay whenever they fit; the button goes under the row on its own")
  func iconAndButtonByRoom() {
    let twoThirds = Layout.columns(forListWidth: 710, needsRight: true)
    #expect(twoThirds.showsIcon && !twoThirds.rightBelow && twoThirds.right == Layout.rightWidth)
    #expect(twoThirds.name == 142 && twoThirds.value == 78)
    let lastBeside = Layout.columns(forListWidth: 681, needsRight: true)
    #expect(lastBeside.showsIcon && !lastBeside.rightBelow)
    #expect(lastBeside.name == 131 && lastBeside.value == 72)
    let firstBelow = Layout.columns(forListWidth: 680, needsRight: true)
    #expect(firstBelow.showsIcon && firstBelow.rightBelow && firstBelow.right == 0)
    let narrowest = Layout.columns(forListWidth: Self.narrowest, needsRight: false)
    #expect(
      narrowest
        == .init(showsIcon: true, lead: 72, name: 132, value: 72, right: 0, rightBelow: false))
    let tooNarrow = Layout.columns(forListWidth: 400, needsRight: true)
    #expect(!tooNarrow.showsIcon && tooNarrow.rightBelow && tooNarrow.lead == 34)
  }

  /// Every heading word and every value of every screen, in English, German, Spanish and French,
  /// fits its column at the narrowest window: headings may take two lines, never cut a word.
  @Test("nothing is cut at the narrowest window, in English, German, Spanish and French")
  func narrowestFits() throws {
    let c = Layout.columns(forListWidth: Self.narrowest, needsRight: true)
    let catalog = try Self.catalog()
    func width(_ text: String, _ font: NSFont) -> CGFloat {
      (text as NSString).size(withAttributes: [.font: font]).width
    }
    func translated(_ key: String, _ language: String) -> String {
      language == "en" ? key : catalog[key]?[language] ?? "MISSING \(key)"
    }
    let helper = NSFont.systemFont(ofSize: 14)
    let value = NSFont.systemFont(ofSize: 14, weight: .semibold)
    let label = NSFont.systemFont(ofSize: 14, weight: .semibold)
    let languages = ["en", "de", "es", "fr"]
    #expect(c.timeBar == 0, "the narrowest window has no bars, so it shows the narrow headings")
    // What each screen really shows there. A heading with its own key has its English in the
    // catalog too.
    let headings = [
      SpeechModelTable.TimeColumn.wait(languageSet: false), .file(audioSeconds: 60), .meeting,
    ].flatMap { time in
      SpeechModelTable.Column.allCases.map {
        SpeechModelTable.heading($0, time: time, narrow: true).key
      }
    }
    for key in Set(headings).union(["Model"]) {
      for language in languages {
        let text = catalog[key]?[language] ?? translated(key, language)
        #expect(!text.hasPrefix("MISSING"), "\(language) \(key)")
        for word in Self.unbreakable(text, language) {
          let room = key == "Model" ? c.name : c.value
          #expect(width(word, helper) <= room, "\(language) \(key): \(word)")
        }
      }
    }
    #expect(c.showsIcon && c.rightBelow)
    let rows = SpeechModelTable.rows()
    let all = Set(rows.map(\.model))
    var values: [String] = []
    for time in [
      SpeechModelTable.TimeColumn.wait(languageSet: false), .file(audioSeconds: 3 * 3600),
      .meeting,
    ] {
      let cells = SpeechModelTable.cells(rows, time: time, timed: all)
      values += cells.values.flatMap { $0.values.map(\.text) }
    }
    for text in Set(values) {
      #expect(width(text, value) <= c.value, "\(text)")
    }
    for row in rows {
      #expect(width(row.name, label) <= c.name, "\(row.name)")
      // The line under the name may wrap, never cut a word.
      let key = row.strength.key
      for language in languages {
        for word in translated(key, language).split(separator: " ") {
          #expect(width(String(word), helper) <= c.name, "\(language) \(key): \(word)")
        }
      }
    }
  }

  @Test("the open table fits the narrowest page on every screen, in every row state")
  func cardFits() {
    _ = NSApplication.shared
    func fits<V: View>(_ view: V, _ name: String) {
      let size = NSHostingController(rootView: view).sizeThatFits(
        in: CGSize(width: Self.narrowest, height: .greatestFiniteMagnitude))
      #expect(size.width <= Self.narrowest + 0.5, "\(name) \(size)")
      #expect(size.height > 200 && size.height < 1_200, "\(name) \(size)")
    }
    var facts = SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(), selected: .cohereLarge,
      installs: [
        .parakeet: .downloading(percent: 7), .cohereLarge: .ready,
        .cohereSmall: .failed(.needsSpace(bytes: 400_000_000), saved: nil),
        .whisper: .paused(percent: 30),
      ], language: "de", languageName: "German", suggestsSmall: true)
    for place in [SpeechModelPage.Place.dictation, .meetings] {
      facts.place = place
      for mode in [Choice.Mode.choose, .remove] {
        fits(
          SpeechModelCard(
            facts: facts, shown: .open(mode), open: {}, close: {}, enterRemove: {},
            press: { _, _ in }), "\(place) \(mode)")
      }
    }
    let file = TranscribeFileModelStep.Facts(
      rows: SpeechModelTable.rows(), choice: FileSpeechChoice(model: .whisper, language: .auto),
      dictationModel: .parakeet,
      installs: [.parakeet: .downloading(percent: 7), .whisper: .ready], audioSeconds: 600)
    fits(
      SpeechModelPickTable(
        items: TranscribeFileModelStep.items(file),
        actions: .init(
          use: { _ in }, download: { _ in }, pause: { _ in }, resume: { _ in },
          tryAgain: { _ in }, remove: { _ in }),
        time: TranscribeFileModelStep.time(file)), "file")
  }

  @Test(
    "the closed card opens the list from a click anywhere on it, once from Change, and its note keeps its own button"
  )
  func closedCardClicks() async throws {
    _ = NSApplication.shared
    let width = Self.narrowest
    let inUse = SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(), selected: .cohereSmall, installs: [.cohereSmall: .ready])
    var none = inUse
    none.installs = [:]
    var meetings = inUse
    meetings.place = .meetings
    for (name, facts, hasNote) in [
      ("in use", inUse, false), ("no model", none, false), ("meetings with note", meetings, true),
    ] {
      // The header row's middle, read from the same card without a note: its only row.
      let header = Self.hostedCard(facts, note: nil, open: {}).fittingSize.height / 2
      for (spot, point) in [
        ("title", CGPoint(x: 80, y: header)), ("Change", CGPoint(x: width - 30, y: header)),
        ("bottom edge", CGPoint(x: width / 2, y: header * 2 - 3)),
      ] {
        var opens = 0
        try await Self.click(at: point, width: width, Self.hostedCard(facts, note: nil) { opens += 1 })
        #expect(opens == 1, "\(name), \(spot): \(opens) opens")
      }
      guard hasNote else { continue }
      var opens = 0
      var notes = 0
      let card = Self.hostedCard(facts, note: { notes += 1 }) { opens += 1 }
      let height = card.fittingSize.height
      // The note's button: the card's last row, at its leading edge.
      try await Self.click(at: CGPoint(x: 40, y: height - 22), width: width, card)
      #expect(notes == 1 && opens == 0, "\(name), note button: \(notes) notes, \(opens) opens")
      // With the note showing, the rest of the card still opens the list.
      try await Self.click(
        at: CGPoint(x: 80, y: header), width: width,
        Self.hostedCard(facts, note: { notes += 1 }) { opens += 1 })
      #expect(notes == 1 && opens == 1, "\(name), title with note: \(notes) notes, \(opens) opens")
    }
    // Open, a click on the list's title neither opens again nor closes: only Close closes.
    var presses = 0
    let open = Self.hostedCard(inUse, shown: .open(.choose), note: nil) { presses += 1 }
    try await Self.click(at: CGPoint(x: 60, y: 24), width: width, open)
    #expect(presses == 0, "open list, title: \(presses) presses")
  }

  // MARK: - #5509: the language list beside each count

  @Test("each model's list is its count's own authority: 25, 14, 14 and Whisper's whole catalog")
  func languageListMembership() {
    let catalog = Set(LanguageCatalog.all.map(\.code))
    #expect(catalog.count == 100 && catalog == LanguageTypes.whisperSupportedLanguages)
    let rows = SpeechModelTable.rows()
    let lists = rows.map { $0.languageEntries.map(\.code) }
    #expect(lists.map(\.count) == [25, 14, 14, 100])
    for (row, codes) in zip(rows, lists) {
      #expect(Set(codes) == (row.languageCodes ?? catalog) && Set(codes).count == codes.count)
      let text = row.languageCodes == nil ? "99+" : "\(codes.count)"
      #expect(SpeechModelTable.languagesText(row) == text)
    }
    #expect(!lists[0].contains("bs") && lists[3].filter { $0 == "en" }.count == 1)
  }

  /// The count and its ? are one button that only opens the list. On Whisper's row (the widest
  /// count) a click on the count, on the gap between them and on the ? runs no row step, while the
  /// row's name and a click just beside the button still use the downloaded model.
  @Test("the language button runs no row step; the row around it still does")
  func languageButtonOnlyOpensTheList() async throws {
    _ = NSApplication.shared
    var steps: [String] = []
    let actions = Choice.Actions(
      use: { steps.append("use \($0)") }, download: { steps.append("download \($0)") },
      pause: { _ in }, resume: { _ in }, tryAgain: { _ in },
      remove: { steps.append("remove \($0)") }, selectInUse: { steps.append("in use") })
    let rows = SpeechModelTable.rows()
    let time = SpeechModelTable.TimeColumn.wait(languageSet: false)
    let cells = SpeechModelTable.cells(rows, time: time, timed: Set(rows.map(\.model)))
    let whisper = SpeechModelTable.row(for: .whisper)
    func host(_ mode: Choice.Mode, rows shown: [SpeechModelTable.Row]) -> NSHostingView<AnyView> {
      let items = shown.map {
        Choice.Item(row: $0, install: .ready, cells: cells[$0.model] ?? [:])
      }
      let table = SpeechModelPickTable(items: items, mode: mode, actions: actions, time: time)
      let view = NSHostingView(rootView: AnyView(table.frame(width: Self.narrowest)))
      view.frame.size = view.fittingSize
      return view
    }
    // The row's middle: Remove a model has no note under the rows, so its table with no rows is
    // the header alone; the Choose table's height grows by exactly one row when one is added.
    let header = host(.remove, rows: []).frame.height
    let rowHeight =
      host(.choose, rows: [whisper]).frame.height - host(.choose, rows: []).frame.height
    let middle = header + rowHeight / 2
    let c = Layout.columns(forListWidth: Self.narrowest, needsRight: false)
    let centre = SettingsLayout.rowPaddingH + c.lead + c.name + Layout.gap + c.value * 1.5
    let countWidth = ("99+" as NSString).size(
      withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold)]).width
    let left = centre - (countWidth + DesignSpacing.sm + 18) / 2
    let spots: [(String, CGFloat, [String])] = [
      ("count", left + 6, []), ("gap", left + countWidth + DesignSpacing.sm / 2, []),
      ("mark", centre + 14, []),
      ("name", SettingsLayout.rowPaddingH + c.lead + 20, ["use whisper"]),
      ("beside", centre + 40, ["use whisper"]),
    ]
    for (spot, x, expected) in spots {
      steps = []
      try await Self.click(
        at: CGPoint(x: x, y: middle), width: Self.narrowest, host(.choose, rows: [whisper]))
      #expect(steps == expected, "\(spot) at x \(x): \(steps)")
    }
    // Remove a model has no language button: the same spot acts on the row.
    steps = []
    try await Self.click(
      at: CGPoint(x: centre, y: middle), width: Self.narrowest, host(.remove, rows: [whisper]))
    #expect(steps == ["remove whisper"], "remove mode: \(steps)")
  }

  /// "99+" at its heaviest, a space and the ? fit the narrowest value column.
  @Test("the count and its ? fit the narrowest value column")
  func languageButtonFits() {
    let widest = ("99+" as NSString).size(
      withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold)]).width
    #expect(widest + DesignSpacing.sm + 20 <= Layout.minimumValue, "\(widest)")
  }

  static func hostedCard(
    _ facts: SpeechModelPage.Facts, shown: SpeechModelCard.Shown = .closed, note: (() -> Void)?,
    open: @escaping () -> Void
  ) -> NSHostingView<AnyView> {
    // `open` counts every press that would open or close the list.
    let card = SpeechModelCard(
      facts: facts, shown: shown, open: open, close: open, enterRemove: {},
      press: { _, _ in },
      note: note.map {
        SpeechModelCard.Note(
          text: "Dictation uses Parakeet.", button: "Open General", action: $0)
      })
    let host = NSHostingView(rootView: AnyView(card.frame(width: narrowest)))
    host.frame.size = host.fittingSize
    return host
  }

  /// A click at `point` (top-left origin) through the window's own event dispatch, the path a
  /// person's click takes. The window sits far off screen so nothing shows.
  static func click(at point: CGPoint, width: CGFloat, _ host: NSHostingView<AnyView>) async throws {
    let window = NSWindow(
      contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: host.fittingSize.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless()
    defer {
      window.orderOut(nil)
      window.contentView = nil
    }
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: type, location: location, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
      window.sendEvent(event)
    }
    // A press's action may run on the next main-queue turn; drain it before counting.
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    await SettingsArrivalFocusTests.afterQueuedMainWork()
  }

  /// What stays on one line. Spanish and French text keeps a short word ("de", "la") with the
  /// word after it, so "Tiempo de proceso" needs the room of "de proceso".
  static func unbreakable(_ text: String, _ language: String) -> [String] {
    var parts: [String] = []
    var held = ""
    for word in text.split(separator: " ").map(String.init) {
      if ["es", "fr"].contains(language), word.count <= 2 {
        held += word + " "
      } else {
        parts.append(held + word)
        held = ""
      }
    }
    return held.isEmpty ? parts : parts + [held]
  }

  /// The source catalog's translations, key to language to value.
  static func catalog() throws -> [String: [String: String]] {
    let url = RepoRoot.sourceURL("Sources/EnviousWispr/Resources/Localizable.xcstrings")
    let root = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let strings = try #require(root["strings"] as? [String: Any])
    var result: [String: [String: String]] = [:]
    for (key, entry) in strings {
      let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
      for (language, unit) in localizations {
        if let value = ((unit as? [String: Any])?["stringUnit"] as? [String: Any])?["value"]
          as? String
        {
          result[key, default: [:]][language] = value
        }
      }
    }
    return result
  }
}
