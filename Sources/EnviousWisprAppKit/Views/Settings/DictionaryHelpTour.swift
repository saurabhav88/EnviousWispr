import SwiftUI
import os

/// The picture the tour shows now, and for which way (#5268 §3.4 E4). The playback writes it at
/// beats only; the step strip's progress line, the stage and the bold caption read it, and
/// nothing else does, so the card's header and footer never redraw for a beat.
@MainActor
@Observable
final class HelpTourShownFrame {
  private(set) var way: HelpTourWay
  private(set) var frame: HelpTourFrame

  init(way: HelpTourWay = .learns) {
    self.way = way
    self.frame = Self.opening(for: way)
  }

  /// Counts settles. The stage keys the picture to it, so a settle draws the picture afresh even
  /// when the frame value is already the final one (the last beat writes the final frame when its
  /// animation starts, so an animation still running has nothing else to stop it).
  private(set) var settles = 0

  /// Shows `frame` as `way`'s current picture. Writes only what changed.
  func show(_ frame: HelpTourFrame, for way: HelpTourWay) {
    if self.way != way { self.way = way }
    if self.frame != frame { self.frame = frame }
  }

  /// Shows `frame` and drops any animation of the picture in flight.
  func settle(on frame: HelpTourFrame, for way: HelpTourWay) {
    show(frame, for: way)
    settles += 1
  }

  /// What `way`'s picture draws: its last picture under Reduce Motion (§3.4 E7), the shown frame
  /// when it belongs to `way`, and otherwise `way`'s opening picture, so a newly picked way never
  /// draws a frame of the way before it.
  func frame(for way: HelpTourWay, reduceMotion: Bool) -> HelpTourFrame {
    if reduceMotion { return HelpTourScript.finalFrame(for: way) }
    return self.way == way ? frame : Self.opening(for: way)
  }

  static func opening(for way: HelpTourWay) -> HelpTourFrame {
    HelpTourScript.beats(for: way).first?.frame ?? HelpTourFrame(phase: 0, typed: 0)
  }
}

extension HelpTourWay {
  /// The way before this one; nil for the first.
  var previous: HelpTourWay? { HelpTourWay(rawValue: rawValue - 1) }
  /// The way after this one; nil for the last.
  var next: HelpTourWay? { HelpTourWay(rawValue: rawValue + 1) }
}

/// The Dictionary Help tour card (#5268 §3.1, approved mock v3): a title, the three ways, the
/// picture, three captions and a footer. The owner holds the selected way (bound to
/// `SettingsNavigationState`) and gets every pick and link through the callbacks; the card owns
/// the playback.
///
/// Playback (§3.4): one pass of the selected way, only while the picture can be seen, then it rests
/// on the last picture. Seen means mounted, the picture overlapping the visible part of the Help
/// pane, and the main window on screen (`MainWindowOnScreen`, #5174), the gate the #5007 demo used.
/// Help is an eager stack, so scrolling past the picture does not unmount it: the picture's own
/// overlap with the scroll view is measured, as Apple's `onGeometryChange` example does. One
/// `.task(id:)` keyed to the way, the replay count, what is seen and Reduce Motion runs the
/// reviewed `HelpTourPlayer`; any key change cancels the pass. When the picture stops being seen,
/// or with Reduce Motion, it settles on its last picture without animation; seen again, it plays
/// from the start.
///
/// This view reads the way but never the shown frame, so a beat redraws only the strip, the stage
/// and the captions (§3.4 E4).
struct DictionaryHelpTour: View {
  /// The way shown. Owned by navigation; the tour reads it live (a binding, so a running pass sees a
  /// change at once) and changes it only through `onSelect`.
  @Binding var way: HelpTourWay
  /// Raised by the owner to play the current way again ("Watch how" in the Quick Add block). Read
  /// live like `way`.
  @Binding var replayRequest: Int
  /// The Quick Add shortcut as the menu bar shows it, or nil when it would not fire.
  let shortcutLabel: String?
  /// A way was picked: from the strip, Back, Next or Start over. Never the current way.
  let onSelect: (HelpTourWay) -> Void
  /// The footer link of `way` was pressed (Open Self-Learning, Open Your Words, Change the
  /// shortcut).
  let onOpenLink: (HelpTourWay) -> Void

  /// The card's side inset (mock: 24 pt).
  static let inset: CGFloat = DesignSpacing.xxl + DesignSpacing.md

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// False while the main window is minimized, hidden or covered (#5174). Absent outside the main
  /// window, where it counts as seen.
  @Environment(MainWindowOnScreen.self) private var mainWindowOnScreen: MainWindowOnScreen?
  @State private var shown = HelpTourShownFrame()
  /// Play again presses.
  @State private var replays = 0
  @State private var isMounted = false
  /// Whether the picture overlaps the visible part of the scroll view; nil until measured, so a
  /// pass never starts before it is known.
  @State private var stageInViewport: Bool?
  /// The latest pass. A pass whose number is no longer the latest writes nothing.
  @State private var pass = 0

  /// Everything a pass depends on. Any change cancels the running pass and starts a new one.
  struct PlaybackKey: Equatable {
    let way: HelpTourWay
    let replay: Int
    /// Mounted, with the picture's overlap measured.
    let isKnown: Bool
    /// Mounted, the picture in the visible part of the scroll view, and the window on screen.
    let isSeen: Bool
    let reduceMotion: Bool
  }

  private var playbackKey: PlaybackKey {
    let isKnown = isMounted && stageInViewport != nil
    return PlaybackKey(
      way: way, replay: replays + replayRequest, isKnown: isKnown,
      isSeen: isKnown && stageInViewport == true && (mainWindowOnScreen?.isOnScreen ?? true),
      reduceMotion: reduceMotion)
  }

  var body: some View {
    let key = playbackKey
    BrandedSection {
      VStack(alignment: .leading, spacing: 0) {
        header
        HelpTourStrip(way: way, shown: shown, onSelect: select)
          .padding(.horizontal, Self.inset)
        HelpTourStage(way: way, shown: shown, shortcutLabel: shortcutLabel)
          // Only the picture counts as seen: in a short window the captions and footer can stay
          // in view after it scrolls away. Outside a scroll view (no `.scrollView` bounds) the
          // picture counts as in view.
          .onGeometryChange(for: Bool.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView) else { return true }
            return proxy.frame(in: .scrollView).intersects(CGRect(origin: .zero, size: viewport.size))
          } action: { stageInViewport = $0 }
          .padding(.horizontal, Self.inset)
          .padding(.top, DesignSpacing.xxl + DesignSpacing.xxs)
        HelpTourCaptions(way: way, shown: shown, shortcutLabel: shortcutLabel)
          .padding(.horizontal, Self.inset)
          .padding(.top, DesignSpacing.xxl)
        Rectangle().fill(Color.stDivider).frame(height: 1)
          .padding(.top, DesignSpacing.xxl + DesignSpacing.xxs)
        HelpTourFooter(
          way: way, onSelect: select, onPlayAgain: { replays += 1 }, onOpenLink: onOpenLink
        )
        .padding(.horizontal, Self.inset)
        .padding(.vertical, DesignSpacing.xl + DesignSpacing.xxs)
      }
    }
    .onAppear { isMounted = true }
    .onDisappear {
      // Leaving Help ends a seen picture too; mark it for the speed check like any other close.
      if playbackKey.isSeen { HelpTourSignpost.gateClosed(way: way, pass: pass) }
      isMounted = false
    }
    .task(id: key) { await play(key) }
  }

  /// One pass for `key`, or the settled last picture when the picture is not seen or motion is
  /// reduced. Before the picture is mounted and measured there is nothing to do.
  private func play(_ key: PlaybackKey) async {
    // A pass already replaced never claims the latest pass number.
    guard !Task.isCancelled else { return }
    pass += 1
    let mine = pass
    guard key.isKnown else { return }
    guard key.isSeen, !key.reduceMotion else {
      // Superseded already: the task for the new key settles or plays instead.
      guard playbackKey == key else { return }
      HelpTourSignpost.gateClosed(way: key.way, pass: mine)
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        shown.settle(on: HelpTourScript.finalFrame(for: key.way), for: key.way)
      }
      return
    }
    await HelpTourPlayer.live(
      // The live key too: a gate can close before SwiftUI cancels this task, and a beat that wakes
      // in that gap must not paint.
      way: key.way, isCurrent: { pass == mine && playbackKey == key },
      publish: { frame, animation in
        HelpTourSignpost.beat(way: key.way, pass: mine)
        show(frame, for: key.way, animation: animation)
      }
    ).run()
  }

  /// Shows `frame` with the standard motion curve stretched to `animation`, or at once with any
  /// animation already running discarded.
  private func show(_ frame: HelpTourFrame, for way: HelpTourWay, animation: Duration?) {
    if let animation, animation > .zero {
      withAnimation(DesignMotion.standard.speed(HelpTourScript.animationLength / animation)) {
        shown.show(frame, for: way)
      }
    } else {
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { shown.show(frame, for: way) }
    }
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.xxl) {
      Text(HelpTourCopy.title)
        .font(.firstRunTitle)
        .foregroundStyle(Color.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 0)
      Text(verbatim: HelpTourCopy.count(way))
        .font(.stRowLabel)
        .monospacedDigit()
        .foregroundStyle(Color.stTextTertiary)
    }
    .padding(.horizontal, Self.inset)
    .padding(.top, DesignSpacing.xxl + DesignSpacing.xs)
    .padding(.bottom, DesignSpacing.xxl)
  }

  /// Picking the way already shown does nothing.
  private func select(_ next: HelpTourWay) {
    guard next != way else { return }
    onSelect(next)
  }
}

// MARK: - Strip

/// The three ways as buttons: icon tile and title, the current one marked, and a line under each
/// that is full for the ways before, fills under the current one as its picture plays, and is
/// empty for the ways after. The line follows the shown frame's place in the timetable.
struct HelpTourStrip: View {
  let way: HelpTourWay
  let shown: HelpTourShownFrame
  let onSelect: (HelpTourWay) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let progress = Self.progress(way: way, frame: shown.frame(for: way, reduceMotion: reduceMotion))
    HStack(alignment: .top, spacing: DesignSpacing.md) {
      ForEach(HelpTourWay.allCases, id: \.self) { item in
        Button {
          onSelect(item)
        } label: {
          step(item, fill: item.rawValue < way.rawValue ? 1 : item == way ? progress : 0)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(item == way ? .isSelected : [])
      }
    }
  }

  /// How far the current way's picture has played: the shown frame's start time over the last
  /// beat's.
  static func progress(way: HelpTourWay, frame: HelpTourFrame) -> Double {
    let beats = HelpTourScript.beats(for: way)
    guard let last = beats.last, last.at > .zero,
      let index = beats.firstIndex(where: { $0.frame == frame })
    else { return 0 }
    return beats[index].at / last.at
  }

  private func step(_ item: HelpTourWay, fill: Double) -> some View {
    let lit = item.rawValue <= way.rawValue
    return VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      HStack(spacing: DesignSpacing.lg) {
        Image(systemName: HelpTourCopy.icon(item))
          .font(.stRowTitle)
          .foregroundStyle(lit ? Color.white : Color.stTextTertiary)
          .frame(width: 32, height: 32)
          .background(
            RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
              .fill(lit ? Color.stAccentSolid : Color.stInputBg)
          )
          .overlay(
            RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
              .strokeBorder(Color.stDivider, lineWidth: lit ? 0 : 1)
          )
          .accessibilityHidden(true)
        Text(HelpTourCopy.stepTitle(item))
          .font(.stRowLabel)
          .foregroundStyle(item == way ? Color.stTextPrimary : Color.stTextSecondary)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
      Capsule().fill(Color.stDivider)
        .frame(height: 3)
        .overlay {
          Capsule().fill(Color.stAccent)
            .scaleEffect(x: fill, y: 1, anchor: .leading)
            // A settle draws the fill afresh, so its animation stops with the picture's; only the
            // fill, so the step buttons and their focus stay.
            .id(shown.settles)
        }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
  }
}

// MARK: - Stage

/// The picture: the current way's scene drawn at `HelpTourCanvas.size` and scaled to the card's
/// width with one scale, inside a dark screen bezel. One image to VoiceOver, described per way.
struct HelpTourStage: View {
  let way: HelpTourWay
  let shown: HelpTourShownFrame
  let shortcutLabel: String?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var scale: CGFloat = 1

  var body: some View {
    let size = HelpTourCanvas.size
    Color.clear
      .aspectRatio(size.width / size.height, contentMode: .fit)
      .frame(maxWidth: .infinity)
      .onGeometryChange(for: CGFloat.self) { proxy in
        proxy.size.width
      } action: { width in
        scale = width / size.width
      }
      .overlay(alignment: .topLeading) {
        HelpTourScene(
          way: way, frame: shown.frame(for: way, reduceMotion: reduceMotion),
          shortcutLabel: shortcutLabel
        )
        .frame(width: size.width, height: size.height)
        // A settle draws the picture afresh, so an animation in flight stops at once.
        .id(shown.settles)
        .scaleEffect(scale, anchor: .topLeading)
        .allowsHitTesting(false)
      }
      .clipShape(RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous))
      .padding(DesignSpacing.md)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous).fill(Color.black)
      )
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text(HelpTourCopy.pictureDescription(way)))
      .accessibilityAddTraits(.isImage)
  }
}

// MARK: - Captions

/// The current way's three steps, numbered. The step the picture is on is bold with a filled
/// number; the numbers before it read as done.
struct HelpTourCaptions: View {
  let way: HelpTourWay
  let shown: HelpTourShownFrame
  let shortcutLabel: String?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let active = Self.activeIndex(
      way: way, phase: shown.frame(for: way, reduceMotion: reduceMotion).phase)
    let lines = HelpTourCopy.captions(way, shortcutLabel: shortcutLabel)
    HStack(alignment: .top, spacing: DesignSpacing.xl) {
      ForEach(lines.indices, id: \.self) { index in
        HStack(alignment: .top, spacing: DesignSpacing.lg) {
          number(index, active: active)
          // §3.1: the step the picture is on is bold; the others are secondary.
          Text(verbatim: lines[index])
            .font(index == active ? .stRowLabel : .stBody)
            .foregroundStyle(index == active ? Color.stTextPrimary : Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, DesignSpacing.xxs)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
      }
    }
  }

  /// Which caption a phase belongs to (mock `CAPS`).
  static func activeIndex(way: HelpTourWay, phase: Int) -> Int {
    switch way {
    case .learns: phase <= 2 ? 0 : phase <= 4 ? 1 : 2
    case .addWord: phase <= 1 ? 0 : phase <= 3 ? 1 : 2
    case .quickAdd: phase <= 1 ? 0 : phase == 2 ? 1 : 2
    }
  }

  private func number(_ index: Int, active: Int) -> some View {
    let isActive = index == active
    let isDone = index < active
    return Text(index + 1, format: .number)
      .font(.stRowLabel)
      .foregroundStyle(
        isActive ? Color.white : isDone ? Color.stAccent : Color.stTextTertiary
      )
      .frame(width: 24, height: 24)
      .background(
        Circle().fill(
          isActive ? Color.stAccentSolid : isDone ? Color.stAccentLight : Color.stInputBg)
      )
      .overlay(Circle().strokeBorder(Color.stDivider, lineWidth: isActive || isDone ? 0 : 1))
      .background(
        Circle().fill(Color.stAccent.opacity(0.22)).padding(-DesignSpacing.xs)
          .opacity(isActive ? 1 : 0)
      )
      .accessibilityHidden(true)
  }
}

// MARK: - Footer

/// The way's link, Play again, Back and Next ("Start over" on the last way). Takes no playback
/// input, so beats never redraw it.
struct HelpTourFooter: View {
  let way: HelpTourWay
  let onSelect: (HelpTourWay) -> Void
  let onPlayAgain: () -> Void
  let onOpenLink: (HelpTourWay) -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: DesignSpacing.md) {
        link
        Spacer(minLength: DesignSpacing.md)
        controls
      }
      VStack(alignment: .leading, spacing: DesignSpacing.lg) {
        link
        HStack(spacing: DesignSpacing.md) {
          Spacer(minLength: 0)
          controls
        }
      }
    }
  }

  private var link: some View {
    Button {
      onOpenLink(way)
    } label: {
      EnviousButtonLabel(
        HelpTourCopy.link(way), size: .medium, trailingSystemImage: "chevron.right")
    }
    .settingsButton(.quiet, size: .medium, isEnabled: true)
  }

  @ViewBuilder private var controls: some View {
    Button {
      onPlayAgain()
    } label: {
      EnviousButtonLabel(
        HelpTourCopy.playAgain, size: .medium, systemImage: "arrow.counterclockwise")
    }
    .settingsButton(.quiet, size: .medium, isEnabled: true)
    // Back on the first way: disabled and hidden, as the mock draws it, so Next keeps its place.
    Button {
      if let previous = way.previous { onSelect(previous) }
    } label: {
      EnviousButtonLabel(HelpTourCopy.back, size: .medium, systemImage: "chevron.left")
    }
    .settingsButton(.quiet, size: .medium, isEnabled: way.previous != nil)
    .opacity(way.previous == nil ? 0 : 1)
    .accessibilityHidden(way.previous == nil)
    Button {
      onSelect(way.next ?? .learns)
    } label: {
      if way.next == nil {
        EnviousButtonLabel(HelpTourCopy.startOver, size: .medium)
      } else {
        EnviousButtonLabel(HelpTourCopy.next, size: .medium, trailingSystemImage: "chevron.right")
      }
    }
    .settingsButton(.filled, size: .medium, isEnabled: true)
  }
}

// MARK: - Copy

/// The tour card's words (approved mock v3). Example words in the pictures live in
/// `HelpTourWords` and stay untranslated.
enum HelpTourCopy {
  static var title: LocalizedStringResource {
    LocalizedStringResource(
      "Teach EnviousWispr your words", comment: "Dictionary Help tour: the card's title.")
  }

  static func count(_ way: HelpTourWay) -> String {
    String(
      localized: "\(String(way.rawValue)) of \(String(HelpTourWay.allCases.count))",
      comment:
        "Dictionary Help tour: which of the ways is shown, as in 1 of 3. The first %@ is the way's number, the second how many ways there are."
    )
  }

  static func icon(_ way: HelpTourWay) -> String {
    switch way {
    case .learns: "sparkles"
    case .addWord: "plus.square"
    case .quickAdd: "keyboard"
    }
  }

  static func stepTitle(_ way: HelpTourWay) -> LocalizedStringResource {
    switch way {
    case .learns:
      LocalizedStringResource(
        "It learns by itself",
        comment: "Dictionary Help tour: way 1, words EnviousWispr learns from your corrections.")
    case .addWord:
      LocalizedStringResource(
        "Add a word yourself",
        comment: "Dictionary Help tour: way 2, adding a word on Your Words.")
    case .quickAdd:
      LocalizedStringResource(
        "Add from any app",
        comment: "Dictionary Help tour: way 3, Quick Add from a word highlighted in any app.")
    }
  }

  /// The way's three steps. Way 3's second step names the live Quick Add shortcut, or the menu
  /// bar's Add item when no shortcut would fire.
  static func captions(_ way: HelpTourWay, shortcutLabel: String?) -> [String] {
    switch way {
    case .learns:
      [
        String(
          localized: "Dictate as usual",
          comment: "Dictionary Help tour, way 1, step 1: you dictate as you always do."),
        String(
          localized: "Fix the wrong word",
          comment: "Dictionary Help tour, way 1, step 2: you correct a misheard word yourself."),
        String(
          localized: "It remembers",
          comment: "Dictionary Help tour, way 1, step 3: EnviousWispr learns the correction."),
      ]
    case .addWord:
      [
        String(
          localized: "Press Add word",
          comment:
            "Dictionary Help tour, way 2, step 1. Add word is the button on Your Words; use the same words as that button."
        ),
        String(
          localized: "Type the spelling",
          comment: "Dictionary Help tour, way 2, step 2: type the word as it should be written."),
        String(
          localized: "Add what it mishears",
          comment:
            "Dictionary Help tour, way 2, step 3: add the wrong forms dictation hears instead of the word."
        ),
      ]
    case .quickAdd:
      [
        String(
          localized: "Highlight a word",
          comment: "Dictionary Help tour, way 3, step 1: select a misheard word in any app."),
        shortcutLabel.map {
          String(
            localized: "Press \($0)",
            comment: "Dictionary Help tour, way 3, step 2. %@ is the Quick Add key combination.")
        }
          ?? String(
            localized: "Open the EnviousWispr menu and choose the Add item.",
            comment:
              "Dictionary settings, Quick Add teaching card: step 2 when no keybind is set. Add is the first word of the menu item; use the same word as that menu item in this language."
          ),
        String(
          localized: "Pick the right word",
          comment:
            "Dictionary Help tour, way 3, step 3: choose the saved word the highlighted text should become."
        ),
      ]
    }
  }

  /// What VoiceOver reads for the picture. Way 3's holds for both the shortcut and the menu.
  static func pictureDescription(_ way: HelpTourWay) -> LocalizedStringResource {
    switch way {
    case .learns:
      LocalizedStringResource(
        "Picture: you dictate in Notes and EnviousWispr types twist. You change it to Tuist, and a notice says EnviousWispr learned Tuist.",
        comment:
          "Dictionary Help tour: VoiceOver description of the way 1 picture. twist and Tuist are example words; keep them."
      )
    case .addWord:
      LocalizedStringResource(
        "Picture: on Your Words you press Add word, type Tuist, choose Brand and add twist as a mishearing. Tuist appears in your words.",
        comment:
          "Dictionary Help tour: VoiceOver description of the way 2 picture. Tuist and twist are example words; keep them. Add word and Brand are the app's own labels."
      )
    case .quickAdd:
      LocalizedStringResource(
        "Picture: in Mail you highlight sir sha, open Quick Add, and add it as a spelling of Saoirse.",
        comment:
          "Dictionary Help tour: VoiceOver description of the way 3 picture. sir sha and Saoirse are example words; keep them."
      )
    }
  }

  static func link(_ way: HelpTourWay) -> LocalizedStringResource {
    switch way {
    case .learns:
      LocalizedStringResource(
        "Open Self-Learning",
        comment: "Dictionary Help tour: button that opens the Self-Learning tab of Dictionary.")
    case .addWord:
      LocalizedStringResource(
        "Open Your Words",
        comment: "Dictionary Help tour: button that opens the Your Words tab of Dictionary.")
    case .quickAdd:
      LocalizedStringResource(
        "Change the shortcut",
        comment:
          "Dictionary Help tour: button that opens Keybinds to change the Quick Add shortcut.")
    }
  }

  static var playAgain: LocalizedStringResource {
    LocalizedStringResource(
      "Play again", comment: "Dictionary Help tour: button that plays the current picture again.")
  }
  static var back: LocalizedStringResource {
    LocalizedStringResource("Back", comment: "Dictionary Help tour: button for the previous way.")
  }
  static var next: LocalizedStringResource {
    LocalizedStringResource("Next", comment: "Dictionary Help tour: button for the next way.")
  }
  static var startOver: LocalizedStringResource {
    LocalizedStringResource(
      "Start over", comment: "Dictionary Help tour: button on the last way that goes back to way 1."
    )
  }
}

// MARK: - Signposts

/// Debug-build events for the tour's speed check (#5268 §3a): one per beat shown and one each time
/// the picture settles because it is not seen (or motion is reduced). After the picture leaves the
/// screen no further beat event may appear. Release builds emit nothing.
enum HelpTourSignpost {
  #if DEBUG
    static let signposter = OSSignposter(subsystem: "com.enviouswispr.app", category: "HelpTour")
  #endif

  /// `way` and `pass` let a trace tell a stale beat from the new pass's first one.
  static func beat(way: HelpTourWay, pass: Int) {
    #if DEBUG
      signposter.emitEvent("HelpTourBeat", "way \(way.rawValue) pass \(pass)")
    #endif
  }

  static func gateClosed(way: HelpTourWay, pass: Int) {
    #if DEBUG
      signposter.emitEvent("HelpTourGateClosed", "way \(way.rawValue) pass \(pass)")
    #endif
  }
}
