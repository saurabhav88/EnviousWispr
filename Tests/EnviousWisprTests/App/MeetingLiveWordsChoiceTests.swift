import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #4105: which engine and language EnviousMeet's live words use.
///
/// **What the user sees when this fails:** a meeting quietly runs in a language or engine they
/// did not pick, Apple asks for a download for a language already installed in another region,
/// the region flips between meetings, an older Mac offers Apple speech it cannot run, or the
/// "different languages" note shows when the languages are the same.
@Suite("Meeting live words choice (#4105)", .tags(.productOutcome))
struct MeetingLiveWordsChoiceTests {
  typealias Choice = MeetingLiveWordsChoice

  static let inventory = Choice.Inventory(
    appleAvailable: true,
    appleSupportedTags: ["en-US", "en-GB", "fr-FR", "fr-CA", "de-DE", "ja-JP"],
    appleInstalledTags: ["en-US", "fr-CA"],
    universalInstalled: false,
    universalCodes: ["en", "fr", "de", "ja", "nl", "pl"])

  /// Apple's equivalence, as measured shapes: a bare code maps to a region.
  static let equivalent: @Sendable (String) async -> String? = { code in
    ["en": "en-US", "fr": "fr-FR", "de": "de-DE", "ja": "ja-JP"][Choice.baseCode(code)]
  }

  func resolve(
    _ engine: LivePreviewEngineChoice?, _ language: String?, guess: LanguageMode = .locked("en"),
    inventory: Choice.Inventory = inventory
  ) async -> Choice.Resolution {
    await Choice.resolve(
      engine: engine, language: language, guess: guess, inventory: inventory,
      appleEquivalent: Self.equivalent)
  }

  /// #4325: the Apple tag a meeting may use while Universal is not downloaded must already be on
  /// this Mac; a supported-but-missing region would start a meeting with no live words.
  @Test("The Apple stand-in for a Universal language is an installed tag, or none")
  func appleStandInIsInstalled() async {
    var inventory = Self.inventory
    inventory.macRegion = "CA"
    #expect(
      await Choice.installedAppleStandIn(
        forUniversal: "fr", inventory: inventory, appleEquivalent: Self.equivalent) == "fr-CA")
    #expect(
      await Choice.installedAppleStandIn(
        forUniversal: "en", inventory: Self.inventory, appleEquivalent: Self.equivalent)
        == "en-US")
    #expect(
      await Choice.installedAppleStandIn(
        forUniversal: "de", inventory: Self.inventory, appleEquivalent: Self.equivalent) == nil,
      "German is supported but not installed")
    #expect(
      await Choice.installedAppleStandIn(
        forUniversal: "nl", inventory: Self.inventory, appleEquivalent: Self.equivalent) == nil)
  }

  @Test("A stored choice is used exactly, and never swapped for another engine or language")
  func storedChoiceIsExact() async {
    #expect(await resolve(.apple, "en-US") == .ready(engine: .apple, language: "en-US"))
    #expect(await resolve(.apple, "en-GB") == .notDownloaded(engine: .apple, language: "en-GB"))
    // Apple does not have Dutch: not set up, not quietly Universal.
    #expect(await resolve(.apple, "nl-NL") == .notSetUp(suggestion: nil))
    #expect(await resolve(.universal, "nl") == .notDownloaded(engine: .universal, language: "nl"))
    var universalReady = Self.inventory
    universalReady.universalInstalled = true
    #expect(
      await resolve(.universal, "nl", inventory: universalReady)
        == .ready(engine: .universal, language: "nl"))
  }

  @Test("Apple speech is never offered where it cannot run")
  func appleUnavailable() async {
    var older = Self.inventory
    older.appleAvailable = false
    older.universalInstalled = true
    #expect(await resolve(.apple, "en-US", inventory: older) == .notSetUp(suggestion: nil))
    #expect(
      await resolve(nil, nil, inventory: older) == .ready(engine: .universal, language: "en"))
  }

  @Test("With nothing stored, an installed Apple region is guessed first, then Universal")
  func guessPrefersReadyEngines() async {
    #expect(await resolve(nil, nil) == .ready(engine: .apple, language: "en-US"))
    // French is installed as fr-CA only: the guess uses it instead of asking for fr-FR.
    #expect(
      await resolve(nil, nil, guess: .locked("fr")) == .ready(engine: .apple, language: "fr-CA"))
    // German: supported, not installed anywhere; Universal not downloaded either.
    #expect(
      await resolve(nil, nil, guess: .locked("de"))
        == .notSetUp(suggestion: .init(engine: .apple, language: "de-DE")))
    // Dutch: no Apple; Universal has it but is not downloaded.
    #expect(
      await resolve(nil, nil, guess: .locked("nl"))
        == .notSetUp(suggestion: .init(engine: .universal, language: "nl")))
    var universalReady = Self.inventory
    universalReady.universalInstalled = true
    #expect(
      await resolve(nil, nil, guess: .locked("nl"), inventory: universalReady)
        == .ready(engine: .universal, language: "nl"))
  }

  /// #4813: Auto now guesses the Mac's own language, so a Traditional Chinese Mac with Region
  /// United States guesses `zh-Hant-US`. Apple maps that full tag to `zh-TW` but the bare `zh`
  /// to `zh-CN` (measured), so stripping to the base first saved Simplified Chinese as the
  /// meeting default when both packs were installed.
  @Test("A regional guess Apple does not list exactly keeps its script through Apple's match")
  func regionalGuessKeepsItsScript() async {
    var chinese = Self.inventory
    chinese.appleSupportedTags = ["zh-CN", "zh-HK", "zh-TW"]
    chinese.appleInstalledTags = ["zh-CN", "zh-TW"]
    chinese.macRegion = "US"
    let equivalent: @Sendable (String) async -> String? = { code in
      ["zh-Hant-US": "zh-TW", "zh": "zh-CN"][code]
    }
    #expect(
      await Choice.language(
        for: .apple, from: "zh-Hant-US", inventory: chinese, appleEquivalent: equivalent)
        == "zh-TW", "Traditional Chinese, not the bare code's Simplified match")
    #expect(
      await Choice.language(
        for: .apple, from: "zh", inventory: chinese, appleEquivalent: equivalent) == "zh-CN",
      "a bare code keeps Apple's own match for it")

    // A Simplified Chinese Mac in Taiwan: the Mac-region tag (`zh-TW`) is the other script.
    var taiwan = chinese
    taiwan.macRegion = "TW"
    let simplified: @Sendable (String) async -> String? = { code in
      ["zh-Hans-TW": "zh-CN", "zh": "zh-CN"][code]
    }
    #expect(
      await Choice.language(
        for: .apple, from: "zh-Hans-TW", inventory: taiwan, appleEquivalent: simplified)
        == "zh-CN", "Apple's match for the full tag beats the Mac-region tag of another script")

    // Same Mac with only the Traditional pack installed: no fallback to the other script; the
    // Simplified download is offered instead (so a ready Universal model can win).
    var traditionalOnly = taiwan
    traditionalOnly.appleInstalledTags = ["zh-TW"]
    #expect(
      await Choice.language(
        for: .apple, from: "zh-Hans-TW", inventory: traditionalOnly, appleEquivalent: simplified)
        == "zh-CN", "the right script's download, never the installed other script")

    // A Traditional Chinese Mac with Region United Kingdom guesses `zh-GB` (no written script;
    // Traditional by likely subtags). Only the Simplified pack installed: offer Traditional.
    var britain = chinese
    britain.macRegion = "GB"
    britain.appleInstalledTags = ["zh-CN"]
    let traditional: @Sendable (String) async -> String? = { code in
      ["zh-GB": "zh-TW", "zh": "zh-CN"][code]
    }
    #expect(
      await Choice.language(
        for: .apple, from: "zh-GB", inventory: britain, appleEquivalent: traditional)
        == "zh-TW", "a regional tag's implied script counts too")

    // #4828: Apple's Hong Kong Chinese (zh-HK) is Cantonese. A Mandarin guess with only that
    // pack installed must not save it; the Taiwan Mandarin download is offered instead.
    var cantoneseOnly = chinese
    cantoneseOnly.appleInstalledTags = ["zh-HK"]
    #expect(
      await Choice.language(
        for: .apple, from: "zh-Hant-US", inventory: cantoneseOnly, appleEquivalent: equivalent)
        == "zh-TW", "a Mandarin guess never falls back to the Cantonese pack")

    // The guess's spoken language is Apple's match for it, not its region: Simplified Chinese
    // in Hong Kong is Mandarin (zh-CN) and Traditional Chinese in Macau is Cantonese (zh-HK).
    var hongKong = chinese
    hongKong.macRegion = "HK"
    let variants: @Sendable (String) async -> String? = { code in
      ["zh-Hans-HK": "zh-CN", "zh-Hant-MO": "zh-HK", "zh": "zh-CN"][code]
    }
    hongKong.appleInstalledTags = ["zh-CN"]
    #expect(
      await Choice.language(
        for: .apple, from: "zh-Hans-HK", inventory: hongKong, appleEquivalent: variants)
        == "zh-CN", "Simplified Chinese in Hong Kong keeps the installed Mandarin pack")
    hongKong.appleInstalledTags = ["zh-HK"]
    #expect(
      await Choice.language(
        for: .apple, from: "zh-Hant-MO", inventory: hongKong, appleEquivalent: variants)
        == "zh-HK", "Traditional Chinese in Macau keeps the installed Cantonese pack")
  }

  @Test("The same inventory picks the same installed region every time")
  func regionIsStable() async {
    var two = Self.inventory
    two.appleInstalledTags = ["fr-FR", "fr-CA"]
    var picks: Set<String> = []
    for _ in 0..<5 {
      if case .ready(_, let language) = await resolve(
        nil, nil, guess: .locked("fr"), inventory: two)
      {
        picks.insert(language)
      }
    }
    #expect(picks == ["fr-FR"], "Apple's equivalent is installed, so it wins every time")
  }

  /// #4320 (founder report): switching from Universal ("en") back to Apple on a US Mac gave
  /// English (Australia), the alphabetically first installed English.
  @Test("Switching back to Apple keeps the Mac's region, then Apple's own region")
  func switchingBackKeepsTheMacRegion() async {
    var installed = Self.inventory
    installed.appleSupportedTags = ["en-AU", "en-GB", "en-US", "fr-CA", "fr-FR"]
    installed.appleInstalledTags = ["en-AU", "en-GB", "en-US", "fr-CA"]
    func switched(_ current: String, region: String?) async -> String? {
      var inventory = installed
      inventory.macRegion = region
      return await Choice.switchedLanguage(
        to: .apple, from: current, inventory: inventory, appleEquivalent: Self.equivalent)
    }
    #expect(await switched("en", region: "US") == "en-US", "the Mac's region")
    #expect(await switched("en", region: "GB") == "en-GB", "the Mac's region, not Apple's")
    #expect(await switched("en", region: nil) == "en-US", "Apple's own equivalent, installed")
    #expect(await switched("en", region: "IN") == "en-US", "no en-IN installed: Apple's equivalent")
    // fr-FR (Apple's equivalent) is not installed: the installed fr-CA, not a download.
    #expect(await switched("fr", region: "US") == "fr-CA")
  }

  /// #5282: Apple's Hong Kong Chinese is Cantonese; a bare code that is not installed downloads in
  /// this Mac's region, then the language's main region, never Apple's minority equivalent
  /// (measured: `fr` gave Swiss French).
  @Test("Cantonese stays Cantonese, and a bare code downloads in the Mac's or the main region")
  func cantoneseAndMainRegion() async {
    #expect(Choice.catalogueCode("zh-HK") == "yue")
    #expect(Choice.catalogueCode("zh-CN") == "zh")
    #expect(Choice.languagesDiffer(liveWords: "zh-HK", transcript: .locked("zh")))
    #expect(!Choice.languagesDiffer(liveWords: "zh-HK", transcript: .locked("yue")))
    var inventory = Self.inventory
    inventory.appleSupportedTags = ["fr-CA", "fr-CH", "fr-FR", "zh-CN", "zh-HK"]
    inventory.appleInstalledTags = []
    inventory.macRegion = "US"
    let swiss: @Sendable (String) async -> String? = { ["fr": "fr-CH"][Choice.baseCode($0)] }
    #expect(
      await Choice.language(for: .apple, from: "fr", inventory: inventory, appleEquivalent: swiss)
        == "fr-FR", "the main region, not Apple's Swiss French")
    inventory.macRegion = "CA"
    #expect(
      await Choice.language(for: .apple, from: "fr", inventory: inventory, appleEquivalent: swiss)
        == "fr-CA", "this Mac's region first")
    #expect(
      await Choice.switchedLanguage(
        to: .apple, from: "zh-HK", inventory: inventory, appleEquivalent: swiss) == "zh-HK",
      "a switch back keeps Cantonese, never Mandarin")
  }

  /// #5282 review: the spoken language holds for a bare code too, and a Simplified Hong Kong
  /// locale guess is Mandarin.
  @Test("#5282: Universal never offers Cantonese, so a switch from Apple's Cantonese asks for a language")
  func universalHasNoCantonese() async throws {
    #expect(!Choice.universalLanguageCodes.contains("yue"))
    #expect(Choice.universalLanguageCodes.contains("zh"))
    let inventory = Choice.Inventory(
      appleAvailable: true, appleSupportedTags: ["zh-HK", "zh-CN"], appleInstalledTags: ["zh-HK"],
      universalInstalled: true, universalCodes: Choice.universalLanguageCodes)
    let switched = await Choice.switchedLanguage(
      to: .universal, from: "zh-HK", inventory: inventory, appleEquivalent: { _ in nil })
    #expect(switched == nil, "cleared, never Mandarin")
  }

  @Test("Mandarin and Cantonese never stand in for each other, even from a bare code")
  func mandarinAndCantoneseApart() async {
    #expect(Choice.catalogueCode("zh-Hans-HK") == "zh", "Apple reads it as Mandarin zh-CN")
    #expect(Choice.catalogueCode("zh-Hant-HK") == "yue")
    var inventory = Self.inventory
    inventory.appleSupportedTags = ["zh-CN", "zh-HK"]
    inventory.appleInstalledTags = []
    inventory.macRegion = "HK"
    let apple: @Sendable (String) async -> String? = { ["zh": "zh-CN", "yue": "zh-HK"][$0] }
    #expect(
      await Choice.language(for: .apple, from: "zh", inventory: inventory, appleEquivalent: apple)
        == "zh-CN", "a Hong Kong Mac's Mandarin is never the Cantonese pack")
    inventory.appleInstalledTags = ["zh-CN"]
    #expect(
      await Choice.language(for: .apple, from: "yue", inventory: inventory, appleEquivalent: apple)
        == "zh-HK", "Cantonese never reuses the installed Mandarin pack")
  }

  @Test("#5282: a saved Universal Cantonese keeps Apple's stand-in, and either Cantonese spelling serves")
  func legacyCantoneseKeepsStandIn() async {
    var inventory = Self.inventory
    inventory.appleSupportedTags = ["zh-CN", "zh-HK", "yue-CN"]
    inventory.appleInstalledTags = ["yue-CN"]
    inventory.macRegion = "US"
    inventory.universalInstalled = false
    inventory.universalCodes = Choice.universalLanguageCodes
    #expect(
      Choice.explicit(engine: .universal, language: "yue", inventory: inventory)
        == .notDownloaded(engine: .universal, language: "yue"),
      "the old choice still reaches the stand-in")
    inventory.universalInstalled = true
    #expect(
      Choice.explicit(engine: .universal, language: "yue", inventory: inventory)
        == .notSetUp(suggestion: nil), "the installed model cannot decode Cantonese")
    inventory.universalInstalled = false
    inventory.appleAvailable = false
    #expect(
      Choice.explicit(engine: .universal, language: "yue", inventory: inventory)
        == .notSetUp(suggestion: nil), "no Apple engine to stand in")
    inventory.appleAvailable = true
    inventory.universalInstalled = true
    let apple: @Sendable (String) async -> String? = { ["zh": "zh-CN", "yue": "zh-HK"][$0] }
    #expect(
      await Choice.language(for: .apple, from: "yue", inventory: inventory, appleEquivalent: apple)
        == "yue-CN", "the installed yue-CN pack serves a Cantonese request")
    #expect(
      await Choice.installedAppleStandIn(
        forUniversal: "yue", inventory: inventory, appleEquivalent: apple) == "yue-CN")
    inventory.appleInstalledTags = ["zh-CN"]
    #expect(
      await Choice.language(for: .apple, from: "yue", inventory: inventory, appleEquivalent: apple)
        == "zh-HK", "Mandarin still never serves Cantonese")
  }

  @Test("Partial choices keep what the user stored")
  func partialChoices() async {
    // Engine only (a switch cleared the language): not set up until a language is picked; a
    // guessed language never runs behind "Choose a language".
    #expect(await resolve(.universal, nil) == .notSetUp(suggestion: nil))
    #expect(await resolve(.apple, nil) == .notSetUp(suggestion: nil))
    // Language only: the first engine that has it, the tag kept exact.
    #expect(await resolve(nil, "en-US") == .ready(engine: .apple, language: "en-US"))
    #expect(
      await resolve(nil, "nl")
        == .notSetUp(suggestion: .init(engine: .universal, language: "nl")))
  }

  @Test("Switching engines keeps a language the new engine has, else clears it")
  func switchingEngines() async {
    func switched(_ engine: LivePreviewEngineChoice, _ current: String?) async -> String? {
      await Choice.switchedLanguage(
        to: engine, from: current, inventory: Self.inventory, appleEquivalent: Self.equivalent)
    }
    #expect(await switched(.universal, "fr-CA") == "fr")
    #expect(await switched(.apple, "fr") == "fr-CA", "an installed region first")
    #expect(await switched(.apple, "de") == "de-DE", "else Apple's own equivalent to download")
    #expect(await switched(.apple, "nl") == nil, "Apple has no Dutch: cleared")
    #expect(await switched(.apple, nil) == nil)
  }

  @Test("The different-languages note shows only for a locked, different transcript language")
  func differNote() {
    #expect(!Choice.languagesDiffer(liveWords: "en-US", transcript: .auto))
    #expect(!Choice.languagesDiffer(liveWords: "en-US", transcript: .locked("en")))
    #expect(Choice.languagesDiffer(liveWords: "en-US", transcript: .locked("de")))
    #expect(!Choice.languagesDiffer(liveWords: nil, transcript: .locked("de")))
    #expect(
      !Choice.languagesDiffer(liveWords: "nb-NO", transcript: .locked("no")),
      "Norwegian Bokmal on the Mac and the catalogue's Norwegian are one language")
  }

  @Test("A Mac in Norwegian Bokmal guesses the catalogue's Norwegian for Universal")
  func aliasedMacLanguageReachesUniversal() async {
    var inventory = Self.inventory
    inventory.universalCodes.insert("no")
    inventory.universalInstalled = true
    #expect(
      await resolve(nil, nil, guess: .locked("nb-NO"), inventory: inventory)
        == .ready(engine: .universal, language: "no"))
    #expect(
      await resolve(.universal, "nb-NO", inventory: inventory)
        == .ready(engine: .universal, language: "no"), "a stored alias reads the same way")
    #expect(
      await Choice.switchedLanguage(
        to: .universal, from: "nb-NO", inventory: inventory, appleEquivalent: Self.equivalent)
        == "no", "switching from Apple's Bokmal keeps Norwegian")
  }
}
