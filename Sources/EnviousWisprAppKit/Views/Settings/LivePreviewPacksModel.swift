import EnviousWisprCore
import EnviousWisprLivePreview
import Foundation
import Observation

/// Drives the Apple language-pack list on the Live Preview settings page (#2080).
///
/// Owns the async lifecycle so the view stays declarative: it reads the catalogue, tracks the one
/// install in flight, and re-reads afterwards rather than assuming the install worked.
@MainActor
@Observable
final class LivePreviewPacksModel {

  enum LoadState: Equatable {
    case loading
    /// The list could not be read at all. Distinct from an empty list on purpose: "we could not
    /// ask macOS" and "macOS supports nothing" are different facts and must not look alike.
    case failed
    case loaded([LivePreviewPack])
  }

  /// What the preview will actually do for the user's CURRENT language setting.
  ///
  /// The page listed inventory and never answered the only question a user has — "what language
  /// will my words appear in?" — so nine installed languages told you nothing about which one is
  /// live. Resolved through the SAME path a recording takes, so the page cannot disagree with what
  /// happens when you press record.
  enum ActiveLanguage: Equatable {
    /// Resolved and installed. `tag` marks the row that is genuinely in use.
    case ready(tag: String, name: String)
    /// Resolved, but this Mac does not have it. The one language whose Download matters.
    case needsDownload(name: String)
    /// Apple cannot transcribe the chosen language at all.
    case unsupportedLanguage
    /// Below macOS 26; the preview cannot run here.
    case unsupportedSystem
  }

  private(set) var active: ActiveLanguage?

  /// **The language `active` was resolved FOR**, so a reader can tell whether it
  /// still describes the language currently selected.
  ///
  /// #2154, cloud review r2. `load()` refuses to run while an install is in
  /// flight, and `.task(id: settings.languageMode)` cannot force it — so
  /// changing the dictation language MID-DOWNLOAD leaves `active` describing the
  /// language the user just navigated away from. Without this, a status card
  /// reading `active` would report the OLD language as ready. Publishing the
  /// mode beside the value is what lets a reader detect that, rather than every
  /// reader inventing its own staleness heuristic.
  private(set) var resolvedMode: LanguageMode?

  private(set) var state: LoadState = .loading

  /// The tag currently downloading, if any. One at a time: the UI shows one spinner, and Apple's
  /// installer gives no per-item progress worth interleaving.
  private(set) var installingTag: String?

  /// Tags whose last install failed, so each row can offer a retry without a banner. A set since
  /// #5123: queued downloads can each fail (offline), and each row keeps its own message.
  private(set) var failedTags: Set<String> = []

  // MARK: Kept languages (#5123)

  /// One user command: a Download or a Remove. Run one at a time, in press order.
  enum Command: Equatable {
    case download(String)
    case remove(String)
  }

  /// A one-line message at the top of the sheet about the last command.
  enum Notice: Equatable {
    /// Downloaded, but macOS holds no claim for us, so it may delete it.
    case unsecured(name: String)
    /// The user keeps as many languages as allowed; `name` is the language refused.
    case limitReached(name: String)
    /// This Mac can keep no languages for us right now.
    case zeroCapacity
    /// Apple refused another claim.
    case noFreeSlot
    /// That language is downloading (from this sheet or the meeting card).
    case downloadInProgress
  }

  /// Every language the user keeps, with its state (`PackCatalogState.kept`), including one
  /// kept from the meeting card that this module cannot download.
  private(set) var keptPacks: [LivePreviewPack] = []
  /// How many languages may be kept right now; nil until first read.
  private(set) var keepLimit: Int?
  private(set) var notice: Notice?
  /// Presses waiting behind the running command, in order.
  private(set) var queued: [Command] = []
  /// The tag being removed, if a Remove is running.
  private(set) var removingTag: String?

  /// A Download or Remove is running.
  var isBusy: Bool { installingTag != nil || removingTag != nil }

  /// The kept-language limit is reached for a NEW language.
  var isAtKeepLimit: Bool {
    guard let keepLimit else { return false }
    return keptPacks.count >= keepLimit
  }

  private let catalog: ApplePackCatalog
  /// Readable (not writable) outside so a test can JOIN the in-flight task instead of sleeping.
  /// The alternative was a polling loop, which is the flaky-test shape this repo keeps out.
  private(set) var installTask: Task<Void, Never>?

  /// Bumped whenever the in-flight install is superseded or cancelled. Every post-await write is
  /// checked against it, because an actor hop is a suspension point and the page may have moved
  /// on underneath it.
  private var generation: UInt64 = 0

  /// The real catalogue. Lives here rather than in the page because the MODEL is now owned by the
  /// window, and a factory the owner cannot reach is no use to it.
  static func liveCatalog() -> ApplePackCatalog {
    if #available(macOS 26.0, *) {
      return ApplePackCatalog(
        dependencies: .live(.dictation), claims: .shared, log: ApplePackCatalog.appLog("dictation"),
        report: LivePreviewPackTelemetry.sink(surface: "dictation"))
    }
    // Unreachable: the page gates on `isSupportedOnThisSystem`. Kept total rather than
    // force-unwrapping a version check, and an empty catalogue renders the honest
    // "could not read" state.
    return ApplePackCatalog(
      dependencies: .init(
        supportedTags: { [] }, installedTags: { [] }, install: { _ in }),
      claims: .shared)
  }

  /// Injected for the same reason the catalogue is: without it, `load` reaches a static Apple
  /// resolver and a test of this model becomes a test of whatever languages this Mac happens to
  /// have. Production passes the real route, so the page still reports what a recording would do.
  private let resolveActive: @Sendable (LanguageMode) async -> ActiveLanguage

  /// **Read at publication time, never captured at press time.**
  ///
  /// `active` is derived from exactly two inputs: this mode and the installed set. Passing the
  /// mode in as an argument meant a download captured the value from the moment its button was
  /// pressed, and a user who changed the dictation language while the download ran got an answer
  /// for the setting they had abandoned — with no reload to correct it, because `load` skips
  /// while an install is in flight. Reading it through a closure removes the capture entirely, so
  /// there is no stale copy for any path to publish.
  private var currentMode: @MainActor () -> LanguageMode = { .auto }

  /// Point the model at the live setting. Called from the page's `.task`, before the first load.
  ///
  /// A closure rather than a value because the window owns this model and outlives the page: any
  /// value handed over here would be a snapshot, which is the defect this replaced.
  func useMode(_ source: @escaping @MainActor () -> LanguageMode) {
    currentMode = source
  }

  /// How often, and for how long, the sheet re-reads after a Remove until macOS has deleted the
  /// language (#5123 UAT: Dutch was still listed by the read right after the release and gone
  /// seconds later; the original measurement saw 5 to 25 s). Stops at the first read without it.
  private let removalRecheck: (interval: Duration, attempts: Int)
  /// Readable so a test can join the re-check instead of sleeping.
  private(set) var removalWatch: Task<Void, Never>?
  /// Set when the removal watch saw the purge while a command was running.
  private var refreshWhenIdle = false

  init(
    catalog: ApplePackCatalog,
    resolveActive: @escaping @Sendable (LanguageMode) async -> ActiveLanguage =
      LivePreviewPacksModel.liveResolve,
    removalRecheck: (interval: Duration, attempts: Int) = (.seconds(5), 12)
  ) {
    self.catalog = catalog
    self.resolveActive = resolveActive
    self.removalRecheck = removalRecheck
  }

  /// Re-read the list. Called on every appearance, not only the first.
  ///
  /// Clears the last failure: the page is reappearing with a fresh read, and a "Try again" left
  /// over from a previous visit would sit next to a row the system now reports as Ready — the
  /// same contradiction the re-read is the authority against.
  ///
  /// `reportMissing` (#5140): only the language sheet's own presentation passes true, so each
  /// fresh visit reports kept languages Apple no longer lists, and no other read does.
  func load(reportMissing: Bool = false) async {
    await reload(keepingFailures: false, reportMissing: reportMissing)
  }

  /// `keepingFailures`: a background refresh (after a Remove) keeps each still-missing language's
  /// "did not finish"; only a fresh visit clears them.
  private func reload(keepingFailures: Bool, reportMissing: Bool = false) async {
    // **Do not reload at all while a download is running.** Watching the generation was not
    // enough: a reload that STARTS during an install captures the install's own generation, so
    // the check still passes when its older snapshot lands after the install published, and an
    // installed pack reappears as downloadable. The install refreshes the list itself when it
    // finishes, so there is nothing to lose by waiting. #5123: a Remove is held the same way.
    guard !isBusy else { return }
    // Bumping is safe here precisely because of the guard above — it can never supersede an
    // in-flight install and strand its spinner. It orders overlapping RELOADS, so an older one
    // cannot win.
    generation &+= 1
    let mine = generation
    let fresh = await catalog.state(reportMissing: reportMissing)
    let (packs, kept, limit) = (fresh.packs, fresh.kept, fresh.limit)
    // Ask the resolver the same question a recording asks, so the page reports what will really
    // happen rather than a second opinion assembled from the settings.
    let (resolved, resolvedFor) = await resolveCurrentActive()
    guard generation == mine, !isBusy else { return }
    if keepingFailures {
      failedTags = failedTags.filter { tag in !packs.contains { $0.tag == tag && $0.isInstalled } }
    } else {
      failedTags = []
    }
    active = resolved
    resolvedMode = resolvedFor
    state = Self.state(for: packs)
    keptPacks = kept
    keepLimit = limit
  }

  /// The one way any path asks "which language is live". Reads the mode itself, so no caller can
  /// hand it a stale one.
  /// Resolve, and KEEP resolving while the language moves underneath us.
  ///
  /// #2154, cloud review r4. The install path is the only writer that runs while
  /// `load()` is refused (it guards on `installingTag`), so if the language
  /// changes during an install NOTHING re-resolves for the new one: the
  /// language-keyed `.task` calls `load()`, is turned away, and the install then
  /// publishes an answer correctly stamped as being for the OLD language. The
  /// consumers then refuse — correctly, no false claim — but they refuse
  /// FOREVER, because the trigger that would fix it is structurally blocked.
  ///
  /// So the install path corrects itself rather than depending on an external
  /// trigger that cannot fire. Bounded, because each pass either agrees with the
  /// current mode or observes a NEWER one, and a user cannot change the language
  /// faster than the resolver returns indefinitely; the cap makes that a
  /// guarantee rather than an argument. Exhausting it is NOT a terminal state:
  /// the caller hands back to `load()` via `reloadIfStale`, which is unblocked
  /// by then, so the cap costs one extra resolve rather than parking the page.
  private func resolveSettledActive() async -> (ActiveLanguage, LanguageMode) {
    var attempt = 0
    while true {
      let (resolved, resolvedFor) = await resolveCurrentActive()
      attempt += 1
      guard resolvedFor != currentMode(), attempt < 3 else { return (resolved, resolvedFor) }
    }
  }

  private func resolveCurrentActive() async -> (ActiveLanguage, LanguageMode) {
    // **The mode is captured BEFORE the await and returned WITH the value.**
    // Reading `currentMode()` again after the resolver returns would stamp the
    // answer with a mode that may have changed during the suspension, so the
    // pair could claim to describe a language it was never resolved for — which
    // defeats the entire point of publishing the mode. Cloud review r3.
    let mode = currentMode()
    return (await resolveActive(mode), mode)
  }

  /// The real resolution, through the same route the recording path uses.
  @Sendable
  static func liveResolve(_ mode: LanguageMode) async -> ActiveLanguage {
    switch await ApplePreviewEngineResolver.route.resolve(mode) {
    case .ready(let candidate):
      let tag = candidate.key.commitment
      return .ready(tag: tag, name: ApplePackCatalog.localizedName(for: tag))
    case .blocked(.installRequired(let languageName)):
      return .needsDownload(name: languageName)
    case .blocked(.unsupportedLanguage):
      return .unsupportedLanguage
    case .blocked(.unsupportedSystem):
      return .unsupportedSystem
    // #2108. This page resolves through `ApplePreviewEngineResolver.route`
    // specifically, and Apple's resolver cannot produce either of these — one is
    // about the downloadable universal model, the other about the transcription
    // engine's streaming mode. Total rather than reachable, so the compiler stays
    // exhaustive here without inventing a pack-page state that no path can enter.
    //
    // Do NOT "simplify" this to a `default`: exhaustiveness is what forced this
    // file to be looked at when the enum grew, which is the whole point of the
    // switch being total. If the picker ever routes this page through the
    // universal engine (#2077 chunk 5), these stop being unreachable and need
    // real states rather than a fallthrough nobody re-reads.
    //
    // #2123 adds a third: a build with no universal registration or tokenizer.
    // Also unreachable here for the same reason — this page asks APPLE'S route,
    // which is composed from the OS and cannot fail that way. It joins the group
    // rather than getting a pack-page state no path can enter.
    case .blocked(.modelNotInstalled), .blocked(.heartIsStreaming),
      .blocked(.engineUnavailableInThisBuild):
      return .unsupportedLanguage
    }
  }

  /// The ONE place that decides what a snapshot means.
  ///
  /// An empty supported list is a read failure, not an empty list: the runtime is the only
  /// authority for which languages exist, so nothing to report means we could not ask. Both the
  /// initial load and the post-install refresh go through here — review found the refresh path
  /// storing `.loaded([])`, which rendered a blank Languages card instead of the sentence
  /// explaining what went wrong.
  private static func state(for packs: [LivePreviewPack]) -> LoadState {
    packs.isEmpty ? .failed : .loaded(packs)
  }

  /// Start installing one pack. Ignored while another is in flight.
  ///
  /// **Every terminal path here republishes the active language**, rather than the paths someone
  /// reasoned would need it. Review found two misses in two rounds — a stale mode, and the
  /// installed-then-threw branch — which is the signature of case-by-case reasoning about a rule
  /// that should hold everywhere. The rule: `active` derives from the mode and the installed set,
  /// this method can change the installed set, so it republishes on the way out. Always, including
  /// the genuine-failure path where the answer is usually unchanged; a republish that computes the
  /// same value costs one resolve, while a missing one is a page asserting something false.
  func install(tag: String) {
    // #5123: a press while another command runs waits its turn instead of being ignored (the
    // customer pressed French then Italian and believed both were downloading).
    if isBusy {
      enqueue(.download(tag))
      return
    }
    notice = nil  // a new press by the user replaces the last message
    startInstall(tag: tag)
  }

  /// Stop keeping a language (#5123). Waits its turn behind a running command.
  func remove(tag: String) {
    if isBusy {
      enqueue(.remove(tag))
      return
    }
    notice = nil
    startRemove(tag: tag)
  }

  /// Whether a press for `tag` is waiting.
  func isQueued(_ tag: String) -> Bool {
    queued.contains(.download(tag)) || queued.contains(.remove(tag))
  }

  private func enqueue(_ command: Command) {
    let running: Command? =
      installingTag.map(Command.download) ?? removingTag.map(Command.remove)
    guard command != running, !queued.contains(command) else { return }
    queued.append(command)
  }

  /// Start the next waiting command, re-checked now rather than at press time.
  private func advance() {
    guard !isBusy else { return }
    guard !queued.isEmpty else {
      // A removal purge seen while a command ran: publish it now that everything is idle, after
      // the command's own (possibly older) list.
      if refreshWhenIdle {
        refreshWhenIdle = false
        removalWatch = Task { [weak self] in await self?.reload(keepingFailures: true) }
      }
      return
    }
    let next = queued.removeFirst()
    switch next {
    case .download(let tag):
      // Already installed for this module (the current list says so): nothing left to do.
      if case .loaded(let rows) = state, rows.contains(where: { $0.tag == tag && $0.isInstalled }) {
        advance()
        return
      }
      startInstall(tag: tag)
    case .remove(let tag):
      startRemove(tag: tag)
    }
  }

  /// Never clears `notice`: when the queue moves on by itself, the last command's warning (for
  /// example "macOS may remove it") must stay on screen. Only a new press by the user clears it.
  private func startRemove(tag: String) {
    removingTag = tag
    generation &+= 1
    let mine = generation
    installTask = Task { [weak self, catalog] in
      let (result, fresh) = await catalog.remove(tag: tag)
      guard let self, !Task.isCancelled, self.generation == mine else {
        self?.retireIfOwner(mine)
        return
      }
      // Same rule as a download: `load()` is refused while this runs, so a language change made
      // meanwhile is settled here, not left stale.
      let (resolved, resolvedFor) = await self.resolveSettledActive()
      guard !Task.isCancelled, self.generation == mine else {
        self.retireIfOwner(mine)
        return
      }
      self.state = Self.state(for: fresh.packs)
      self.keptPacks = fresh.kept
      self.keepLimit = fresh.limit
      self.active = resolved
      self.resolvedMode = resolvedFor
      if result == .refusedInProgress { self.notice = .downloadInProgress }
      self.removingTag = nil
      self.advance()
      if result == .released || result == .deferred,
        fresh.packs.contains(where: { $0.tag == tag && $0.isInstalled })
      {
        // A deferred Remove releases when the last session using it ends, however long that is:
        // the watch first waits for that release, then re-reads as for an immediate one.
        self.watchRemoval(of: tag, afterRelease: result == .deferred)
      }
      await self.reloadIfStale(resolvedFor)
    }
  }

  private func startInstall(tag: String) {
    // Set synchronously, BEFORE the await, so the row shows a spinner on the same runloop turn as
    // the press and a second press cannot slip in behind the suspension.
    installingTag = tag
    // #5123: `notice` is left alone here, as in `startRemove`. A queued download starting must not erase ANOTHER row's "did not finish".
    failedTags.remove(tag)
    generation &+= 1
    let mine = generation

    // **`[weak self]` is load-bearing.** A task that strongly retains its owner while the owner
    // retains the task is a cycle: `deinit` would never run, so deinit-based cancellation would
    // be dead code and the model would leak for the life of the process.
    installTask = Task { [weak self, catalog] in
      do {
        let result = try await catalog.install(tag: tag)
        let refreshed = result.packs
        let (kept, limit) = (result.kept, result.limit)
        guard let self, !Task.isCancelled, self.generation == mine else {
          self?.retireIfOwner(mine)
          return
        }
        let (resolved, resolvedFor) = await self.resolveSettledActive()
        guard !Task.isCancelled, self.generation == mine else {
          self.retireIfOwner(mine)
          return
        }
        self.state = Self.state(for: refreshed)
        self.keptPacks = kept
        self.keepLimit = limit
        if result.outcome == .installedUnsecured {
          self.notice = .unsecured(name: ApplePackCatalog.localizedName(for: tag))
        }
        self.active = resolved
        self.resolvedMode = resolvedFor
        self.installingTag = nil
        self.advance()
        // The cap above can return a stale pair if the language moved during
        // every attempt. `installingTag` is nil NOW, so the ordinary reload is
        // no longer refused — hand back to it rather than leaving the page
        // parked on "Checking" until the user happens to navigate. Cloud review
        // r5. This is what makes the cap a safety net rather than a correctness
        // boundary: exceeding it costs one extra resolve, never a stuck state.
        await self.reloadIfStale(resolvedFor)
      } catch {
        // Re-read rather than trusting the failure: Apple may have installed it and then thrown
        // on something else, and the list must show what the system says, not what we inferred.
        let fresh = await catalog.state()
        let (refreshed, kept, limit) = (fresh.packs, fresh.kept, fresh.limit)
        // #5123: a refusal is not a failed download, so it gets its own sentence, not "did not
        // finish".
        let refusal = Self.notice(for: error, limit: limit, tag: tag)
        // **Every write happens AFTER the last suspension, in one guarded step.** The earlier
        // version cleared `installingTag` first and only then awaited the refresh, which unlocked
        // the Download button while this task was still parked: a quick retry that SUCCEEDED
        // would then be overwritten by this older task's stale rows, showing the language as
        // missing after it had installed. Cancelling mid-refresh had the same shape. The window
        // is closed rather than handled, so there is no ordering left to get wrong.
        guard let self, !Task.isCancelled, self.generation == mine else {
          self?.retireIfOwner(mine)
          return
        }
        // Republished here too: Apple can install the pack and THEN throw, so this branch reaches
        // the same "the language just arrived" state the success branch does. Leaving it out kept
        // the summary saying the language was missing over a row that had installed.
        let (resolved, resolvedFor) = await self.resolveSettledActive()
        guard !Task.isCancelled, self.generation == mine else {
          self.retireIfOwner(mine)
          return
        }
        self.installingTag = nil
        self.keptPacks = kept
        self.keepLimit = limit
        let landed = refreshed.contains { $0.tag == tag && $0.isInstalled }
        // A new message replaces the last one; a plain failure leaves an earlier warning (for
        // example French "may be removed") on screen. Apple installing and THEN throwing leaves a
        // pack we do not keep, which macOS may delete: say so rather than look ready.
        if let refusal {
          self.notice = refusal
        } else if landed, !kept.contains(where: { $0.tag == tag }) {
          self.notice = .unsecured(name: ApplePackCatalog.localizedName(for: tag))
        }
        // Only call it a failure if the pack is STILL missing. Apple can install successfully and
        // then throw on something afterwards, and the row would otherwise say "Ready" and "That
        // download did not finish" at the same time — two contradictory answers to one question.
        // The re-read above is the authority precisely so the error is not.
        if landed || refusal != nil {
          self.failedTags.remove(tag)
        } else {
          self.failedTags.insert(tag)
        }
        self.state = Self.state(for: refreshed)
        self.active = resolved
        self.resolvedMode = resolvedFor
        // **Only when there is no failure to preserve.** `load()` clears
        // `failedTags` unconditionally — correctly, since a fresh read is the
        // authority and a stale "Try again" beside a row the system now reports
        // as Ready is the contradiction this branch already guards against. But
        // calling it HERE would erase a failure one line after setting it, so a
        // genuine download failure would lose its "Try again" and its
        // explanation. Cloud review r6.
        //
        // Skipping it costs at most a stale-language "Checking" alongside a
        // VISIBLE, actionable failure, and the page re-resolves on its next
        // appearance. Losing the failure is worse than deferring the refresh:
        // one is a delay, the other is a user who cannot tell the download broke.
        self.advance()
        if landed {
          await self.reloadIfStale(resolvedFor)
        }
      }
    }
  }

  /// After a released Remove, re-read until macOS stops listing the language, then reload once, so
  /// the open sheet offers it for Download again and the page's count drops without a reopen.
  /// Bounded; ends early on the first read without it; `load()` keeps its own busy guard.
  private func watchRemoval(of tag: String, afterRelease: Bool = false) {
    let (interval, attempts) = removalRecheck
    removalWatch = Task { [weak self, catalog] in
      if afterRelease { await catalog.waitUntilRemovalSettles(tag: tag) }
      for _ in 0..<attempts {
        try? await Task.sleep(for: interval)
        guard self != nil else { return }
        let stillThere = await catalog.state().packs.contains { $0.tag == tag && $0.isInstalled }
        if !stillThere {
          guard let self else { return }
          if self.isBusy || !self.queued.isEmpty {
            self.refreshWhenIdle = true  // the queue publishes it once idle (`advance()`)
          } else {
            await self.reload(keepingFailures: true)
          }
          return
        }
      }
    }
  }

  /// A cancelled or superseded command that still owns the gate frees it and lets the queue move,
  /// so a stale completion can never leave the sheet stuck on "Waiting".
  private func retireIfOwner(_ mine: UInt64) {
    guard generation == mine else { return }
    installingTag = nil
    removingTag = nil
    advance()
  }

  /// The sentence a typed refusal deserves (#5123); nil for a genuine failure.
  static func notice(for error: any Error, limit: Int, tag: String) -> Notice? {
    switch error as? ApplePackCatalogError {
    case .keepLimitReached?:
      return limit == 0 ? .zeroCapacity : .limitReached(name: ApplePackCatalog.localizedName(for: tag))
    case .noFreeSlot?: return .noFreeSlot
    case .downloadInProgress?: return .downloadInProgress
    case .moduleUnavailable?, .notInstalled?, nil: return nil
    }
  }

  /// Hand back to the ordinary reload when the settled answer is still stale.
  ///
  /// Only reachable after the install has cleared `installingTag`, which is
  /// precisely when `load()` stops being refused, so this cannot recurse into
  /// the blocked path it exists to escape. `load()` has its own generation
  /// guard, so a newer reload still wins.
  private func reloadIfStale(_ resolvedFor: LanguageMode) async {
    guard resolvedFor != currentMode() else { return }
    await load()
  }

  // **NOTHING happens when the page disappears, deliberately.**
  //
  // There used to be a `cancelInstall()` here, called from `onDisappear`. Its own doc admitted it
  // could not stop Apple's installer — and that is exactly what made it harmful: it cleared
  // `installingTag` while the download kept running, so a user who closed the page and came back
  // mid-download saw an idle Download button and could start a SECOND install of the same pack.
  // The state said finished; the system was still working.
  //
  // The settings window is retained, so this model outlives the page being closed and the install
  // keeps reporting into it. Reopening therefore shows the spinner still spinning and refuses a
  // second press, which is the truth. A page that is genuinely gone is covered by the weak capture
  // in `install(tag:)`: the task publishes nothing and simply ends.
  //
  // No `deinit` either: `installTask` is `@MainActor` state and a nonisolated `deinit` cannot
  // touch it. Not a gap — the weak capture means an in-flight task never keeps this model alive,
  // so there is nothing for a deinit to rescue.
}
