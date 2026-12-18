import EnviousWisprCore
import Foundation

/// Reads Google Voice's in-call panel from a browser copy (#5466). Observed 2026-12-18 in Chrome
/// (outgoing to a number, outgoing to a saved contact, incoming from a saved contact; plan
/// `issue-5466` Step 0): while a call rings or runs, the page holds an element with DOM class
/// `active-call`; each other party is a direct `AXGroup` child with class `cdk-visually-hidden`
/// whose static texts are the display label (contact name, else the number), then the number
/// when a name was shown, then a status line ("Calling…", "Incoming call", "Elapsed time 13
/// seconds"). The status line is localized and never read; matching uses classes and structure.
/// The user's own number ("Call as") is not shown during a call.
package enum GoogleVoicePanelReader {
  static let callClass = "active-call"
  static let partyClass = "cdk-visually-hidden"

  /// The panel of the one Google Voice page in the copy: no parties when that page shows no call.
  /// `nil` when the copy holds no Google Voice page or more than one (never a guess between tabs).
  package static func read(documents: [CallAXDocument]) -> CallingSitePanel? {
    let pages = documents.filter {
      $0.url.map { CallMeetingURL.classify($0)?.family == .googleVoice } ?? false
    }
    guard pages.count == 1, let page = pages.first else { return nil }
    let calls = page.root.allNodes.filter { $0.domClassList.contains(callClass) }
    // Two call panels on one page is a layout this reader was never shown.
    guard calls.count <= 1 else { return nil }
    guard let call = calls.first else { return CallingSitePanel(parties: []) }
    let parties = call.children
      .filter { $0.role == "AXGroup" && $0.domClassList.contains(partyClass) }
      .compactMap(party)
    return CallingSitePanel(parties: parties)
  }

  /// One party group: the first text is the display label; when it is a name, the next text that
  /// is a number is that contact's number.
  static func party(_ group: CallAXNode) -> CallingSitePanel.Party? {
    let texts = group.allNodes.dropFirst()
      .filter { $0.role == "AXStaticText" }
      .compactMap { $0.label.map(CallerLabel.cleaned) }
      .filter { !$0.isEmpty }
    guard let first = texts.first else { return nil }
    if CallerLabel.kind(first) == .number { return .init(name: nil, number: first) }
    let number = texts.dropFirst().first { CallerLabel.kind($0) == .number }
    return .init(name: first, number: number)
  }

  /// The reading the speaker session keeps: the named parties as the roster (so the rename list
  /// can offer them), no talker, and the panel itself.
  package static func reading(documents: [CallAXDocument]) -> CallSpeakerReading? {
    guard let panel = read(documents: documents) else { return nil }
    let names = panel.parties.compactMap(\.name)
    var reading = CallSpeakerReading(
      speaking: [], roster: CallSpeakerRoster(names: names, selfNames: []),
      rosterFromParticipantList: false, participants: [], participantIdentityEstablished: true,
      sharedNames: [])
    reading.callingSitePanel = panel
    return reading
  }
}
