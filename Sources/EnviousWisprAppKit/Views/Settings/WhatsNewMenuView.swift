import AppKit
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// The one face of the two utility buttons beside Dictate (What's New and Send Feedback):
/// the same square, corner radius, hit area, hover and open-popover look (controls item 14).
enum ToolbarUtilityFace {
  static let size: CGFloat = 30
  static let cornerRadius: CGFloat = 8
  /// Rim strength: resting, and while the button's popover is open.
  static func borderOpacity(isOpen: Bool) -> Double { isOpen ? 0.55 : 0.22 }
  /// Extra tint over the resting fill while the popover is open (0 at rest).
  static func openTintOpacity(isOpen: Bool) -> Double { isOpen ? 0.14 : 0 }
}

extension View {
  /// Gives a toolbar utility glyph the shared square face and an equal hit area.
  func toolbarUtilityFace(isOpen: Bool) -> some View {
    let shape = RoundedRectangle(cornerRadius: ToolbarUtilityFace.cornerRadius, style: .continuous)
    return self
      .frame(width: ToolbarUtilityFace.size, height: ToolbarUtilityFace.size)
      .background(shape.fill(Color.stAccentLight))
      .background(shape.fill(Color.stAccent.opacity(ToolbarUtilityFace.openTintOpacity(isOpen: isOpen))))
      .overlay(
        shape
          .strokeBorder(
            Color.stAccent.opacity(ToolbarUtilityFace.borderOpacity(isOpen: isOpen)), lineWidth: 1
          )
          .allowsHitTesting(false)
      )
      .settingsHoverRow(cornerRadius: ToolbarUtilityFace.cornerRadius)
      .contentShape(shape)
  }
}

/// C4 installs this immediately left of Feedback, retaining the shell's existing
/// toolbar background and spacer treatment. Requires the shell's SettingsManager.
/// Icon only at every window width (founder, 2026-10-03): the caption is the button's
/// accessible name and tooltip, so the toolbar always has room for Feedback and Record.
struct WhatsNewToolbarButton: View {
  var caption: LocalizedStringResource = "What's New & Updates"
  @Environment(SettingsManager.self) private var settings
  @Environment(UpdateCoordinatorHolder.self) private var updates
  @State private var presentation = WhatsNewMenuPresentation()
  @State private var openedFromKeyboard = false
  @State private var openedFromAccessibility = false
  @State private var isMounted = false
  @FocusState private var buttonFocused: Bool
  @AccessibilityFocusState private var accessibilityFocused: Bool

  var body: some View {
    Button(action: openMenu) {
      WhatsNewGiftGlyph(isUnread: settings.hasUnreadWhatsNew)
        .toolbarUtilityFace(isOpen: presentation.isPresented)
    }
    .buttonStyle(.plain)
    .focused($buttonFocused)
    .accessibilityFocused($accessibilityFocused)
    .accessibilityLabel(Text(caption))
    .help(Text(caption))
    .accessibilityValue(
      settings.hasUnreadWhatsNew ? Text("New release notes") : Text("No new release notes")
    )
    .popover(isPresented: $presentation.isPresented, arrowEdge: .bottom) {
      WhatsNewMenuView(coordinator: updates.coordinator)
        .onAppear { presentation.didOpen(settings: settings) }
        .onExitCommand { presentation.dismiss() }
    }
    .onAppear { isMounted = true }
    .onDisappear {
      isMounted = false
      openedFromKeyboard = false
      openedFromAccessibility = false
    }
    .onChange(of: presentation.isPresented) { _, isShowing in
      guard isShowing == false else { return }
      defer {
        openedFromKeyboard = false
        openedFromAccessibility = false
      }
      guard isMounted else { return }
      if openedFromKeyboard { buttonFocused = true }
      if openedFromAccessibility && NSWorkspace.shared.isVoiceOverEnabled {
        accessibilityFocused = true
      }
    }
  }

  private func openMenu() {
    openedFromKeyboard = buttonFocused
    openedFromAccessibility = accessibilityFocused
    presentation.requestOpen()
  }
}

/// Current release only, with actions outside the scroll so they stay reachable.
/// Does not own, cancel or infer the progress of Sparkle's attended update check.
struct WhatsNewMenuView: View {
  let coordinator: UpdateCoordinator?
  let entries: [WhatsNewMenuPresentation.ReleaseEntry]
  let version: String
  /// Height of the soft fade over the bottom of the notes area.
  static let fadeHeight: CGFloat = 28
  /// Stronger than a list row's tint: these two links are the menu's only actions, and
  /// the founder asked that they light up clearly under the pointer (2026-10-03).
  static let linkHoverTint = Color.stAccent.opacity(0.14)

  init(
    coordinator: UpdateCoordinator?,
    entries: [WhatsNewMenuPresentation.ReleaseEntry] = WhatsNewMenuPresentation.entries(),
    version: String = WhatsNewConstants.currentContentVersion
  ) {
    self.coordinator = coordinator
    self.entries = entries
    self.version = version
  }

  var body: some View {
    let status = WhatsNewMenuPresentation.updateStatus(coordinator?.service.state)
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("What's New")
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
        Text("v\(version)")
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
      }
      // Only news earns the line under the title; the idle "Check for updates" prompt
      // repeated the button at the bottom (founder, 2026-10-03).
      if let headline = status.headline {
        Text(headline)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          ForEach(entries) { entry in
            HStack(alignment: .top, spacing: 10) {
              SettingsRowIcon(systemName: entry.icon)
                .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 5) {
                Text(entry.title)
                  .font(.stRowLabel.weight(.semibold))
                  .foregroundStyle(.stTextPrimary)
                  .accessibilityAddTraits(.isHeader)
                Text(entry.description)
                  .font(.stRowHelper)
                  .foregroundStyle(.stTextSecondary)
                // Same bullet list as main's What's New page, in the menu's helper type.
                if !entry.bullets.isEmpty {
                  VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(entry.bullets.enumerated()), id: \.offset) { _, bullet in
                      HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: "•")
                          .foregroundStyle(.stTextTertiary)
                          .accessibilityHidden(true)
                        Text(bullet)
                          .font(.stRowHelper)
                          .foregroundStyle(.stTextSecondary)
                      }
                    }
                  }
                }
              }
              .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 8)
        // Room to scroll the last note clear of the fade below.
        .padding(.bottom, Self.fadeHeight)
      }
      // Fixed height so the links below never move (founder, 2026-10-03). `.visible`
      // shows the bar unless the Mac's "Show scroll bars" setting hides it, so a soft
      // fade at the bottom tells every reader more notes wait below.
      .scrollIndicators(.visible)
      .overlay(alignment: .bottom) {
        LinearGradient(
          colors: [Color.stSectionBg.opacity(0), Color.stSectionBg],
          startPoint: .top, endPoint: .bottom
        )
        .frame(height: Self.fadeHeight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      .frame(height: 320)

      Divider()
      Link(destination: WhatsNewMenuPresentation.releasesURL) {
        Label("All release notes on GitHub", systemImage: "arrow.up.right.square")
          .font(.stRowLabel)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 5)
          .padding(.horizontal, 6)
          .settingsHoverRow(tint: Self.linkHoverTint)
          .contentShape(Rectangle())
      }
      .foregroundStyle(.stAccent)
      // The hover tint pads 6pt inside each label; pull the row back so its text stays
      // aligned with the notes above.
      .padding(.horizontal, -6)
      Button {
        coordinator?.requestUserUpdateAction(source: "whats_new_menu", mode: .checkForUpdates)
      } label: {
        Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
          .font(.stRowLabel)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 5)
          .padding(.horizontal, 6)
          .settingsHoverRow(tint: Self.linkHoverTint)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .foregroundStyle(.stAccent)
      .disabled(status.canCheck == false)
      .padding(.horizontal, -6)
    }
    .padding(18)
    .frame(width: 380)
    .sunlitPopoverBackground(base: .stSectionBg)
  }
}

/// The gift icon: an animated rainbow while there are new release notes, plain accent
/// purple otherwise (founder, 2026-10-03). Ported from main's retired
/// `WhatsNewSidebarGlyph`, including its Reduce Motion handling.
struct WhatsNewGiftGlyph: View {
  let isUnread: Bool

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The shimmer redraws 30 times a second while notes are unread. Behind another app's
  /// window nobody sees it, so it holds still there instead of spending the frames
  /// (#3385 performance follow-up).
  @Environment(\.controlActiveState) private var activeState

  private static let rainbowColors: [Color] = [
    Color(red: 1.0, green: 0.165, blue: 0.251),
    Color(red: 1.0, green: 0.549, blue: 0.0),
    Color(red: 1.0, green: 0.843, blue: 0.0),
    Color(red: 0.0, green: 0.98, blue: 0.604),
    Color(red: 0.118, green: 0.565, blue: 1.0),
    Color(red: 0.541, green: 0.169, blue: 0.886),
  ]

  /// The one drawing of the unread rainbow gift, shared by the still (Reduce Motion) and
  /// animated paths so both draw identical pixels at the same phase (#5175). Internal, not
  /// private, so `WhatsNewMenuTests` can compare it pixel for pixel.
  static func unreadRainbowGlyph(phase: Double) -> some View {
    LinearGradient(
      colors: rainbowColors,
      startPoint: UnitPoint(x: phase - 1.0, y: 0.0),
      endPoint: UnitPoint(x: phase, y: 1.0)
    )
    .mask(Image(systemName: "gift").font(.system(size: 15, weight: .semibold)))
    .compositingGroup()
  }

  var body: some View {
    if isUnread {
      Group {
        if reduceMotion {
          // Reduce Motion holds the gift still, so no timeline is mounted (#5175).
          Self.unreadRainbowGlyph(phase: 0.25)
        } else {
          TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: activeState == .inactive)) {
            context in
            let t = context.date.timeIntervalSinceReferenceDate
            Self.unreadRainbowGlyph(phase: t.truncatingRemainder(dividingBy: 3.0) / 3.0)
          }
        }
      }
      .frame(width: 18, height: 18)
      .accessibilityHidden(true)
    } else {
      Image(systemName: "gift")
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(Color.stAccent)
        .accessibilityHidden(true)
    }
  }
}
