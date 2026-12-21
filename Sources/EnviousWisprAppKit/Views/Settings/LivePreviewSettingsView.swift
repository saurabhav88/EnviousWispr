import EnviousWisprCore
import EnviousWisprLivePreview
import EnviousWisprModelDelivery
import EnviousWisprServices
import SwiftUI

/// The Live Preview settings page (#2080, redesigned #2154).
///
/// Moved out of Transcription, where it was a sub-section of a page about
/// something else and nobody found it. Measured, and the reason the page
/// exists: exactly 7 of 54 languages are installed on a stock Mac, and the set
/// is not regional, so a French, Italian, Korean, Portuguese, Dutch, Russian or
/// Polish user previously got an empty pill and no way to learn why.
///
/// **#2154 redesign, from the founder's 2026-08-18 mockup.** The page was all
/// configuration and no status: everything on it described settings, nothing
/// described whether the feature was working. Somebody arrives here BECAUSE
/// their preview showed nothing, which makes "is it ready, and if not what do I
/// press" the first question, not the last. Hence the hero card's right column.
struct LivePreviewSettingsView: View {
  /// Narrow environment home, matching every sibling settings page.
  @Environment(SettingsManager.self) private var settings
  @Environment(\.settingsNavigate) private var navigate

  /// **Owned by the WINDOW, not by this page.** Selecting another sidebar
  /// section destroys this view, and with it any `@State` it owned — so a
  /// download in flight lost its bookkeeping and a returning user could start a
  /// second one. `swiftui-mv-first` puts cross-view state in the retained
  /// parent, and `swiftui-task-never-owns-workflows` says a multi-second
  /// workflow like a download must outlive view churn. This page only renders it.
  let packs: LivePreviewPacksModel

  private typealias PreviewCopy = DictationSettingsCopy.Preview

  /// #2123: the preview model's download lifecycle. Optional for the same
  /// reason the speech-engine page's is — a preview or a test may render this
  /// page with no delivery home in the environment.
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?

  /// #2154: the dictation-language picker, opened by the Change button.
  @State private var showLanguageSheet: Bool = false

  /// #2436: the pack catalogue, opened by the Languages row or the bar's remedy.
  ///
  /// **One piece of state, not two, and that is the whole point.** This started as
  /// a `Bool` beside a separate `catalogSearchSeed` string, written together in one
  /// button action. Live UAT measured the seed arriving EMPTY at the sheet on every
  /// presentation, including the first one in a freshly launched process: with
  /// `.sheet(isPresented:)` the content closure reads the seed through a second,
  /// independent `@State` at content-build time, and the value it saw was the one
  /// from before the write. The remedy therefore opened on all 52 rows rather than
  /// the one language the user was sent here for — the entire value grounded review
  /// r2 finding C4 added, silently absent.
  ///
  /// `.sheet(item:)` closes the class rather than the instance: the seed TRAVELS
  /// with the presentation instead of being read back out of view state, so there
  /// is no second value that can be stale. The fresh `id` per request also gives
  /// each presentation its own view identity, which is what lets the sheet's
  /// `State(initialValue:)` take effect more than once.
  ///
  /// Nothing here is testable from a unit test — presentation is SwiftUI's, not
  /// ours — so `#2436` item 6 in the Live UAT spec is this fix's binding evidence,
  /// and it is stated rather than implied.
  @State private var catalogRequest: CatalogRequest?

  /// One catalogue presentation, carrying what it needs to open correctly.
  ///
  /// The bar's remedy seeds `search` with the missing language's NAME so the row a
  /// user was sent here for is already on screen; the Languages row passes nothing,
  /// because no particular language is in question there.
  ///
  /// `id` is fresh per request rather than derived from `search`: two consecutive
  /// remedies for the SAME language must still be two presentations, and an id
  /// equal to the search string would silently make the second one reuse the
  /// first's view identity — the exact failure this type exists to remove.
  private struct CatalogRequest: Identifiable {
    let id = UUID()
    let search: String
  }

  // MARK: - Derived state

  /// Whether APPLE's engine can run here. Still the gate for the pack list and
  /// the active-language summary, which are about Apple's packs specifically.
  @Environment(\.applePreviewSupported) private var isAppleSupported

  /// Whether the universal engine was composable in this build.
  private var universalExists: Bool {
    guard let modelDelivery else { return false }
    // Registration is not enough: a route also needs the bundled tokenizer, and
    // a build missing it would otherwise enable the toggle and offer a Download
    // for an engine that could never run.
    return WhisperPreviewDeliveryWiring.isComposable(modelDelivery: modelDelivery)
  }

  /// Whether APPLE is the engine actually in use. Apple-specific claims — the
  /// active-language summary and the "In use" badge — are only true then.
  private var isUsingApple: Bool { settings.livePreviewEngine == .apple }

  /// **Whether the FEATURE can run at all, which is not the same question.**
  ///
  /// The toggle used to be disabled on `isAppleSupported`, so below macOS 26 a
  /// user could not switch the preview on — correct while Apple's was the only
  /// engine, and the exact dead end #2077 exists to remove now that a second
  /// engine has no OS floor. Gating the feature on one engine's rule is what
  /// `live-preview.md` warns against.
  private var anyEngineAvailable: Bool { isAppleSupported || universalExists }

  /// The toggle's own value, NOT whether a preview could run. Anything the page
  /// says about a live preview is false while this is off. The shipped default is
  /// `SettingsDefaultValues.livePreviewEnabled` and is not restated here.
  private var isPreviewOn: Bool { settings.livePreviewEnabled }

  private var universalState: DeliveryState {
    modelDelivery?.whisperPreviewState ?? .notReady
  }

  /// The status card's answer. One call, so the chip and its detail line can
  /// never describe different states.
  private var status: LivePreviewStatusMapping.Summary {
    previewStatus(isEnabled: isPreviewOn)
  }

  /// #4325: whether Apple's preview would run here right now, so it can stand in while Universal
  /// downloads. The same current-answer guards as the status mapping.
  private var appleCanStandIn: Bool {
    guard isAppleSupported, packs.installingTag == nil, !activeDescribesAnotherLanguage,
      !heartIsStreaming
    else {
      return false
    }
    if case .ready? = currentActive { return true }
    return false
  }

  /// #4325: a meeting is active, so Universal and Whisper Remove wait for it to end.
  private var meetingIsActive: Bool { modelDelivery?.isMeetingActive() ?? false }

  /// #4325: picking an engine. Universal also asks the shared door for its download (even with
  /// Live Preview off: the user asked for the engine); Apple reports both pages' choices so a
  /// download nobody wants any more stops.
  private func choose(_ choice: LivePreviewEngineChoice) {
    Self.choose(choice, settings: settings, modelDelivery: modelDelivery)
  }

  /// The selection decision itself, testable without the page.
  static func choose(
    _ choice: LivePreviewEngineChoice, settings: SettingsManager, modelDelivery: ModelDeliveryHome?
  ) {
    settings.livePreviewEngine = choice
    guard let modelDelivery else { return }
    switch choice {
    case .universal:
      modelDelivery.requestPreviewDownload(meetingActive: modelDelivery.isMeetingActive())
    case .apple:
      modelDelivery.previewChoiceChanged(
        dictationWantsUniversal: false,
        meetingWantsUniversal: settings.meetingLiveWordsEngine == .universal)
    }
  }

  private func previewStatus(isEnabled: Bool) -> LivePreviewStatusMapping.Summary {
    LivePreviewStatusMapping.summary(
      isEnabled: isEnabled,
      engine: settings.livePreviewEngine,
      appleSupported: isAppleSupported,
      universalExists: universalExists,
      universalState: universalState,
      // The universal preview refuses to run while the heart decodes
      // continuously. Read live rather than snapshotted, for the same reason the
      // resolver reads it live: the answer must be current.
      heartIsStreaming: heartIsStreaming,
      // `currentActive`, like every other consumer. It is nil both when nothing
      // has resolved yet and when what resolved is stale; the flag below tells
      // the mapping which, and the mapping checks the flag first. No consumer
      // reads `packs.active` directly, so there is no exception for the next
      // reader to copy.
      active: currentActive,
      // The model refuses to reload while an install runs, so `active` is stale
      // for that whole window and the card must not assert from it.
      anInstallIsInFlight: packs.installingTag != nil,
      // `load()` cannot run during an install, so switching language mid-download
      // leaves `active` describing the previous one. Compare what it was resolved
      // FOR against what is selected NOW rather than assuming they agree.
      activeDescribesAnotherLanguage: activeDescribesAnotherLanguage)
  }

  /// Installed Apple packs, read LIVE from the model rather than snapshotted.
  ///
  /// The reactivity is the founder's actual requirement, not an implementation
  /// detail: "if they download it from the bottom selection table, it should then
  /// pop up into the selector." `install(tag:)` republishes the loaded list on its
  /// way out, so a computed property re-evaluates and the sheet's next open — or
  /// its current render — sees the new language. A stored copy taken when the page
  /// appeared would show a language the user just downloaded as still missing.
  ///
  /// Empty while loading or on a read failure, which is correct: `.failed` means we
  /// could not ask macOS, and offering a language we cannot confirm is installed is
  /// the claim this page is not allowed to make.
  private var installedPackTags: [String] {
    guard case .loaded(let packs) = self.packs.state else { return [] }
    return packs.filter(\.isInstalled).map(\.tag)
  }

  /// **The ONE place the streaming refusal is read, for the same reason
  /// `currentActive` is the one place staleness is decided.**
  ///
  /// Two consumers now: the hero summary, and the universal language row, which
  /// must stop promising output while the resolver is refusing. Read live rather
  /// than snapshotted because the resolver reads it live — a snapshot taken at
  /// view build time can disagree with what pressing record actually does.
  private var heartIsStreaming: Bool {
    WhisperPreviewDeliveryWiring.heartIsStreaming(settings: settings)
  }

  // `universalWillProduceOutput` was deleted with the row that asked it (#2436).
  // Readiness now has exactly one consumer — the status text — and it reads the
  // mapping's `Summary` directly. A second local property re-deriving it, even an
  // unused one, is the shape r8 and r9 of #2154 cost two rounds to remove.

  /// **The ONE place staleness is decided, and every consumer of the resolved
  /// language reads THIS rather than `packs.active`.**
  ///
  /// #2154, cloud review r3. An earlier fix guarded only the status card, so the
  /// language panel still unwrapped `packs.active` directly and the "In use"
  /// badge still derived from it — meaning a value known to describe the
  /// PREVIOUS language kept driving two other surfaces. Three consumers with one
  /// guard between them is not a fix, it is the first of three review rounds.
  ///
  /// nil means "we do not currently know", which every consumer already handles:
  /// the card refuses, the panel hides, the badge marks nothing in use.
  private var currentActive: LivePreviewPacksModel.ActiveLanguage? {
    guard let mode = packs.resolvedMode, mode == previewMode else { return nil }
    return packs.active
  }

  /// #3124: the language the preview itself resolves against, "en-GB" under English (UK)
  /// (`LivePreviewInstaller.previewLanguageMode`). The packs card must describe the pack the
  /// preview will actually use, so it resolves this, never the bare dictation lock.
  private var previewMode: LanguageMode {
    LivePreviewInstaller.previewLanguageMode(
      languageMode: settings.languageMode, stored: settings.englishSpelling)
  }

  /// True when the resolved value exists but describes a language the user has
  /// since moved away from — the state the card reports rather than hides.
  private var activeDescribesAnotherLanguage: Bool {
    guard let mode = packs.resolvedMode else { return false }
    return mode != previewMode
  }

  private var showsApplePacks: Bool {
    LivePreviewEnginePresentation.showsApplePacks(
      isAppleSupported: isAppleSupported, isUsingApple: isUsingApple)
  }

  // MARK: - Body

  var body: some View {
    return SettingsContentView {
      // #3385: the privacy sentence belongs to the PREVIEW, so its short form is
      // this section's note and never a Dictation-wide or shared-component claim.
      VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
        SettingsSectionHeading(map: .id(.sectionLivePreview)) {
          Text(PreviewCopy.privacyNote)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }
        statusBar
      }
      engineSection
      packsSection
    }
    .environment(\.settingsPR1Density, true)
    // **Keyed on the language, not merely on appearance.**
    //
    // A plain `.task` runs once per appearance, and the dictation language can
    // change while this page stays open: the passive suggestion chip locks a
    // language straight into settings (`WisprBootstrapper`), the language sheet
    // does, and since #2154 so does this page's own Change button. The summary
    // would otherwise describe the new mode while the resolved language and the
    // "In use" badge still named the old one — the page contradicting itself in
    // two places at once.
    //
    // Keyed on the VALUE rather than wired to those call sites, so a writer
    // added later is covered without knowing this page exists.
    // `swiftui-view-patterns.md` RULE: swiftui-task-id-cancellation.
    .task(id: previewMode) {
      guard isAppleSupported else { return }
      // Re-read on EVERY appearance. The model outlives this page, so without
      // this a returning user would see the snapshot from whenever they last
      // opened it — past a download that finished meanwhile, past a macOS purge
      // of a staged asset. The catalogue exists precisely because this state is
      // not ours to cache.
      packs.useMode {
        LivePreviewInstaller.previewLanguageMode(
          languageMode: settings.languageMode, stored: settings.englishSpelling)
      }
      await packs.load()
    }
    .sheet(isPresented: $showLanguageSheet) {
      // The same sheet the Transcription page opens, restricted to the same
      // codes through the shared owner. Reproducing that rule here would be a
      // silent failure: an unclaimed code maps to no vendor language and the
      // decoder falls back to auto-detect while the user believes they are
      // locked (#1678).
      LanguageLockSheet(
        lockableCodes: LanguageLockOptions.previewLockableCodes(
          backend: settings.selectedBackend,
          previewEngine: settings.livePreviewEngine,
          installedPackTags: installedPackTags),
        // Re-homed from the help line under the old Change button (#2436): the
        // consequence belongs where the action is taken. **Engine-specific**, because
        // the Auto asymmetry is Apple's alone — telling a universal user their preview
        // "uses your Mac's language" is false about their own engine.
        contextSubtitle: languageHelp,
        // #3124: Apple's preview runs English (UK) only with the en-GB pack installed.
        offersEnglishUK: LanguageLockOptions.previewOffersEnglishUK(
          previewEngine: settings.livePreviewEngine, installedPackTags: installedPackTags))
    }
    .sheet(item: $catalogRequest) { request in
      // The retained model, never a copy: dismissing this sheet mid-install must not
      // cancel the install, because the workflow outlives any presentation.
      //
      // `request.search`, never a separately-read `@State`: see `catalogRequest`.
      LivePreviewPackCatalogSheet(
        packs: packs, initialSearch: request.search)
    }
  }

  // MARK: - Hero card

  // MARK: - Status bar

  /// What is happening, which language, and the switch — on one line (#2436).
  ///
  /// Historical #2436 reason, carried verbatim (current placement below):
  /// Replaces the hero card, its status column and the toggle row. Those three said
  /// the same sentence three times before the page said anything: the page header
  /// already carries "See your words on screen while you are still speaking"
  /// (`SettingsPage.swift:92`), the hero repeated it, and the toggle repeated the
  /// hero. Founder, 2026-08-25: "the current live preview page is just information
  /// overload."
  ///
  /// **Carried verbatim from `heroCard`, whose two columns this row replaces:**
  ///
  /// > Two columns because they answer different questions and a returning user
  /// > only needs the right one. The left half is read once, on the first visit;
  /// > the right half is the reason anybody comes back.
  ///
  /// That reasoning is why the left half is gone rather than shrunk: what it said
  /// once now lives one line above in the page header, and what the right half said
  /// is the only thing left here.
  ///
  /// #3385: the page-header references above describe #2436's original layout.
  /// The header is now removed; the shared row's title, short line and help carry
  /// the explanation. The reason for removing duplicate prose still applies.
  ///
  /// Composition is `LivePreviewStatusBarPresentation`, not this body, so the rules
  /// about what may be named in which state are testable without rendering.
  private var statusBar: some View {
    @Bindable var settings = settings
    let bar = LivePreviewStatusBarPresentation.bar(
      summary: status, engine: settings.livePreviewEngine,
      appleActive: currentActive, languageMode: settings.languageMode)

    return BrandedSection {
      BrandedRow(showDivider: bar.language != nil || bar.action != nil) {
        VStack(alignment: .leading, spacing: 8) {
          // #3385: the switch has its visible name again, with the shared row's
          // short line and "?" (the tab has no page header to say what it does).
          SettingsRow(
            map: .id(.livePreview),
            icon: "text.viewfinder"
          ) {
            // Both sentences: the approved short help, and the original one whose
            // pasted-text half may not be dropped (`previewPrivacyFooter`).
            VStack(alignment: .leading, spacing: 8) {
              SettingsHelpText(text: String(localized: PreviewCopy.toggleHelp))
              SettingsHelpText(text: LivePreviewSettingsCopy.previewPrivacyFooter)
              SettingsHelpText(text: bar.detail)
            }
          } control: {
            // Keep the switch hit area on its track, even at wide window sizes.
            Toggle("", isOn: $settings.livePreviewEnabled)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .disabled(!anyEngineAvailable)
              .accessibilityLabel(LivePreviewSettingsCopy.toggleLabel)
          }
          .rowTitleStatus {
            ProviderStatusChip(status: EngineSummaryPresentation.previewStatus(status), isHeadline: true)
          }

          // #3385 founder supersedes the always-visible detail hierarchy: Ready/Off
          // stay compact; the full detail remains in help. Unhappy detail and remedies
          // remain visible because the reason is what a returning user needs.
          if EngineSummaryPresentation.showsDetail(status) {
            Text(bar.detail).font(.stHelper).foregroundStyle(.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.leading, 37)
          }
        }
      }

      // Use the same source as the picker. A stale or unresolved Apple language must
      // never be presented as a current answer, even when the switch is off.
      if let language = bar.language {
        BrandedRow(showDivider: bar.action != nil) {
          SettingsRow(
            map: .dynamic(.livePreviewLanguage, .previewLanguageLabel),
            icon: "globe", resolvedHelp: languageHelp
          ) {
            LivePreviewLanguageMenuButton(
              name: SettingsMapRef.dynamic(.livePreviewLanguage, .previewLanguage(language)).title,
              provenance: language.provenance
            ) {
              showLanguageSheet = true
            }
            .accessibilityLabel(
              "Change dictation language: \(language.name), \(language.provenance)")
            .help(String(localized: PreviewCopy.languagePickerHint))
            .settingsArrivalFocusControl()
          }
        }
      }

      // Open the catalog on the missing pack. Downloads for Universal live on its card.
      if let action = bar.action {
        BrandedRow(showDivider: false) {
          HStack(spacing: 12) {
            Spacer(minLength: 0)
            switch action {
            case .browseDownloads(let initialSearch):
              // The last system-styled button left on this page after #2445
              // replaced the other three. Same fact, same fix.
              Button {
                catalogRequest = CatalogRequest(search: initialSearch)
              } label: {
                EnviousButtonLabel(verbatim: LivePreviewSettingsCopy.browseDownloadsButton)
              }
              .settingsButton(.filled, isEnabled: true)
              .settingsMapRegistration(.livePreviewBrowseDownloads)
            case .showFasterTranscription:
              Button {
                navigate(.dictation(.engine))
              } label: {
                EnviousButtonLabel(PreviewCopy.showFasterTranscription)
              }
              .settingsButton(isEnabled: true)
              .settingsArrivalWithoutInheritedPlace()
            }
          }
        }
      }
    }
    // Always visible: never gated on engine, toggle, Apple support or pack state.
    // (#3385: the footer moved. Its short form is the Live Preview heading's note,
    // and the full sentence is the switch's "?" help above, still shown on every
    // engine and every Mac.)
  }

  private var languageHelp: String {
    guard isUsingApple else { return LivePreviewSettingsCopy.pickerUniversalCaveat }
    // #5508: Cohere dictation does not follow what you speak outside its list, so the Apple
    // caveat's promise that "dictation follows what you speak" is not made for a Cohere model.
    guard DictationLanguageModels.automaticCoverage(for: settings.selectedSpeechModel) != nil
    else { return LivePreviewSettingsCopy.pickerAppleCaveat }
    return LivePreviewSettingsCopy.pickerAppleCohereCaveat
  }

  // MARK: - Engine picker

  /// Compare both engines in place, even while Live Preview is off. The selected
  /// engine and its download state are independent of the preview switch.
  private var engineSection: some View {
    let apple = LivePreviewEnginePresentation.appleCard(
      isSelected: settings.livePreviewEngine == .apple,
      isSupported: isAppleSupported)
    let universal = LivePreviewEnginePresentation.universalCard(
      isSelected: settings.livePreviewEngine == .universal,
      routeExists: universalExists,
      state: universalState,
      queued: modelDelivery?.previewDownloadQueued ?? false,
      appleCanStandIn: appleCanStandIn,
      previewPaused: heartIsStreaming || !isPreviewOn)

    return VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
      // The first link from a settings page to the Help Centre. The two
      // engines differ in OS floor, language coverage and download size, and
      // a card cannot carry that comparison without becoming the article.
      SettingsSectionHeading(map: .id(.sectionPreviewEngine)) {
        SettingsInfoButton(
          rowTitle: LivePreviewEngineCopy.sectionHeader,
          tooltip: String(localized: PreviewCopy.engineHelp)
        ) {
          SettingsHelpText(text: String(localized: PreviewCopy.engineHelp))
        }
        Link(destination: URL(string: LivePreviewEngineCopy.learnMoreURL)!) {
          HStack(spacing: 4) {
            Text(LivePreviewEngineCopy.learnMoreLabel)
            Image(systemName: "arrow.up.right")
          }
          .font(.stHelper)
        }
        .foregroundStyle(.stAccent)
        .settingsArrivalFocusControl()
        .settingsMapRegistration(.previewEngineCompare)
      }

      engineChoices(apple: apple, universal: universal)
        .settingsMapRegistration(.previewEngine)
    }
  }

  private func engineChoices(
    apple: LivePreviewEnginePresentation.Card,
    universal: LivePreviewEnginePresentation.Card
  ) -> some View {
    // Eager (`Grid`, not `LazyVGrid`): a lazy grid below the fold has no cards, so a Settings
    // search for a preview engine could not arrive at one (#3482). Flexible frames split the row
    // evenly, as the flexible columns did; the row is as tall as the taller card.
    Grid(horizontalSpacing: 12, verticalSpacing: 12) {
      GridRow(alignment: .top) {
        // #3482: the Settings Map derives the preview engine choices from this same list.
        ForEach(Self.engineChoices, id: \.self) { choice in
          Group {
            switch choice {
            case .apple: engineCard(apple, icon: "apple.logo", choice: .apple)
            case .universal: engineCard(universal, icon: "globe", choice: .universal)
            }
          }
          .frame(maxWidth: .infinity, alignment: .top)
        }
      }
    }
  }

  /// The preview engine cards, in the order the grid shows them.
  nonisolated static let engineChoices: [LivePreviewEngineChoice] = [.apple, .universal]

  /// The preview engine card's Settings Map choice (#3482). Exhaustive, so a new engine must be
  /// given a map node.
  nonisolated static func mapID(for choice: LivePreviewEngineChoice) -> SettingsMapID {
    switch choice {
    case .apple: .previewEngineApple
    case .universal: .previewEngineUniversal
    }
  }

  /// The preview engine card's name, which its map node carries: Apple's engine by its product
  /// name, Universal by its catalog title.
  nonisolated static func mapTitle(for choice: LivePreviewEngineChoice) -> SettingsMapTitle {
    switch choice {
    case .apple: .verbatim(LivePreviewEngineCopy.appleTitle)
    case .universal: .resource(LivePreviewEngineCopy.universalTitleResource)
    }
  }

  /// The line the preview engine card shows under its name, from the same copy owner.
  nonisolated static func mapDescription(for choice: LivePreviewEngineChoice)
    -> LocalizedStringResource
  {
    switch choice {
    case .apple: LivePreviewEngineCopy.appleDescriptionResource
    case .universal: LivePreviewEngineCopy.universalDescriptionResource
    }
  }

  private func engineCard(
    _ card: LivePreviewEnginePresentation.Card,
    icon: String,
    choice: LivePreviewEngineChoice
  ) -> some View {
    EngineCard(
      icon: icon,
      map: .id(Self.mapID(for: choice)),
      tagline: card.description,
      showsTagline: false,
      specs: LivePreviewEnginePresentation.specs(for: choice),
      unavailability: card.unavailability,
      isSelected: card.isSelected,
      onSelect: { choose(choice) },
      fillsHeight: true,
      footer: { engineFooter(card, choice: choice) })
    // Preserve existing Change / Keep search arrivals. The buttons themselves are
    // now the alternate and current cards, both visible without a disclosure.
    .settingsMapRegistration(card.isSelected ? .previewEngineKeepCurrent : .previewEngineChange)
  }

  /// Keep help and management outside the selection hit area. Opening the menu,
  /// cancelling or removing Universal must never select it as a side effect.
  private func engineFooter(
    _ card: LivePreviewEnginePresentation.Card, choice: LivePreviewEngineChoice
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let progress = card.progress {
        ProgressView(value: progress)
          .accessibilityLabel(card.title)
      }
      let details = HStack(spacing: 6) {
        if let availability = LivePreviewEnginePresentation.availability(for: choice, card: card) {
          ProviderStatusChip(status: availability)
        }
        SettingsInfoButton(rowTitle: card.title, tooltip: card.description) {
          SettingsHelpText(text: card.description)
        }
      }
      if let action = card.action {
        let control = engineAction(action)
          .settingsMapRegistration(Self.mapID(for: action))
        // On narrow cards, keep the entire localized action name legible.
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) {
            details.fixedSize()
            Spacer(minLength: 0)
            control.fixedSize()
          }
          VStack(alignment: .leading, spacing: 8) {
            details
            control
          }
        }
      } else {
        details
      }
      if card.action == .retryDownload, isAppleSupported, !isUsingApple {
        Button(LivePreviewEngineCopy.useAppleInstead) { choose(.apple) }
          .buttonStyle(.link)
      }
      if card.action == .remove, meetingIsActive {
        Text(MeetingDownloadAdmission.refusal)
          .font(.stHelper).foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding([.horizontal, .bottom], 16)
  }

  @ViewBuilder
  private func engineAction(_ action: LivePreviewEnginePresentation.Action) -> some View {
    if action == .remove {
      Menu {
        Button(Self.label(for: action), role: .destructive) { perform(action) }
          .disabled(meetingIsActive)
      } label: {
        Image(systemName: "ellipsis.circle")
          .font(.stRowTitle)
          .foregroundStyle(.stAccent)
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .accessibilityLabel(PreviewCopy.manageUniversal)
      .help(PreviewCopy.manageUniversal)
      .disabled(meetingIsActive)
    } else {
      Button {
        perform(action)
      } label: {
        EnviousButtonLabel(verbatim: Self.label(for: action), size: .medium)
      }
      .settingsButton(
        action == .cancelDownload ? .quiet : .filled, shape: .roundedRect, size: .medium,
        isEnabled: true)
    }
  }

  /// The Universal engine action's Settings Map identity; its button name comes from the map
  /// node (#3482). Exhaustive, so a new action must be given a node.
  static func mapID(for action: LivePreviewEnginePresentation.Action) -> SettingsMapID {
    switch action {
    case .download: .previewEngineUniversalDownload
    case .cancelDownload: .previewEngineUniversalCancel
    case .resumeDownload: .previewEngineUniversalResume
    case .retryDownload: .previewEngineUniversalRetry
    case .remove: .previewEngineUniversalRemove
    }
  }

  private static func label(for action: LivePreviewEnginePresentation.Action) -> String {
    SettingsMapRef.id(mapID(for: action)).title
  }

  private func perform(_ action: LivePreviewEnginePresentation.Action) {
    guard let modelDelivery else { return }
    switch action {
    // Download, resume and retry are one operation to the delivery layer; only
    // the word on the button differs, and the card already chose it.
    case .download, .resumeDownload, .retryDownload:
      // #4325: the one shared door; it queues during a meeting.
      modelDelivery.requestPreviewDownload(meetingActive: modelDelivery.isMeetingActive())
    case .cancelDownload:
      modelDelivery.cancelPreviewDownload()
    case .remove:
      // A meeting can begin while the management menu is open.
      guard !modelDelivery.isMeetingActive() else { return }
      modelDelivery.removePreviewModel()
    }
  }

  // MARK: - Language table

  /// One row where fifty-four used to be (#2436).
  ///
  /// The catalogue moved to `LivePreviewPackCatalogSheet`, which carries every reason
  /// the table recorded. What stays here is the summary and the way in.
  ///
  /// Hidden entirely below macOS 26 (no Apple packs exist to manage, and an
  /// empty list under a disabled toggle reads as something being broken) and on
  /// the universal engine, which carries its own languages and has no packs.
  ///
  /// Carried verbatim, and still true of the LOAD even though the table is gone:
  ///
  /// > The catalogue LOAD is deliberately NOT gated the same way: its `.task` is
  /// > keyed on the dictation language, so adding the engine to the condition
  /// > without adding it to the key would leave a user who switches back to Apple
  /// > looking at a snapshot from before.
  @ViewBuilder
  private var packsSection: some View {
    if showsApplePacks {
      let title = SettingsMapRef.id(.previewLanguages).title
      let action = SettingsMapRef.dynamic(
        .previewLanguagesInstall,
        .livePreviewPacks(loading: packs.state == .loading, failed: packs.state == .failed))
      HStack(spacing: 8) {
        Text(title).font(.stHelper).foregroundStyle(.stTextSecondary)
        if case .loaded(let inventory) = packs.state {
          Text(EngineSummaryCopy.installedPacks(
            installed: inventory.filter(\.isInstalled).count, total: inventory.count))
            .font(.stHelper).foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        SettingsInfoButton(rowTitle: title, tooltip: LivePreviewSettingsCopy.packsDescription) {
          SettingsHelpText(text: LivePreviewSettingsCopy.packsDescription)
        }
        Spacer(minLength: 0)
        // Also openable when inventory failed: the catalog offers retry.
        Button(action.title) { catalogRequest = CatalogRequest(search: "") }
          .buttonStyle(.link)
          .settingsArrivalFocusControl()
          .settingsMapRegistration(.previewLanguagesInstall)
      }
      .settingsMapRegistration(.previewLanguages)
    }
  }

}

// MARK: - Status-bar language control

/// The dictation-language control in the status bar, shaped like the pop-up menu
/// it behaves as.
///
/// **Why it is not an `NSPopUpButton` / SwiftUI `Menu`.** The list it opens is a
/// searchable sheet over fifty-plus entries with its own caveat subtitle
/// (`LanguageLockSheet`), which a menu cannot host. So this borrows the pop-up's
/// APPEARANCE — bordered container, value, disclosure chevron — while keeping the
/// sheet's behaviour. The chevron is `chevron.up.chevron.down`, the platform's
/// pop-up glyph, rather than a plain `chevron.down`, which reads as "expand a
/// section". It wears the input-field colours and the faint row hover, as the
/// microphone picker does.
struct LivePreviewLanguageMenuButton: View {
  let name: String
  let provenance: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 1) {
          Text(name)
            .font(.stRowLabel)
            .foregroundStyle(Color.stTextPrimary)
            .lineLimit(1)
          Text(provenance)
            .font(.stHelper)
            .foregroundStyle(Color.stTextSecondary)
            .lineLimit(1)
        }
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Color.stTextSecondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.stInputBorder, lineWidth: 1)
          .allowsHitTesting(false)
      )
      .settingsHoverRow(cornerRadius: 8)
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
  }
}

/// Whether Apple's preview engine runs on this Mac (macOS 26 or later). In the app it is always
/// the system's own answer; the Settings render tests set it so each state renders the same on
/// every macOS, and render the unsupported page on purpose (#3482 adversarial review).
private struct ApplePreviewSupportedKey: EnvironmentKey {
  static var defaultValue: Bool { ApplePreviewEngineResolver.isSupportedOnThisSystem }
}

extension EnvironmentValues {
  var applePreviewSupported: Bool {
    get { self[ApplePreviewSupportedKey.self] }
    set { self[ApplePreviewSupportedKey.self] = newValue }
  }
}
