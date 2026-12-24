import Foundation

/// Which notes apps are on, what they get, and which client goes where (#5652). One file per
/// build, `note-apps.json`; it holds client names, so it never goes into `SettingsManager`,
/// whose values developer tools print.
public struct NoteAppsSetup: Codable, Sendable, Equatable {
  public static let currentFormatVersion = 1

  public var formatVersion: Int
  /// Key: `NoteApp.rawValue`.
  private var apps: [String: AppSetup]
  public var clients: [ClientRule]
  /// Set: every other meeting goes to this app's Meetings folder by itself.
  public var everyoneElse: EveryoneElse?
  /// When the user closed the line above the Meetings list. A newer failure shows it again.
  public var failureLineClosedAt: Date?

  public init() {
    formatVersion = Self.currentFormatVersion
    apps = [:]
    clients = []
  }

  public subscript(app: NoteApp) -> AppSetup? {
    get { apps[app.rawValue] }
    set { apps[app.rawValue] = newValue }
  }

  /// The apps that are on, in the order the app lists them.
  public var appsOn: [NoteApp] { NoteApp.allCases.filter { self[$0]?.isOn == true } }

  public struct AppSetup: Codable, Sendable, Equatable {
    public var isOn: Bool { didSet { isInOtherWorkspace = nil } }
    /// Set: a sign-in to another Notion workspace turned the app off, not the user. The notes that
    /// the user sent before still wait.
    public private(set) var isInOtherWorkspace: Bool?
    public var parts: NoteParts
    /// The plain Meetings folder: where a note goes when no client is known.
    public var meetings: NotePlace

    public init(isOn: Bool, parts: NoteParts, meetings: NotePlace) {
      self.isOn = isOn
      self.parts = parts
      self.meetings = meetings
    }

    public mutating func turnOffForOtherWorkspace() {
      isOn = false
      isInOtherWorkspace = true
    }
  }

  public struct ClientRule: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    /// Lowercase mail domains. A domain is in one rule only, so two rules cannot disagree.
    public var domains: [String]
    /// The place names its app.
    public var place: NotePlace
    /// Set: meetings that start after this date go by themselves. Nil: they wait for a click.
    public var automaticSince: Date?

    public init(
      id: UUID = UUID(), name: String, domains: [String], place: NotePlace,
      automaticSince: Date? = nil
    ) {
      self.id = id
      self.name = name
      self.domains = domains
      self.place = place
      self.automaticSince = automaticSince
    }
  }

  public struct EveryoneElse: Codable, Sendable, Equatable {
    public var app: NoteApp
    public var automaticSince: Date

    public init(app: NoteApp, automaticSince: Date) {
      self.app = app
      self.automaticSince = automaticSince
    }
  }
}
