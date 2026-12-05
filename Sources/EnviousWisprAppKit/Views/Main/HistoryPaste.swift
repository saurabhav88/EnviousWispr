import AppKit
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Observation

/// History's Paste, shared by the dictation and meeting details (#3875, #3972 R36): the same
/// clipboard transaction as Paste Last Dictation, so "Restore clipboard after paste" and "Keep
/// dictations out of clipboard history" hold here too.
///
/// #4101: it pastes only into the app the user came from (`PreviousApplicationTracker`, read at
/// the press), and only once that app is OBSERVED in front: it hides this app, brings that app
/// forward if needed and checks again right before the write. When the app cannot be confirmed,
/// nothing touches the clipboard and History says so. This confirms an application, never a
/// window or a field, and a posted Command-V is not proof the text arrived.
///
/// One instance, built by `WisprBootstrapper` and shared by both details and the main window,
/// owns the one paste that may be waiting at a time. Why a paste did not happen goes to the
/// caller's `showNotice`, which History's page owns (`HistoryPasteNotice`).
@MainActor
@Observable
final class HistoryPaste {
  struct Effects {
    var hide: @MainActor () -> Void
    /// #4973: bounded off-main Accessibility trust query replacing the synchronous live read.
    var checkAccessibilityGranted:
      @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<Bool>
    var confirmation: FrontApplicationConfirmation.Effects
    var restoreClipboard: @MainActor () -> Bool
    var markTransient: @MainActor () -> Bool
    /// `ClipboardCleanup.manualPaste` on the general board with the real Command-V, in production.
    var manualPaste:
      @MainActor (
        _ text: String, _ restore: Bool, _ markTransient: Bool,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void
      ) async -> ClipboardCleanup.ManualClipboardResult
    /// #1070: live held-modifier check right before pasting. Defaults to false so unit tests
    /// without a desktop stay deterministic.
    var modifiersHeld: @MainActor () -> Bool = { false }
    /// #1070 / #4792: resolve remote-desktop vs native delivery from the destination's live focus.
    var resolveManualDelivery:
      @MainActor (_ target: NSRunningApplication) -> (
        plan: ManualPasteDeliveryPlan, snapshot: ManualPasteFocusSnapshot?
      ) = { _ in (.nativePaste(restoreClipboard: true, markTransient: false), nil) }
    /// #1070: revalidate that the sampled native field and window inside a remote client are still
    /// focused before posting a native Cmd+V (blocks focus moving to the guest canvas mid-probe).
    var verifyNativeInRemoteFocus:
      @MainActor (_ target: NSRunningApplication, _ snapshot: ManualPasteFocusSnapshot) -> Bool = {
        _, _ in true
      }
    /// #1070 / #4792: synchronous remote paste (keep on clipboard, verify sampled field+window,
    /// framed Cmd+V or Ctrl+V).
    var manualPasteRemote:
      @MainActor (
        _ text: String, _ modifier: PasteService.PasteKeyModifier,
        _ snapshot: ManualPasteFocusSnapshot?, _ target: NSRunningApplication,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void
      ) async -> ClipboardCleanup.ManualClipboardResult = { _, _, _, _, _, _ in .copied }
    /// #1070: async Apple Screen Sharing paste (keep on clipboard, cooperative bounce, ordered
    /// re-verification + caller rechecks, framed Cmd+V).
    var manualPasteScreenSharing:
      @MainActor (
        _ text: String, _ snapshot: ManualPasteFocusSnapshot?, _ target: NSRunningApplication,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void,
        _ checkAccessibility: @escaping @MainActor () async -> PermissionQueryOutcome<Bool>,
        _ evaluateCallerState: @escaping @MainActor () -> ClipboardCleanup.AsyncManualDispatchGate
      ) async -> (result: ClipboardCleanup.ManualClipboardResult, reason: ClipboardFallbackReason) =
      { _, _, _, _, _, _, _ in (.copied, .remoteCopied) }
    /// #1070: keep-on-clipboard copy used when remote paste is off or Screen Sharing Shared
    /// Clipboard is off/unreadable.
    var manualCopy:
      @MainActor (
        _ text: String,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void
      ) async -> ClipboardCleanup.ManualClipboardResult = { text, beforeWrite, onWrite in
        await ClipboardCleanup.manualCopy(
          text: text, on: .general, beforeWrite: beforeWrite, onWrite: onWrite)
      }
  }

  /// Plain-English notice shown in History when Paste kept the text on the clipboard (#1070).
  static func copiedNotice(for reason: ClipboardFallbackReason) -> String {
    switch reason {
    case .standard, .remoteCopied, .suppressedByNewerWrite:
      return DictationNarrator.remoteCopiedText
    case .screenSharingClipboardOff:
      return DictationNarrator.screenSharingClipboardOffText
    case .screenSharingClipboardUnreadable:
      return DictationNarrator.screenSharingClipboardUnreadableText
    }
  }

  /// The refusal for a destination that is missing or could not be confirmed, and for a clipboard
  /// that could not be used: in every case nothing was pasted and the text is still in History.
  static var couldNotPaste: String {
    String(
      localized: "Couldn't paste. Your text is still in History.",
      comment: "History: Paste could not use the clipboard, so nothing was pasted.")
  }

  private let effects: Effects
  @ObservationIgnored private var pending: (id: UInt64, task: Task<Void, Never>)?
  @ObservationIgnored private var nextID: UInt64 = 0

  init(effects: Effects) {
    self.effects = effects
  }

  /// Whether a paste is waiting for its destination.
  var isPending: Bool { pending != nil }

  /// Pastes the row's text into `destination`, the app the user came from. `allowed` and `text`
  /// are read again after the wait: a dictation can start, a held row can lapse, a meeting can be
  /// deleted and Accessibility can be turned off while History is hidden. A press while another
  /// paste waits is ignored. The returned task lets a caller (a test) wait for this one paste.
  @discardableResult
  func paste(
    destination: NSRunningApplication?,
    allowed: @escaping @MainActor () -> Bool,
    text: @escaping @MainActor () -> String?,
    showHistory: @escaping @MainActor () -> Void,
    showNotice: @escaping @MainActor (String) -> Void,
    dispatched: @escaping @MainActor () -> Void = {}
  ) -> Task<Void, Never>? {
    guard allowed() else { return nil }
    guard pending == nil else { return nil }
    // Refused before anything is hidden: with no app to return to, the text stays in History.
    guard let destination, !effects.confirmation.isTerminated(destination) else {
      showNotice(Self.couldNotPaste)
      return nil
    }
    nextID &+= 1
    let id = nextID
    let task = Task { [self] in
      await run(
        id: id, destination: destination, allowed: allowed, text: text, showHistory: showHistory,
        showNotice: showNotice, dispatched: dispatched)
      if pending?.id == id { pending = nil }
    }
    pending = (id, task)
    return task
  }

  /// The main window closed: a waiting paste ends.
  func windowClosed() { cancelPending() }

  /// A committed navigation in the main window: leaving History ends a waiting paste; staying on
  /// it (another History selection, a filter) does not. Hiding the app for the paste is not a
  /// navigation and never reaches here.
  func navigated(from previous: SettingsPage, to current: SettingsPage) {
    if previous == .history, current != .history { cancelPending() }
  }

  /// Ends the waiting paste, if any. Idempotent. The request is forgotten before its task is
  /// cancelled, so a task that resumes later writes nothing, shows nothing and cannot clear a
  /// newer paste.
  func cancelPending() {
    guard let waiting = pending else { return }
    pending = nil
    waiting.task.cancel()
  }

  private func isCurrent(_ id: UInt64) -> Bool { pending?.id == id && !Task.isCancelled }


  private func run(
    id: UInt64, destination: NSRunningApplication, allowed: @escaping @MainActor () -> Bool,
    text: @escaping @MainActor () -> String?, showHistory: @MainActor () -> Void,
    showNotice: @MainActor (String) -> Void, dispatched: @MainActor () -> Void
  ) async {
    /// Brings History back and says why nothing was pasted.
    func refuse(_ notice: String) {
      showHistory()
      showNotice(notice)
    }
    guard isCurrent(id) else { return }
    effects.hide()
    let confirmation = FrontApplicationConfirmation(effects: effects.confirmation)
    let outcome = await confirmation.bringToFront(destination)
    // A cancelled paste ends silently: the user closed the window or left History.
    guard isCurrent(id) else { return }
    switch outcome {
    case .cancelled:
      return
    case .targetGone, .focusLost:
      refuse(Self.couldNotPaste)
      return
    case .confirmed:
      break
    }
    // No await from here to the write: these are the state the paste meets.
    let readText = text
    let initialAXOutcome = await effects.checkAccessibilityGranted(
      ContinuousClock.now.advanced(by: .seconds(1)))
    guard isCurrent(id) else { return }
    switch initialAXOutcome {
    case .cancelled:
      return
    case .unavailable:
      if allowed() { refuse(Self.couldNotPaste) }
      return
    case .value(false):
      if allowed() { showHistory() }
      return
    case .value(true):
      break
    }
    guard allowed(), let text = text() else {
      // Nothing was written or pasted; bring History back rather than leave the app hidden
      // (cloud review of PR #3945). The row's own state now explains why Paste stood down.
      showHistory()
      return
    }
    guard !effects.confirmation.isTerminated(destination), confirmation.isFrontmost(destination)
    else {
      refuse(Self.couldNotPaste)
      return
    }
    guard !effects.modifiersHeld() else {
      refuse(Self.couldNotPaste)
      return
    }

    let (deliveryPlan, focusSnapshot) = effects.resolveManualDelivery(destination)
    let result: ClipboardCleanup.ManualClipboardResult
    var copiedReason: ClipboardFallbackReason = .standard
    var callerInvalidated = false
    var preWriteRefusedMessage: String?
    var screenSharingAXOutcome: PermissionQueryOutcome<Bool>?
    let checkBeforeWrite: @MainActor () -> Bool = { [self] in
      if case .nativePaste = deliveryPlan, let snapshot = focusSnapshot,
        !self.effects.verifyNativeInRemoteFocus(destination, snapshot)
      {
        preWriteRefusedMessage = Self.couldNotPaste
        return false
      }
      guard self.isCurrent(id), allowed(),
        !self.effects.confirmation.isTerminated(destination),
        let currentText = readText(), currentText == text
      else {
        callerInvalidated = true
        return false
      }
      if case .nativePaste = deliveryPlan {
        guard confirmation.isFrontmost(destination), !self.effects.modifiersHeld() else {
          preWriteRefusedMessage = Self.couldNotPaste
          return false
        }
      }
      return true
    }
    let recordWrite: @MainActor (ClipboardWriteReceipt) -> Void = { _ in }

    switch deliveryPlan {
    case .nativePaste:
      // #1070 / #4973: if `resolveManualDelivery` queried a remote client's AX tree (slow
      // cross-process read), bound-sample AX trust FIRST, then synchronously revalidate focus,
      // caller state, text, destination, frontmost PID, and held modifiers right before pasting.
      if let snapshot = focusSnapshot {
        let remoteAXOutcome = await effects.checkAccessibilityGranted(
          ContinuousClock.now.advanced(by: .seconds(1)))
        guard isCurrent(id) else { return }
        switch remoteAXOutcome {
        case .cancelled:
          return
        case .unavailable:
          if allowed() { refuse(Self.couldNotPaste) }
          return
        case .value(false):
          if allowed() { showHistory() }
          return
        case .value(true):
          break
        }
        guard effects.verifyNativeInRemoteFocus(destination, snapshot) else {
          refuse(Self.couldNotPaste)
          return
        }
        guard allowed(), let currentText = readText(), currentText == text else {
          if allowed() { showHistory() }
          return
        }
        guard !effects.confirmation.isTerminated(destination),
          confirmation.isFrontmost(destination),
          !effects.modifiersHeld()
        else {
          refuse(Self.couldNotPaste)
          return
        }
      }
      result = await effects.manualPaste(
        text, effects.restoreClipboard(), effects.markTransient(), checkBeforeWrite, recordWrite)
    case .remotePaste(let modifier):
      copiedReason = .remoteCopied
      result = await effects.manualPasteRemote(
        text, modifier, focusSnapshot, destination, checkBeforeWrite, recordWrite)
    case .screenSharingPaste:
      let (ssResult, ssReason) = await effects.manualPasteScreenSharing(
        text, focusSnapshot, destination, checkBeforeWrite, recordWrite,
        { [self] in
          let outcome = await self.effects.checkAccessibilityGranted(
            ContinuousClock.now.advanced(by: .seconds(1)))
          screenSharingAXOutcome = outcome
          return outcome
        }
      ) { [self] in
        guard self.isCurrent(id), allowed(),
          !self.effects.confirmation.isTerminated(destination),
          let currentText = readText(), currentText == text
        else {
          callerInvalidated = true
          return .abortAndRestore
        }
        guard confirmation.isFrontmost(destination),
          !self.effects.modifiersHeld()
        else { return .keepCopied }
        return .proceed
      }
      result = ssResult
      copiedReason = ssReason
    case .copyOnly(let reason):
      copiedReason = reason
      result = await effects.manualCopy(text, checkBeforeWrite, recordWrite)
    }

    guard isCurrent(id) else { return }
    if let axOutcome = screenSharingAXOutcome {
      switch axOutcome {
      case .cancelled:
        return
      case .unavailable:
        if allowed() { refuse(Self.couldNotPaste) }
        return
      case .value(false):
        callerInvalidated = true
      case .value(true):
        break
      }
    }
    if callerInvalidated {
      // If the destination app quit mid-bounce, tell the user nothing was pasted (matching the
      // pre-bounce targetGone refusal); otherwise stand down quietly without reopening History
      // if dictation started (`!allowed()`).
      if effects.confirmation.isTerminated(destination) {
        if allowed() { refuse(Self.couldNotPaste) }
      } else if allowed() {
        showHistory()
      }
      return
    }
    if let preWriteRefusedMessage {
      refuse(preWriteRefusedMessage)
      return
    }
    switch result {
    case .dispatched:
      dispatched()
    case .copied:
      if copiedReason == .suppressedByNewerWrite {
        refuse(Self.couldNotPaste)
      } else {
        refuse(Self.copiedNotice(for: copiedReason))
      }
    case .dispatchFailed:
      // The text is on the clipboard and no restore is scheduled.
      refuse(Self.copiedNotice(for: .standard))
    case .clipboardBusy, .callerAborted, .writeFailed:
      refuse(Self.couldNotPaste)
    }
  }
}

extension HistoryPaste {
  /// The production effects: the real hide, permission read, activation and clipboard.
  static func live(
    settings: SettingsManager, permissions: PermissionsService,
    application: any ApplicationActivating
  ) -> HistoryPaste {
    HistoryPaste(
      effects: Effects(
        hide: { NSApp.hide(nil) },
        checkAccessibilityGranted: { deadline in
          await permissions.liveAccessibilityGranted(deadline: deadline)
        },
        confirmation: .init(
          frontmost: { NSWorkspace.shared.frontmostApplication },
          isTerminated: { $0.isTerminated },
          // The AX route first, as Paste Last does: macOS 14+ refuses a background process the
          // foreground through `activate()`.
          activate: { app in
            application.forceActivate(processIdentifier: app.processIdentifier)
              || application.activate(app)
          },
          sleep: { try? await Task.sleep(for: $0) },
          now: { ContinuousClock.now }),
        restoreClipboard: { [weak settings] in settings?.restoreClipboardAfterPaste ?? true },
        markTransient: { [weak settings] in settings?.keepDictationsOutOfClipboardHistory ?? false
        },
        manualPaste: { text, restore, markTransient, beforeWrite, onWrite in
          await ClipboardCleanup.manualPasteWithResult(
            text: text, restore: restore, markTransient: markTransient, on: .general,
            beforeWrite: beforeWrite, onWrite: onWrite,
            dispatch: {
              PasteService.postPasteKeystrokeResult(
                keyCode: SyntheticCopyChord.commandVKeyCode())
            })
        },
        modifiersHeld: { PasteService.userModifiersHeld() },
        resolveManualDelivery: { [weak settings] target in
          ManualPasteDeliveryPlan.resolveLive(
            for: target,
            restoreClipboard: settings?.restoreClipboardAfterPaste ?? true,
            markTransient: settings?.keepDictationsOutOfClipboardHistory ?? false,
            remoteDesktopPasteMode: settings?.remoteDesktopPasteMode ?? .off)
        },
        verifyNativeInRemoteFocus: { target, snapshot in
          PasteService.focusedElementAndWindowMatch(
            pid: target.processIdentifier,
            expectedElement: snapshot.element,
            expectedWindow: snapshot.window)
        },
        manualPasteRemote: { text, modifier, snapshot, target, beforeWrite, onWrite in
          await ClipboardCleanup.manualPasteWithResult(
            text: text, restore: false, markTransient: false, on: .general,
            beforeWrite: beforeWrite,
            beforeDispatch: {
              // #1070: run the slow cross-process AX check FIRST, then confirm frontmost PID and
              // held modifiers immediately before posting so an app switch during AX never gets
              // the shortcut.
              guard
                PasteService.focusedElementAndWindowMatch(
                  pid: target.processIdentifier,
                  expectedElement: snapshot?.element,
                  expectedWindow: snapshot?.window)
              else { return false }
              guard !target.isTerminated,
                NSWorkspace.shared.frontmostApplication?.processIdentifier
                  == target.processIdentifier
              else { return false }
              return !PasteService.userModifiersHeld()
            },
            onWrite: onWrite,
            dispatch: {
              PasteService.postPasteKeystrokeResult(
                keyCode: SyntheticCopyChord.pasteKeyCode(for: modifier),
                modifier: modifier)
            })
        },
        manualPasteScreenSharing: { text, snapshot, target, beforeWrite, onWrite, checkAccessibility, evaluateCallerState in
          await HistoryPaste.liveScreenSharingPaste(
            text: text, snapshot: snapshot, target: target,
            beforeWrite: beforeWrite,
            onWrite: onWrite,
            checkAccessibility: checkAccessibility,
            evaluateCallerState: evaluateCallerState)
        },
        manualCopy: { text, beforeWrite, onWrite in
          await ClipboardCleanup.manualCopy(
            text: text, on: .general, beforeWrite: beforeWrite, onWrite: onWrite)
        }))
  }

  /// Screen Sharing dispatch helper exercised directly by production `.live` wiring and
  /// `HistoryPasteTests` against an isolated pasteboard.
  static func liveScreenSharingPaste(
    text: String,
    snapshot: ManualPasteFocusSnapshot?,
    target: NSRunningApplication,
    beforeWrite: @escaping @MainActor () -> Bool = { true },
    onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void = { _ in },
    checkAccessibility: @escaping @MainActor () async -> PermissionQueryOutcome<Bool>,
    evaluateCallerState: @escaping @MainActor () -> ClipboardCleanup.AsyncManualDispatchGate,
    pasteboard: NSPasteboard = .general,
    bounceFocus: @escaping @MainActor (NSRunningApplication) async -> Bool = {
      await PasteService.bounceFocusForScreenSharing(targetApp: $0)
    },
    sharedClipboardState: @escaping @MainActor (pid_t, URL?) -> PasteService.ScreenSharingClipboardState = {
      PasteService.screenSharingSharedClipboardState(pid: $0, bundleURL: $1)
    },
    focusMatches: @escaping @MainActor (pid_t, ManualPasteFocusSnapshot?) -> Bool = {
      pid, snapshot in
      PasteService.focusedElementAndWindowMatch(
        pid: pid, expectedElement: snapshot?.element, expectedWindow: snapshot?.window)
    },
    frontmostPID: @escaping @MainActor () -> pid_t? = {
      NSWorkspace.shared.frontmostApplication?.processIdentifier
    },
    modifiersHeld: @escaping @MainActor () -> Bool = {
      PasteService.userModifiersHeld()
    },
    dispatch: @escaping @MainActor () -> PasteService.PasteKeystrokeResult = {
      PasteService.postPasteKeystrokeResult(
        keyCode: SyntheticCopyChord.commandVKeyCode(), modifier: .command)
    }
  ) async -> (result: ClipboardCleanup.ManualClipboardResult, reason: ClipboardFallbackReason) {
    var finalReason: ClipboardFallbackReason = .remoteCopied
    let result = await ClipboardCleanup.manualPasteAsync(
      text: text, restore: false, markTransient: false, on: pasteboard,
      beforeWrite: beforeWrite,
      beforeDispatch: { writtenChangeCount in
        let bounced = await bounceFocus(target)
        guard await checkAccessibility() == .value(true) else {
          return .abortAndRestore
        }
        guard bounced else {
          return evaluateCallerState() == .abortAndRestore ? .abortAndRestore : .keepCopied
        }
        let state = sharedClipboardState(target.processIdentifier, target.bundleURL)
        guard state == .on else {
          finalReason =
            state == .off ? .screenSharingClipboardOff : .screenSharingClipboardUnreadable
          return evaluateCallerState() == .abortAndRestore ? .abortAndRestore : .keepCopied
        }
        guard focusMatches(target.processIdentifier, snapshot) else {
          return evaluateCallerState() == .abortAndRestore ? .abortAndRestore : .keepCopied
        }
        let callerGate = evaluateCallerState()
        guard callerGate == .proceed else { return callerGate }
        guard !target.isTerminated,
          frontmostPID() == target.processIdentifier,
          pasteboard.changeCount == writtenChangeCount,
          !modifiersHeld()
        else { return .keepCopied }
        return .proceed
      },
      onWrite: onWrite,
      dispatch: dispatch)
    return (result, finalReason)
  }
}
