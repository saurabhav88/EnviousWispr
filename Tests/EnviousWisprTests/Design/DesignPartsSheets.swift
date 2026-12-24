import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprNoteApps
import EnviousWisprServices
import EnviousWisprStorage
import SwiftUI

@testable import EnviousWisprAppKit

/// The approved-parts sheets for `DesignRenderHarness` (#4506): every part DESIGN.md lists under
/// "Approved parts", built from the real production component with fixed test data and actions
/// that do nothing. Five sheets keep each one readable: structure, controls, cards, filePages and
/// noteApps.
///
/// States, per the component's own contract (a state is shown only where the part has it):
/// - at rest: every part;
/// - self-disabled (`isEnabled: false` or `.disabled(true)` on the control): buttons, switch;
/// - parent-disabled (`.disabled(true)` on a container, control left enabled): buttons, switch;
/// - selected: tab strip, choice bar, engine card, switch on and off;
/// - destructive: the destructive button;
/// - decorative (drawn, not a control): `EnviousButtonLabel` with `EnviousButtonFace` and no
///   `Button`;
/// - keyboard-focused: `.settingsFieldChrome(focused:)`, the one approved part that paints its own
///   focused look (accent border at 2pt). `DesignRenderHarness` makes the second field the first
///   responder and waits until SwiftUI reports the focus (`focusObserved`) before capturing.
///   `SettingsInfoButton`, `SettingsTabStrip` and `SettingsSummaryCard` hold focus only to route
///   it; they paint nothing of their own for it.
/// Not staged here, and why: hover and pressed need a pointer; they are compared in Live UAT
/// (plan §11.1).
///
/// Every symbol used here exists unchanged at the PR 1 baseline revision (c80a4b958), so the same
/// sheets render on both sides of the before/after comparison. Later additions name their own
/// issue: `DictionaryHelpTour` and `HelpQuestionRow` (#5268), `OpenAIAuthModeRow` and
/// `PolishWhyBlock` (#5394), `LibraryToolbar` and `LibraryToolbarButton` (#5472),
/// `MoreActionsButton` (EG-1 size cards follow-up to #5482), `.floatingCardSurface()` (#5582),
/// the whole `filePages` sheet (#5613), `TranscribeFileVideoBox` in it (#5634), the whole
/// `noteApps` sheet (#5652).
enum DesignPartsSheets {
  /// DESIGN.md "Approved parts" names, mapped to where each appears in the sheets below.
  /// `DesignRenderHarness.partsSheetsCoverTheBook` compares this list with DESIGN.md.
  static let coverage: [String: String] = [
    "SettingsContentView": "structure",
    "BrandedSection": "structure",
    "BrandedPanel": "structure",
    "BrandedRow": "structure",
    "SettingsRow": "structure",
    "SettingsRowIcon": "structure",
    "SettingsSectionHeading": "structure",
    "SettingsInfoButton": "structure",
    "SettingsHelpText": "structure",
    "SettingsHelpArticleLink": "structure",
    "InsetNotice": "structure",
    "WrappingHStack": "structure",
    "ProviderStatusChip": "structure",
    ".settingsHoverRow(...)": "structure",
    "SettingsTabStrip": "controls",
    "BrandedSegmentedPicker": "controls",
    "SettingsMenuPicker": "controls",
    "settingsDropdown": "controls",
    "SettingsDropdownRow": "controls",
    "BrandedToggleStyle": "controls",
    "BrandedSlider": "controls",
    ".settingsButton(...)": "controls",
    "EnviousButtonLabel": "controls",
    "EnviousButtonFace": "controls",
    "EnviousCloseGlyph": "controls",
    "MoreActionsButton": "controls",
    ".settingsFieldChrome(focused:)": "controls",
    "LibraryToolbar": "cards",
    "LibraryToolbarButton": "cards",
    "OnboardingButtonStyle": "controls",
    "SettingsSummaryCard": "cards",
    "EngineCard": "cards",
    "OpenAIAuthModeRow": "cards",
    "PolishWhyBlock": "cards",
    "CorrectionLearnedPillFace": "cards",
    "DictionaryHelpTour": "cards",
    "HelpQuestionRow": "cards",
    ".sunlitBackground(_:base:)": "cards",
    ".sunlitSheet()": "cards",
    ".sunlitPopoverBackground()": "cards",
    ".sunlitCard(_:)": "cards",
    "SunlitCardStyle": "cards",
    ".floatingCardSurface()": "cards",
    "pageFrame": "filePages",
    "pageFooter": "filePages",
    "pageTitle": "filePages",
    "TranscribeFileProblemSheet": "filePages",
    "TranscribeFileProblemLine": "filePages",
    "TranscribeFileFeatureCards": "filePages",
    "TranscribeFileVideoBox": "filePages",
    "EGOneSizeCards": "filePages",
    "style: .list": "filePages",
    "MeetingSendLine": "noteApps",
    "MeetingSendPopover": "noteApps",
    "NoteAppTickRow": "noteApps",
    "NoteAppFolderField": "noteApps",
    "NoteSampleCard": "noteApps",
    "NoteAppSetupLayout": "noteApps",
    "NoteAppPlaceField": "noteApps",
    "NoteAppClientsSection": "noteApps",
    "NoteAppClientEditSheet": "noteApps",
  ]

  /// `filePage`: the real Set up page of Transcribe a File, which only the `filePages` sheet
  /// shows. Its file is read asynchronously, so the run makes it before it draws the sheet.
  @MainActor
  static func sheet(_ name: String, filePage: AnyView? = nil) -> AnyView? {
    switch name {
    case "structure": AnyView(StructureSheet())
    case "controls": AnyView(ControlsSheet())
    case "cards": AnyView(CardsSheet())
    case "filePages": AnyView(FilePagesSheet(page: filePage ?? AnyView(EmptyView())))
    case "noteApps": AnyView(NoteAppsSheet())
    default: nil
    }
  }

  static func label(_ text: String) -> some View {
    Text(verbatim: text).font(.stHelper).foregroundStyle(.stTextSecondary)
  }

  struct StructureSheet: View {
    var body: some View {
      SettingsContentView {
        SettingsSectionHeading(fixtureTitle: "SECTION HEADING", icon: "slider.horizontal.3")
        BrandedSection(
          verbatimHeader: "Branded section",
          content: {
            BrandedRow {
              SettingsRow(
                fixtureTitle: "Settings row", icon: "doc.on.clipboard",
                resolvedShort: "The short grey line under a setting.",
                resolvedHelp: "The help bubble text."
              ) {
                Toggle("", isOn: .constant(true)).toggleStyle(BrandedToggleStyle()).labelsHidden()
              }
            }
            BrandedRow {
              HStack(spacing: 10) {
                SettingsRowIcon(systemName: "bell")
                Text(verbatim: "Row icon and help button").font(.stRowLabel)
                Spacer()
                SettingsInfoButton(rowTitle: "Row icon and help button", tooltip: "More about this")
                {
                  SettingsHelpText(text: "The help bubble text.")
                }
              }
            }
            BrandedRow(showDivider: false) {
              VStack(alignment: .leading, spacing: 6) {
                SettingsHelpText(text: "Help text explains a setting in one or two sentences.")
                SettingsHelpArticleLink(
                  url: URL(string: "https://enviouswispr.com/help/"),
                  label: "Read the help article",
                  accessibilityLabel: "Read the help article")
              }
            }
          }, footer: { EmptyView() })
        BrandedPanel(
          icon: "info.circle", header: "Branded panel",
          description: "A card with an icon, a header and a description."
        ) {
          InsetNotice(verbatim: "An inset notice sits inside a panel.")
        }
        BrandedSection(
          verbatimHeader: "Status chips and wrapping",
          content: {
            BrandedRow {
              WrappingHStack {
                ProviderStatusChip(status: ProviderStatus(label: "Ready", tone: .ready))
                ProviderStatusChip(status: ProviderStatus(label: "Needs setup", tone: .needsSetup))
                ProviderStatusChip(
                  status: ProviderStatus(label: "Not available", tone: .unavailable))
                ProviderStatusChip(status: ProviderStatus(label: "Error", tone: .error))
                ProviderStatusChip(
                  status: ProviderStatus(label: "Headline", tone: .ready), isHeadline: true)
              }
            }
            BrandedRow(showDivider: false) {
              Text(verbatim: "A row with the hover modifier, at rest").font(.stBody)
                .padding(6).settingsHoverRow()
            }
          }, footer: { EmptyView() })
      }
    }
  }

  struct ControlsSheet: View {
    @FocusState private var fieldFocused: Bool

    enum Tab: Hashable { case one, two, three }

    var body: some View {
      SettingsContentView {
        BrandedSection(
          verbatimHeader: "Tabs and choices",
          content: {
            BrandedRow {
              SettingsTabStrip(
                items: [
                  SettingsTabItem(
                    id: Tab.one, icon: "cpu", label: "Engine", map: .dictationTabEngine),
                  SettingsTabItem(
                    id: .two, icon: "text.bubble", label: "Live Preview",
                    map: .dictationTabLivePreview),
                  SettingsTabItem(
                    id: .three, icon: "bell", label: "Chimes", map: .dictationTabChimes),
                ], selection: .constant(.one))
            }
            BrandedRow {
              BrandedSegmentedPicker(
                options: [("Casual", "face.smiling", 0), ("Neutral", nil, 1), ("Formal", nil, 2)],
                selection: .constant(1))
            }
            BrandedRow(showDivider: false) {
              BrandedSegmentedPicker(
                options: [("Always", nil, 0), ("Continue", nil, 1)], selection: .constant(0),
                comfortable: true)
            }
          }, footer: { EmptyView() })
        BrandedSection(
          verbatimHeader: "Drop-downs",
          content: {
            BrandedRow {
              SettingsMenuPicker(
                title: "Keep for", selection: .constant(1), valueLabel: "Until I delete them"
              ) {
                Text(verbatim: "7 days").tag(0)
                Text(verbatim: "Until I delete them").tag(1)
              }
            }
            // The rows `settingsDropdown` opens, drawn in place: a popover does not render
            // off screen.
            BrandedRow(showDivider: false) {
              VStack(alignment: .leading, spacing: 2) {
                SettingsDropdownRow(
                  isChosen: true, spokenTitle: "Auto", action: {},
                  leading: { Image(systemName: "arrow.triangle.2.circlepath") },
                  title: "Auto",
                  subtitle: { DesignPartsSheets.label("Follows macOS") })
                SettingsDropdownRow(
                  isChosen: false, spokenTitle: "MacBook Pro Microphone", action: {},
                  leading: { Image(systemName: "mic") },
                  title: "MacBook Pro Microphone",
                  subtitle: { DesignPartsSheets.label("Built-in") })
              }
            }
          }, footer: { EmptyView() })
        BrandedSection(
          verbatimHeader: "Switch, slider and field",
          content: {
            BrandedRow {
              Toggle(isOn: .constant(true)) { DesignPartsSheets.label("Switch on") }
                .toggleStyle(BrandedToggleStyle())
            }
            BrandedRow {
              Toggle(isOn: .constant(false)) { DesignPartsSheets.label("Switch off") }
                .toggleStyle(BrandedToggleStyle())
            }
            BrandedRow {
              Toggle(isOn: .constant(true)) { DesignPartsSheets.label("Switch, self-disabled") }
                .toggleStyle(BrandedToggleStyle()).disabled(true)
            }
            BrandedRow {
              VStack {
                Toggle(isOn: .constant(true)) { DesignPartsSheets.label("Switch, parent-disabled") }
                  .toggleStyle(BrandedToggleStyle())
              }.disabled(true)
            }
            BrandedRow {
              BrandedSlider("Slider", value: .constant(0.6), in: 0...1)
            }
            BrandedRow {
              TextField("Paste your key", text: .constant("Typed text"))
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .settingsFieldChrome(focused: $fieldFocused)
            }
            BrandedRow(showDivider: false) {
              FocusedField()
            }
          }, footer: { EmptyView() })
        BrandedSection(
          verbatimHeader: "Buttons",
          content: {
            BrandedRow {
              ButtonRow(label: "enabled", isEnabled: true)
            }
            BrandedRow {
              ButtonRow(label: "self-disabled", isEnabled: false)
            }
            BrandedRow {
              ButtonRow(label: "parent-disabled", isEnabled: true).disabled(true)
            }
            BrandedRow {
              HStack(spacing: 10) {
                Button {} label: {
                  EnviousButtonLabel(verbatim: "Back", size: .medium)
                }
                .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
                Button {} label: {
                  EnviousButtonLabel(
                    verbatim: "Continue", size: .large, trailingSystemImage: "arrow.right")
                }
                .settingsButton(.filled, shape: .roundedRect, size: .large, isEnabled: true)
                Button {} label: {
                  EnviousButtonLabel(verbatim: "Preview", systemImage: "play.fill")
                }
                .settingsButton(isEnabled: true)
              }
            }
            BrandedRow {
              HStack(spacing: 10) {
                EnviousButtonLabel(verbatim: "Decorative, no action")
                  .modifier(EnviousButtonFace(paintsEnabled: true))
                Button {} label: {
                  EnviousCloseGlyph()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                MoreActionsButton(anchor: HistoryMenuAnchorHolder()) {}
              }
            }
            BrandedRow(showDivider: false) {
              Button("Onboarding continue") {}.buttonStyle(OnboardingButtonStyle())
            }
          }, footer: { EmptyView() })
      }
      .environment(\.enviousButtonShape, .roundedRect)
    }
  }

  /// The text the focused field shows; the harness finds the field by it.
  static let focusedFieldText = "Field with keyboard focus"

  /// Set by `FocusedField` when SwiftUI reports that the field holds focus. The harness resets it,
  /// makes the field first responder, and captures only after it turns true.
  @MainActor static var focusObserved = false

  struct FocusedField: View {
    @FocusState private var focused: Bool

    var body: some View {
      TextField("Focused field", text: .constant(DesignPartsSheets.focusedFieldText))
        .textFieldStyle(.plain)
        .focused($focused)
        .settingsFieldChrome(focused: $focused)
        .onChange(of: focused) { _, isFocused in DesignPartsSheets.focusObserved = isFocused }
    }
  }

  struct ButtonRow: View {
    let label: String
    let isEnabled: Bool

    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        DesignPartsSheets.label(label)
        HStack(spacing: 10) {
          Button {} label: {
            EnviousButtonLabel(verbatim: "Download")
          }
          .settingsButton(.filled, isEnabled: isEnabled)
          Button {} label: {
            EnviousButtonLabel(verbatim: "Test")
          }
          .settingsButton(isEnabled: isEnabled)
          Button {} label: {
            EnviousButtonLabel(verbatim: "Back")
          }
          .settingsButton(.quiet, isEnabled: isEnabled)
          Button(role: .destructive) {} label: {
            EnviousButtonLabel(verbatim: "Delete")
          }
          .settingsButton(isEnabled: isEnabled)
        }
      }
    }
  }

  struct CardsSheet: View {
    var body: some View {
      SettingsContentView {
        SettingsSummaryCard(
          map: .id(.transcriptionEngine), isExpanded: .constant(false),
          changeAccessibilityLabel: DictationSettingsCopy.Engine.changeEngine,
          change: .transcriptionEngineChange, keepCurrent: .transcriptionEngineKeepCurrent
        ) {
          EngineSummaryContent(
            icon: "bolt.fill", name: "Fast", model: "Parakeet v3",
            short: "For everyday English and European dictation")
        } status: {
          ProviderStatusChip(status: ProviderStatus(label: "Ready", tone: .ready), isHeadline: true)
        } choices: {
          EmptyView()
        }
        HStack(alignment: .top, spacing: 12) {
          EngineCard(
            icon: "bolt.fill", map: .id(.transcriptionEngineFast),
            tagline: "For everyday English and European dictation",
            specs: [("Model", "Parakeet v3"), ("Runs on", "Apple Neural Engine")],
            isSelected: true, onSelect: {})
          EngineCard(
            icon: "globe", map: .id(.transcriptionEngineAllLanguages),
            tagline: "For other languages or the toughest audio",
            specs: [("Model", "Whisper Large v3 Turbo"), ("Runs on", "Apple GPU")],
            isSelected: false, onSelect: {})
        }
        .environment(\.settingsPR1Density, true)
        PolishPartsSample()
        LearnedPillFaceSample()
        HelpPartsSample()
        LibraryToolbarSample()
        SunlitPartsSample()
        FloatingCardSurfaceSample()
      }
    }
  }

  /// The parts of Transcribe a File (#5613). The page brings its own frame, title and footer; the
  /// feature cards stand still, as under Reduce Motion.
  struct FilePagesSheet: View {
    let page: AnyView

    private static let pageSize = CGSize(width: 578, height: 553)
    private let problem = FileProblem(
      rejection: .noSpeechFound, hasAudio: true, hasWords: false, modelName: "Cohere Large",
      downloadSize: "2.1 GB", fileName: "City council meeting.mp4", fileLength: "1 hr 3 min")

    /// In place of a video, in its shape.
    private static var picture: some View {
      LinearGradient(
        colors: [.blue, .orange], startPoint: .topLeading, endPoint: .bottomTrailing
      )
      .aspectRatio(16 / 9, contentMode: .fit)
    }

    private static func size(
      _ size: EGOneSize, bytes: Int64, state: EGOneSizeCard.State, isSelected: Bool = false,
      actions: [EGOneSizeCard.Action]
    ) -> EGOneSizeCard {
      EGOneSizeCard(
        size: size, isRecommended: isSelected, isSelected: isSelected, state: state,
        isInUse: false, actions: actions, displayVersion: "1.3", downloadBytes: bytes,
        englishPercent: 92, internationalPercent: 88, polishMilliseconds: 400, memory: nil)
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 16) {
        DesignPartsSheets.label("pageFrame, pageTitle, pageFooter on the Set up page")
          .padding(.horizontal, 16)
        page.frame(width: Self.pageSize.width, height: Self.pageSize.height)
        VStack(alignment: .leading, spacing: 16) {
          DesignPartsSheets.label("TranscribeFileFeatureCards, narrow")
          TranscribeFileFeatureCards(
            width: Self.pageSize.width - 32, pageHeight: Self.pageSize.height)
          DesignPartsSheets.label("TranscribeFileVideoBox, beside the words and over them")
          TranscribeFileVideoBox(isShown: true, state: .paused, onPress: {}) { Self.picture }
          TranscribeFileVideoBox(isShown: true, state: .paused, onPress: {}, onHide: {}) {
            Self.picture
          }
          DesignPartsSheets.label("TranscribeFileProblemLine")
          BrandedSection {
            BrandedRow(showDivider: false) {
              TranscribeFileProblemLine(problem: problem, onShowHelp: {})
            }
          }
          DesignPartsSheets.label("TranscribeFileProblemSheet")
          TranscribeFileProblemSheet(
            problem: problem, playback: .init(action: .play, toggle: {}), onAction: { _ in },
            onClose: {}
          )
          .sunlitSurfaceRoot()
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          DesignPartsSheets.label("EGOneSizeCards, style: .list")
          EGOneSizeCards(
            cards: [
              Self.size(
                .full, bytes: 4_700_000_000, state: .installed, isSelected: true,
                actions: [.testLive, .remove]),
              Self.size(
                .mini, bytes: 2_100_000_000, state: .downloading(fraction: 0.4),
                actions: [.cancel]),
              Self.size(.micro, bytes: 805_000_000, state: .notDownloaded, actions: [.download]),
            ],
            measuredOn: "", style: .list, perform: { _, _ in })
        }
        .padding(.horizontal, 16)
      }
      .padding(.vertical, 16)
      .environment(
        \.transcribeFilePageSize,
        TranscribeFilePageSize(width: Self.pageSize.width, height: Self.pageSize.height)
      )
      .environment(\.overlayReduceMotionOverride, true)
      .sunlitBackground(.page, base: .stPageBg)
      .sunlitSurfaceRoot()
    }
  }

  /// The Sunlit surfaces (#5452): a page background holding a `.sunlitCard` card, a sheet
  /// background and a pop-up background, each its own surface root. In light they show the
  /// Sunlit page picture and frost; in dark the page and card show their `base` fills and the
  /// sheet and pop-up keep the system's own look. A pop-up's background only paints inside a
  /// real pop-up, so its swatch shows the page picture it draws there.
  private struct SunlitPartsSample: View {
    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        DesignPartsSheets.label(".sunlitBackground page with a .sunlitCard card · .sunlitSheet · .sunlitPopoverBackground")
        HStack(spacing: 12) {
          ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .fill(.sunlitCard(.stSectionBg))
              .padding(14)
            Text(verbatim: "Card").font(.stRowLabel).foregroundStyle(.stTextPrimary)
          }
          .frame(width: 170, height: 96)
          .sunlitBackground(.page, base: .stPageBg)
          .sunlitSurfaceRoot()
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          Text(verbatim: "Sheet").font(.stRowLabel).foregroundStyle(.stTextPrimary)
            .frame(width: 170, height: 96)
            .sunlitSheet()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          Text(verbatim: "Pop-up").font(.stRowLabel).foregroundStyle(.stTextPrimary)
            .frame(width: 170, height: 96)
            .sunlitPopoverBackground()
            .sunlitBackground(.page, base: nil)
            .sunlitSurfaceRoot()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
      }
    }
  }

  /// `.floatingCardSurface()` with one line on it: the width, page, corners and border that the
  /// setup card and the star card share (#5582). The shadow is the overlay window's, so none here.
  private struct FloatingCardSurfaceSample: View {
    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        DesignPartsSheets.label(".floatingCardSurface")
        Text(verbatim: "Card in the pill's place").font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
          .padding(.vertical, 24)
          .floatingCardSurface()
          .sunlitSurfaceRoot()
      }
    }
  }

  /// `OpenAIAuthModeRow` with the plan chosen, and `PolishWhyBlock` always open (#5394). The
  /// settings live in a throwaway store and nothing reaches a browser or a saved session.
  private struct PolishPartsSample: View {
    private let settings: SettingsManager
    private let signIn: ChatGPTSignInCoordinator

    init() {
      let defaults = TestDefaults.suite("design-parts-\(UUID().uuidString)")!
      defaults.set(OpenAIAuthMode.chatGPTPlan.rawValue, forKey: "openAIAuthMode")
      settings = SettingsManager(defaults: defaults)
      signIn = chatGPTForRendering(settings)
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        DesignPartsSheets.label("OpenAIAuthModeRow")
        BrandedSection { OpenAIAuthModeRow() }
        DesignPartsSheets.label("PolishWhyBlock")
        BrandedSection {
          PolishWhyBlock(
            map: .aiPolishWhyUseOpenAI,
            paragraphs: [
              PolishWhyParagraph(
                lead: "A bold title", body: "One short grey text under it.", icon: "sparkles"),
              PolishWhyParagraph(
                lead: "A second point", body: "Each point has its own box.", icon: "lock"),
            ])
        }
      }
      .environment(settings).environment(signIn)
    }
  }

  /// `CorrectionLearnedPillFace` at rest: the real face and copy, the palette of the sheet's own
  /// appearance, and the countdown a fixed way along so every run draws the same picture.
  private struct LearnedPillFaceSample: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        DesignPartsSheets.label("CorrectionLearnedPillFace")
        CorrectionLearnedPillFace(
          line: CorrectionLearnedPillCopy.line(
            for: LearnedCorrectionPillModel(
              id: UUID(uuidString: "4506A71A-0000-0000-0000-000000000002")!,
              wordID: UUID(uuidString: "4506A71A-0000-0000-0000-000000000003")!,
              canonical: "Tuist", kind: .added, phase: .learned)),
          progress: 0.4,
          palette: PillPalette.forScheme(colorScheme)
        )
        .fixedSize()
        .allowsHitTesting(false)
      }
    }
  }

  /// `LibraryToolbar` with `LibraryToolbarButton`s: outlined, outlined self-disabled, filled (#5472).
  private struct LibraryToolbarSample: View {
    @FocusState private var searchFocused: Bool

    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        DesignPartsSheets.label("LibraryToolbar, LibraryToolbarButton")
        BrandedSection {
          BrandedRow(showDivider: false) {
            LibraryToolbar(placeholder: "Search words", searchFocused: $searchFocused) {
              TextField("Search words", text: .constant("")).textFieldStyle(.plain)
            } actions: {
              LibraryToolbarButton(title: "Import", systemImage: "square.and.arrow.down") {}
              LibraryToolbarButton(
                title: "Export", systemImage: "square.and.arrow.up", isEnabled: false
              ) {}
              LibraryToolbarButton(title: "Add word", systemImage: "plus", isPrimary: true) {}
            }
          }
        }
      }
    }
  }

  /// `DictionaryHelpTour` on its first way, and `HelpQuestionRow` closed and open (#5268).
  private struct HelpPartsSample: View {
    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        DesignPartsSheets.label("DictionaryHelpTour")
        DictionaryHelpTour(
          way: .constant(.learns), replayRequest: .constant(0), shortcutLabel: "⌃⇧W", onSelect: { _ in },
          onOpenLink: { _ in })
        DesignPartsSheets.label("HelpQuestionRow")
        BrandedSection {
          ForEach(Array(DictionaryHelpCopy.questions.prefix(2).enumerated()), id: \.offset) {
            index, question in
            HelpQuestionRow(
              question: question, isOpen: index == 1, showDivider: index == 0, onToggle: {})
          }
        }
      }
    }
  }

  /// Sending meeting notes to a notes app (#5652). Nothing here reads a vault or sends a note.
  struct NoteAppsSheet: View {
    private let parts = NoteAppsParts()

    private static func line(_ line: MeetingNoteSender.Line) -> some View {
      MeetingSendLineBody(content: MeetingSendCopy.content(for: line, vaultName: "Work")) { _ in }
    }

    private static func about(
      _ action: PendingNote.Action?, canCancel: Bool = false
    ) -> MeetingNoteSender.Line.About {
      .init(
        app: .obsidian, place: "Clients/Acme", action: action, canChoosePlace: true,
        canCancel: canCancel)
    }

    private func popUp(_ suggestion: MeetingSendSuggestion) -> some View {
      MeetingSendPopover(
        popUp: .init(meetingID: UUID(), mode: .send([.obsidian])), sender: parts.sender,
        noteApps: parts.noteApps, suggestion: { suggestion }, close: {}
      )
      .sunlitSurfaceRoot()
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 16) {
        DesignPartsSheets.label("NoteAppTickRow, on and off")
        NoteAppTickRow(
          title: "AI summary", line: "With decisions and tasks.", isOn: .constant(true))
        NoteAppTickRow(
          title: "Full transcript", line: "Every word, with speaker names.", isOn: .constant(false))
        DesignPartsSheets.label("NoteAppFolderField, with and without a path")
        NoteAppFolderField(name: "Work", path: "Documents/Work") {
          Button {
          } label: {
            EnviousButtonLabel("Change\u{2026}")
          }
          .settingsButton(.quiet, isEnabled: true)
        }
        NoteAppFolderField(name: "No vault chosen", path: "") { EmptyView() }
        DesignPartsSheets.label("NoteSampleCard, for Obsidian and for Apple Notes")
        ForEach([NoteApp.obsidian, .appleNotes], id: \.self) { app in
          NoteSampleCard(
            app: app, title: NoteAppSetupModel.sampleTitle, date: NoteAppSetupModel.sampleDate,
            note: NoteAppSetupModel.sample(parts: NoteParts())
          )
          .frame(height: 360)
        }
        DesignPartsSheets.label("MeetingSendLine: saved, changed on both sides, vault gone")
        Self.line(.saved(Self.about(.create)))
        Self.line(.conflict(Self.about(.update)))
        Self.line(.vaultGone(Self.about(.create, canCancel: true)))
        DesignPartsSheets.label("MeetingSendPopover, with a known client and without one")
        popUp(parts.suggestion)
        popUp(.init())
        DesignPartsSheets.label("NoteAppSetupLayout (Obsidian), at three quarters of its size")
        NoteAppSetupSheet(model: parts.setup)
          .sunlitSurfaceRoot()
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          .scaleEffect(0.75, anchor: .topLeading)
          .frame(width: 540, height: 525, alignment: .topLeading)
        DesignPartsSheets.label("NoteAppClientsSection")
        NoteAppClientsSection()
        DesignPartsSheets.label("NoteAppClientEditSheet, with NoteAppPlaceField")
        NoteAppClientEditSheet(
          model: .init(subject: .client(parts.client.id), noteApps: parts.noteApps)
        )
        .sunlitSurfaceRoot()
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      }
      .padding(16)
      .environment(parts.noteApps).environment(parts.sender)
      .environment(parts.settings).environment(parts.permissions)
    }
  }

  /// The state behind `NoteAppsSheet`. The pop-up reads a vault without notes in the test folder;
  /// the setup window has one with a fixed path, which is on no disk.
  @MainActor
  struct NoteAppsParts {
    let noteApps: NoteAppsModel
    let sender: MeetingNoteSender
    let setup: NoteAppSetupModel
    let client: NoteAppsSetup.ClientRule
    /// The same client with its switch off, so the pop-up has its box.
    let suggestion: MeetingSendSuggestion
    let settings = SettingsManager(
      defaults: TestDefaults.suite("design-parts-\(UUID().uuidString)")!)
    let permissions = PermissionsService(
      calendarReader: { .granted }, emitTelemetry: { _, _, _ in },
      initialSnapshot: .init(calendarStatus: .granted), selfHeal: nil,
      flagStore: TestDefaults.permissionFlags())

    init() {
      let folder = TestTemporaryDirectory.url.appending(path: "NoteAppsSheet-\(UUID().uuidString)")
      let vault = folder.appending(path: "Work", directoryHint: .isDirectory)
      for name in [".obsidian", "Meetings", "Clients/Acme"] {
        try? FileManager.default.createDirectory(
          at: vault.appending(path: name), withIntermediateDirectories: true)
      }
      func model(vault: String, in store: String) -> NoteAppsModel {
        let model = NoteAppsModel(store: NoteAppsStore(directory: folder.appending(path: store)))
        _ = model.save {
          $0[.obsidian] = .init(
            isOn: true, parts: NoteParts(),
            meetings: .obsidian(vaultPath: vault, bookmark: nil, folder: "Meetings"))
        }
        return model
      }
      let noteApps = model(vault: vault.path(percentEncoded: false), in: "PopUp")
      let client = NoteAppsSetup.ClientRule(
        name: "Acme", domains: ["acme.com"],
        place: .obsidian(
          vaultPath: vault.path(percentEncoded: false), bookmark: nil, folder: "Meetings"),
        automaticSince: .now)
      _ = noteApps.save { $0.clients = [client] }
      self.client = client
      suggestion = .init(
        who: .client(
          .existing(
            .init(
              name: "Acme", domains: ["acme.com"],
              place: .obsidian(
                vaultPath: vault.path(percentEncoded: false), bookmark: nil,
                folder: "Clients/Acme")))),
        people: ["Dana Lee", "Sam Ortiz"])
      self.noteApps = noteApps
      sender = MeetingNoteSender(
        dependencies: .init(
          destinations: [.obsidian: ObsidianDestination()], setup: { noteApps.setup },
          exists: { _ in true }, source: { _ in nil }, flushTyping: { _ in true },
          records: MeetingNoteRecords(
            writer: MeetingFileWriter(
              store: MeetingStore(root: folder), writeRecord: { try $0.save($1) })),
          show: { _, _ in }, showApp: { _ in }, watch: { _ in nil }, emit: { _ in }, log: { _ in }))
      let shown = model(vault: "/Users/Shared/Documents/Work", in: "Setup")
      let shownVault = shown.setup[.obsidian].flatMap { ObsidianVault(savedIn: $0.meetings) }
      setup = NoteAppSetupModel(
        noteApps: shown, vaults: .init(found: [shownVault].compactMap(\.self), saved: shownVault),
        chooseFolder: { nil })
    }
  }
}
