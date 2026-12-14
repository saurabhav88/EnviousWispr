import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3142 Phase 5B: the Settings > Appearance language choice, against a private defaults suite
/// (never the test host's own domain, which is the app's).
@Suite("App language preference", .tags(.productOutcome))
struct AppLanguagePreferenceTests {
  private static func preference(shipped: [String] = ["Base", "de", "en"]) -> (
    AppLanguagePreference, UserDefaults, String
  ) {
    let suite = "AppLanguagePreferenceTests.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(suite)!
    return (
      AppLanguagePreference(defaults: defaults, domain: suite, shipped: shipped), defaults, suite
    )
  }

  @Test("Offers what the bundle ships, English first, never Base")
  func offersShippedLanguages() {
    let (preference, _, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    #expect(preference.languages == ["en", "de"])
  }

  /// #3142 French slice: a bundle that ships French offers it after English, named in French,
  /// and a regional French list from System Settings resolves to the shipped "fr".
  @Test("A bundle shipping French offers Français, and a regional French override reads as fr")
  func offersShippedFrench() {
    let (preference, defaults, suite) = Self.preference(shipped: ["Base", "de", "en", "fr"])
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    #expect(preference.languages == ["en", "de", "fr"])
    #expect(AppLanguagePreference.name(of: "fr") == "Français")
    defaults.set(["fr-CA"], forKey: "AppleLanguages")
    #expect(preference.choice == "fr")
    preference.choose("fr")
    #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["fr"])
  }

  /// #3142 Spanish slice: one neutral "es" serves Spain and Latin America, so a regional Spanish
  /// list from System Settings (Mexico here) resolves to the shipped "es", named in Spanish.
  @Test("A bundle shipping Spanish offers Español, and a regional Spanish override reads as es")
  func offersShippedSpanish() {
    let (preference, defaults, suite) = Self.preference(shipped: ["Base", "de", "en", "es", "fr"])
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    #expect(preference.languages == ["en", "de", "es", "fr"])
    #expect(AppLanguagePreference.name(of: "es") == "Español")
    defaults.set(["es-MX"], forKey: "AppleLanguages")
    #expect(preference.choice == "es")
    preference.choose("es")
    #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["es"])
  }

  @Test("Nothing chosen reads as System default")
  func nothingChosenIsSystemDefault() {
    let (preference, _, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    #expect(preference.choice == nil)
  }

  @Test("Choosing German writes the app's own language list, and reads back")
  func choosingGermanWritesAndReadsBack() {
    let (preference, defaults, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    preference.choose("de")
    #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["de"])
    #expect(preference.choice == "de")
  }

  @Test("System default removes the override")
  func systemDefaultRemovesTheOverride() {
    let (preference, defaults, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    preference.choose("de")
    preference.choose(nil)
    #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
    #expect(preference.choice == nil)
  }

  @Test("A language the bundle does not ship is never written, and changes nothing")
  func unshippedLanguageChangesNothing() {
    let (preference, defaults, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    preference.choose("de")
    preference.choose("fr")
    #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["de"])
    #expect(preference.choice == "de")
  }

  @Test("A stored language the bundle no longer ships reads as System default and is forgotten")
  func storedUnshippedLanguageReadsAsSystemDefault() {
    let (preference, defaults, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    defaults.set(["fr"], forKey: "AppleLanguages")
    #expect(preference.choice == nil)
    preference.forgetUnshippedOverride()
    #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
  }

  @Test("Forgetting unshipped overrides keeps shipped and regional ones")
  func forgetKeepsShippedOverrides() {
    let (preference, defaults, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    for stored in [["de"], ["de-AT"]] {
      defaults.set(stored, forKey: "AppleLanguages")
      preference.forgetUnshippedOverride()
      #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == stored)
    }
  }

  @Test("The next launch's language: the override, else the Mac's first shipped language, else English")
  func languageAtNextLaunch() {
    let (preference, _, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    #expect(preference.language(forChoice: preference.choice, systemPreferences: ["de-DE", "en-US"]) == "de")
    #expect(preference.language(forChoice: preference.choice, systemPreferences: ["fr-FR", "en-US"]) == "en")
    #expect(preference.language(forChoice: preference.choice, systemPreferences: ["fr-FR"]) == "en")
    preference.choose("de")
    #expect(preference.language(forChoice: preference.choice, systemPreferences: ["en-US"]) == "de")
    // The picker's own selection, before anything is saved.
    #expect(preference.language(forChoice: nil, systemPreferences: ["en-US"]) == "en")
    #expect(preference.language(forChoice: "fr", systemPreferences: ["de-DE"]) == "de")
  }

  @Test(
    "A regional override from System Settings reads as its shipped language",
    arguments: [["de-DE"], ["de_DE"], ["de-Latn-DE"], ["de-AT", "en-US"]])
  func regionalOverrideReadsAsShippedLanguage(stored: [String]) {
    let (preference, defaults, suite) = Self.preference()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    defaults.set(stored, forKey: "AppleLanguages")
    #expect(preference.choice == "de")
    #expect(preference.language(forChoice: preference.choice, systemPreferences: ["en-US"]) == "de")
  }

  @Test("Each language is named in its own language")
  func languagesAreNamedInTheirOwnLanguage() {
    #expect(AppLanguagePreference.name(of: "de") == "Deutsch")
    #expect(AppLanguagePreference.name(of: "en") == "English")
  }

  /// #4532 (founder 2026-12-04): when this fails, Fix Now during a dictation, a file import or
  /// Setup does nothing, restarts mid-work, or restarts after the shortcut already recovered.
  @MainActor
  @Test("the repair restart waits for busy work, retries a last-moment refusal, stops when unwanted")
  func repairRestartWaitsForIdle() async {
    @MainActor final class Box {
      var busyChecks = 0, waits = 0, relaunches = 0, notRelaunched = 0, ends = 0
      var wanted = true
      var reason: AppRelauncher.NotRelaunched?
      private var waiters = CountWaiters("relaunch-when-idle")
      /// The request ended: a restart was asked for, or "not relaunched" was reported.
      func end() {
        ends += 1
        waiters.notify(reached: ends)
      }
      /// True once the request ended; records a failure instead of hanging if it never does.
      func ended() async -> Bool {
        if ends >= 1 { return true }
        let id = UUID()
        let deadline = Task { @MainActor in
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: fail fast if the signal never arrives
          self.waiters.resume(id: id)
        }
        await withCheckedContinuation { waiters.install(id: id, target: 1, $0) }
        deadline.cancel()
        return ends >= 1
      }
    }
    // Busy for two checks, then idle; the first restart is refused busy at the last moment.
    let idle = Box()
    AppRelauncher.relaunchWhenIdle(
      isBusy: {
        idle.busyChecks += 1
        return idle.busyChecks <= 2
      },
      stillWanted: { idle.wanted }, onTerminationCommit: {},
      onNotRelaunched: { reason in
        idle.reason = reason
        idle.notRelaunched += 1
        idle.end()
      },
      sharedBusy: { false },
      wait: {
        idle.waits += 1
        await Task.yield()
      },
      relaunch: { stillBusy, _, notRelaunched in
        idle.relaunches += 1
        if idle.relaunches == 1 {
          notRelaunched(.busy)
        } else {
          #expect(!stillBusy())
          idle.end()
        }
      })
    #expect(await idle.ended())
    #expect(idle.waits == 2 && idle.relaunches == 2 && idle.notRelaunched == 0)

    // The shortcut recovers while waiting: no restart, one "not relaunched".
    let recovered = Box()
    AppRelauncher.relaunchWhenIdle(
      isBusy: { true }, stillWanted: { recovered.wanted }, onTerminationCommit: {},
      onNotRelaunched: { reason in
        recovered.reason = reason
        recovered.notRelaunched += 1
        recovered.end()
      },
      sharedBusy: { false },
      wait: {
        recovered.waits += 1
        if recovered.waits == 3 { recovered.wanted = false }
        await Task.yield()
      },
      relaunch: { _, _, _ in recovered.relaunches += 1 })
    #expect(await recovered.ended())
    #expect(recovered.waits == 3 && recovered.relaunches == 0 && recovered.notRelaunched == 1)
    #expect(recovered.reason == .notWanted)

    // Another failure (helper or quit refused) ends the request once, without waiting again.
    let failed = Box()
    AppRelauncher.relaunchWhenIdle(
      isBusy: { false }, stillWanted: { true }, onTerminationCommit: {},
      onNotRelaunched: { reason in
        failed.reason = reason
        failed.notRelaunched += 1
        failed.end()
      },
      sharedBusy: { false },
      wait: {
        failed.waits += 1
        await Task.yield()
      },
      relaunch: { _, _, notRelaunched in
        failed.relaunches += 1
        notRelaunched(.helperFailed)
      })
    #expect(await failed.ended())
    #expect(failed.waits == 0 && failed.relaunches == 1 && failed.notRelaunched == 1)
    #expect(failed.reason == .helperFailed)
  }

  /// #4532 W2'': when this fails, a repair restart is lost, acted on after a refused quit (the
  /// app reopens at a later ordinary Quit), or started while work is in flight.
  @MainActor
  @Test("the relaunch commit runs only when AppKit commits the quit, and only once")
  func relaunchCommitTiming() {
    @MainActor final class Log { var lines: [String] = [] }
    let log = Log()
    func effects(helper: Bool, quits: Bool) -> AppRelauncher.Effects {
      var disarm: (@MainActor () -> Void)?
      if helper { disarm = { log.lines.append("disarm") } }
      let startHelper: @MainActor () -> (@MainActor () -> Void)? = {
        log.lines.append("helper")
        return disarm
      }
      let terminate: @MainActor () -> Void = {
        log.lines.append("terminate")
        guard quits else { return }
        AppRelauncher.runTerminationCommit()  // AppKit's termination callback
        AppRelauncher.runTerminationCommit()
      }
      return AppRelauncher.Effects(startHelper: startHelper, terminate: terminate)
    }
    let commit: @MainActor () -> Void = { log.lines.append("commit") }
    let busy = AppRelauncher.decide(
      stillBusy: { true }, commit: commit, effects: effects(helper: true, quits: true))
    #expect(busy == .busy)
    #expect(log.lines.isEmpty)
    let failed = AppRelauncher.decide(
      stillBusy: { false }, commit: commit, effects: effects(helper: false, quits: true))
    #expect(failed == .helperFailed)
    #expect(log.lines == ["helper"])
    log.lines = []
    let refused = AppRelauncher.decide(
      stillBusy: { false }, commit: commit, effects: effects(helper: true, quits: false))
    AppRelauncher.runTerminationCommit()  // a later ordinary Quit
    #expect(refused == .quitRefused)
    #expect(log.lines == ["helper", "terminate", "disarm"])
    log.lines = []
    _ = AppRelauncher.decide(
      stillBusy: { false }, commit: commit, effects: effects(helper: true, quits: true))
    #expect(log.lines == ["helper", "terminate", "commit", "disarm"])
  }
}
