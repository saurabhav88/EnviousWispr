import SwiftUI

/// A noninteractive illustration of the three macOS 27.3 sheets. Coordinates are in the
/// preview's 350 x 188 artboard, including the pointer. No system UI is captured or driven.
struct SetupAccessibilityDemo: View {
  let step: SetupAccessibilityGuide.Step
  let time: Double

  var body: some View {
    Color.obSurface
      .aspectRatio(350.0 / 188, contentMode: .fit)
      .overlay {
        GeometryReader { bounds in
          ZStack(alignment: .topLeading) {
            Color(nsColor: .windowBackgroundColor)
            switch step {
            case .add: add
            case .access: access
            case .confirm: confirm
            }
          }
          .frame(width: 350, height: 188)
          .foregroundStyle(Color.primary)
          .font(.firstRunCaption.weight(.medium))
          .scaleEffect(bounds.size.width / 350, anchor: .topLeading)
        }
        .allowsHitTesting(false)
      }
      .clipShape(RoundedRectangle(cornerRadius: DesignRadius.xl))
      .overlay {
        RoundedRectangle(cornerRadius: DesignRadius.xl)
          .strokeBorder(Color.firstRunRule).allowsHitTesting(false)
      }
  }

  private func cursor(_ x: Double, _ y: Double, click: Double) -> some View {
    let progress = min(1, max(0, (time - click) / 0.45))
    return FilmPointer(clickScale: progress, clickOpacity: 1 - progress)
      .scaleEffect(1.45, anchor: .topLeading)
      .offset(x: x, y: y)
  }

  private func ramp(_ from: Double, _ to: Double) -> Double {
    FilmEase.soft(min(1, max(0, (time - from) / (to - from))))
  }

  private static let addX = FilmTrack(
    .soft, (0.15, 162), (0.85, 31), (1.12, 31), (1.85, 127), (2.3, 127),
    (3.62, 219), (4.24, 219), (5.05, 292))
  private static let addY = FilmTrack(
    .soft, (0.15, 118), (0.85, 157), (1.12, 157), (1.85, 112), (2.3, 112),
    (3.62, 92), (4.24, 92), (5.05, 154))

  private var add: some View {
    let menu = ramp(0.85, 1.1)
    let sheet = ramp(2.1, 2.42) * (1 - ramp(6.18, 6.7))
    let click = time < 1.5 ? 0.85 : time < 3 ? 2.1 : time < 4.65 ? 3.86 : 5.32
    return ZStack(alignment: .topLeading) {
      VStack(spacing: 0) {
        RoundedRectangle(cornerRadius: DesignRadius.sm).fill(Color.firstRunRule)
        HStack(spacing: DesignSpacing.md) {
          Image(systemName: "plus").frame(width: 32, height: 32).background(focus)
          Image(systemName: "minus").foregroundStyle(.secondary)
          Spacer()
        }
        .font(.firstRunLabel)
      }
      .frame(width: 320, height: 162)
      .offset(x: 15, y: 11)
      Text("Choose App…").font(.firstRunBody)
        .frame(width: 182, height: 36)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: DesignRadius.md))
        .background(focus)
        .opacity(menu * (1 - ramp(2.1, 2.35)))
        .offset(x: 18, y: 92 + 5 * (1 - menu))
      picker
        .opacity(sheet)
        .offset(x: 10, y: 10 - 8 * (1 - sheet))
      cursor(Self.addX.value(at: time), Self.addY.value(at: time), click: click)
        .opacity(1 - ramp(5.75, 6.1))
    }
  }

  /// Choose App opens a file picker. Demonstrate the Applications folder, the actual
  /// app row and the Add button without relying on any suggested or recent entries.
  private var picker: some View {
    let selected = time >= 3.86
    return VStack(spacing: 0) {
      HStack(spacing: DesignSpacing.md) {
        Image(systemName: "chevron.left")
        Image(systemName: "chevron.right")
        Spacer()
        Image(systemName: "folder.fill").foregroundStyle(Color.blue)
        Text("Applications").font(.firstRunLabel)
        Spacer()
        Image(systemName: "magnifyingglass")
      }
      .padding(.horizontal, DesignSpacing.xl)
      .frame(height: 38)
      Divider()
      HStack(spacing: DesignSpacing.md) {
        Image(systemName: "square.grid.2x2.fill")
          .foregroundStyle(Color.blue)
          .frame(width: 46, height: 32)
          .background(Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
        Divider()
        HStack {
          appIcon(26)
          Text(verbatim: "EnviousWispr").font(.firstRunLabel)
          Spacer()
        }
        .padding(.horizontal, DesignSpacing.md)
        .frame(height: 36)
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(selected ? Color.blue : Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
      }
      .padding(.horizontal, DesignSpacing.md)
      .frame(maxHeight: .infinity)
      Divider()
      HStack {
        Spacer()
        Text("Cancel")
          .frame(width: 90, height: 26)
          .background(Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
        Text("Add")
          .frame(width: 94, height: 26)
          .foregroundStyle(selected ? Color.white : Color.secondary)
          .background(selected ? Color.blue : Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
          .background(focus.opacity(time >= 4.75 ? 1 : 0))
      }
      .padding(.horizontal, DesignSpacing.md)
      .frame(height: 42)
    }
    .frame(width: 330, height: 168)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: DesignRadius.xl))
    .shadow(color: Color.black.opacity(0.16), radius: 4, y: 2)
  }

  private func appIcon(_ size: CGFloat) -> some View {
    RainbowLipsIcon(size: size * 0.8)
      .frame(width: size, height: size)
      .background(Color.black, in: RoundedRectangle(cornerRadius: size / 4))
  }

  private var focus: some View {
    RoundedRectangle(cornerRadius: DesignRadius.sm).strokeBorder(Color.obAccent, lineWidth: 2)
  }

  private var access: some View {
    let zoom = ramp(1.12, 2.04) * (1 - ramp(4.67, 5.28))
    let travel = ramp(1.32, 2.85)
    return ZStack(alignment: .topLeading) {
      VStack(spacing: DesignSpacing.xs) {
        appIcon(52)
        Text(verbatim: "EnviousWispr").font(.firstRunSay)
      }
      .frame(width: 350).offset(y: 14)
      HStack(spacing: DesignSpacing.xs) {
        Text(verbatim: "Override System Protections")
          .font(.firstRunSay)
          .frame(width: 258, height: 42)
          .background(Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.md))
          .background(focus.opacity(zoom))
          .scaleEffect(0.645 + 0.355 * zoom, anchor: .leading)
          .frame(width: 166, height: 28, alignment: .leading)
        Spacer()
        HStack(spacing: DesignSpacing.xs) {
          Text("Cancel")
          Text("Choose Apps")
            .padding(.horizontal, DesignSpacing.sm)
            .frame(height: 26)
            .foregroundStyle(Color.white)
            .background(Color.blue, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
        }
        .opacity(1 - min(1, zoom * 8))
      }
      .font(.firstRunEyebrow)
      .lineLimit(1).minimumScaleFactor(0.75)
      .frame(width: 324)
      .offset(x: 14, y: 122)
      cursor(207 - travel * 48, 97 + travel * 42, click: 3.27)
        .opacity(1 - ramp(3.78, 4.18))
    }
  }

  private static let items: [LocalizedStringKey] = [
    "Your data", "Photos", "Websites", "Mac and apps", "Activity",
  ]

  private var confirm: some View {
    let next = ramp(5.05, 5.67)
    let first = 0.84
    let interval = 0.92
    let index = min(4, max(0, Int(((time - first) / interval).rounded())))
    let click = first + Double(index) * interval
    let completed = min(4, max(0, Int((time - first) / interval)))
    let last = first + Double(completed) * interval
    let row = Double(completed) + ramp(last + 0.13, last + interval - 0.15)
    let y = time < first ? 72 - 45 * ramp(0, first - 0.15) : 27 + 34 * min(4, row)
    return ZStack(alignment: .topLeading) {
      ZStack(alignment: .topLeading) {
        ForEach(0..<5) { i in
          acknowledgement(i, at: first + Double(i) * interval)
            .offset(x: 15, y: CGFloat(11 + i * 34))
        }
        cursor(200 + 101 * ramp(0, first - 0.15), y, click: click)
          .opacity(1 - ramp(4.72, 5.1))
      }
      .offset(y: -22 * next).opacity(1 - next)

      ZStack(alignment: .topLeading) {
        Text("After all five items").font(.firstRunLabel).frame(width: 350).offset(y: 29)
        Text(verbatim: "Allow System & App Protection Override")
          .foregroundStyle(Color(nsColor: .systemRed))
          .frame(width: 302, height: 34)
          .background(Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
          .background(focus)
          .offset(x: 24, y: 82)
        Text("Confirm on your Mac").frame(width: 350)
          .foregroundStyle(Color.firstRunSuccessText)
          .opacity(ramp(7.6, 7.9)).offset(y: 145)
        let move = ramp(5.42, 6.65)
        cursor(303 - 77 * move, 161 - 57 * move, click: 6.89)
          .opacity(1 - ramp(7.23, 7.67))
      }
      .offset(y: 20 * (1 - next)).opacity(next)
    }
  }

  private func acknowledgement(_ index: Int, at click: Double) -> some View {
    let active = time > click - 0.58 && time < click + 0.27
    return HStack {
      Text(Self.items[index])
      Spacer()
      Text(time >= click ? LocalizedStringKey("Undo") : LocalizedStringKey("OK"))
        .frame(width: 80, height: 24)
        .background(Color.firstRunRule, in: RoundedRectangle(cornerRadius: DesignRadius.sm))
        .background(focus.opacity(active ? 1 : 0))
    }
    .padding(.horizontal, DesignSpacing.md)
    .frame(width: 320, height: 29)
    .background(active ? Color.firstRunAccentSoft : Color.firstRunRule,
                in: RoundedRectangle(cornerRadius: DesignRadius.sm))
  }
}
