import Foundation
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

@MainActor
@Suite("Paste telemetry payload")
struct PasteTelemetryPayloadTests {

  @Test("clipboard-only payload includes captured target diagnostics")
  func clipboardOnlyPayloadIncludesTargetDiagnostics() {
    let extra = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [],
      focus: .nonText,
      targetBundleID: "us.zoom.xos",
      accessibilityTrusted: true,
      targetDiagnostics: PasteElementDiagnostics(
        role: "AXGroup",
        subrole: "AXUnknown",
        roleSource: "captured_target",
        subroleStatus: "present"
      ),
      tierFailures: [:]
    )

    #expect(extra["paste.tiers_attempted"] as? [String] == [])
    #expect(extra["paste.focus_classification"] as? String == "non_text")
    #expect(extra["paste.target_bundle_id"] as? String == "us.zoom.xos")
    #expect(extra["paste.outcome"] as? String == "clipboard_only")
    #expect(extra["paste.accessibility_trusted"] as? Bool == true)
    #expect(extra["paste.target_element_role"] as? String == "AXGroup")
    #expect(extra["paste.target_element_subrole"] as? String == "AXUnknown")
    #expect(extra["paste.target_element_role_source"] as? String == "captured_target")
    #expect(extra["paste.target_element_subrole_status"] as? String == "present")
    assertNoContentLikeKeys(extra)
  }

  @Test("clipboard-only payload records missing target without changing fallback shape")
  func clipboardOnlyPayloadRecordsMissingTarget() {
    let extra = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: ["cgevent"],
      focus: .missing,
      targetBundleID: nil,
      accessibilityTrusted: true,
      targetDiagnostics: .missing,
      tierFailures: ["activation": "timeout_ms=1000"]
    )

    #expect(extra["paste.focus_classification"] as? String == "missing")
    #expect(extra["paste.target_bundle_id"] is NSNull)
    #expect(extra["paste.accessibility_trusted"] as? Bool == true)
    #expect(extra["paste.target_element_role"] is NSNull)
    #expect(extra["paste.target_element_subrole"] is NSNull)
    #expect(extra["paste.target_element_role_source"] as? String == "missing")
    #expect(extra["paste.target_element_subrole_status"] as? String == "missing")
    #expect((extra["paste.tier_failures"] as? [String: String])?["activation"] == "timeout_ms=1000")
  }

  @Test("AX-denied path is distinguishable from trusted non-text fallback")
  func axDeniedPathIsDistinguishable() {
    let extra = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [],
      focus: .nonText,
      targetBundleID: "com.example.target",
      accessibilityTrusted: false,
      targetDiagnostics: .unavailable,
      tierFailures: [:]
    )

    #expect(extra["paste.focus_classification"] as? String == "non_text")
    #expect(extra["paste.accessibility_trusted"] as? Bool == false)
    #expect(extra["paste.target_element_role_source"] as? String == "unavailable")
    #expect(extra["paste.target_element_subrole_status"] as? String == "unavailable")
  }

  @Test(
    "An ordinary app's skipped subrole reports not_read, never missing (#5312)",
    .tags(.observabilityContract))
  func ordinaryAppSkippedSubroleReportsNotRead() {
    let extra = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: ["cgevent"], focus: .textField, targetBundleID: "com.apple.TextEdit",
      accessibilityTrusted: true,
      targetDiagnostics: PasteElementDiagnostics(
        role: "AXTextArea", subrole: nil, roleSource: "captured_target",
        subroleStatus: "not_read", subroleRead: .unreadable),
      tierFailures: [:])

    #expect(extra["paste.target_element_role"] as? String == "AXTextArea")
    #expect(extra["paste.target_element_subrole"] is NSNull)
    #expect(extra["paste.target_element_role_source"] as? String == "captured_target")
    #expect(extra["paste.target_element_subrole_status"] as? String == "not_read")
  }

  @Test("AX role diagnostics are capped and scrubbed before telemetry")
  func axRoleDiagnosticsAreCappedAndScrubbed() {
    let longRole = "AX" + String(repeating: "VeryLongRole", count: 20)
    let extra = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [],
      focus: .nonText,
      targetBundleID: "com.example.target",
      accessibilityTrusted: true,
      targetDiagnostics: PasteElementDiagnostics(
        role: longRole,
        subrole: " AXSubrole With Spaces 🚨 ",
        roleSource: "captured_target",
        subroleStatus: "present"
      ),
      tierFailures: [:]
    )

    let role = extra["paste.target_element_role"] as? String
    let subrole = extra["paste.target_element_subrole"] as? String

    #expect(role?.count == 128)
    #expect(subrole == "AXSubrole_With_Spaces__")
    #expect(extra["paste.target_element_subrole_status"] as? String == "present")
    assertNoContentLikeKeys(extra)
  }

  @Test("#729: focus_class present only when the menu probe ran")
  func focusClassPresentOnlyWhenProbed() {
    // No probe (default nil) -> key absent.
    let noProbe = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [],
      focus: .nonText,
      targetBundleID: "com.microsoft.Word",
      accessibilityTrusted: true,
      targetDiagnostics: .missing,
      tierFailures: [:]
    )
    #expect(noProbe["paste.focus_class"] == nil)

    // Scenario A: probe ran, no paste target.
    let noTarget = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [],
      focus: .nonText,
      targetBundleID: "com.microsoft.Word",
      accessibilityTrusted: true,
      targetDiagnostics: .missing,
      tierFailures: [:],
      focusClass: "no_paste_target"
    )
    #expect(noTarget["paste.focus_class"] as? String == "no_paste_target")
    assertNoContentLikeKeys(noTarget)
  }

  /// One decision-boundary table replaces nine per-case tests (#1332). Not a
  /// generated cross-product — four arguments do not enumerate — so it is
  /// boundary rows, each ACCEPTED one paired with a near-identical REJECTED one
  /// so a predicate that stopped classifying anything cannot look clean.
  ///
  /// Rows 2 and 11 pin combinations that are NOT reachable today (appending
  /// `menu_paste` requires an enabled item, and a CGEvent failure becomes
  /// `.cgEventCreationFailed` and bypasses this predicate). They are kept as
  /// defence in depth and are deliberately NOT counted as evidence that the
  /// guard binds reachable behaviour — rows 12 and 13 do that.
  ///
  /// What the retired tests protected, and where each now lives:
  /// absent menu probe -> row 3 · confirmed-no-target downgrades -> row 1 ·
  /// failed role identification -> row 3 (roleSource is no longer an input) ·
  /// missing target -> row 8 · text-field focus -> row 9 ·
  /// unreadable menu probe -> row 5 · unrecognised focusClass -> row 7 ·
  /// unrecognised roleSource -> removed by the predicate signature, so it is a
  /// compile error rather than a row · real paste target keeps alerting ->
  /// rows 4 AND 12, because the real press-failure path always carries the
  /// `menu_paste` tier that row 4 alone omits.
  /// #1332 whole-diff review: the code comment claims these are OMITTED when
  /// nil. A sentinel string would be indistinguishable from a real value in
  /// every query built on this, so the claim needs a test rather than a comment.
  @Test("the #1332 diagnostic keys are absent when nil and present when supplied")
  func diagnosticKeysOmitWhenNil() {
    let absent = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [], focus: .nonText, targetBundleID: "com.apple.finder",
      accessibilityTrusted: true, targetDiagnostics: .unavailable, tierFailures: [:])
    #expect(absent["paste.ax_decline_reason"] == nil)
    #expect(absent["paste.ax_settability"] == nil)

    let present = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      axDeclineReason: "selected_text_not_settable",
      axSettability: "value_settable__selected_text_not_settable",
      tiersAttempted: [], focus: .nonText, targetBundleID: "com.apple.finder",
      accessibilityTrusted: true, targetDiagnostics: .unavailable, tierFailures: [:])
    #expect(present["paste.ax_decline_reason"] as? String == "selected_text_not_settable")
    #expect(
      present["paste.ax_settability"] as? String
        == "value_settable__selected_text_not_settable")
  }

  @Test("paste.origin is absent for dictation and names an Undo restore (#3437)")
  func originKeyOnlyForUndo() {
    let dictation = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [], focus: .nonText, targetBundleID: "com.apple.finder",
      accessibilityTrusted: true, targetDiagnostics: .unavailable, tierFailures: [:])
    #expect(dictation["paste.origin"] == nil)
    let undo = PasteCascadeExecutor.clipboardOnlyTelemetryExtra(
      tiersAttempted: [], focus: .nonText, targetBundleID: "com.apple.finder",
      accessibilityTrusted: true, targetDiagnostics: .unavailable, tierFailures: [:],
      origin: .escapeRecoveryUndo)
    #expect(undo["paste.origin"] as? String == "escape_recovery_undo")
    #expect(Set(undo.keys).subtracting(dictation.keys) == ["paste.origin"])
  }

  @Test("expected-refusal predicate fails closed across documented decision boundaries")
  func expectedRefusalMatrix() {
    let cases: [([String], PasteFocusClassification, String?, String?, Bool)] = [
      ([], .nonText, "no_paste_target", "com.apple.finder", true),
      (["menu_paste"], .nonText, "no_paste_target", "com.apple.finder", false),
      ([], .nonText, nil, "com.apple.finder", false),
      ([], .nonText, "non_text_with_paste_target", "com.apple.finder", false),
      ([], .nonText, "non_text_menu_unreadable", "com.apple.finder", false),
      ([], .nonText, "non_text_menu_depth_limit", "com.apple.finder", false),
      ([], .nonText, "some_future_label", "com.apple.finder", false),
      ([], .missing, "no_paste_target", "com.apple.finder", false),
      ([], .textField, "no_paste_target", "com.apple.finder", false),
      ([], .missing, nil, "com.apple.loginwindow", true),
      (["cgevent"], .missing, nil, "com.apple.loginwindow", false),
      // Reachable states the first eleven rows missed (Codex chunk-1b review).
      // A menu press that FAILED still carries its tier and an enabled-target
      // label, which is the real shape of the retired real-paste-target test.
      (["menu_paste"], .nonText, "non_text_with_paste_target", "com.apple.finder", false),
      // An attempted paste on the LOCK SCREEN: binds the empty-tiers guard's
      // precedence over the lock-screen acceptance, which nothing else pins.
      (["applescript"], .missing, nil, "com.apple.loginwindow", false),
    ]
    for (tiers, focus, focusClass, bundle, expected) in cases {
      #expect(
        PasteCascadeExecutor.isExpectedNonTextRefusal(
          tiersAttempted: tiers,
          focus: focus,
          focusClass: focusClass,
          targetBundleID: bundle
        ) == expected,
        "tiers=\(tiers) focus=\(focus) focusClass=\(focusClass ?? "nil") bundle=\(bundle ?? "nil")"
      )
    }
  }

  @Test("menu probe outcomes map to stable focus-class labels")
  func menuProbeOutcomesMapToStableLabels() {
    #expect(
      PasteCascadeExecutor.MenuPasteProbe.targetEnabled.focusClassLabel
        == "non_text_with_paste_target")
    #expect(PasteCascadeExecutor.MenuPasteProbe.noTarget.focusClassLabel == "no_paste_target")
    #expect(
      PasteCascadeExecutor.MenuPasteProbe.unreadable.focusClassLabel
        == "non_text_menu_unreadable")
    #expect(
      PasteCascadeExecutor.MenuPasteProbe.depthLimited.focusClassLabel
        == "non_text_menu_depth_limit")
  }

  @Test("#5331: the paste.outcome payload names the key route's reason and the chord clear")
  func keyRouteFieldsOnThePayload() {
    #expect(PasteCascadeExecutor.keyRouteTelemetry(failure: nil, chordClear: nil).isEmpty)
    let held = PasteCascadeExecutor.keyRouteTelemetry(
      failure: .modifiersHeld, chordClear: .unconfirmed([.control]))
    #expect(held["paste.cgevent_failure"] as? String == "modifiers_held")
    #expect(held["paste.modifier_clear"] as? String == "unconfirmed")
    #expect(held.count == 2)
  }

  @Test("#5331: the key route's reasons are the ten approved labels")
  func keyRouteReasonsAreClosed() {
    #expect(
      Set(PasteCGEventFailureReason.allCases.map(\.rawValue)) == [
        "modifiers_held", "pre_post_aborted", "pre_post_aborted_newer_clipboard",
        "creation_failed", "key_unavailable", "clipboard_write_failed",
        "target_window_not_confirmed", "focus_lost", "clipboard_changed_during_capture",
        "capture_cancelled",
      ])
    #expect(
      PasteCGEventFailureReason(suppression: "clipboard_changed_during_capture")
        == .clipboardChangedDuringCapture)
    #expect(PasteCGEventFailureReason(suppression: "capture_cancelled") == .captureCancelled)
    #expect(PasteCGEventFailureReason(suppression: "target_window_not_confirmed(x)") == nil)
  }

  @MainActor @Test("#5331: a held modifier stops the process-targeted paste before it posts")
  func processTargetedPasteReportsAHeldModifier() {
    #expect(
      SyntheticCopyChord.postPasteFailure(at: getpid(), modifiersHeld: { true }) == .modifiersHeld)
  }

  private func assertNoContentLikeKeys(_ extra: [String: Any]) {
    for key in extra.keys {
      let lower = key.lowercased()
      #expect(!lower.contains("text"))
      #expect(!lower.contains("transcript"))
      #expect(!lower.contains("content"))
      #expect(!lower.contains("prompt"))
      #expect(!lower.contains("output"))
    }
  }
}
