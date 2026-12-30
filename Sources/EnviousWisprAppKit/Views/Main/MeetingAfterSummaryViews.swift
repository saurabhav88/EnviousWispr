import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import SwiftUI

/// A summary drawn read-only from its lines (`readableBlocks`): headings
/// as the structured summary draws section titles, bullets with a bullet, paragraphs as body
/// text. Inline emphasis is kept; links are removed (`readable`).
/// Also draws both sides of the summary comparison sheet (#4611).
struct MeetingReadableSummary: View {
  let blocks: [ReadableBlock]
  var onToggleTask: ((Int) -> Void)? = nil
  var onLookupSource: ((String, String) -> Void)? = nil
  var lookupFeedback: ((String) -> (text: String, isMatch: Bool)?)? = nil
  @State private var hoveredRow: Int? = nil
  @FocusState private var focusedRow: Int?

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.sm) {
      ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
        let rowKey = "readable:\(index)"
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
            VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
              lineText(line)
              feedbackPill(for: rowKey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailingLookupButton(rowKey: rowKey, claim: line, row: index)
          }
          .onHover { hovering in
            if hovering { hoveredRow = index } else if hoveredRow == index { hoveredRow = nil }
          }
        case .task(let done, let line, let lineIndex):
          HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
            MeetingSummaryCheckbox(
              done: done, onToggle: onToggleTask.map { toggle in { toggle(lineIndex) } })
            VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
              lineText(line)
              feedbackPill(for: rowKey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailingLookupButton(rowKey: rowKey, claim: line, row: index)
          }
          .onHover { hovering in
            if hovering { hoveredRow = index } else if hoveredRow == index { hoveredRow = nil }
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

  @ViewBuilder
  private func feedbackPill(for rowKey: String) -> some View {
    if let feedback = lookupFeedback?(rowKey) {
      Text(verbatim: feedback.text)
        .font(.stHelper)
        .foregroundStyle(feedback.isMatch ? Color.stAccent : Color.stTextSecondary)
    }
  }

  @ViewBuilder
  private func trailingLookupButton(rowKey: String, claim: String, row: Int) -> some View {
    if let onLookupSource {
      let revealed = hoveredRow == row || focusedRow == row || lookupFeedback?(rowKey) != nil
      Button {
        onLookupSource(rowKey, claim)
      } label: {
        Text("View source", comment: "History meeting summary: on-demand approximate source lookup button.")
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }
      .buttonStyle(.plain)
      .focused($focusedRow, equals: row)
      .opacity(revealed ? 1 : 0.001)
      .accessibilityLabel(
        Text("View source", comment: "History meeting summary: on-demand approximate source lookup button."))
    }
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
    case task(done: Bool, String, lineIndex: Int)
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
    for (rawIndex, raw) in markdown.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      let line = raw.trimmingCharacters(in: .whitespaces)
      let block: ReadableBlock
      if line.isEmpty {
        block = .gap
      } else if let heading = headingText(line) {
        block = .heading(heading)
      } else if let marker = ["- ", "* ", "+ "].first(where: line.hasPrefix) {
        let rest = String(line.dropFirst(marker.count))
        if let task = taskMarker(rest.trimmingCharacters(in: .whitespaces)) {
          block = .task(done: task.done, task.text, lineIndex: rawIndex)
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
  var summaryMarkdown: String? = nil
  var onToggleTask: ((Int) -> Void)? = nil
  var onLookupSource: ((String, String) -> Void)? = nil
  var lookupFeedback: ((String) -> (text: String, isMatch: Bool)?)? = nil
  @State private var hoveredItemID: UUID? = nil
  @FocusState private var focusedItemID: UUID?

  private var taskLineIndicesByItemID: [UUID: Int] {
    guard let summaryMarkdown else { return [:] }
    let matrix = MeetingSummaryReferences.itemLineIndices(in: summaryMarkdown)
    guard matrix.count == document.sections.count else { return [:] }
    var map: [UUID: Int] = [:]
    for (sIdx, section) in document.sections.enumerated() {
      guard matrix[sIdx].count == section.items.count else { continue }
      for (iIdx, item) in section.items.enumerated() {
        let rawLine = matrix[sIdx][iIdx]
        // Only wire toggle when the shared checkbox parser recognizes this exact raw line.
        if MeetingSummaryCheckboxes.isDone(in: summaryMarkdown, lineIndex: rawLine) != nil {
          map[item.id] = rawLine
        }
      }
    }
    return map
  }

  var body: some View {
    let lineMap = taskLineIndicesByItemID
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      ForEach(document.sections) { section in
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          Text(verbatim: section.title.uppercased())
            .font(.stSectionHeader)
            .tracking(0.6)
            .foregroundStyle(.stAccent)
          ForEach(section.items) { item in
            itemRow(item, lineIndex: lineMap[item.id])
          }
        }
      }
    }
  }

  private func itemRow(_ item: MeetingSummaryItem, lineIndex: Int?) -> some View {
    let sources = references.validatedSource(for: item.id, meetingID: meetingID)?.sources ?? []
    let target = MeetingAfterPresentation.sourceTarget(
      sources, visibleTurnIDs: visibleTurnIDs, noteBlockIDs: noteBlockIDs)
    let display = Self.displayItem(item.text)
    let rowKey = "item:\(item.id.uuidString)"
    let hasVerifiedLink = target != nil || MeetingAfterPresentation.isFromNotes(sources)
    let claimText: String = {
      switch display {
      case .task(_, let text): return text
      case .bullet(let text): return text
      }
    }()
    return HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
      switch display {
      case .task(let done, _):
        let liveDone = Self.resolvedTaskDone(
          fallbackDone: done, summaryMarkdown: summaryMarkdown, lineIndex: lineIndex)
        let action: (() -> Void)? = lineIndex.flatMap { idx in
          onToggleTask.map { toggle in { toggle(idx) } }
        }
        MeetingSummaryCheckbox(done: liveDone, onToggle: action)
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
        // validated links always win over approximate lookup.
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
        } else if let feedback = lookupFeedback?(rowKey) {
          Text(verbatim: feedback.text)
            .font(.stHelper)
            .foregroundStyle(feedback.isMatch ? Color.stAccent : Color.stTextSecondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if !hasVerifiedLink, let onLookupSource {
        let revealed = hoveredItemID == item.id || focusedItemID == item.id || lookupFeedback?(rowKey) != nil
        Button {
          onLookupSource(rowKey, claimText)
        } label: {
          Text("View source", comment: "History meeting summary: on-demand approximate source lookup button.")
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }
        .buttonStyle(.plain)
        .focused($focusedItemID, equals: item.id)
        .opacity(revealed ? 1 : 0.001)
        .accessibilityLabel(
          Text("View source", comment: "History meeting summary: on-demand approximate source lookup button."))
      }
    }
    .onHover { hovering in
      if hovering { hoveredItemID = item.id } else if hoveredItemID == item.id { hoveredItemID = nil }
    }
  }
}

extension MeetingAfterSummarySections {
  enum DisplayItem: Equatable {
    case bullet(String)
    case task(done: Bool, String)
  }

  /// Reads the live checked state from `summaryMarkdown` so toggled validated summaries show
  /// the current checkbox state while `document` keeps its original text for citation matching.
  nonisolated static func resolvedTaskDone(
    fallbackDone: Bool, summaryMarkdown: String?, lineIndex: Int?
  ) -> Bool {
    guard let summaryMarkdown, let lineIndex else { return fallbackDone }
    return MeetingSummaryCheckboxes.isDone(in: summaryMarkdown, lineIndex: lineIndex) ?? fallbackDone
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
  var onToggle: (() -> Void)? = nil

  private var labelText: Text {
    Text(
      done
        ? LocalizedStringResource(
          "Action item done",
          comment: "History meeting: VoiceOver label of a ticked action item's checkbox.")
        : LocalizedStringResource(
          "Action item not done",
          comment: "History meeting: VoiceOver label of an unticked action item's checkbox.")
    )
  }

  private var icon: some View {
    Image(systemName: done ? "checkmark.square.fill" : "square")
      .font(.stCardText)
      .foregroundStyle(done ? Color.stAccent : Color.stTextSecondary)
  }

  var body: some View {
    if let onToggle {
      Button(action: onToggle) {
        icon
      }
      .buttonStyle(.plain)
      .accessibilityLabel(labelText)
      .accessibilityAddTraits(.isButton)
    } else {
      icon
        .accessibilityLabel(labelText)
    }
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
