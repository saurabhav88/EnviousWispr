import EnviousWisprServices
import SwiftUI

/// Sets up Obsidian, and changes or turns off the setup (#5652).
struct NoteAppSetupSheet: View {
  @Bindable var model: NoteAppSetupModel
  @Environment(\.dismiss) private var dismiss
  @Environment(SettingsManager.self) private var settings
  @Environment(PermissionsService.self) private var permissions
  @Environment(MeetingOnboardingModel.self) private var onboarding: MeetingOnboardingModel?
  @State private var askingCalendar = false

  var body: some View {
    NoteAppSetupLayout(
      title: NoteAppsCopy.setUpObsidian,
      turnOnTitle: LocalizedStringResource(
        "Turn on Obsidian", comment: "Note app setup: the button that turns Obsidian on."),
      isChange: model.isChange, parts: $model.parts, sample: model.sample,
      problem: model.saveFailed ? NoteAppsCopy.saveFailed : nil, canSave: model.canSave,
      turnOff: { if model.turnOff() { dismiss() } },
      save: { if model.save() { dismiss() } },
      place: { vaultSection },
      more: { calendarSection })
  }

  @ViewBuilder
  private var vaultSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      NoteAppSetupHeading(
        LocalizedStringResource(
          "Your vault",
          comment:
            "Note app setup: heading above the Obsidian vault (a folder) that gets the notes."
        ))
      if let vault = model.vault {
        NoteAppFolderField(name: vault.lastPathComponent, path: Self.shownPath(vault)) {
          changeControl
        }
      } else {
        NoteAppFolderField(
          name: String(
            localized: "No vault chosen", comment: "Note app setup: no vault is chosen yet."),
          path: ""
        ) { changeControl }
      }
      if let note = vaultLine { NoteAppSetupLine(text: note) }
    }
  }

  private var vaultLine: String? {
    if let folder = model.rejectedFolder {
      return String(
        localized: "“\(folder)” is not an Obsidian vault.",
        comment:
          "Note app setup: the folder the user picked has no Obsidian settings. The value is the folder's name."
      )
    }
    if model.vault == nil {
      return String(
        localized: "We did not find a vault. Choose the folder of your Obsidian vault.",
        comment: "Note app setup: Obsidian's list has no vault.")
    }
    if model.vaultIsMissing {
      return MeetingSendCopy.words(
        .vaultMissing, .init(app: .obsidian, place: "", action: nil, canChoosePlace: false),
        vaultName: model.vault?.lastPathComponent)
    }
    guard model.vaultWasFound else { return nil }
    return String(
      localized: "We found this vault on your Mac.",
      comment: "Note app setup: the vault came from Obsidian's own list.")
  }

  private var changeTitle: LocalizedStringResource {
    model.vault == nil
      ? LocalizedStringResource(
        "Choose folder…", comment: "Note app setup: button that opens a folder panel.")
      : LocalizedStringResource(
        "Change…", comment: "Note app setup: button that changes the vault.")
  }

  @ViewBuilder
  private var changeControl: some View {
    if model.hasOtherVaults && model.vault != nil {
      SettingsMenuPicker(
        title: String(
          localized: "Your vault",
          comment:
            "Note app setup: heading above the Obsidian vault (a folder) that gets the notes."
        ),
        selection: vaultChoice, valueLabel: String(localized: changeTitle)
      ) {
        ForEach(model.menuVaults, id: \.self) { vault in
          Text(verbatim: vault.lastPathComponent).tag(vault.path(percentEncoded: false))
        }
        Text(
          "Choose another folder…",
          comment: "Note app setup: the last choice in the vault menu; it opens a folder panel."
        )
        .tag("")
      }
      .accessibilityLabel(
        Text(
          "Change vault",
          comment: "VoiceOver: the menu that changes which Obsidian vault gets the notes."))
    } else {
      Button {
        Task { await model.chooseAnotherFolder() }
      } label: {
        EnviousButtonLabel(changeTitle)
      }
      .settingsButton(isEnabled: true)
    }
  }

  /// The empty tag is "Choose another folder".
  private var vaultChoice: Binding<String> {
    Binding(
      get: { model.vault?.path(percentEncoded: false) ?? "" },
      set: { path in
        if let vault = model.menuVaults.first(where: { $0.path(percentEncoded: false) == path }) {
          model.select(vault)
        } else {
          Task { await model.chooseAnotherFolder() }
        }
      })
  }

  /// The calendar setting and permission of EnviousMeet. It changes at once, not at Save.
  private var calendarSection: some View {
    let row = NoteAppSetupModel.calendarRow(
      permissions.calendarStatus, usesCalendar: settings.meetingUseCalendarForNames)
    return VStack(alignment: .leading, spacing: 8) {
      NoteAppSetupHeading(
        LocalizedStringResource(
          "Recognize clients",
          comment: "Note app setup: heading above the calendar row."))
      HStack(spacing: 10) {
        SettingsRowIcon(systemName: "person.2")
        VStack(alignment: .leading, spacing: 2) {
          Text(NoteAppSetupModel.calendarTitle)
            .font(.stRowLabel)
            .foregroundStyle(.stTextPrimary)
          Text(
            "Also names your meetings and notes who was invited.",
            comment: "Note app setup: the line under Use my calendar."
          )
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
          if row == .openSettings {
            Text(
              "Calendar access denied",
              comment: "EnviousMeet page: macOS does not let EnviousWispr read the calendar."
            ).settingsHelperCopy()
          }
          if row == .unavailable { PermissionUnavailableLine() }
        }
        .accessibilityElement(children: .combine)
        Spacer(minLength: 8)
        calendarControl(row)
      }
      .padding(12)
      .background(.sunlitCard(.stSectionBg))
      .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
      .overlay(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
          .strokeBorder(Color.stDivider, lineWidth: 1))
    }
  }

  @ViewBuilder
  private func calendarControl(_ row: NoteAppSetupModel.CalendarRow) -> some View {
    switch row {
    case .toggle(let isOn):
      Toggle("", isOn: Binding(get: { isOn }, set: { setCalendar($0) }))
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle())
        .fixedSize()
        .disabled(askingCalendar)
        .accessibilityLabel(Text(NoteAppSetupModel.calendarTitle))
    case .allow:
      Button {
        setCalendar(true)
      } label: {
        EnviousButtonLabel(
          LocalizedStringResource(
            "Allow", comment: "Note app setup: button that asks macOS for calendar access."))
      }
      .settingsButton(isEnabled: !askingCalendar)
    case .openSettings:
      PermissionRequestButton(
        spoken: LocalizedStringResource(
          "Request calendar access",
          comment:
            "EnviousMeet page: what VoiceOver says for the calendar's Request Access button.")
      ) { permissions.openCalendarSettings() }
    case .unavailable:
      EmptyView()
    }
  }

  private func setCalendar(_ isOn: Bool) {
    guard !askingCalendar else { return }
    onboarding?.noteCalendarNamesChoice()
    askingCalendar = true
    Task {
      await NoteAppSetupModel.setCalendar(isOn, settings: settings, permissions: permissions)
      askingCalendar = false
    }
  }

  /// "Documents/Work" for a folder in the home folder, else the whole path.
  static func shownPath(_ url: URL) -> String {
    var path = url.path(percentEncoded: false)
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    var home = URL.homeDirectory.path(percentEncoded: false)
    if !home.hasSuffix("/") { home += "/" }
    return path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
  }
}
