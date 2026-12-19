import AppKit
import SwiftUI

/// The mockup's dropdown menu (#3385), in one place: a solid popover under its trigger, rows
/// with a check column, a leading mark, a title and a line under it, and optional group
/// headings. The microphone picker, the AI Polish provider card and the AI Polish model menus
/// all open one of these, so the menus look and behave alike. Each caller owns its trigger,
/// its open state and what a choice writes.
///
/// Keyboard (controls item 08, founder 2026-12-19): Up and Down move a highlight, Return or a
/// click commits, Escape closes without committing. Highlighting never writes a choice. The
/// History More menu (`HistoryMenuView`) is the pattern this follows. Short choice lists stay on
/// the Mac's own menu (`SettingsMenuPicker`), which owns its own keyboard.
extension View {
  /// Opens `content` as the mockup's menu under this view. A macOS popover closes on an
  /// outside click and on Escape, which is the mockup's click-away. The menu's height is held
  /// to the room on screen beside the trigger (and to `maxHeight` when given); taller lists
  /// scroll, opening on the saved choice.
  func settingsDropdown<Menu: View>(
    isPresented: Binding<Bool>, width: CGFloat, maxHeight: CGFloat? = nil,
    @ViewBuilder content: @escaping () -> Menu
  ) -> some View {
    modifier(
      SettingsDropdownPresenter(
        isPresented: isPresented, width: width, maxHeight: maxHeight, menu: content))
  }
}

/// Holds the trigger's AppKit view, so the menu can measure the screen room around it, and
/// hands keyboard focus back to the trigger when the menu closes from inside (Escape, Return or
/// a click on a row). An outside click leaves focus where that click put it.
private struct SettingsDropdownPresenter<Menu: View>: ViewModifier {
  @Binding var isPresented: Bool
  let width: CGFloat
  let maxHeight: CGFloat?
  let menu: () -> Menu
  @State private var anchor = HistoryMenuAnchorHolder()
  @State private var focusReturn = SettingsDropdownFocusReturn()
  @FocusState private var triggerFocused: Bool
  @AccessibilityFocusState private var triggerVoiceOverFocused: Bool

  func body(content: Content) -> some View {
    content
      .focused($triggerFocused)
      .accessibilityFocused($triggerVoiceOverFocused)
      .background(HistoryMenuAnchor(holder: anchor))
      .popover(isPresented: $isPresented, arrowEdge: .bottom) {
        SettingsDropdownMenu(
          width: width,
          maxHeight: SettingsDropdownLayout.heightCap(
            requested: maxHeight,
            available: SettingsDropdownLayout.availableHeight(around: anchor.view)),
          dismiss: {
            focusReturn.closedFromMenu()
            isPresented = false
          },
          willCommit: { focusReturn.closedFromMenu() },
          content: menu)
      }
      .onChange(of: isPresented) { _, open in
        if open {
          focusReturn.opened()
          return
        }
        guard focusReturn.takeOnClose() else { return }
        // The next turn of the run loop: the popover's window has handed key status back to
        // the trigger's window by then, so the focus request lands there.
        Task { @MainActor in
          triggerFocused = true
          if NSWorkspace.shared.isVoiceOverEnabled { triggerVoiceOverFocused = true }
        }
      }
  }
}

/// Whether a closing menu hands keyboard focus back to its trigger (controls item 08). Pure,
/// so a test can drive it. Escape, Return and a click on a row close the menu from inside and
/// return focus; an outside click (the popover's click-away) does not, because the user put
/// focus somewhere else.
struct SettingsDropdownFocusReturn: Equatable, Sendable {
  private(set) var pending = false

  /// The menu opened: nothing is owed yet.
  mutating func opened() { pending = false }

  /// Escape, Return or a click on a row is closing the menu.
  mutating func closedFromMenu() { pending = true }

  /// The menu is gone. True when focus goes back to the trigger; clears the request.
  mutating func takeOnClose() -> Bool {
    defer { pending = false }
    return pending
  }
}

/// How tall an open menu may be: the room on screen above or below its trigger (a popover
/// opens on whichever side fits), less the popover's own arrow and margins, and never more
/// than the caller's limit. Pure, so a test can drive it with any screen.
enum SettingsDropdownLayout {
  /// The popover's arrow, its inset from the screen edge and the menu's padding.
  static let popoverChrome: CGFloat = 40
  /// The shortest cap: a few rows stay usable even on a trigger pinned to a screen edge.
  static let minimumCap: CGFloat = 120

  /// The larger of the room below and above `trigger` inside `visible` (screen coordinates,
  /// y up).
  static func room(trigger: CGRect, visible: CGRect) -> CGFloat {
    max(trigger.minY - visible.minY, visible.maxY - trigger.maxY, 0)
  }

  /// The menu's height limit, or nil when neither the caller nor the screen gives one.
  static func heightCap(requested: CGFloat?, available: CGFloat?) -> CGFloat? {
    guard let available else { return requested }
    let fit = max(available - popoverChrome, minimumCap)
    return requested.map { min($0, fit) } ?? fit
  }

  /// The room around `view` on its own screen, or nil before it is in a window.
  @MainActor static func availableHeight(around view: NSView?) -> CGFloat? {
    guard let view, let window = view.window, let screen = window.screen else { return nil }
    let onScreen = window.convertToScreen(view.convert(view.bounds, to: nil))
    return room(trigger: onScreen, visible: screen.visibleFrame)
  }
}

/// The keyboard rules of an open dropdown, apart from any view so a test can drive them.
/// `highlighted` is the row under the pointer or the keyboard; the saved choice is the row
/// whose `isChosen` is true. They are separate: moving the highlight never commits.
struct SettingsDropdownKeyboardModel<ID: Hashable & Sendable>: Equatable, Sendable {
  struct Entry: Equatable, Sendable {
    let id: ID
    let isEnabled: Bool
    let isChosen: Bool
  }

  enum Outcome: Equatable {
    /// Nothing happens.
    case none
    /// Write this row's choice and close.
    case commit(ID)
    /// Close without writing anything.
    case close
  }

  private(set) var entries: [Entry] = []
  private(set) var highlighted: ID?
  private var scrolledToChosen = false

  /// New rows arrived (the list loaded or changed). A highlight on a row that is gone or
  /// disabled is dropped.
  mutating func setEntries(_ new: [Entry]) {
    entries = new
    if let highlighted, !new.contains(where: { $0.id == highlighted && $0.isEnabled }) {
      self.highlighted = nil
    }
  }

  /// The pointer entered (`id`) or left (nil) a row. Disabled rows take no highlight.
  mutating func hover(_ id: ID?) {
    guard let id else {
      highlighted = nil
      return
    }
    if entries.contains(where: { $0.id == id && $0.isEnabled }) { highlighted = id }
  }

  /// Up (-1) or Down (+1). The first press lands on the saved choice when there is one, so
  /// the keyboard starts where the check is; then it walks the enabled rows and wraps.
  mutating func move(_ step: Int) {
    let enabled = entries.filter(\.isEnabled)
    guard !enabled.isEmpty else { return }
    guard let current = enabled.firstIndex(where: { $0.id == highlighted }) else {
      highlighted =
        enabled.first(where: \.isChosen)?.id
        ?? (step > 0 ? enabled.first?.id : enabled.last?.id)
      return
    }
    highlighted = enabled[(current + step % enabled.count + enabled.count) % enabled.count].id
  }

  /// Return: commit the highlighted row; on the saved choice it only closes, so nothing is
  /// written again. With no highlight it does nothing.
  var returnOutcome: Outcome {
    guard let highlighted, let entry = entries.first(where: { $0.id == highlighted }),
      entry.isEnabled
    else { return .none }
    return entry.isChosen ? .close : .commit(highlighted)
  }

  /// Escape always closes and never commits.
  var escapeOutcome: Outcome { .close }

  /// The saved choice's row.
  var chosenID: ID? { entries.first(where: \.isChosen)?.id }

  /// The row an opening menu scrolls to: the saved choice, once. Rows that load after the menu
  /// opens (an empty list at first) still get the one scroll when the saved row arrives; later
  /// changes never move the list again.
  mutating func takeOpeningScrollTarget() -> ID? {
    guard !scrolledToChosen, let chosenID else { return nil }
    scrolledToChosen = true
    return chosenID
  }
}

/// The rows of one open menu, gathered in view order.
private struct SettingsDropdownEntriesKey: PreferenceKey {
  static let defaultValue: [SettingsDropdownKeyboardModel<UUID>.Entry] = []
  static func reduce(
    value: inout [SettingsDropdownKeyboardModel<UUID>.Entry],
    nextValue: () -> [SettingsDropdownKeyboardModel<UUID>.Entry]
  ) {
    value.append(contentsOf: nextValue())
  }
}

/// A Return on a row: the row runs its own current action. `serial` makes a second Return on
/// the same row a new request.
struct SettingsDropdownCommitRequest: Equatable {
  let id: UUID
  let serial: Int
}

/// What an open menu tells its rows: which one is highlighted, which one Return chose, where
/// to report the pointer, and whom to tell just before a row runs its choice (so focus goes
/// back to the trigger when the caller closes the menu).
struct SettingsDropdownRowContext {
  let highlighted: UUID?
  let commit: SettingsDropdownCommitRequest?
  let hover: @MainActor (UUID, Bool) -> Void
  let willCommit: @MainActor () -> Void
}

extension EnvironmentValues {
  @Entry var settingsDropdownRowContext: SettingsDropdownRowContext? = nil
}

/// The menu body: padding, a fixed width, a scroll under a height limit, and the solid card
/// colour (the default popover material let the page show through).
private struct SettingsDropdownMenu<Content: View>: View {
  let width: CGFloat
  let maxHeight: CGFloat?
  let dismiss: () -> Void
  let willCommit: @MainActor () -> Void
  @ViewBuilder let content: () -> Content

  /// The rows' own height, read from the layout. A popover sizes itself to its content's ideal
  /// size, and a scroll view's ideal height does not follow rows that arrive after the menu
  /// opens: the History App filter opened on its loading spinner and stayed one row tall, with
  /// the apps hidden under a scroll (#4611). An explicit height, the rows' height up to the
  /// limit, lets the popover grow with them. Read with a background `GeometryReader`, as
  /// `EGOneSizeCards` and `TranscribeFileView` read their widths.
  @State private var contentHeight: CGFloat = 0
  @State private var keyboard = SettingsDropdownKeyboardModel<UUID>()
  @State private var commit: SettingsDropdownCommitRequest?
  @State private var commitSerial = 0
  /// Set only by arrow keys, so the pointer's highlight never scrolls the list. The serial makes
  /// every arrow press scroll, even to the row it highlighted before the user scrolled away.
  @State private var keyboardScroll: SettingsDropdownKeyboardScroll?
  @State private var keyboardScrollSerial = 0
  @FocusState private var focused: Bool

  var body: some View {
    Group {
      if let maxHeight {
        ScrollViewReader { proxy in
          ScrollView(.vertical) {
            stack.background(
              GeometryReader { geo in
                Color.clear
                  .onAppear { contentHeight = geo.size.height }
                  .onChange(of: geo.size.height) { _, height in contentHeight = height }
              })
          }
          .frame(height: contentHeight > 0 ? min(contentHeight, maxHeight) : nil)
          .frame(maxHeight: maxHeight)
          .onChange(of: keyboard.entries) { _, _ in
            if let chosen = keyboard.takeOpeningScrollTarget() {
              proxy.scrollTo(chosen, anchor: .center)
            }
          }
          .onChange(of: keyboardScroll) { _, request in
            if let request { proxy.scrollTo(request.id) }
          }
        }
      } else {
        stack
      }
    }
    .frame(width: width)
    .sunlitPopoverBackground(base: .stSectionBg)
    .onPreferenceChange(SettingsDropdownEntriesKey.self) { keyboard.setEntries($0) }
    .environment(
      \.settingsDropdownRowContext,
      SettingsDropdownRowContext(
        highlighted: keyboard.highlighted, commit: commit,
        hover: { id, inside in
          if inside {
            keyboard.hover(id)
          } else if keyboard.highlighted == id {
            keyboard.hover(nil)
          }
        },
        willCommit: willCommit)
    )
    .focusable()
    .focusEffectDisabled()
    .focused($focused)
    .onAppear { focused = true }
    .onKeyPress(.downArrow) {
      step(1)
      return .handled
    }
    .onKeyPress(.upArrow) {
      step(-1)
      return .handled
    }
    .onKeyPress(.return) {
      apply(keyboard.returnOutcome)
      return .handled
    }
    .onKeyPress(.escape) {
      apply(keyboard.escapeOutcome)
      return .handled
    }
    .accessibilityElement(children: .contain)
  }

  private var stack: some View {
    VStack(alignment: .leading, spacing: 2) { content() }
      .padding(6)
  }

  private func step(_ delta: Int) {
    keyboard.move(delta)
    guard let target = keyboard.highlighted else { return }
    keyboardScrollSerial += 1
    keyboardScroll = SettingsDropdownKeyboardScroll(id: target, serial: keyboardScrollSerial)
  }

  private func apply(_ outcome: SettingsDropdownKeyboardModel<UUID>.Outcome) {
    switch outcome {
    case .none:
      break
    case .close:
      dismiss()
    case .commit(let id):
      commitSerial += 1
      commit = SettingsDropdownCommitRequest(id: id, serial: commitSerial)
    }
  }
}

/// A group heading inside a dropdown ("ON THIS MAC"). Groups after the first carry a hairline
/// above them, as in the mockup.
struct SettingsDropdownHeading: View {
  let title: String
  var showsDivider = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showsDivider {
        Divider().overlay(Color.stDivider).padding(.vertical, 4)
      }
      Text(title.uppercased())
        .font(.stSectionHeader)
        .tracking(0.6)
        .foregroundStyle(Color.stTextSecondary)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .accessibilityAddTraits(.isHeader)
    }
  }
}

/// One choice: a check for the chosen row, a leading mark, the title, an optional line under
/// it and an optional trailing view (a verdict chip). It reads like a row of the Mac's own menu
/// (DESIGN.md "Menus"; founder 2026-11-16: every drop-down looks like the History More menu,
/// keeping the grey line under each choice): regular-weight title in the reading colour, the
/// check alone marks the choice, no accent title. The row under the pointer or the keyboard
/// carries the History More menu's highlight tint (controls item 08); the saved choice is never
/// tinted for being saved. `spokenTitle` is the VoiceOver name; the chosen state is a trait,
/// not words.
struct SettingsDropdownRow<Leading: View, Subtitle: View, Trailing: View>: View {
  let isChosen: Bool
  let spokenTitle: String
  var isEnabled = true
  let action: () -> Void
  @ViewBuilder let leading: () -> Leading
  let title: String
  var titleIsCode = false
  @ViewBuilder let subtitle: () -> Subtitle
  @ViewBuilder let trailing: () -> Trailing

  @Environment(\.settingsDropdownRowContext) private var menu
  @State private var rowID = UUID()

  private var isHighlighted: Bool {
    guard isEnabled, let menu else { return false }
    return menu.highlighted == rowID
  }

  /// A click or a Return on this row: tell the menu first, then run the caller's choice.
  private func choose() {
    menu?.willCommit()
    action()
  }

  var body: some View {
    Button(action: choose) {
      HStack(spacing: 10) {
        Image(systemName: "checkmark")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(Color.stTextPrimary)
          .opacity(isChosen ? 1 : 0)
          .accessibilityHidden(true)
        leading()
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(title)
            .font(
              titleIsCode ? .system(size: 14, design: .monospaced) : .stBody
            )
            .foregroundStyle(Color.stTextPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
          subtitle()
        }
        Spacer(minLength: 6)
        trailing()
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .frame(maxWidth: .infinity, alignment: .leading)
      .modifier(RowFill(inMenu: menu != nil, isHighlighted: isHighlighted))
      .contentShape(Rectangle())
      .opacity(isEnabled ? 1 : 0.45)
    }
    .buttonStyle(.plain)
    .disabled(!isEnabled)
    .onHover { inside in menu?.hover(rowID, inside) }
    .onChange(of: menu?.commit) { _, request in
      if let request, request.id == rowID, isEnabled { choose() }
    }
    .id(rowID)
    .preference(
      key: SettingsDropdownEntriesKey.self,
      value: [.init(id: rowID, isEnabled: isEnabled, isChosen: isChosen)]
    )
    .accessibilityLabel(spokenTitle)
    .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
  }
}

/// A row's fill. Inside an open menu, the menu owns the one highlight (pointer or keyboard), in
/// the History More menu's tint. A row drawn outside a menu (the design sheets) keeps the
/// shared Settings hover, as before controls item 08.
private struct RowFill: ViewModifier {
  let inMenu: Bool
  let isHighlighted: Bool

  /// The highlighted row's fill: the History More menu's (`HistoryMenuView.row`).
  static let highlightTint = Color.stAccent.opacity(0.18)

  func body(content: Content) -> some View {
    if inMenu {
      content.background(
        isHighlighted ? Self.highlightTint : Color.clear,
        in: RoundedRectangle(cornerRadius: DesignRadius.md))
    } else {
      content.settingsHoverRow(cornerRadius: DesignRadius.md)
    }
  }
}

extension SettingsDropdownRow where Trailing == EmptyView {
  init(
    isChosen: Bool, spokenTitle: String, isEnabled: Bool = true, action: @escaping () -> Void,
    @ViewBuilder leading: @escaping () -> Leading, title: String, titleIsCode: Bool = false,
    @ViewBuilder subtitle: @escaping () -> Subtitle
  ) {
    self.init(
      isChosen: isChosen, spokenTitle: spokenTitle, isEnabled: isEnabled, action: action,
      leading: leading, title: title, titleIsCode: titleIsCode, subtitle: subtitle,
      trailing: { EmptyView() })
  }
}

/// The closed state of a field-style dropdown (the model menus): the current value in the
/// input colours, the paired up-down chevrons every Settings choice field shows (controls item
/// 08), and the accent border while the menu is open. `valueIsCode` sets a raw model id in
/// monospace; a friendly name or a prompt reads in the body font.
struct SettingsDropdownField: View {
  let value: String
  var valueIsCode = true
  let isOpen: Bool
  let width: CGFloat
  let spokenTitle: String
  var isEnabled = true
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Text(value)
          .font(valueIsCode ? .system(size: 14, design: .monospaced) : .stBody)
          .foregroundStyle(isEnabled ? Color.stTextPrimary : Color.stTextSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 6)
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color.stTextSecondary)
          .accessibilityHidden(true)
      }
      .padding(.leading, 12)
      .padding(.trailing, 8)
      .padding(.vertical, 7)
      .frame(width: width, alignment: .leading)
      .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: 8))
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .strokeBorder(isOpen ? Color.stAccent : Color.stInputBorder, lineWidth: 1)
          .allowsHitTesting(false)
      )
      .settingsHoverRow(cornerRadius: 8)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .settingsArrivalFocusControl()
    .disabled(!isEnabled)
    .accessibilityLabel(spokenTitle)
    .accessibilityValue(value)
  }
}

/// One arrow-key scroll request: a new serial each press, so a repeated target still scrolls.
struct SettingsDropdownKeyboardScroll: Equatable {
  let id: UUID
  let serial: Int
}
