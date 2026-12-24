import EnviousWisprServices
import SwiftUI

/// "Use my calendar" in the setup window of every notes app (#5652): the calendar setting and
/// permission of EnviousMeet, which find the client of a meeting. It changes at once, not at Save.
struct NoteAppCalendarSection: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(PermissionsService.self) private var permissions
  @Environment(MeetingOnboardingModel.self) private var onboarding: MeetingOnboardingModel?
  @State private var askingCalendar = false

  var body: some View {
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
}
