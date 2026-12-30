import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// A summary drawn read-only from its lines (`readableBlocks`): headings
/// as the structured summary draws section titles, bullets with a bullet, paragraphs as body
/// text. Inline emphasis is kept; links are removed (`readable`).
/// Also draws both sides of the summary comparison sheet (#4611).
struct MeetingReadableSummary: View {
  let blocks: [ReadableBlock]

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.sm) {
      ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
        switch block {
        case .heading(let title):
          Text(verbatim: title.uppercased())
            .font(.stSectionHeader)
            .tracking(0.6)
            .foregroundStyle(.stAccent)
            .padding(.top, DesignSpacing.sm)
            .accessibilityAddTraits(.isHeader)
        case .bullet(let line):
          HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
            Text(verbatim: "•").foregroundStyle(.stTextSecondary).accessibilityHidden(true)
            lineText(line)
          }
        case .task(let done, let line):
          HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
            MeetingSummaryCheckbox(done: done)
            lineText(line)
          }
        case .paragraph(let line):
          lineText(line)
        case .gap:
          Color.clear.frame(height: DesignSpacing.xs)
        }
      }
    }
    .textSelection(.enabled)
  }

  private func lineText(_ line: String) -> some View {
    Text(Self.readable(line))
      .font(.stCardText)
      .foregroundStyle(.stTextBody)
      .fixedSize(horizontal: false, vertical: true)
  }

  /// One line of a summary drawn read-only: a heading (`#` to `######`), a bullet (`- `, `* `,
  /// `+ `), a task list item (`- [ ] `, `- [x] `, `- [X] `), a paragraph line, or a gap between
  /// paragraphs (UAT: the read mode showed the raw Markdown markers).
  enum ReadableBlock: Equatable {
    case heading(String)
    case bullet(String)
    case task(done: Bool, String)
    case paragraph(String)
    case gap
  }

  /// Parses a leading Markdown task marker (`[ ] `, `[x] `, `[X] `) strictly. Call only in
  /// task-list context (after stripping a list marker, or on a structured summary item).
  nonisolated static func taskMarker(_ text: String) -> (done: Bool, text: String)? {
    if text.hasPrefix("[ ] ") { return (false, String(text.dropFirst(4))) }
    if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") { return (true, String(text.dropFirst(4))) }
    return nil
  }

  /// The summary's lines as headings, bullets, tasks and paragraphs, markers removed, in order.
  /// Runs of blank lines become one gap; leading and trailing gaps are dropped.
  static func readableBlocks(_ markdown: String) -> [ReadableBlock] {
    var blocks: [ReadableBlock] = []
    for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      let block: ReadableBlock
      if line.isEmpty {
        block = .gap
      } else if let heading = headingText(line) {
        block = .heading(heading)
      } else if let marker = ["- ", "* ", "+ "].first(where: line.hasPrefix) {
        let rest = String(line.dropFirst(marker.count))
        if let task = taskMarker(rest.trimmingCharacters(in: .whitespaces)) {
          block = .task(done: task.done, task.text)
        } else {
          block = .bullet(rest)
        }
      } else {
        block = .paragraph(line)
      }
      if block == .gap, blocks.last == .gap || blocks.isEmpty { continue }
      blocks.append(block)
    }
    if blocks.last == .gap { blocks.removeLast() }
    return blocks
  }

  /// The text of a Markdown heading line (one to six `#`, then a space), or nil.
  private static func headingText(_ line: String) -> String? {
    let hashes = line.prefix { $0 == "#" }.count
    guard (1...6).contains(hashes) else { return nil }
    let rest = line.dropFirst(hashes)
    guard rest.first == " " else { return nil }
    return rest.trimmingCharacters(in: .whitespaces)
  }

  /// The summary's Markdown with inline emphasis kept and its lines as written; plain text when
  /// it does not parse. No run carries its own font, so the 14 pt body size holds.
  /// Links are removed: only View source, after validation, may lead anywhere.
  static func readable(_ markdown: String) -> AttributedString {
    var text =
      (try? AttributedString(
        markdown: markdown,
        options: AttributedString.MarkdownParsingOptions(
          interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(markdown)
    text.link = nil
    return text
  }
}

/// The structured summary: sections and items. View source appears only for an item whose
/// sources the validator accepted now and that still lead to a shown turn or an existing note;
/// "from your notes" only when every accepted source is a note.
struct MeetingAfterSummarySections: View {
  let meetingID: UUID
  let document: MeetingSummaryDocument
  let references: any MeetingSummaryReferencing
  let visibleTurnIDs: Set<String>
  let noteBlockIDs: Set<UUID>
  /// The meeting time of a source, for its link's words.
  let sourceMs: (MeetingAfterPresentation.SourceTarget) -> Int?
  let onViewSource: (MeetingAfterPresentation.SourceTarget) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      ForEach(document.sections) { section in
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          Text(verbatim: section.title.uppercased())
            .font(.stSectionHeader)
            .tracking(0.6)
            .foregroundStyle(.stAccent)
          ForEach(section.items) { item in
            itemRow(item)
          }
        }
      }
    }
  }

  private func itemRow(_ item: MeetingSummaryItem) -> some View {
    let sources = references.validatedSource(for: item.id, meetingID: meetingID)?.sources ?? []
    let target = MeetingAfterPresentation.sourceTarget(
      sources, visibleTurnIDs: visibleTurnIDs, noteBlockIDs: noteBlockIDs)
    let display = Self.displayItem(item.text)
    return HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
      switch display {
      case .task(let done, _):
        MeetingSummaryCheckbox(done: done)
      case .bullet:
        Text(verbatim: "•").foregroundStyle(.stTextSecondary).accessibilityHidden(true)
      }
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Group {
          switch display {
          case .task(_, let text):
            Text(MeetingReadableSummary.readable(text))
          case .bullet(let text):
            Text(verbatim: text)
          }
        }
        .font(.stCardText)
        .foregroundStyle(.stTextBody)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        // #4611 D12: one small link naming the place ("Your notes · 0:28", "Transcript · 0:00");
        // it shows and highlights the source and never starts playback.
        if let target {
          MeetingSourceLink(place: Self.place(target, ms: sourceMs(target))) {
            onViewSource(target)
          }
        } else if MeetingAfterPresentation.isFromNotes(sources) {
          Text(
            "from your notes",
            comment: "History meeting summary: the item came from the user's notes."
          )
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
        }
      }
    }
  }
}

extension MeetingAfterSummarySections {
  enum DisplayItem: Equatable {
    case bullet(String)
    case task(done: Bool, String)
  }

  /// Structured summary items already had their leading `- `, `* `, or `+ ` stripped by
  /// `MeetingSummaryReferences`, so a strict leading task marker marks a task row.
  nonisolated static func displayItem(_ text: String) -> DisplayItem {
    if let task = MeetingReadableSummary.taskMarker(text) {
      return .task(done: task.done, task.text)
    }
    return .bullet(text)
  }

  /// "Your notes · 0:28", "Transcript · 0:00", or the place alone when it has no time.
  static func place(_ target: MeetingAfterPresentation.SourceTarget, ms: Int?) -> String {
    let name =
      switch target {
      case .note:
        String(
          localized: "Your notes",
          comment: "History meeting summary: a source link's place, the notes.")
      case .turn:
        String(
          localized: "Transcript",
          comment: "History meeting summary: a source link's place, the transcript.")
      }
    guard let ms else { return name }
    return "\(name) · \(MeetingsPresentation.clock(ms: ms))"
  }
}

/// Read-only checkbox for task list items in summaries and compact list cards, matching
/// `MeetingAfterNotesPane` styling and existing VoiceOver labels.
struct MeetingSummaryCheckbox: View {
  let done: Bool

  var body: some View {
    Image(systemName: done ? "checkmark.square.fill" : "square")
      .font(.stCardText)
      .foregroundStyle(done ? Color.stAccent : Color.stTextSecondary)
      .accessibilityLabel(
        Text(
          done
            ? LocalizedStringResource(
              "Action item done",
              comment: "History meeting: VoiceOver label of a ticked action item's checkbox.")
            : LocalizedStringResource(
              "Action item not done",
              comment: "History meeting: VoiceOver label of an unticked action item's checkbox.")
        ))
  }
}

/// #4611 D12: a summary item's source, as one small secondary link with a chevron.
private struct MeetingSourceLink: View {
  let place: String
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: DesignSpacing.xxs) {
        Text(verbatim: place)
        Image(systemName: "chevron.right")
          .imageScale(.small)
          .accessibilityHidden(true)
      }
      .font(.stHelper)
      .foregroundStyle(hovering ? Color.stAccent : Color.stTextSecondary)
      .padding(.vertical, 2)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help(
      Text(
        "Show where this came from",
        comment: "History meeting summary: hover hint on a summary item's source link.")
    )
    .accessibilityLabel(
      Text(
        "Show source: \(place)",
        comment:
          "History meeting summary, VoiceOver: a source link. %@ is the place, like Your notes · 0:28."
      ))
  }
}
