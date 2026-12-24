import EnviousWisprCore
import Foundation

/// Who a meeting was with, and which folder to suggest for them (#5652). Pure: it reads only
/// what it is given. It only suggests; `SendDecision` alone allows a send without a click.
public enum ClientMatch {
  public struct Invitee: Sendable, Equatable {
    public var name: String?
    public var address: String?
    public var declined: Bool
    public var isSelf: Bool

    public init(name: String?, address: String?, declined: Bool = false, isSelf: Bool = false) {
      self.name = name
      self.address = address
      self.declined = declined
      self.isSelf = isSelf
    }

    public init(_ participant: MeetingParticipant) {
      self.init(
        name: participant.name, address: participant.email,
        declined: participant.status == .declined, isSelf: participant.isSelf)
    }

    /// Lowercased, after the last "@". Nil without an address or a domain.
    public var domain: String? {
      guard let address, let at = address.lastIndex(of: "@") else { return nil }
      let domain = address[address.index(after: at)...]
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return domain.isEmpty ? nil : domain
    }
  }

  public struct Input: Sendable, Equatable {
    public var shownTitle: String
    public var eventTitle: String?
    public var calendarUsable: Bool
    public var invitees: [Invitee]
    public var ownDomains: Set<String>
    public var rules: [NoteAppsSetup.ClientRule]

    public init(
      shownTitle: String, eventTitle: String? = nil, calendarUsable: Bool,
      invitees: [Invitee] = [], ownDomains: Set<String> = [],
      rules: [NoteAppsSetup.ClientRule] = []
    ) {
      self.shownTitle = shownTitle
      self.eventTitle = eventTitle
      self.calendarUsable = calendarUsable
      self.invitees = invitees
      self.ownDomains = ownDomains
      self.rules = rules
    }
  }

  public enum Client: Sendable, Equatable {
    case existing(NoteAppsSetup.ClientRule)
    case new(name: String, domain: String)
  }

  /// Why the pop-up suggests what it does.
  public enum Reason: Sendable, Equatable {
    case fromCalendar, titleSaysInterview, unknownClient
  }

  public enum Suggestion: Sendable, Equatable {
    case interview
    case client(Client)
    case meetings

    public var reason: Reason {
      switch self {
      case .interview: .titleSaysInterview
      case .client: .fromCalendar
      case .meetings: .unknownClient
      }
    }
  }

  public static func suggestion(_ input: Input) -> Suggestion {
    if isInterview(input.shownTitle) || input.eventTitle.map(isInterview) == true {
      return .interview
    }
    let own = Set(input.ownDomains.map { $0.lowercased() })
    guard input.calendarUsable, !own.isEmpty else { return .meetings }
    let outside = outsideDomains(input.invitees, ownDomains: own)
    guard outside.count == 1, let domain = outside.first else { return .meetings }
    if let rule = input.rules.first(where: { $0.domains.contains(domain) }) {
      return .client(.existing(rule))
    }
    return .client(.new(name: clientName(forDomain: domain), domain: domain))
  }

  /// The company domains of the invitees who did not decline: not the user's, not a personal
  /// mail host. `ownDomains` is lowercase. A sub-domain is a domain of its own.
  static func outsideDomains(_ invitees: [Invitee], ownDomains: Set<String>) -> Set<String> {
    Set(
      invitees
        .filter { !$0.declined && !$0.isSelf }
        .compactMap(\.domain)
        .filter { !PersonalMailHosts.all.contains($0) && !ownDomains.contains($0) })
  }

  /// "acme.com" and "acme.co.uk" give "Acme".
  static func clientName(forDomain domain: String) -> String {
    var labels = domain.split(separator: ".").map(String.init)
    let secondLevel: Set<String> = ["ac", "co", "com", "edu", "gov", "net", "org"]
    if labels.count > 2, labels[labels.count - 1].count == 2,
      secondLevel.contains(labels[labels.count - 2])
    {
      labels.removeLast(2)
    } else if labels.count > 1 {
      labels.removeLast()
    }
    let label = labels.last ?? domain
    return label.prefix(1).uppercased() + label.dropFirst()
  }

  private static let interviewWords: Set<String> = Set(
    ["Interview", "Vorstellungsgespräch", "Bewerbungsgespräch", "Entretien", "Entrevista"]
      .map(folded))

  /// The title has one of the words for an interview, as a whole word.
  static func isInterview(_ title: String) -> Bool {
    words(title).contains { interviewWords.contains($0) }
  }

  static func folded(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
  }

  /// The words of `text`, without case and accents.
  static func words(_ text: String) -> [String] {
    folded(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }

  public enum FolderChoice: Sendable, Equatable {
    case existing(NotePlace)
    /// A new folder or page with this name, beside Meetings.
    case new(name: String)
  }

  /// The one place named after the client, without case, else a new one beside `meetings`. A vault
  /// folder counts at most three levels deep. Of several we cannot tell which one is meant.
  ///
  /// `makePlace` makes no second Notes folder of one name in an account, and no second page of one
  /// name under the user's page. So there the answer is the one that it would take.
  public static func folder(
    forClient name: String, in places: [NotePlace], beside meetings: NotePlace
  ) -> FolderChoice {
    let matches = places.filter { place in
      let last: String
      switch place {
      case .obsidian(_, _, let folder):
        let parts = folder.split(separator: "/")
        guard (1...3).contains(parts.count) else { return false }
        last = String(parts[parts.count - 1])
      case .notion, .appleNotes:
        last = place.displayName
      }
      return last.compare(name, options: .caseInsensitive) == .orderedSame
    }
    if matches.count == 1 { return .existing(matches[0]) }
    let taken = matches.first {
      switch ($0, meetings) {
      case (.appleNotes(let account, _, _, _), .appleNotes(let ours, _, _, _)): account == ours
      // The list has the nearest pages first.
      case (.notion, .notion): true
      default: false
      }
    }
    return taken.map(FolderChoice.existing) ?? .new(name: name)
  }
}
