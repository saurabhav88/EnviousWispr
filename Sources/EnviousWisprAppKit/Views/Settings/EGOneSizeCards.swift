import EnviousWisprCore
import EnviousWisprLocalPolish
import SwiftUI

/// What the size cards need that does not change while the app runs: the measured facts and,
/// per size, the download's size and the version label. Built once at launch from the bundled
/// manifests (`WisprBootstrapper`).
struct EGOneSizeCatalog: Equatable, Sendable {
  var facts: EGOneSizeFacts = .none
  var downloadBytes: [EGOneSize: Int64] = [:]
  var displayVersions: [EGOneSize: String] = [:]
}

private struct EGOneSizeCatalogKey: EnvironmentKey {
  static let defaultValue = EGOneSizeCatalog()
}

extension EnvironmentValues {
  var egOneSizeCatalog: EGOneSizeCatalog {
    get { self[EGOneSizeCatalogKey.self] }
    set { self[EGOneSizeCatalogKey.self] = newValue }
  }
}

/// The words on a size card. Values, so tests read exactly what the cards show.
enum EGOneSizeCardCopy {
  static func title(_ size: EGOneSize) -> String {
    switch size {
    // Product names: not translated.
    case .full: "EG-1"
    case .mini: "EG-1 Mini"
    case .micro: "EG-1 Micro"
    }
  }

  /// The one tagline of each size: the AI Polish size card and Setup's See all tile show it.
  static func tagline(_ size: EGOneSize) -> String {
    switch size {
    case .full:
      String(
        localized: "Best quality",
        comment: "EG-1 size tagline, the largest size (AI Polish size card and Setup See all tile).")
    case .mini:
      String(
        localized: "Balanced speed and quality",
        comment: "EG-1 size tagline, the middle size (AI Polish size card and Setup See all tile).")
    case .micro:
      String(
        localized: "Smallest and fastest",
        comment: "EG-1 size tagline, the smallest size (AI Polish size card and Setup See all tile).")
    }
  }

  static let chooseAModel = String(
    localized: "Choose an EG-1 model",
    comment: "AI Polish: the heading above the three EG-1 size cards.")

  static let bestForThisMac = String(
    localized: "Best for this Mac",
    comment: "AI Polish, EG-1 size card: the pill on the size recommended for this Mac's memory.")

  static let inUse = String(
    localized: "In use", comment: "AI Polish, EG-1 size card: this size polishes now.")

  static let refresh = String(
    localized: "Refresh",
    comment:
      "AI Polish, EG-1 size card, More menu: checks that the model in use still answers.")

  static let remove = String(
    localized: "Remove",
    comment: "AI Polish, EG-1 size card: deletes this size's download.")

  /// "v1.3 · 4.7 GB", or the part that exists.
  static func versionAndSize(_ card: EGOneSizeCard) -> String {
    [
      card.displayVersion.map { "v\($0)" },
      card.downloadBytes.map { byteCount($0) },
    ].compactMap { $0 }.joined(separator: " · ")
  }

  /// Decimal units, one decimal for gigabytes: 4.7 GB, 2.1 GB, 805 MB.
  static func byteCount(_ bytes: Int64) -> String {
    if bytes >= 1_000_000_000 {
      let gigabytes = (Double(bytes) / 1e9).formatted(.number.precision(.fractionLength(1)))
      return String(
        localized: "\(gigabytes) GB",
        comment: "A file size in gigabytes. %@ is a number such as 4.7.")
    }
    let megabytes = Int((Double(bytes) / 1e6).rounded())
    return String(
      localized: "\(megabytes) MB", comment: "A file size in megabytes. %lld is a whole number.")
  }

  /// "This Mac · 64 GB memory", or "This Mac · 43.3 of 64 GB in use (68%)" when the live
  /// figure is known (#4525). Macs report whole binary gigabytes.
  static func thisMac(physicalMemoryBytes: UInt64, usedBytes: UInt64?) -> String {
    let gigabytes = Int((Double(physicalMemoryBytes) / Double(1 << 30)).rounded())
    guard let usedBytes else {
      return String(
        localized: "This Mac · \(gigabytes) GB memory",
        comment: "AI Polish, beside the EG-1 heading. %lld is the Mac's installed memory in GB.")
    }
    let used = memoryGigabytes(usedBytes)
    let percent =
      physicalMemoryBytes == 0
      ? 0 : Int((Double(usedBytes) / Double(physicalMemoryBytes) * 100).rounded())
    return String(
      localized: "This Mac · \(used) of \(gigabytes) GB in use (\(percent)%)",
      comment:
        "AI Polish, beside the EG-1 heading. %1$@ is the memory in use right now, such as 43.3; %2$lld is the Mac's installed memory in GB; %3$lld is the memory in use as a percent of the Mac's memory."
    )
  }

  /// #4525: memory in binary gigabytes with one decimal, the unit Activity Monitor shows (5.5,
  /// 48.1). The decimal mark follows the Mac's region.
  static func memoryGigabytes(_ bytes: UInt64, locale: Locale = .current) -> String {
    (Double(bytes) / Double(1 << 30)).formatted(
      .number.precision(.fractionLength(1)).locale(locale))
  }

  /// The "Model memory" value: the size's measured peak alone, "5.5 GB".
  static func modelMemory(_ memory: EGOneSizeCard.Memory) -> String {
    let gigabytes = memoryGigabytes(UInt64(max(0, memory.bytes)))
    return String(
      localized: "\(gigabytes) GB",
      comment: "A file size in gigabytes. %@ is a number such as 4.7.")
  }

  static let tightOnThisMac = String(
    localized: "Tight on this Mac",
    comment: "AI Polish, EG-1 size card: the size needs more than half of the Mac's memory.")

  static let wontFitRightNow = String(
    localized: "Won't fit right now. Close some apps or pick a smaller size.",
    comment:
      "AI Polish, EG-1 size card: the memory in use now plus this size is more than 90% of the Mac's memory.")

  /// #4525: the line under the memory bar, where the bar ends. Nil with no live figure (the bar
  /// is then the size's need alone).
  static func memoryLine(_ memory: EGOneSizeCard.Memory) -> String? {
    guard let percent = memory.projectedPercent else { return nil }
    switch memory.activity {
    case .inactive:
      return String(
        localized: "\(percent)% of memory in use with this model",
        comment:
          "AI Polish, EG-1 size card, under the memory bar: memory in use now plus this size, as a percent of the Mac's memory."
      )
    case .starting, .ready:
      return String(
        localized: "\(percent)% of memory in use now",
        comment:
          "AI Polish, EG-1 size card, under the memory bar of the running size: memory in use now, this size included, as a percent of the Mac's memory."
      )
    }
  }

  /// The shared key under the cards: the bar's two colours.
  static let otherApps = String(
    localized: "Other apps",
    comment:
      "AI Polish, key under the EG-1 size cards: the gray part of each memory bar, memory everything else uses.")
  static let model = String(
    localized: "Model",
    comment:
      "AI Polish, key under the EG-1 size cards: the purple part of each memory bar, the size's own memory.")

  static func measuredOn(_ mac: String) -> String {
    String(
      localized: "Polish time measured on an \(mac) with a short dictation.",
      comment:
        "AI Polish, footnote under the EG-1 size cards. %@ is a Mac model, such as Apple M5 Max.")
  }

  /// What VoiceOver reads for the memory row: the size's need and the Mac's memory in use now,
  /// as separate sentences, then where the bar ends and any warning.
  static func memoryAccessibilityValue(_ memory: EGOneSizeCard.Memory) -> String {
    let need = memoryGigabytes(UInt64(max(0, memory.bytes)))
    var parts = [
      String(
        localized: "Needs about \(need) GB.",
        comment: "AI Polish, EG-1 size card, VoiceOver: the memory this size needs, such as 5.5.")
    ]
    if let used = memory.systemUsedBytes {
      let usedText = memoryGigabytes(used)
      let mac = Int((Double(memory.macBytes) / Double(1 << 30)).rounded())
      parts.append(
        String(
          localized: "Mac is using \(usedText) GB of \(mac) GB now.",
          comment:
            "AI Polish, EG-1 size card, VoiceOver: memory in use now (%1$@, such as 48.1) of the Mac's memory (%2$lld GB)."
        ))
    }
    if let line = memoryLine(memory) { parts.append(line + ".") }
    if let note = memoryNote(memory) { parts.append(note) }
    return parts.joined(separator: " ")
  }

  /// The warning under the memory part, or nil.
  static func memoryNote(_ memory: EGOneSizeCard.Memory) -> String? {
    switch memory.warning {
    case .tight: tightOnThisMac
    case .wontFitNow: wontFitRightNow
    case nil: nil
    }
  }

  static func status(_ card: EGOneSizeCard) -> String {
    switch card.state {
    case .notDownloaded:
      return String(
        localized: "Not downloaded", comment: "AI Polish, EG-1 size card: status line.")
    case .downloading(let fraction):
      let percent = Int((max(0, min(1, fraction)) * 100).rounded())
      return String(
        localized: "Downloading · \(percent)%",
        comment: "AI Polish, EG-1 size card: status line. %lld is the percent done.")
    case .verifying:
      return String(
        localized: "Checking the download",
        comment: "AI Polish, EG-1 size card: status line after the bytes arrived.")
    case .paused, .updatePaused:
      return String(
        localized: "Download paused", comment: "AI Polish, EG-1 size card: status line.")
    case .failed:
      return String(
        localized: "Download did not finish",
        comment: "AI Polish, EG-1 size card: status line after a failed download.")
    case .installed:
      // The size in use says so in its pill at the top; its status line reads like the others.
      return String(
        localized: "Installed", comment: "AI Polish, EG-1 size card: downloaded, not in use.")
    case .removing:
      return String(
        localized: "Removing…",
        comment: "AI Polish, EG-1 size card: status line while the size is being deleted.")
    }
  }

  /// The card's bottom line: "Installed · v1.3 · 4.7 GB", "Not downloaded · 2.1 GB", or the
  /// download's state alone while it runs.
  static func statusLine(_ card: EGOneSizeCard) -> String {
    let detail: String? =
      switch card.state {
      case .installed: versionAndSize(card)
      case .notDownloaded: card.downloadBytes.map { byteCount($0) }
      case .downloading, .verifying, .paused, .updatePaused, .failed, .removing: nil
      }
    return [status(card), detail].compactMap { $0 }.filter { !$0.isEmpty }
      .joined(separator: " · ")
  }

  /// The line under the name in a list: "Best quality · 4.7 GB" before the download, then
  /// "Best quality · Installed".
  static func rowLine(_ card: EGOneSizeCard) -> String {
    var detail = status(card)
    if card.state == .notDownloaded, let bytes = card.downloadBytes { detail = byteCount(bytes) }
    return tagline(card.size) + " · " + detail
  }

  static func numbersTitle(isOpen: Bool) -> String {
    isOpen
      ? String(
        localized: "Hide the numbers",
        comment: "Transcribe a File, EG-1 sizes: closes the scores, speed and memory of each size.")
      : String(
        localized: "Compare the numbers",
        comment: "Transcribe a File, EG-1 sizes: opens the scores, speed and memory of each size.")
  }
}

/// #4473: the three EG-1 size cards (founder's design, 2026-11; redrawn 2026-12-18 to the
/// founder's lighter card: name and pill, tagline, four numbers, the memory bar, status and a
/// More menu). One row of cards; the size in use is outlined. Every card is usable on every Mac:
/// the "Best for this Mac" pill is advice.
///
/// The view draws `EGOneSizeCardPresenter`'s values and forwards button presses; it decides
/// nothing. A click anywhere on a card chooses that size, like the speech engine cards (founder
/// 2026-11-11); there is no separate Use button. Download and Cancel reach the size's own
/// runtime through `EGOneSizeActions`; Remove follows plan §3.1.1 S9.
struct EGOneSizeCards: View {
  /// `list` is Transcribe a File's form (#5613): one size under the other, each with its button
  /// at the right and the numbers behind one control, so that a small window still shows a size
  /// together with its Download.
  enum Style { case cards, list }

  let cards: [EGOneSizeCard]
  let measuredOn: String
  var style: Style = .cards
  let perform: (EGOneSizeCard.Action, EGOneSize) -> Void

  static let cardSpacing: CGFloat = 12
  /// The narrowest a card may be in the row before the cards stack.
  static let cardMinimumWidth: CGFloat = 230
  static func rowMinimumWidth(_ count: Int) -> CGFloat {
    CGFloat(count) * cardMinimumWidth + CGFloat(max(0, count - 1)) * cardSpacing
  }

  /// Side by side at `width`, or one under the other.
  static func isStacked(width: CGFloat, count: Int) -> Bool {
    // 0 = not measured yet: draw the row, the common case, rather than flash a column.
    width > 0 && width < rowMinimumWidth(count)
  }

  /// The width the cards have, read from the layout (see `TranscribeFileView.polishStep` for
  /// why a background `GeometryReader` and not `onGeometryChange`, which is macOS 15).
  @State private var availableWidth: CGFloat = 0
  @State private var numbersOpen = false

  /// Read here, over the gathered cards, so that the press on Remove redraws them at once.
  /// Optional: a surface hosted without runtimes has nothing to remove.
  @Environment(LocalPolishRuntimeSet.self) private var runtimes: LocalPolishRuntimeSet?
  private var shownCards: [EGOneSizeCard] {
    guard let runtimes else { return cards }
    return EGOneSizeCardPresenter.showingRemovals(
      cards, of: EGOneSizeActions(runtimes: runtimes).removingSizes)
  }

  private var showsNumbers: Bool { style == .cards || numbersOpen }

  /// The shared key under the cards: shown when the bars have their two colours (a live
  /// figure); with none, each bar is the size's need alone and needs no key.
  private var showsKey: Bool { cards.contains { $0.memory?.projectedPercent != nil } }
  private var showsFootnote: Bool {
    !measuredOn.isEmpty && cards.contains { $0.polishMilliseconds != nil || $0.memory != nil }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      // Side by side while each card keeps a readable width; one under the other in a narrow
      // window, so a card is never squeezed until its pill, status and buttons break mid-word
      // (founder 2026-11-11). One set of card views in a switched layout, never two
      // alternatives: each card registers its buttons with the Settings Map once.
      let layout =
        style == .list || Self.isStacked(width: availableWidth, count: cards.count)
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: Self.cardSpacing))
        : AnyLayout(HStackLayout(alignment: .top, spacing: Self.cardSpacing))
      layout {
        ForEach(shownCards) { card in
          EGOneSizeCardView(card: card, style: style, showsNumbers: showsNumbers) {
            perform($0, card.size)
          }
        }
      }
      // In the row: one height for all cards, the tallest card's.
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        GeometryReader { geo in
          Color.clear
            .onAppear { availableWidth = geo.size.width }
            .onChange(of: geo.size.width) { _, width in availableWidth = width }
        })
      if style == .list && cards.contains(where: \.hasFacts) {
        numbersButton
      }
      if showsNumbers && (showsKey || showsFootnote) {
        keyAndFootnote
      }
    }
    .padding(.horizontal, PolishSectionLayout.rowPaddingH)
    .padding(.vertical, PolishSectionLayout.rowPaddingV)
  }

  private var numbersButton: some View {
    Button {
      numbersOpen.toggle()
    } label: {
      EnviousButtonLabel(
        verbatim: EGOneSizeCardCopy.numbersTitle(isOpen: numbersOpen),
        trailingSystemImage: numbersOpen ? "chevron.up" : "chevron.down")
    }
    .settingsButton(.quiet, shape: .roundedRect, isEnabled: true)
  }

  /// One line when it fits: the bar's key on the left, the footnote on the right; the footnote
  /// under the key when it does not.
  private var keyAndFootnote: some View {
    let footnote = Text(EGOneSizeCardCopy.measuredOn(measuredOn))
      .font(.stRowHelper)
      .foregroundStyle(Color.stTextTertiary)
    return ViewThatFits(in: .horizontal) {
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        if showsKey { key }
        Spacer(minLength: 12)
        if showsFootnote { footnote.lineLimit(1).fixedSize() }
      }
      VStack(alignment: .leading, spacing: 6) {
        if showsKey { key }
        if showsFootnote { footnote.fixedSize(horizontal: false, vertical: true) }
      }
    }
  }

  private var key: some View {
    HStack(spacing: 14) {
      keyEntry(EGOneSizeCardCopy.otherApps, color: .stGraphicQuiet)
      keyEntry(EGOneSizeCardCopy.model, color: .stAccent)
    }
    .fixedSize()
  }

  /// One entry of the memory bars' key: a small swatch of the bar's colour, then its label.
  private func keyEntry(_ label: String, color: Color) -> some View {
    HStack(spacing: 4) {
      Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
      Text(label).font(.stRowHelper).foregroundStyle(Color.stTextSecondary).lineLimit(1)
    }
  }
}

extension EGOneSizeCard {
  fileprivate var hasFacts: Bool {
    englishPercent != nil || internationalPercent != nil || polishMilliseconds != nil
      || memory != nil
  }
}

private struct EGOneSizeCardView: View {
  let card: EGOneSizeCard
  let style: EGOneSizeCards.Style
  let showsNumbers: Bool
  let perform: (EGOneSizeCard.Action) -> Void

  /// The app's own action menu, the one History's More button opens (#4611). Optional: a
  /// surface hosted without it (a preview, a test) draws the button and opens nothing.
  @Environment(HistoryMenuPresenter.self) private var menuPresenter: HistoryMenuPresenter?
  @State private var moreAnchor = HistoryMenuAnchorHolder()

  private static let radius: CGFloat = 10
  /// Size of `actionArea` as drawn over the card's bottom edge.
  @State private var actionAreaSize: CGSize = .zero

  /// The first line of a size in the list; its buttons are centered in this height.
  private static let listLineHeight: CGFloat = 44
  private var inset: CGFloat { style == .list ? DesignSpacing.xl : 14 }
  /// A running download keeps its bar and its buttons under the text in both forms.
  private var buttonsAtTop: Bool {
    if case .downloading = card.state { return false }
    return style == .list
  }

  var body: some View {
    // The selection area is the WHOLE card (founder 2026-11-11: a bottom strip that does not
    // answer a click looks broken). The card's own buttons are laid over its bottom edge as
    // siblings, never children, so a press on Download or More does not also choose; the
    // label keeps their room with an empty frame of their measured size, and every other point
    // of the card chooses.
    Button {
      perform(.use)
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        if style == .list { listLine } else { header }
        if showsNumbers && card.hasFacts {
          Divider().overlay(Color.stDivider)
          facts
        }
        if !buttonsAtTop {
          Spacer(minLength: 0)
          Divider().overlay(Color.stDivider)
          bottomRow
        }
      }
      .padding(inset)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      // On the label, inside the hit region's frame, so the tint and the target are one
      // rectangle (the same arrangement as `EngineCard`).
      .settingsHoverRow(cornerRadius: Self.radius)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    // A size on its way out cannot be chosen; the disabled look quiets the whole card.
    .disabled(card.state == .removing)
    // The combined children are the label: VoiceOver reads everything the card shows (name,
    // the In use or Best for this Mac pill, the numbers, the memory line and any warning),
    // with no second copy of it to keep in step.
    .accessibilityElement(children: .combine)
    .accessibilityValue(card.isSelected ? SettingsCopy.selectedValue : "")
    .accessibilityAddTraits(card.isSelected ? [.isButton, .isSelected] : .isButton)
    .overlay(alignment: buttonsAtTop ? .topTrailing : .bottomTrailing) {
      if hasActionArea {
        actionArea
          .background(
            GeometryReader { geo in
              Color.clear
                .onAppear { actionAreaSize = geo.size }
                .onChange(of: geo.size) { _, size in actionAreaSize = size }
            }
          )
          .frame(height: buttonsAtTop ? Self.listLineHeight : nil)
          .padding(inset)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background {
      let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
      if style == .list && card.isSelected {
        SunlitSelectedFill(shape: shape, tint: .stAccentLight)
      } else {
        shape.fill(Color.stInputBg)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        .strokeBorder(
          card.isSelected ? Color.stAccentSolid : Color.stDivider,
          lineWidth: card.isSelected ? 1.5 : 1
        )
        .allowsHitTesting(false)
    )
    .animation(.easeInOut(duration: 0.15), value: card.isSelected)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(verbatim: EGOneSizeCardCopy.title(card.size)))
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 4) {
      // The pill is one line always; when the title and the pill do not fit on one line (a
      // narrow card, a longer translation) the pill goes under the title.
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          titleText
          Spacer(minLength: 6)
          // A hidden, zero-width pill keeps a card with no pill as tall as its neighbours, so
          // the rows of all three cards line up (seen in UAT: the Micro card's rows sat higher).
          ZStack(alignment: .trailing) {
            Text(verbatim: " ").cardPill(tint: .clear, fill: .clear).hidden().frame(width: 0)
            pill
          }
        }
        VStack(alignment: .leading, spacing: 6) {
          titleText
          pill
        }
      }
      Text(EGOneSizeCardCopy.tagline(card.size))
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  /// The list's line: the choice, the name with its pill, what it is, and room for the buttons.
  private var listLine: some View {
    HStack(spacing: DesignSpacing.xl) {
      Image(systemName: card.isSelected ? "largecircle.fill.circle" : "circle")
        .font(.stBody)
        .imageScale(.large)
        .foregroundStyle(card.isSelected ? Color.stAccent : Color.stTextTertiary)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: DesignSpacing.md) {
            titleText
            pill
          }
          VStack(alignment: .leading, spacing: DesignSpacing.xs) {
            titleText
            pill
          }
        }
        Text(
          verbatim: buttonsAtTop
            ? EGOneSizeCardCopy.rowLine(card) : EGOneSizeCardCopy.tagline(card.size)
        )
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
        // The numbers carry this warning; while they are closed the line does.
        if !(showsNumbers && card.hasFacts), let memory = card.memory,
          let note = EGOneSizeCardCopy.memoryNote(memory)
        {
          Text(note)
            .font(.stHelper)
            .foregroundStyle(Color.stWarning)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if buttonsAtTop && hasActionArea {
        Color.clear.frame(width: actionAreaSize.width, height: 1).accessibilityHidden(true)
      }
    }
    .frame(minHeight: Self.listLineHeight)
  }

  private var titleText: some View {
    Text(verbatim: EGOneSizeCardCopy.title(card.size))
      .font(.stRowTitle)
      .foregroundStyle(Color.stTextPrimary)
      .lineLimit(1)
      .fixedSize()
  }

  /// "In use" on the size that polishes now; otherwise "Best for this Mac" on the recommended
  /// size. One pill at most.
  @ViewBuilder
  private var pill: some View {
    if card.isInUse {
      HStack(spacing: 4) {
        Image(systemName: "checkmark").imageScale(.small).fontWeight(.bold)
          .accessibilityHidden(true)
        Text(EGOneSizeCardCopy.inUse)
      }
      .cardPill(tint: .stSuccess, fill: Color.stSuccess.opacity(0.15))
    } else if card.isRecommended {
      Text(EGOneSizeCardCopy.bestForThisMac)
        .cardPill(tint: .stAccent, fill: .stAccentLight)
    }
  }

  @ViewBuilder
  private var facts: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let percent = card.englishPercent {
        factRow(
          String(localized: "English", comment: "AI Polish, EG-1 size card: exam score row."),
          value: "\(percent)%")
      }
      if let percent = card.internationalPercent {
        factRow(
          String(
            localized: "International",
            comment: "AI Polish, EG-1 size card: exam score in languages other than English."),
          value: "\(percent)%")
      }
      if let milliseconds = card.polishMilliseconds {
        factRow(
          String(
            localized: "Polish time",
            comment: "AI Polish, EG-1 size card: how long the polish of a short dictation takes."
          ),
          value: String(
            localized: "\(milliseconds) ms",
            comment: "AI Polish, EG-1 size card: a time in milliseconds."))
      }
      if let memory = card.memory {
        memoryRow(memory)
      }
    }
  }

  /// A label on the left, its number on the right. The number under the label when a longer
  /// translation does not leave room for both.
  private func factRow(_ label: String, value: String, tint: Color = .stTextPrimary)
    -> some View
  {
    let title = Text(label).font(.stHelper).foregroundStyle(Color.stTextSecondary)
    let detail = Text(verbatim: value).font(.stHelper).fontWeight(.semibold).monospacedDigit()
      .foregroundStyle(tint).lineLimit(1).fixedSize()
    return ViewThatFits(in: .horizontal) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        title.fixedSize()
        Spacer(minLength: 6)
        detail
      }
      VStack(alignment: .leading, spacing: 4) {
        title
        detail
      }
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func memoryRow(_ memory: EGOneSizeCard.Memory) -> some View {
    let warned = memory.warning != nil
    let sizeColor = warned ? Color.stGraphicWarning : Color.stAccent
    let modelMemory = String(
      localized: "Model memory",
      comment: "AI Polish, EG-1 size card: the memory the size itself uses.")
    return VStack(alignment: .leading, spacing: 8) {
      factRow(
        modelMemory, value: EGOneSizeCardCopy.modelMemory(memory),
        tint: warned ? Color.stWarning : Color.stTextPrimary)
      // #4525: gray = the Mac's memory in use now; purple (orange when warned) = this size,
      // after gray for a size that is not running, over the end of gray for the running one.
      // Decorative: VoiceOver reads the row's label.
      GeometryReader { proxy in
        ZStack(alignment: .leading) {
          Capsule().fill(Color.stDivider)
          Capsule().fill(Color.stGraphicQuiet)
            .frame(width: proxy.size.width * memory.usedFraction)
          Capsule().fill(sizeColor)
            .frame(width: proxy.size.width * memory.peakFraction)
            .offset(x: proxy.size.width * memory.peakStart)
        }
      }
      .frame(height: 6)
      .accessibilityHidden(true)
      if let line = EGOneSizeCardCopy.memoryLine(memory) {
        Text(line)
          .font(.stRowHelper)
          .monospacedDigit()
          .foregroundStyle(warned ? Color.stWarning : Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let note = EGOneSizeCardCopy.memoryNote(memory) {
        Text(note)
          .font(.stRowHelper)
          .foregroundStyle(Color.stWarning)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    // One label, not label + value: the card is a Button, and a Button's VoiceOver label joins
    // its children's labels but drops their values (seen in UAT: a card read only its row label).
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      modelMemory + ", " + EGOneSizeCardCopy.memoryAccessibilityValue(memory))
  }

  /// Status on the left; on the right, the room the buttons laid over the card's bottom edge
  /// take, so the status never runs under them. Their measured size, not a hidden copy: a copy
  /// would register its buttons with the Settings Map a second time. Under the status when the
  /// buttons do not fit beside it (a narrow card, a running download's bar).
  @ViewBuilder
  private var bottomRow: some View {
    let room = Color.clear
      .frame(width: actionAreaSize.width, height: actionAreaSize.height)
      .accessibilityHidden(true)
    if hasActionArea {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .center, spacing: 8) {
          statusText
          Spacer(minLength: 8)
          room
        }
        VStack(alignment: .leading, spacing: 10) {
          statusText
          room
        }
      }
    } else {
      statusText
    }
  }

  private var statusText: some View {
    Text(verbatim: EGOneSizeCardCopy.statusLine(card))
      .font(.stHelper)
      .foregroundStyle(Color.stTextSecondary)
      .lineLimit(1)
      .fixedSize()
  }

  /// The buttons that show on the card. Refresh and Remove live in the More menu.
  private var buttons: [EGOneSizeCard.Action] {
    card.actions.filter { !Self.menuActions.contains($0) }
  }
  private static let menuActions: [EGOneSizeCard.Action] = [.testLive, .remove]
  private var hasMenu: Bool { card.actions.contains { Self.menuActions.contains($0) } }

  private var hasActionArea: Bool {
    if case .downloading = card.state { return true }
    if card.state == .removing { return true }
    return !buttons.isEmpty || hasMenu
  }

  @ViewBuilder
  private var actionArea: some View {
    if case .downloading(let fraction) = card.state {
      // The bar takes the card's width; the buttons sit under it on the right.
      VStack(alignment: .trailing, spacing: 10) {
        PolishProgressBar(fraction: fraction)
        buttonRow
      }
    } else if card.state == .removing {
      // Where the More button was. Hidden from VoiceOver: the card's status line says it.
      ProgressView()
        .controlSize(.small)
        .accessibilityHidden(true)
    } else {
      buttonRow.fixedSize()
    }
  }

  private var buttonRow: some View {
    HStack(spacing: 10) {
      ForEach(Array(buttons.enumerated()), id: \.offset) { _, action in
        button(action).fixedSize()
      }
      if hasMenu {
        moreButton
      }
    }
  }

  /// A size that is not the one in use repeats the selected card's actions, and a Settings Map
  /// identity may be on screen once, so only the selected card's buttons carry one.
  private func registration(_ id: SettingsMapID) -> SettingsMapRegistration {
    card.isSelected ? .mapped(id) : .exempt(.egOneOtherSizeCard)
  }

  @ViewBuilder
  private func button(_ action: EGOneSizeCard.Action) -> some View {
    switch action {
    case .download:
      Button { perform(.download) } label: {
        EnviousButtonLabel(
          verbatim: SettingsMapRef.id(.localModelDownload).title, systemImage: "arrow.down.to.line")
      }
      .settingsButton(card.isRecommended || card.isSelected ? .filled : .outlined, isEnabled: true)
      .settingsMapRegistration(registration(.localModelDownload))
    case .resume:
      Button { perform(.resume) } label: {
        EnviousButtonLabel(verbatim: SettingsMapRef.id(.localModelResume).title)
      }
      .settingsButton(isEnabled: true)
      .settingsMapRegistration(registration(.localModelResume))
    case .resumeUpgrade:
      Button { perform(.resumeUpgrade) } label: {
        EnviousButtonLabel(verbatim: SettingsMapRef.id(.localModelResumeUpgrade).title)
      }
      .settingsButton(isEnabled: true)
      .settingsMapRegistration(registration(.localModelResumeUpgrade))
    case .finishUpgrade:
      Button { perform(.finishUpgrade) } label: {
        EnviousButtonLabel(verbatim: SettingsMapRef.id(.localModelFinishUpgrade).title)
      }
      .settingsButton(isEnabled: true)
      .settingsMapRegistration(registration(.localModelFinishUpgrade))
    case .tryAgain:
      Button { perform(.tryAgain) } label: {
        EnviousButtonLabel(verbatim: SettingsMapRef.id(.localModelTryAgain).title)
      }
      .settingsButton(isEnabled: true)
      .settingsMapRegistration(registration(.localModelTryAgain))
    case .cancel:
      PolishTextAction(
        title: SettingsMapRef.id(.localModelCancel).title, tint: .stTextPrimary
      ) { perform(.cancel) }
      .settingsMapRegistration(registration(.localModelCancel))
    case .use, .testLive, .remove:
      // Never a card button: the card itself chooses a size; Refresh and Remove are in the
      // More menu.
      EmptyView()
    }
  }

  /// The shared More button (#4611), the one History uses, opening the same menu. The
  /// Settings Map target for testing the model in use is this button, the way into Refresh.
  @ViewBuilder
  private var moreButton: some View {
    let face = MoreActionsButton(anchor: moreAnchor) {
      guard let anchor = moreAnchor.view else { return }
      menuPresenter?.toggle(items: moreItems, from: anchor)
    }
    if card.actions.contains(.testLive) {
      face.settingsMapRegistration(registration(.localModelTestLive))
    } else {
      face.settingsMapRegistration(.exempt(.bundledModelRemove))
    }
  }

  /// Refresh on the size in use (it checks the loaded model still answers), then Remove, red
  /// and last, on every downloaded size (DESIGN.md "Menus and drop-downs").
  private var moreItems: [HistoryMenuItem] {
    var items: [HistoryMenuItem] = []
    if card.actions.contains(.testLive) {
      items.append(
        .init(
          id: "refresh", title: EGOneSizeCardCopy.refresh, systemImage: "arrow.clockwise",
          kind: .action { perform(.testLive) }))
    }
    if card.actions.contains(.remove) {
      if !items.isEmpty { items.append(.divider("divider")) }
      items.append(
        .init(
          id: "remove", title: EGOneSizeCardCopy.remove, systemImage: "trash",
          isDestructive: true, kind: .action { perform(.remove) }))
    }
    return items
  }
}

extension View {
  /// A size card's pill: one line, a light capsule of `fill` behind `tint` text, as the
  /// approved mock draws both pills (a tint, never a solid fill).
  fileprivate func cardPill(tint: Color, fill: Color) -> some View {
    self
      .font(.stRowLabel)
      .foregroundStyle(tint)
      .lineLimit(1)
      .fixedSize()
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(Capsule().fill(fill))
  }
}

/// #4525: the window that actually hosts the EG-1 section, so the memory sampler skips its read
/// while that window is hidden (occluded or minimized). Never the key window: a Settings window
/// behind another app's window is hidden even when it is key.
@MainActor
final class EGOneHostWindow {
  weak var window: NSWindow?
  /// Called when the section attaches to a window, so the first read happens then rather than
  /// up to one interval later. Set by the sampler's owner while its task runs.
  var didAttach: (() -> Void)?

  /// Attached to a window that is on screen. No window (not yet attached, or detached) is not
  /// visible; a closed window that is kept around is not visible either.
  var isVisible: Bool { window?.occlusionState.contains(.visible) ?? false }
}

/// Records the hosting window into `EGOneHostWindow` as it attaches. Draws nothing.
struct EGOneHostWindowReader: NSViewRepresentable {
  let host: EGOneHostWindow

  func makeNSView(context: Context) -> NSView { Probe(host: host) }
  func updateNSView(_ nsView: NSView, context: Context) {}

  private final class Probe: NSView {
    let host: EGOneHostWindow
    init(host: EGOneHostWindow) {
      self.host = host
      super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    // Never takes a click meant for the controls drawn over it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      host.window = window
      if window != nil { host.didAttach?() }
    }
  }
}
