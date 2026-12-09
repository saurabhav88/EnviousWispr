import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprServices

/// #2649 §3.6.1, founder-added scope. Every on-device engine's "Why use"
/// section states how long a dictation it handles.
///
/// **A number on a settings screen is a public claim with no compiler.** The
/// two bundled-engine sentences used to carry typed numbers borrowed from
/// #2648's measurements, and a review found them false against the shipped
/// length guard. They are now DERIVED (`LocalEngineDescriptor.dictationMinutes`
/// reads the guard's own ceiling), so this suite pins the derived FORM here and
/// `LocalEngineDescriptorTests` pins the numbers it renders. Apple Intelligence
/// still carries a typed number; it has no local guard to derive from.
@Suite("Polish length copy (#2649)", .tags(.driftGuard))
struct PolishLengthCopyTests {
  static var settingsSource: String {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Settings
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
    return (try? String(
      contentsOf: root.appendingPathComponent(
        // #2772 chunk 1: the explainer copy moved with the setup editor when
        // `AIPolishSettingsView` was split. The subject is the copy, not the file
        // it used to live in.
        "Sources/EnviousWisprAppKit/Views/Settings/ProviderSetup.swift"),
      encoding: .utf8)) ?? ""
  }

  @Test("every on-device engine states its dictation length")
  func everyLocalEngineStatesItsCeiling() {
    let source = Self.settingsSource
    #expect(!source.isEmpty, "a check that cannot reach its subject is not a check")

    for sentence in [
      // S1-mini: the number is interpolated from the guard, so the
      // source must carry the interpolation and never a typed digit.
      // EG-1 states no length here on purpose (#4473); see the next test.
      #"Best for dictations up to about \(LocalEngineDescriptor.s1Mini.dictationMinutes) minutes."#,
      "Handles dictations up to about 8 minutes.",             // Apple Intelligence
      "How long a dictation it handles depends on the model you choose.",  // Ollama
    ] {
      #expect(source.contains(sentence), "missing length copy: \(sentence)")
    }
  }

  /// #4473: the three EG-1 sizes hold different lengths (Micro runs half the context), so one
  /// sentence for all of them was false for Micro. The EG-1 block must not state a length.
  @Test("the EG-1 explainer states no single dictation length")
  func egOneStatesNoLength() {
    let source = Self.settingsSource
    let whyBody = source.components(separatedBy: "private var whyBlock: some View")
    #expect(whyBody.count == 2, "the WHY USE block was renamed or removed")
    let arm = (whyBody.last ?? "").components(separatedBy: "case .egOne:\n").dropFirst().first?
      .components(separatedBy: "case .s1Mini:\n").first ?? ""
    #expect(arm.contains("EG-1 is our own model"), "the EG-1 arm was not found")
    // A user would be told Micro handles as much as the full size if this came back.
    #expect(!arm.contains("Handles dictations up to about"))
    #expect(!source.contains("LocalEngineDescriptor.egOne"))
  }

  /// "About" is what makes these survive a 10% re-measurement. A bare number
  /// would be a promise of a hard cutoff, which none of them is.
  @Test("the numbers are approximate, never a hard cutoff")
  func numbersAreApproximate() {
    let source = Self.settingsSource
    for exact in [
      "up to 20 minutes", "up to 12 minutes", "up to 8 minutes",
      // The retired typed numbers must not come back beside the derived ones.
      "about 20 minutes", "about 12 minutes",
    ] {
      #expect(
        !source.contains(exact),
        "\(exact) reads as a hard cutoff; the measured ceilings are approximate")
    }
  }

  /// Founder 2026-09-04: one short sentence each, no follow-up clause about what
  /// happens past the limit. That behaviour is real and lives in the length
  /// guard, where it is executable; on screen it is padding.
  @Test("no engine explains what happens past its limit")
  func noSecondClause() {
    let source = Self.settingsSource
    for padding in ["past that", "beyond that", "longer than that", "if you go over"] {
      #expect(!source.contains(padding))
    }
  }

  /// The cloud engines deliberately get NO sentence: their long-dictation
  /// failure is a fixed deadline, not a length ceiling, so a sentence here would
  /// describe an open bug as a documented limit. Asserted so a future "let us be
  /// consistent" edit has to read this reason first.
  @Test("the cloud engines are deliberately given no length sentence")
  func cloudEnginesAreExcluded() {
    let source = Self.settingsSource
    // Split on the DECLARATION, not the name: the name also appears where the
    // body is used, so splitting on it finds two boundaries and the check reads
    // as a broken subject rather than a broken claim.
    // #3385: the explainers became one WHY USE block; its cloud arms run from the OpenAI case
    // to the `.none` case.
    let whyBody = source.components(separatedBy: "private var whyBlock: some View")
    #expect(whyBody.count == 2, "the WHY USE block was renamed or removed")
    let block = whyBody.last ?? ""
    let cloudArms = block.components(separatedBy: "case .openAI:\n").dropFirst().first?
      .components(separatedBy: "case .none:\n").first ?? ""
    #expect(cloudArms.contains("Why use Claude"), "the cloud arms were not found")
    #expect(
      !cloudArms.contains("minutes"),
      "a cloud length claim would describe an unfixed deadline as a documented limit")
  }
}

/// #5005: the Record and translate key's language window (`LanguagePickerContent.translateKey`)
/// offers every language the catalog lists, once, without the English (UK) spelling row; every row
/// is a target the app can decode; the dictation window's search filters it; the key's saved
/// language (English by default) is the one row selected; and a choice persists the key's language
/// and closes the window. The suite keeps its identifier from the AI Polish picker it replaced.
@Suite("Dictation output language options (#5005)", .tags(.driftGuard))
struct DictationOutputLanguageOptionsTests {
  @MainActor
  private static func freshSettings() throws -> (SettingsManager, () -> Void) {
    let name = "ew.translateKeyPicker." + UUID().uuidString
    let defaults = try #require(TestDefaults.suite(name))
    defaults.removePersistentDomain(forName: name)
    return (SettingsManager(defaults: defaults), { defaults.removePersistentDomain(forName: name) })
  }

  @Test("options equal the catalog language rows: no duplicates, no English (UK), all decodable")
  @MainActor
  func optionsMatchCatalog() {
    let rows = LanguagePickerContent.translationLanguageRows
    let codes = rows.map(\.code)
    #expect(!codes.isEmpty, "a check that finds no rows is not a check")
    #expect(Set(codes).count == codes.count, "duplicate language rows")
    #expect(codes == LanguageCatalog.sortedForDisplay.map(\.code), "not the catalog's language rows in display order")
    #expect(codes.count == LanguageCatalog.all.count)
    #expect(!codes.contains(LanguageCatalog.englishUK.code), "English (UK) is a spelling, not a language")
    for row in rows {
      #expect(
        DictationTranslationTarget(rawValue: row.code) != nil,
        "\(row.code) does not decode to a translation target")
    }
  }

  @Test("the window lists every translation language, no Automatic, no Recent, titled Translate into")
  @MainActor
  func windowListsEveryLanguage() {
    let content = LanguagePickerContent.translateKey(
      query: "", selected: .english, select: { _ in })
    #expect(content.rows.map(\.code) == LanguagePickerContent.translationLanguageRows.map(\.lockCode))
    #expect(content.autoRow == nil)
    #expect(content.recents.isEmpty)
    #expect(content.title == "Translate into")
    #expect(content.rows.filter(\.isSelected).map(\.code) == ["en"], "exactly the saved language")
  }

  @Test("search filters the rows by the dictation window's own search")
  @MainActor
  func searchFilters() {
    let jap = LanguagePickerContent.translateKey(query: "jap", selected: .english, select: { _ in })
    #expect(jap.rows.map(\.code) == ["ja"], "\(jap.rows.map(\.code))")
    let port = LanguagePickerContent.translateKey(query: "  Port ", selected: .english, select: { _ in })
    #expect(port.rows.map(\.code) == ["pt"], "\(port.rows.map(\.code))")
    let none = LanguagePickerContent.translateKey(query: "zzqx", selected: .english, select: { _ in })
    #expect(none.rows.isEmpty)
    // The same query through the owner of dictation's search, translation rows only.
    let owner = LanguageLockOptions.pickerRows(lockableCodes: nil, query: "an", offersEnglishUK: false)
      .filter { $0.code == $0.lockCode }.map(\.code)
    let mine = LanguagePickerContent.translateKey(query: "an", selected: .english, select: { _ in })
    #expect(!owner.isEmpty && Set(mine.rows.map(\.code)) == Set(owner))
  }

  @Test("a fresh install selects English, and a choice persists the key's language then closes")
  @MainActor
  func choicePersistsAndCloses() throws {
    let (settings, cleanup) = try Self.freshSettings()
    defer { cleanup() }
    #expect(settings.translateKeyTarget == .english)
    var closed = 0
    var content = LanguagePickerContent.translateKey(
      query: "", selected: settings.translateKeyTarget
    ) { target in
      LanguagePickerContent.commitTranslateKey(target, to: settings) { closed += 1 }
    }
    #expect(content.rows.filter(\.isSelected).map(\.code) == ["en"])
    let japanese = try #require(content.rows.first { $0.code == "ja" })
    japanese.action()
    #expect(settings.translateKeyTarget.rawValue == "ja")
    #expect(closed == 1, "the window closes once after the choice")
    content = LanguagePickerContent.translateKey(
      query: "", selected: settings.translateKeyTarget, select: { _ in })
    #expect(content.rows.filter(\.isSelected).map(\.code) == ["ja"])
  }
}
