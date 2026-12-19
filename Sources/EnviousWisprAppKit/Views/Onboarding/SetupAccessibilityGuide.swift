import SwiftUI

/// The steps are examples, never a second source of permission status.
struct SetupAccessibilityGuide: View {
  let dictationKey: String
  let hide: () -> Void
  @State private var step = Step.add

  enum Step: Int, CaseIterable {
    case add, access, confirm

    var label: LocalizedStringKey {
      switch self {
      case .add: "Add app"
      case .access: "Access"
      case .confirm: "Confirm"
      }
    }

    var title: LocalizedStringKey {
      switch self {
      case .add: "Add EnviousWispr"
      case .access: "Enable your shortcut"
      case .confirm: "Review the five items"
      }
    }

    func instructions(key: String) -> LocalizedStringKey {
      switch self {
      case .add:
        return "Click **+**. If a menu appears, click **Choose App**. In **Applications**, select **EnviousWispr** and click **Add**."
      case .access:
        let name = key.isEmpty ? String(localized: "your dictation key") : key
        return "For \(name) and automatic paste across apps, select **Override System Protections**. **Choose Apps** can limit both."
      case .confirm:
        return "Read what macOS allows. If you agree, click **OK** beside each item. Scroll down if needed, then click **Allow** and confirm on your Mac."
      }
    }

    var duration: TimeInterval {
      switch self {
      case .add: 6.7
      case .access: 5.3
      case .confirm: 9.6
      }
    }

    var still: TimeInterval {
      switch self {
      case .add: 4.45
      case .access: 3.1
      case .confirm: 2.6
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      VStack(alignment: .leading, spacing: DesignSpacing.xl) {
        steps
        ScrollView {
          VStack(alignment: .leading, spacing: DesignSpacing.md) {
            Text(step.title)
              .font(.firstRunTitle)
              .accessibilityAddTraits(.isHeader)
            Text(step.instructions(key: dictationKey))
              .font(.firstRunBody)
              .foregroundStyle(Color.obTextSecondary)
              .lineSpacing(DesignSpacing.xxs)
              .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            GuidePlayer(step: step)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .id(step)
        .transition(.identity)
        reassurance
        navigation
      }
      .padding(DesignSpacing.xxl)
    }
    .foregroundStyle(Color.obTextPrimary)
    .background(Color.obCardBg)
    .clipShape(RoundedRectangle(cornerRadius: DesignRadius.xxl))
    .overlay {
      RoundedRectangle(cornerRadius: DesignRadius.xxl)
        .strokeBorder(Color.firstRunRule)
        .allowsHitTesting(false)
    }
    .buttonStyle(.plain)
  }

  private var header: some View {
    HStack(spacing: DesignSpacing.md) {
      RainbowLipsIcon(size: 28).accessibilityHidden(true)
      Text(verbatim: "EnviousWispr").font(.firstRunSay)
      Spacer()
      Button(action: hide) {
        HStack(spacing: DesignSpacing.sm) {
          Text("Hide")
          Image(systemName: "xmark").accessibilityHidden(true)
        }
        .font(.firstRunCaption)
        .foregroundStyle(Color.obTextSecondary)
        .frame(height: SetupMetrics.tileSize)
        .contentShape(Rectangle())
      }
    }
    .padding(.horizontal, DesignSpacing.xxl)
    .padding(.vertical, DesignSpacing.lg)
    .background(Color.obSurface)
  }

  private var steps: some View {
    HStack(spacing: DesignSpacing.xs) {
      ForEach(Step.allCases, id: \.self) { item in
        if item != .add {
          Rectangle().fill(Color.firstRunRule).frame(minWidth: 4, maxWidth: .infinity)
            .frame(height: 1).accessibilityHidden(true)
        }
        Button { step = item } label: {
          HStack(spacing: DesignSpacing.xs) {
            ZStack {
              Circle().fill(item == step ? Color.obAccent : Color.firstRunAccentSoft)
              if item.rawValue < step.rawValue {
                Image(systemName: "checkmark").foregroundStyle(Color.firstRunSuccessText)
              } else {
                Text(verbatim: String(item.rawValue + 1))
                  .foregroundStyle(item == step ? Color.firstRunOnAccent : Color.obTextSecondary)
              }
            }
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)
            Text(item.label)
              .foregroundStyle(item == step ? Color.obAccent : Color.obTextSecondary)
              .lineLimit(1).minimumScaleFactor(0.8)
          }
          .font(.firstRunCaption.weight(.semibold))
          .frame(minHeight: 28)
          .contentShape(Rectangle())
        }
        .layoutPriority(1)
        .accessibilityAddTraits(item == step ? .isSelected : [])
      }
    }
  }

  private var reassurance: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      Rectangle().fill(Color.firstRunRule).frame(height: 1).accessibilityHidden(true)
      HStack(alignment: .top, spacing: DesignSpacing.md) {
        Image(systemName: "checkmark.shield")
          .font(.firstRunSay).foregroundStyle(Color.obAccent).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: DesignSpacing.xs) {
          Text("Why we ask").font(.firstRunLabel)
          Text("EnviousWispr uses this access for your shortcut, automatic paste and learning from edits. **We don’t receive your dictations.**")
            .font(.firstRunCaption)
            .lineSpacing(DesignSpacing.xxs)
            .foregroundStyle(Color.obTextSecondary)
        }
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private var navigation: some View {
    HStack {
      if step != .add {
        Button { step = step == .access ? .add : .access } label: {
          Label("Back", systemImage: "chevron.left")
            .foregroundStyle(Color.obAccent).frame(height: SetupMetrics.tileSize)
            .contentShape(Rectangle())
        }
      }
      Spacer()
      if step == .confirm {
        Text("Setup continues after approval.")
          .font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
          .multilineTextAlignment(.trailing)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        Button { step = step == .add ? .access : .confirm } label: {
          HStack {
            Text("Next step")
            Image(systemName: "chevron.right").accessibilityHidden(true)
          }
          .padding(.horizontal, DesignSpacing.xxl)
          .frame(height: SetupMetrics.tileSize)
          .foregroundStyle(Color.white)
          .background(Color.obButtonFill, in: RoundedRectangle(cornerRadius: DesignRadius.md))
          .contentShape(Rectangle())
        }
      }
    }
    .font(.firstRunLabel)
    .frame(minHeight: SetupMetrics.tileSize)
  }
}

/// Only the movie and its time bar redraw. A new step gets a fresh time origin.
private struct GuidePlayer: View {
  let step: SetupAccessibilityGuide.Step
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
  @State private var clock: OnboardingClock

  init(step: SetupAccessibilityGuide.Step) {
    self.step = step
    _clock = State(initialValue: OnboardingClock(length: step.duration, startingAt: Date(), paused: true))
  }

  private func toggle() {
    if clock.isPaused { clock.play(at: Date()) } else { clock.pause(at: Date()) }
  }

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: clock.isPaused)) { context in
      let elapsed = clock.time(at: context.date).truncatingRemainder(dividingBy: step.duration)
      VStack(spacing: DesignSpacing.xs) {
        SetupAccessibilityDemo(step: step, time: elapsed)
          .allowsHitTesting(false).accessibilityHidden(true)
        HStack {
          Button(action: toggle) {
            Image(systemName: clock.isPaused ? "play.fill" : "pause.fill")
              .frame(width: 28, height: 28).contentShape(Rectangle())
          }
          .accessibilityLabel(clock.isPaused ? Text("Play animation") : Text("Pause animation"))
          GeometryReader { bounds in
            Capsule().fill(Color.firstRunRule)
            Capsule().fill(Color.obAccent).frame(width: bounds.size.width * elapsed / step.duration)
          }
          .frame(height: 3)
          .accessibilityHidden(true)
          Button { clock.seek(to: 0, at: Date()) } label: {
            Image(systemName: "arrow.counterclockwise")
              .frame(width: 28, height: 28).contentShape(Rectangle())
          }
          .accessibilityLabel(Text("Replay animation"))
        }
        .foregroundStyle(Color.obTextSecondary)
      }
    }
    .onChange(of: reduceMotion, initial: true) { _, reduced in
      let now = Date()
      clock.seek(to: reduced ? step.still : 0, at: now)
      if reduced { clock.pause(at: now) }
    }
  }
}
