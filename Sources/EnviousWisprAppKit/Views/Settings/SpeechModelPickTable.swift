import EnviousWisprCore
import SwiftUI

/// Where a status line reserved room for the inline "Remove a model" link.
private struct PickRemoveLinkKey: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

/// #5509: where a row reserved room for its language count and the ? beside it.
private struct PickLanguageTargetKey: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

/// #5509: what the ? beside a model's language count opens: its title, then the languages the
/// app offers for it, one per line, in a list of its own height that scrolls. Read-only.
private struct SpeechModelLanguageList: View {
  let title: String
  let entries: [LanguageCatalog.Entry]

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      Text(verbatim: title)
        .font(.stRowLabel)
        .foregroundStyle(Color.stTextPrimary)
      ScrollView {
        LazyVStack(alignment: .leading, spacing: DesignSpacing.sm) {
          ForEach(entries, id: \.code) { entry in
            Text(verbatim: LanguageCatalog.lockDisplayName(for: entry))
              .font(.stBody)
              .foregroundStyle(Color.stTextPrimary)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
      .frame(height: SpeechModelChoice.Layout.languageListHeight)
    }
    .frame(width: SpeechModelChoice.Layout.languageListWidth, alignment: .leading)
  }
}

/// Lays its content out at exactly the width offered and reports that width, so content wider
/// than the offer can never feed back into its own measurement.
private struct OfferedWidthLayout: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let content = subviews.first else { return .zero }
    let width = proposal.width ?? content.sizeThatFits(.unspecified).width
    let height = content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
      .height
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
  }
}

private struct OfferedWidth: ViewModifier {
  @Binding var width: CGFloat

  func body(content: Content) -> some View {
    OfferedWidthLayout { content }
      .background(
        GeometryReader { proxy in
          Color.clear
            .onAppear { width = proxy.size.width }
            .onChange(of: proxy.size.width) { _, new in width = new }
        })
  }
}

/// Two views on one line, the first at the leading edge and the second at the trailing edge,
/// when both fit at their natural widths; else the second goes under the first.
private struct OneLineOrStacked: Layout {
  var spacing: CGFloat
  var lineSpacing: CGFloat

  private func fitsOneLine(_ width: CGFloat?, _ sizes: [CGSize]) -> Bool {
    guard let width else { return true }
    return sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(sizes.count - 1, 0)) <= width
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
    if fitsOneLine(proposal.width, ideal) {
      let width = proposal.width ?? ideal.map(\.width).reduce(spacing, +)
      return CGSize(width: width, height: ideal.map(\.height).max() ?? 0)
    }
    let width = proposal.width ?? 0
    let heights = subviews.map {
      $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
    }
    return CGSize(
      width: width,
      height: heights.reduce(0, +) + lineSpacing * CGFloat(max(heights.count - 1, 0)))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
    if fitsOneLine(bounds.width, ideal) {
      for (index, subview) in subviews.enumerated() {
        let x = index == 0 ? bounds.minX : bounds.maxX - ideal[index].width
        subview.place(
          at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
          proposal: ProposedViewSize(ideal[index]))
      }
      return
    }
    var y = bounds.minY
    for subview in subviews {
      let proposal = ProposedViewSize(width: bounds.width, height: nil)
      let height = subview.sizeThatFits(proposal).height
      subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: proposal)
      y += height + lineSpacing
    }
  }
}

/// #5414: the speech model table every screen that picks a model shows (Dictation Settings and
/// EnviousMeet's model card, Transcribe a File's speech model page), in both modes. A column
/// header, then one row per model: radio (or the download mark), icon, name with its strength,
/// the time, Languages and Size, and at the right a row's one control while it needs one; under
/// the rows, the line that says what the time is, with the caller's trailing part. A press
/// anywhere on a row runs the row's step; the right-hand control is a separate button over the
/// row. Remove a model keeps the grid with the Size column alone and a red Remove at the right.
///
/// It reads no settings, no library and no delivery state: the caller hands in the rows and one
/// closure per action, so a test renders every state.
struct SpeechModelPickTable<Footer: View>: View {
  typealias Item = SpeechModelChoice.Item
  typealias Columns = SpeechModelChoice.Layout.Columns
  typealias Column = SpeechModelTable.Column

  let items: [Item]
  var mode: SpeechModelChoice.Mode = .choose
  let actions: SpeechModelChoice.Actions
  /// Each row's Settings Map place, so a search result lands on its row. Nil where the list is
  /// not a Settings search place.
  var mapID: ((SpeechModelID) -> SettingsMapID)? = nil
  let time: SpeechModelTable.TimeColumn
  /// The trailing part of the line under the rows (what the models take, Remove a model).
  @ViewBuilder var footer: Footer

  @State private var width: CGFloat = 0

  private var columns: Columns {
    SpeechModelChoice.Layout.columns(
      forListWidth: width, needsRight: SpeechModelChoice.needsRight(items, mode: mode),
      timeBars: mode == .choose && time.showsBars)
  }

  var body: some View {
    let columns = columns
    let selected = items.firstIndex { $0.install == .inUse && mode == .choose }
    VStack(alignment: .leading, spacing: 0) {
      header(columns)
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
          // No rule beside the outlined row in use; its outline is its edge.
          if index > 0 {
            Divider().overlay(Color.stDivider)
              .padding(.horizontal, SettingsLayout.rowPaddingH)
              .opacity(selected == index || selected == index - 1 ? 0 : 1)
          }
          row(item, columns: columns)
        }
      }
      // The rows read as one choice.
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text("Speech model"))
      if mode == .choose { noteLine }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // The columns follow the width the card offers. That width is measured on a container
    // that always takes exactly the offer, never on the rows: their fixed columns would
    // otherwise keep a narrowed window at the wider size they were laid out for.
    .modifier(OfferedWidth(width: $width))
  }

  // MARK: - Header

  private func header(_ columns: Columns) -> some View {
    let shown = SpeechModelChoice.columns(mode)
    return HStack(alignment: .bottom, spacing: 0) {
      Color.clear.frame(width: columns.lead, height: 0)
      Text(SpeechModelTable.modelHeading)
        .lineLimit(1)
        .frame(width: columns.name, alignment: .leading)
      Color.clear.frame(width: SpeechModelChoice.Layout.gap, height: 0)
      ForEach(Column.allCases, id: \.self) { column in
        Group {
          if shown.contains(column) {
            Text(SpeechModelTable.heading(column, time: time, narrow: columns.timeBar == 0))
              .multilineTextAlignment(.center)
              .lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
          } else {
            Color.clear.frame(height: 0)
          }
        }
        // Over a bar the heading starts where the bar starts.
        .frame(
          width: columns.width(of: column),
          alignment: column == .time && columns.timeBar > 0 ? .leading : .center)
      }
      if columns.right > 0 {
        Color.clear.frame(width: columns.right + SpeechModelChoice.Layout.gap, height: 0)
      }
      Spacer(minLength: 0)
    }
    .font(.stHelper)
    .foregroundStyle(Color.stTextSecondary)
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.top, SettingsPR1Layout.rowPaddingV)
    .padding(.bottom, SettingsPR1Layout.rowPaddingV / 2)
    .accessibilityHidden(true)
  }

  // MARK: - Row

  @ViewBuilder
  private func row(_ item: Item, columns: Columns) -> some View {
    let isInUse = item.install == .inUse && mode == .choose
    let right = SpeechModelChoice.right(
      for: item.install, mode: mode, leftovers: item.leftovers, upgrade: item.upgrade)
    let status = SpeechModelChoice.status(
      for: item, mode: mode, offersRemoveAModel: actions.removeAModel != nil)
    let action = SpeechModelChoice.rowAction(
      for: item.install, mode: mode, leftovers: item.leftovers)
    let dimmed = mode == .remove && right == .nothing
    let shape = RoundedRectangle(cornerRadius: SettingsHover.rowRadius, style: .continuous)
    Button {
      if let action {
        actions.perform(action, on: item.row.model)
      } else if isInUse {
        actions.selectInUse?()
      }
    } label: {
      rowLabel(item, status: status, columns: columns, right: right)
        .settingsHoverRow(isEnabled: !isInUse && action != nil)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    // A remove-mode row with nothing to remove is the only disabled row; the row in use stays
    // enabled so VoiceOver still reaches it.
    .disabled(dimmed)
    .settingsArrivalFocusControl()
    .accessibilityElement(children: .combine)
    .accessibilityLabel(item.row.name)
    .accessibilityValue(
      SpeechModelChoice.accessibilityValue(
        for: item, mode: mode, time: time, offersRemoveAModel: actions.removeAModel != nil,
        closesOnPress: actions.selectInUse != nil)
    )
    .accessibilityAddTraits(isInUse ? [.isButton, .isSelected] : .isButton)
    .background {
      if isInUse {
        shape.fill(Color.stAccentLight)
          .overlay(shape.strokeBorder(Color.stAccentSolid, lineWidth: 1.5))
          .padding(.horizontal, DesignSpacing.sm)
          .allowsHitTesting(false)
      }
    }
    // The row's control is a SIBLING of the row's button, over the room the row left for it.
    .overlay(alignment: columns.rightBelow ? .bottomTrailing : .trailing) {
      if right != .nothing {
        rightControl(right, model: item.row.model, name: item.row.name)
          .frame(width: columns.rightBelow ? nil : columns.right, alignment: .trailing)
          .padding(.trailing, SettingsLayout.rowPaddingH)
          .padding(.bottom, columns.rightBelow ? SettingsPR1Layout.rowPaddingV : 0)
      }
    }
    .overlayPreferenceValue(PickRemoveLinkKey.self) { anchor in
      if let anchor, let removeAModel = actions.removeAModel {
        GeometryReader { proxy in
          let rect = proxy[anchor]
          Button(action: removeAModel) { removeLinkText }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .position(x: rect.midX, y: rect.midY)
        }
      }
    }
    .overlayPreferenceValue(PickLanguageTargetKey.self) { anchor in
      if let anchor {
        GeometryReader { proxy in
          let rect = proxy[anchor]
          languageTarget(item)
            .position(x: rect.midX, y: rect.midY)
        }
      }
    }
    .opacity(dimmed ? SpeechModelChoice.Layout.dimmedOpacity : 1)
    .modifier(SpeechModelRowRegistration(id: mapID?(item.row.model)))
  }

  private func rowLabel(
    _ item: Item, status: SpeechModelChoice.Status?, columns: Columns,
    right: SpeechModelChoice.Right
  ) -> some View {
    let shown = SpeechModelChoice.columns(mode)
    return VStack(alignment: .leading, spacing: DesignSpacing.md) {
      HStack(alignment: .center, spacing: 0) {
        leadMark(SpeechModelChoice.lead(for: item.install, mode: mode))
          .frame(width: SpeechModelChoice.Layout.radioWidth)
        Color.clear.frame(width: SpeechModelChoice.Layout.gap, height: 0)
        if columns.showsIcon {
          SettingsRowIcon(systemName: item.row.icon)
          Color.clear.frame(width: SpeechModelChoice.Layout.gap, height: 0)
        }
        nameBlock(item, status: status)
          .frame(width: columns.name, alignment: .leading)
        Color.clear.frame(width: SpeechModelChoice.Layout.gap, height: 0)
        ForEach(Column.allCases, id: \.self) { column in
          // Remove a model shows the size plainly: no column has a best there.
          let cell = shown.contains(column) ? item.cells[column] : nil
          if column == .languages && mode == .choose {
            // #5509: the count and its ? are drawn over this room by the row's overlay, as a
            // sibling of the row's button, so pressing them never runs the row's step.
            Color.clear.frame(width: columns.value, height: SettingsLayout.minimumHitTarget)
              .anchorPreference(key: PickLanguageTargetKey.self, value: .bounds) { $0 }
          } else if column == .time && columns.timeBar > 0 {
            HStack(spacing: DesignSpacing.xxl) {
              timeBar(barShares[item.row.model], best: cell?.isBest == true)
                .frame(width: columns.timeBar)
              valueText(cell?.text, best: cell?.isBest == true)
            }
            .frame(width: columns.width(of: column), alignment: .leading)
          } else {
            valueCell(cell?.text, best: mode == .choose && cell?.isBest == true, columns)
          }
        }
        if columns.right > 0 {
          Color.clear.frame(width: columns.right + SpeechModelChoice.Layout.gap, height: 0)
        }
        Spacer(minLength: 0)
      }
      if columns.rightBelow, right != .nothing {
        // Room for the control the row overlays at its bottom right.
        Color.clear.frame(height: SpeechModelChoice.Layout.belowHeight)
      }
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsPR1Layout.rowPaddingV)
    .frame(minHeight: SpeechModelChoice.Layout.minimumRowHeight)
  }

  /// #5509: the language count with the ? beside it, one button that only opens the list.
  private func languageTarget(_ item: Item) -> some View {
    let cell = item.cells[.languages]
    let best = cell?.isBest == true
    let title = SpeechModelTable.languagesTitle(model: item.row.name)
    return SettingsInfoButton(rowTitle: title, tooltip: nil) {
      Text(verbatim: cell?.text ?? "")
        .font(best ? .stRowLabel : .stBody)
        .monospacedDigit()
        .foregroundStyle(best ? Color.stSuccess : Color.stTextPrimary)
        .lineLimit(1)
    } content: {
      SpeechModelLanguageList(title: title, entries: item.row.languageEntries)
    }
  }

  @ViewBuilder
  private func leadMark(_ lead: SpeechModelChoice.Lead) -> some View {
    switch lead {
    case .radio(let selected):
      Image(systemName: selected ? "largecircle.fill.circle" : "circle")
        .font(.stBody)
        .imageScale(.large)
        .foregroundStyle(selected ? Color.stAccent : Color.stTextTertiary)
        .accessibilityHidden(true)
    case .download:
      Image(systemName: "arrow.down.circle")
        .font(.stBody)
        .imageScale(.large)
        .foregroundStyle(Color.stAccent)
        .accessibilityHidden(true)
    case .none:
      Color.clear.frame(height: 0)
    }
  }

  private func nameBlock(_ item: Item, status: SpeechModelChoice.Status?) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      Text(verbatim: item.row.name)
        .font(.stRowLabel)
        .foregroundStyle(Color.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
      if let status {
        statusLine(status)
      } else {
        Text(item.row.strength)
          .font(.stRowHelper)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func statusLine(_ status: SpeechModelChoice.Status) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.xs) {
        if status.tone == .success {
          Image(systemName: "checkmark").accessibilityHidden(true)
        }
        Text(verbatim: status.text)
          .fixedSize(horizontal: false, vertical: true)
      }
      if status.offersRemoveAModel {
        removeLinkText
          .hidden()
          .anchorPreference(key: PickRemoveLinkKey.self, value: .bounds) { $0 }
      }
    }
    .font(.stRowHelper)
    .foregroundStyle(color(for: status.tone))
  }

  private var removeLinkText: some View {
    Text(SpeechModelChoice.removeAModelText)
      .font(.stRowHelper)
      .underline()
      .foregroundStyle(Color.stAccent)
      .fixedSize()
  }

  private func color(for tone: SpeechModelChoice.Status.Tone) -> Color {
    switch tone {
    case .plain: Color.stTextSecondary
    case .warning: Color.stWarning
    case .success: Color.stSuccess
    }
  }

  /// A figure, centred under its heading, in the page's 14 pt reading size (`stBody`, primary
  /// colour), never the 16 pt row title, so the numbers sit level with the model names. The
  /// column's best is the one exception: `stRowLabel` (14 semibold) in green.
  private func valueCell(_ text: String?, best: Bool, _ columns: Columns) -> some View {
    valueText(text, best: best).frame(width: columns.value)
  }

  private func valueText(_ text: String?, best: Bool) -> some View {
    Text(verbatim: text ?? "")
      .font(best ? .stRowLabel : .stBody)
      .monospacedDigit()
      .foregroundStyle(best ? Color.stSuccess : Color.stTextPrimary)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
  }

  private var barShares: [SpeechModelID: Double] {
    SpeechModelChoice.Layout.barShares(items, time: time)
  }

  /// The row's time as a length, to compare the models at a glance. The number beside it says
  /// the same, so VoiceOver skips the bar (the row speaks its own value). A row with no time
  /// has no bar.
  @ViewBuilder
  private func timeBar(_ share: Double?, best: Bool) -> some View {
    if let share {
      GeometryReader { proxy in
        ZStack(alignment: .leading) {
          Capsule().fill(Color.stDivider)
          Capsule().fill(best ? Color.stSuccess : Color.stAccentSolid)
            .frame(width: max(proxy.size.height, proxy.size.width * share))
        }
      }
      .frame(height: SpeechModelChoice.Layout.timeBarHeight)
      .accessibilityHidden(true)
    } else {
      Color.clear.frame(height: 0)
    }
  }

  // MARK: - The right-hand control

  @ViewBuilder
  private func rightControl(_ right: SpeechModelChoice.Right, model: SpeechModelID, name: String)
    -> some View
  {
    switch right {
    case .nothing:
      EmptyView()
    case .button(let action):
      Button(role: action == .remove || action == .removeLeftovers ? .destructive : nil) {
        actions.perform(action, on: model)
      } label: {
        EnviousButtonLabel(
          action.title, size: .medium,
          systemImage: action == .download ? "arrow.down.to.line" : nil
        )
        .lineLimit(1)
      }
      .settingsButton(.outlined, shape: .roundedRect, size: .medium, isEnabled: true)
      .accessibilityLabel(Text(verbatim: name))
      .accessibilityValue(Text(action.title))
    case .progress(let percent):
      HStack(spacing: DesignSpacing.md) {
        VStack(alignment: .leading, spacing: DesignSpacing.sm) {
          Text(verbatim: SpeechModelChoice.downloadingText(percent))
            .font(.stHelper)
            .monospacedDigit()
            .foregroundStyle(Color.stTextBody)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
          progressBar(percent)
        }
        .frame(maxWidth: 170)
        .accessibilityHidden(true)
        Button {
          actions.perform(.pause, on: model)
        } label: {
          EnviousCloseGlyph().minimumHitRegion()
        }
        .buttonStyle(.plain)
        .settingsArrivalFocusControl()
        .help(Text(SpeechModelChoice.Action.pause.title))
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(SpeechModelChoice.Action.pause.title))
      }
    }
  }

  private func progressBar(_ percent: Int) -> some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.stDivider)
        Capsule().fill(Color.stAccentSolid)
          .frame(width: proxy.size.width * CGFloat(min(max(percent, 0), 100)) / 100)
      }
    }
    .frame(height: SpeechModelChoice.Layout.barHeight)
  }

  // MARK: - The line under the rows

  /// What the time column measures on the left; the caller's part (what the models take on this
  /// Mac and "Remove a model") on the right, on one line when both fit.
  private var noteLine: some View {
    VStack(alignment: .leading, spacing: 0) {
      Divider().overlay(Color.stDivider)
      OneLineOrStacked(spacing: DesignSpacing.xxl, lineSpacing: DesignSpacing.sm) {
        Text(time.note)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        footer
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
  }
}

extension SpeechModelPickTable where Footer == EmptyView {
  init(
    items: [Item], mode: SpeechModelChoice.Mode = .choose, actions: SpeechModelChoice.Actions,
    time: SpeechModelTable.TimeColumn
  ) {
    self.init(items: items, mode: mode, actions: actions, time: time, footer: { EmptyView() })
  }
}
