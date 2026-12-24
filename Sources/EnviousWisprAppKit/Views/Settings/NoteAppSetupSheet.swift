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
    VStack(alignment: .leading, spacing: 16) {
      Text("Set up Obsidian", comment: "Note app setup: the title of the Obsidian setup window.")
        .font(LanguageWindowFonts.title)
        .foregroundStyle(.stTextPrimary)
        .accessibilityAddTraits(.isHeader)
      HStack(alignment: .top, spacing: 24) {
        VStack(alignment: .leading, spacing: 16) {
          vaultSection
          partsSection
          calendarSection
          Spacer(minLength: 0)
        }
        .frame(width: 320)
        VStack(alignment: .leading, spacing: 8) {
          heading(
            LocalizedStringResource(
              "How a note will look", comment: "Note app setup: heading above the sample note."))
          NoteSampleCard(
            title: NoteAppSetupModel.sampleTitle, date: NoteAppSetupModel.sampleDate,
            note: model.sample)
        }
        .frame(maxWidth: .infinity)
      }
      if model.saveFailed {
        InsetNotice(
          verbatim: NoteAppsCopy.saveFailed,
          systemImage: "exclamationmark.triangle", tint: .stError
        ) { EmptyView() }
      }
      buttons
    }
    .padding(20)
    .frame(width: 720, height: 660)
    .sunlitSheet()
  }

  private func heading(_ title: LocalizedStringResource) -> some View {
    Text(title)
      .font(.stRowLabel)
      .foregroundStyle(.stTextPrimary)
      .accessibilityAddTraits(.isHeader)
  }

  @ViewBuilder
  private var vaultSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      heading(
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
      if let note = vaultLine {
        Text(verbatim: note)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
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

  private var partsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      heading(
        LocalizedStringResource(
          "What to send", comment: "Note app setup: heading above the parts a note can have."))
      NoteAppTickRow(
        title: LocalizedStringResource(
          "AI summary", comment: "Note app setup: a part of the note that can be sent."),
        line: LocalizedStringResource(
          "With decisions and tasks.", comment: "Note app setup: what the AI summary part has."),
        isOn: $model.parts.summary)
      NoteAppTickRow(
        title: LocalizedStringResource(
          "Your notes", comment: "Note app setup: a part of the note that can be sent."),
        line: LocalizedStringResource(
          "What you typed during the meeting.", comment: "Note app setup: what Your notes has."),
        isOn: $model.parts.ownNotes)
      NoteAppTickRow(
        title: LocalizedStringResource(
          "Full transcript", comment: "Note app setup: a part of the note that can be sent."),
        line: LocalizedStringResource(
          "Every word, with speaker names.",
          comment: "Note app setup: what the full transcript has."),
        isOn: $model.parts.transcript)
      if model.parts.isEmpty {
        Text(
          "Choose at least one.",
          comment: "Note app setup: no part of the note is ticked, so it cannot be saved."
        )
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
      }
    }
  }

  /// The calendar setting and permission of EnviousMeet. It changes at once, not at Save.
  private var calendarSection: some View {
    let row = NoteAppSetupModel.calendarRow(
      permissions.calendarStatus, usesCalendar: settings.meetingUseCalendarForNames)
    return VStack(alignment: .leading, spacing: 8) {
      heading(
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

  private var buttons: some View {
    HStack(spacing: 8) {
      if model.isChange {
        Button {
          if model.turnOff() { dismiss() }
        } label: {
          EnviousButtonLabel(
            LocalizedStringResource(
              "Turn off", comment: "Note app setup: stop sending notes to this app."))
        }
        .settingsButton(.quiet, isEnabled: true)
      }
      Spacer()
      Button {
        dismiss()
      } label: {
        EnviousButtonLabel("Cancel")
      }
      .settingsButton(isEnabled: true, shortcut: .cancelAction)
      Button {
        if model.save() { dismiss() }
      } label: {
        EnviousButtonLabel(
          model.isChange
            ? LocalizedStringResource("Save", comment: "Note app setup: save the changes.")
            : LocalizedStringResource(
              "Turn on Obsidian", comment: "Note app setup: the button that turns Obsidian on."))
      }
      .settingsButton(.filled, isEnabled: model.canSave, shortcut: .defaultAction)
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
