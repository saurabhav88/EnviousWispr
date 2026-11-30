import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation

// MARK: - Custom word save helper (#996 §4, F3)
//
// The one App-layer owner of target resolution shared by Quick Add and the
// learned-correction coordinator: WHICH stored word does a save write into,
// decided against the library as it is NOW. `quickAddTarget` is Quick Add's own
// implementation, moved here verbatim with its reasons; `proposalTarget` is the
// corrected-string entrypoint auto-learn uses and Quick Add never calls.
// Nothing here allocates a word id or writes: the write and the check that it
// landed are one dictionary command, `CustomWordsCoordinator.saveConfirmingSpelling`
// (#4086).

@MainActor
enum CustomWordSaveHelper {

  /// What an accept should write INTO, decided against the library as it is NOW.
  enum QuickAddTarget: Equatable {
    /// A pack term, converted to a user-owned override. Nothing in the user library to merge into.
    case override(CustomWord)
    /// A user word still in the library. Carries the CURRENT entry, never the snapshot.
    case live(CustomWord)
    /// It was in the library when the panel was ranked and is not there now.
    case gone
  }

  /// Resolve the merge target from the LIVE library rather than the ranking's snapshot.
  ///
  /// **`candidate.word` is a snapshot taken when the panel was ranked, and the panel is now
  /// persistent.** `windowDidResignKey` is deliberately a no-op — because treating focus loss as a
  /// dismissal cancelled the panel 339 ms after opening — so it can sit open across a visit to
  /// Settings. Appending an alias to that snapshot and handing it to `CustomWordsManager.update`
  /// replaces the WHOLE stored entry, so a canonical, alias, category, strictness or usage change
  /// made in between is silently reverted: a write that reports success while undoing the user's own
  /// edit.
  ///
  /// A third instance of two correct fixes composing into a defect neither had alone. Persistence
  /// was the fix for self-cancellation, and persistence is what gives the snapshot time to go stale.
  ///
  /// `.gone` is the same defect pointing the other way and is why this returns three cases rather
  /// than an optional: writing the snapshot back for a word deleted while the panel sat open would
  /// RESURRECT it, which is a silent undo of a deletion rather than of an edit.
  ///
  /// Scope, stated rather than implied: this reads the in-memory library, which is the one the
  /// editor writes through, so it covers every edit made inside this app. It is not a cross-process
  /// claim, and the app does not support a second instance.
  static func quickAddTarget(
    for candidate: QuickAddRanker.Candidate, in userWords: [CustomWord],
    packTerms: () -> [CustomWord]
  ) -> QuickAddTarget {
    // ASKED BEFORE THE PACK BRANCH, and the order is the whole point. `ownedByUser()` PRESERVES the
    // id, so a pack term the user overrode while this panel sat open is now a real user entry under
    // that same id — and converting the snapshot again would overwrite the override they just made.
    // A pack candidate that has not been overridden cannot be here: `packTermsNotOverridden` filters
    // the ranking by exactly this id set, so a pack row reaching this line has no live twin.
    if let current = userWords.first(where: { $0.id == candidate.word.id }) {
      return .live(current)
    }
    guard candidate.isPackTerm,
      let pack = packTerms().first(where: { $0.id == candidate.id })
    else { return .gone }

    // **A pack row whose CANONICAL the user already owns under a different id.** `ownedByUser()`
    // keeps the pack's id, and `packTermsNotOverridden` filters the ranking by ID, so a user word
    // called "Codec" and an enabled pack term called "Codec" are two rows with two ids and one name.
    // Converting the pack snapshot then hands `CustomWordsManager.add` a colliding canonical, which
    // it refuses SILENTLY (`guard !words.contains(sameCanonical) else { return }`) — and the
    // post-write confirmation then finds the spelling on the USER word and reports success for an
    // override that was never created.
    //
    // Merging into the user's own entry is not a consolation prize, it is the only action that can
    // succeed: while that canonical is taken, no override under it is writable, and the end state
    // the user asked for — this spelling maps to that word — is exactly what this produces.
    //
    // Scoped to pack rows deliberately. A USER candidate missing by id is `.gone`, which is a
    // deletion the panel must not paper over by matching on a name that happens to be reused.
    if let sameName = userWords.first(where: {
      $0.canonical.caseInsensitiveCompare(pack.canonical) == .orderedSame
      })
    {
      return .live(sameName)
    }
    // A PACK term cannot be written through the words coordinator: `CustomWordsManager.update` looks
    // the id up in the user library, does not find it, and returns having written NOTHING. Convert
    // to a user-owned override first. The resulting override reaches the polish lane as well as the
    // corrector lane, which the underlying pack term never did.
    return .override(pack.ownedByUser())
  }

  /// What a learned correction should write INTO, decided against the library
  /// as it is NOW, from the judged correction's corrected spelling (plan §3.1
  /// step 10). The correction has no ranking snapshot and no candidate id, so
  /// the question is asked of the spelling alone.
  enum ProposalTarget: Equatable {
    /// A user word whose canonical is the corrected spelling. Carries the
    /// CURRENT entry, never anything the correction remembered.
    case existing(CustomWord)
    /// An enabled pack term whose canonical is the corrected spelling, already
    /// converted to a user-owned override (`ownedByUser()` keeps the pack's
    /// id), exactly as Quick Add's `.override` does.
    case packOverride(CustomWord)
    /// No word carries that canonical: the learn creates a new word.
    case new
  }

  /// Resolve a learned correction's target from the corrected spelling alone,
  /// against the SUPPLIED current values: the user's words first, then the
  /// enabled pack terms. Pure; allocates no id and writes nothing. Matching
  /// uses the same normalisation as the filter that admitted the correction
  /// (`CorrectionPairKey.normalise`, NFC + casefold), so filtering and save
  /// resolution agree on what "the same canonical" means.
  static func proposalTarget(
    for corrected: String, in words: [CustomWord], packTerms: [CustomWord]
  ) -> ProposalTarget {
    let key = CorrectionPairKey.normalise(corrected.trimmingCharacters(in: .whitespaces))
    if let user = words.first(where: { CorrectionPairKey.normalise($0.canonical) == key }) {
      return .existing(user)
    }
    if let pack = packTerms.first(where: { CorrectionPairKey.normalise($0.canonical) == key }) {
      return .packOverride(pack.ownedByUser())
    }
    return .new
  }
}
