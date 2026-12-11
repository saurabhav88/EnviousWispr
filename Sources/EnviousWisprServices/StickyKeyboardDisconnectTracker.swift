import Foundation
import os

/// Disconnect evidence shared by the IOKit callback and the listener thread (#5060).
package final class StickyKeyboardDisconnectTracker: Sendable {
  private struct Disconnect: Sendable {
    let keyboard: ConnectedKeyboard
    let timestamp: TimeInterval
  }

  private struct State: Sendable {
    var candidates: Set<ConnectedKeyboard> = []
    var recentDisconnects: [Disconnect] = []
    var consumedEntryIDs: Set<UInt64> = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let uptime: @Sendable () -> TimeInterval
  private let connectedKeyboards: @Sendable () -> Set<ConnectedKeyboard>
  private static let coincidenceWindow: TimeInterval = 0.25

  package init(
    uptime: @escaping @Sendable () -> TimeInterval,
    connectedKeyboards: @escaping @Sendable () -> Set<ConnectedKeyboard>
  ) {
    self.uptime = uptime
    self.connectedKeyboards = connectedKeyboards
  }

  package func reset() {
    state.withLock { $0 = State() }
  }

  package func clearCandidates() {
    state.withLock { $0.candidates.removeAll() }
  }

  package func connectedKeyboardSnapshot() -> Set<ConnectedKeyboard> {
    connectedKeyboards()
  }

  package func recordMatchingConnectedKeyboards(
    _ keyboards: Set<ConnectedKeyboard>, keyboardType: Int64?, resetEpisode: Bool
  ) {
    state.withLock { s in
      if resetEpisode {
        s.candidates.removeAll()
        s.recentDisconnects.removeAll()
        s.consumedEntryIDs.removeAll()
      }
      s.candidates.formUnion(keyboards.filter {
        Self.matches($0.keyboardType, keyboardType)
      })
    }
  }

  package func noteKeyboardDisconnected(
    _ keyboard: ConnectedKeyboard, reportedTimestamp: TimeInterval?
  ) {
    let stamp = reportedTimestamp ?? uptime()
    state.withLock { s in
      if s.consumedEntryIDs.remove(keyboard.entryID) != nil { return }
      // Match by registry entry: a re-read keyboard type may differ from the stored candidate.
      guard s.candidates.contains(where: { $0.entryID == keyboard.entryID }) else { return }
      s.candidates = s.candidates.filter { $0.entryID != keyboard.entryID }
      s.recentDisconnects.removeAll { abs(stamp - $0.timestamp) > 2 }
      s.recentDisconnects.append(Disconnect(keyboard: keyboard, timestamp: stamp))
    }
  }

  /// Reads the registry before taking the lock. A vanished candidate or its matching IOKit
  /// notification retires one hardware flush even if another keyboard keeps the family flag set.
  package func consumeDisconnectFlushIfPresent(
    keyboardType: Int64?, eventTimestamp: TimeInterval?
  ) -> Bool {
    let connectedIDs = Set(connectedKeyboards().map(\.entryID))
    let stamp = eventTimestamp ?? uptime()
    return state.withLock { s in
      let matching = s.candidates.filter { Self.matches($0.keyboardType, keyboardType) }
      if let vanished = matching.first(where: { !connectedIDs.contains($0.entryID) }) {
        s.candidates.remove(vanished)
        s.recentDisconnects.removeAll { $0.keyboard.entryID == vanished.entryID }
        if s.consumedEntryIDs.count > 16 { s.consumedEntryIDs.removeAll() }
        s.consumedEntryIDs.insert(vanished.entryID)
        return true
      }
      if let index = s.recentDisconnects.firstIndex(where: {
        Self.matches($0.keyboard.keyboardType, keyboardType)
          && abs(stamp - $0.timestamp) <= Self.coincidenceWindow
      }) {
        let removed = s.recentDisconnects.remove(at: index)
        if s.consumedEntryIDs.count > 16 { s.consumedEntryIDs.removeAll() }
        s.consumedEntryIDs.insert(removed.keyboard.entryID)
        return true
      }
      return false
    }
  }

  private static func matches(_ deviceType: Int64?, _ eventType: Int64?) -> Bool {
    guard let deviceType, let eventType else { return true }
    return deviceType == eventType
  }
}
