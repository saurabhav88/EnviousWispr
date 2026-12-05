import Foundation
import os

/// What the user asked for about one downloaded language (#5123).
///
/// macOS deletes a downloaded speech language within seconds once no app holds a claim on it
/// (measured on macOS 27.3 in the bundled app, #5123), so a language the user downloaded stays only
/// while we keep its claim. `kept` means "hold the claim"; `removal` means "the user pressed Remove
/// and the claim has not been given back yet" (a recording was still using it, macOS refused, or the
/// app quit first).
package enum KeptDisposition: String, Sendable {
  case kept
  case removal
}

/// Where the per-language dispositions survive a relaunch.
///
/// Injected, with NO default at `LocaleClaims.init`: a default that silently reconnects a seam to
/// production is the #2145 cloud-review finding, and here it would let a test write the real
/// preference.
package struct KeptLocaleStore: Sendable {
  package var load: @Sendable () -> [String: KeptDisposition]
  package var save: @Sendable ([String: KeptDisposition]) -> Void

  package init(
    load: @escaping @Sendable () -> [String: KeptDisposition],
    save: @escaping @Sendable ([String: KeptDisposition]) -> Void
  ) {
    self.load = load
    self.save = save
  }

  /// `UserDefaults.standard`, NOT the shared `SettingsDefaults.store`: the dev and release apps share
  /// macOS's claim table but must not share this record, or one app's Remove would act on the
  /// other's languages.
  // #5167 base history: "share macOS's claim table" predates the per-bundle-ID measurement
  // (live-preview.md FACT: apple-api-semantics-measured); corrected in the #5167 rewrite. Keeping the
  // record per app stays right either way.
  package static let live = KeptLocaleStore(
    load: {
      let raw = UserDefaults.standard.dictionary(forKey: liveKey) as? [String: String] ?? [:]
      // An unknown value loads as absent rather than failing the whole record.
      return raw.compactMapValues(KeptDisposition.init(rawValue:))
    },
    save: { dispositions in
      if dispositions.isEmpty {
        UserDefaults.standard.removeObject(forKey: liveKey)
      } else {
        UserDefaults.standard.set(dispositions.mapValues(\.rawValue), forKey: liveKey)
      }
    })

  package static let liveKey = "livePreview.keptLanguages.v1"

  /// In memory only: tests and render harnesses, which must never touch the real preference.
  package static func ephemeral(_ initial: [String: KeptDisposition] = [:]) -> KeptLocaleStore {
    let box = OSAllocatedUnfairLock(initialState: initial)
    return KeptLocaleStore(
      load: { box.withLock { $0 } },
      save: { value in box.withLock { $0 = value } })
  }
}
