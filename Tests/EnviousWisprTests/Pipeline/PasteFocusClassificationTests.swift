import EnviousWisprCore
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

@Suite("PasteFocusClassification")
struct PasteFocusClassificationTests {

  @Test("Text field role with element present -> .textField")
  func textFieldRole() {
    let c = classifyPasteFocus(elementPresent: true, roleIsTextField: true)
    #expect(c == .textField)
    #expect(c.canAttemptKeyPaste)
  }

  @Test("Element missing -> .missing (Chromium/Electron lazy AX)")
  func missingElement() {
    let c = classifyPasteFocus(elementPresent: false, roleIsTextField: false)
    #expect(c == .missing)
    #expect(
      c.canAttemptKeyPaste,
      "Missing element must still allow Cmd+V: browsers and Electron apps often have a real DOM input focused even when AX reports nil (#277)."
    )
  }

  @Test("Non-text role with element present -> .nonText (PR #220 void protection)")
  func nonTextRole() {
    let c = classifyPasteFocus(elementPresent: true, roleIsTextField: false)
    #expect(c == .nonText)
    #expect(
      !c.canAttemptKeyPaste,
      "Non-text focused element must block Cmd+V so users see the clipboard overlay instead of pasting into a void (#219 / PR #220)."
    )
  }

  @Test("roleIsTextField is ignored when element is missing")
  func missingDominatesRole() {
    let c = classifyPasteFocus(elementPresent: false, roleIsTextField: true)
    #expect(c == .missing)
  }

  // MARK: - #729: web-wrapper bundle-id hint

  @Test("non-text element in Pake (com.pake.*) classifies as .missing, allowing Cmd+V")
  func pakeBundleIDPromotesNonTextToMissing() {
    let c = classifyPasteFocus(
      elementPresent: true, roleIsTextField: false,
      targetBundleID: "com.pake.c6796d")
    #expect(c == .missing)
    #expect(c.canAttemptKeyPaste, "Cmd+V must be attempted into Pake's web view")
  }

  @Test("non-text element in Tauri (com.tauri.*) classifies as .missing")
  func tauriBundleIDPromotesNonTextToMissing() {
    let c = classifyPasteFocus(
      elementPresent: true, roleIsTextField: false,
      targetBundleID: "com.tauri.dev")
    #expect(c == .missing)
  }

  @Test("non-text element in native Mac app (com.apple.*) still classifies as .nonText")
  func nativeBundleIDStillNonText() {
    let c = classifyPasteFocus(
      elementPresent: true, roleIsTextField: false,
      targetBundleID: "com.apple.Notes")
    #expect(c == .nonText, "Native Mac apps must NOT be promoted — Cmd+V would fire into a void")
    #expect(!c.canAttemptKeyPaste)
  }

  @Test("nil bundle id leaves the existing nonText behavior unchanged")
  func nilBundleIDPreservesExistingBehavior() {
    let c = classifyPasteFocus(
      elementPresent: true, roleIsTextField: false, targetBundleID: nil)
    #expect(c == .nonText)
  }

  @Test("text-field role wins over wrapper-bundle hint (full cascade applies)")
  func textFieldRoleWinsOverWrapperHint() {
    let c = classifyPasteFocus(
      elementPresent: true, roleIsTextField: true,
      targetBundleID: "com.pake.c6796d")
    #expect(c == .textField)
  }

  @Test("similar-looking but not-actually-pake prefix is rejected")
  func similarPrefixRejected() {
    // Test the hard edge: bundle id starting with "com.pak" should NOT match
    // (only "com.pake." matches).
    let c = classifyPasteFocus(
      elementPresent: true, roleIsTextField: false,
      targetBundleID: "com.pakistan.app")
    #expect(c == .nonText)
  }

  @Test("isKnownWebWrapperBundle: positive and negative cases")
  func wrapperRecognizerCases() {
    #expect(isKnownWebWrapperBundle("com.pake.c6796d"))
    #expect(isKnownWebWrapperBundle("com.pake."))  // bare prefix matches
    #expect(isKnownWebWrapperBundle("com.tauri.dev"))
    #expect(!isKnownWebWrapperBundle("com.pak"))  // close but not equal
    #expect(!isKnownWebWrapperBundle("com.apple.Notes"))
    #expect(!isKnownWebWrapperBundle("com.slack.app"))
    #expect(!isKnownWebWrapperBundle(nil))
    #expect(!isKnownWebWrapperBundle(""))
  }

  // MARK: - #1070: remote-desktop windows

  /// Roles and subroles as production Sentry recorded them (`paste.target_element_role` /
  /// `paste.target_element_subrole`, ENVIOUSWISPR-24, 30 days to 2026-11-21).
  private func classify(
    _ bundle: String?, role: String?, subrole: String?, textRole: Bool = false
  ) -> PasteFocusClassification {
    classifyPasteFocus(
      elementPresent: true, roleIsTextField: textRole, targetBundleID: bundle,
      focusRole: role, focusSubrole: subrole)
  }

  @Test(
    "A remote client's own standard window stays non-text when Remote desktop paste is off (#1070)",
    arguments: [
      "com.citrix.receiver.icaviewer.mac", "com.utmapp.UTM", "com.parallels.desktop.console",
      "com.microsoft.rdc.macos", "com.carriez.rustdesk", "com.splashtop.stb.macosx",
      "com.realvnc.rvncconnect", "com.omnissa.horizon.client.mac", "com.parallels.macvm",
    ])
  func remoteClientWindowStaysNonTextWhenOff(_ bundle: String) {
    let c = classify(bundle, role: "AXWindow", subrole: "AXStandardWindow")
    #expect(c == .nonText)
    #expect(!c.canAttemptKeyPaste)
  }

  @Test(
    "Third-party remote client standard window classifies as remoteSession when opted in (#1070)",
    arguments: [
      "com.citrix.receiver.icaviewer.mac", "com.parallels.desktop.console",
      "com.microsoft.rdc.macos", "com.carriez.rustdesk", "com.realvnc.rvncconnect",
    ])
  func thirdPartyRemoteWindowOptedIn(_ bundle: String) {
    for mode in [RemoteDesktopPasteMode.controlV, .commandV] {
      let c = classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: bundle,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        remoteDesktopPasteMode: mode)
      #expect(c == .remoteSession, "\(bundle) mode=\(mode)")
      #expect(c.canAttemptKeyPaste)
    }
  }

  @Test("Missing focus in any remote client fails closed to nonText instead of missing (#1070)")
  func missingFocusInRemoteClientFailsClosed() {
    for bundle in ["com.apple.ScreenSharing", "com.utmapp.UTM", "com.microsoft.rdc.macos"] {
      for mode in RemoteDesktopPasteMode.allCases {
        let c = classifyPasteFocus(
          elementPresent: false, roleIsTextField: false, targetBundleID: bundle,
          remoteDesktopPasteMode: mode, screenSharingSharedClipboard: .on)
        #expect(c == .nonText, "\(bundle) mode=\(mode)")
      }
    }
  }

  @Test("UTM requires AXGroup, confirmedAbsent subrole, and non-home window id (#1070)")
  func utmCanvasRequiresPositiveEvidence() {
    let utm = "com.utmapp.UTM"
    // Eligible VM display canvas
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: utm,
        focusRole: "AXGroup", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        remoteDesktopPasteMode: .controlV, capturedWindowIdentifier: .value("_NS:11"))
        == .remoteSession)
    // Default/unreadable subrole refuses paste
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: utm,
        focusRole: "AXGroup", focusSubrole: nil,
        remoteDesktopPasteMode: .controlV, capturedWindowIdentifier: .value("_NS:11"))
        == .nonText)
    // Library window ("home"), absent/unreadable window id, off mode, or AXStandardWindow refuse
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: utm,
        focusRole: "AXGroup", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        remoteDesktopPasteMode: .controlV, capturedWindowIdentifier: .value("home"))
        == .nonText)
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: utm,
        focusRole: "AXGroup", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        remoteDesktopPasteMode: .controlV, capturedWindowIdentifier: .absent)
        == .nonText)
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: utm,
        focusRole: "AXGroup", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        remoteDesktopPasteMode: .off, capturedWindowIdentifier: .value("_NS:11"))
        == .nonText)
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: utm,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        remoteDesktopPasteMode: .controlV, capturedWindowIdentifier: .value("_NS:11"))
        == .nonText)
  }

  @Test("Screen Sharing classifies as remoteSession only when AXSharedScreen and Shared Clipboard is ON (#1070)")
  func screenSharingClassification() {
    let ss = "com.apple.ScreenSharing"
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: ss,
        focusRole: "AXSharedScreen", screenSharingSharedClipboard: .on) == .remoteSession)
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: ss,
        focusRole: "AXSharedScreen", screenSharingSharedClipboard: .off) == .nonText)
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: ss,
        focusRole: "AXSharedScreen", screenSharingSharedClipboard: .unreadable) == .nonText)
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: ss,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        screenSharingSharedClipboard: .on) == .nonText)
  }

  @Test("The macOS password dialog never becomes a remote session")
  func securityAgentStaysNonText() {
    let c = classify("com.apple.SecurityAgent", role: "AXWindow", subrole: "AXStandardWindow")
    #expect(c == .nonText)
    #expect(!c.canAttemptKeyPaste)
  }

  @Test("A password field in a remote client keeps today's classification")
  func secureFieldsKeepTodaysRoute() {
    // `AXSecureTextField` as a ROLE is not a text role, so it is non-text, never a remote session.
    #expect(
      classify("com.citrix.receiver.icaviewer.mac", role: "AXSecureTextField", subrole: nil)
        == .nonText)
    // As a SUBROLE of `AXTextField` it is a text field today, unchanged by #1070.
    #expect(
      classify(
        "com.citrix.receiver.icaviewer.mac", role: "AXTextField", subrole: "AXSecureTextField",
        textRole: true) == .textField)
  }

  @Test("A remote client's dialogs and its own login box keep today's classification")
  func remoteClientDialogsAndFields() {
    let citrix = "com.citrix.receiver.icaviewer.mac"
    #expect(classify(citrix, role: "AXWindow", subrole: "AXDialog") == .nonText)
    #expect(classify(citrix, role: "AXWindow", subrole: "AXSystemDialog") == .nonText)
    #expect(classify(citrix, role: "AXTextField", subrole: nil, textRole: true) == .textField)
  }

  @Test("Opted-in remote client dialogs, sheets and unreadable subroles never become a remote session (#1070)")
  func optedInRemoteClientNonStandardWindowsStayNonText() {
    // The classifier reads only whether remote paste is off, so one enabled mode covers the
    // shapes; Command-V versus Control-V is the delivery plan's test. Each subrole is paired with
    // the read status the app derives from the same Accessibility read.
    let citrix = "com.citrix.receiver.icaviewer.mac"
    let mode = RemoteDesktopPasteMode.controlV
    let reads: [(String?, PasteSubroleRead)] = [
      ("AXDialog", .present("AXDialog")), ("AXSystemDialog", .present("AXSystemDialog")),
      ("AXFloatingWindow", .present("AXFloatingWindow")), (nil, .confirmedAbsent),
      (nil, .unreadable),
    ]
    for (subrole, read) in reads {
      let c = classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: citrix,
        focusRole: "AXWindow", focusSubrole: subrole, focusSubroleRead: read,
        remoteDesktopPasteMode: mode)
      #expect(c == .nonText, "read=\(read)")
    }
    // A sheet is its own role, not a window subrole: it stays local too.
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: citrix,
        focusRole: "AXSheet", focusSubrole: nil, focusSubroleRead: .confirmedAbsent,
        remoteDesktopPasteMode: mode) == .nonText)
    // Control: the standard window itself is the one shape that opts in.
    #expect(
      classifyPasteFocus(
        elementPresent: true, roleIsTextField: false, targetBundleID: citrix,
        focusRole: "AXWindow", focusSubrole: "AXStandardWindow",
        focusSubroleRead: .present("AXStandardWindow"), remoteDesktopPasteMode: mode)
        == .remoteSession)
  }

  @Test(
    "A local app's standard window stays non-text",
    arguments: ["org.gnu.Emacs", "com.apple.Safari", "ru.keepcoder.Telegram", "com.enviouswispr.app"])
  func localStandardWindowStaysNonText(_ bundle: String) {
    #expect(classify(bundle, role: "AXWindow", subrole: "AXStandardWindow") == .nonText)
  }

  @Test("An unreadable role or subrole, or no bundle, stays non-text")
  func unreadableDiagnosticsStayNonText() {
    let citrix = "com.citrix.receiver.icaviewer.mac"
    #expect(classify(citrix, role: nil, subrole: nil) == .nonText)
    #expect(classify(citrix, role: "AXWindow", subrole: nil) == .nonText)
    #expect(classify(citrix, role: nil, subrole: "AXStandardWindow") == .nonText)
    #expect(classify(nil, role: "AXWindow", subrole: "AXStandardWindow") == .nonText)
  }

  @Test("A near-miss bundle stays non-text: the list matches exactly")
  func nearMissBundlesStayNonText() {
    // The Citrix Workspace app's own local window reached `cgevent` in production on its own.
    for bundle in ["com.citrix.receiver.nomas", "com.citrix.receiver.icaviewer.mac.helper"] {
      #expect(classify(bundle, role: "AXWindow", subrole: "AXStandardWindow") == .nonText, "\(bundle)")
    }
  }
}
