import EnviousWisprCore
import Foundation

#if canImport(Speech)
  import Speech
#endif

/// One Apple speech language, as the settings page shows it (#2080).
package struct LivePreviewPack: Sendable, Equatable, Identifiable {
  /// BCP-47 tag, e.g. `fr-FR`. Also the identity, because Apple's set is keyed by locale.
  package var id: String { tag }
  package let tag: String
  /// Endonym where the system knows one, e.g. `Français`, falling back to the tag.
  package let nativeName: String
  /// Name in the user's own language, e.g. `French`.
  package let localizedName: String
  /// Installed for THIS catalogue's module (dictation or meeting).
  package let isInstalled: Bool
  /// #5123: set when the user keeps this language, judged across BOTH modules, so a language kept
  /// from the meeting card still reaches the dictation sheet's Remove without reading as installed
  /// for dictation.
  package let keptStatus: KeptStatus?

  package init(
    tag: String, nativeName: String, localizedName: String, isInstalled: Bool,
    keptStatus: KeptStatus? = nil
  ) {
    self.tag = tag
    self.nativeName = nativeName
    self.localizedName = localizedName
    self.isInstalled = isInstalled
    self.keptStatus = keptStatus
  }
}

/// What one Download press ended with (#5123): the keep decision and the system's fresh list.
package struct PackInstallResult: Sendable, Equatable {
  package let outcome: KeepCommit
  package let packs: [LivePreviewPack]
  package let kept: [LivePreviewPack]
  package let limit: Int
}

/// The sheet's whole picture from ONE read of this module's installed list (#5123): the rows, the
/// kept languages and the live limit. One read, so a refresh cannot mix two moments.
package struct PackCatalogState: Sendable, Equatable {
  package let packs: [LivePreviewPack]
  package let kept: [LivePreviewPack]
  package let limit: Int
}

/// How one Download press ended, for telemetry (#5140). Raw values are the PostHog `outcome`.
package enum PackInstallOutcome: String, Sendable {
  case kept
  case installedUnsecured = "installed_unsecured"
  case keepFailed = "keep_failed"
  case notInstalled = "not_installed"
  case failed, cancelled
  case refusedLimit = "refused_limit"
  case refusedBusy = "refused_busy"
  case refusedNoSlot = "refused_no_slot"
  case claimFailed = "claim_failed"
}

/// What the catalogue tells telemetry (#5140). Metadata only: a tag from Apple's list and counts.
package enum PackReport: Sendable {
  /// Counts are nil on exits that end before the post-commit read.
  case installEnded(
    tag: String, outcome: PackInstallOutcome, keptCount: Int?, keptLimit: Int?, error: (any Error)?)
  /// One opted-in sheet read: every kept language both Apple module lists lack (sorted, possibly
  /// empty, so telemetry also learns which kept languages are present again).
  case keptMissing(tags: [String], keptCount: Int, keptLimit: Int)
}

/// Reports which Apple speech packs exist and installs one on request (#2080).
///
/// **Separate from `LivePreviewEngine` on purpose.** That protocol is about the ONE engine
/// serving the current recording; this is a many-language query performed with no recording in
/// flight. Different cardinality, different lifetime, so folding it into the engine would have
/// made every engine implement a catalogue it has no use for.
///
/// Lives in this module rather than the app shell because every Apple Speech call already does
/// (#2078), and moving asset enumeration up to AppKit would re-create precisely the
/// app-shell-owns-engine-internals problem that module boundary was drawn to remove.
///
/// **Never reserves in order to enumerate.** `AssetInventory.status(forModules:)` reads
/// `.supported` until a locale is reserved, so it is useless as a cheap on-disk check;
/// `installedLocales` answers the whole set in one call with no claim taken.
package actor ApplePackCatalog {

  /// Every Apple entry point this type uses, as narrow async closures.
  ///
  /// **The injection seam is load-bearing, not ceremony.** Apple's inventory API is entirely
  /// static, so without this there is no way to drive `install(tag:)` from a test at all — the
  /// plan's "test against a fake inventory" would have been unimplementable. Production wraps the
  /// real calls; tests supply deterministic closures. No Speech type crosses into AppKit either
  /// way, because these are plain strings.
  package struct Dependencies: Sendable {
    package var supportedTags: @Sendable () async -> [String]
    package var installedTags: @Sendable () async -> [String]
    /// #5167: readable only here, so nothing outside `install(tag:)` can start Apple's installation
    /// request (which can reserve on its own) around the claim owner's `confirmTransfer`.
    fileprivate let install: @Sendable (String) async throws -> Void
    /// #5123: installed tags across BOTH Apple modules, for kept status. A kept language is kept
    /// at the locale level (one claim covers it), so a meeting-only download must not read as
    /// missing from the dictation catalogue. Nil means this catalogue's own list.
    package var anyModuleInstalledTags: (@Sendable () async -> [String])?

    package init(
      supportedTags: @escaping @Sendable () async -> [String],
      installedTags: @escaping @Sendable () async -> [String],
      install: @escaping @Sendable (String) async throws -> Void,
      anyModuleInstalledTags: (@Sendable () async -> [String])? = nil
    ) {
      self.supportedTags = supportedTags
      self.installedTags = installedTags
      self.install = install
      self.anyModuleInstalledTags = anyModuleInstalledTags
    }
  }

  private let deps: Dependencies

  /// The one owner of every locale claim. Injected so a test drives the real transaction rather
  /// than a stand-in for it — the reason #2145 was invisible to this suite for two releases.
  ///
  /// **No default, deliberately (cloud review, PR #2153).** A `= .shared` default meant a caller who
  /// injected `dependencies` and forgot `claims` reached the process-wide live `AssetInventory`
  /// anyway — so a catalogue that looked fully faked would take a REAL claim on the machine running
  /// the tests. Requiring the argument makes that unwriteable rather than merely unlikely.
  private let claims: LocaleClaims

  /// Debug-log sink (#5123: downloads, keeps, removals). No-op by default so test catalogues stay
  /// silent; the live factories pass `ApplePackCatalog.appLog`.
  private let log: @Sendable (String) async -> Void

  /// Telemetry sink (#5140). Synchronous on purpose: the catalogue never waits on telemetry.
  /// No-op by default; only the live factories pass one.
  private let report: @Sendable (PackReport) -> Void

  package init(
    dependencies: Dependencies, claims: LocaleClaims,
    log: @escaping @Sendable (String) async -> Void = { _ in },
    report: @escaping @Sendable (PackReport) -> Void = { _ in }
  ) {
    self.deps = dependencies
    self.claims = claims
    self.log = log
    self.report = report
  }

  /// The app's debug log, labelled with which Apple module this catalogue serves (#5123).
  package static func appLog(_ label: String) -> @Sendable (String) async -> Void {
    { await AppLogger.shared.log("LIVE_PREVIEW pack \(label) \($0)", category: "LivePreview") }
  }

  /// Every supported language with its current installed state.
  ///
  /// Read live every time. macOS stages these as auto-assets and may PURGE one to reclaim disk,
  /// so a pack that was installed last month can be gone; caching installed-ness would show the
  /// user a state the system no longer agrees with. This list is the same asset set System
  /// Settings shows, and if the two disagree we are the ones who are wrong.
  ///
  /// Read-only: never reserves, so opening the page cannot take a slot (#5123).
  package func snapshot() async -> [LivePreviewPack] {
    await state().packs
  }

  /// Rows, kept languages and the live limit from one read of the installed lists.
  ///
  /// `reportMissing` (#5140, the dictation sheet's fresh visit only) reports each kept language
  /// both Apple module lists lack. The whole batch is dropped if the kept record changed during
  /// the read, so a keep or Remove racing the read never reads as macOS deleting a language.
  package func state(reportMissing: Bool = false) async -> PackCatalogState {
    let revisionBefore = reportMissing ? await claims.keptRevision : 0
    let installed = Set(await deps.installedTags())
    let supported = await deps.supportedTags()
    var anyModule = installed
    if let readAll = deps.anyModuleInstalledTags { anyModule = Set(await readAll()) }
    let status = await claims.keptStatus(installed: anyModule)
    let limit = await claims.limit()
    await log("snapshot installed=\(installed.count) supported=\(supported.count) kept=\(status.count)")
    if reportMissing, await claims.keptRevision == revisionBefore {
      let missing = status.filter { $0.value == .missing }.keys.sorted()
      report(.keptMissing(tags: missing, keptCount: status.count, keptLimit: limit))
    }
    let byName: (LivePreviewPack, LivePreviewPack) -> Bool = {
      $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending
    }
    let packs = supported.map { tag in
      LivePreviewPack(
        tag: tag, nativeName: Self.nativeName(for: tag), localizedName: Self.localizedName(for: tag),
        isInstalled: installed.contains(tag), keptStatus: status[tag])
    }
    // Every kept tag, including one kept from the other module that THIS module does not list:
    // each stays reachable for Remove, without adding an undownloadable row to `packs` (whose count
    // the page shows as "N of M installed").
    let kept = status.map { tag, keptStatus in
      LivePreviewPack(
        tag: tag, nativeName: Self.nativeName(for: tag), localizedName: Self.localizedName(for: tag),
        isInstalled: installed.contains(tag), keptStatus: keptStatus)
    }
    return PackCatalogState(packs: packs.sorted(by: byName), kept: kept.sorted(by: byName), limit: limit)
  }

  /// Install one pack and keep its claim, so macOS does not delete it (#5123).
  ///
  /// **Begin, install, end — on EVERY exit path after admission**, including the throwing one and
  /// cancellation: `LocaleClaims` pairs one `endKeepDownload` with each successful begin, and an
  /// unpaired begin would leave the app-wide download slot taken for the rest of the run.
  ///
  /// Releasing used to follow every download, on the reading that "release does not uninstall"
  /// (8 installed before and after, an immediate read). #5123 measured the opposite in the bundled
  /// app: macOS deleted the language within seconds of the release, and holding the claim kept it
  /// across relaunch. So the claim stays until the user presses Remove.
  ///
  /// **The claim is protected for the whole transfer** (`LocaleClaims`' running download, #5167), so
  /// no sweep gives it back before `downloadAndInstall` consumes it.
  ///
  /// Returns a fresh snapshot rather than assuming success, so the caller renders what the system
  /// now says.
  package func install(tag: String) async throws -> PackInstallResult {
    let locale = Locale(identifier: tag)
    let started = ContinuousClock.now
    await log("install start tag=\(tag)")
    let attempt: KeepAttempt
    do {
      attempt = try await claims.beginKeepDownload(locale)
    } catch let error as KeepAdmissionError {
      await log("install refused tag=\(tag) reason=\(error)")
      switch error {
      case .limitReached:
        refused(tag, .refusedLimit)
        throw ApplePackCatalogError.keepLimitReached
      case .downloadInProgress:
        refused(tag, .refusedBusy)
        throw ApplePackCatalogError.downloadInProgress
      case .otherCopyRunning:
        // #5167: another copy of the app shares our claim list; the existing "try again later".
        refused(tag, .refusedNoSlot)
        throw ApplePackCatalogError.noFreeSlot
      }
    } catch {
      await log("install claim_failed tag=\(tag) error=\(String(reflecting: error))")
      if error is CancellationError {
        refused(tag, .cancelled)
      } else if Self.isCapacityRefusal(error) {
        refused(tag, .refusedNoSlot)
        throw ApplePackCatalogError.noFreeSlot
      } else {
        refused(tag, .claimFailed, error: error)
      }
      throw error
    }
    var installError: (any Error)?
    // #5167: Apple's installation request can reserve on its own, so it starts only while this is
    // still the running download and no other copy of the app shares our claim list.
    if await claims.confirmTransfer(attempt) {
      do {
        try await deps.install(tag)
      } catch {
        installError = error
      }
    } else {
      // Declined for cancellation is a cancel; declined for another copy is "try again later".
      installError = Task.isCancelled ? CancellationError() : KeepAdmissionError.otherCopyRunning
    }
    let outcome: InstallOutcome
    if installError is CancellationError || Task.isCancelled {
      outcome = .cancelled
    } else if installError != nil {
      outcome = .failed
    } else {
      outcome = Set(await deps.installedTags()).contains(tag) ? .installed : .missing
    }
    let commit = await claims.endKeepDownload(attempt, outcome: outcome)
    let fresh = await state()
    await log(
      "install end tag=\(tag) claim=\(attempt.claim.rawValue) install=\(outcome.rawValue) keep=\(commit.rawValue) elapsed_ms=\(Self.ms(since: started))"
    )
    // One decision for both the report and the exit (#5140), in the order this code always threw.
    let ended: PackInstallOutcome
    let thrown: (any Error)?
    if let installError, installError is CancellationError {
      ended = .cancelled
      thrown = installError
    } else if let installError,
      Self.isCapacityRefusal(installError) || installError as? KeepAdmissionError == .otherCopyRunning
    {
      // #5167: code 11 from Apple's installation request (it can reserve on its own), or another
      // copy starting before the transfer: the existing retryable "try again later".
      ended = .refusedNoSlot
      thrown = ApplePackCatalogError.noFreeSlot
    } else if let installError {
      ended = .failed
      thrown = installError
    } else if commit != .kept && (outcome == .cancelled || Task.isCancelled) {
      // After the last suspension: cancellation that landed during the final reads must not report
      // a success (or a misleading notInstalled) for a download the claim owner declined to keep.
      // A keep already saved stands: the sheet must show the language the record now holds.
      ended = .cancelled
      thrown = CancellationError()
    } else if outcome == .missing {
      // #4937: with no claim Apple can return without fetching; say so instead of ending silently.
      ended = .notInstalled
      thrown = ApplePackCatalogError.notInstalled
    } else {
      switch commit {
      case .kept: ended = .kept; thrown = nil
      case .installedUnsecured: ended = .installedUnsecured; thrown = nil
      case .limitReached:
        // #5167: another copy kept languages during the transfer; the existing limit notice.
        ended = .refusedLimit; thrown = ApplePackCatalogError.keepLimitReached
      case .failed: ended = .keepFailed; thrown = nil
      }
    }
    report(
      .installEnded(
        tag: tag, outcome: ended, keptCount: fresh.kept.count, keptLimit: fresh.limit,
        error: ended == .failed ? installError : nil))
    if let thrown { throw thrown }
    return PackInstallResult(outcome: commit, packs: fresh.packs, kept: fresh.kept, limit: fresh.limit)
  }

  /// An install that ended at admission, before any count was read (#5140).
  private func refused(_ tag: String, _ outcome: PackInstallOutcome, error: (any Error)? = nil) {
    report(.installEnded(tag: tag, outcome: outcome, keptCount: nil, keptLimit: nil, error: error))
  }

  /// Returns once a pending Remove of `tag` has released its claim or been undone (#5123).
  package func waitUntilRemovalSettles(tag: String) async {
    await claims.waitUntilRemovalSettles(Locale(identifier: tag))
  }

  /// How many languages may be kept on this Mac right now (#5123), from the claim owner.
  package func keepLimit() async -> Int { await claims.limit() }

  /// The user's Remove (#5123): stop keeping `tag`, then report what the system now lists.
  package func remove(tag: String) async -> (result: RemoveResult, state: PackCatalogState) {
    let result = await claims.remove(Locale(identifier: tag))
    await log("remove tag=\(tag) result=\(result.rawValue)")
    return (result, await state())
  }

  /// Once at launch (#5123, #5167): give back every claim that is not kept, then re-take missing
  /// kept claims. The installed lists (both Apple modules) are read inside the claim transaction.
  package static func reconcileAtLaunch(
    claims: LocaleClaims, copies: AppCopies,
    anyModuleInstalledTags: @escaping @Sendable () async -> [String]
  ) async {
    await claims.reconcileAtLaunch(
      copies: copies, installed: { Set(await anyModuleInstalledTags()) })
  }

  /// Apple's "too many reserved locales" refusal (`SFSpeechErrorDomain` 11), measured for #2145.
  static func isCapacityRefusal(_ error: any Error) -> Bool {
    let ns = error as NSError
    return ns.domain == "SFSpeechErrorDomain" && ns.code == 11
  }

  private static func ms(since start: ContinuousClock.Instant) -> Int64 {
    let d = ContinuousClock.now - start
    return d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000
  }

  static func nativeName(for tag: String) -> String {
    let locale = Locale(identifier: tag)
    return locale.localizedString(forIdentifier: tag)?.capitalized(with: locale)
      ?? locale.localizedString(forLanguageCode: locale.language.languageCode?.identifier ?? tag)
      ?? tag
  }

  /// Package-visible so the settings page names the active language through the SAME helper the
  /// rows use. Formatting it twice invites the header and the list to disagree about one language.
  package static func localizedName(for tag: String) -> String {
    Locale.current.localizedString(forIdentifier: tag)
      ?? Locale.current.localizedString(forLanguageCode: tag)
      ?? tag
  }
}

#if canImport(Speech)
  @available(macOS 26.0, *)
  extension ApplePackCatalog.Dependencies {
    /// The real Apple asset catalogue for one module kind (#4105): dictation's live preview
    /// packs, or EnviousMeet's meeting module, whose assets are separate (an installed dictation
    /// language does not install the meeting module). Enumeration and installation only —
    /// claiming the locale is `LocaleClaims`' job, reached from `install(tag:)`, so this seam
    /// carries no claim policy at all and cannot drift from the recognizer's copy the way the
    /// deleted one did. Modules come from `AppleTranscriberFactory`.
    package static func live(_ kind: AppleTranscriberKind) -> ApplePackCatalog.Dependencies {
      .init(
        supportedTags: {
          // Unavailable hardware lists nothing, so no row can offer a download that cannot run.
          guard AppleTranscriberFactory.isAvailable(kind) else { return [] }
          return await AppleTranscriberFactory.supportedLocales(kind).map { $0.identifier(.bcp47) }
        },
        installedTags: {
          guard AppleTranscriberFactory.isAvailable(kind) else { return [] }
          return await AppleTranscriberFactory.installedLocales(kind).map { $0.identifier(.bcp47) }
        },
        install: { tag in
          guard AppleTranscriberFactory.isAvailable(kind) else {
            throw ApplePackCatalogError.moduleUnavailable
          }
          let module = AppleTranscriberFactory.makeModule(kind, locale: Locale(identifier: tag))
          guard
            let request = try await AssetInventory.assetInstallationRequest(
              supporting: [module.speechModule])
          else {
            // Already present; Apple returns nil when there is nothing to fetch.
            await ApplePackCatalog.appLog(kind.rawValue)("request nil tag=\(tag)")
            return
          }
          await ApplePackCatalog.appLog(kind.rawValue)("request download tag=\(tag)")
          try await request.downloadAndInstall()
          await ApplePackCatalog.appLog(kind.rawValue)("request done tag=\(tag)")
        },
        anyModuleInstalledTags: { await anyModuleInstalledTags() }
      )
    }

    /// Installed tags across both Apple modules (#5123): kept status and launch restoration judge
    /// a kept language at the locale level.
    package static func anyModuleInstalledTags() async -> [String] {
      var tags = Set<String>()
      for kind in [AppleTranscriberKind.dictation, .meeting] where AppleTranscriberFactory.isAvailable(kind) {
        tags.formUnion(await AppleTranscriberFactory.installedLocales(kind).map { $0.identifier(.bcp47) })
      }
      return tags.sorted()
    }
  }
#endif

/// Why an install could not start.
package enum ApplePackCatalogError: Error, Equatable {
  /// This Mac cannot run the requested module (`SpeechTranscriber.isAvailable` is false).
  case moduleUnavailable
  /// The installer returned but the pack is still missing (#4937: typically after an unclaimed run).
  case notInstalled
  /// #5123: the user already keeps as many languages as macOS allows us; Remove one first.
  case keepLimitReached
  /// #5123: Apple refused another claim (every slot on this Mac is taken).
  case noFreeSlot
  /// #5123: another language download is running; one at a time across the app.
  case downloadInProgress
}
