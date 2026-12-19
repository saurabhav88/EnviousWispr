import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

/// Scrolls the Dictionary page's content pane back to its first row.
///
/// Set by `DictionaryPageView`, which owns the scroll view; read by every paged
/// list inside it. The default is a no-op, so a list rendered outside that
/// pane — a preview, a test — simply does nothing rather than needing a
/// different code path. Mirrors `settingsNavigate`, the settings window's
/// other environment-carried action.
private struct DictionaryScrollToTopKey: EnvironmentKey {
  static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
  var dictionaryScrollToTop: @MainActor () -> Void {
    get { self[DictionaryScrollToTopKey.self] }
    set { self[DictionaryScrollToTopKey.self] = newValue }
  }
}

/// Identity of the zero-height anchor at the top of a Dictionary tab's pane.
enum DictionaryPane {
  static let topAnchor = "dictionaryPaneTop"
}

/// The scrolling pane under the Dictionary tab strip: one per mounted tab
/// (#5007 moved it out of `DictionaryPageView` so `YourWordsTab` can own its pane). It
/// tags its content and lazy top with the drawn tab for search arrival, hands the paged
/// lists their scroll-to-top action, and pins a section header (the Your Words controls)
/// only while it fits.
struct DictionaryTabScroller<Content: View>: View {
  /// The tab this pane draws, as arrival identifies content (#3545).
  let arrivalContent: SettingsArrivalContent
  @ViewBuilder let content: Content

  init(arrivalContent: SettingsArrivalContent, @ViewBuilder content: () -> Content) {
    self.arrivalContent = arrivalContent
    self.content = content()
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Measured heights behind `pinsListControls`.
  @State private var paneHeight: CGFloat = 0
  @State private var pinnedHeaderHeight: CGFloat = 0

  /// Whether the Your Words controls stay at the top while the words scroll.
  ///
  /// Only while they take at most half the pane. In a short window the
  /// controls wrap onto several lines and the tab strip takes its
  /// share too, so a pinned header could cover the whole pane and leave no
  /// word visible (review, PR #3460). Unpinned, they scroll away as they
  /// always did, and the words are reachable again. A tab with no pinned
  /// header reports none, so nothing pins.
  private var pinsListControls: Bool {
    pinnedHeaderHeight > 0 && pinnedHeaderHeight <= paneHeight / 2
  }

  var body: some View {
    // `ScrollViewReader` so a paged list can return to its first row.
    //
    // The scroll offset belongs to THIS view — there is one scroll view
    // per mounted tab — while the page buttons live two levels down, in
    // `CustomTermsSection` and `VocabularyPackDetailSection`. Without a way
    // to reach back up, pressing Next at the bottom of a 50-row page swaps
    // the rows underneath an unchanged offset, so the next page opens
    // somewhere in its middle and the reader has to scroll up to find its
    // start (cloud review, PR #2504).
    //
    // Handed down through the environment as ONE action rather than
    // solved twice: both paged lists are inside this scroll view and the
    // Your Words list has had the same defect since it shipped.
    ScrollViewReader { proxy in
      ScrollView {
        // Lazy only for `pinnedViews`: the Your Words card's controls are a
        // section header that stays at the top while its words scroll
        // (when it fits: `pinsListControls`).
        // Spacing 0 so the header and the words meet as one card; the
        // notices above them carry their own gap (`YourWordsTab`'s banners).
        LazyVStack(
          alignment: .leading, spacing: 0,
          pinnedViews: pinsListControls ? [.sectionHeaders] : []
        ) {
          content
        }
        // #3545: the tab drawn here, carried by every control inside it.
        .environment(\.settingsArrivalContent, arrivalContent)
        .padding(.bottom, SettingsLayout.contentBottom)
        // The anchor the action scrolls to. Zero-height and behind
        // everything, so it changes nothing about the layout.
        .overlay(alignment: .top) {
          Color.clear.frame(height: 0).id(DictionaryPane.topAnchor)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .settingsArrivalViewport()
      // Tagged with the same rendered tab as the content it tops, never the page-only tag
      // this scroll view inherits (#3545).
      .preference(
        key: SettingsArrivalLazyTopKey.self,
        value: SettingsArrivalLazyTop(scrollID: DictionaryPane.topAnchor, content: arrivalContent))
      .background(
        GeometryReader { proxy in
          Color.clear.onAppear { paneHeight = proxy.size.height }
            .onChange(of: proxy.size.height) { _, height in paneHeight = height }
        })
      .onPreferenceChange(DictionaryPinnedHeaderHeightKey.self) { pinnedHeaderHeight = $0 }
      // #5268 §3.5: Help's "Watch how" uses this action too; with Reduce Motion the pane jumps.
      .environment(\.dictionaryScrollToTop) { [reduceMotion] in
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
          proxy.scrollTo(DictionaryPane.topAnchor, anchor: .top)
        }
      }
    }
  }
}

/// #2492 — the Dictionary page (was "Your Words"): a fixed tab strip above an
/// independently-scrolling pane. `SettingsContentView` puts its whole page inside ONE
/// `ScrollView`, and the founder's ask here is the opposite — the tabs never move, only
/// the selected tab's content does. #5007 replaced the left rail with the shared
/// `SettingsTabStrip` every other tabbed Settings page uses, and moved the Your Words
/// body into `YourWordsTab`; this view keeps the strip and the routing. Founder 2026-12-07
/// removed the DICTIONARY heading (#3385) and moved its Enable switch into the Your Words
/// card (`DictionaryEnableRow`).
struct DictionaryPageView: View {
  @Environment(SettingsManager.self) private var settings
  /// The tab on screen. Owned by `SettingsNavigationState` (#3482), so a search result can open
  /// one; the page only reads and sets it, as `AppSettingsView(selection:)` does.
  @Binding var selection: DictionaryTab
  /// The way the Help tour shows. Owned by `SettingsNavigationState` (#5268 §3.5) for the same
  /// reason as `selection`: a search result for a Quick Add step opens the tour's third way.
  @Binding var helpTourWay: HelpTourWay
  /// The Your Words list's search on opening; empty in the app. Lets the render tests reach the
  /// searching state through the real page (#3545).
  var initialSearchQuery = ""
  /// The Your Words export outcome. Here, not in `YourWordsTab`, because the tab unmounts on a
  /// tab switch while an export can still be writing; its late outcome must still show (#5007).
  @State private var exportNotice: CustomWordsExportNotice?

  var body: some View {
    // #3482 §3.4: the window's page owner arrives at the tab strip (a fixed target) and in the
    // scrolled pane; lazy rows are reached by scrolling the pane to its top first.
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      // #5007: the shared strip, as on Dictation, App Settings and Meetings. Each item carries
      // its map id, so search arrival focuses the tab and the map registers it.
      SettingsTabStrip(
        items: DictionaryTab.allCases.map {
          SettingsTabItem(id: $0, icon: $0.icon, label: $0.labelResource, map: $0.mapID)
        },
        selection: $selection
      )
      .frame(maxWidth: .infinity)
      // The old side rail's named group: VoiceOver tells the tabs apart from the page controls.
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text("Dictionary section", comment: "VoiceOver name of the Dictionary tab strip."))

      selectedTabPane
    }
    .padding(.top, SettingsLayout.contentTop)
    .padding(.horizontal, SettingsLayout.contentH)
    .padding(.bottom, SettingsLayout.contentBottom)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .sunlitBackground(.page, base: .stPageBg)
    .tint(.stAccent)
    // 14pt floor for the whole page, matching `SettingsContentView` (founder
    // directive 2026-07-03) — this page opts out of that container's ONE
    // shared ScrollView, not out of its type scale.
    .font(.stBody)
    .alert(
      exportNotice?.title ?? "",
      isPresented: Binding(
        get: { exportNotice != nil },
        set: { if !$0 { exportNotice = nil } }
      )
    ) {
      Button("OK", role: .cancel) { exportNotice = nil }
    } message: {
      Text(exportNotice?.message ?? "")
    }
  }

  /// The tab this view draws, as arrival identifies content (#3545).
  private var drawnTab: SettingsArrivalContent {
    SettingsArrivalContent(page: .dictionary, dictionaryTab: selection)
  }

  /// Only the selected tab is mounted. Your Words brings its own pane (it owns the list
  /// state and its sheets); the other tabs share one.
  @ViewBuilder
  private var selectedTabPane: some View {
    if selection == .yourWords {
      YourWordsTab(exportNotice: $exportNotice, initialSearchQuery: initialSearchQuery)
    } else {
      DictionaryTabScroller(arrivalContent: drawnTab) {
        otherTabContent
      }
      // One scroll view per tab: without the identity SwiftUI reuses it across tabs and a
      // long tab's offset (Help) opens the next tab partway down (#5007 whole-diff review).
      .id(selection)
    }
  }

  @ViewBuilder
  private var otherTabContent: some View {
    switch selection {
    case .yourWords:
      EmptyView()
    case .vocabularyPacks:
      tabWithPausedNotice { VocabPacksSection() }
    case .selfLearning:
      tabWithPausedNotice { SelfLearningSection() }
    case .contacts:
      tabWithPausedNotice { ContactsSection() }
    case .help:
      DictionaryHelpSection(tourWay: $helpTourWay, openTab: { selection = $0 })
    }
  }

  /// A non-Your-Words tab under its paused line (#5007): one notice while Enable Dictionary
  /// is off, above the tab's own content. Your Words carries its notice in its own banners,
  /// because its list section must stay a direct child of the pane's `LazyVStack` to pin.
  private func tabWithPausedNotice<Content: View>(@ViewBuilder _ content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      // The switch lives on Your Words (founder 2026-12-07), so these tabs turn it back on here.
      DictionaryPausedNotice(
        tab: selection, dictionaryEnabled: settings.wordCorrectionEnabled,
        fixLearnedWordsOn: settings.fixLearnedWords,
        turnOn: { settings.wordCorrectionEnabled = true })
      content()
    }
  }
}

/// The one line a Dictionary tab shows while Enable Dictionary is off (#5007). It owns the copy:
/// one sentence per tab saying that dictation stops using what the tab holds, never that the
/// tab's own switches stop (learning and Contacts sync keep their own switches). Help has none.
/// `turnOn` adds a Turn on button: Vocabulary Packs, Self-Learning and Contacts pass it, because
/// the switch is on Your Words only (founder 2026-12-07). Your Words passes nil: its switch row
/// is in the card below the banners.
struct DictionaryPausedNotice: View {
  let tab: DictionaryTab
  let dictionaryEnabled: Bool
  /// Self-Learning only: whether Fix words it learned is on. When the person already turned it
  /// off, turning Dictionary on does not resume anything, so the note names that second switch.
  var fixLearnedWordsOn = true
  var turnOn: (() -> Void)? = nil

  /// The Self-Learning note when Fix words it learned is also off. The two switch names are the
  /// in-app labels.
  static var selfLearningFixOffText: String {
    String(
      localized:
        "Dictionary is off. Turn on Enable Dictionary, then turn on “\(String(localized: LearnFromEditsSettingsPresentation.fixesTitle))” below.",
      comment:
        "Dictionary, Self-Learning tab: note shown while Enable Dictionary is off and Fix words it learned is also off. %@ is the label of the Fix words it learned switch.")
  }

  /// Self-Learning names the switch it turns on; the other tabs keep the short Turn on.
  static func turnOnTitle(for tab: DictionaryTab) -> String {
    tab == .selfLearning
      ? String(localized: "Enable Dictionary", comment: "Dictionary, Self-Learning tab: button in the Dictionary is off note that turns the Enable Dictionary switch on.")
      : turnOnLabel
  }

  static var turnOnLabel: String {
    String(localized: "Turn on", comment: "Dictionary tabs: button in the Dictionary is off note that turns Enable Dictionary back on.")
  }

  static func text(for tab: DictionaryTab) -> LocalizedStringResource? {
    switch tab {
    case .yourWords:
      LocalizedStringResource(
        "Dictionary is off, so word corrections are paused. If AI Polish is on, it can still use the spellings of words you added. Turn on Enable Dictionary to resume corrections.",
        comment:
          "Dictionary, Your Words tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .vocabularyPacks:
      LocalizedStringResource(
        "Dictionary is off, so corrections from your packs are paused. Turn on Enable Dictionary to resume them.",
        comment:
          "Dictionary, Vocabulary Packs tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .selfLearning:
      LocalizedStringResource(
        "Dictionary is off, so learned corrections are paused. Turn on Enable Dictionary to resume them.",
        comment:
          "Dictionary, Self-Learning tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .contacts:
      LocalizedStringResource(
        "Dictionary is off, so name corrections are paused. If AI Polish is on, it can still use these names. Turn on Enable Dictionary to resume corrections.",
        comment:
          "Dictionary, Contacts tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .help:
      nil
    }
  }

  var body: some View {
    if !dictionaryEnabled, let text = Self.text(for: tab) {
      if let turnOn {
        let message =
          tab == .selfLearning && !fixLearnedWordsOn
          ? Self.selfLearningFixOffText : String(localized: text)
        InsetNotice(verbatim: message, systemImage: "pause.circle") {
          Button(action: turnOn) {
            EnviousButtonLabel(verbatim: Self.turnOnTitle(for: tab))
          }
          .settingsButton(.outlined, isEnabled: true)
        }
      } else {
        InsetNotice(text: text, systemImage: "pause.circle")
      }
    }
  }
}
