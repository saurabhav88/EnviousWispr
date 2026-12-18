import AppKit
import SwiftUI

/// #4611: History's More menu, drawn by the app (founder 2026-11-15: the approved mock's menu,
/// a rounded card with no arrow, over the system menu's look). It opens in its own small window
/// under the More button, takes the keyboard (Up, Down, Return, Right and Left for the Polish
/// submenu, Escape), and closes when an item runs, on Escape, or when the person clicks
/// anywhere else.
struct HistoryMenuItem: Identifiable {
  enum Kind {
    case action(() -> Void)
    case submenu([HistoryMenuItem])
    case divider
  }

  let id: String
  var title: String = ""
  var systemImage: String?
  var isChecked = false
  var isEnabled = true
  var isDestructive = false
  var kind: Kind

  static func divider(_ id: String) -> HistoryMenuItem { .init(id: id, kind: .divider) }

  var isSelectable: Bool {
    if case .divider = kind { return false }
    return isEnabled
  }
}

@MainActor @Observable
private final class HistoryMenuContent {
  var items: [HistoryMenuItem]
  init(items: [HistoryMenuItem]) {
    self.items = items
  }
}

/// Opens one History menu at a time. Built once by `WisprBootstrapper` and handed to History
/// through the environment; the menu window reaches the screen only through the app's
/// `PanelPresenting` seam, so no test can put a real window on the desktop.
@MainActor @Observable
final class HistoryMenuPresenter {
  @ObservationIgnored private let panels: any PanelPresenting
  @ObservationIgnored private var panel: HistoryMenuPanel?
  @ObservationIgnored private var content: HistoryMenuContent?
  @ObservationIgnored private weak var openedFrom: NSView?
  /// Keeps the page still while the menu is open, like a native menu (founder #4611). Nil in
  /// previews and tests: the page under the menu still scrolls.
  @ObservationIgnored private let scrollHold: (any ScrollHolding)?

  init(panels: any PanelPresenting, scrollHold: (any ScrollHolding)? = nil) {
    self.panels = panels
    self.scrollHold = scrollHold
  }

  /// Whether the menu is currently open from `anchor`.
  func isOpen(from anchor: NSView) -> Bool {
    panel != nil && openedFrom === anchor
  }

  /// The live items currently held by the open menu, if any (used by tests to inspect updates).
  var openMenuItems: [HistoryMenuItem] {
    content?.items ?? []
  }

  /// Replaces the currently open menu's items in place (without closing/reopening) when async
  /// subtitle recovery settles while the menu is open (#5044).
  func update(items: [HistoryMenuItem], from anchor: NSView) {
    guard panel != nil, openedFrom === anchor, let content else { return }
    content.items = items
  }

  /// Opens `items` under `anchor`, or hides the menu when it is already open from there. The
  /// menu window is only ever hidden (`orderOut`), never closed.
  func toggle(items: [HistoryMenuItem], from anchor: NSView) {
    if panel != nil, openedFrom === anchor {
      dismiss()
      return
    }
    dismiss()
    guard let window = anchor.window else { return }
    let menuContent = HistoryMenuContent(items: items)
    let host = NSHostingView(
      rootView: HistoryMenuView(content: menuContent, dismiss: { [weak self] in self?.dismiss() }))
    host.sizingOptions = [.intrinsicContentSize]
    let size = host.fittingSize
    let button = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    let bounds = window.frame
    let screen = window.screen?.visibleFrame
    let place = { (size: NSSize) in
      Self.origin(for: size, button: button, window: bounds, screen: screen)
    }
    let panel = HistoryMenuPanel(
      contentRect: NSRect(origin: place(size), size: size),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    // A submenu changes the menu's size; it is placed again from the same button.
    panel.place = place
    panel.onResign = { [weak self] in self?.dismiss() }
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .popUpMenu
    panel.contentView = host
    panels.makeKeyAndOrderFront(panel)
    self.panel = panel
    self.content = menuContent
    openedFrom = anchor
    // Only the menu's own window may scroll; the page under it stays where it is.
    scrollHold?.holdScrolling { [weak panel] event in
      panel != nil && event.window === panel
    }
  }

  /// Under the button, left edges aligned; right edges aligned instead when that would run past
  /// the window's right edge (a "···" at the right of the page, founder #4611); above the button
  /// when there is no room below; and always kept on the screen.
  static func origin(for size: NSSize, button: NSRect, window: NSRect, screen: NSRect?) -> NSPoint {
    var origin = NSPoint(x: button.minX, y: button.minY - DesignSpacing.sm - size.height)
    if origin.x + size.width > window.maxX { origin.x = button.maxX - size.width }
    guard let screen else { return origin }
    if origin.y < screen.minY { origin.y = button.maxY + DesignSpacing.sm }
    origin.x = min(max(origin.x, screen.minX), screen.maxX - size.width)
    return origin
  }

  func dismiss() {
    guard let panel else { return }
    scrollHold?.releaseScrolling()
    self.panel = nil
    self.content = nil
    openedFrom = nil
    panel.onResign = nil
    panel.orderOut(nil)
  }
}

private final class HistoryMenuPanel: NSPanel {
  var onResign: (() -> Void)?
  /// Where a menu of a given size goes; applied to every size change.
  var place: ((NSSize) -> NSPoint)?

  override func setFrame(_ frameRect: NSRect, display flag: Bool) {
    guard let place, frameRect.size != frame.size else {
      super.setFrame(frameRect, display: flag)
      return
    }
    super.setFrame(NSRect(origin: place(frameRect.size), size: frameRect.size), display: flag)
  }

  override var canBecomeKey: Bool { true }
  override func resignKey() {
    super.resignKey()
    onResign?()
  }
}

private struct HistoryMenuView: View {
  let content: HistoryMenuContent
  let dismiss: () -> Void

  /// The open submenu ID, if any, and the highlighted row in what is shown.
  @State private var openSubmenuID: String?
  @State private var highlighted: String?
  @FocusState private var focused: Bool

  private var shown: [HistoryMenuItem] {
    if let openSubmenuID,
      let parent = content.items.first(where: { $0.id == openSubmenuID }),
      case .submenu(let children) = parent.kind
    {
      return children
    }
    return content.items
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if openSubmenuID != nil {
        row(
          HistoryMenuItem(
            id: "back",
            title: String(
              localized: "Back", comment: "History More menu: leaves the Polish again list."),
            systemImage: "chevron.left",
            kind: .action {
              openSubmenuID = nil
              highlighted = nil
            }))
        Divider().padding(.vertical, DesignSpacing.xs).padding(.horizontal, DesignSpacing.sm)
      }
      ForEach(shown) { item in
        if case .divider = item.kind {
          Divider().padding(.vertical, DesignSpacing.xs).padding(.horizontal, DesignSpacing.sm)
        } else {
          row(item)
        }
      }
    }
    .padding(DesignSpacing.sm)
    .frame(minWidth: 240, alignment: .leading)
    .fixedSize()
    .background(
      Color.stSectionBg, in: RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius - 4)
    )
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius - 4)
        .strokeBorder(Color.stDivider, lineWidth: 1)
    )
    .focusable()
    .focusEffectDisabled()
    .focused($focused)
    .onAppear { focused = true }
    .onKeyPress(.downArrow) {
      move(1)
      return .handled
    }
    .onKeyPress(.upArrow) {
      move(-1)
      return .handled
    }
    .onKeyPress(.return) {
      runHighlighted()
      return .handled
    }
    .onKeyPress(.rightArrow) {
      runHighlighted(submenuOnly: true)
      return .handled
    }
    .onKeyPress(.leftArrow) {
      guard openSubmenuID != nil else { return .ignored }
      openSubmenuID = nil
      highlighted = nil
      return .handled
    }
    .onKeyPress(.escape) {
      dismiss()
      return .handled
    }
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(.isModal)
  }

  private func row(_ item: HistoryMenuItem) -> some View {
    // The role tells VoiceOver a Delete row is destructive; the red alone says it only by sight.
    Button(role: item.isDestructive ? .destructive : nil) {
      run(item)
    } label: {
      HStack(spacing: DesignSpacing.md) {
        Image(systemName: item.isChecked ? "checkmark" : (item.systemImage ?? "circle"))
          .opacity(item.isChecked || item.systemImage != nil ? 1 : 0)
          .frame(width: 16)
        Text(verbatim: item.title)
        Spacer(minLength: DesignSpacing.lg)
        if case .submenu = item.kind {
          Image(systemName: "chevron.right").font(.stHelper)
        }
      }
      .font(.stBody)
      .foregroundStyle(item.isDestructive ? Color.stError : Color.stTextPrimary)
      .opacity(item.isEnabled ? 1 : 0.4)
      .padding(.horizontal, DesignSpacing.md)
      .padding(.vertical, DesignSpacing.sm)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        highlighted == item.id ? Color.stAccent.opacity(0.18) : .clear,
        in: RoundedRectangle(cornerRadius: DesignSpacing.sm)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!item.isEnabled)
    .onHover { inside in if inside { highlighted = item.id } }
    .accessibilityAddTraits(item.isChecked ? .isSelected : [])
  }

  private func run(_ item: HistoryMenuItem) {
    guard item.isEnabled else { return }
    switch item.kind {
    case .action(let action):
      if item.id == "back" {
        action()
      } else {
        dismiss()
        action()
      }
    case .submenu(let children):
      openSubmenuID = item.id
      highlighted = children.first(where: \.isSelectable)?.id
    case .divider:
      break
    }
  }

  private func runHighlighted(submenuOnly: Bool = false) {
    guard let id = highlighted, let item = shown.first(where: { $0.id == id }) else { return }
    if submenuOnly, case .submenu = item.kind {
      run(item)
    } else if !submenuOnly {
      run(item)
    }
  }

  private func move(_ step: Int) {
    let selectable = shown.filter(\.isSelectable)
    guard !selectable.isEmpty else { return }
    let current = selectable.firstIndex { $0.id == highlighted }
    let next =
      current.map { ($0 + step + selectable.count) % selectable.count }
      ?? (step > 0 ? 0 : selectable.count - 1)
    highlighted = selectable[next].id
  }
}

/// Hands the hosting AppKit view of a SwiftUI control to its owner, so a menu can open under it.
struct HistoryMenuAnchor: NSViewRepresentable {
  let holder: HistoryMenuAnchorHolder

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    holder.view = view
    return view
  }

  func updateNSView(_ view: NSView, context: Context) { holder.view = view }
}

@MainActor
final class HistoryMenuAnchorHolder {
  weak var view: NSView?
}

/// The one "•••" More button (#4611): a round quiet button that anchors the app's own action
/// menu. Every More button uses it: History's dictation, transcript and meeting cards, the
/// transcript, meeting and orphan page headers, and the AI Polish EG-1 size cards. `open` runs on
/// the press; the owner reads `anchor.view` to open the menu under the button.
struct MoreActionsButton: View {
  let anchor: HistoryMenuAnchorHolder
  let open: () -> Void

  static let label = String(
    localized: "More actions",
    comment: "The More button (•••) on History cards, History pages and EG-1 size cards: opens the More menu. Tooltip and VoiceOver label.")

  var body: some View {
    Button(action: open) {
      Image(systemName: "ellipsis")
        .fontWeight(.bold)
        .frame(width: 16, height: 16)
    }
    .settingsButton(.quiet, size: .medium, isEnabled: true)
    .background(HistoryMenuAnchor(holder: anchor))
    .help(Text(verbatim: Self.label))
    .accessibilityLabel(Text(verbatim: Self.label))
  }
}
