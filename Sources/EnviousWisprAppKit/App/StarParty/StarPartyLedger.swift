import Foundation

/// What this Mac remembers about the star card (#5582): how much the person has used the app, and
/// whether the card already showed. Lives in the build's own preferences, so a development build
/// never uses up the showing of the released app.
///
/// The outcome has its own key: writing progress can never erase it.
@MainActor
struct StarPartyLedger {
  /// Any value under this key means the card had its one showing.
  static let outcomeKey = "starPartyOutcome"
  static let progressKey = "starPartyProgress"

  static let dictationsNeeded = 10
  static let daysNeeded = 4
  /// A person who comes back after this long is not in the middle of a run of dictations.
  static let breakSeconds: TimeInterval = 5 * 60

  enum Outcome: String, CaseIterable {
    case shown
    case star
    case noThanks = "no_thanks"
  }

  struct Progress: Codable, Equatable {
    /// Setup was already complete when a version with the card first started on this Mac. Decided
    /// once: finishing Setup later does not turn a new user into a current one.
    let isCurrentUser: Bool
    var dictations = 0
    /// Words in those dictations: the card's number when History was deleted or cannot be read.
    var words = 0
    var days = 0
    var lastCompletedAt: Date?
  }

  private let defaults: UserDefaults
  private let calendar: Calendar

  init(defaults: UserDefaults = .standard, calendar: Calendar = .current) {
    self.defaults = defaults
    self.calendar = calendar
  }

  /// True once the card used its showing. A value this version does not know counts too.
  var hasShown: Bool { defaults.object(forKey: Self.outcomeKey) != nil }

  /// The one closed value usage data carries (`settings.snapshot`). It never carries a count.
  static let snapshotKey = "star_card"
  var snapshotValue: String {
    guard hasShown else { return "waiting" }
    let stored = defaults.string(forKey: Self.outcomeKey).flatMap(Outcome.init(rawValue:))
    return (stored ?? .shown).rawValue
  }

  var progress: Progress? {
    defaults.data(forKey: Self.progressKey)
      .flatMap { try? JSONDecoder().decode(Progress.self, from: $0) }
  }

  /// First start with this feature: remember which kind of user this is.
  func beginIfNeeded(isSetupComplete: Bool) {
    guard !hasShown, progress == nil else { return }
    save(Progress(isCurrentUser: isSetupComplete))
  }

  /// Counts one completed dictation. True when the card may show after this one.
  func noteDictation(words: Int, startedAt: Date, completedAt: Date) -> Bool {
    guard !hasShown, var progress else { return false }
    let last = progress.lastCompletedAt
    progress.dictations += 1
    progress.words += words
    if last.map({ calendar.isDate($0, inSameDayAs: completedAt) }) != true { progress.days += 1 }
    progress.lastCompletedAt = completedAt
    save(progress)

    guard progress.dictations >= Self.dictationsNeeded else { return false }
    if progress.isCurrentUser { return true }
    let hadBreak = last.map { startedAt.timeIntervalSince($0) >= Self.breakSeconds } ?? true
    return progress.days >= Self.daysNeeded && hadBreak
  }

  func record(_ outcome: Outcome) {
    defaults.set(outcome.rawValue, forKey: Self.outcomeKey)
  }

  private func save(_ progress: Progress) {
    guard let data = try? JSONEncoder().encode(progress) else { return }
    defaults.set(data, forKey: Self.progressKey)
  }
}
