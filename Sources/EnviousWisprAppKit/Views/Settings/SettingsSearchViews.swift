import AppKit
import SwiftUI

/// The search field's bounds, published so the window can draw the dropdown above both cards
/// (#3482 plan §3.3: never inside either card's clip shape).
struct SettingsSearchFieldAnchorKey: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

/// The Settings sidebar's search field (#3482 plan §3.3): magnifier, text, clear button. Up and
/// Down move the selection, Return chooses it, Escape clears the search without navigating.
struct SettingsSearchField: View {
  let model: SettingsSearchModel
  var isFocused: FocusState<Bool>.Binding
  var isBlocked: () -> Bool = { false }
  let choose: (SettingsSearchRequest) -> Void

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.stTextTertiary)
        .accessibilityHidden(true)
      TextField(
        String(localized: SettingsSearchCopy.placeholder),
        text: Binding(get: { model.query }, set: { model.setQuery($0) })
      )
      .textFieldStyle(.plain)
      // #4545: a placeholder alone gives the field no accessible name.
      .accessibilityLabel(Text(SettingsSearchCopy.placeholder))
      .focused(isFocused)
      .onSubmit {
        if let request = model.submit() { choose(request) }
      }
      .onKeyPress(.downArrow) {
        guard model.showsPanel else { return .ignored }
        model.moveSelection(by: 1)
        return .handled
      }
      .onKeyPress(.upArrow) {
        guard model.showsPanel else { return .ignored }
        model.moveSelection(by: -1)
        return .handled
      }
      .onKeyPress(.tab) {
        // Focus stays in the search while its dropdown is open (§3.4). If results are still
        // pending, dismiss the waiting panel synchronously before Tab moves focus away (#4928).
        if model.showsPanel { return .handled }
        model.searchFocusLeft()
        return .ignored
      }
      .onKeyPress(.escape) {
        guard !model.query.isEmpty else { return .ignored }
        model.reset(endedBy: .escape)
        return .handled
      }
      .settingsMapRegistration(.windowSearch)
      if !model.query.isEmpty {
        Button {
          model.reset(endedBy: .clear)
          isFocused.wrappedValue = true
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.stTextTertiary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(SettingsSearchCopy.clear))
        .help(Text(SettingsSearchCopy.clear))
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 6)
    .background(SettingsSearchFocusProbe(model: model, isFocused: isFocused, isBlocked: isBlocked))
    .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8).strokeBorder(Color.stInputBorder, lineWidth: 1)
        .allowsHitTesting(false)
    )
    .anchorPreference(key: SettingsSearchFieldAnchorKey.self, value: .bounds) { $0 }
  }
}

/// Inspects live AppKit window/first-responder state and outside clicks so pending results never
/// reveal a panel if focus, key-window, modal state, or background clicks happened before SwiftUI
/// updated `@FocusState` (#4928). Uses `HistoryClickMonitoring` (`@Environment(\.historyClickMonitor)`)
/// so the live `NSEvent` registration stays in `EnviousWisprDesktopEffects`.
private struct SettingsSearchFocusProbe: NSViewRepresentable {
  let model: SettingsSearchModel
  var isFocused: FocusState<Bool>.Binding
  var isBlocked: () -> Bool
  @Environment(\.historyClickMonitor) private var clickMonitor

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    wire(view, coordinator: context.coordinator)
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    wire(nsView, coordinator: context.coordinator)
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.stopMonitoring()
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  private func wire(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.update(model: model, probeView: nsView, monitor: clickMonitor)
    let focusBinding = isFocused
    let blocked = isBlocked
    model.canPresentPendingPanel = { [weak nsView] in
      guard focusBinding.wrappedValue, !blocked() else { return false }
      guard let nsView, let window = nsView.window else { return true }
      // Gate `isKeyWindow` on `NSApp.isActive` so background AX drives can still reveal results
      // when focused in the search field (#4928 UAT).
      guard !NSApp.isActive || window.isKeyWindow, window.attachedSheet == nil,
        let responder = window.firstResponder as? NSView
      else { return false }
      let fieldRect = nsView.convert(nsView.bounds, to: nil)
      let responderRect = responder.convert(responder.bounds, to: nil)
      return responder === nsView || responder.isDescendant(of: nsView)
        || responderRect.intersects(fieldRect)
    }
  }

  @MainActor final class Coordinator {
    private weak var model: SettingsSearchModel?
    private weak var probeView: NSView?
    private var monitor: (any HistoryClickMonitoring)?
    private var mouseToken: Any?
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?

    func update(
      model: SettingsSearchModel, probeView: NSView, monitor: (any HistoryClickMonitoring)?
    ) {
      self.model = model
      self.probeView = probeView
      if resignObserver == nil {
        resignObserver = NotificationCenter.default.addObserver(
          forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
          MainActor.assumeIsolated { self?.handleAppResignActive() }
        }
      }
      if self.monitor !== monitor { stopMouseMonitoring() }
      self.monitor = monitor
      guard mouseToken == nil, let monitor else { return }
      mouseToken = monitor.install { [weak self] event in
        guard event.type == .leftMouseDown else { return }
        self?.handleMouseDown(event)
      }
    }

    func stopMonitoring() {
      stopMouseMonitoring()
      if let resignObserver {
        NotificationCenter.default.removeObserver(resignObserver)
        self.resignObserver = nil
      }
      model?.canPresentPendingPanel = { false }
      model = nil
    }

    private func stopMouseMonitoring() {
      if let mouseToken { monitor?.remove(mouseToken) }
      mouseToken = nil
      monitor = nil
    }

    private func handleAppResignActive() {
      guard let model, model.isPanelPresented, !model.showsPanel,
        probeView?.window != nil
      else { return }
      model.dismissPanel()
    }

    private func handleMouseDown(_ event: NSEvent) {
      guard let model, let probeView, let window = probeView.window, event.window === window
      else { return }
      let fieldRect = probeView.convert(probeView.bounds, to: nil)
      guard !fieldRect.contains(event.locationInWindow) else {
        model.prepareForSearch()
        return
      }
      guard model.isPanelPresented, !model.showsPanel else { return }
      model.dismissPanel()
    }

    deinit {
      if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }
  }
}

/// The dropdown under the search field (#3482 plan §3.3, founder's Slack-style mockup): about
/// 440 pt wide, about eight rows tall, scrolling inside itself. Only `st*` tokens, so it follows
/// Light and Dark.
struct SettingsSearchPanel: View {
  let model: SettingsSearchModel
  /// The height the window leaves under the search field. The list never grows past it, so at the
  /// smallest window every row, and the selected one, stays on screen.
  var availableHeight: CGFloat = .infinity
  let choose: (SettingsSearchRequest) -> Void

  static let rowHeight: CGFloat = 52
  static let visibleRows: CGFloat = 8
  static let fadeHeight: CGFloat = 28

  @State private var rowsHeight: CGFloat = 0

  var body: some View {
    Group {
      if model.showsNoResults {
        message(SettingsSearchCopy.noResults(model.query.trimmingCharacters(in: .whitespaces)))
      } else if !model.results.isEmpty {
        let height = Self.listHeight(available: availableHeight)
        let overflows = rowsHeight > height
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 2) {
              ForEach(model.results, id: \.entryID) { result in
                row(result).id(result.entryID)
              }
            }
            .padding(6)
            .background(
              GeometryReader { rows in
                Color.clear
                  .onAppear { rowsHeight = rows.size.height }
                  .onChange(of: rows.size.height) { _, new in rowsHeight = new }
              })
          }
          // #5406: a soft fade says more results follow, as in What's New. The same room below the
          // rows lets the last one, and one selected with the arrow keys, sit clear of it.
          .safeAreaPadding(.bottom, overflows ? Self.fadeHeight : 0)
          .overlay(alignment: .bottom) {
            if overflows {
              LinearGradient(
                colors: [Color.stSectionBg.opacity(0), Color.stSectionBg],
                startPoint: .top, endPoint: .bottom
              )
              .frame(height: Self.fadeHeight)
              .allowsHitTesting(false)
              .accessibilityHidden(true)
            }
          }
          .frame(maxHeight: height)
          .onChange(of: model.selectedEntryID) { _, id in
            if let id { proxy.scrollTo(id) }
          }
        }
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .background(Color.stSectionBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(Color.stInputBorder, lineWidth: 1)
        .allowsHitTesting(false)
    )
    .shadow(color: .black.opacity(0.28), radius: 18, y: 8)
  }

  /// About eight rows, or less when the window leaves less (the panel's own 1 pt border included).
  static func listHeight(available: CGFloat) -> CGFloat {
    max(0, min(rowHeight * visibleRows, available - 2))
  }

  private func message(_ text: String) -> some View {
    Text(text)
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
  }

  private func row(_ result: SettingsSearchResult) -> some View {
    let selected = result.entryID == model.selectedEntryID
    let id = SettingsMapID(rawValue: result.entryID)
    let title = id.map(SettingsSearchPresentation.title(of:)) ?? result.entryID
    let breadcrumb = id.map(SettingsSearchPresentation.breadcrumb(of:)) ?? ""
    let secondary: Color = selected ? .white : .stTextSecondary
    return Button {
      if let request = model.request(for: result.entryID) { choose(request) }
    } label: {
      HStack(alignment: .center, spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.stRowLabel)
            .foregroundStyle(selected ? Color.white : Color.stTextPrimary)
            .lineLimit(1)
          if !breadcrumb.isEmpty {
            Text(breadcrumb).font(.stHelper).foregroundStyle(secondary).lineLimit(1)
          }
          if let hint = result.hint {
            Text(SettingsSearchCopy.matches(hint))
              .font(.stHelper).foregroundStyle(secondary).lineLimit(1)
          }
        }
        Spacer(minLength: 8)
        if selected {
          Text(SettingsSearchCopy.returnHint)
            .font(.stHelper)
            .foregroundStyle(.white)
            .accessibilityHidden(true)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        selected ? Color.stAccentSolid : Color.clear,
        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// Calls `onClose` when the window holding this view closes. The main window can stay retained
/// after closing (AppWindowCoordinator), so its search must be reset explicitly (#3482 §3.4).
struct SettingsWindowCloseObserver: NSViewRepresentable {
  let onClose: @MainActor () -> Void

  func makeNSView(context: Context) -> NSView { NSView() }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.onClose = onClose
    DispatchQueue.main.async { context.coordinator.observe(nsView.window) }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  @MainActor final class Coordinator {
    var onClose: @MainActor () -> Void = {}
    private weak var window: NSWindow?
    // Written only on the main actor; read once more by deinit to remove the observer.
    nonisolated(unsafe) private var token: NSObjectProtocol?

    func observe(_ window: NSWindow?) {
      guard let window, window !== self.window else { return }
      if let token { NotificationCenter.default.removeObserver(token) }
      self.window = window
      token = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.onClose() }
      }
    }

    deinit {
      if let token { NotificationCenter.default.removeObserver(token) }
    }
  }
}

extension View {
  /// While the search dropdown is open the page and sidebar stay mounted and look the same, but
  /// cannot be clicked or reached by VoiceOver (#3482 §3.4); drafts and local state survive.
  func searchPanelBlocksBackground(_ isOpen: Bool) -> some View {
    allowsHitTesting(!isOpen).accessibilityHidden(isOpen)
  }
}

extension FocusedValues {
  /// The focused main window's "Find Settings" action (#3482 §3.3): focus its search field and
  /// show a retained search. Nil when no main window is focused, so the command is disabled.
  @Entry var settingsFind: (@MainActor () -> Void)?
}

/// Edit › Find Settings (Command-F), routed to the focused main window (#3482 §3.3).
package struct FindSettingsCommand: Commands {
  @FocusedValue(\.settingsFind) private var find

  package init() {}

  package var body: some Commands {
    CommandGroup(after: .textEditing) {
      Button(String(localized: SettingsSearchCopy.findSettings)) { find?() }
        .keyboardShortcut("f", modifiers: .command)
        .disabled(find == nil)
    }
  }
}
