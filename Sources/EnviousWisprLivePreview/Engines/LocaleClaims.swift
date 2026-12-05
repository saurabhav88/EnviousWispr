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
  /// Every claim macOS currently holds. **Machine-wide** — measured for #2145: other processes'
  /// claims appear here, and a claim outlives the process that took it, even under `SIGKILL`.
  // #5167 base history: "Machine-wide" came from #2145's command-line probes. Signed apps measured
  // later (live-preview.md FACT: apple-api-semantics-measured) each see only their own bundle ID's
  // claims; the correction lands with the #5167 rewrite. "Outlives the process" still holds.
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

/// How a claim was obtained. A closed set, so the log line has a vocabulary rather than a sentence.
package enum ClaimResult: String, Sendable {
  /// Somebody already held it — possibly us, possibly another process. We are riding on it.
  case alreadyHeld = "already_held"
  /// This process took it. Only this outcome makes the claim ours to give back.
  case reserved
  /// Refused as already-claimed while the table showed nothing; a second attempt succeeded.
  case recovered
  /// Refused twice with nothing shown (#4937): the caller works without a claim, never as ours.
  case unclaimed
}

/// Why a keep download was refused before it started (#5123).
package enum KeepAdmissionError: Error, Equatable, Sendable {
  /// The user already keeps as many languages as macOS allows us (live cap minus one).
  case limitReached
  /// Another keep download is running; one at a time across the app.
  case downloadInProgress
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
  case failed
}

/// What the user's Remove did.
package enum RemoveResult: String, Sendable {
  case released
  /// A recording still uses it; its last `finish` gives the claim back.
  case deferred
  /// macOS refused; the request stays for a later `finish`, eviction or launch.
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

/// Owns Apple's locale claims: who holds one, which are OURS, and which may be taken away.
///
/// ## Why this type exists at all
///
/// Review found four separate defects in this area, one per round, and each was patchable on its
/// own: eviction was missing, then a cached engine lost its claim, then two callers interleaved
/// inside the transaction, then a claim was evicted between being taken and being used. Four rounds
/// of the same subject is the signal that the patches were the problem.
///
/// The common root was that nothing modelled a claim being IN USE. Apple's inventory answers
/// "reserved or not"; it cannot answer "still needed", so every eviction was a guess. Two consumers
/// register their need — a recording, for as long as it is transcribing, and a download, for as long
/// as it is fetching — and eviction only ever takes a claim nobody registered.
///
/// ## #2145 added the second missing idea: OWNERSHIP, and moved the transaction here
///
/// The table is machine-wide, and one process can release another LIVE process's claim silently —
/// measured, the holder's own next read came back empty. So "nobody in this process needs it" was
/// never sufficient grounds to hand a claim back. `owned` records the tags this process actually
/// took, and nothing else is ever released or evicted. That hazard was inert only because the release
/// call itself was broken; repairing the release arms it, so the two land together.
///
/// **Ownership is best-effort, and the residual window is real — cloud review corrected an earlier
/// version of this comment that claimed otherwise.** `owned` records tags whose reserve call THIS
/// process completed successfully, and release and eviction are attempted only for those. It is a
/// conservative local gate, not proof of current ownership: no OS API answers "is this claim still
/// mine", so if another process releases OUR claim and re-takes the same tag before `finish` runs,
/// this ledger still says the tag is ours and the release will take THEIR claim.
///
/// That window is accepted, not overlooked. Closing it needs an ownership token macOS does not
/// expose; the only alternative is never releasing at all, which is precisely the bug this file
/// exists to fix and which leaks a machine-wide slot on every recording. So the gate removes the
/// large, routine failure (releasing a claim we never took, on every piggybacked recording) and
/// leaves a narrow one that requires another Speech client to release our claim and immediately
/// re-take the same locale.
///
/// Do NOT describe this as "only ever used to withhold an action". In `finish` it authorises one.
///
/// The transaction moved here from `ApplePreviewRecognizer`'s static methods in the same change.
/// Splitting reservation, use-counting and release across three owners is what let them make
/// incompatible decisions.
///
/// ## The lock is separate from the need
///
/// The lock serialises the read → maybe-evict → reserve → verify TRANSACTION, which suspends at every
/// step. **An actor is not enough for that**: it serialises calls but is reentrant at every `await`,
/// so two callers interleave inside one method — measured at 12 callers inside a section meant for 1.
/// The lock is held ACROSS the suspensions instead.
///
/// It is NOT held while the claim is used. A download takes ~30 s, and holding a global lock across
/// it would stall every preview that started meanwhile; the use registry protects the claim for that
/// span instead, which costs nothing and blocks nobody.
///
/// FIFO hand-off ported WHOLE from the shipped `AppLoggerTestExclusion` — `unlock()` keeps `held` true
/// and passes ownership straight to the next waiter, so there is no gap for a third caller and no
/// starvation. Porting a proven primitive partially is what caused the first defect in this list.
///
/// **The lock protects this process only.** Nothing here can serialise against another app, which is
/// why the recovery path below refuses to release rather than racing it.
///
/// #5167 destinations for the reasons above, pending the rewrite: #2145's "never release a live
/// holder's claim" moves to `sweep`'s protection (a live lease, the running download, a release in
/// flight, another copy of the app running); the FIFO lock and actor-reentrancy reasons stay with the
/// inventory transaction `sweep` and the download run under; #5123's keep and removal-proof reasons
/// move to `sweep` and `reconcileAtLaunch`; #5140's revision reason stays at download completion.
package actor LocaleClaims {
  package static let shared = LocaleClaims(
    keptStore: .live,
    inventory: .live,
    log: { await AppLogger.shared.log("LIVE_PREVIEW \($0)", category: "LivePreview") })

  private let inventory: LocaleInventory
  private let log: @Sendable (String) async -> Void

  private var held = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  /// Tag -> how many consumers currently depend on this claim. A count, not a flag: a recording and a
  /// download can legitimately need the same language at once.
  private var uses: [String: Int] = [:]

  /// Tags THIS process claimed itself. Never contains a claim we merely found already held — riding
  /// on somebody else's claim must not end with us releasing it.
  // #5167 replacement: `sweep` decides from the saved record plus in-process protection instead of
  // this in-memory set, which a forced stop empties while macOS keeps the claims.
  private var owned: Set<String> = []

  /// #5123: what the user asked for per downloaded language, persisted. A `.kept` language's claim
  /// is never given back by `finish` or eviction, because macOS deletes the language within seconds
  /// of the last claim going (measured, bundled app, macOS 27.3). Only Remove ends a keep.
  private var dispositions: [String: KeptDisposition]
  private let keptStore: KeptLocaleStore

  /// #5140: advances on every save of `dispositions` and at the end of every keep download, so a
  /// reader can tell whether the kept record or the installed languages changed while it was
  /// reading the installed lists. Never persisted.
  package private(set) var keptRevision: UInt64 = 0

  /// The one keep download in flight, app-wide (the dictation sheet and the meeting card share it).
  private var activeKeepTag: String?

  /// Waiting for a removal request to settle (its claim released, or the language kept again).
  private var removalWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  /// Not private, so a test can exercise this on its OWN instance rather than on the process-wide
  /// `shared`. Tests inside one suite run in parallel, so asserting against the singleton would make
  /// two tests contend for the thing they are measuring.
  package init(
    keptStore: KeptLocaleStore,
    inventory: LocaleInventory,
    log: @escaping @Sendable (String) async -> Void = { _ in }
  ) {
    self.inventory = inventory
    self.keptStore = keptStore
    self.dispositions = keptStore.load()
    self.log = log
  }

  // MARK: - One way in, one way out

  /// Claim `locale` and register one unit of work on it, in ONE locked step.
  ///
  /// **Claiming and registering must not be two calls.** Between an unlocked reserve and a later
  /// register the claim reads as unused, and the next caller through the lock can evict it — the same
  /// defect as having no registration at all, only harder to see.
  ///
  /// **Every caller MUST pair this with `finish(_:)`.**
  /// `purpose` names the caller in the log line — `prepare`, `session`, `download`. Two callers
  /// share these slots and a claim line with no purpose cannot say which one is holding.
  @discardableResult
  package func claim(_ locale: Locale, purpose: String) async throws -> ClaimResult {
    let tag = locale.identifier(.bcp47)
    await lock()
    let result: ClaimResult
    do {
      result = try await performClaim(locale)
    } catch {
      unlock()
      throw error
    }
    uses[tag, default: 0] += 1
    unlock()
    await log("claim \(purpose) tag=\(tag) result=\(result.rawValue)")
    return result
  }

  /// Give up one consumer's interest, returning the system claim when nobody is left AND it is ours.
  ///
  /// **The zero check is the point.** A recording ending must not drop a claim a download is still
  /// using, and vice versa — they legitimately overlap on the same language. The ownership check
  /// beside it is #2145's: a claim we never took is not ours to hand back.
  package func finish(_ locale: Locale) async {
    let tag = locale.identifier(.bcp47)
    await lock()
    let remaining = decrementUse(tag)
    var outcome = "still_in_use"
    if remaining == 0 {
      outcome = await releaseIfAllowed(tag)
    }
    unlock()
    // **Logged on EVERY path, including the successful one.** #2145 was invisible for two releases
    // partly because a release that did nothing looked exactly like a release that worked: silence.
    // A silent failure needs a feedback path, not just a fix, so the closed vocabulary here is what
    // makes "did the claim actually go back" answerable from one grep instead of an SDK probe.
    // It is also the only receipt available: `AssetInventory.reservedLocales` read from a separate
    // process does NOT show this app's claims (measured — 18 samples across a live recording, all
    // empty, while the app was mid-session), so an external prober cannot verify this and the app
    // has to say so itself.
    // #5167 destination: the same every-path, closed-vocabulary receipt moves to `sweep`'s log line.
    await log("claim finish tag=\(tag) outcome=\(outcome) remaining=\(remaining)")
  }

  // MARK: - Languages the user keeps (#5123)

  // #5167: previews stop claiming, so the spare slot then serves the one download in flight; the
  // limit itself (cap minus one, four on measured Macs) is unchanged.

  /// How many languages may be kept: Apple's live cap minus one slot left free for a preview in a
  /// language that is not kept. Read live, because Apple documents that the cap varies by device and
  /// free storage (5 measured on this Mac).
  package func limit() async -> Int {
    max(0, await inventory.maximumReserved() - 1)
  }

  /// Start a download the user wants kept: one at a time app-wide, refused at the limit for a NEW
  /// language (a kept one may always fetch its other module), then the ordinary claim transaction.
  ///
  /// The download's use is registered only once the claim succeeded, so a throw leaves nothing to
  /// balance. Every successful call MUST be paired with exactly one `endKeepDownload`.
  @discardableResult
  package func beginKeepDownload(_ locale: Locale) async throws -> ClaimResult {
    let tag = locale.identifier(.bcp47)
    await lock()
    if Task.isCancelled {
      unlock()
      throw CancellationError()
    }
    if activeKeepTag != nil {
      unlock()
      throw KeepAdmissionError.downloadInProgress
    }
    if dispositions[tag] != .kept,
      dispositions.values.filter({ $0 == .kept }).count >= (await limit())
    {
      unlock()
      throw KeepAdmissionError.limitReached
    }
    activeKeepTag = tag
    let result: ClaimResult
    do {
      result = try await performClaim(locale)
    } catch {
      activeKeepTag = nil
      unlock()
      throw error
    }
    uses[tag, default: 0] += 1
    unlock()
    await log("claim keep_admit tag=\(tag) result=\(result.rawValue)")
    return result
  }

  /// Finish a keep download: commit the keep when the language landed and we hold its claim, then
  /// retire the download's use through the shared release decision. Never throws.
  ///
  /// A language with no record becomes kept only when its claim is visible AND this process holds it
  /// (this download, or a recording running now): we never start keeping a claim somebody else took.
  /// A language the user removed earlier comes back to kept when its claim is visible, which only
  /// reverses their own Remove.
  package func endKeepDownload(_ locale: Locale, outcome: InstallOutcome) async -> KeepCommit {
    let tag = locale.identifier(.bcp47)
    await lock()
    guard activeKeepTag == tag else {
      unlock()
      await log("claim keep_end_unpaired tag=\(tag)")
      return .failed
    }
    var effective = outcome
    var commit = KeepCommit.failed
    var visible = false
    if outcome == .installed {
      visible = (await inventory.reserved()).contains { $0.identifier(.bcp47) == tag }
    }
    // Checked AFTER the last suspension, with no await between here and the decision: a download
    // cancelled at any point up to now must not start keeping anything.
    if effective == .installed, Task.isCancelled { effective = .cancelled }
    if effective == .installed {
      switch dispositions[tag] {
      case .kept?, .removal?:
        commit = visible ? .kept : .installedUnsecured
      case nil:
        commit = (visible && owned.contains(tag)) ? .kept : .installedUnsecured
      }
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
    let remaining = decrementUse(tag)
    let released = remaining == 0 ? await releaseIfAllowed(tag) : "still_in_use"
    activeKeepTag = nil
    unlock()
    await log(
      "claim keep_commit tag=\(tag) outcome=\(commit.rawValue) install=\(effective.rawValue) finish=\(released)"
    )
    return commit
  }

  /// The user's Remove. Only a kept language moves; the request is saved BEFORE the release so a
  /// quit cannot lose it. While a recording uses the language, its last `finish` gives it back.
  package func remove(_ locale: Locale) async -> RemoveResult {
    let tag = locale.identifier(.bcp47)
    await lock()
    let result: RemoveResult
    if activeKeepTag == tag {
      result = .refusedInProgress
    } else if dispositions[tag] != .kept {
      result = .notKept
    } else {
      dispositions[tag] = .removal
      persistDispositions()
      if uses[tag] != nil {
        result = .deferred
      } else {
        result = await releaseIfAllowed(tag) == "released" ? .released : .releaseRefused
      }
    }
    unlock()
    await log("claim remove tag=\(tag) outcome=\(result.rawValue)")
    return result
  }

  // #5167 replacement: `reconcileAtLaunch`, which always sweeps (even with an empty record) and keeps
  // the "a stale or empty reading must not erase what the user asked for" rule below.

  /// Once at launch (macOS 26+, the caller guards it): finish removals a quit interrupted, and
  /// re-take kept claims that are missing, only while a slot stays free for a live preview.
  ///
  /// `installed` is read by the caller OUTSIDE the lock (both transcriber modules). Never evicts and
  /// never drops a kept language: a stale or empty reading must not erase what the user asked for.
  package func restoreKept(installed: Set<String>) async {
    // Nothing kept or removed: take no lock, so a preview starting at launch never waits on this.
    guard !dispositions.isEmpty else { return }
    await lock()
    let before = await inventory.reserved()
    let visible = Set(before.map { $0.identifier(.bcp47) })
    for tag in dispositions.filter({ $0.value == .removal }).keys.sorted() {
      // A recording is using it: its last `finish` gives it back through the same predicate.
      guard mayRelease(tag) else {
        await log("claim restore tag=\(tag) result=removal_in_use")
        continue
      }
      if visible.contains(tag) {
        let released = await releaseSystemClaim(tag, visible: before)
        if released { forgetReleased(tag) }
        await log("claim restore tag=\(tag) result=\(released ? "removal_released" : "removal_refused")")
      } else if !visible.isEmpty {
        // A live table without it: nothing left to give back.
        forgetReleased(tag)
        await log("claim restore tag=\(tag) result=removal_cleared")
      }
    }
    let maximum = await inventory.maximumReserved()
    for tag in dispositions.filter({ $0.value == .kept }).keys.sorted() where installed.contains(tag) {
      // Re-read before every attempt: another Speech client may have taken a slot meanwhile.
      let held = Set((await inventory.reserved()).map { $0.identifier(.bcp47) })
      if held.contains(tag) { continue }
      guard held.count < maximum - 1 else {
        await log("claim restore tag=\(tag) result=no_spare_slot")
        continue
      }
      do {
        if try await inventory.reserve(Locale(identifier: tag)) {
          owned.insert(tag)
          await log("claim restore tag=\(tag) result=reserved")
        } else {
          await log("claim restore tag=\(tag) result=refused")
        }
      } catch {
        await log("claim restore tag=\(tag) result=refused error=\(String(reflecting: error))")
      }
    }
    unlock()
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

  /// Test-only view of the registrations.
  package func useCount(_ tag: String) -> Int { uses[tag] ?? 0 }

  /// Test-only view of what this process took.
  package func ownsClaim(_ tag: String) -> Bool { owned.contains(tag) }

  // MARK: - The transaction, always under the lock

  private func performClaim(_ locale: Locale) async throws -> ClaimResult {
    let tag = locale.identifier(.bcp47)
    let already = await inventory.reserved()
    if already.contains(where: { $0.identifier(.bcp47) == tag }) { return .alreadyHeld }

    if already.count >= (await inventory.maximumReserved()) {
      await makeRoom(reserved: already)
    }

    var recoveryTried = false
    while true {
      let newly = try await inventory.reserve(locale)
      // Only read back when the reserve did NOT newly claim: `true` is already the answer, and the
      // steady state should cost one inventory call per recording, not two.
      var heldAfter = newly
      if !newly {
        heldAfter = (await inventory.reserved()).contains { $0.identifier(.bcp47) == tag }
      }
      switch AppleLocaleClaim.outcome(
        reserveReturned: newly, heldAfter: heldAfter, recoveryAlreadyTried: recoveryTried)
      {
      case .proceed:
        // Ours only if WE took it. Finding it already held makes it somebody else's to release.
        if newly { owned.insert(tag) }
        return recoveryTried ? .recovered : (newly ? .reserved : .alreadyHeld)
      case .recover:
        // **Retry, never release.** macOS refused as already-claimed while reporting no such claim.
        // Releasing to clear the phantom is what a first draft did, and it is unsafe: between the
        // read that said "absent" and the release, another process can take that tag, and our
        // release would silently take it away — the exact harm the ownership ledger exists to
        // prevent. There is no cross-process lock to close that window with, so per
        // close-the-window-never-handle-it we do not open it.
        recoveryTried = true
        await log("claim reserve_refused_absent tag=\(tag) retrying_once")
      case .unclaimed:
        // #4937: on macOS 26 the table reads empty and refuses everything for the rest of this
        // process once Apple's speech helper has exited. Recognition still works (measured on
        // 26.6.2, installed en-US), so refusing cost users every preview until a restart. Drop any
        // older ownership: a table we cannot see gives no right to release or evict this tag.
        owned.remove(tag)
        await log("claim refused_absent_twice tag=\(tag)")
        return .unclaimed
      }
    }
  }

  // #5167 replacement: `sweep` runs before every download reserve and frees every releasable place,
  // so eviction at reserve time is deleted. Its reason (never break another live holder) moves to
  // `sweep`'s protection.
  /// Free one slot, or leave the table alone and let macOS's own refusal surface.
  ///
  /// A refused download is a bad outcome; silently breaking another app's live dictation is a worse
  /// one. When nothing is ours to give up, this does nothing and `reserve` throws its own `Code=11`.
  private func makeRoom(reserved: [Locale]) async {
    let tags = reserved.map { $0.identifier(.bcp47) }
    // Deterministic for one inventory reading: the first claim the shared predicate lets go.
    guard let victim = tags.first(where: mayRelease) else {
      let kept = dispositions.values.filter { $0 == .kept }.count
      await log("claim capacity held=\(tags.count) none_evictable kept=\(kept)")
      return
    }
    if await releaseSystemClaim(victim, visible: reserved) {
      forgetReleased(victim)
    } else {
      await log("claim eviction_refused tag=\(victim)")
    }
  }

  // #5167 replacement: `sweep` becomes the one release decision for every caller.
  /// **The one release decision (#5123)**, shared by `finish`, eviction, Remove and launch replay.
  ///
  /// Nobody is using it, the user has not asked to keep it, and it is ours to give back: either this
  /// process took it, or the user explicitly removed it. That last clause is the only way a claim we
  /// did not take this run can be released, and it needs the user's own Remove.
  private func mayRelease(_ tag: String) -> Bool {
    uses[tag] == nil && dispositions[tag] != .kept
      && (owned.contains(tag) || dispositions[tag] == .removal)
  }

  /// Release `tag` when the predicate allows it, returning the closed `finish` vocabulary.
  private func releaseIfAllowed(_ tag: String) async -> String {
    if dispositions[tag] == .kept { return "kept" }
    guard mayRelease(tag) else { return "not_ours" }
    if await releaseSystemClaim(tag) {
      forgetReleased(tag)
      return "released"
    }
    // Keep ownership and any removal request: a later `finish`, eviction or launch can try again.
    // Still wake anyone waiting on a removal: macOS may delete the language anyway (#4937's dead
    // table refuses releases), and the sheet's bounded re-check is how it would notice.
    if dispositions[tag] == .removal { settleRemovalWaiters(tag) }
    return "release_refused"
  }

  /// The only save of the kept record (#5140): every change also advances `keptRevision`.
  private func persistDispositions() {
    keptStore.save(dispositions)
    keptRevision &+= 1
  }

  /// After macOS gave a claim back: it is no longer ours, and a removal request is done.
  private func forgetReleased(_ tag: String) {
    owned.remove(tag)
    if dispositions[tag] == .removal {
      dispositions[tag] = nil
      persistDispositions()
      settleRemovalWaiters(tag)
    }
  }

  private func settleRemovalWaiters(_ tag: String) {
    removalWaiters.removeValue(forKey: tag)?.forEach { $0.resume() }
  }

  /// Returns once `locale`'s removal request has settled: its claim was released (immediately, or
  /// at the last `finish` of every session still using it, however long they overlap), or the
  /// language was kept again. Returns at once when no removal is pending (#5123).
  package func waitUntilRemovalSettles(_ locale: Locale) async {
    let tag = locale.identifier(.bcp47)
    // Under the claim lock, so it never lands midway through a `finish` that has cleared the use
    // count and is still awaiting Apple's release. No session uses it any more: its last finish
    // already tried the release (or a refusal left the request for retry), so nothing will wake a
    // waiter; let the caller re-check now.
    await lock()
    guard dispositions[tag] == .removal, uses[tag] != nil else {
      unlock()
      return
    }
    await withCheckedContinuation { continuation in
      removalWaiters[tag, default: []].append(continuation)
      unlock()
    }
  }

  /// Ask macOS to drop `tag`, and report whether we may stop considering it ours.
  ///
  /// Two answers, in order, because they mean different things. macOS ACKNOWLEDGING the release is
  /// enough: a tag visible afterwards may be another process's replacement, and treating that as our
  /// failure would make us hold ownership over somebody else's claim. Only when macOS refuses do we
  /// re-read — a refusal also covers "there was nothing held", which is a success from here.
  ///
  /// The `release` Bool alone was never enough, and reading it was not the bug either: #2145 handed
  /// macOS a `Locale` it could not match, so the call returned false AND nothing happened, and no
  /// caller looked.
  private func releaseSystemClaim(_ tag: String, visible: [Locale]? = nil) async -> Bool {
    let reserved: [Locale]
    if let visible {
      reserved = visible
    } else {
      reserved = await inventory.reserved()
    }
    let acknowledged = await inventory.release(
      AppleLocaleClaim.releaseTarget(tag: tag, reserved: reserved))
    if acknowledged { return true }
    let after = await inventory.reserved()
    if after.contains(where: { $0.identifier(.bcp47) == tag }) { return false }
    guard dispositions[tag] == .removal else { return true }
    // #5123: a removal request needs proof before it is dropped: the claim was visible and is now
    // absent from a live table. An empty read may be macOS 26's dead table (#4937), and a tag that
    // was never visible proves nothing; the request stays for a later finish or launch.
    let wasVisible = reserved.contains { $0.identifier(.bcp47) == tag }
    return wasVisible && !after.isEmpty
  }

  private func decrementUse(_ tag: String) -> Int {
    guard let count = uses[tag] else { return 0 }
    if count <= 1 {
      uses.removeValue(forKey: tag)
      return 0
    }
    uses[tag] = count - 1
    return count - 1
  }

  // MARK: - The transaction lock

  private func lock() async {
    if !held {
      held = true
      return
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      waiters.append(continuation)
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
