import EnviousWisprCore
import EnviousWisprNoteApps
import SwiftUI

/// The setup window of every notes app (#5652): the title, the app's own sections, the parts to
/// send, the calendar row, the sample note, an error and the buttons.
struct NoteAppSetupLayout<Place: View>: View {
  let app: NoteApp
  let title: LocalizedStringResource
  let turnOnTitle: LocalizedStringResource
  /// The app is on already, so the window changes it instead of turning it on.
  let isChange: Bool
  @Binding var parts: NoteParts
  let sample: MeetingNote?
  /// Why nothing was saved.
  let problem: String?
  let canSave: Bool
  /// Something is being made, so everything waits.
  var isWorking = false
  let turnOff: () -> Void
  let save: () -> Void
  /// Above the parts: where the notes go.
  @ViewBuilder let place: Place

  @Environment(\.dismiss) private var dismiss

  /// Room for the ring around a focused control, which a scroll view cuts off at its edge.
  private static var focusRing: CGFloat { 4 }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(title)
        .font(LanguageWindowFonts.title)
        .foregroundStyle(.stTextPrimary)
        .accessibilityAddTraits(.isHeader)
      HStack(alignment: .top, spacing: 24) {
        // Longer words or a problem can need more height than the window has.
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            place
            partsSection
            NoteAppCalendarSection()
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(Self.focusRing)
        }
        .scrollBounceBehavior(.basedOnSize)
        .padding(-Self.focusRing)
        .frame(width: 320)
        .disabled(isWorking)
        VStack(alignment: .leading, spacing: 8) {
          NoteAppSetupHeading(
            LocalizedStringResource(
              "How a note will look", comment: "Note app setup: heading above the sample note."))
          NoteSampleCard(
            app: app, title: NoteAppSetupModel.sampleTitle, date: NoteAppSetupModel.sampleDate,
            note: sample)
        }
        .frame(maxWidth: .infinity)
      }
      if let problem {
        InsetNotice(
          verbatim: problem, systemImage: "exclamationmark.triangle", tint: .stError
        ) { EmptyView() }
      }
      buttons
    }
    .noteAppSetupWindow()
  }

  private var partsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      NoteAppSetupHeading(
        LocalizedStringResource(
          "What to send", comment: "Note app setup: heading above the parts a note can have."))
      NoteAppTickRow(
        title: LocalizedStringResource(
          "AI summary", comment: "Note app setup: a part of the note that can be sent."),
        line: LocalizedStringResource(
          "With decisions and tasks.", comment: "Note app setup: what the AI summary part has."),
        isOn: $parts.summary)
      NoteAppTickRow(
        title: LocalizedStringResource(
          "Your notes", comment: "Note app setup: a part of the note that can be sent."),
        line: LocalizedStringResource(
          "What you typed during the meeting.", comment: "Note app setup: what Your notes has."),
        isOn: $parts.ownNotes)
      NoteAppTickRow(
        title: LocalizedStringResource(
          "Full transcript", comment: "Note app setup: a part of the note that can be sent."),
        line: LocalizedStringResource(
          "Every word, with speaker names.",
          comment: "Note app setup: what the full transcript has."),
        isOn: $parts.transcript)
      if parts.isEmpty {
        Text(
          "Choose at least one.",
          comment: "Note app setup: no part of the note is ticked, so it cannot be saved."
        )
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
      }
    }
  }

  private var buttons: some View {
    HStack(spacing: 8) {
      if isChange {
        Button(role: .destructive, action: turnOff) {
          EnviousButtonLabel(
            LocalizedStringResource(
              "Turn off", comment: "Note app setup: stop sending notes to this app."))
        }
        .settingsButton(isEnabled: !isWorking)
      }
      Spacer()
      Button {
        dismiss()
      } label: {
        EnviousButtonLabel("Cancel")
      }
      .settingsButton(isEnabled: !isWorking, shortcut: .cancelAction)
      Button(action: save) {
        EnviousButtonLabel(
          isChange
            ? LocalizedStringResource("Save", comment: "Note app setup: save the changes.")
            : turnOnTitle)
      }
      .settingsButton(.filled, isEnabled: canSave && !isWorking, shortcut: .defaultAction)
    }
  }
}

extension View {
  /// The size and the background of a setup window, and of a page that is shown in its place.
  func noteAppSetupWindow() -> some View {
    padding(20)
      .frame(width: 720, height: 700)
      .sunlitSheet()
  }
}

/// A heading inside a setup window.
struct NoteAppSetupHeading: View {
  private let title: LocalizedStringResource

  init(_ title: LocalizedStringResource) { self.title = title }

  var body: some View {
    Text(title)
      .font(.stRowLabel)
      .foregroundStyle(.stTextPrimary)
      .accessibilityAddTraits(.isHeader)
  }
}

/// One grey line under a section's row in a setup window.
struct NoteAppSetupLine: View {
  let text: String

  var body: some View {
    Text(verbatim: text)
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}
