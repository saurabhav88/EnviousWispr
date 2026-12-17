import EnviousWisprASR
import EnviousWisprCore
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

@testable import EnviousWisprAppKit

/// #2154 — the one owner of "which languages may this backend be locked to".
///
/// **Product Outcome.** When this fails the user picks a language, the picker
/// accepts it, and dictation quietly ignores it: an unclaimed code maps to no
/// vendor language, the decoder falls back to auto-detect, and nothing on
/// screen says so (#1678). They see a lock they set and are not getting.
///
/// **Asserts the RULE, not the new call site.** The rule was lifted out of a
/// private property on the Transcription page so Live Preview's Change button
/// could use it. A test that only exercised the new caller would pass just as
/// happily against a reproduced-and-drifted copy, which is the exact failure
/// the lift exists to prevent — this feature has already paid for one partial
/// port (`ApplePackCatalog` carried a second copy of the locale claim logic
/// without its evict-at-cap step, and the sixth Download silently refused).
/// Class: **Product Outcome.** "When this fails, the user sees ___" completes as
/// "a language lock they set and are not getting" — the picker accepts a code the
/// engine cannot honour, the decoder silently falls back to auto-detect, and
/// nothing on screen says so (#1678).
@Suite(.tags(.productOutcome))
@MainActor
struct LanguageLockOptionsTests {

  /// `nil` means "no restriction", NOT "no languages". `LanguageLockSheet` reads
  /// it as the multilingual engine's full catalogue, so a well-meaning cleanup
  /// to a non-optional empty set would render an empty picker.
  @Test("The multilingual engine is unrestricted, and unrestricted is nil not empty")
  func whisperIsUnrestricted() {
    #expect(LanguageLockOptions.lockableCodes(for: .whisper) == nil)
  }

  /// Delegated to the backend, which derives it from the vendor enum minus the
  /// cases its model card does not claim. A hand-copied list here would silently
  /// drift the moment the vendor adds a language.
  @Test("The fast engine offers exactly what the backend claims")
  func parakeetMatchesTheBackend() {
    let codes = LanguageLockOptions.lockableCodes(for: .parakeet)
    #expect(codes == ParakeetBackend.lockableLanguageCodes)
    // Not vacuous: a bug returning nil or an empty set would satisfy an
    // equality test written against a broken source, so pin the shape too.
    #expect(codes?.isEmpty == false)
  }

  /// #3905: a lock the active engine cannot honour runs as Auto. Without this, the
  /// decoder ignores the lock while cleanup and AI polish still act on it, so the
  /// user gets a mix of two languages. The STORED mode must not change (#1678).
  @Test("An unhonoured lock runs as Auto, an honoured lock and Auto pass through")
  func effectiveModeDropsOnlyAnUnhonouredLock() throws {
    let parakeet = try #require(LanguageLockOptions.lockableCodes(for: .parakeet))
    #expect(!parakeet.contains("ja"), "precondition: the fast engine does not claim Japanese")
    #expect(parakeet.contains("de"), "precondition: the fast engine claims German")

    #expect(LanguageLockOptions.effectiveLanguageMode(.locked("ja"), for: .parakeet) == .auto)
    #expect(
      LanguageLockOptions.effectiveLanguageMode(.locked("de"), for: .parakeet) == .locked("de"))
    #expect(
      LanguageLockOptions.effectiveLanguageMode(.locked("ja"), for: .whisper) == .locked("ja"))
    #expect(LanguageLockOptions.effectiveLanguageMode(.auto, for: .parakeet) == .auto)
    #expect(LanguageLockOptions.effectiveLanguageMode(.auto, for: .whisper) == .auto)
    // #5414: Cohere knows Japanese and not Russian.
    #expect(LanguageLockOptions.effectiveLanguageMode(.locked("ja"), for: .cohere) == .locked("ja"))
    #expect(LanguageLockOptions.effectiveLanguageMode(.locked("ru"), for: .cohere) == .auto)
    // English UK stores the plain "en" lock, so the fast engine must honour it.
    #expect(LanguageLockOptions.isLockHonoured("en", by: .parakeet))
  }

  /// #3905 drift guard: the Settings sentence "detecting automatically" and the
  /// recording freeze must use one membership rule, or the sentence can lie again.
  @Test("The Settings lock warning reads the shared membership rule", .tags(.driftGuard))
  func settingsWarningUsesTheOwner() throws {
    let settings = RepoRoot.url.appending(path: "Sources/EnviousWisprAppKit/Views/Settings")
    func code(_ file: String) throws -> String {
      try String(contentsOf: settings.appending(path: file), encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    }
    // The page asks `LanguageLockOptions.knows`, and that asks the shared rule.
    #expect(try code("SpeechModelPage.swift").contains("LanguageLockOptions.knows("))
    let owner = try code("LanguageLockOptions.swift")
    #expect(owner.contains("isLockHonoured(code, in: lockableCodes(forModel: model))"))
    for file in ["SpeechModelPage.swift", "SpeechEngineSettingsView.swift"] {
      let text = try code(file)
      #expect(!text.contains(".contains(code)"), "a second copy of the rule in \(file)")
      #expect(!text.contains(".contains(language)"), "a second copy of the rule in \(file)")
    }
  }

  /// `nil` lockable codes mean "no restriction", so every code is honoured.
  @Test("The membership rule treats nil as unrestricted")
  func membershipRule() {
    #expect(LanguageLockOptions.isLockHonoured("ja", in: nil))
    #expect(!LanguageLockOptions.isLockHonoured("ja", in: ["de"]))
    #expect(LanguageLockOptions.isLockHonoured("de", in: ["de"]))
    #expect(!LanguageLockOptions.isLockHonoured("ja", by: .parakeet))
    #expect(LanguageLockOptions.isLockHonoured("ja", by: .whisper))
  }

  /// #2154, cloud review r3. **Every consumer of the resolved language must read
  /// the staleness owner, not `packs.active` directly.**
  ///
  /// An earlier fix guarded only the status card, so the language panel and the
  /// "In use" badge kept deriving from a value known to describe the PREVIOUS
  /// language. Three consumers with one guard between them is not a fix, it is
  /// the first of three review rounds. This fails if a future consumer
  /// reintroduces a direct read.
  ///
  /// Guards over source TEXT are weak by construction (an alias walks past
  /// this), which is why it is paired with behavioural tests on the mapping
  /// rather than standing alone. It catches the mistake actually made — copying
  /// the obvious accessor — not every conceivable one.
  @Test("Only the staleness owner reads the resolved language directly")
  func everyConsumerGoesThroughTheStalenessOwner() throws {
    let view = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(
        "Sources/EnviousWisprAppKit/Views/Settings/LivePreviewSettingsView.swift")
    let source = try String(contentsOf: view, encoding: .utf8)

    // Strip comments: the owner's own doc comment names the accessor it
    // replaces, and a matcher that cannot tell an ACTION from PROSE about one is
    // the precision failure this repo keeps hitting.
    let code = source
      .split(separator: "\n", omittingEmptySubsequences: false)
      .filter {
        let t = $0.trimmingCharacters(in: .whitespaces)
        return !t.hasPrefix("//") && !t.hasPrefix("///")
      }
      .joined(separator: "\n")

    let reads = code.components(separatedBy: "packs.active").count - 1
    #expect(
      reads == 1,
      "expected exactly one direct read of the resolved language, inside the staleness owner; found \(reads)")

    // Two-way control: the sweep can see the string at all, so a wrong path
    // cannot pass as a clean result.
    #expect(code.contains("currentActive"), "positive control: the owner is not in the file the sweep read")
  }

  /// **The sheet can now CLEAR a lock, and this is the whole of that behaviour
  /// that is testable without a running app.**
  ///
  /// Cloud review r11: #2154 put a Change button on the Live Preview page which
  /// opens `LanguageLockSheet`, and every row in it assigned `.locked(code)`. A
  /// user who locked a language from that page had no way to undo it there — the
  /// only Auto control was a separate toggle on a different page. An affordance
  /// that sets a state and cannot clear it strands the people who trusted it.
  ///
  /// The rows are SwiftUI and out of reach, so what is asserted is the decision
  /// both rows share: the transition a tap reports. All four directions, because
  /// the reason classification is the part that can silently go wrong and the
  /// return-to-Auto direction is the one that did not exist before.
  @Test("Every language-mode transition reports the right telemetry")
  func lockTelemetryCoversBothDirections() {
    let firstLock = LanguageLockOptions.lockTelemetry(
      from: .auto, fromSpelling: .american, to: .locked("de"), toSpelling: .american)
    #expect(firstLock.fromLang == "auto")
    #expect(firstLock.toLang == "de")
    #expect(
      firstLock.reason == "first_time",
      "leaving Auto for the first lock is a first_time, not a preference change")

    let changedMind = LanguageLockOptions.lockTelemetry(
      from: .locked("de"), fromSpelling: .american, to: .locked("fr"), toSpelling: .american)
    #expect(changedMind.fromLang == "de")
    #expect(changedMind.toLang == "fr")
    #expect(changedMind.reason == "preference", "swapping one lock for another is a preference")

    let backToAuto = LanguageLockOptions.lockTelemetry(
      from: .locked("de"), fromSpelling: .american, to: .auto, toSpelling: .american)
    #expect(backToAuto.fromLang == "de")
    #expect(
      backToAuto.toLang == "auto",
      "a return to Auto must use the same vocabulary fromLang already used for it")
    #expect(
      backToAuto.reason == "preference",
      "returning to Auto is a change of mind and must never be reported as a first lock")

    // Degenerate but reachable: the Auto row is tappable while already on Auto.
    let noChange = LanguageLockOptions.lockTelemetry(
      from: .auto, fromSpelling: .american, to: .auto, toSpelling: .american)
    #expect(noChange.fromLang == "auto")
    #expect(noChange.toLang == "auto")
    #expect(
      noChange.reason == "preference",
      "re-confirming Auto is not a first lock; nothing was locked")
  }

  /// The reserved value must stay reserved. `after_bad_detect` belongs to the
  /// passive chip CTA, and a Settings-driven change borrowing it would make the
  /// two indistinguishable in the data.
  @Test("The sheet never emits the reason reserved for the passive chip")
  func neverEmitsReservedReason() {
    let transitions: [(LanguageMode, LanguageMode)] = [
      (.auto, .locked("de")), (.locked("de"), .locked("fr")),
      (.locked("de"), .auto), (.auto, .auto),
    ]
    for (from, to) in transitions {
      #expect(
        LanguageLockOptions.lockTelemetry(
      from: from, fromSpelling: .american, to: to, toSpelling: .american).reason != "after_bad_detect",
        "the sheet must not emit the chip CTA's reason for \(from) -> \(to)")
    }
  }

  // MARK: - Preview picker scope (founder 2026-08-18)

  /// **The picker offers what you can switch to NOW; the table below is the
  /// catalogue.** Founder: "we already have the download selector at the bottom,
  /// which is an endless scroll. It'd be silly for us to offer another option to
  /// download."
  @Test("On Apple the picker offers only languages whose pack is installed")
  func applyPickerIsInstalledOnly() {
    let codes = LanguageLockOptions.previewLockableCodes(
      backend: .whisper, previewEngine: .apple,
      installedPackTags: ["en-US", "de-DE"])
    #expect(codes == ["en", "de"], "only installed packs, as ISO language codes")
    #expect(
      codes?.contains("fr") != true,
      "a language with no installed pack must not be offered")
  }

  /// **The reactivity IS the requirement, not an implementation detail.** Founder:
  /// "if they download it from the bottom selection table, it should then pop up
  /// into the selector." Same call, one more installed tag, one more offered code.
  @Test("Downloading a pack makes that language available to the picker")
  func downloadedPackAppearsInPicker() {
    let before = LanguageLockOptions.previewLockableCodes(
      backend: .whisper, previewEngine: .apple, installedPackTags: ["en-US"])
    #expect(before?.contains("de") != true, "German is absent before its pack exists")

    let after = LanguageLockOptions.previewLockableCodes(
      backend: .whisper, previewEngine: .apple, installedPackTags: ["en-US", "de-DE"])
    #expect(
      after?.contains("de") == true,
      "after the table installs German it must appear in the picker")
  }

  /// Universal has no per-language installs — one model covers everything it
  /// claims — so the install set is irrelevant there and must not narrow it.
  @Test("On Universal the picker ignores installed packs entirely")
  func universalPickerIgnoresInstalls() {
    let none = LanguageLockOptions.previewLockableCodes(
      backend: .whisper, previewEngine: .universal, installedPackTags: [])
    #expect(
      none == LanguageLockOptions.lockableCodes(for: .whisper),
      "Universal must offer the backend's whole set even with no packs installed")

    let some = LanguageLockOptions.previewLockableCodes(
      backend: .parakeet, previewEngine: .universal, installedPackTags: ["en-US"])
    #expect(
      some == LanguageLockOptions.lockableCodes(for: .parakeet),
      "an installed Apple pack must not change what Universal offers")
  }

  /// **INTERSECTION, never replacement — this is the #1678 silent failure.** The
  /// picker sets the DICTATION language, so a code outside the ASR backend's
  /// lockable set produces a lock that looks set while the decoder auto-detects.
  /// Narrowing to installed packs happens INSIDE that set.
  @Test("The picker never offers a code the dictation engine cannot honour")
  func neverEscapesTheBackendSet() {
    guard let parakeet = LanguageLockOptions.lockableCodes(for: .parakeet) else {
      Issue.record("expected Parakeet to restrict its lockable codes")
      return
    }
    // Claim an installed pack for a language the fast engine does NOT claim.
    let unclaimed = LanguageCatalog.all
      .map(\.code).first { !parakeet.contains($0) }
    guard let unclaimed else {
      Issue.record("expected at least one catalogue code outside Parakeet's set")
      return
    }
    let codes = LanguageLockOptions.previewLockableCodes(
      backend: .parakeet, previewEngine: .apple,
      installedPackTags: ["en-US", "\(unclaimed)-XX"])
    #expect(
      codes?.contains(unclaimed) != true,
      "an installed pack for \(unclaimed) must not escape Parakeet's lockable set")
    #expect(codes?.isSubset(of: parakeet) == true, "always a subset of the backend's set")
  }

  /// Nothing installed is a real state on a fresh Mac, and it must not crash or
  /// silently fall back to "everything" — the picker simply offers Auto.
  @Test("No installed packs offers nothing to lock, not everything")
  func noInstalledPacksOffersNothing() {
    let codes = LanguageLockOptions.previewLockableCodes(
      backend: .whisper, previewEngine: .apple, installedPackTags: [])
    #expect(codes == [], "empty, never nil — nil would mean unrestricted")
  }

  /// **The alias table's own correctness, asserted against the catalogue.**
  ///
  /// An alias pointing at a code the catalogue does not carry would translate a
  /// real pack into a language that cannot be locked — the same disappearance it
  /// exists to prevent, one step later. This fails the build instead.
  @Test("Every pack-tag alias resolves to a code the catalogue actually carries")
  func aliasesResolveToRealCatalogueCodes() {
    let catalogue = Set(LanguageCatalog.all.map(\.code))
    #expect(catalogue.count > 50, "control: the catalogue was found and parsed")
    for (packSubtag, catalogueCode) in LanguageLockOptions.packTagAliases {
      #expect(
        catalogue.contains(catalogueCode),
        "alias \(packSubtag) -> \(catalogueCode) points at a code the catalogue does not carry")
      #expect(
        !catalogue.contains(packSubtag),
        "alias \(packSubtag) is unnecessary: the catalogue already carries that code")
    }
  }

  /// **The case cloud review caught, as a behaviour rather than a table lookup.**
  ///
  /// Apple ships Norwegian as `nb-NO`. A bare first-component split yields `nb`,
  /// which the catalogue does not carry, so the language silently vanished from
  /// the picker after the user downloaded it — breaking the one promise this
  /// feature rests on.
  @Test("A downloaded Norwegian pack appears in the picker despite the tag mismatch")
  func norwegianPackSurvivesTagTranslation() {
    #expect(
      LanguageLockOptions.catalogueCode(forPackTag: "nb-NO") == "no",
      "nb-NO must translate to the catalogue's Norwegian")

    let codes = LanguageLockOptions.previewLockableCodes(
      backend: .whisper, previewEngine: .apple,
      installedPackTags: ["nb-NO"])
    #expect(
      codes?.contains("no") == true,
      "a downloaded Norwegian pack must be offered by the picker")
    #expect(codes?.contains("nb") != true, "and never under a code the catalogue lacks")
  }

  /// Ordinary tags must pass through untouched — the translation must not become a
  /// second vocabulary of its own.
  @Test("Ordinary pack tags translate to their plain language code")
  func ordinaryTagsPassThrough() {
    for (tag, expected) in [("en-US", "en"), ("de-DE", "de"), ("fr-FR", "fr"), ("pt-BR", "pt")] {
      #expect(
        LanguageLockOptions.catalogueCode(forPackTag: tag) == expected,
        "\(tag) should translate to \(expected)")
    }
  }
}
