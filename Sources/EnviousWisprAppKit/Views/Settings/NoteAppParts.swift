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

/// The folder a setup uses: a folder icon, its name, its path and one button to change it.
struct NoteAppFolderField<Trailing: View>: View {
  let name: String
  let path: String
  @ViewBuilder let trailing: Trailing

  var body: some View {
    HStack(spacing: 10) {
      SettingsRowIcon(systemName: "folder")
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: name)
          .font(.stRowLabel)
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

/// A sample of the note, drawn from the same value that the real note is made from.
struct NoteSampleCard: View {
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
        properties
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
        Image(systemName: done ? "checkmark.square" : "square")
          .foregroundStyle(.stTextSecondary)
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
