import EnviousWisprCore
import Foundation

/// An immutable copy of part of a call app's Accessibility tree (#4013). Speaker readers work
/// only on these copies, so they never message another app and tests feed them literal trees.
/// Taking the copy (bounded, off the main actor) belongs to the live observer.
package struct CallAXNode: Sendable, Equatable {
  package let role: String
  package let title: String?
  package let description: String?
  package let value: String?
  package let identifier: String?
  /// A web element's DOM id (`AXDOMIdentifier`), copied for buttons only: the Teams app's
  /// microphone button is found by it (#4248).
  package let domIdentifier: String?
  package let domClassList: [String]
  package let width: Double?
  package let height: Double?
  package let children: [CallAXNode]

  package init(
    role: String, title: String? = nil, description: String? = nil, value: String? = nil,
    identifier: String? = nil, domIdentifier: String? = nil, domClassList: [String] = [],
    width: Double? = nil, height: Double? = nil, children: [CallAXNode] = []
  ) {
    self.role = role
    self.title = title
    self.description = description
    self.value = value
    self.identifier = identifier
    self.domIdentifier = domIdentifier
    self.domClassList = domClassList
    self.width = width
    self.height = height
    self.children = children
  }

  /// The element's visible label: the first non-empty of title, description and value. Call apps
  /// put the same label in more than one of these (Teams sets title and description alike).
  package var label: String? {
    [title, description, value].lazy.compactMap { $0 }.first { !$0.isEmpty }
  }

  /// This node and every descendant, depth first.
  package var allNodes: [CallAXNode] {
    [self] + children.flatMap(\.allNodes)
  }
}

/// One window of a call app, with the window's title kept apart from its tree.
package struct CallAXWindow: Sendable, Equatable {
  package let title: String?
  package let root: CallAXNode

  package init(title: String?, root: CallAXNode) {
    self.title = title
    self.root = root
  }
}

/// One web page in a browser window: its address and its tree. Browser readers keep pages apart,
/// so names from an unrelated tab never join a call's roster (#4013 chunk 3).
package struct CallAXDocument: Sendable, Equatable {
  package let url: String?
  package let root: CallAXNode

  package init(url: String?, root: CallAXNode) {
    self.url = url
    self.root = root
  }
}

/// What a speaker reader found in one snapshot: who the app showed as talking, and the
/// participants it could see (#4013 §3 item 2, r5 item 1).
///
/// `participants` keeps distinct people apart before any name is de-duplicated, so two people
/// sharing a display name stay two entries; `participantIdentityEstablished` says whether the
/// reader could tell distinct people from repeated views of one person on this surface.
/// `sharedNames` are display names other evidence (a participant list) shows for two people.
/// `CallSpeakerAdmission` decides from these whether the reading may become a naming
/// observation. `speaking`, `roster` and `rosterFromParticipantList` stay for existing consumers;
/// the last is provenance (the roster came from the app's participant list), not admission.
package struct CallSpeakerReading: Sendable, Equatable {
  package let speaking: [String]
  package let roster: CallSpeakerRoster
  package let rosterFromParticipantList: Bool
  package let participants: [CallParticipant]
  package let participantIdentityEstablished: Bool
  package let sharedNames: Set<String>
  /// The roster is the app's whole participant list, checked against the count the app shows
  /// (#4013 13B). Only this can show that someone left; visible tiles or a list the app may
  /// draw only partly never can.
  package let participantListComplete: Bool
  /// How many people the call app itself said are on the call (#4013 chunk 14), when every
  /// count it showed agreed; `nil` when it showed none, the counts disagreed, or a list it
  /// showed did not match its own count. Never a count of what was read.
  package let participantCount: Int?
  /// The user's in-call identity, at most one; empty when not known: the name Zoom marked `(me)`
  /// in its participants list earlier in the recording (#4356), else the call app's signed-in
  /// account display name (Zoom's menu bar, `CallAccountMenu`). Not a meeting marking in this
  /// reading (#4013 plan r4): the 1-on-1 rule may use it only when no app marking says who the
  /// user is, while Zoom screen-share readings (#4013 share plan §3.0, #4949) require an explicit
  /// `(me)` mark or `ZoomSelfProbe`-learned `knownSelf` (never raw account titles) to keep the
  /// user's own name out of their talker signal. It never names anyone as a far-side speaker.
  package let accountSelfNames: [String]
  /// The `(me)` names of bound participants-list rows anywhere in the copy, every window
  /// included (#4356, `ZoomAppSpeakerReader.boundSelfMarks`); empty when none or not Zoom.
  /// Only the session's identity learning reads it.
  package let boundSelfMarks: [String]
  /// Which Zoom signal said who talks (#4013 share plan §3.0, review r1 Q3): kept for tests and
  /// diagnosis only, never saved, logged with names or sent. `nil` when nothing was shown talking
  /// by a flag and no share signal applied.
  package let talkerSource: TalkerSource?
  /// The user is sharing a screen and Zoom shows no participant count or list anywhere in the
  /// copy (#4013 share plan §3.3, review r1 F2): the count is hidden, not unknown. Only the Zoom
  /// reader sets it, from the whole capture. It lets a two-tile reading prove a two-person call
  /// without a count; a count that is shown, conflicting or incomplete never sets it.
  package let countHiddenByShare: Bool

  /// The Zoom tile that moves with the talker, when nothing says who talks (#4935). Never saved.
  package var follow: ZoomFollow?
  /// What a calling site's in-call panel showed (#5466); `nil` for every other surface. Only
  /// its named one-party stretches and whether it ever showed two parties are saved.
  package var callingSitePanel: CallingSitePanel?
  package struct ZoomFollow: Sendable, Equatable {
    /// A change of it is a new layout, not a move; no people in the minimized window.
    package struct Place: Sendable, Equatable {
      package let people: Set<String>
      package let largeTile: Bool
      package let guestShare: Bool
    }
    package let place: Place
    package let name: String
    package let mayVote: Bool
  }

  package enum TalkerSource: Sendable, Equatable {
    /// A tile's `active speaker` flag.
    case flag
    /// The collapsed floating window's `Talking: <name>`.
    case label
    /// The one share-layout tile that follows the talker.
    case loneTile
  }

  package init(
    speaking: [String], roster: CallSpeakerRoster, rosterFromParticipantList: Bool,
    participants: [CallParticipant], participantIdentityEstablished: Bool,
    sharedNames: Set<String>, participantListComplete: Bool = false, participantCount: Int? = nil,
    accountSelfNames: [String] = [], talkerSource: TalkerSource? = nil,
    countHiddenByShare: Bool = false, boundSelfMarks: [String] = []
  ) {
    self.boundSelfMarks = boundSelfMarks
    self.countHiddenByShare = countHiddenByShare
    self.accountSelfNames = accountSelfNames
    self.talkerSource = talkerSource
    self.participantListComplete = participantListComplete
    self.participantCount = participantCount
    self.speaking = speaking
    self.roster = roster
    self.rosterFromParticipantList = rosterFromParticipantList
    self.participants = participants
    self.participantIdentityEstablished = participantIdentityEstablished
    self.sharedNames = sharedNames
  }
}

/// The other parties a calling site's in-call panel showed in one capture (#5466), in panel
/// order; empty when the page showed no call. The user is never on it.
package struct CallingSitePanel: Sendable, Equatable {
  package struct Party: Sendable, Equatable {
    /// The contact name the panel printed, when it printed one.
    package let name: String?
    /// The phone number the panel printed, when it printed one.
    package let number: String?

    package init(name: String?, number: String?) {
      self.name = name
      self.number = number
    }
  }

  package let parties: [Party]

  package init(parties: [Party]) {
    self.parties = parties
  }
}

/// Display names that occur more than once in `names`.
func repeatedNames(_ names: [String]) -> Set<String> {
  var seen = Set<String>()
  var repeated = Set<String>()
  for name in names where !seen.insert(name).inserted { repeated.insert(name) }
  return repeated
}

/// Order-keeping de-duplication for names seen in more than one representation.
func uniqueInOrder(_ names: [String]) -> [String] {
  var seen = Set<String>()
  return names.filter { seen.insert($0).inserted }
}
