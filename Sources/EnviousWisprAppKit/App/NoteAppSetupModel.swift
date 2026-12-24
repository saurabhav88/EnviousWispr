import AppKit
import EnviousWisprCore
import EnviousWisprNoteApps
import EnviousWisprServices
import Foundation

/// The Obsidian setup sheet's choices (#5652). Nothing is saved until Turn on or Save.
@MainActor
@Observable
final class NoteAppSetupModel: Identifiable {
  /// The app is on already, so the sheet changes it instead of turning it on.
  let isChange: Bool
  private(set) var vault: ObsidianVault?
  /// The saved vault is not where it was, and not where its bookmark leads.
  private(set) var vaultIsMissing = false
  /// The vaults Obsidian knows, the one in use first.
  private(set) var foundVaults: [ObsidianVault]
  var parts: NoteParts
  private(set) var saveFailed = false
  /// The name of the last chosen folder that is not a vault. The vault stays as it was.
  private(set) var rejectedFolder: String?

  @ObservationIgnored private let noteApps: NoteAppsModel
  @ObservationIgnored private let list: ObsidianVaults
  @ObservationIgnored private let chooseFolder: @MainActor () async -> URL?
  /// The vault the saved places are in.
  @ObservationIgnored private let savedVault: ObsidianVault?

  /// The vaults as they were just before the sheet opened.
  struct Vaults {
    var found: [ObsidianVault] = []
    /// The looks at vaults that did not answer yet.
    var waiting: [Task<ObsidianVault?, Never>] = []
    var saved: ObsidianVault?
    var savedIsMissing = false

    init(found: [ObsidianVault] = [], saved: ObsidianVault? = nil) {
      self.found = found
      self.saved = saved
    }

    /// The saved vault keeps its saved path when its disk does not answer.
    @MainActor
    init(_ list: ObsidianVaults, of noteApps: NoteAppsModel) async {
      async let found = list.listed()
      saved = noteApps.setup[.obsidian].flatMap { ObsidianVault(savedIn: $0.meetings) }
      if let old = saved {
        switch await list.look(at: old) {
        case .vault(let there): saved = there
        case .notAVault: savedIsMissing = true
        case .noAnswer: break
        }
      }
      (self.found, waiting) = await (found.vaults, found.waiting)
    }
  }

  /// Looks for the vaults first, away from the app's main thread. A disk that does not answer
  /// holds back the sheet for a few seconds, and never the app.
  static func open(
    noteApps: NoteAppsModel, list: ObsidianVaults = ObsidianVaults(),
    chooseFolder: @escaping @MainActor () async -> URL? = NoteAppSetupModel.openFolderPanel
  ) async -> NoteAppSetupModel {
    NoteAppSetupModel(
      noteApps: noteApps, vaults: await Vaults(list, of: noteApps), list: list,
      chooseFolder: chooseFolder)
  }

  init(
    noteApps: NoteAppsModel, vaults: Vaults, list: ObsidianVaults = ObsidianVaults(),
    chooseFolder: @escaping @MainActor () async -> URL? = NoteAppSetupModel.openFolderPanel
  ) {
    self.noteApps = noteApps
    self.list = list
    self.chooseFolder = chooseFolder
    let existing = noteApps.setup[.obsidian]
    isChange = existing?.isOn == true
    parts = existing?.parts ?? NoteParts()
    foundVaults = vaults.found
    savedVault = vaults.saved
    if let saved = vaults.saved, existing?.isOn == true || !vaults.savedIsMissing {
      vault = saved
      vaultIsMissing = vaults.savedIsMissing
    } else {
      vault = foundVaults.first
    }
    for look in vaults.waiting {
      Task { [weak self] in
        if let late = await look.value { self?.add(late) }
      }
    }
  }

  /// A vault that answers after the sheet opened, such as after the user allowed the app to open
  /// iCloud Drive. It never takes the place of a vault that is shown already.
  private func add(_ late: ObsidianVault) {
    guard !foundVaults.contains(where: { $0.isSame(as: late) }) else { return }
    foundVaults.append(late)
    if vault == nil { vault = late }
  }

  var canSave: Bool { vault != nil && !parts.isEmpty }

  /// Obsidian's own list has the chosen vault.
  var vaultWasFound: Bool {
    guard let vault else { return false }
    return foundVaults.contains { $0.isSame(as: vault) }
  }

  /// What the Change menu offers: the found vaults, and the chosen one if it is not among them.
  var menuVaults: [ObsidianVault] {
    guard let vault, !vaultWasFound else { return foundVaults }
    return [vault] + foundVaults
  }

  /// False for one vault or none: Change then opens the folder panel at once.
  var hasOtherVaults: Bool {
    foundVaults.contains { found in vault.map { !found.isSame(as: $0) } ?? true }
  }

  func select(_ chosen: ObsidianVault) {
    vault = chosen
    vaultIsMissing = false
    rejectedFolder = nil
    saveFailed = false
  }

  /// A folder that is not a vault is not taken: we never make a vault.
  func chooseAnotherFolder() async {
    guard let url = await chooseFolder() else { return }
    switch await list.look(at: url) {
    case .vault(let chosen): select(chosen)
    case .notAVault: rejectedFolder = url.lastPathComponent
    case .noAnswer: saveFailed = true
    }
  }

  /// False: nothing changed, and the sheet stays open.
  func save() -> Bool {
    guard canSave, let vault else { return false }
    let parts = parts
    let savedVault = savedVault
    let ok = noteApps.save { setup in
      if setup[.obsidian] != nil {
        if savedVault.map({ !$0.isSame(as: vault) }) ?? true { setup.useVault(vault) }
        setup[.obsidian]?.isOn = true
        setup[.obsidian]?.parts = parts
      } else {
        setup[.obsidian] = .init(
          isOn: true, parts: parts, meetings: .folder(Self.meetingsFolderName, in: vault))
      }
    }
    saveFailed = !ok
    return ok
  }

  /// Sent notes and client rules stay.
  func turnOff() -> Bool {
    let ok = noteApps.save { $0[.obsidian]?.isOn = false }
    saveFailed = !ok
    return ok
  }

  /// The folder that a new setup uses, in every notes app.
  static var meetingsFolderName: String {
    String(
      localized: "Meetings",
      comment:
        "Note app setup: the name of the folder that meeting notes go to, in the Obsidian vault or in Apple Notes. Saved once, at setup."
    )
  }

  /// The sample note for the chosen parts. Nil when nothing is chosen.
  var sample: MeetingNote? { Self.sample(parts: parts) }

  static let sampleDate = Date(timeIntervalSince1970: 1_798_027_200)  // 2026-12-23, noon UTC

  static var sampleTitle: String {
    String(
      localized: "Pricing review with Acme",
      comment: "Note app setup: the title of the sample note. Acme is a made-up company.")
  }

  static func sample(parts: NoteParts) -> MeetingNote? {
    let decision = String(
      localized: "Start with the team plan in January.",
      comment: "Note app setup, sample note: a decision made in a made-up meeting.")
    let quote = String(
      localized: "Send the new quote to Dana",
      comment: "Note app setup, sample note: a task from a made-up meeting. Dana is a person.")
    let review = String(
      localized: "Book the security review",
      comment: "Note app setup, sample note: a task from a made-up meeting.")
    let summary = String(
      localized: "Acme wants to begin with 40 seats and grow in spring.",
      comment: "Note app setup, sample note: the summary of a made-up meeting.")
    let own = String(
      localized: "Ask Sam about the renewal date.",
      comment: "Note app setup, sample note: a note the user typed. Sam is a person.")
    let first = String(
      localized: "We can start with 40 seats.",
      comment: "Note app setup, sample note: a line of a made-up transcript.")
    let second = String(
      localized: "I will send the new quote.",
      comment: "Note app setup, sample note: a line of a made-up transcript.")
    // The headings the summary writer asks for, so the sample is ordered as a real note is.
    let markdown = """
      ## Decisions
      - \(decision)
      ## Action items
      - \(quote)
      - \(review)
      ## Summary
      \(summary)
      """
    return MeetingNoteBuilder.note(
      from: MeetingNoteSource(
        title: sampleTitle, date: sampleDate, speakers: ["Dana Lee", "Sam Ortiz"],
        summary: markdown, ownNotes: own,
        transcript: [
          .init(speaker: "Dana Lee", seconds: 5, text: first),
          .init(speaker: "Sam Ortiz", seconds: 12, text: second),
        ]),
      parts: parts, headings: .interface)
  }

  // MARK: - The calendar row

  /// What the "Use my calendar" row draws.
  enum CalendarRow: Equatable {
    case toggle(isOn: Bool)
    case allow
    case openSettings
    case unavailable
  }

  static let calendarTitle = LocalizedStringResource(
    "Use my calendar", comment: "Note app setup: the switch that finds clients by the calendar.")

  static func calendarRow(_ status: CalendarAccess.Status, usesCalendar: Bool) -> CalendarRow {
    switch PermissionsPageControls.calendar(status) {
    case .granted: .toggle(isOn: usesCalendar)
    case .request: .allow
    case .denied: .openSettings
    case .unavailable: .unavailable
    }
  }

  /// The EnviousMeet setting itself. Turning it on asks macOS, and a refusal leaves it off.
  static func setCalendar(
    _ isOn: Bool, settings: SettingsManager, permissions: PermissionsService
  ) async {
    guard isOn else {
      settings.meetingUseCalendarForNames = false
      return
    }
    await MeetingCalendarNames.turnOn(settings: settings, permissions: permissions)
  }

  static func openFolderPanel() async -> URL? {
    await MainRunLoopModal.runPanel {
      let panel = NSOpenPanel()
      let message = String(
        localized: "Choose the folder of your Obsidian vault.",
        comment: "Note app setup: the text at the top of the folder panel.")
      panel.message = message
      panel.prompt = String(
        localized: "Choose", comment: "Note app setup: the folder panel's confirm button.")
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      panel.allowsMultipleSelection = false
      return (panel, { response in response == .OK ? panel.url : nil })
    }
  }
}
