import AppKit
import EnviousWisprCore
import EnviousWisprStorage
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPostProcessing

/// #4901, #5472: protects the shared library toolbar (`LibraryToolbar`) on Snippets and
/// Dictionary at 750 pt through 1100 pt, search field identity across reflow and Mass edit
/// transitions, the Your Words column line, and `SearchActionToolbarLayout` contracts.
@MainActor
@Suite("Snippets and Dictionary toolbar layout (#4901)", .tags(.productOutcome))
struct SnippetsAndDictionaryToolbarLayoutTests {
  /// The width the side rail #5007 replaced with the top tab strip took from the pane: the
  /// 216 pt rail plus its 16 pt column gap (YourWordsView.swift at 513c302d9).
  static let removedRailWidth: CGFloat = 216 + 16
  /// At the narrow pane the top tab strip wraps onto more lines, which pushes the Your Words
  /// toolbar to the bottom edge of the usual 760 pt test window; a taller window keeps it clickable.
  static let narrowPaneHeight: CGFloat = 1_000

  init() { _ = NSApplication.shared }

  private struct AnchorSnapshot: Equatable {
    var width: CGFloat = 0
    var rects: [SettingsMapID: CGRect] = [:]
  }

  @MainActor
  private final class ObservedState {
    var anchors = AnchorSnapshot()
    var headerHeight: CGFloat = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func signal() {
      let current = waiters
      waiters.removeAll(keepingCapacity: true)
      for c in current { c.resume() }
    }
    func next() async { await withCheckedContinuation { waiters.append($0) } }
  }

  private func pumpUntil(
    _ host: NSHostingView<some View>, window: NSWindow, state: ObservedState, width: CGFloat,
    height: CGFloat = 760, condition: @escaping @MainActor () -> Bool = { true }
  ) async throws {
    let rect = NSRect(x: 0, y: 0, width: width, height: height)
    window.setContentSize(rect.size); host.frame = rect
    host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    let ready = { abs(state.anchors.width - width) < 0.5 && condition() }
    if ready() { return }
    do {
      try await withThrowingTimeout(seconds: 5) { @MainActor in
        while !ready() && !Task.isCancelled {
          await Task.yield(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
          if ready() || Task.isCancelled { break }
          await withTaskCancellationHandler { await state.next() } onCancel: { Task { @MainActor in state.signal() } }
        }
      }
    } catch {
      let seen = state.anchors.rects.map { "\($0.key)=\($0.value.integral)" }.sorted().joined(separator: " ")
      Issue.record("pumpUntil(width: \(width), height: \(height)) never settled: anchor width \(state.anchors.width), header \(state.headerHeight), condition \(condition()), anchors [\(seen)]")
      throw error
    }
    host.layoutSubtreeIfNeeded()
  }

  private func withObservedPage(
    _ rootView: some View, width: CGFloat,
    body: @MainActor (NSHostingView<AnyView>, NSWindow, ObservedState) async throws -> Void
  ) async throws {
    let state = ObservedState()
    let observed = rootView
      .overlayPreferenceValue(DictionaryPinnedHeaderHeightKey.self) { h in
        Color.clear.onChange(of: h, initial: true) { _, n in MainActor.assumeIsolated { state.headerHeight = n; state.signal() } }
          .allowsHitTesting(false).accessibilityHidden(true)
      }
      .overlayPreferenceValue(SettingsRevealAnchorKey.self) { places in
        GeometryReader { g in
          let snap = AnchorSnapshot(width: g.size.width, rects: places.mapValues { g[$0.bounds] })
          Color.clear.onChange(of: snap, initial: true) { _, n in MainActor.assumeIsolated { state.anchors = n; state.signal() } }
        }.allowsHitTesting(false).accessibilityHidden(true)
      }
    let host = NSHostingView(rootView: AnyView(observed))
    host.frame = NSRect(x: 0, y: 0, width: width, height: 760)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    defer { window.contentView = nil; window.close() }
    try await pumpUntil(host, window: window, state: state, width: width)
    try await body(host, window, state)
  }

  /// `point` is in the page's anchor space. Once the window is ordered front, macOS 26 draws the
  /// page about 40 pt lower in the host while the anchors stay put (enviousm1), so the click is
  /// shifted by the search field's measured offset between the two.
  private func click(at point: CGPoint, in host: NSView, window: NSWindow, state: ObservedState) {
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)); window.orderFrontRegardless()
    host.layoutSubtreeIfNeeded()
    var dy: CGFloat = 0
    if let field = searchField(in: host, matching: "Search words"), let anchor = state.anchors.rects[.yourWordsSearch] {
      dy = frameInHost(field, host: host).midY - anchor.midY
    }
    let loc = NSPoint(x: point.x, y: host.bounds.height - (point.y + dy))
    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      if let e = NSEvent.mouseEvent(
        with: t, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { window.sendEvent(e) }
    }
    host.layoutSubtreeIfNeeded()
  }

  private func searchField(in view: NSView, matching fragment: String) -> NSTextField? {
    for sub in view.subviews {
      if let tf = sub as? NSTextField,
        (tf.placeholderString?.localizedCaseInsensitiveContains(fragment) ?? false)
          || (tf.accessibilityLabel()?.localizedCaseInsensitiveContains(fragment) ?? false) { return tf }
      if let found = searchField(in: sub, matching: fragment) { return found }
    }
    return nil
  }

  private func frameInHost(_ view: NSView, host: NSView) -> CGRect {
    let r = view.convert(view.bounds, to: host)
    return host.isFlipped ? r : CGRect(x: r.minX, y: host.bounds.height - r.maxY, width: r.width, height: r.height)
  }

  private func lineHeight(_ title: String, size: EnviousButtonFace.Size, image: String? = nil) -> CGFloat {
    let b = Button(action: {}) { EnviousButtonLabel(LocalizedStringResource(stringLiteral: title), size: size, systemImage: image) }
      .settingsButton(shape: .roundedRect, size: size, isEnabled: true).fixedSize()
    return NSHostingView(rootView: b).fittingSize.height
  }

  @Test("Snippets toolbar fits single-line buttons and full placeholder across 750, 820, inline boundary, 1100, and empty trailing alignment")
  func snippetsToolbarGeometry() async throws {
    let home = try SettingsMapRenderingTests.Home()
    let coordinator = SnippetsCoordinator(manager: SnippetsManager(fileURL: home.directory.appending(path: "snippets.json")))
    await coordinator.started()
    let lineH = lineHeight("Import", size: .medium, image: "square.and.arrow.down")
    let placeholderW = ceil(NSAttributedString(
      string: String(localized: SettingsItemCopy.Snippets.search),
      attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .regular)]).size().width)
    let ids: [SettingsMapID] = [.snippetsImport, .snippetsExport, .snippetsAdd]
    let w750 = SettingsRenderGeometry.pageWidth(window: 750), w1100 = SettingsRenderGeometry.pageWidth(window: 1100)

    try await withObservedPage(SnippetsView().environment(coordinator).environment(home.settings), width: w750) { host, window, state in
      try await pumpUntil(host, window: window, state: state, width: w750) {
        ids.allSatisfy { state.anchors.rects[$0] != nil } && state.anchors.rects[.snippetsSearch] != nil
      }
      let tf750 = try #require(searchField(in: host, matching: "Search snippets"))
      let sr750 = try #require(state.anchors.rects[.snippetsSearch])
      #expect(frameInHost(tf750, host: host).width >= placeholderW && sr750.width >= 360)
      let b750 = try ids.map { try #require(state.anchors.rects[$0]) }
      for r in b750 {
        #expect(r.height <= lineH + 1.5 && r.midY > sr750.midY + 12)
        #expect(r.minX >= SettingsLayout.contentH - 1 && r.maxX <= w750 - SettingsLayout.contentH + 1)
      }
      #expect(b750[0].intersects(b750[1]) == false && b750[0].intersects(b750[2]) == false && b750[1].intersects(b750[2]) == false)

      for winW in [820 as CGFloat, 1100] {
        let pw = SettingsRenderGeometry.pageWidth(window: winW)
        try await pumpUntil(host, window: window, state: state, width: pw) {
          guard let a = state.anchors.rects[.snippetsAdd], let s = state.anchors.rects[.snippetsSearch] else { return false }
          return abs(a.midY - s.midY) < 6
        }
        let tf = try #require(searchField(in: host, matching: "Search snippets"))
        let sr = try #require(state.anchors.rects[.snippetsSearch])
        #expect(frameInHost(tf, host: host).width >= placeholderW)
        for id in ids {
          let r = try #require(state.anchors.rects[id])
          #expect(r.height <= lineH + 1.5 && abs(r.midY - sr.midY) < 6 && r.minX > sr.maxX && r.maxX <= pw - SettingsLayout.contentH + 1)
        }
      }

      var sawStacked = false, firstInline: CGFloat?, w = w750
      while w <= SettingsRenderGeometry.pageWidth(window: 820) {
        try await pumpUntil(host, window: window, state: state, width: w)
        let sr = try #require(state.anchors.rects[.snippetsSearch]), add = try #require(state.anchors.rects[.snippetsAdd])
        let tf = try #require(searchField(in: host, matching: "Search snippets"))
        if abs(add.midY - sr.midY) < 6 { firstInline = w; #expect(frameInHost(tf, host: host).width >= placeholderW); break }
        sawStacked = true; w += 2
      }
      #expect(sawStacked && firstInline != nil)

      for s in coordinator.snippets { _ = coordinator.admitDelete(s) }
      try await pumpUntil(host, window: window, state: state, width: w750) { state.anchors.rects[.snippetsSearch] == nil && state.anchors.rects[.snippetsImport] != nil }
      try await pumpUntil(host, window: window, state: state, width: w1100) { state.anchors.rects[.snippetsSearch] == nil && state.anchors.rects[.snippetsImport] != nil }
      let wideImp = try #require(state.anchors.rects[.snippetsImport]), wideAdd = try #require(state.anchors.rects[.snippetsAdd])
      #expect(wideImp.minX > w1100 / 2 && abs(wideAdd.midY - wideImp.midY) < 4)
      #expect(abs(wideAdd.maxX - (w1100 - SettingsLayout.contentH - SettingsLayout.rowPaddingH)) < 3)
    }
  }

  private struct ProposalProbe: Layout {
    let width: CGFloat
    func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
      subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
    }
    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
      subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: width, height: nil))
    }
  }

  @Test("SearchActionToolbarLayout handles inline equality, stacking, DE/ES-width wrapping, zero actions, and nil/infinity/zero proposals")
  func layoutContractHandlesBreakpointsAndEdgeProposals() {
    func box(_ w: CGFloat, _ h: CGFloat) -> some View { Color.blue.frame(width: w, height: h).fixedSize() }
    let toolbar = SearchActionToolbarLayout(minSearchWidth: 180) {
      Color.red.frame(height: 32); WrappingHStack(spacing: 8) { box(76, 28); box(36, 28) }
    }
    #expect(NSHostingView(rootView: toolbar.frame(width: 310)).fittingSize == CGSize(width: 310, height: 32))
    #expect(NSHostingView(rootView: toolbar.frame(width: 309)).fittingSize == CGSize(width: 309, height: 70))
    #expect(NSHostingView(rootView: toolbar.frame(width: 160)).fittingSize == CGSize(width: 160, height: 70))
    let wideBoxes = SearchActionToolbarLayout(minSearchWidth: 200) {
      Color.red.frame(height: 32); WrappingHStack(spacing: 8) { box(165, 28); box(110, 28) }
    }
    #expect(NSHostingView(rootView: wideBoxes.frame(width: 200)).fittingSize == CGSize(width: 200, height: 106))
    let noActions = SearchActionToolbarLayout(minSearchWidth: 180) { Color.red.frame(height: 32); WrappingHStack(spacing: 8) {} }
    #expect(NSHostingView(rootView: noActions.frame(width: 240)).fittingSize == CGSize(width: 240, height: 32))
    #expect(NSHostingView(rootView: toolbar.fixedSize()).fittingSize == CGSize(width: 310, height: 32))
    #expect(NSHostingView(rootView: ProposalProbe(width: .infinity) { toolbar }).fittingSize == CGSize(width: 310, height: 32))
    #expect(NSHostingView(rootView: ProposalProbe(width: 0) { toolbar }).fittingSize == CGSize(width: 180, height: 70))
  }

  @Test("Dictionary Your Words uses the Snippets toolbar: Import, Export, Add word after the search, medium, Mass edit on the column line")
  func dictionaryToolbarGeometry() async throws {
    let (home, words) = try SettingsMapRenderingTests.dictionaryHome()
    try await #require(words.add(CustomWord(canonical: "AlphaCustomTerm")) == nil)
    try await #require(words.add(CustomWord(canonical: "BetaCustomTerm")) == nil)
    let lineH = lineHeight("Import", size: .medium, image: "square.and.arrow.down")
    let massLineH = lineHeight("Mass edit", size: .regular)
    let dictPlaceholderW = ceil(NSAttributedString(
      string: "Search words",
      attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .regular)]).size().width)
    let ids: [SettingsMapID] = [.yourWordsImport, .yourWordsExport, .yourWordsAdd]
    // #5007 removed the 232 pt side rail; `wNarrow` is the narrow pane the rail used to leave,
    // so the stacked toolbar stays covered for longer translations.
    let wNarrow = SettingsRenderGeometry.pageWidth(window: 750) - Self.removedRailWidth
    let w1100 = SettingsRenderGeometry.pageWidth(window: 1100)
    let page = DictionaryPageView(selection: .constant(.yourWords), helpTourWay: .constant(.learns))
      .environment(home.settings).environment(words)
    let allIDs = ids + [.yourWordsSearch, .yourWordsMassEdit, .yourWordsCategoryFilter]

    try await withObservedPage(page, width: w1100) { host, window, state in
      try await pumpUntil(host, window: window, state: state, width: w1100) {
        allIDs.allSatisfy { state.anchors.rects[$0] != nil }
      }
      let sr = try #require(state.anchors.rects[.yourWordsSearch])
      let tf = try #require(searchField(in: host, matching: "Search words"))
      #expect(frameInHost(tf, host: host).width >= dictPlaceholderW)
      let b = try ids.map { try #require(state.anchors.rects[$0]) }
      for r in b {
        #expect(r.height <= lineH + 1.5 && abs(r.midY - sr.midY) < 6 && r.minX > sr.maxX)
        #expect(r.maxX <= w1100 - SettingsLayout.contentH + 1)
      }
      // Snippets' order: Import, Export, then the filled Add word last.
      #expect(b[0].maxX < b[1].minX && b[1].maxX < b[2].minX)
      // Mass edit sits on the column-name line under the filters, at the trailing end.
      let mass = try #require(state.anchors.rects[.yourWordsMassEdit])
      let cat = try #require(state.anchors.rects[.yourWordsCategoryFilter])
      #expect(mass.height <= massLineH + 1.5 && mass.minY > cat.maxY)
      #expect(abs(mass.maxX - b[2].maxX) < 2)
    }

    // #5268: the switching card is closed (its Dismiss button), a real user state: in this
    // narrow pane its wrapped text pushed the toolbar below the part of the test window that
    // takes clicks.
    home.settings.switchingCardHiddenOnYourWords = true
    try await withObservedPage(page, width: wNarrow) { host, window, state in
      try await pumpUntil(host, window: window, state: state, width: wNarrow, height: Self.narrowPaneHeight) {
        allIDs.allSatisfy { state.anchors.rects[$0] != nil }
      }
      let tf = try #require(searchField(in: host, matching: "Search words"))
      let sr = try #require(state.anchors.rects[.yourWordsSearch])
      let catIdle = try #require(state.anchors.rects[.yourWordsCategoryFilter])
      let tfW = frameInHost(tf, host: host).width
      #expect(tf.placeholderString == "Search words" && tfW >= dictPlaceholderW)
      let catalog = RepoRoot.url.appending(path: "Sources/EnviousWispr/Resources/Localizable.xcstrings")
      let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
      let locs = try #require(((root["strings"] as? [String: Any])?["Search words"] as? [String: Any])?["localizations"] as? [String: Any])
      let bodyFont = NSFont.systemFont(ofSize: 14, weight: .regular)
      for lang in ["en", "de", "es", "fr"] {
        let text = lang == "en" ? "Search words" : try #require(((locs[lang] as? [String: Any])?["stringUnit"] as? [String: String])?["value"])
        let width = ceil(NSAttributedString(string: text, attributes: [.font: bodyFont]).size().width)
        #expect(width <= tfW, "Dictionary \(lang) placeholder \(width) pt exceeds \(tfW) pt")
      }
      // Too narrow for one row: the buttons sit under the search, each on one line, inside the card.
      let b = try ids.map { try #require(state.anchors.rects[$0]) }
      for r in b {
        #expect(r.height <= lineH + 1.5 && r.midY > sr.midY + 12)
        #expect(r.minX >= SettingsLayout.contentH - 1 && r.maxX <= wNarrow - SettingsLayout.contentH + 1)
      }
      #expect(!b[0].intersects(b[1]) && !b[1].intersects(b[2]) && !b[0].intersects(b[2]))

      let mass = try #require(state.anchors.rects[.yourWordsMassEdit])
      #expect(mass.maxX <= wNarrow - SettingsLayout.contentH + 1 && mass.minY > catIdle.maxY)
      let idleH = state.headerHeight
      click(at: CGPoint(x: mass.midX, y: mass.midY), in: host, window: window, state: state)
      try await pumpUntil(host, window: window, state: state, width: wNarrow, height: Self.narrowPaneHeight) {
        state.anchors.rects[.yourWordsMassEdit] == nil && state.anchors.rects[.yourWordsCategoryFilter] != nil
          && state.headerHeight > 0
      }
      // The bulk actions replace Mass edit on the same line: nothing above it moves, and the
      // pinned header grows only when the actions need a line of their own.
      let catSel = try #require(state.anchors.rects[.yourWordsCategoryFilter])
      #expect(abs(catSel.minY - catIdle.minY) <= 2)
      #expect(state.headerHeight >= idleH - 1)
    }
  }

  @Test("Dictionary toolbar at 815 to 875 pt windows: one row or search above the buttons, never past the card")
  func dictionaryToolbarNarrowWindows() async throws {
    let (home, words) = try SettingsMapRenderingTests.dictionaryHome()
    try await #require(words.add(CustomWord(canonical: "AlphaCustomTerm")) == nil)
    let ids: [SettingsMapID] = [.yourWordsImport, .yourWordsExport, .yourWordsAdd]
    let page = DictionaryPageView(selection: .constant(.yourWords), helpTourWay: .constant(.learns))
      .environment(home.settings).environment(words)
    let start = SettingsRenderGeometry.pageWidth(window: 815)
    try await withObservedPage(page, width: start) { host, window, state in
      var rows: [String] = []
      for winW in stride(from: 815 as CGFloat, through: 875, by: 10) {
        let pw = SettingsRenderGeometry.pageWidth(window: winW)
        try await pumpUntil(host, window: window, state: state, width: pw) {
          (ids + [.yourWordsSearch]).allSatisfy { state.anchors.rects[$0] != nil }
        }
        let sr = try #require(state.anchors.rects[.yourWordsSearch])
        let b = try ids.map { try #require(state.anchors.rects[$0]) }
        let inline = b.allSatisfy { abs($0.midY - sr.midY) < 6 }
        let stacked = b.allSatisfy { $0.midY > sr.midY + 12 }
        #expect(inline || stacked, "window \(winW): buttons split across rows")
        for r in b { #expect(r.maxX <= pw - SettingsLayout.contentH + 1, "window \(winW): button past the card") }
        rows.append("\(Int(winW)): \(inline ? "one row" : "search above buttons"), search \(Int(sr.width)) pt")
      }
      print("Your Words toolbar by window width: " + rows.joined(separator: "; "))
    }
  }

  @Test("Your Words column line: Mass edit controls beside the names when they fit, on their own line above when not")
  func wordTableHeaderLayoutStacksWhenCrowded() {
    func box(_ w: CGFloat, _ h: CGFloat) -> some View { Color.blue.frame(width: w, height: h).fixedSize() }
    func header(controls: CGFloat) -> some View {
      WordTableHeaderLayout { box(60, 16); box(60, 16); box(58, 22); box(controls, 28) }
    }
    // Text columns: 600 - 58 - 2 * 12 = 518, split 1.4 : 1 = 302.2 + 215.8; the second name
    // ends at 302.2 + 12 + 60 = 374.2, so controls up to 600 - 374.2 - 12 = 213.8 pt fit beside it.
    #expect(NSHostingView(rootView: header(controls: 213).frame(width: 600)).fittingSize == CGSize(width: 600, height: 28))
    #expect(NSHostingView(rootView: header(controls: 215).frame(width: 600)).fittingSize == CGSize(width: 600, height: 28 + 8 + 22))
  }

  @Test("Dictionary search preserves mounted NSTextField identity across toolbar reflow and Mass edit show/hide")
  func searchFieldPreservesIdentityAcrossReflowAndZeroMatches() async throws {
    let (home, words) = try SettingsMapRenderingTests.dictionaryHome()
    try await #require(words.add(CustomWord(canonical: "AlphaCustomTerm")) == nil)
    // #5007: the narrow pane the removed side rail used to leave; see dictionaryToolbarGeometry.
    let w1100 = SettingsRenderGeometry.pageWidth(window: 1100)
    let w750 = SettingsRenderGeometry.pageWidth(window: 750) - Self.removedRailWidth

    // #5007: the two widths sit on opposite sides of the table's 640 pt alias-column decision
    // (the card is the pane less the page's side padding), so this resize also shows and hides
    // the Fixes when you say column under the same mounted search field.
    let showsAliases = CustomTermsSection<EmptyView>.showsAliasColumn(contentWidth:)
    #expect(showsAliases(w1100 - 2 * SettingsLayout.contentH))
    #expect(!showsAliases(w750 - 2 * SettingsLayout.contentH))

    try await withObservedPage(DictionaryPageView(selection: .constant(.yourWords), helpTourWay: .constant(.learns)).environment(home.settings).environment(words), width: w1100) { host, window, state in
      let initial = try #require(searchField(in: host, matching: "Search words")), id = ObjectIdentifier(initial)
      #expect(window.makeFirstResponder(initial))
      let editor = try #require(initial.currentEditor() as? NSTextView)

      try await pumpUntil(host, window: window, state: state, width: w750) {
        guard let a = state.anchors.rects[.yourWordsAdd], let s = state.anchors.rects[.yourWordsSearch] else { return false }
        return a.midY > s.midY + 12
      }
      #expect(ObjectIdentifier(try #require(searchField(in: host, matching: "Search words"))) == id)

      editor.insertText("zzzz-no-match", replacementRange: editor.selectedRange())
      try await pumpUntil(host, window: window, state: state, width: w750) { state.anchors.rects[.yourWordsMassEdit] == nil }
      let zeroMatch = try #require(searchField(in: host, matching: "Search words"))
      #expect(ObjectIdentifier(zeroMatch) == id && window.firstResponder === zeroMatch.currentEditor())

      editor.selectAll(nil); editor.delete(nil)
      try await pumpUntil(host, window: window, state: state, width: w1100) {
        guard let a = state.anchors.rects[.yourWordsAdd], let s = state.anchors.rects[.yourWordsSearch],
          state.anchors.rects[.yourWordsMassEdit] != nil else { return false }
        return abs(a.midY - s.midY) < 6
      }
      let restored = try #require(searchField(in: host, matching: "Search words"))
      #expect(ObjectIdentifier(restored) == id && window.firstResponder === restored.currentEditor())
    }
  }
  // MARK: - #5007 Your Words table columns

  private struct CellFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
      value.merge(nextValue()) { $1 }
    }
  }

  @MainActor
  private final class CellFrames {
    var frames: [String: CGRect] = [:]
  }

  /// One table line through the production `WordTableLayout`, each cell reporting its frame.
  private func tableLine(_ name: String, cells: [String], actionWidth: CGFloat) -> some View {
    WordTableLayout {
      ForEach(Array(cells.enumerated()), id: \.offset) { index, text in
        Text(text).lineLimit(2).background(
          GeometryReader { g in
            Color.clear.preference(key: CellFrameKey.self, value: ["\(name)\(index)": g.frame(in: .named("table"))])
          })
      }
      Color.clear.frame(width: actionWidth, height: 22).background(
        GeometryReader { g in
          Color.clear.preference(key: CellFrameKey.self, value: ["\(name)action": g.frame(in: .named("table"))])
        })
    }
  }

  @Test("Your Words table: 640 pt content-width boundary, and header and row columns line up at either column count")
  func wordTableColumnsLineUp() async throws {
    #expect(!CustomTermsSection<EmptyView>.showsAliasColumn(contentWidth: 639.5))
    #expect(CustomTermsSection<EmptyView>.showsAliasColumn(contentWidth: 640))
    #expect(CustomTermsSection<EmptyView>.aliasColumnMinContentWidth == 640)

    let actionWidth: CGFloat = 58
    for (width, columns) in [(CGFloat(760), 3), (CGFloat(600), 2)] {
      let header = Array(["Word", "Category", "Fixes when you say"].prefix(columns))
      let row = Array(["Kubernetes", "Brand · used 3 times", "cube nets, cooper netties"].prefix(columns))
      let recorded = CellFrames()
      let root = VStack(spacing: 0) {
        tableLine("h", cells: header, actionWidth: actionWidth)
        tableLine("r", cells: row, actionWidth: actionWidth)
      }
      .coordinateSpace(name: "table")
      .frame(width: width)
      .onPreferenceChange(CellFrameKey.self) { frames in MainActor.assumeIsolated { recorded.frames = frames } }
      let host = NSHostingView(rootView: root)
      host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
      let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false; window.contentView = host
      defer { window.contentView = nil; window.close() }
      host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
      try await withThrowingTimeout(seconds: 5) { @MainActor in
        while recorded.frames.count < 2 * (columns + 1) && !Task.isCancelled {
          await Task.yield(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
      }

      let widths = WordTableLayout.textColumnWidths(width: width, actionWidth: actionWidth, textColumns: columns)
      #expect(widths.count == columns)
      var expectedX: CGFloat = 0
      for index in 0..<columns {
        let h = try #require(recorded.frames["h\(index)"]), r = try #require(recorded.frames["r\(index)"])
        #expect(abs(h.minX - expectedX) < 0.5 && abs(r.minX - expectedX) < 0.5, "column \(index) at \(width) pt")
        #expect(r.width <= widths[index] + 0.5)
        expectedX += widths[index] + WordTableLayout.spacing
      }
      let ha = try #require(recorded.frames["haction"]), ra = try #require(recorded.frames["raction"])
      #expect(abs(ha.maxX - width) < 0.5 && abs(ra.maxX - width) < 0.5)
      #expect(abs(widths[0] / widths[1] - 1.4) < 0.001)
    }
  }
}