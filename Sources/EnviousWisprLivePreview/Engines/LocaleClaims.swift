import EnviousWisprCore
import Foundation

/// macOS's locale-claim table, as four narrow async calls over Foundation values.
///
/// **Injectable because the real one is `Speech.AssetInventory`, whose API is entirely static.**
/// Without a seam the transaction in `LocaleClaims` cannot be driven from a test at all, and #2145 is
/// what that costs: every release the app has ever issued was a no-op, for as long as the feature has
/// shipped, and no test could have noticed — the only double available recorded that a closure had
/// been CALLED, never that a claim went away.
///
/// `Locale` rather than a tag string, deliberately: which `Locale` object `release` is given IS the
/// defect (`AppleLocaleClaim.releaseTarget`), so that decision has to live inside the tested owner
/// rather than inside the live adapter nothing can reach. No Speech type crosses this boundary, so
/// the LivePreview target keeps its Core + PostProcessing dependency list.
package struct LocaleInventory: Sendable {
  /// Every claim macOS currently holds for THIS app's bundle ID. Signed apps with distinct bundle
  /// IDs each see only their own claims (live-preview.md FACT: apple-api-semantics-measured, macOS
  /// 26.6.2 and 27.0), so the dev and release apps cannot see or release each other's. #2145's
  /// earlier "machine-wide" reading came from command-line probes. A claim outlives the process that
  /// took it, even under `SIGKILL`, and survives a Mac restart (#5167, macOS 27.0).
  package var reserved: @Sendable () async -> [Locale]

  /// True when this call NEWLY claimed the locale. False means "did not newly claim", which covers
  /// the healthy already-held case, so it is not a failure flag. Throws at the cap
  /// (`SFSpeechErrorDomain` 11) and for an unsupported locale (15).
  package var reserve: @Sendable (Locale) async throws -> Bool

  /// macOS's acknowledgement that it released something. Not proof the claim is gone.
  package var release: @Sendable (Locale) async -> Bool

  package var maximumReserved: @Sendable () async -> Int

  package init(
    reserved: @escaping @Sendable () async -> [Locale],
    reserve: @escaping @Sendable (Locale) async throws -> Bool,
    release: @escaping @Sendable (Locale) async -> Bool,
    maximumReserved: @escaping @Sendable () async -> Int
  ) {
    self.reserved = reserved
    self.reserve = reserve
    self.release = release
    self.maximumReserved = maximumReserved
  }
}

/// Other running copies of this app's bundle ID (#5167).
///
/// Claims are per bundle ID, so a second copy of the SAME app shares this app's claim list. Our own
/// code starts one: the relocation handoff launches a new instance (`LiveRelocationRelauncher`), and
/// the parent can stay alive after a failed handoff, possibly as an older build holding a preview
/// claim or running a download. While one runs, nothing here changes any claim.
package struct AppCopies: Sendable {
  /// True while another process with this bundle ID runs.
  package var otherCopyRunning: @Sendable () async -> Bool
  /// Calls the handler each time a process with this bundle ID exits.
  package var observeExits: @Sendable (@escaping @Sendable () -> Void) async -> Void

  package init(
    otherCopyRunning: @escaping @Sendable () async -> Bool,
    observeExits: @escaping @Sendable (@escaping @Sendable () -> Void) async -> Void
  ) {
    self.otherCopyRunning = otherCopyRunning
    self.observeExits = observeExits
  }
}

/// How a download's claim was obtained. A closed set, so the log line has a vocabulary rather than
/// a sentence.
package enum ClaimResult: String, Sendable {
  /// Already in this app's list (a kept language fetching its other module).
  case alreadyHeld = "already_held"
  /// This download took it.
  case reserved
  /// Refused as already-claimed while the table showed nothing; a second attempt succeeded.
  case recovered
  /// Refused twice with nothing shown (#4937): the download runs without a claim.
  case unclaimed
}

/// Why a keep download was refused before it started (#5123).
package enum KeepAdmissionError: Error, Equatable, Sendable {
  /// The user already keeps as many languages as macOS allows us (live cap minus one).
  case limitReached
  /// Another keep download is running; one at a time across the app.
  case downloadInProgress
  /// #5167: another copy of this app is running, so no claim may change. Retryable.
  case otherCopyRunning
}

/// How the installer ended, as the catalogue observed it.
package enum InstallOutcome: String, Sendable {
  case installed
  /// The installer returned, but this module still does not list the language.
  case missing
  case failed
  case cancelled
}

/// What a finished keep download committed.
package enum KeepCommit: String, Sendable {
  case kept
  /// On the Mac, but we hold no claim on it, so macOS may delete it.
  case installedUnsecured = "installed_unsecured"
  /// #5167: another copy kept languages during the transfer, so keeping this one would pass the
  /// limit. Not kept; the sweep gives its claim back.
  case limitReached = "limit_reached"
  case failed
}

/// What the user's Remove did.
package enum RemoveResult: String, Sendable {
  case released
  /// A preview still uses it; the sweep after its last use gives the claim back.
  case deferred
  /// macOS refused, or another copy of the app runs; the request stays for a later sweep.
  case releaseRefused = "release_refused"
  /// That language is downloading right now.
  case refusedInProgress = "refused_in_progress"
  case notKept = "not_kept"
}

/// A kept language's state for the language sheet.
package enum KeptStatus: String, Sendable {
  /// On the Mac and its claim is held.
  case secured
  /// On the Mac, but no claim we can see, so macOS may delete it.
  case unsecured
  /// No longer on the Mac.
  case missing
}

/// One preview's use of an installed language (#5167). Takes no claim; only protects the tag from a
/// release while the preview reads it.
package struct UseLease: Sendable, Hashable {
  package let tag: String
  fileprivate let id: UInt64
}

/// One admitted keep download (#5167). Its completion is matched by `token`, so a stale or duplicate
/// completion changes nothing.
package struct KeepAttempt: Sendable, Equatable {
  package let locale: Locale
  package let claim: ClaimResult
  fileprivate let token: UInt64
}

/// Owns Apple's locale claims for this app.
///
/// ## #5167: only kept languages and the one running download hold a claim
///
/// Previews used to take a claim per session and remember it only in memory, so a forced stop left
/// a claim macOS kept (through a Mac restart) and the app never counted or returned. Enough of those
/// and a download was refused at "2 of 4". An installed language transcribes with no claim held
/// (measured 2026-12-05: macOS 27.0 en_US; 27.3 en_US, de_DE, es_ES; production macOS 26.x), so
/// previews now take only a `UseLease`, which touches nothing outside this process.
///
/// Three kinds of state, each with one job:
/// - the saved record (`kept` / `removal`): what the user asked for;
/// - in-process state (`leases`, `activeKeepTag`, `releasing`): what must not be released right now;
/// - macOS's own list, read live: what is held. An empty read means "could not tell" (#4937's dead
///   table on macOS 26), never "nothing is held".
///
/// `sweep` is the one place that gives claims back: every listed claim that is not kept and not
/// protected. A leaked claim therefore lasts at most until the next launch, download, Remove or
/// preview end, and nothing new is saved that could go wrong.
///
/// ## #2145: never release a claim another live holder may be using
///
/// One process can release another live process's claim silently — measured, the holder's own next
/// read came back empty. Claims are per bundle ID, so the only other holders that can share our list
/// are this process's own work and another copy of this app. `sweep` therefore protects a tag under
/// a live lease, the running download and a release already in flight, and changes nothing at all
/// while another copy runs. The ABA window remains: if a protected-then-released tag is re-taken by
/// the other copy between our read and our release, we take its claim. No OS ownership token closes
/// that; refusing to act while another copy runs is what narrows it.
///
/// ## The lock is separate from the need
///
/// The lock serialises the read → release → verify and reload → admit → sweep → reserve
/// TRANSACTIONS, which suspend at every step. **An actor is not enough for that**: it serialises
/// calls but is reentrant at every `await`, so two callers interleave inside one method — measured at
/// 12 callers inside a section meant for 1. The lock is held ACROSS the suspensions instead.
///
/// It is NOT held while a claim is used. A download takes ~30 s, and holding a global lock across it
/// would stall every Remove meanwhile; `activeKeepTag` protects the download's claim for that span.
/// Previews never take the lock at all: `beginUse` is synchronous and `endUse` only queues a sweep.
///
/// FIFO hand-off ported WHOLE from the shipped `AppLoggerTestExclusion` — `unlock()` keeps `held` true
/// and passes ownership straight to the next waiter, so there is no gap for a third caller and no
/// starvation. Porting a proven primitive partially is what caused the first defect in this area.
///
/// **The lock protects this process only.** Nothing here can serialise against another copy, which is
/// why the copy check refuses to act rather than racing it.
package actor LocaleClaims {
  // `shared` lives in LocaleInventoryLive.swift, beside the live adapter it alone may use.

  private let inventory: LocaleInventory
  private let log: @Sendable (String) async -> Void

  private var held = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  /// #5167: who else may run under this bundle ID. Nil until the launch reconcile supplies the live
  /// probe; a sweep with no probe changes nothing, because it cannot rule another copy out.
  private var copies: AppCopies?
  private var observingExits = false

  /// Tag -> the live preview leases on it. A preview reads an installed language's files; a release
  /// lets macOS delete a downloaded one, so a leased tag is never released.
  private var leases: [String: Set<UInt64>] = [:]
  private var nextLeaseID: UInt64 = 0

  /// Tags whose release is in flight. Filled in the same actor turn as the protection check, before
  /// the first `await`, so `beginUse` can refuse a tag that is going away.
  private var releasing: Set<String> = []

  /// Queued sweeps (from the last `endUse` of a tag, or a copy exit): one runs at a time; a trigger
  /// during a pass schedules one more pass.
  private var sweepRunning = false
  private var sweepAgain = false
  private var sweepIdleWaiters: [CheckedContinuation<Void, Never>] = []
  private var testEvents: (@Sendable (String) -> Void)?

  /// #5123: what the user asked for per downloaded language, persisted. A `.kept` language's claim
  /// is never given back by a sweep, because macOS deletes the language within seconds of the last
  /// claim going (measured, bundled app, macOS 27.3). Only Remove ends a keep.
  private var dispositions: [String: KeptDisposition]
  private let keptStore: KeptLocaleStore

  /// #5140: advances on every save of `dispositions` and at the end of every keep download, so a
  /// reader can tell whether the kept record or the installed languages changed while it was
  /// reading the installed lists. Never persisted.
  package private(set) var keptRevision: UInt64 = 0

  /// The one keep download in flight, app-wide (the dictation sheet and the meeting card share it),
  /// and its attempt token.
  private var activeKeepTag: String?
  private var activeKeepToken: UInt64?
  /// The running download's language disposition at admission. A `.removal` that appears during the
  /// transfer is a newer Remove (another copy; this one refuses Remove while downloading) and wins.
  private var activeKeepStartedAs: KeptDisposition?
  private var nextKeepToken: UInt64 = 0

  /// Waiting for a removal request to settle (a sweep tried its release, or the language was kept
  /// again).
  private var removalWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  /// Download and Remove wait for the first launch reconcile, so they never act on a record and a
  /// list the launch sweep has not cleaned. Previews never wait on it.
  private var launchReconciled: Bool
  private var launchWaiters: [CheckedContinuation<Void, Never>] = []
  private var installedTags: (@Sendable () async -> Set<String>)?

  /// Not private, so a test can exercise this on its OWN instance rather than on the process-wide
  /// `shared`. Tests inside one suite run in parallel, so asserting against the singleton would make
  /// two tests contend for the thing they are measuring.
  ///
  /// `copies` has no live default: a default that silently reconnects a seam to production is the
  /// #2145 cloud-review finding. `waitsForLaunch` false lets a test drive downloads without a launch.
  package init(
    keptStore: KeptLocaleStore,
    inventory: LocaleInventory,
    copies: AppCopies?,
    waitsForLaunch: Bool = false,
    log: @escaping @Sendable (String) async -> Void = { _ in }
  ) {
    self.inventory = inventory
    self.keptStore = keptStore
    self.copies = copies
    self.launchReconciled = !waitsForLaunch
    self.dispositions = keptStore.load()
    self.log = log
  }

  // MARK: - Previews: a lease, never a claim (#5167)

  /// Start one preview's use of `locale`. Synchronous: no suspension, no OS call, no lock, so a
  /// preview never waits behind Apple, a download or the launch sweep. Nil while that tag's release
  /// is in flight; the caller takes its ordinary unavailable path.
  package func beginUse(_ locale: Locale) -> UseLease? {
    let tag = locale.identifier(.bcp47)
    if releasing.contains(tag) { return nil }
    nextLeaseID &+= 1
    leases[tag, default: []].insert(nextLeaseID)
    return UseLease(tag: tag, id: nextLeaseID)
  }

  /// End one lease. Once-only per lease; returns at once. The last lease on a tag queues a sweep,
  /// which the caller never awaits, so a slow Apple release cannot delay the next preview.
  ///
  /// `sweep: false` is for a warm-up that succeeded: the session it hands off to takes its own
  /// lease right after, and a sweep queued in between could start releasing the language first and
  /// refuse that session. Its end queues the sweep instead. A pending Remove still sweeps at once.
  package func endUse(_ lease: UseLease, sweep: Bool = true) {
    guard var ids = leases[lease.tag], ids.remove(lease.id) != nil else { return }
    if ids.isEmpty {
      leases.removeValue(forKey: lease.tag)
      if sweep || dispositions[lease.tag] == .removal { scheduleSweep() }
    } else {
      leases[lease.tag] = ids
    }
  }

  // MARK: - Languages the user keeps (#5123)

  /// How many languages may be kept: Apple's live cap minus one place, which the one download in
  /// flight uses for a new language. Read live, because Apple documents that the cap varies by
  /// device and free storage (5 measured on this Mac).
  package func limit() async -> Int {
    max(0, await inventory.maximumReserved() - 1)
  }

  /// Start a download the user wants kept: one at a time app-wide, refused at the limit for a NEW
  /// language (a kept one may always fetch its other module), then a sweep so leftovers are gone,
  /// then the reserve. Every successful call MUST be paired with exactly one `endKeepDownload`.
  package func beginKeepDownload(_ locale: Locale) async throws -> KeepAttempt {
    let tag = locale.identifier(.bcp47)
    await waitForLaunchReconcile()
    await lock()
    if Task.isCancelled {
      unlock()
      throw CancellationError()
    }
    if activeKeepTag != nil {
      unlock()
      throw KeepAdmissionError.downloadInProgress
    }
    if await otherCopyRunning() {
      unlock()
      await log("claim keep_refused tag=\(tag) reason=other_copy_running")
      throw KeepAdmissionError.otherCopyRunning
    }
    let keepLimit = await limit()
    // Fresh record after the last suspension: another copy may have saved meanwhile.
    reloadRecord()
    if dispositions[tag] != .kept, keptCount >= keepLimit {
      unlock()
      throw KeepAdmissionError.limitReached
    }
    nextKeepToken &+= 1
    let token = nextKeepToken
    activeKeepTag = tag
    activeKeepToken = token
    activeKeepStartedAs = dispositions[tag]
    let result: ClaimResult
    do {
      // The sweep first, so every releasable leftover is gone before the reserve. It suspends, so
      // another copy may have started meanwhile: re-check right before the reserve. No re-take in
      // it: the admitted download gets first use of a place the sweep frees, and waiting kept
      // languages get what is left once it has reserved (below).
      let swept = await sweepLocked(trigger: "download_start", retake: false)
      let overlapNow = await otherCopyRunning()
      if swept == .otherCopyRunning || overlapNow {
        throw KeepAdmissionError.otherCopyRunning
      }
      // No eviction: the sweep above already gave back every releasable place, so code 11 from
      // this reserve means no listed place could be freed.
      var claimed: ClaimResult?
      if (await inventory.reserved()).contains(where: { $0.identifier(.bcp47) == tag }) {
        claimed = .alreadyHeld
      }
      var recoveryTried = false
      while claimed == nil {
        // Re-checked after every suspension, right before the reserve: another copy may have
        // started while the previous read or reserve was in Apple.
        if await otherCopyRunning() { throw KeepAdmissionError.otherCopyRunning }
        let newly = try await inventory.reserve(locale)
        // Only read back when the reserve did NOT newly claim: `true` is already the answer.
        var heldAfter = newly
        if !newly {
          heldAfter = (await inventory.reserved()).contains { $0.identifier(.bcp47) == tag }
        }
        switch AppleLocaleClaim.outcome(
          reserveReturned: newly, heldAfter: heldAfter, recoveryAlreadyTried: recoveryTried)
        {
        case .proceed:
          claimed = recoveryTried ? .recovered : (newly ? .reserved : .alreadyHeld)
        case .recover:
          // **Retry, never release.** macOS refused as already-claimed while reporting no such
          // claim. Releasing to clear the phantom is unsafe: between the read that said "absent"
          // and the release, another copy can take that tag, and our release would silently take
          // it away. There is no cross-process lock to close that window with, so we do not open it.
          recoveryTried = true
          await log("claim reserve_refused_absent tag=\(tag) retrying_once")
        case .unclaimed:
          // #4937: on macOS 26 the table reads empty and refuses everything for the rest of this
          // process once Apple's speech helper has exited. The download still runs; its end
          // reports `installedUnsecured` when the files land with no visible claim.
          await log("claim refused_absent_twice tag=\(tag)")
          claimed = .unclaimed
        }
      }
      result = claimed ?? .unclaimed
    } catch {
      activeKeepTag = nil
      activeKeepToken = nil
      activeKeepStartedAs = nil
      await sweepLocked(trigger: "download_refused", retake: false)
      await retakeAfterAdmission()
      unlock()
      if error as? KeepAdmissionError == .otherCopyRunning {
        await log("claim keep_refused tag=\(tag) reason=other_copy_running")
      }
      throw error
    }
    await retakeAfterAdmission()
    unlock()
    await log("claim keep_admit tag=\(tag) result=\(result.rawValue)")
    return KeepAttempt(locale: locale, claim: result, token: token)
  }

  /// Right before Apple's transfer, which runs with the lock released: true when `attempt` is still
  /// the running download and no other copy of the app has started. Apple's installation request can
  /// reserve on its own, so it must not start while another copy shares this app's claim list.
  package func confirmTransfer(_ attempt: KeepAttempt) async -> Bool {
    await lock()
    let overlap = await otherCopyRunning()
    // Cancellation is checked after the probe's suspension, so a download cancelled meanwhile never
    // starts Apple's request.
    let ok = activeKeepToken == attempt.token && !overlap && !Task.isCancelled
    unlock()
    if !ok { await log("claim keep_transfer_refused tag=\(attempt.locale.identifier(.bcp47))") }
    return ok
  }

  /// Finish a keep download: commit the keep when the language landed and its claim is visible, then
  /// sweep, which gives back the claim of a download that did not end kept. Never throws.
  ///
  /// The list is this app's own, so a visible claim is ours: this download, or the kept claim it
  /// fetched another module for. A language the user removed earlier comes back to kept, which only
  /// reverses their own Remove.
  package func endKeepDownload(_ attempt: KeepAttempt, outcome: InstallOutcome) async -> KeepCommit
  {
    let tag = attempt.locale.identifier(.bcp47)
    await lock()
    guard activeKeepToken == attempt.token else {
      unlock()
      await log("claim keep_end_unpaired tag=\(tag)")
      return .failed
    }
    var effective = outcome
    var commit = KeepCommit.failed
    var visible = false
    var overlap = false
    var keepLimit = 0
    if outcome == .installed {
      keepLimit = await limit()
      visible = (await inventory.reserved()).contains { $0.identifier(.bcp47) == tag }
      // Another copy shares this app's claim list: a visible claim may be its, so nothing is kept.
      overlap = await otherCopyRunning()
    }
    // Checked AFTER the last suspension, with no await between here and the decision: a download
    // cancelled at any point up to now must not start keeping anything.
    if effective == .installed, Task.isCancelled { effective = .cancelled }
    if effective == .installed {
      // Merge into a fresh record: a copy that saved and exited meanwhile must not be overwritten.
      reloadRecord()
      // During overlap no NEW keep is saved; a language the fresh record already keeps, with its
      // claim visible, stays reported as kept (e.g. its second module finished).
      commit = (visible && (!overlap || dispositions[tag] == .kept)) ? .kept : .installedUnsecured
      // The admission limit again, on the fresh record: a copy that kept languages during the
      // transfer must not push this one past it. A language already kept is always within it.
      if commit == .kept, dispositions[tag] != .kept, keptCount >= keepLimit {
        commit = .limitReached
      }
      // Only Remove ends a keep: a Remove another copy saved during the transfer is never
      // overwritten, whether it is still pending (`.removal`) or already finished (a language that
      // started kept is gone from the fresh record). The claim read above can predate that copy's
      // release, so it cannot overrule the record. A download that STARTED as `.removal` is the
      // user re-keeping it, which this commit honours.
      let removedDuringTransfer =
        (dispositions[tag] == .removal && activeKeepStartedAs != .removal)
        || (dispositions[tag] == nil && activeKeepStartedAs == .kept)
      if commit == .kept, removedDuringTransfer { commit = .installedUnsecured }
      if commit == .kept, dispositions[tag] != .kept {
        let wasRemoval = dispositions[tag] == .removal
        dispositions[tag] = .kept
        persistDispositions()
        if wasRemoval { settleRemovalWaiters(tag) }
      }
    }
    // #5140: every keep download that ends may have changed what a sheet read sees, even with no
    // record change and even when it failed or was cancelled (Apple's transfer can land files and
    // still throw), so a read that overlapped it is stale and must see the revision move.
    keptRevision &+= 1
    activeKeepTag = nil
    activeKeepToken = nil
    activeKeepStartedAs = nil
    await sweepLocked(trigger: "download_end")
    unlock()
    await log(
      "claim keep_commit tag=\(tag) outcome=\(commit.rawValue) install=\(effective.rawValue)")
    return commit
  }

  /// The user's Remove. Only a kept language moves; the request is saved BEFORE the release so a
  /// quit cannot lose it. While a preview uses the language, the sweep after its last use gives it
  /// back.
  package func remove(_ locale: Locale) async -> RemoveResult {
    let tag = locale.identifier(.bcp47)
    await waitForLaunchReconcile()
    await lock()
    let overlap = await otherCopyRunning()
    // Fresh record after the last suspension, before the write below.
    reloadRecord()
    let result: RemoveResult
    if overlap {
      // KNOWN LIMIT (#5167): nothing is saved and the sheet shows no notice, so the row stays kept
      // and pressing Remove again after that copy exits works. Overlap is the few seconds of a
      // relocation handoff; a notice needs new translated copy, deliberately not added here.
      result = .releaseRefused
    } else if activeKeepTag == tag {
      result = .refusedInProgress
    } else if dispositions[tag] != .kept {
      result = .notKept
    } else {
      dispositions[tag] = .removal
      persistDispositions()
      if leases[tag] != nil {
        result = .deferred
      } else {
        let swept = await sweepLocked(trigger: "remove")
        if dispositions[tag] == nil {
          result = .released
        } else if leases[tag] != nil || swept.skippedInUse(tag) {
          // A preview took the language while the sweep read Apple's list: the sweep after its last
          // use gives the claim back, exactly as for a lease that existed before Remove.
          result = .deferred
        } else {
          // KNOWN LIMIT (#5167): the sweep changed nothing (an empty read, or a copy that started
          // after the overlap probe above). The saved request stays and a later sweep (the next
          // launch at the latest) releases it, but nothing here waits for that, so an open sheet
          // keeps showing the row until it is reopened.
          result = .releaseRefused
        }
      }
    }
    unlock()
    await log("claim remove tag=\(tag) outcome=\(result.rawValue)")
    return result
  }

  /// Once at launch (macOS 26+, the caller guards it): sweep (always, even with an empty record),
  /// then re-take missing kept claims for installed kept languages while a place is free. Opens the
  /// gate Download and Remove wait on.
  ///
  /// Never drops a kept language: a stale or empty reading must not erase what the user asked for.
  /// While another copy runs this changes nothing and runs again when that copy exits.
  package func reconcileAtLaunch(
    copies: AppCopies, installed: @escaping @Sendable () async -> Set<String>
  ) async {
    if self.copies == nil { self.copies = copies }
    installedTags = installed
    if !observingExits, let probe = self.copies {
      observingExits = true
      await probe.observeExits { [weak self] in
        Task { await self?.copyExited() }
      }
    }
    await lock()
    reloadRecord()
    if await sweepLocked(trigger: "launch", retake: false) == .otherCopyRunning {
      // Deferred: changes nothing now and runs again when that copy exits. The gate still opens;
      // Download and Remove then meet the copy check themselves.
      unlock()
      openLaunchGate()
      return
    }
    await retakeMissingKeptLocked(installed: await installed())
    await log("claim reconcile done held=\(Self.heldList(await inventory.reserved()))")
    unlock()
    openLaunchGate()
  }

  /// After a keep download's admission (reserved or refused): a place its start sweep freed and it
  /// did not use goes to a kept language still waiting for one. Under the lock.
  private func retakeAfterAdmission() async {
    guard let installedTags else { return }
    await retakeMissingKeptLocked(installed: await installedTags())
  }

  /// Re-take missing kept claims for installed kept languages while a place is free. Under the
  /// lock. Runs at launch, and after any sweep that released a claim: when macOS's cap drops below
  /// the kept count, a place freed later (a Remove, a leftover released) goes to a kept language
  /// still waiting for one, so macOS cannot purge files the user asked to keep (#5167 round 12).
  private func retakeMissingKeptLocked(installed: Set<String>) async {
    let maximum = await inventory.maximumReserved()
    // A cap of one or less has no place to spare, so nothing is re-taken: the one place stays free
    // for a kept language's download. Checked here because an empty read (#4937) cannot be counted.
    guard maximum > 1 else { return }
    for tag in dispositions.filter({ $0.value == .kept }).keys.sorted()
    where installed.contains(tag) {
      // Re-read before every attempt: the list may have changed meanwhile.
      let now = Set((await inventory.reserved()).map { $0.identifier(.bcp47) })
      if now.contains(tag) { continue }
      // Stop one short of the cap, the same bound as the keep limit (`limit()`): normally every
      // kept language fits, and if macOS lowers its cap below the kept count, the spare place lets
      // the user download a kept language whose files are gone. An empty read (#4937) gets one
      // bounded attempt and deletes nothing.
      if !now.isEmpty, now.count >= maximum - 1 {
        await log("claim reconcile tag=\(tag) result=no_free_place")
        continue
      }
      let overlap = await otherCopyRunning()
      // Only a running download of this tag skips the re-take. A preview lease does not: reserving
      // protects the files the preview reads.
      if activeKeepTag == tag || overlap { continue }
      // Fresh record after the last probe: a copy that removed this language and exited must win.
      reloadRecord()
      guard dispositions[tag] == .kept else {
        await log("claim reconcile tag=\(tag) result=no_longer_kept")
        continue
      }
      do {
        let newly = try await inventory.reserve(Locale(identifier: tag))
        await log("claim reconcile tag=\(tag) result=\(newly ? "reserved" : "refused")")
      } catch {
        await log("claim reconcile tag=\(tag) result=refused error=\(String(reflecting: error))")
      }
    }
  }

  /// Every kept language with its state, for the language sheet. `installed` is the union of both
  /// transcriber modules' lists, read by the caller.
  package func keptStatus(installed: Set<String>) async -> [String: KeptStatus] {
    let visible = Set((await inventory.reserved()).map { $0.identifier(.bcp47) })
    var out: [String: KeptStatus] = [:]
    for (tag, disposition) in dispositions where disposition == .kept {
      if !installed.contains(tag) {
        out[tag] = .missing
      } else {
        out[tag] = visible.contains(tag) ? .secured : .unsecured
      }
    }
    return out
  }

  /// Returns once `locale`'s removal request has settled: a sweep tried its release (immediately, or
  /// after the last preview using it ended, however long they overlap), or the language was kept
  /// again. Returns at once when no removal is pending, or nothing is left that would retry it.
  package func waitUntilRemovalSettles(_ locale: Locale) async {
    let tag = locale.identifier(.bcp47)
    // Under the lock, so it never lands midway through a sweep that has started the release.
    await lock()
    let retryPending = leases[tag] != nil || sweepRunning || sweepAgain
    guard dispositions[tag] == .removal, retryPending else {
      unlock()
      return
    }
    await withCheckedContinuation { continuation in
      removalWaiters[tag, default: []].append(continuation)
      testEvents?("removal_waiter tag=\(tag)")
      unlock()
    }
  }

  /// Test-only view of the live leases on a tag.
  package func leaseCount(_ tag: String) -> Int { leases[tag]?.count ?? 0 }

  /// Test-only: runs one sweep now, the way a queued one would.
  package func sweepNow() async {
    await lock()
    await sweepLocked(trigger: "test")
    unlock()
  }

  /// Test-only: returns once no queued sweep is running or pending.
  package func waitForQueuedSweeps() async {
    if !sweepRunning && !sweepAgain { return }
    await withCheckedContinuation { sweepIdleWaiters.append($0) }
  }

  /// Test-only: observes waits as they register ("lock_queued", "removal_waiter tag=..",
  /// "launch_waiter") and as removal waiters are resumed ("removal_settled tag=..", sent
  /// synchronously before the resume), so a test can wait on a signal instead of polling.
  package func setTestEvents(_ events: (@Sendable (String) -> Void)?) { testEvents = events }

  // MARK: - sweep: the one place that gives claims back (#5167)

  private func scheduleSweep() {
    if sweepRunning {
      sweepAgain = true
      return
    }
    sweepRunning = true
    Task { await self.runQueuedSweeps() }
  }

  private func runQueuedSweeps() async {
    repeat {
      sweepAgain = false
      await lock()
      await sweepLocked(trigger: "queued")
      unlock()
    } while sweepAgain
    sweepRunning = false
    let idle = sweepIdleWaiters
    sweepIdleWaiters = []
    idle.forEach { $0.resume() }
  }

  /// Give back every claim macOS lists for this app that is not kept and not protected. Under the
  /// lock. Rules, in order (plan §5): unknown read or another copy → change nothing; protected
  /// (running download, live lease, release in flight) → unchanged; kept → held; anything else →
  /// released.
  ///
  /// `retake`: after releasing at least one claim, re-take missing kept claims in the freed place.
  /// Launch and a keep download's admission pass false: each re-takes right after, and the
  /// admitted download reserves first.
  @discardableResult
  private func sweepLocked(trigger: String, retake: Bool = true) async -> SweepResult {
    // Another copy may have changed the record since this process last read it.
    reloadRecord()
    let before = await inventory.reserved()
    let listed = Array(Set(before.map { $0.identifier(.bcp47) })).sorted()
    if listed.isEmpty {
      // #4937: an empty read may be macOS 26's dead table. Act on nothing, forget nothing.
      await log("sweep trigger=\(trigger) result=unknown_read")
      wakeUnprotectedRemovalWaiters()
      return .unknownRead
    }
    var released = 0
    // Tags this pass skipped because a preview used them: their waiters stay pending, since the
    // pass queued by that preview's last end is the one that tries the release.
    var skippedInUse: Set<String> = []
    for tag in listed {
      // Re-asked before EVERY tag: a copy can start while an earlier release was awaited. Asked
      // before the synchronous protection check, so no suspension separates that check from the
      // `releasing` mark below.
      if await otherCopyRunning() {
        await log(
          "sweep trigger=\(trigger) result=other_copy_running held=\(listed.count) released=\(released)"
        )
        wakeUnprotectedRemovalWaiters(except: skippedInUse)
        return .otherCopyRunning
      }
      // Fresh record after that probe (synchronous, so still the same actor turn as the checks
      // below): a copy that kept this language and exited meanwhile must win.
      reloadRecord()
      // Protection check and the `releasing` mark happen in ONE actor turn, with no suspension
      // between them, so a lease taken after this sweep was queued still protects its tag.
      if let protection = protection(of: tag) {
        if protection == "in_use" { skippedInUse.insert(tag) }
        await log("sweep tag=\(tag) result=\(protection)")
        continue
      }
      if dispositions[tag] == .kept {
        await log("sweep tag=\(tag) result=kept")
        continue
      }
      releasing.insert(tag)
      // KNOWN LIMIT (#5167): a sheet already open keeps its last read; an installed leftover macOS
      // purges 5-25 s after this release (live-preview.md FACT: apple-api-semantics-measured)
      // shows its Download button only when the sheet is read again (reopened, or after a Remove or
      // Download). Leftovers are released at launch, a copy exit or a preview's end, rarely while
      // the sheet is open.
      let ok = await releaseSystemClaim(tag, visible: before)
      if ok {
        released += 1
        // A copy that started during the release may have saved this tag as kept: forget only
        // while no other copy runs, so that copy's record is never overwritten.
        let overlapAfter = await otherCopyRunning()
        if !overlapAfter { forgetReleased(tag) }
      }
      // Reopened to previews only once the record is settled, so no lease starts on a tag whose
      // removal record is about to be forgotten.
      releasing.remove(tag)
      // Logged on EVERY path, including the successful one. #2145 was invisible for two releases
      // partly because a release that did nothing looked exactly like a release that worked:
      // silence. It is also the only receipt: `AssetInventory.reservedLocales` read from a separate
      // process does NOT show this app's claims (measured — 18 samples across a live recording, all
      // empty), so an external prober cannot verify this and the app has to say so itself.
      await log("sweep tag=\(tag) result=\(ok ? "released" : "release_refused")")
    }
    // A Remove whose claim macOS no longer lists (released just before a quit, or never re-taken
    // after a lowered cap) is done. A fresh read, then the copy probe, then every check and clear
    // in ONE actor turn with no suspension: a copy that starts later cannot slip a claim in between.
    // An empty read proves nothing (#4937); a protected tag is settled by its own pass.
    let fresh = Set((await inventory.reserved()).map { $0.identifier(.bcp47) })
    if !fresh.isEmpty, !(await otherCopyRunning()) {
      reloadRecord()
      let settled = dispositions.filter { tag, disposition in
        disposition == .removal && !fresh.contains(tag) && protection(of: tag) == nil
      }.keys.sorted()
      settled.forEach { forgetReleased($0) }
      for tag in settled { await log("sweep tag=\(tag) result=removal_settled") }
    }
    if retake, released > 0, let installedTags {
      await retakeMissingKeptLocked(installed: await installedTags())
    }
    let heldAfter = Self.heldList(await inventory.reserved())
    await log(
      "sweep trigger=\(trigger) held_before=\(listed.count) released=\(released) held_after=\(heldAfter)"
    )
    wakeUnprotectedRemovalWaiters(except: skippedInUse)
    return .swept(skippedInUse: skippedInUse)
  }

  private enum SweepResult: Equatable {
    case unknownRead, otherCopyRunning
    /// A completed pass, with the tags it skipped because a preview was using them.
    case swept(skippedInUse: Set<String>)

    func skippedInUse(_ tag: String) -> Bool {
      if case .swept(let skipped) = self { return skipped.contains(tag) }
      return false
    }
  }

  /// Why `tag` must not be released right now, or nil.
  private func protection(of tag: String) -> String? {
    if activeKeepTag == tag { return "downloading" }
    if leases[tag] != nil { return "in_use" }
    if releasing.contains(tag) { return "in_use" }
    return nil
  }

  /// After a pass, a removal waiter wakes on every outcome unless a preview still uses that tag, or
  /// used it when this pass reached it (its last `endUse` queues the next pass, which tries it).
  /// The request itself stays until a release proves it done,
  /// so the sheet's bounded re-check decides what to show.
  private func wakeUnprotectedRemovalWaiters(except skipped: Set<String> = []) {
    for tag in removalWaiters.keys where protection(of: tag) == nil && !skipped.contains(tag) {
      settleRemovalWaiters(tag)
    }
  }

  // MARK: - Launch

  /// A copy with this bundle ID exited: reload and run the full launch reconcile again.
  private func copyExited() async {
    guard let copies, let installedTags else { return }
    await reconcileAtLaunch(copies: copies, installed: installedTags)
  }

  private func waitForLaunchReconcile() async {
    if launchReconciled { return }
    await withCheckedContinuation {
      launchWaiters.append($0)
      testEvents?("launch_waiter")
    }
  }

  private func openLaunchGate() {
    guard !launchReconciled else { return }
    launchReconciled = true
    let waiting = launchWaiters
    launchWaiters = []
    waiting.forEach { $0.resume() }
  }

  // MARK: - Helpers

  /// The claims a read shows, sorted, for the log; an empty read is "unknown" (#4937).
  private static func heldList(_ locales: [Locale]) -> String {
    let tags = Set(locales.map { $0.identifier(.bcp47) }).sorted()
    return tags.isEmpty ? "unknown" : "[" + tags.joined(separator: ",") + "]"
  }

  private var keptCount: Int { dispositions.values.filter { $0 == .kept }.count }

  /// Re-read the saved record before a mutation: another copy of the app may have changed it.
  private func reloadRecord() {
    let saved = keptStore.load()
    if saved != dispositions {
      dispositions = saved
      keptRevision &+= 1
    }
  }

  private func otherCopyRunning() async -> Bool {
    // No probe yet (before the launch reconcile): we cannot rule another copy out, so act as if one
    // runs and change nothing.
    guard let copies else { return true }
    return await copies.otherCopyRunning()
  }

  /// The only save of the kept record (#5140): every change also advances `keptRevision`.
  private func persistDispositions() {
    keptStore.save(dispositions)
    keptRevision &+= 1
  }

  /// After macOS gave a claim back: a removal request is done.
  private func forgetReleased(_ tag: String) {
    // Fresh record: another copy may have saved since this process last read it.
    reloadRecord()
    if dispositions[tag] == .removal {
      dispositions[tag] = nil
      persistDispositions()
      settleRemovalWaiters(tag)
    }
  }

  private func settleRemovalWaiters(_ tag: String) {
    guard let waiting = removalWaiters.removeValue(forKey: tag) else { return }
    testEvents?("removal_settled tag=\(tag)")
    waiting.forEach { $0.resume() }
  }

  /// Ask macOS to drop `tag`, and report whether the release is done.
  ///
  /// Two answers, in order, because they mean different things. macOS ACKNOWLEDGING the release is
  /// enough: a tag visible afterwards may be a replacement, and treating that as our failure would
  /// keep retrying a release of somebody else's claim. Only when macOS refuses do we re-read — a
  /// refusal also covers "there was nothing held", which is a success from here.
  ///
  /// The `release` Bool alone was never enough, and reading it was not the bug either: #2145 handed
  /// macOS a `Locale` it could not match, so the call returned false AND nothing happened, and no
  /// caller looked.
  private func releaseSystemClaim(_ tag: String, visible reserved: [Locale]) async -> Bool {
    let acknowledged = await inventory.release(
      AppleLocaleClaim.releaseTarget(tag: tag, reserved: reserved))
    if acknowledged { return true }
    let after = await inventory.reserved()
    if after.contains(where: { $0.identifier(.bcp47) == tag }) { return false }
    // #5123: dropping a request needs proof: the claim was visible and is now absent from a live
    // table. An empty read may be macOS 26's dead table (#4937); the request stays for a later sweep.
    let wasVisible = reserved.contains { $0.identifier(.bcp47) == tag }
    return wasVisible && !after.isEmpty
  }

  // MARK: - The transaction lock

  private func lock() async {
    if !held {
      held = true
      return
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      waiters.append(continuation)
      testEvents?("lock_queued")
    }
  }

  private func unlock() {
    if waiters.isEmpty {
      held = false
    } else {
      // Stays `held`; ownership passes straight to the next waiter.
      waiters.removeFirst().resume()
    }
  }
}
