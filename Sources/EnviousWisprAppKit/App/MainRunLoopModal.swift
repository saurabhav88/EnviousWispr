import AppKit
import EnviousWisprCore
import Foundation
import os

/// Runs app-modal AppKit dialogs off Swift concurrency's main-queue job via
/// `RunLoop.main.perform(inModes:)` so `DispatchQueue.main` and `@MainActor` tasks keep
/// draining while a modal panel or alert is open (#5194, #4898).
@MainActor
enum MainRunLoopModal {
  enum ModalRole: Equatable, Sendable {
    case standard
    case relocationOffer
    case nestedAlert
  }

  enum AlertPlacement {
    /// Waits until no modal reservation is active, then runs in `.default` mode if eligible.
    case queued(reason: StaticString = #function, isEligible: @MainActor () -> Bool = { true })
    /// Nests immediately in `[.default, .modalPanel]` over the exact presented Move card.
    case nestedOverRelocationOffer(
      offerID: UUID,
      isEligible: @MainActor () -> Bool = { true }
    )
  }

  private struct Reservation {
    let id: UUID
    let role: ModalRole
    var isPresented: Bool
  }

  private static var reservations: [Reservation] = []
  private static var stateWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

  static var isActive: Bool { !reservations.isEmpty }
  static var isPresentedActive: Bool { reservations.contains(where: \.isPresented) }
  static var hasWaiter: Bool { !stateWaiters.isEmpty }

  /// Non-nil only while a `.relocationOffer` reservation is actively presented onscreen.
  static var activeRelocationOfferID: UUID? {
    reservations.last(where: { $0.role == .relocationOffer && $0.isPresented })?.id
  }

  static func notifyStateWaiters() {
    let pending = stateWaiters
    stateWaiters.removeAll()
    pending.values.forEach { $0.resume() }
  }

  private static func releaseReservation(_ id: UUID) {
    guard let index = reservations.firstIndex(where: { $0.id == id }) else {
      preconditionFailure("Unbalanced MainRunLoopModal reservation release for \(id)")
    }
    reservations.remove(at: index)
    notifyStateWaiters()
  }

  /// Waits until no modal reservation is active or the requesting task is cancelled.
  static func waitUntilClosed(reason: StaticString = #function) async {
    while isActive, !Task.isCancelled {
      let id = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { cont in
          stateWaiters[id] = cont
          if !isActive || Task.isCancelled {
            stateWaiters.removeValue(forKey: id)?.resume()
          } else {
            #if DEBUG
              Task {
                await AppLogger.shared.log(
                  "MainRunLoopModal.waitUntilClosed parked (\(reason))",
                  level: .info, category: "UI")
              }
            #endif
          }
        }
      } onCancel: {
        Task { @MainActor in stateWaiters.removeValue(forKey: id)?.resume() }
      }
    }
  }

  /// Waits for the next reservation presentation/release or task cancellation.
  static func waitForStateChange() async {
    guard !Task.isCancelled else { return }
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        stateWaiters[id] = cont
        if Task.isCancelled {
          stateWaiters.removeValue(forKey: id)?.resume()
        }
      }
    } onCancel: {
      Task { @MainActor in stateWaiters.removeValue(forKey: id)?.resume() }
    }
  }

  /// Presents an `NSSavePanel` or `NSOpenPanel` single-flight in `.default` run-loop mode.
  /// Returns `nil` immediately if another modal is active, ineligible, or cancelled.
  static func runPanel<Panel: NSSavePanel, T: Sendable>(
    isEligible: @escaping @MainActor () -> Bool = { true },
    _ build: @escaping @MainActor () -> (
      panel: Panel, onComplete: @MainActor (NSApplication.ModalResponse) -> T?
    )?
  ) async -> T? {
    guard !isActive, !Task.isCancelled, isEligible() else { return nil }
    let id = UUID()
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    reservations.append(Reservation(id: id, role: .standard, isPresented: false))
    return await performReservedModal(
      id: id, modes: [.default], cancelled: cancelled, isEligible: isEligible
    ) {
      guard let built = build() else { return nil }
      let response = built.panel.runModal()
      guard !cancelled.withLock({ $0 }), !Task.isCancelled else { return nil }
      return built.onComplete(response)
    }
  }

  /// Presents an `NSPanel` via `NSApp.runModal(for:)` off the main-queue job.
  @discardableResult
  static func runWindowModal<T: Sendable>(
    queued: Bool = false,
    role: ModalRole = .standard,
    reason: StaticString = #function,
    isEligible: @escaping @MainActor () -> Bool = { true },
    _ build: @escaping @MainActor () -> (
      panel: NSPanel, onComplete: @MainActor (NSApplication.ModalResponse) -> T?
    )
  ) async -> T? {
    if queued {
      while isActive, !Task.isCancelled {
        guard isEligible() else { return nil }
        await waitUntilClosed(reason: reason)
      }
    } else {
      guard !isActive else { return nil }
    }
    guard !Task.isCancelled, isEligible() else { return nil }
    let id = UUID()
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    reservations.append(Reservation(id: id, role: role, isPresented: false))
    return await performReservedModal(
      id: id, modes: [.default], cancelled: cancelled, isEligible: isEligible
    ) {
      let built = build()
      let response = NSApp.runModal(for: built.panel)
      built.panel.orderOut(nil)
      guard !cancelled.withLock({ $0 }), !Task.isCancelled else { return nil }
      return built.onComplete(response)
    }
  }

  /// Presents an `NSAlert` either queued on `.default` or nested over an active Move offer.
  /// Returns whether the alert was actually presented.
  @discardableResult
  static func runAlert(
    placement: AlertPlacement,
    _ build: @escaping @MainActor () -> NSAlert
  ) async -> Bool {
    let modes: [RunLoop.Mode]
    let role: ModalRole
    let eligibilityCheck: @MainActor (UUID) -> Bool

    switch placement {
    case .queued(let reason, let isEligible):
      while isActive, !Task.isCancelled {
        guard isEligible() else { return false }
        await waitUntilClosed(reason: reason)
      }
      guard !Task.isCancelled, isEligible() else { return false }
      modes = [.default]
      role = .standard
      eligibilityCheck = { _ in isEligible() }

    case .nestedOverRelocationOffer(let offerID, let isEligible):
      guard !Task.isCancelled,
        activeRelocationOfferID == offerID,
        !reservations.contains(where: { $0.role == .nestedAlert }),
        isEligible()
      else { return false }
      modes = [.default, .modalPanel]
      role = .nestedAlert
      eligibilityCheck = { id in
        activeRelocationOfferID == offerID
          && !reservations.contains(where: { $0.id != id && $0.role == .nestedAlert })
          && isEligible()
      }
    }

    let id = UUID()
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    reservations.append(Reservation(id: id, role: role, isPresented: false))
    let presented: Bool? = await performReservedModal(
      id: id, modes: modes, cancelled: cancelled, isEligible: { eligibilityCheck(id) }
    ) {
      let alert = build()
      _ = alert.runModal()
      return true
    }
    return presented == true
  }

  private static func performReservedModal<T: Sendable>(
    id: UUID,
    modes: [RunLoop.Mode],
    cancelled: OSAllocatedUnfairLock<Bool>,
    isEligible: @escaping @MainActor () -> Bool,
    present: @escaping @MainActor () -> T?
  ) async -> T? {
    await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        RunLoop.main.perform(inModes: modes) {
          MainActor.assumeIsolated {
            defer { releaseReservation(id) }
            if cancelled.withLock({ $0 }) || Task.isCancelled || !isEligible() {
              cont.resume(returning: nil)
              return
            }
            if let index = reservations.firstIndex(where: { $0.id == id }) {
              reservations[index].isPresented = true
              notifyStateWaiters()
            }
            let output = present()
            let wasCancelled = cancelled.withLock { $0 } || Task.isCancelled
            cont.resume(returning: wasCancelled ? nil : output)
          }
        }
      }
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }
}
