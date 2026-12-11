import ApplicationServices
import Foundation
import Testing

@testable import EnviousWisprServices

/// #5312: what the paste path reads from the captured element before it classifies focus.
/// When this fails, the user sees a longer freeze before a paste into a busy app, or a remote
/// session loses today's Screen Sharing rescue. A scripted copier answers each read in call order.
@MainActor
@Suite(.tags(.productOutcome))
struct PasteCapturedTargetFactsTests {
  private let role = kAXRoleAttribute as String
  private let subrole = kAXSubroleAttribute as String

  private func facts(forwarding: Bool, _ replies: [(AXError, CFTypeRef?)]) -> (
    isText: Bool, diagnostics: PasteElementDiagnostics, asked: [String]
  ) {
    var queue = replies
    var asked: [String] = []
    let result = PasteService.capturedTargetFacts(
      AXUIElementCreateApplication(getpid()), keystrokeForwarding: forwarding,
      copyAttribute: { _, attribute in
        asked.append(attribute as String)
        return queue.isEmpty ? (.failure, nil) : queue.removeFirst()
      })
    return (result.roleIsTextField, result.diagnostics, asked)
  }

  @Test("An ordinary app's text box is read once: that role decides and reports")
  func ordinaryTextFieldReadsRoleOnce() {
    let got = facts(forwarding: false, [(.success, "AXTextField" as CFString)])
    #expect(got.asked == [role])
    #expect(got.isText)
    #expect(
      got.diagnostics
        == PasteElementDiagnostics(
          role: "AXTextField", subrole: nil, roleSource: "captured_target",
          subroleStatus: "not_read", subroleRead: .unreadable))
  }

  @Test("An ordinary app's failed role read is not read again")
  func ordinaryRoleFailureReadsOnce() {
    let got = facts(
      forwarding: false, [(.cannotComplete, nil), (.success, "AXTextField" as CFString)])
    #expect(got.asked == [role])
    #expect(!got.isText)
    #expect(got.diagnostics == .unavailable)
  }

  @Test("A remote desktop app keeps the role, role, subrole reads")
  func forwardingKeepsAllThreeReads() {
    let text: (AXError, CFTypeRef?) = (.success, "AXTextField" as CFString)
    let group: (AXError, CFTypeRef?) = (.success, "AXGroup" as CFString)
    let got = facts(forwarding: true, [text, group, (.success, "AXUnknown" as CFString)])
    #expect(got.asked == [role, role, subrole])
    #expect(got.isText)
    #expect(got.diagnostics.role == "AXGroup" && got.diagnostics.subroleStatus == "present")
    #expect(got.diagnostics.subroleRead == .present("AXUnknown"))
  }

  @Test("Screen Sharing keeps its rescue when the first role read fails")
  func forwardingSecondRoleReadRescuesSharedScreen() {
    let got = facts(
      forwarding: true,
      [(.cannotComplete, nil), (.success, "AXSharedScreen" as CFString), (.noValue, nil)])
    #expect(got.asked == [role, role, subrole])
    #expect(!got.isText)
    #expect(got.diagnostics.role == "AXSharedScreen")
    #expect(got.diagnostics.subroleRead == .confirmedAbsent)
  }

  @Test("A remote desktop app with an unreadable second role read skips the subrole")
  func forwardingUnreadableSecondRoleSkipsSubrole() {
    let got = facts(forwarding: true, [(.success, "AXGroup" as CFString), (.cannotComplete, nil)])
    #expect(got.asked == [role, role])
    #expect(got.diagnostics == .unavailable)
  }
}
