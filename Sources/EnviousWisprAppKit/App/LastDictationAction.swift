import AppKit
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation

/// Paste or copy the newest delivered dictation again (#3106): the one owner behind the menu-bar
/// item, the Paste Last chord and the Copy Last chord. Each of those is a thin caller.
///
/// **Branches on the action FIRST.** Copy needs no target, no activation and no Accessibility: it
/// puts text on the clipboard and works even with our own window in front. Paste aims a synthetic
/// Cmd+V at another application, so every check below is Paste's alone.
///
/// **Paste never pastes into an application the user did not choose.** The target is the
/// application sampled when the user acted (the chord's PRESS, or the menu's opening), never the one
/// frontmost when the paste finally runs. If it quit, is us, or cannot be brought back to the front,
/// the action refuses and writes nothing.
///
/// **Every await is followed by the same re-checks**: recording, the target, and the row read again
/// by id. The text is never taken from a snapshot made before an await.
@MainActor
final class LastDictationAction {

  enum Action: String, CaseIterable { case paste, copy }
  enum Source: String, CaseIterable { case menu, chord }
  /// Where a paste was aimed (#3437): the front application, or a keyboard-focus owner that is not
  /// front (a launcher panel such as Raycast's). Logged, not sent as telemetry.
  enum Route: String, CaseIterable { case front, owner }

  /// The keyboard-focus owner sampled at the chord press (#3437): the application and the exact
  /// focused element, so the write can confirm the same field, not only the same process.
  struct KeyboardOwnerSnapshot {
    let application: NSRunningApplication
    let element: AXUIElement
  }

  /// What a Paste was aimed at when its gesture began.
  enum ChordTarget {
    /// The front application (nil when none could be read).
    case front(NSRunningApplication?)
    /// A different application holding the keyboard focus, which a post at the session tap would
    /// never reach (#3437, measured with Raycast's panel).
    case focusOwner(KeyboardOwnerSnapshot)

    var application: NSRunningApplication? {
      switch self {
      case .front(let application): application
      case .focusOwner(let snapshot): snapshot.application
      }
    }

    var route: Route {
      switch self {
      case .front: .front
      case .focusOwner: .owner
      }
    }
  }

  /// The closed outcome vocabulary of `dictation.last_reused`. `dispatched` means Cmd+V was POSTED,
  /// not that the text landed: nothing observes landing here. `copied` means the write succeeded.
  enum Outcome: String, CaseIterable {
    case dispatched
    case copied
    case dispatchFailed = "dispatch_failed"
    case clipboardBusy = "clipboard_busy"
    case noDictation = "no_dictation"
    case ownWindow = "own_window"
    case targetGone = "target_gone"
    case recording
    case axDenied = "ax_denied"
    /// The chord's modifiers were still held when the deadline passed, so no Cmd+V was posted: a
    /// held Control or Command can turn the synthetic paste into a different chord.
    case keysHeld = "keys_held"
    /// The sampled application could not be brought back to the front, so no Cmd+V was posted.
    /// Posting anyway would paste into whatever app IS in front.
    case focusLost = "focus_lost"
    /// The task running the paste was cancelled during one of its waits, or a newer Copy Last
    /// superseded it before its write (#3135), so nothing was written. Distinct from `keys_held`:
    /// nothing about the user's keys is known when this is reported.
    case cancelled
    /// The clipboard write did not take (read back and not found), so nothing was pasted or copied.
    case writeFailed = "write_failed"
  }

  /// Everything this action touches, injected so a test drives it without a desktop.
  struct Environment {
    var lastPasteable: @MainActor () -> (id: UUID, text: String)?
    var textForReuse: @MainActor (UUID) -> String?
    var isDictationActive: @MainActor () -> Bool
    var isAccessibilityTrusted: @MainActor () -> Bool
    var frontmost: @MainActor () -> NSRunningApplication?
    /// The application and element holding the system keyboard focus, when it is an eligible
    /// application (#3437). One bounded Accessibility read per call; nil when unreadable.
    var keyboardOwner: @MainActor () -> KeyboardOwnerSnapshot?
    var isTerminated: @MainActor (NSRunningApplication) -> Bool
    /// Whether an application is this app. Asked as a question, not by comparing a pid here,
    /// because `NSRunningApplication.current` has no pid outside a launched app bundle.
    var isOwnApplication: @MainActor (NSRunningApplication) -> Bool
    var activate: @MainActor (NSRunningApplication) -> Bool
    var modifiersHeld: @MainActor () -> Bool
    var restoreClipboard: @MainActor () -> Bool
    /// The "keep dictations out of clipboard history apps" setting (#3672), read at the same moment
    /// as `restoreClipboard`, immediately before the write.
    var markTransient: @MainActor () -> Bool
    /// Whether the clipboard is still held by the last dictation's cleanup or a Quick Add takeover,
    /// so a reuse write now would be refused (#3135). `ClipboardCleanup.isBoardHeldForManualWrite`.
    var clipboardHeld: @MainActor () -> Bool
    /// Told how long a reuse waited when it found the clipboard held (#3135); DEBUG log in
    /// production, so a live check can prove it met a held board rather than a free one.
    var clipboardWaited: @MainActor (Duration) -> Void
    /// `ClipboardCleanup.manualPaste` on the general board with the real Cmd+V, in production.
    var manualPaste:
      @MainActor (
        _ text: String, _ restore: Bool, _ markTransient: Bool,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void
      ) async -> ClipboardCleanup.ManualClipboardResult
    /// `manualPaste` with Cmd+V posted at one process (#3437), for a keyboard owner that is not
    /// front; the same clipboard transaction, restore and transient-marker contracts.
    var manualPasteAtProcess:
      @MainActor (
        _ text: String, _ restore: Bool, _ markTransient: Bool, _ pid: pid_t,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void
      ) async -> ClipboardCleanup.ManualClipboardResult
    /// #1070 / #4792: resolve remote-desktop vs native delivery from the pinned target's live
    /// focus. Defaults to native paste so existing unit tests without remote fixtures stay unchanged.
    var resolveManualDelivery:
      @MainActor (_ target: NSRunningApplication, _ overrideElement: AXUIElement?) -> (
        plan: ManualPasteDeliveryPlan, snapshot: ManualPasteFocusSnapshot?
      ) = { _, _ in (.nativePaste(restoreClipboard: true, markTransient: false), nil) }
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
    /// re-verification + caller recheck, framed Cmd+V). Returns the clipboard result plus any
    /// updated fallback reason observed after the bounce.
    var manualPasteScreenSharing:
      @MainActor (
        _ text: String, _ snapshot: ManualPasteFocusSnapshot?, _ target: NSRunningApplication,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void,
        _ evaluateCallerState: @escaping @MainActor () -> ClipboardCleanup.AsyncManualDispatchGate
      ) async -> (result: ClipboardCleanup.ManualClipboardResult, reason: ClipboardFallbackReason) =
      { _, _, _, _, _, _ in (.copied, .remoteCopied) }
    /// #1070: present the Copied / Screen Sharing pill when Paste Last kept the text on the
    /// clipboard instead of posting a keystroke, anchored by the actual `ClipboardWriteReceipt`.
    var presentCopiedNotice:
      @MainActor (_ reason: ClipboardFallbackReason, _ writtenChangeCount: Int?) -> Void = { _, _ in }
    var manualCopy:
      @MainActor (
        _ text: String,
        _ beforeWrite: @escaping @MainActor () -> Bool,
        _ onWrite: @escaping @MainActor (ClipboardWriteReceipt) -> Void
      ) async -> ClipboardCleanup.ManualClipboardResult
    var openPermissions: @MainActor () -> Void
    /// The route is the paste's own (nil for Copy), captured when its gesture began.
    var report: @MainActor (Action, Source, Outcome, Route?) -> Void
    var sleep: @MainActor (Duration) async -> Void
    /// A monotonic reading. The waits end when THIS says the deadline passed, not after a count of
    /// sleeps: a loaded main actor makes each sleep longer than asked.
    var now: @MainActor () -> ContinuousClock.Instant
  }

  /// How often the modifier and clipboard waits look, and how long the modifier wait may take. The
  /// poll is cheap (one flags read); the deadline is a fail-safe, not an expected duration, measured
  /// on `now`. The activation wait's values live in `FrontApplicationConfirmation` (#4101).
  static let pollInterval: Duration = .milliseconds(10)
  static let modifierReleaseDeadline: Duration = .seconds(1)

  private let environment: Environment

  /// What the Paste chord was aimed at when it went DOWN: the front application, or a keyboard
  /// owner that is not front (#3437). Taken on the press because the paste fires on the release;
  /// consumed by that release.
  private var chordTarget: ChordTarget?

  /// The Copy Last still waiting for the clipboard, if any (#3135). Any newer reuse cancels it, a
  /// Copy at its press and a Paste immediately before its write: the latest action wins, so an older
  /// copy cannot wake afterwards and overwrite the clipboard a newer one wrote (or is pasting from).
  private var pendingCopy: Task<Void, Never>?

  /// Copy presses so far (#3135). A Paste notes the count at its press and refuses (`cancelled`)
  /// if a Copy was pressed since, immediately before its write: a paste still waiting must not wake
  /// after a newer Copy and replace the clipboard that Copy set. A newer Paste does not stop an
  /// older one; two Paste presses paste twice, as before (#3106).
  private var copyPresses = 0

  init(environment: Environment) {
    self.environment = environment
  }

  // MARK: Entry points

  /// The Paste Last chord went down. Samples the target now, before anything can move focus: the
  /// front application, and the keyboard owner (#3437). A different eligible application holding
  /// the keyboard (a launcher panel over the front app) becomes the target; otherwise the front app.
  func notePasteChordPressed() {
    let front = environment.frontmost()
    if let owner = environment.keyboardOwner(), !environment.isTerminated(owner.application),
      !environment.isOwnApplication(owner.application),
      owner.application.processIdentifier != front?.processIdentifier
    {
      chordTarget = .focusOwner(owner)
    } else {
      chordTarget = .front(front)
    }
  }

  /// The Paste Last chord was released. SYNCHRONOUS on the release turn: the press-time target and
  /// the row to paste are taken now, into this invocation's own task, so a second press arriving
  /// before that task runs cannot replace either (final review, #3106). The returned task lets a
  /// caller (a test) wait for this one invocation.
  @discardableResult
  func pasteFromChord() -> Task<Void, Never> {
    let target = chordTarget ?? .front(nil)
    chordTarget = nil
    let rowID = environment.lastPasteable()?.id
    let copiesAtPress = copyPresses
    return Task {
      await paste(rowID: rowID, target: target, source: .chord, copiesAtPress: copiesAtPress)
    }
  }

  /// The menu item was chosen. `rowID` and `target` were sampled when the menu opened. SYNCHRONOUS
  /// on the menu's turn, like the chord's release, so the Copy count is taken at the choice, not
  /// when the task first runs (#3135). The returned task lets a caller (a test) wait for it.
  @discardableResult
  func pasteFromMenu(rowID: UUID?, target: NSRunningApplication?) -> Task<Void, Never> {
    let copiesAtPress = copyPresses
    return Task {
      await paste(rowID: rowID, target: .front(target), source: .menu, copiesAtPress: copiesAtPress)
    }
  }

  /// The Copy Last chord was pressed. The recording check and the row are taken now, on the press;
  /// the copy itself may wait for the clipboard (#3135), so it runs in the returned task.
  @discardableResult
  func copyFromChord() -> Task<Void, Never> {
    let recordingAtPress = environment.isDictationActive()
    let rowID = environment.lastPasteable()?.id
    copyPresses += 1
    pendingCopy?.cancel()
    let task = Task {
      finish(
        .copy, .chord, await copy(rowID: rowID, recordingAtPress: recordingAtPress), route: nil)
    }
    pendingCopy = task
    return task
  }

  // MARK: Copy

  private func copy(rowID: UUID?, recordingAtPress: Bool) async -> Outcome {
    guard !recordingAtPress else { return .recording }
    guard let rowID, environment.textForReuse(rowID) != nil else { return .noDictation }
    if let refusal = await waitForClipboard() { return refusal }
    // Every await is followed by the re-checks: the row is read again by id, never from the press.
    guard !environment.isDictationActive() else { return .recording }
    guard let text = environment.textForReuse(rowID) else { return .noDictation }
    var preWriteRefusal: Outcome?
    let result = await environment.manualCopy(text, {
      if Task.isCancelled {
        preWriteRefusal = .cancelled
        return false
      }
      if self.environment.isDictationActive() {
        preWriteRefusal = .recording
        return false
      }
      guard self.environment.textForReuse(rowID) == text else {
        preWriteRefusal = .noDictation
        return false
      }
      return true
    }, { _ in })
    if let preWriteRefusal { return preWriteRefusal }
    switch result {
    case .copied: return .copied
    case .clipboardBusy: return .clipboardBusy
    case .callerAborted: return .cancelled
    case .writeFailed: return .writeFailed
    // `manualCopy` produces neither; mapped rather than trapped so a future change surfaces as a
    // wrong-looking outcome in telemetry instead of a crash on the user's keypress.
    case .dispatched, .dispatchFailed: return .dispatchFailed
    }
  }

  // MARK: Paste

  private func paste(
    rowID: UUID?, target chordTarget: ChordTarget, source: Source, copiesAtPress: Int
  ) async {
    finish(
      .paste, source,
      await pasteOutcome(
        rowID: rowID, chordTarget: chordTarget, source: source, copiesAtPress: copiesAtPress),
      route: chordTarget.route)
  }

  private func pasteOutcome(
    rowID: UUID?, chordTarget: ChordTarget, source: Source, copiesAtPress: Int
  ) async -> Outcome {
    let target = chordTarget.application
    // Checked before anything is resolved: a recording in flight owns the clipboard's next write.
    guard !environment.isDictationActive() else { return .recording }
    // Before Accessibility: with nothing to paste, the truthful answer is that, not a permission.
    guard let rowID, environment.textForReuse(rowID) != nil else { return .noDictation }
    // The target before Accessibility, for the same reason: granting the permission cannot make a
    // quit app or our own window pasteable, so sending the user to Permissions would be untrue.
    guard let target, !environment.isTerminated(target) else { return .targetGone }
    guard !environment.isOwnApplication(target) else { return .ownWindow }
    guard environment.isAccessibilityTrusted() else { return refuseAccessibility(source) }

    // The user's fingers may still be on the chord's modifiers when its key comes up. Wait for them
    // to be OBSERVED up, not for a guessed interval.
    switch await DeadlinePoll.wait(
      within: Self.modifierReleaseDeadline, every: Self.pollInterval, now: environment.now,
      sleep: environment.sleep, { !self.environment.modifiersHeld() })
    {
    case .met: break
    case .expired: return .keysHeld
    case .cancelled: return .cancelled
    }

    // Before focus is moved: a paste pressed right after a dictation meets that dictation's cleanup
    // still holding the clipboard, and a write now would be refused (#3135).
    if let refusal = await waitForClipboard() { return refusal }

    // Re-checked BEFORE focus is moved: a recording may have started, the target quit or the row
    // been deleted while we waited, and activating an app for a paste that will not happen is a
    // visible side effect of its own.
    if let refusal = recheck(rowID: rowID, target: target, source: source) { return refusal }

    switch chordTarget {
    case .front:
      // Usually still in front (a chord pressed in place; a status-bar menu does not activate us).
      // When it is not, bring it back and wait for that to be observed.
      switch await frontConfirmation.bringToFront(target) {
      case .confirmed: break
      case .targetGone: return .targetGone
      case .focusLost: return .focusLost
      case .cancelled: return .cancelled
      }

      // And again after the activation wait, the last await before the write.
      if let refusal = recheck(rowID: rowID, target: target, source: source) { return refusal }
      guard frontConfirmation.isFrontmost(target) else { return .focusLost }
    case .focusOwner(let snapshot):
      // A keyboard owner is never activated: activating it would move the focus the paste is for.
      // Its confirmation is the last Accessibility query, saved before the common rechecks so a
      // read that failed because the owner quit or the permission went reports that, not focus_lost.
      let confirmation = environment.keyboardOwner()
      if let refusal = recheck(rowID: rowID, target: target, source: source) { return refusal }
      if Task.isCancelled { return .cancelled }
      // The same process AND the same focused field: a panel that moved its focus to another of its
      // fields, or closed, must not receive this paste, and nothing falls back to the front app.
      guard let confirmation,
        confirmation.application.processIdentifier == snapshot.application.processIdentifier,
        CFEqual(confirmation.element, snapshot.element)
      else { return .focusLost }
    }
    guard let text = environment.textForReuse(rowID) else { return .noDictation }
    // Read AGAIN immediately before the write: the activation wait above can take up to 500 ms, and
    // a Control or Command pressed during it would ride into the synthetic Cmd+V (final review,
    // #3106). No await separates this read from the write, so it is the state the paste meets.
    guard !environment.modifiersHeld() else { return .keysHeld }

    // No await between these and the write. A Copy pressed since this paste's press set the
    // clipboard the user now wants; and an older Copy still waiting must not wake afterwards and
    // replace the text this paste is about to put there.
    guard copyPresses == copiesAtPress else { return .cancelled }
    pendingCopy?.cancel()

    let overrideElement: AXUIElement? =
      if case .focusOwner(let snapshot) = chordTarget { snapshot.element } else { nil }
    let (deliveryPlan, focusSnapshot) = environment.resolveManualDelivery(target, overrideElement)

    let result: ClipboardCleanup.ManualClipboardResult
    var copiedNoticeReason: ClipboardFallbackReason = .standard
    var screenSharingInvalidation: Outcome?
    var preWriteRefusal: Outcome?
    var writtenChangeCount: Int?
    let checkBeforeWrite: @MainActor () -> Bool = { [self] in
      if case .nativePaste = deliveryPlan {
        switch chordTarget {
        case .front:
          if let snapshot = focusSnapshot,
            !self.environment.verifyNativeInRemoteFocus(target, snapshot)
          {
            preWriteRefusal = .focusLost
            return false
          }
        case .focusOwner(let ownerSnapshot):
          guard let confirmation = self.environment.keyboardOwner(),
            confirmation.application.processIdentifier == ownerSnapshot.application.processIdentifier,
            CFEqual(confirmation.element, ownerSnapshot.element)
          else {
            preWriteRefusal = .focusLost
            return false
          }
        }
      }
      if Task.isCancelled {
        preWriteRefusal = .cancelled
        return false
      }
      if let refusal = self.recheck(rowID: rowID, target: target, source: source) {
        preWriteRefusal = refusal
        return false
      }
      guard self.environment.textForReuse(rowID) == text else {
        preWriteRefusal = .noDictation
        return false
      }
      guard self.copyPresses == copiesAtPress else {
        preWriteRefusal = .cancelled
        return false
      }
      if case .nativePaste = deliveryPlan {
        guard !self.environment.modifiersHeld() else {
          preWriteRefusal = .keysHeld
          return false
        }
        if case .front = chordTarget, !frontConfirmation.isFrontmost(target) {
          preWriteRefusal = .focusLost
          return false
        }
      }
      return true
    }
    let recordWrite: @MainActor (ClipboardWriteReceipt) -> Void = { receipt in
      writtenChangeCount = receipt.changeCount
    }

    switch deliveryPlan {
    case .nativePaste:
      if let snapshot = focusSnapshot {
        switch chordTarget {
        case .front:
          guard environment.verifyNativeInRemoteFocus(target, snapshot) else { return .focusLost }
        case .focusOwner(let ownerSnapshot):
          guard let confirmation = environment.keyboardOwner(),
            confirmation.application.processIdentifier == ownerSnapshot.application.processIdentifier,
            CFEqual(confirmation.element, ownerSnapshot.element)
          else { return .focusLost }
        }
        if let refusal = recheck(rowID: rowID, target: target, source: source) { return refusal }
        guard environment.textForReuse(rowID) == text else { return .noDictation }
        guard copyPresses == copiesAtPress else { return .cancelled }
        guard !environment.modifiersHeld() else { return .keysHeld }
        if case .front = chordTarget {
          guard frontConfirmation.isFrontmost(target) else { return .focusLost }
        }
      }
      switch chordTarget {
      case .front:
        result = await environment.manualPaste(
          text, environment.restoreClipboard(), environment.markTransient(),
          checkBeforeWrite, recordWrite)
      case .focusOwner:
        result = await environment.manualPasteAtProcess(
          text, environment.restoreClipboard(), environment.markTransient(),
          target.processIdentifier, checkBeforeWrite, recordWrite)
      }
    case .remotePaste(let modifier):
      copiedNoticeReason = .remoteCopied
      result = await environment.manualPasteRemote(
        text, modifier, focusSnapshot, target, checkBeforeWrite, recordWrite)
    case .screenSharingPaste:
      let (ssResult, ssReason) = await environment.manualPasteScreenSharing(
        text, focusSnapshot, target, checkBeforeWrite, recordWrite
      ) { [self] in
        if Task.isCancelled {
          screenSharingInvalidation = .cancelled
          return .abortAndRestore
        }
        if let refusal = self.recheck(rowID: rowID, target: target, source: source) {
          screenSharingInvalidation = refusal
          return .abortAndRestore
        }
        guard self.environment.textForReuse(rowID) == text else {
          screenSharingInvalidation = .noDictation
          return .abortAndRestore
        }
        guard self.copyPresses == copiesAtPress else {
          screenSharingInvalidation = .cancelled
          return .abortAndRestore
        }
        guard !self.environment.modifiersHeld() else { return .keepCopied }
        return .proceed
      }
      result = ssResult
      copiedNoticeReason = ssReason
    case .copyOnly(let reason):
      copiedNoticeReason = reason
      result = await environment.manualCopy(text, checkBeforeWrite, recordWrite)
    }

    if let preWriteRefusal {
      return preWriteRefusal
    }
    if let invalidation = screenSharingInvalidation {
      return invalidation
    }

    switch result {
    case .dispatched: return .dispatched
    case .copied:
      if copiedNoticeReason != .suppressedByNewerWrite {
        environment.presentCopiedNotice(copiedNoticeReason, writtenChangeCount)
      }
      return .copied
    case .dispatchFailed: return .dispatchFailed
    case .clipboardBusy: return .clipboardBusy
    case .callerAborted: return .cancelled
    case .writeFailed: return .writeFailed
    }
  }

  /// Everything that can change during an await, in the order the first pass checks it.
  private func recheck(rowID: UUID, target: NSRunningApplication, source: Source) -> Outcome? {
    if environment.isDictationActive() { return .recording }
    if environment.textForReuse(rowID) == nil { return .noDictation }
    if environment.isTerminated(target) { return .targetGone }
    if !environment.isAccessibilityTrusted() { return refuseAccessibility(source) }
    return nil
  }

  /// Without Accessibility macOS drops the synthetic Cmd+V silently. From the menu the user is
  /// looking at us and can be sent to the fix; a chord has nowhere to show it. The same answer
  /// whether the permission was missing at the start or revoked during a wait.
  private func refuseAccessibility(_ source: Source) -> Outcome {
    if source == .menu { environment.openPermissions() }
    return .axDenied
  }

  /// Waits, bounded, for the clipboard to be released (#3135). Nil when it is free; the refusal
  /// otherwise. The write still claims the board itself, so a hold that returns after this wait is
  /// refused there exactly as before.
  private func waitForClipboard() async -> Outcome? {
    // Before the free-board return: a task cancelled before it began (a newer Copy pressed first)
    // must not write just because the board happens to be free; `DeadlinePoll` is not reached then.
    if Task.isCancelled { return .cancelled }
    guard environment.clipboardHeld() else { return nil }
    let started = environment.now()
    let result = await DeadlinePoll.wait(
      within: ClipboardCleanup.manualWriteWaitBound, every: Self.pollInterval,
      now: environment.now, sleep: environment.sleep, { !self.environment.clipboardHeld() })
    environment.clipboardWaited(environment.now() - started)
    switch result {
    case .met: return nil
    case .expired: return .clipboardBusy
    case .cancelled: return .cancelled
    }
  }

  /// The activation and confirmation steps History Paste shares (#4101), on this action's own
  /// effects.
  private var frontConfirmation: FrontApplicationConfirmation {
    FrontApplicationConfirmation(
      effects: .init(
        frontmost: environment.frontmost, isTerminated: environment.isTerminated,
        activate: environment.activate, sleep: environment.sleep, now: environment.now))
  }

  private func finish(_ action: Action, _ source: Source, _ outcome: Outcome, route: Route?) {
    environment.report(action, source, outcome, route)
  }
}

// MARK: - Production wiring

extension LastDictationAction {

  /// Whether `pid` shows at least one window (#3437). A launcher whose panel was closed can keep
  /// the system keyboard focus on a hidden element: measured with Raycast, after its panel was
  /// opened and closed with Escape it had zero windows and still read as the keyboard owner, so a
  /// paste aimed there landed nowhere while the front app received nothing. An owner with no
  /// window is therefore not a paste target, and the front app is. Bounded like the focus read; a
  /// failed read answers false (the front route, today's behaviour).
  static func showsAWindow(pid: pid_t) -> Bool {
    let application = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetMessagingTimeout(
      application, Float(PasteService.keyboardFocusReadCapSeconds))
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
        == .success,
      let windows = value as? [AXUIElement]
    else { return false }
    return !windows.isEmpty
  }

  /// The production environment. Every desktop effect is here, so nothing above reaches the real
  /// clipboard, keyboard or focus unless this is the environment it was given.
  static func live(
    transcripts: TranscriptCoordinator,
    liveRecordingState: LiveRecordingState,
    settings: SettingsManager,
    application: any ApplicationActivating,
    overlay: (any RetainedPasteNoticeHosting)? = nil,
    openPermissions: @escaping @MainActor () -> Void
  ) -> LastDictationAction {
    LastDictationAction(
      environment: Environment(
        lastPasteable: { [weak transcripts] in transcripts?.lastPasteableDictation() },
        textForReuse: { [weak transcripts] in transcripts?.lastDictationTextForReuse(id: $0) },
        isDictationActive: { [weak liveRecordingState] in
          liveRecordingState?.isDictationActive ?? true
        },
        isAccessibilityTrusted: { AXIsProcessTrusted() },
        frontmost: { NSWorkspace.shared.frontmostApplication },
        keyboardOwner: {
          guard
            case .focused(let element, let pid) = PasteService.readKeyboardFocus(
              cap: PasteService.keyboardFocusReadCapSeconds, admit: nil),
            let application = NSRunningApplication(processIdentifier: pid),
            PasteService.isEligibleFocusOwner(
              activationPolicy: application.activationPolicy,
              isTerminated: application.isTerminated),
            showsAWindow(pid: pid)
          else { return nil }
          return KeyboardOwnerSnapshot(application: application, element: element)
        },
        isTerminated: { $0.isTerminated },
        isOwnApplication: { $0.processIdentifier == ProcessInfo.processInfo.processIdentifier },
        // The AX route first, as Escape Recovery does: macOS 14+ refuses a background process the
        // foreground through `activate()`.
        activate: { app in
          application.forceActivate(processIdentifier: app.processIdentifier)
            || application.activate(app)
        },
        modifiersHeld: { PasteService.userModifiersHeld() },
        restoreClipboard: { [weak settings] in settings?.restoreClipboardAfterPaste ?? true },
        markTransient: { [weak settings] in settings?.keepDictationsOutOfClipboardHistory ?? false
        },
        clipboardHeld: { ClipboardCleanup.isBoardHeldForManualWrite(.general) },
        clipboardWaited: { waited in
          Task {
            await AppLogger.shared.log(
              "last dictation reuse: waited for the clipboard ms=\(waited.components.seconds * 1000 + waited.components.attoseconds / 1_000_000_000_000_000)",
              level: .info, category: "LastDictation")
          }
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
        manualPasteAtProcess: { text, restore, markTransient, pid, beforeWrite, onWrite in
          await ClipboardCleanup.manualPasteWithResult(
            text: text, restore: restore, markTransient: markTransient, on: .general,
            beforeWrite: beforeWrite, onWrite: onWrite,
            dispatch: { SyntheticCopyChord.postPasteResult(at: pid) })
        },
        resolveManualDelivery: { [weak settings] target, overrideElement in
          ManualPasteDeliveryPlan.resolveLive(
            for: target,
            focusedElement: overrideElement,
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
        manualPasteScreenSharing: { text, snapshot, target, beforeWrite, onWrite, evaluateCallerState in
          var finalReason: ClipboardFallbackReason = .remoteCopied
          let result = await ClipboardCleanup.manualPasteAsync(
            text: text, restore: false, markTransient: false, on: .general,
            beforeWrite: beforeWrite,
            beforeDispatch: { writtenChangeCount in
              guard await PasteService.bounceFocusForScreenSharing(targetApp: target) else {
                return evaluateCallerState() == .abortAndRestore ? .abortAndRestore : .keepCopied
              }
              let state = PasteService.screenSharingSharedClipboardState(
                pid: target.processIdentifier, bundleURL: target.bundleURL)
              guard state == .on else {
                finalReason =
                  state == .off ? .screenSharingClipboardOff : .screenSharingClipboardUnreadable
                return evaluateCallerState() == .abortAndRestore ? .abortAndRestore : .keepCopied
              }
              guard
                PasteService.focusedElementAndWindowMatch(
                  pid: target.processIdentifier,
                  expectedElement: snapshot?.element,
                  expectedWindow: snapshot?.window)
              else {
                return evaluateCallerState() == .abortAndRestore ? .abortAndRestore : .keepCopied
              }
              let callerGate = evaluateCallerState()
              guard callerGate == .proceed else { return callerGate }
              guard !target.isTerminated,
                NSWorkspace.shared.frontmostApplication?.processIdentifier
                  == target.processIdentifier,
                NSPasteboard.general.changeCount == writtenChangeCount,
                !PasteService.userModifiersHeld()
              else { return .keepCopied }
              return .proceed
            },
            onWrite: onWrite,
            dispatch: {
              PasteService.postPasteKeystrokeResult(
                keyCode: SyntheticCopyChord.commandVKeyCode(), modifier: .command)
            })
          return (result, finalReason)
        },
        presentCopiedNotice: { [weak overlay] reason, writtenChangeCount in
          guard let overlay else { return }
          let receipt = writtenChangeCount ?? NSPasteboard.general.changeCount
          overlay.present(
            .retainedClipboardFallback(
              takeID: "paste-last-\(receipt)", reason: reason,
              isStillWanted: { NSPasteboard.general.changeCount == receipt })) { _ in }
        },
        manualCopy: { text, beforeWrite, onWrite in
          await ClipboardCleanup.manualCopy(
            text: text, on: .general, beforeWrite: beforeWrite, onWrite: onWrite)
        },
        openPermissions: openPermissions,
        report: { action, source, outcome, route in
          TelemetryService.shared.lastDictationReused(
            action: action.rawValue, source: source.rawValue, outcome: outcome.rawValue)
          let routeField = route.map { " route=\($0.rawValue)" } ?? ""
          Task {
            await AppLogger.shared.log(
              "last dictation reuse: action=\(action.rawValue) source=\(source.rawValue) "
                + "outcome=\(outcome.rawValue)\(routeField)",
              level: .info, category: "LastDictation")
          }
        },
        sleep: { try? await Task.sleep(for: $0) },
        now: { ContinuousClock.now }))
  }
}
