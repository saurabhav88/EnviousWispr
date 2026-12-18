import EnviousWisprCore
import Foundation

/// Reads Google Voice's in-call panel from a browser copy (#5466). Observed 2026-12-18 in Chrome
/// (outgoing to a number, outgoing to a saved contact, incoming from a saved contact; plan
/// `issue-5466` Step 0; structure re-read per element on a live call the same day): while a
/// call rings or runs, the page holds an element with DOM class `active-call`; each other party
/// is a direct `AXGroup` child with class `cdk-visually-hidden` whose static text is the display
/// label (contact name, else the number). A sibling `AXGroup` with class
/// `remote-display-subtitle` holds the contact's number when a name was shown, and a sibling
/// `status` group holds the localized status ("Calling…", "Elapsed time 13 seconds"), which is
/// never read. Matching uses classes and structure. The user's own number ("Call as") is not
/// shown during a call.
package enum GoogleVoicePanelReader {
  static let callClass = "active-call"
  static let partyClass = "cdk-visually-hidden"
  static let subtitleClass = "remote-display-subtitle"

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
    var parties = call.children
      .filter { $0.role == "AXGroup" && $0.domClassList.contains(partyClass) }
      .compactMap(party)
    // The subtitle is the shown contact's number. With more than one party it is not known
    // whose number it is, so it is kept only for one named party.
    if parties.count == 1, parties[0].name != nil, parties[0].number == nil {
      let subtitle = call.children
        .filter { $0.role == "AXGroup" && $0.domClassList.contains(subtitleClass) }
        .flatMap(texts)
      parties[0] = .init(
        name: parties[0].name, number: subtitle.first { CallerLabel.kind($0) == .number })
    }
    return CallingSitePanel(parties: parties)
  }

  /// One party group: the first text is the display label; when it is a name, a later text that
  /// is a number (none was seen on the live page) is that contact's number.
  static func party(_ group: CallAXNode) -> CallingSitePanel.Party? {
    let texts = texts(group)
    guard let first = texts.first else { return nil }
    if CallerLabel.kind(first) == .number { return .init(name: nil, number: first) }
    let number = texts.dropFirst().first { CallerLabel.kind($0) == .number }
    return .init(name: first, number: number)
  }

  /// The cleaned, non-empty static texts below `group`, in order.
  static func texts(_ group: CallAXNode) -> [String] {
    group.allNodes.dropFirst()
      .filter { $0.role == "AXStaticText" }
      .compactMap { $0.label.map(CallerLabel.cleaned) }
      .filter { !$0.isEmpty }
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
