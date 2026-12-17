import EnviousWisprCore
import SwiftUI

/// #5414: what the open model table on Dictation Settings > Engine shows, apart from its view:
/// each row's radio, its one right-hand control, its columns and their best values, and the
/// column sizes at one width. Founder's pictures (2026-12-17): a table with Wait time,
/// Languages and Size columns, no Accuracy, the model in use tinted and outlined.
///
/// Transcribe a File and EnviousMeet keep `SpeechModelChoiceList`.
enum SpeechModelPick {
  typealias Install = SpeechModelChoice.Install
  typealias Item = SpeechModelChoice.Item
  typealias Action = SpeechModelChoice.Action

  /// What stands in the radio's place.
  enum Lead: Sendable, Equatable {
    /// On this Mac (or arriving): a radio, filled for the model in use.
    case radio(selected: Bool)
    /// Not on this Mac: the download mark.
    case download
  }

  /// The one thing at a row's right.
  enum Right: Sendable, Equatable {
    case nothing
    case button(Action)
    /// Progress text, bar and the stop button (which pauses: the part stays on this Mac).
    case progress(percent: Int)
  }

  static func lead(for install: Install) -> Lead {
    switch install {
    case .inUse: .radio(selected: true)
    case .ready, .downloading: .radio(selected: false)
    case .notDownloaded, .paused, .failed: .download
    }
  }

  static func right(for install: Install) -> Right {
    switch install {
    case .ready, .inUse: .nothing
    case .downloading(let percent): .progress(percent: percent)
    case .notDownloaded, .paused, .failed:
      if case .button(let action) = SpeechModelChoice.trailing(for: install, mode: .choose) {
        .button(action)
      } else {
        .nothing
      }
    }
  }

  /// What a press anywhere on the row does: the same step as the row's button, Use for a model
  /// on this Mac, nothing while it downloads (its stop button is separate). Nil for the model in
  /// use, which closes the table instead.
  static func rowAction(for install: Install) -> Action? {
    switch install {
    case .ready: .use
    case .inUse, .downloading: nil
    case .notDownloaded, .paused, .failed:
      if case .button(let action) = right(for: install) { action } else { nil }
    }
  }

  /// Whether some row needs the right-hand column.
  static func needsRight(_ items: [Item]) -> Bool {
    items.contains { right(for: $0.install) != .nothing }
  }

  /// The line under the name: a warning or a download's state, else nil and the strength shows.
  /// A download in progress says so at the right, so the line keeps the strength or a warning.
  static func status(for item: Item, offersRemoveAModel: Bool) -> SpeechModelChoice.Status? {
    if case .downloading = item.install {
      let resting = Item(row: item.row, install: .ready, warning: item.warning)
      return SpeechModelChoice.status(for: resting, mode: .choose)
    }
    return SpeechModelChoice.status(
      for: item, mode: .choose, offersRemoveAModel: offersRemoveAModel)
  }

  /// "25", "14", "99+": the Languages column.
  static func languagesText(_ row: SpeechModelTable.Row) -> String {
    guard let codes = row.languageCodes else { return "99+" }
    return codes.count.formatted()
  }

  /// The best value in each column, in green: the shortest wait, the most languages, the
  /// smallest download. One row per column at most, only when at least two rows have a value;
  /// a tie goes to the first row in list order.
  struct Bests: Sendable, Equatable {
    var wait: SpeechModelID?
    var languages: SpeechModelID?
    var size: SpeechModelID?
  }

  static func bests(_ items: [Item]) -> Bests {
    func first<V: Comparable>(_ values: [(SpeechModelID, V)], best: ([V]) -> V?) -> SpeechModelID? {
      guard values.count > 1, let target = best(values.map(\.1)) else { return nil }
      return values.first { $0.1 == target }?.0
    }
    let languages = items.map { ($0.id, $0.row.languageCodes?.count ?? Int.max) }
    let sizes = items.map { ($0.id, $0.row.downloadBytes) }
    return Bests(
      wait: items.first { $0.numbers?.isBestWait == true }?.id,
      languages: first(languages) { $0.max() },
      size: first(sizes) { $0.min() })
  }

  /// What VoiceOver reads as a row's value after its name: its line, the language count and
  /// size, the wait, and what a press does. The model in use carries the selected trait instead.
  static func accessibilityValue(
    for item: Item, offersRemoveAModel: Bool,
    waitHeading: LocalizedStringResource = SpeechModelTable.waitHeading
  ) -> String {
    var parts: [String] = []
    if case .downloading(let percent) = item.install {
      parts.append(downloadingText(percent))
    }
    let line = status(for: item, offersRemoveAModel: offersRemoveAModel)
    parts.append(line?.text ?? String(localized: item.row.strength))
    parts.append(item.row.languageCountAndSize)
    if let wait = item.numbers?.waitText {
      let label = String(localized: waitHeading)
      parts.append(
        String(
          localized: "\(label), \(wait)",
          comment:
            "VoiceOver, speech model list: a column heading, then this row's value, as in Accuracy, 97%."
        ))
    }
    if let action = rowAction(for: item.install) {
      parts.append(String(localized: action.title))
    }
    return parts.joined(separator: ", ")
  }

  static func downloadingText(_ percent: Int) -> String {
    String(
      localized: "Downloading \(percent)%",
      comment: "Speech model list: status while a model downloads. %lld is a percentage.")
  }

  static let modelHeading = LocalizedStringResource(
    "Model", comment: "Speech model table: column heading over the model names.")
  static let languagesHeading = LocalizedStringResource(
    "Languages",
    comment: "Speech model table: column heading over how many languages each model knows.")
  static let sizeHeading = LocalizedStringResource(
    "Size", comment: "Speech model table: column heading over each model's download size.")

  // MARK: - Layout

  /// Column sizes, by value, so a test checks them at any width. The name column and the three
  /// value columns share the room left after the radio, the icon and the right-hand column in
  /// fixed parts, so the columns spread evenly at every width.
  enum Layout {
    static let radioWidth: CGFloat = 22
    /// `SettingsRowIcon`'s frame.
    static let iconWidth: CGFloat = 26
    static let gap: CGFloat = DesignSpacing.xl
    /// The right-hand column: fits "Télécharger et utiliser" and "Wird heruntergeladen: 100 %"
    /// with the stop button.
    static let rightWidth: CGFloat = 210
    /// The name column's part of the shared room, up to `maximumName`: past that a wider
    /// window widens the value columns, so no wide gap opens between the names and the numbers.
    static let nameShare: CGFloat = 0.38
    static let maximumName: CGFloat = 300
    /// The width used before the list is measured: the narrowest window's, so a first pass
    /// never draws wider than the card.
    static let unmeasuredWidth: CGFloat = 460
    /// The narrowest the name column and each value column may get. The icon shows, and the
    /// right-hand control stays beside the values, only while both keep these widths: the
    /// longest model name and the longest word under it in English, German, Spanish and French
    /// fit `minimumName`, and the longest heading word ("Languages") fits `minimumValue`.
    static let minimumName: CGFloat = 120
    static let minimumValue: CGFloat = 72
    static let minimumRowHeight: CGFloat = 60
    static let barHeight: CGFloat = 4
    /// The room under a row whose control goes below it: a medium button, or the progress text and bar.
    static let belowHeight: CGFloat = 34

    struct Columns: Equatable {
      var showsIcon: Bool
      /// The radio's left edge to the name's left edge.
      var lead: CGFloat
      var name: CGFloat
      /// Each of Wait time, Languages and Size.
      var value: CGFloat
      /// The right-hand column beside the values; 0 when no row needs it, or when it goes under
      /// the row.
      var right: CGFloat
      /// The right-hand control sits under the row's columns.
      var rightBelow: Bool
    }

    /// The icon and the right-hand column are decided apart, each by the room it leaves: the
    /// icon first (the control can go under the row, the icon cannot), then the control
    /// beside the values when it still leaves the columns their minimums.
    static func columns(forListWidth listWidth: CGFloat, needsRight: Bool) -> Columns {
      let width = listWidth > 0 ? listWidth : unmeasuredWidth
      let showsIcon = split(width, icon: true, right: false).fits
      let rightBeside = needsRight && split(width, icon: showsIcon, right: true).fits
      let parts = split(width, icon: showsIcon, right: rightBeside)
      return Columns(
        showsIcon: showsIcon, lead: parts.lead, name: parts.name, value: parts.value,
        right: rightBeside ? rightWidth : 0, rightBelow: needsRight && !rightBeside)
    }

    private static func split(_ width: CGFloat, icon: Bool, right: Bool)
      -> (lead: CGFloat, name: CGFloat, value: CGFloat, fits: Bool)
    {
      let lead = radioWidth + gap + (icon ? iconWidth + gap : 0)
      let inner = width - 2 * SettingsLayout.rowPaddingH
      let shared = max(inner - lead - gap - (right ? rightWidth + gap : 0), 0)
      let name = min(shared * nameShare, maximumName).rounded(.down)
      let value = ((shared - name) / 3).rounded(.down)
      return (lead, name, value, name >= minimumName && value >= minimumValue)
    }
  }
}

/// Where a status line reserved room for the inline "Remove a model" link.
private struct PickRemoveLinkKey: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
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

/// #5414: the open model table of Dictation Settings > Engine. A column header, then one row per
/// model: radio (or the download mark), icon, name with its strength, Wait time, Languages and
/// Size, and at the right a row's one control while it needs one. A press anywhere on a row runs
/// the row's step; the right-hand control is a separate button over the row.
///
/// It reads no settings, no library and no delivery state: the card hands in the rows and one
/// closure per action, as for `SpeechModelChoiceList`.
struct SpeechModelPickTable<Footer: View>: View {
  typealias Item = SpeechModelChoice.Item
  typealias Columns = SpeechModelPick.Layout.Columns

  let items: [Item]
  let actions: SpeechModelChoice.Actions
  /// Each row's Settings Map place, so a search result lands on its row.
  var mapID: ((SpeechModelID) -> SettingsMapID)? = nil
  var times: SpeechModelChoice.Times = .wait
  @ViewBuilder var footer: Footer

  @State private var width: CGFloat = 0

  private var columns: Columns {
    SpeechModelPick.Layout.columns(
      forListWidth: width, needsRight: SpeechModelPick.needsRight(items))
  }

  var body: some View {
    let columns = columns
    let bests = SpeechModelPick.bests(items)
    let selected = items.firstIndex { $0.install == .inUse }
    VStack(alignment: .leading, spacing: 0) {
      header(columns)
      ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
        // No rule beside the outlined row in use; its outline is its edge.
        if index > 0 {
          Divider().overlay(Color.stDivider)
            .padding(.horizontal, SettingsLayout.rowPaddingH)
            .opacity(selected == index || selected == index - 1 ? 0 : 1)
        }
        row(item, columns: columns, bests: bests)
      }
      footer
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // The columns follow the width the card offers. That width is measured on a container
    // that always takes exactly the offer, never on the rows: their fixed columns would
    // otherwise keep a narrowed window at the wider size they were laid out for.
    .modifier(OfferedWidth(width: $width))
  }

  // MARK: - Header

  private func header(_ columns: Columns) -> some View {
    HStack(alignment: .bottom, spacing: 0) {
      Color.clear.frame(width: columns.lead, height: 0)
      Text(SpeechModelPick.modelHeading)
        .lineLimit(1)
        .frame(width: columns.name, alignment: .leading)
      Color.clear.frame(width: SpeechModelPick.Layout.gap, height: 0)
      headingCell(times.heading, columns)
      headingCell(SpeechModelPick.languagesHeading, columns)
      headingCell(SpeechModelPick.sizeHeading, columns)
      if columns.right > 0 {
        Color.clear.frame(width: columns.right + SpeechModelPick.Layout.gap, height: 0)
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

  private func headingCell(_ text: LocalizedStringResource, _ columns: Columns) -> some View {
    Text(text)
      .multilineTextAlignment(.center)
      .lineLimit(2)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: columns.value)
  }

  // MARK: - Row

  @ViewBuilder
  private func row(_ item: Item, columns: Columns, bests: SpeechModelPick.Bests) -> some View {
    let isInUse = item.install == .inUse
    let right = SpeechModelPick.right(for: item.install)
    let status = SpeechModelPick.status(
      for: item, offersRemoveAModel: actions.removeAModel != nil)
    let action = SpeechModelPick.rowAction(for: item.install)
    let shape = RoundedRectangle(cornerRadius: SettingsHover.rowRadius, style: .continuous)
    Button {
      if let action {
        actions.perform(action, on: item.row.model)
      } else if isInUse {
        actions.selectInUse?()
      }
    } label: {
      rowLabel(item, status: status, columns: columns, bests: bests, right: right)
        .settingsHoverRow(isEnabled: !isInUse && action != nil)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .settingsArrivalFocusControl()
    .accessibilityElement(children: .combine)
    .accessibilityLabel(item.row.name)
    .accessibilityValue(
      SpeechModelPick.accessibilityValue(
        for: item, offersRemoveAModel: actions.removeAModel != nil, waitHeading: times.heading)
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
    .modifier(SpeechModelRowRegistration(id: mapID?(item.row.model)))
  }

  private func rowLabel(
    _ item: Item, status: SpeechModelChoice.Status?, columns: Columns,
    bests: SpeechModelPick.Bests, right: SpeechModelPick.Right
  ) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      HStack(alignment: .center, spacing: 0) {
        leadMark(SpeechModelPick.lead(for: item.install))
          .frame(width: SpeechModelPick.Layout.radioWidth)
        Color.clear.frame(width: SpeechModelPick.Layout.gap, height: 0)
        if columns.showsIcon {
          SettingsRowIcon(systemName: item.row.icon)
          Color.clear.frame(width: SpeechModelPick.Layout.gap, height: 0)
        }
        nameBlock(item, status: status)
          .frame(width: columns.name, alignment: .leading)
        Color.clear.frame(width: SpeechModelPick.Layout.gap, height: 0)
        valueCell(item.numbers?.waitText, best: bests.wait == item.id, columns)
        valueCell(
          SpeechModelPick.languagesText(item.row), best: bests.languages == item.id, columns)
        valueCell(
          SpeechModelTable.sizeText(bytes: item.row.downloadBytes), best: bests.size == item.id,
          columns)
        if columns.right > 0 {
          Color.clear.frame(width: columns.right + SpeechModelPick.Layout.gap, height: 0)
        }
        Spacer(minLength: 0)
      }
      if columns.rightBelow, right != .nothing {
        // Room for the control the row overlays at its bottom right.
        Color.clear.frame(height: SpeechModelPick.Layout.belowHeight)
      }
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsPR1Layout.rowPaddingV)
    .frame(minHeight: SpeechModelPick.Layout.minimumRowHeight)
  }

  @ViewBuilder
  private func leadMark(_ lead: SpeechModelPick.Lead) -> some View {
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
      Text(verbatim: status.text)
        .fixedSize(horizontal: false, vertical: true)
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
    Text(verbatim: text ?? "")
      .font(best ? .stRowLabel : .stBody)
      .monospacedDigit()
      .foregroundStyle(best ? Color.stSuccess : Color.stTextPrimary)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
      .frame(width: columns.value)
  }

  // MARK: - The right-hand control

  @ViewBuilder
  private func rightControl(_ right: SpeechModelPick.Right, model: SpeechModelID, name: String)
    -> some View
  {
    switch right {
    case .nothing:
      EmptyView()
    case .button(let action):
      Button {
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
          Text(verbatim: SpeechModelPick.downloadingText(percent))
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
    .frame(height: SpeechModelPick.Layout.barHeight)
  }
}
