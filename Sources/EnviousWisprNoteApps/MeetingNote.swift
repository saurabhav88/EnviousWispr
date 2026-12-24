import EnviousWisprCore
import Foundation

/// Everything a note can be made from, as the user sees it on the meeting page (#5652). The app
/// shell fills it; this module never reads a meeting file.
public struct MeetingNoteSource: Sendable, Equatable {
  public struct Line: Sendable, Equatable {
    public let speaker: String
    public let seconds: TimeInterval
    public let text: String

    public init(speaker: String, seconds: TimeInterval, text: String) {
      self.speaker = speaker
      self.seconds = seconds
      self.text = text
    }
  }

  public var title: String
  public var date: Date
  /// Speakers that have a name. Never "Speaker 1".
  public var speakers: [String]
  /// Names, or addresses when there is no name. Used only when no speaker has a name.
  public var invited: [String]
  /// Markdown. Nil or blank: there is none.
  public var summary: String?
  public var ownNotes: String?
  public var transcript: [Line]

  public init(
    title: String, date: Date, speakers: [String] = [], invited: [String] = [],
    summary: String? = nil, ownNotes: String? = nil, transcript: [Line] = []
  ) {
    self.title = title
    self.date = date
    self.speakers = speakers
    self.invited = invited
    self.summary = summary
    self.ownNotes = ownNotes
    self.transcript = transcript
  }
}

/// The note's own headings, in the user's language. The app shell supplies them.
public struct NoteHeadings: Sendable, Equatable {
  public var people: String
  public var invited: String
  public var myNotes: String
  public var transcript: String

  public init(people: String, invited: String, myNotes: String, transcript: String) {
    self.people = people
    self.invited = invited
    self.myNotes = myNotes
    self.transcript = transcript
  }
}

/// The note itself, the same for every app (#5652). Each adapter turns it into its own text.
public struct MeetingNote: Sendable, Equatable {
  /// `markdown` keeps the marks of the summary or the user's notes, such as `**bold**`.
  /// `plain` is text to show exactly as it is, so an adapter escapes its marks.
  public enum Text: Sendable, Equatable {
    case markdown(String)
    case plain(String)
  }

  /// `depth` 0 is the outermost list level.
  public enum Block: Sendable, Equatable {
    case heading(level: Int, Text)
    case paragraph(Text)
    case bullet(depth: Int, Text)
    case numbered(depth: Int, number: Int, Text)
    case task(depth: Int, done: Bool, Text)
  }

  public struct People: Sendable, Equatable {
    /// "People" or "Invited", in the user's language.
    public let heading: String
    public let names: [String]
    /// Named speakers can be links in Obsidian. Invitees cannot: they were perhaps not there.
    public let wereInTheCall: Bool

    public init(heading: String, names: [String], wereInTheCall: Bool) {
      self.heading = heading
      self.names = names
      self.wereInTheCall = wereInTheCall
    }
  }

  public let title: String
  public let date: Date
  public let people: People?
  public let blocks: [Block]

  public init(title: String, date: Date, people: People?, blocks: [Block]) {
    self.title = title
    self.date = date
    self.people = people
    self.blocks = blocks
  }
}
