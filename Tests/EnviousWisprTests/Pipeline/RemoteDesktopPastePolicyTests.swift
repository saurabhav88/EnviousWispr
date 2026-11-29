import AppKit
import ApplicationServices
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// Product outcomes for #1070 (folded #3279, #4792): Screen Sharing clipboard probe parsing,
/// raw AX subrole classification, shared manual delivery decisions, synchronous/async manual
/// clipboard refusal cleanup, telemetry suppression, and Screen Sharing fallback notices.
@MainActor
@Suite(
  "Remote desktop paste policies and guards (#1070)", .tags(.productOutcome),
  .clipboardCleanupExclusive)
struct RemoteDesktopPastePolicyTests {

  @Test("Raw AX subrole read separates confirmed absence from malformed or failed reads")
  func subroleReadDistinguishesAbsenceFromErrors() {
    #expect(
      PasteElementDiagnostics.classifySubroleRead(error: .noValue, value: nil) == .confirmedAbsent)
    #expect(
      PasteElementDiagnostics.classifySubroleRead(error: .attributeUnsupported, value: nil)
        == .confirmedAbsent)
    #expect(
      PasteElementDiagnostics.classifySubroleRead(
        error: .success, value: "AXStandardWindow" as CFString) == .present("AXStandardWindow"))
    #expect(
      PasteElementDiagnostics.classifySubroleRead(error: .success, value: "   " as CFString)
        == .unreadable)
    #expect(
      PasteElementDiagnostics.classifySubroleRead(error: .success, value: NSNumber(value: 1))
        == .unreadable)
    #expect(
      PasteElementDiagnostics.classifySubroleRead(error: .cannotComplete, value: nil)
        == .unreadable)
  }

  @Test("Screen Sharing Shared Clipboard mark parser distinguishes ON, OFF, and unreadable")
  func screenSharingMarkParsing() {
    #expect(
      PasteService.screenSharingClipboardState(markCharRead: .success, markChar: "✓", itemFound: true)
        == .on)
    #expect(
      PasteService.screenSharingClipboardState(markCharRead: .noValue, markChar: nil, itemFound: true)
        == .off)
    #expect(
      PasteService.screenSharingClipboardState(markCharRead: .success, markChar: "", itemFound: true)
        == .off)
    #expect(
      PasteService.screenSharingClipboardState(
        markCharRead: .cannotComplete, markChar: nil, itemFound: true) == .unreadable)
    #expect(
      PasteService.screenSharingClipboardState(
        markCharRead: .success, markChar: "✓", itemFound: false) == .unreadable)
  }

  @Test("MainMenu.loctable title loader collects every locale and drops literal key misses")
  func screenSharingLoctableParsing() throws {
    let plist: [String: Any] = [
      "en": ["100521.title": "Use Shared Clipboard"],
      "de": ["100521.title": "Geteilte Zwischenablage verwenden"],
      "fr": ["100521.title": "Utiliser le presse-papiers partagé"],
      "bad": ["100521.title": "100521.title"],
      "empty": ["100521.title": "   "],
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    let titles = PasteService.sharedClipboardTitles(fromLoctableData: data)
    #expect(titles.contains("Use Shared Clipboard"))
    #expect(titles.contains("Geteilte Zwischenablage verwenden"))
    #expect(titles.contains("Utiliser le presse-papiers partagé"))
    #expect(!titles.contains("100521.title"))
    #expect(!titles.contains(""))
  }

  @Test("Shared manual delivery plan covers native, native-in-remote, confirmed remote, Screen Sharing, and off (#4792)")
  func manualDeliveryPlanMatrix() {
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.apple.TextEdit", elementPresent: true, roleIsTextField: true,
        focusRole: "AXTextArea", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .unreadable, restoreClipboard: true, markTransient: true,
        remoteDesktopPasteMode: .off, screenSharingSharedClipboard: .unreadable)
        == .nativePaste(restoreClipboard: true, markTransient: true))

    // Native text field inside UTM keeps native Cmd+V + user's restore setting
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.utmapp.UTM", elementPresent: true, roleIsTextField: true,
        focusRole: "AXTextField", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .value("home"), restoreClipboard: true, markTransient: false,
        remoteDesktopPasteMode: .controlV, screenSharingSharedClipboard: .unreadable)
        == .nativePaste(restoreClipboard: true, markTransient: false))

    // Third-party remote client stays copy-only with shortcut-neutral reason when mode is .off
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.microsoft.rdc.macos", elementPresent: true, roleIsTextField: false,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        focusSubroleRead: .present("AXStandardWindow"), capturedWindowIdentifier: .unreadable,
        restoreClipboard: true, markTransient: true, remoteDesktopPasteMode: .off,
        screenSharingSharedClipboard: .unreadable) == .copyOnly(reason: .remoteCopied))

    // Confirmed UTM VM canvas uses Ctrl+V when opted in
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.utmapp.UTM", elementPresent: true, roleIsTextField: false,
        focusRole: "AXGroup", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .value("_NS:11"), restoreClipboard: true, markTransient: true,
        remoteDesktopPasteMode: .controlV, screenSharingSharedClipboard: .unreadable)
        == .remotePaste(modifier: .control))

    // Screen Sharing ON -> screenSharingPaste; OFF/unreadable -> copyOnly with specific reason
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.apple.ScreenSharing", elementPresent: true, roleIsTextField: false,
        focusRole: "AXSharedScreen", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .unreadable, restoreClipboard: true, markTransient: true,
        remoteDesktopPasteMode: .off, screenSharingSharedClipboard: .on) == .screenSharingPaste)
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.apple.ScreenSharing", elementPresent: true, roleIsTextField: false,
        focusRole: "AXSharedScreen", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .unreadable, restoreClipboard: true, markTransient: true,
        remoteDesktopPasteMode: .off, screenSharingSharedClipboard: .off)
        == .copyOnly(reason: .screenSharingClipboardOff))
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.apple.ScreenSharing", elementPresent: true, roleIsTextField: false,
        focusRole: "AXSharedScreen", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .unreadable, restoreClipboard: true, markTransient: true,
        remoteDesktopPasteMode: .off, screenSharingSharedClipboard: .unreadable)
        == .copyOnly(reason: .screenSharingClipboardUnreadable))
  }

  @Test("Manual paste pre-post refusal rewrites temporary write to kept and returns .copied (#1070)")
  func manualPasteRefusalReturnsCopiedAndUnmarksTransient() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("prior", forType: .string)

    let result = ClipboardCleanup.manualPasteWithResult(
      text: "dictated text", restore: true, markTransient: true, on: board,
      beforeDispatch: { false },
      dispatch: { Issue.record("dispatch must not run after beforeDispatch refused"); return .posted })
    #expect(result == .copied)
    #expect(board.string(forType: .string) == "dictated text")
    let hasTransient =
      board.pasteboardItems?.contains { $0.types.contains(PasteService.transientMarkerType) }
      ?? false
    #expect(!hasTransient)

    // Held modifiers also return .copied (not .dispatchFailed)
    let heldResult = ClipboardCleanup.manualPasteWithResult(
      text: "held text", restore: false, markTransient: false, on: board,
      dispatch: { .modifiersHeld })
    #expect(heldResult == .copied)
    #expect(board.string(forType: .string) == "held text")
  }

  @Test("Async manual paste registers board hold, aborts on newer copy, and restores on caller invalidation (#1070)")
  func manualPasteAsyncRespectsNewerClipboardWrite() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("prior", forType: .string)

    var heldDuringAwait = false
    let result = await ClipboardCleanup.manualPasteAsync(
      text: "remote dictation", restore: false, markTransient: false, on: board,
      beforeDispatch: { _ in
        heldDuringAwait = ClipboardCleanup.isBoardHeldForManualWrite(board)
        board.clearContents()
        board.setString("user copied newer text", forType: .string)
        return .proceed
      },
      dispatch: { Issue.record("dispatch must not run when clipboard changed"); return .posted })
    #expect(heldDuringAwait)
    #expect(!ClipboardCleanup.isBoardHeldForManualWrite(board))
    #expect(result == .clipboardBusy)
    #expect(board.string(forType: .string) == "user copied newer text")

    // Caller invalidation during await restores prior clipboard cleanly under change-count guard.
    board.clearContents()
    board.setString("prior before bounce", forType: .string)
    let invalidated = await ClipboardCleanup.manualPasteAsync(
      text: "deleted row", restore: false, markTransient: false, on: board,
      beforeDispatch: { _ in .abortAndRestore },
      dispatch: { Issue.record("dispatch must not run on invalidation"); return .posted })
    #expect(invalidated == .clipboardBusy)
    #expect(board.string(forType: .string) == "prior before bounce")
  }

  @Test("Confirmed remote canvas pastes with Command-V when the user chose commandV (#4792)")
  func manualDeliveryPlanCommandVModifier() {
    // UTM VM canvas and a third-party client window, both opted in with Command-V: the modifier
    // follows the chosen mode, never a hardcoded Control.
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.utmapp.UTM", elementPresent: true, roleIsTextField: false,
        focusRole: "AXGroup", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        capturedWindowIdentifier: .value("_NS:11"), restoreClipboard: true, markTransient: true,
        remoteDesktopPasteMode: .commandV, screenSharingSharedClipboard: .unreadable)
        == .remotePaste(modifier: .command))
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.microsoft.rdc.macos", elementPresent: true, roleIsTextField: false,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        focusSubroleRead: .present("AXStandardWindow"), capturedWindowIdentifier: .unreadable,
        restoreClipboard: true, markTransient: true, remoteDesktopPasteMode: .commandV,
        screenSharingSharedClipboard: .unreadable) == .remotePaste(modifier: .command))
    #expect(
      ManualPasteDeliveryPlan.resolve(
        targetBundleID: "com.microsoft.rdc.macos", elementPresent: true, roleIsTextField: false,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        focusSubroleRead: .present("AXStandardWindow"), capturedWindowIdentifier: .unreadable,
        restoreClipboard: true, markTransient: true, remoteDesktopPasteMode: .controlV,
        screenSharingSharedClipboard: .unreadable) == .remotePaste(modifier: .control))
  }

  @Test("Refused manual paste never overwrites a newer user copy, kept or temporary write (#1070)")
  func manualPasteRefusalPreservesNewerCopy() {
    for (restore, markTransient) in [(true, true), (false, false)] {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      board.clearContents()
      board.setString("prior", forType: .string)

      let result = ClipboardCleanup.manualPasteWithResult(
        text: "dictated text", restore: restore, markTransient: markTransient, on: board,
        beforeDispatch: {
          board.clearContents()
          board.setString("user copied newer text", forType: .string)
          return false
        },
        dispatch: { Issue.record("dispatch must not run after beforeDispatch refused"); return .posted })
      #expect(result == .clipboardBusy, "restore=\(restore) markTransient=\(markTransient)")
      #expect(
        board.string(forType: .string) == "user copied newer text",
        "restore=\(restore) markTransient=\(markTransient)")
    }
  }

  @Test("Async manual paste invalidated after a newer user copy leaves that copy untouched (#1070)")
  func manualPasteAsyncInvalidationPreservesNewerCopy() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("prior", forType: .string)

    let result = await ClipboardCleanup.manualPasteAsync(
      text: "deleted row", restore: false, markTransient: false, on: board,
      beforeDispatch: { _ in
        board.clearContents()
        board.setString("user copied newer text", forType: .string)
        return .abortAndRestore
      },
      dispatch: { Issue.record("dispatch must not run on invalidation"); return .posted })
    #expect(result == .clipboardBusy)
    #expect(board.string(forType: .string) == "user copied newer text")
  }

  @Test("Remote copy-only refusal is suppressed in Sentry paste-failure telemetry (#1070)")
  func remoteCopyOnlySuppressedFromSentryErrors() {
    #expect(
      PasteCascadeExecutor.isExpectedNonTextRefusal(
        tiersAttempted: [], focus: .nonText, focusClass: nil,
        targetBundleID: "com.apple.ScreenSharing"))
    #expect(
      PasteCascadeExecutor.isExpectedNonTextRefusal(
        tiersAttempted: [], focus: .nonText, focusClass: nil, targetBundleID: "com.utmapp.UTM"))
    #expect(
      !PasteCascadeExecutor.isExpectedNonTextRefusal(
        tiersAttempted: ["cgevent"], focus: .remoteSession, focusClass: nil,
        targetBundleID: "com.utmapp.UTM"))
  }

  @Test("Completion planner routes Screen Sharing notices and suppresses Copied when a newer copy won (#1070)")
  func completionPlannerRoutesFallbackReasons() {
    func intent(for reason: ClipboardFallbackReason) -> OverlayIntent? {
      let plan = PipelineStateChangePlanner.plan(
        to: PipelineState.complete, pipelineOverlayIntent: .hidden,
        isClipboardFallback: true, clipboardFallbackReason: reason,
        isAccessibilityToast: false, lastPolishNotice: nil,
        hasCurrentTranscript: true, historySaved: true, historySaveReason: nil)
      for effect in plan.effects {
        if case .showOverlay(let overlay) = effect { return overlay }
      }
      return nil
    }
    #expect(intent(for: .standard) == .clipboardFallback)
    #expect(intent(for: .remoteCopied) == .remoteClipboardFallback)
    #expect(
      intent(for: .screenSharingClipboardOff) == .screenSharingClipboardNotice(verifiedOff: true))
    #expect(
      intent(for: .screenSharingClipboardUnreadable)
        == .screenSharingClipboardNotice(verifiedOff: false))
    #expect(intent(for: .suppressedByNewerWrite) == .hidden)
  }

  @Test("Remote destination match requires both a captured element and a captured window (#1070)")
  func remoteMatchRequiresCapturedWindow() {
    #expect(
      !PasteService.focusedElementAndWindowMatch(
        pid: ProcessInfo.processInfo.processIdentifier,
        expectedElement: AXUIElementCreateSystemWide(),
        expectedWindow: nil))
  }

  @Test("Screen Sharing and remote copied pills render expected copy (#1070)")
  func screenSharingNoticeIsMultilineNotification() throws {
    let entry = PillCatalog.entry(
      for: .screenSharingClipboardNotice(verifiedOff: true), id: PresentationID())
    let def = try #require(entry.definition)
    guard case .notice(let notice) = def.content else {
      Issue.record("expected notice content")
      return
    }
    #expect(notice.kind == .notification)
    #expect(notice.isMultiline)
    #expect(notice.severity == .advisory)
    #expect(notice.text == DictationNarrator.screenSharingClipboardOffText)

    let remoteEntry = PillCatalog.entry(for: .remoteClipboardFallback, id: PresentationID())
    let remoteDef = try #require(remoteEntry.definition)
    guard case .notice(let remoteNotice) = remoteDef.content else {
      Issue.record("expected notice content")
      return
    }
    #expect(remoteNotice.text == DictationNarrator.remoteCopiedText)
  }

  @Test("Screen Sharing focus bounce always returns focus on timeout, AX overrun, and cancel, never stealing from a third app (#1070)")
  func screenSharingBounceReturnsFocusOnAllOwnedExits() async {
    let targetPID: pid_t = 100
    let ownPID: pid_t = 200
    let thirdAppPID: pid_t = 300

    // 1. EnviousWispr becomes frontmost during the final 5 ms sleep and wakes past the deadline:
    //    must return false AND hand focus back to Screen Sharing.
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var handbackYields = 0
      var handbackAX = 0
      var handbackAppKit = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 10, settleMs: 2,
        now: { clock },
        sleep: { _ in
          clock = clock.advanced(by: .milliseconds(20))
          frontmost = ownPID
        },
        frontmostPID: { frontmost },
        isTargetTerminated: { false },
        activateSelfAX: { _ in },
        activateSelfAppKit: {},
        yieldToTarget: { handbackYields += 1 },
        activateTargetAX: { _ in handbackAX += 1 },
        activateTargetAppKit: { handbackAppKit += 1 })
      #expect(!ok)
      #expect(handbackYields == 1)
      #expect(handbackAX == 1)
      #expect(handbackAppKit == 1)
    }

    // 2a. Initial AX activation consumes the full budget while Screen Sharing stays frontmost:
    //     proves the budget guard alone skips `activateSelfAppKit` even when target still owns focus.
    do {
      var clock = ContinuousClock.now
      let frontmost: pid_t? = targetPID
      var appKitSelfCalls = 0
      var handbackYields = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 10, settleMs: 2,
        now: { clock },
        sleep: { _ in Issue.record("sleep must not run once deadline elapsed") },
        frontmostPID: { frontmost },
        isTargetTerminated: { false },
        activateSelfAX: { _ in
          clock = clock.advanced(by: .milliseconds(15))
        },
        activateSelfAppKit: { appKitSelfCalls += 1 },
        yieldToTarget: { handbackYields += 1 },
        activateTargetAX: { _ in },
        activateTargetAppKit: {})
      #expect(!ok)
      #expect(appKitSelfCalls == 0)
      #expect(handbackYields == 0)
    }

    // 2b. Initial AX activation consumes the full budget AND makes EnviousWispr frontmost:
    //     must return false AND hand focus back via `defer`.
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var appKitSelfCalls = 0
      var handbackYields = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 10, settleMs: 2,
        now: { clock },
        sleep: { _ in Issue.record("sleep must not run once deadline elapsed") },
        frontmostPID: { frontmost },
        isTargetTerminated: { false },
        activateSelfAX: { _ in
          clock = clock.advanced(by: .milliseconds(15))
          frontmost = ownPID
        },
        activateSelfAppKit: { appKitSelfCalls += 1 },
        yieldToTarget: { handbackYields += 1 },
        activateTargetAX: { _ in },
        activateTargetAppKit: {})
      #expect(!ok)
      #expect(appKitSelfCalls == 0)
      #expect(handbackYields == 1)
    }

    // 3. Real Task cancellation during Step 1 while fake sleep returns normally still hands focus
    //    back when EnviousWispr owns activation.
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var handbackYields = 0
      var cancelBox: (@MainActor () -> Void)?
      let child = Task { @MainActor in
        await PasteService.bounceFocusForScreenSharing(
          targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 50, settleMs: 2,
          now: { clock },
          sleep: { _ in
            clock = clock.advanced(by: .milliseconds(5))
            frontmost = ownPID
            cancelBox?()
          },
          frontmostPID: { frontmost },
          isTargetTerminated: { false },
          activateSelfAX: { _ in },
          activateSelfAppKit: {},
          yieldToTarget: { handbackYields += 1 },
          activateTargetAX: { _ in },
          activateTargetAppKit: {})
      }
      cancelBox = { child.cancel() }
      let ok = await child.value
      #expect(!ok)
      #expect(handbackYields == 1)
    }

    // 4. Control: third app takes focus -> must return false and NEVER hand back / steal focus.
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var handbackYields = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 10, settleMs: 2,
        now: { clock },
        sleep: { _ in
          clock = clock.advanced(by: .milliseconds(20))
          frontmost = thirdAppPID
        },
        frontmostPID: { frontmost },
        isTargetTerminated: { false },
        activateSelfAX: { _ in },
        activateSelfAppKit: {},
        yieldToTarget: { handbackYields += 1 },
        activateTargetAX: { _ in },
        activateTargetAppKit: {})
      #expect(!ok)
      #expect(handbackYields == 0)
    }

    // 5. Control: target terminates -> must return false and NEVER hand back.
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var terminated = false
      var handbackYields = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 10, settleMs: 2,
        now: { clock },
        sleep: { _ in
          clock = clock.advanced(by: .milliseconds(5))
          frontmost = ownPID
          terminated = true
        },
        frontmostPID: { frontmost },
        isTargetTerminated: { terminated },
        activateSelfAX: { _ in },
        activateSelfAppKit: {},
        yieldToTarget: { handbackYields += 1 },
        activateTargetAX: { _ in },
        activateTargetAppKit: {})
      #expect(!ok)
      #expect(handbackYields == 0)
    }

    // 6. Deferred retry when Step 2 handback leaves EnviousWispr frontmost through Step 3 timeout:
    //    must return false AND trigger the deferred handback retry (`handbackYields == 2`).
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var handbackYields = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 20, settleMs: 5,
        now: { clock },
        sleep: { duration in
          clock = clock.advanced(by: duration)
        },
        frontmostPID: { frontmost },
        isTargetTerminated: { false },
        activateSelfAX: { _ in frontmost = ownPID },
        activateSelfAppKit: {},
        yieldToTarget: { handbackYields += 1 },
        activateTargetAX: { _ in },
        activateTargetAppKit: {})
      #expect(!ok)
      #expect(handbackYields == 2)
    }

    // 7. Happy path: activates self, yields once back to Screen Sharing, settles within budget.
    do {
      var clock = ContinuousClock.now
      var frontmost: pid_t? = targetPID
      var handbackYields = 0
      let ok = await PasteService.bounceFocusForScreenSharing(
        targetPID: targetPID, ownPID: ownPID, totalBudgetMs: 100, settleMs: 20,
        now: { clock },
        sleep: { duration in
          clock = clock.advanced(by: duration)
        },
        frontmostPID: { frontmost },
        isTargetTerminated: { false },
        activateSelfAX: { _ in frontmost = ownPID },
        activateSelfAppKit: {},
        yieldToTarget: {
          handbackYields += 1
          frontmost = targetPID
        },
        activateTargetAX: { _ in },
        activateTargetAppKit: {})
      #expect(ok)
      #expect(handbackYields == 1)
    }
  }
}
