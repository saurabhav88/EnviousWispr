import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #3124: the English spelling preference persists, defaults to American, and reaches the
/// file-import and recovery snapshot as the value IN FORCE. When one of these fails, a British
/// user's choice is lost on relaunch, or an import or recovered take is spelled differently from
/// live dictation.
@MainActor
@Suite("English (UK) spelling setting", .tags(.productOutcome))
struct EnglishSpellingSettingTests {

  private static func freshSuite() -> UserDefaults {
    let name = "ew.english.spelling.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test("a fresh install and an unknown stored value both load as American")
  func defaultsToAmerican() {
    #expect(SettingsManager(defaults: Self.freshSuite()).englishSpelling == .american)
    let garbage = Self.freshSuite()
    garbage.set("australian", forKey: "englishSpelling")
    #expect(SettingsManager(defaults: garbage).englishSpelling == .american)
  }

  @Test("British survives relaunch and fires its own change key")
  func britishPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    var changed: [SettingsManager.SettingKey] = []
    settings.onChange = { changed.append($0) }
    settings.englishSpelling = .british
    #expect(changed == [.englishSpelling])
    #expect(suite.string(forKey: "englishSpelling") == "british")
    #expect(SettingsManager(defaults: suite).englishSpelling == .british)
    #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == "englishSpelling" }.count == 1)
  }

  /// #5414: an imported file uses the language picked for it, never dictation's.
  @Test("a file import freezes the file's own language and spelling, whatever dictation uses")
  func fileImportSnapshotIsTheFiles() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    settings.englishSpelling = .british
    settings.languageMode = .locked("fr")
    func freeze(_ language: LanguageMode, _ spelling: EnglishSpelling)
      -> RecordingSettingsSnapshot
    {
      FileImportSettingsFreeze.snapshot(
        settings: settings,
        choice: FileSpeechChoice(model: .whisper, language: language, spelling: spelling))
    }
    let british = freeze(.locked("en"), .british)
    #expect(british.englishSpelling == .british && british.languageMode == .locked("en"))
    #expect(freeze(.locked("en"), .american).englishSpelling == .american)
    #expect(freeze(.locked("de"), .british).englishSpelling == .american)
    let automatic = freeze(.auto, .american)
    #expect(automatic.languageMode == .auto && automatic.englishSpelling == .american)
    #expect(settings.languageMode == .locked("fr") && settings.englishSpelling == .british)
  }

  /// #3905: a file import freezes the lock the file's model can honour.
  @Test("a file import freezes a lock its model cannot honour as Auto, and names its model")
  func fileImportSnapshotDropsUnhonouredLock() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    settings.selectedBackend = .whisper
    func freeze(_ model: SpeechModelID, _ code: String) -> RecordingSettingsSnapshot {
      FileImportSettingsFreeze.snapshot(
        settings: settings, choice: FileSpeechChoice(model: model, language: .locked(code)))
    }
    #expect(freeze(.parakeet, "ja").languageMode == .auto)
    #expect(freeze(.parakeet, "de").languageMode == .locked("de"))
    #expect(freeze(.whisper, "ja").languageMode == .locked("ja"))
    let cohere = freeze(.cohereLarge, "ja")
    #expect(cohere.languageMode == .locked("ja") && cohere.backendType == .cohere)
    #expect(cohere.speechModelRaw == "cohere-large")
    #expect(freeze(.cohereSmall, "ru").languageMode == .auto)
  }

  @Test("the settings-change event reports the preference as a closed value")
  func settingsTelemetryProjection() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    settings.englishSpelling = .british
    #expect(SettingsProjection.logicals(for: .englishSpelling) == [.englishSpelling])
    #expect(SettingsProjection.Logical.englishSpelling.rawValue == "english_spelling")
    #expect(SettingsProjection.value(for: .englishSpelling, settings: settings, list: CloudModelListSeed.current) == "british")
  }
}
