import AppKit
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// #3142 Phase 5B: the language of EnviousWispr's own interface, chosen in Settings >
/// Appearance without changing macOS.
///
/// The choice is the app's per-app `AppleLanguages` override, in its bundle's defaults domain: the
/// same value macOS System Settings > Language & Region sets for an app, so this panel and that one
/// read and write one owner. Launched with `-AppleLanguages (de)`, `Bundle.main` and
/// `Locale.current` both follow it (`interface-localization.md` FACT:
/// app-language-drives-locale-current); the saved override, permission prompts, the Services title
/// and number and date formatting will be checked in the #3142 Phase 5 live checks. "System default"
/// removes the override, whichever panel set it, and the app follows the Mac's language list again.
/// macOS applies it at launch, so a change takes effect after a relaunch.
struct AppLanguagePreference {
  static let key = "AppleLanguages"

  let defaults: UserDefaults
  /// The defaults domain the choice lives in: the bundle identifier (a test passes its suite).
  let domain: String
  /// `Bundle.localizations` of the app: the list can only offer what the bundle ships.
  let shipped: [String]

  static var live: AppLanguagePreference {
    AppLanguagePreference(
      defaults: .standard, domain: Bundle.main.bundleIdentifier ?? "",
      shipped: Bundle.main.localizations)
  }

  /// The languages to offer, English first, never `Base`.
  var languages: [String] {
    shipped.filter { $0 != "Base" }.sorted { ($0 == "en" ? 0 : 1, $0) < ($1 == "en" ? 0 : 1, $1) }
  }

  /// The effective per-app override (set here or in System Settings), or nil for "System
  /// default". Read from the app's domain only: `UserDefaults.standard` would also return the
  /// Mac's global list, which is not an override.
  var choice: String? {
    let list = defaults.persistentDomain(forName: domain)?[Self.key] as? [String]
    guard let first = list?.first else { return nil }
    if languages.contains(first) { return first }
    // System Settings can store a regional code ("de-DE"); macOS then shows the shipped "de".
    let base = Locale(identifier: first).language.languageCode?.identifier
    return base.flatMap { languages.contains($0) ? $0 : nil }
  }

  /// Sets the app's language; nil ("System default") removes the override. A language the bundle
  /// does not ship changes nothing.
  func choose(_ code: String?) {
    guard let code else {
      defaults.removeObject(forKey: Self.key)
      return
    }
    guard languages.contains(code) else { return }
    defaults.set([code], forKey: Self.key)
  }

  /// Removes a saved override the bundle does not ship (an older version's language, or one
  /// written by hand). `choice` reads it as "System default", so it must not stay in effect where
  /// the picker cannot show or clear it. Run once at launch by `WisprBootstrapper`.
  func forgetUnshippedOverride() {
    guard defaults.persistentDomain(forName: domain)?[Self.key] != nil, choice == nil else { return }
    defaults.removeObject(forKey: Self.key)
  }

  /// The language the app would show if launched now: the override, else the first of the Mac's
  /// preferred languages (`systemPreferences`, `MacProfile.systemLanguages`) that the bundle ships,
  /// else English.
  func languageAtNextLaunch(systemPreferences: [String]) -> String {
    language(forChoice: choice, systemPreferences: systemPreferences)
  }

  /// The language a given choice resolves to (nil is "System default"), without reading or
  /// writing the saved override; the picker asks this of its own selection.
  func language(forChoice code: String?, systemPreferences: [String]) -> String {
    if let code, languages.contains(code) { return code }
    return Bundle.preferredLocalizations(from: languages, forPreferences: systemPreferences).first ?? "en"
  }

  /// A language named in its own language ("Deutsch", "English"), never translated.
  static func name(of code: String) -> String {
    Locale(identifier: code).localizedString(forLanguageCode: code)?.localizedCapitalized ?? code
  }
}

/// Quits EnviousWispr and opens it again once it has gone, so a setting read only at launch
/// applies: a new interface language, or a changed "Send crash reports" switch (#3269).
enum AppRelauncher {
  /// Whether quitting now would lose work in flight that SwiftUI can observe: a dictation
  /// (recording to polishing), a file transcription (reading the chosen file, transcribing or
  /// polishing, or the engine still held after Stop), or a speaker-analysis retry that has not
  /// written its result yet. Model downloads do not block relaunch. A normal quit preserves
  /// app-managed partial downloads. If a local AI polish download is still paused after
  /// relaunch, the user can press Resume (#4845). The clipboard
  /// restore just after a dictation is not observable, so `relaunchWhenSafe` waits it out at the
  /// click instead of it disabling the button (which could then stay disabled). The ONE owner
  /// for every relaunch the user asks for from Settings.
  @MainActor static func workInFlight(
    dictationActive: Bool, fileImport: FileImportCoordinator?
  ) -> Bool {
    if dictationActive { return true }
    guard let fileImport else { return false }
    if case .reading = fileImport.state { return true }  // decoding the chosen file
    return fileImport.isRunning || fileImport.isEngineHeld || fileImport.speakerStepState == .inProgress
  }

  /// A shell waits for this process to exit (up to 5 minutes; quitting runs
  /// `applicationWillTerminate` cleanup first) and only then opens the same bundle, so `open` can
  /// never activate the old copy; `-n` makes it launch this bundle even while another copy with
  /// the same bundle identifier runs. If the process never exits, the shell opens nothing and the
  /// running app stays. A refused quit stops the shell at once (#4785); the wait is also bounded,
  /// so a quit that never returns cannot leave a shell that would reopen the app whenever the user
  /// later quits it. Quit cleanup takes seconds, so an exit that
  /// lands just after the last check is not a practical case. Terminate is requested only once the
  /// shell is running. The case left without an app is `open` itself failing after the quit; the
  /// user then opens it by hand.
  /// Whether a recovered recording is being replayed (`RecoveryCoordinator.isRecovering`) or a
  /// recording is starting but not yet active (`EngineCoordinator.isMintingAnySession`, the
  /// window recovery also treats as dictation). A quit then abandons the replay, which can lose the
  /// only saved audio, or the recording the user just started, silently. Not observable, so read
  /// at the click like the clipboard restore. Wired once by `WisprBootstrapper`.
  @MainActor static var backgroundWorkInFlight: @MainActor () -> Bool = { false }

  /// The production `backgroundWorkInFlight` (#3142 5B, #3972 C4a): a recovery replay, a
  /// recording start, or EnviousMeet work a relaunch would lose (capture, a running pass unit,
  /// file reads or a checkpoint write, a commit, a deletion). A queued meeting alone resumes.
  @MainActor static func backgroundWork(
    isRecovering: @escaping @MainActor () -> Bool, isMinting: @escaping @MainActor () -> Bool,
    meetings: MeetingCoordinator
  ) -> @MainActor () -> Bool {
    { [weak meetings] in isRecovering() || isMinting() || (meetings?.isWorkInFlight ?? false) }
  }

  /// #4532: why a relaunch request ended without quitting.
  enum NotRelaunched: Equatable {
    /// Work in flight, a clipboard restore that never settled, or another request already pending.
    case busy
    case helperFailed
    /// AppKit returned control to the running app.
    case quitRefused
    /// #4532: a waiting repair restart was no longer wanted (the shortcut recovered).
    case notWanted
  }

  /// The two OS effects of a relaunch. Live: the helper shell and `NSApp.terminate`.
  struct Effects {
    /// Starts the helper; returns the action that disarms it, or nil when it did not start.
    var startHelper: @MainActor () -> (@MainActor () -> Void)?
    var terminate: @MainActor () -> Void
  }

  /// #4532 W2'': armed right before the quit request, run once by AppKit's termination callback
  /// (`WisprBootstrapper.applicationWillTerminate`), cleared if the quit is refused.
  @MainActor private static var terminationCommit: (@MainActor () -> Void)?

  /// Called first thing by the termination callback, before any teardown.
  @MainActor static func runTerminationCommit() {
    let commit = terminationCommit
    terminationCommit = nil
    commit?()
  }

  /// Relaunches once the clipboard restore that follows a dictation has finished
  /// (`ClipboardCleanup.hasPending`, the window the update installer also refuses; about 200 ms),
  /// waiting up to 2 seconds. Does nothing if `stillBusy` turns true, `backgroundWorkInFlight` is
  /// true, or the restore never settles. One request at a time, from either button.
  /// `onTerminationCommit` runs inside the termination callback once AppKit commits the quit;
  /// `onNotRelaunched` says why no quit happened, once (#4532).
  @MainActor static func relaunchWhenSafe(
    stillBusy: @escaping @MainActor () -> Bool,
    onTerminationCommit: (@MainActor () -> Void)? = nil,
    onNotRelaunched: (@MainActor (NotRelaunched) -> Void)? = nil
  ) {
    guard !relaunchPending else {
      onNotRelaunched?(.busy)
      return
    }
    relaunchPending = true
    Task { @MainActor in
      for _ in 0..<40 where ClipboardCleanup.hasPending {
        try? await Task.sleep(for: .milliseconds(50))
      }
      // #4785: decide and quit on the next main run loop turn, outside this main-actor job. A quit
      // owner may answer "later" and reply from a main-actor task (#4086 Custom Words saves, the
      // #4254 DEBUG witness gate). AppKit waits for that reply in a nested loop that runs no
      // main-queue work while the job that called `terminate` is still running, so quitting from
      // this task (or from `DispatchQueue.main.async`) never finishes. A run loop block is not a
      // main-queue job. The work checks run in the same block, right before the quit.
      RunLoop.main.perform(inModes: [.default]) {
        MainActor.assumeIsolated {
          defer { relaunchPending = false }
          if let reason = decide(stillBusy: stillBusy, commit: onTerminationCommit) {
            onNotRelaunched?(reason)
          }
        }
      }
    }
  }

  /// #4532 (founder 2026-12-04): the repair restart waits for busy work to end instead of being
  /// refused. While `stillWanted` holds, it checks `isBusy` (dictation, file import, Setup) and the
  /// shared relaunch guards once per `wait`, then asks `relaunch` (normally `relaunchWhenSafe`, whose
  /// final check still refuses at the last moment). A last-moment `.busy` refusal goes back to
  /// waiting. `onNotRelaunched` runs once, when the request is no longer wanted or the quit failed
  /// for another reason. `sharedBusy` is the app-wide guard set (injected by tests only).
  @MainActor static func relaunchWhenIdle(
    isBusy: @escaping @MainActor () -> Bool,
    stillWanted: @escaping @MainActor () -> Bool,
    onTerminationCommit: @escaping @MainActor () -> Void,
    onNotRelaunched: @escaping @MainActor (NotRelaunched) -> Void,
    sharedBusy: @escaping @MainActor () -> Bool = {
      relaunchPending || ClipboardCleanup.hasPending || backgroundWorkInFlight()
    },
    wait: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(1)) },
    relaunch: @escaping @MainActor (
      _ stillBusy: @escaping @MainActor () -> Bool,
      _ commit: @escaping @MainActor () -> Void,
      _ notRelaunched: @escaping @MainActor (NotRelaunched) -> Void
    ) -> Void = { stillBusy, commit, notRelaunched in
      relaunchWhenSafe(
        stillBusy: stillBusy, onTerminationCommit: commit, onNotRelaunched: notRelaunched)
    }
  ) {
    Task { @MainActor in
      while stillWanted() {
        if isBusy() || sharedBusy() {
          await wait()
          continue
        }
        relaunch({ isBusy() || !stillWanted() }, onTerminationCommit) { reason in
          if reason == .busy, stillWanted() {
            relaunchWhenIdle(
              isBusy: isBusy, stillWanted: stillWanted, onTerminationCommit: onTerminationCommit,
              onNotRelaunched: onNotRelaunched, sharedBusy: sharedBusy, wait: wait,
              relaunch: relaunch)
          } else {
            onNotRelaunched(reason == .busy ? .notWanted : reason)
          }
        }
        return
      }
      onNotRelaunched(.notWanted)
    }
  }

  /// True from a Settings relaunch request until its final decision has run, so a second click (or
  /// the other button) cannot start a second helper shell before AppKit handles the first (#4785).
  @MainActor private static var relaunchPending = false

  /// The final decision, on the main run loop right before the quit. Returns why no quit happened;
  /// a committed quit never returns.
  @MainActor static func decide(
    stillBusy: () -> Bool, commit: (@MainActor () -> Void)?, effects: Effects = .live
  ) -> NotRelaunched? {
    guard !ClipboardCleanup.hasPending, !backgroundWorkInFlight(), !stillBusy() else {
      return .busy
    }
    guard let disarmHelper = effects.startHelper() else { return .helperFailed }
    terminationCommit = commit
    effects.terminate()
    // AppKit returned control (the quit was refused, e.g. a Custom Words save failed): disarm the
    // commit and the restart so a later ordinary Quit does not reopen the app (#4785).
    terminationCommit = nil
    disarmHelper()
    return .quitRefused
  }

  /// Starts the helper shell; returns its disarm action, or nil when it did not start.
  @MainActor fileprivate static func startHelper() -> (@MainActor () -> Void)? {
    let pid = ProcessInfo.processInfo.processIdentifier
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    // The bundle path arrives as $0, never interpolated into the script.
    process.arguments = [
      "-c",
      "for _ in $(seq 1 1500); do kill -0 \(pid) 2>/dev/null || exec /usr/bin/open -n \"$0\"; sleep 0.2; done",
      Bundle.main.bundleURL.path,
    ]
    do {
      try process.run()
    } catch {
      Task {
        await AppLogger.shared.log(
          "[AppLanguage] relaunch helper did not start: \(error.localizedDescription)", level: .info,
          category: "AppLanguage")
      }
      return nil
    }
    Task {
      await AppLogger.shared.log(
        "[AppLanguage] relaunching to apply a launch-time setting", level: .info,
        category: "AppLanguage")
    }
    return { if process.isRunning { process.terminate() } }
  }
}

extension AppRelauncher.Effects {
  @MainActor static let live = Self(
    startHelper: { AppRelauncher.startHelper() }, terminate: { NSApp.terminate(nil) })
}
