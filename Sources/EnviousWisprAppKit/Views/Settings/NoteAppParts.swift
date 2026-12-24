import EnviousWisprCore
import EnviousWisprNoteApps
import SwiftUI

/// One thing to include: a tick box, its title and one grey line (#5652).
struct NoteAppTickRow: View {
  let title: LocalizedStringResource
  let line: LocalizedStringResource
  @Binding var isOn: Bool

  var body: some View {
    Toggle(isOn: $isOn) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
        Text(line)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .toggleStyle(.checkbox)
    .tint(Color.stAccent)
  }
}

/// The folder or page a setup uses: an icon, its name, its path and one button to change it.
struct NoteAppFolderField<Trailing: View>: View {
  let name: String
  let path: String
  var icon = "folder"
  var nameFont = Font.stRowLabel
  @ViewBuilder let trailing: Trailing

  var body: some View {
    HStack(spacing: 10) {
      SettingsRowIcon(systemName: icon)
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: name)
          .font(nameFont)
          .foregroundStyle(.stTextPrimary)
          .fixedSize(horizontal: false, vertical: true)
        if !path.isEmpty {
          Text(verbatim: path)
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
            .lineLimit(2)
            .truncationMode(.middle)
        }
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 8)
      trailing
    }
    .padding(12)
    .background(.sunlitCard(.stSectionBg))
    .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(Color.stDivider, lineWidth: 1))
  }
}

/// The folder of one app's notes with its Change menu, and the row that names a new folder.
/// The send pop-up and the client's edit window both use it (#5652). The owner loads the list
/// and keeps the choices.
struct NoteAppPlaceField: View {
  let app: NoteApp
  /// As the list has it, with the name that it has now.
  let place: NotePlace
  /// A new folder that is shown instead of `place`. It is made beside `place`.
  var startsNew: String?
  @Binding var list: MeetingSendPopover.FolderList
  @Binding var chosen: NotePlace?
  /// Not nil while a new folder is being named.
  @Binding var newName: String?
  @Binding var problem: String?
  @Binding var working: Bool
  let makePlace: @MainActor (String, NotePlace) async -> Result<NotePlace, NoteSendFailure>
  let failed: @MainActor (NoteSendFailure) -> Void

  @FocusState private var nameFocused: Bool

  private var places: [NotePlace]? {
    if case .found(let places) = list { places } else { nil }
  }

  private var isNewFolder: Bool {
    if startsNew != nil { return true }
    guard let places else { return false }
    return MeetingSendPopover.isNew(place, among: places)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      placeRow
      if newName != nil { newFolderRow }
    }
  }

  private var placeRow: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      Text(verbatim: MeetingSendCopy.placeLabel(app))
        .font(.stRowLabel)
        .foregroundStyle(.stTextPrimary)
      NoteAppFolderField(
        name: startsNew ?? MeetingSendPopover.name(of: place, among: places ?? []),
        path: isNewFolder ? MeetingSendCopy.newPlaceTag(app) : "",
        icon: app == .notion ? "doc.text" : "folder"
      ) { changeMenu }
    }
  }

  /// The Mac's own menu under a button, drawn as `SettingsMenuPicker` draws its button.
  private var changeMenu: some View {
    Menu {
      Picker(
        selection: Binding<NotePlace?>(
          get: { startsNew == nil ? place : nil },
          set: {
            guard let picked = $0 else { return }
            chosen = picked
            newName = nil
            problem = nil
          })
      ) {
        ForEach(places ?? [], id: \.self) {
          Text(verbatim: MeetingSendPopover.name(of: $0, among: places ?? []))
            .tag(Optional($0))
        }
      } label: {
        Text(verbatim: MeetingSendCopy.change)
      }
      .pickerStyle(.inline)
      .labelsHidden()
      Divider()
      Button(MeetingSendCopy.newPlaceItem(app)) {
        newName = ""
        problem = nil
        nameFocused = true
      }
    } label: {
      EnviousButtonLabel(verbatim: MeetingSendCopy.change)
        .modifier(
          EnviousButtonFace(
            emphasis: .quiet, shape: .roundedRect, size: .regular, paintsEnabled: true))
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(.plain)
    .fixedSize()
  }

  private var newFolderRow: some View {
    HStack(spacing: DesignSpacing.md) {
      TextField(
        MeetingSendCopy.newPlaceName(app),
        text: Binding(get: { newName ?? "" }, set: { newName = $0 })
      )
      .settingsFieldChrome(focused: $nameFocused)
      .focused($nameFocused)
      .onSubmit(createFolder)
      Button(action: createFolder) {
        EnviousButtonLabel(verbatim: MeetingSendCopy.createPlaceButton)
      }
      .settingsButton(.outlined, isEnabled: canCreate)
      .disabled(!canCreate)
    }
  }

  private var canCreate: Bool {
    !working && !(newName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func createFolder() {
    guard canCreate, let name = newName else { return }
    working = true
    Task {
      switch await makePlace(name, place) {
      case .success(let made):
        chosen = made
        if let places { list = .found(MeetingSendPopover.adding(made, to: places)) }
        newName = nil
        problem = nil
      case .failure(let reason): failed(reason)
      }
      working = false
    }
  }
}

/// A sample of the note, drawn from the same value that the real note is made from, and written the
/// way its app gets it (`ObsidianNoteText`, `NotionNoteText`, `AppleNotesText`).
struct NoteSampleCard: View {
  let app: NoteApp
  let title: String
  let date: Date
  let note: MeetingNote?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 8) {
        Text(verbatim: note?.title ?? title)
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
        switch app {
        case .obsidian: properties
        case .notion, .appleNotes: dayAndPeople
        }
        ForEach(Array((note?.blocks ?? []).enumerated()), id: \.offset) { _, block in
          row(block)
        }
      }
      .font(.stBody)
      .foregroundStyle(.stTextPrimary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(16)
    }
    .background(.sunlitCard(.stSectionBg))
    .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(Color.stDivider, lineWidth: 1))
  }

  /// The names of the properties are the file's own, so they are not translated.
  private var properties: some View {
    Grid(alignment: .topLeading, horizontalSpacing: 24, verticalSpacing: 4) {
      GridRow {
        Text(verbatim: "date").foregroundStyle(.stTextSecondary)
        Text(verbatim: date.formatted(.iso8601.year().month().day()))
      }
      if let people = note?.people {
        GridRow {
          Text(verbatim: "people").foregroundStyle(.stTextSecondary)
          Text(verbatim: people.names.joined(separator: ", "))
            .foregroundStyle(people.wereInTheCall ? Color.stAccent : Color.stTextPrimary)
        }
      }
    }
  }

  /// Two plain lines above the text.
  @ViewBuilder
  private var dayAndPeople: some View {
    Text(verbatim: date.formatted(date: .long, time: .omitted))
    if let people = note?.people {
      Text(verbatim: "\(people.heading): \(people.names.joined(separator: ", "))")
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder
  private func row(_ block: MeetingNote.Block) -> some View {
    switch block {
    case .heading(_, let text):
      Text(Self.attributed(text))
        .font(.stRowLabel)
        .padding(.top, 4)
        .accessibilityAddTraits(.isHeader)
    case .paragraph(let text):
      Text(Self.attributed(text))
        .fixedSize(horizontal: false, vertical: true)
    case .bullet(let depth, let text):
      item(depth: depth, text: text) { Text(verbatim: "\u{2022}") }
    case .numbered(let depth, let number, let text):
      item(depth: depth, text: text) { Text(verbatim: "\(number).") }
    case .task(let depth, let done, let text):
      item(depth: depth, text: text) {
        // Apple Notes takes no checklist from another app, so its tasks are a plain list.
        if app == .appleNotes {
          Text(verbatim: "\u{2022}")
        } else {
          Image(systemName: done ? "checkmark.square" : "square")
            .foregroundStyle(.stTextSecondary)
        }
      }
    }
  }

  private func item<Mark: View>(
    depth: Int, text: MeetingNote.Text, @ViewBuilder mark: () -> Mark
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      mark()
      Text(Self.attributed(text))
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.leading, CGFloat(depth) * 16)
    .accessibilityElement(children: .combine)
  }

  static func attributed(_ text: MeetingNote.Text) -> AttributedString {
    switch text {
    case .plain(let plain):
      return AttributedString(plain)
    case .markdown(let markdown):
      let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace)
      return (try? AttributedString(markdown: markdown, options: options))
        ?? AttributedString(markdown)
    }
  }
}
