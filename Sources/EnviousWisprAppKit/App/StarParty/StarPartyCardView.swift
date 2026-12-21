import EnviousWisprCore
import SwiftUI

/// Copy owner for the star card (#5582), read by the card, the menu bar menu and VoiceOver.
enum StarPartyCopy {
  static let wordsPerPage = 250

  static var wordsLine: String {
    String(
      localized: "words by voice!",
      comment:
        "Star card, right under a big number: how many words the person has dictated so far. Example: 1,240 / words by voice!"
    )
  }

  /// Nil below half a page, where "about a page" is not true.
  static func pagesLine(words: Int) -> String? {
    let pages = Int((Double(words) / Double(wordsPerPage)).rounded())
    guard pages > 0 else { return nil }
    if pages == 1 {
      return String(
        localized: "That's about a page you didn't type.",
        comment: "Star card: the person's dictated words fill about one page of text.")
    }
    return String(
      localized: "That's about \(pages) pages you didn't type.",
      comment:
        "Star card: how many pages of text the person's dictated words fill, always two or more.")
  }

  static var askLine: String {
    String(
      localized: "Enjoying it? A star helps others find us.",
      comment:
        "Star card: asks for a star on the app's GitHub page. Also the card's title in the menu bar menu."
    )
  }

  static var starLabel: String {
    String(
      localized: "Star on GitHub",
      comment: "Star card button: opens the app's GitHub page, where the person can give a star.")
  }

  static var thanksLabel: String {
    String(
      localized: "Thank you!",
      comment: "Star card: replaces the button's words for a second after the person presses it.")
  }

  static var noThanksLabel: String {
    String(
      localized: "No thanks",
      comment: "Star card: quiet button that closes the card for good.")
  }
}

struct StarPartyCardModel: Hashable, Sendable {
  let words: Int
  /// False under Reduce Motion: the card shows finished, and nothing on it moves.
  let animates: Bool

  var pagesLine: String? { StarPartyCopy.pagesLine(words: words) }

  /// The number and what it means, as one sentence for VoiceOver.
  var headline: String {
    ["\(words.formatted()) \(StarPartyCopy.wordsLine)", pagesLine]
      .compactMap(\.self).joined(separator: " ")
  }

  /// What VoiceOver reads when the card appears.
  var announcement: String { "\(headline) \(StarPartyCopy.askLine)" }
}

/// The party: the lips cheer, the word count runs up, and one button asks for a star. Times and
/// sizes come from the mock-up the founder approved on 2026-12-21 (#5582).
struct StarPartyCardView: View {
  let model: StarPartyCardModel
  let onStar: () -> Void
  let onNoThanks: () -> Void

  /// The confetti and the count start together, after the card has landed.
  static let popDelay: TimeInterval = 0.34
  private static let countSeconds: TimeInterval = 0.95
  /// One cheer, then the logo. The mock-up's grin after it held the bars wide apart for a second,
  /// which read as a wrong logo at rest (founder 2026-12-21).
  private static let lipsRoutine = RainbowLipsRoutine([(.still, 0.3), (.cheer, 1.45)])
  static let gold = RainbowLipsGeometry.upper[2].color

  /// The person can turn on Reduce Motion while the card is open.
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var animates: Bool { model.animates && !reduceMotion }

  @State private var landed: Bool
  @State private var lipsRest: Bool
  @State private var thanked = false
  @State private var hoversStar = false

  init(
    model: StarPartyCardModel, onStar: @escaping () -> Void, onNoThanks: @escaping () -> Void
  ) {
    self.model = model
    self.onStar = onStar
    self.onNoThanks = onNoThanks
    _landed = State(initialValue: !model.animates)
    _lipsRest = State(initialValue: !model.animates)
  }

  var body: some View {
    VStack(spacing: 0) {
      headline
      Divider().overlay(Color.stDivider).padding(.top, 11)
      Text(StarPartyCopy.askLine)
        .font(.stBody)
        .foregroundStyle(.stTextSecondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 10)
      starButton.zIndex(1)
      Button(action: onNoThanks) {
        Text(StarPartyCopy.noThanksLabel)
          .font(.stBody.weight(.medium))
          .foregroundStyle(.stAccent)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(thanked)
      .padding(.top, 10)
    }
    // The window is exactly as big as the card, so the contents pop and the card stays still.
    .scaleEffect(landed ? 1 : 0.84)
    .animation(.spring(response: 0.41, dampingFraction: 0.52), value: landed)
    .opacity(landed ? 1 : 0)
    .animation(.linear(duration: 0.12), value: landed)
    .padding(EdgeInsets(top: 12, leading: 20, bottom: 16, trailing: 20))
    .floatingCardSurface()
    .task {
      guard model.animates else { return }
      landed = true
      try? await Task.sleep(for: .seconds(Self.lipsRoutine.duration))
      lipsRest = true
    }
  }

  private var headline: some View {
    VStack(spacing: 0) {
      // `.voice(.none)` glides to the still logo and stays there. It takes over as the cheer ends,
      // before the slow wave a one-shot would settle into.
      RainbowLipsMotionView(
        size: 92, motion: lipsRest ? .voice(.none) : .oneShot(Self.lipsRoutine, take: 1),
        reduceMotion: !animates
      )
      .frame(width: 92, height: 92)
      .padding(.top, -13)
      .padding(.bottom, -11)
      CountingNumber(value: landed ? Double(model.words) : 0)
        .animation(
          .timingCurve(0.215, 0.61, 0.355, 1, duration: Self.countSeconds).delay(Self.popDelay),
          value: landed
        )
        .keyframeAnimator(initialValue: 1.0, trigger: landed) { number, scale in
          number.scaleEffect(scale)
        } keyframes: { _ in
          LinearKeyframe(1.0, duration: Self.popDelay + Self.countSeconds)
          CubicKeyframe(1.1, duration: 0.25)
          CubicKeyframe(1.0, duration: 0.25)
        }
      Text(StarPartyCopy.wordsLine)
        .font(.stCelebrationTitle)
        .foregroundStyle(.stTextPrimary)
        .padding(.top, 3)
        .padding(.bottom, 4)
      if let pagesLine = model.pagesLine {
        Text(pagesLine)
          .font(.stBody)
          .foregroundStyle(.stTextBody)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(model.headline)
  }

  private var starButton: some View {
    Button {
      guard !thanked else { return }
      thanked = true
      onStar()
    } label: {
      HStack(spacing: 8) {
        if animates { twistingStar } else { star }
        Text(thanked ? StarPartyCopy.thanksLabel : StarPartyCopy.starLabel)
          .font(.firstRunLabel)
          .foregroundStyle(.white)
          .fixedSize()  // French fills the whole row.
      }
      .padding(.horizontal, 26)
      .padding(.vertical, 10)
      .contentShape(Capsule())
      .background(Capsule().fill(hoversStar ? Color.stAccentSolidHover : Color.stAccentSolid))
    }
    .buttonStyle(.plain)
    .onHover { hoversStar = $0 }
    .animation(animates ? SettingsHover.animation : nil, value: hoversStar)
    .background { if thanked, animates { StarBurst() } }
  }

  private var star: some View {
    Image(systemName: "star.fill")
      .resizable()
      .scaledToFit()
      .frame(width: 18, height: 18)
      .foregroundStyle(Self.gold)
      .accessibilityHidden(true)
  }

  /// Twists once when the count lands and once more, faster, when it is pressed.
  private var twistingStar: some View {
    star.keyframeAnimator(initialValue: 0.0, trigger: thanked ? 2 : landed ? 1 : 0) { star, turn in
      star
        .rotationEffect(.degrees(72 * turn))
        .scaleEffect(1 + 0.55 * sin(turn * .pi))
    } keyframes: { _ in
      LinearKeyframe(0.0, duration: thanked ? 0 : Self.popDelay + Self.countSeconds + 0.15)
      LinearKeyframe(1.0, duration: thanked ? 0.5 : 0.7)
    }
  }
}

/// The big number, drawn at every step on its way up.
private struct CountingNumber: View, @MainActor Animatable {
  var value: Double

  var animatableData: Double {
    get { value }
    set { value = newValue }
  }

  var body: some View {
    Text(Int(value.rounded()).formatted())
      .font(.stCelebrationNumber)
      .monospacedDigit()
      .tracking(-0.9)
      .lineLimit(1)
      .foregroundStyle(.stAccent)
  }
}

/// Ten small gold stars that jump out of the button. They stay flat and wide, because the card's
/// window cuts off what leaves the card.
private struct StarBurst: View {
  @State private var out = false

  var body: some View {
    ZStack {
      ForEach(0..<10, id: \.self) { index in
        let angle = Double(index) / 10 * 2 * .pi + 0.3
        let reach = 62 + StarPartyConfetti.noise(Double(index)) * 46
        Image(systemName: "star.fill")
          .resizable()
          .scaledToFit()
          .frame(width: 14, height: 14)
          .foregroundStyle(StarPartyCardView.gold)
          .rotationEffect(.radians(out ? 3.4 + Double(index) : Double(index)))
          .offset(
            x: out ? cos(angle) * reach * 1.35 : 0, y: out ? sin(angle) * reach * 0.5 : 0)
          .animation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.85), value: out)
          .opacity(out ? 0 : 1)
          .animation(.linear(duration: 0.85), value: out)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear { out = true }
  }
}
