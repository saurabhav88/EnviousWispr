import AppKit
import SwiftUI

// #5613: the Working page's picture. The sound of the file goes into the lips, and short cards of
// text come out. Decoration only: no numbers and none of the customer's words.

struct TranscribeFileWorkingScene: View {
  /// The timeline's parts: once the speakers are known, the bars and cards take their colors.
  let parts: [TranscribeFileTimelineModel.Part]
  /// The cards' lines brighten once the text is being cleaned.
  let isCleaning: Bool
  /// The bars wear the logo's colors: see `hasOneVoice`.
  let hasOneVoice: Bool

  @Environment(\.transcribeFilePageSize) private var size

  private var isSmall: Bool { size.isShort || size.isCompact }
  private var height: CGFloat { isSmall ? 112 : 158 }
  private var lipsSize: CGFloat { isSmall ? 62 : 86 }

  /// Points per second the sound and the cards move.
  private static let speed = 8.5
  private static let barPitch: CGFloat = 8
  private static let barWidth: CGFloat = 4.6

  /// Bar heights of a voice, 0...1, repeated. Not measured from the file.
  private static let wave: [CGFloat] = [
    0.54, 0.13, 0.15, 0.92, 1.0, 0.94, 1.0, 0.79, 0.79, 0.58, 0.76, 0.46, 0.77, 0.6, 0.76, 0.8,
    0.68, 0.69, 0.71, 0.94, 0.47, 0.78, 0.72, 0.32, 0.74, 0.31, 0.51, 0.3, 0.72, 0.7, 0.66, 0.8,
    0.82, 0.67, 0.69, 0.67, 0.81, 0.75, 0.67, 0.82, 0.6, 0.94, 0.62, 0.91, 0.71, 0.64, 0.55,
  ]

  /// The logo's colors in the upper lip's order, with soft steps between neighbors and from the
  /// last back to the first, so the sound reads as one flowing rainbow.
  private static let rainbow: [Color] = {
    let logo = RainbowLipsGeometry.upper.map { NSColor($0.color) }
    let steps = 3
    return logo.indices.flatMap { index in
      let from = logo[index]
      let next = logo[(index + 1) % logo.count]
      return (0..<steps).map { step in
        let part = CGFloat(step) / CGFloat(steps)
        return Color(nsColor: from.blended(withFraction: part, of: next) ?? from)
      }
    }
  }()

  /// The speaker step is over and heard one voice, or could not tell any. Until it is over the
  /// bars stay plain; with two or more voices they take the speakers' colors.
  static func hasOneVoice(
    step: FileImportCoordinator.SpeakerStepState, speakersFound: Int?
  ) -> Bool {
    step == .finished && (speakersFound ?? 0) < 2
  }

  var body: some View {
    let speakers = parts.map(\.colorIndex)
    // The speakers in the order they take turns, one per card.
    let turns = speakers.compactMap { $0 }.reduce(into: [Int]()) { turns, speaker in
      if turns.last != speaker { turns.append(speaker) }
    }
    ZStack {
      TranscribeFileMotion { time in
        Canvas { context, canvas in
          let flow = CGFloat((time ?? 0) * Self.speed)
          drawGlow(context, canvas)
          drawSound(context, canvas, flow: flow, speakers: speakers)
          drawCards(context, canvas, flow: flow, turns: turns)
        }
      }
      WorkingPulseMark(size: lipsSize)
    }
    .frame(height: height)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func drawGlow(_ context: GraphicsContext, _ canvas: CGSize) {
    let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
    let radius = lipsSize * 0.8
    context.fill(
      Path(
        ellipseIn: CGRect(
          x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
      with: .radialGradient(
        Gradient(stops: [
          .init(color: .stAccentSolid.opacity(0.4), location: 0),
          .init(color: .stAccentSolid.opacity(0.12), location: 0.62),
          .init(color: .stAccentSolid.opacity(0), location: 1),
        ]), center: center, startRadius: 0, endRadius: radius))
  }

  /// Bars flow in from the left and shrink into the lips.
  private func drawSound(
    _ context: GraphicsContext, _ canvas: CGSize, flow: CGFloat, speakers: [Int?]
  ) {
    let end = canvas.width / 2 - canvas.height * 0.5
    let pitch = Self.barPitch
    // One lookup for each color: an app color costs more to look up than a bar to draw.
    let plain = context.resolve(.color(.stAccent))
    let inks = Set(speakers.compactMap { $0 }).reduce(into: [Int: GraphicsContext.Shading]()) {
      $0[$1] = context.resolve(.color(.speakerColor(forIndex: $1)))
    }
    let logo = hasOneVoice ? Self.rainbow.map { context.resolve(.color($0)) } : []
    var x = -pitch + Self.wrap(flow, pitch)
    while x < end {
      let bar = Int(((x - flow) / pitch).rounded())
      let along = x / end
      let shrink = Self.unit((along - 0.72) / 0.28)
      let alpha = Self.unit(along * 4) * (1 - shrink * shrink)
      if alpha > 0 {
        let level = Self.wave[Self.wrap(bar, Self.wave.count)]
        let tall = max(4, level * canvas.height * 0.74 * (1 - 0.62 * shrink * shrink))
        let speaker = speakers.isEmpty ? nil : speakers[Self.wrap(bar, speakers.count)]
        var bars = context
        bars.opacity = alpha
        bars.fill(
          Path(
            roundedRect: CGRect(
              x: x, y: (canvas.height - tall) / 2, width: Self.barWidth, height: tall),
            cornerRadius: Self.barWidth / 2),
          with: logo.isEmpty
            ? speaker.flatMap { inks[$0] } ?? plain : logo[Self.wrap(bar, logo.count)])
      }
      x += pitch
    }
  }

  /// Cards of abstract text lines come out on the right and grow.
  private func drawCards(
    _ context: GraphicsContext, _ canvas: CGSize, flow: CGFloat, turns: [Int]
  ) {
    let width = min(120, canvas.width * 0.25)
    let height = min(100, canvas.height * 0.72)
    let step = width + 13
    let start = canvas.width / 2 + canvas.height * 0.46
    var x = start - step + Self.wrap(flow, step)
    while x < canvas.width {
      let card = Int(((x - flow) / step).rounded())
      let grown = 1 - pow(1 - Self.unit((x - start + 30) / (width * 0.8)), 3)
      let alpha =
        Self.unit((x - start + 20) / 40)
        * (1 - Self.unit((x + width - (canvas.width - width * 0.55)) / (width * 0.55)))
      if alpha > 0.01 {
        var layer = context
        layer.opacity = alpha
        layer.translateBy(x: x, y: canvas.height / 2)
        let scale = 0.55 + 0.45 * grown
        layer.scaleBy(x: scale, y: scale)
        layer.translateBy(x: 0, y: -height / 2)
        let speaker = turns.isEmpty ? nil : turns[Self.wrap(-card, turns.count)]
        drawCard(
          layer, size: CGSize(width: width, height: height), index: card,
          color: speaker.map { Color.speakerColor(forIndex: $0) })
      }
      x += step
    }
  }

  private func drawCard(_ context: GraphicsContext, size: CGSize, index: Int, color: Color?) {
    let shape = Path(
      roundedRect: CGRect(origin: .zero, size: size), cornerRadius: DesignRadius.lg)
    context.fill(shape, with: .color(.stSectionBg))
    context.stroke(shape, with: .color(color?.opacity(0.6) ?? .stDivider), lineWidth: 1.2)
    var top: CGFloat = 17
    if let color {
      context.fill(
        Path(ellipseIn: CGRect(x: 12.5, y: 12.5, width: 9, height: 9)), with: .color(color))
      context.fill(line(x: 27, y: 14.5, width: 40), with: .color(color))
      top += 15
    }
    let rows = size.height > 80 ? 4 : 3
    let spacing = min((size.height - 15 - top) / CGFloat(rows - 1), 16)
    let ink: Color = isCleaning ? .stTextBody : .stTextTertiary.opacity(0.5)
    let lengths: [CGFloat] = [0.96, 0.8, 0.9, 0.52]
    for row in 0..<rows {
      let length = lengths[Self.wrap(row + index, lengths.count)] * (row == rows - 1 ? 0.62 : 1)
      context.fill(
        line(x: 13, y: top - 2.5 + CGFloat(row) * spacing, width: (size.width - 26) * length),
        with: .color(ink))
    }
  }

  private func line(x: CGFloat, y: CGFloat, width: CGFloat) -> Path {
    Path(roundedRect: CGRect(x: x, y: y, width: width, height: 5), cornerRadius: 5 / 2)
  }

  private static func unit(_ value: CGFloat) -> CGFloat { min(max(value, 0), 1) }

  private static func wrap(_ value: CGFloat, _ length: CGFloat) -> CGFloat {
    let rest = value.truncatingRemainder(dividingBy: length)
    return rest < 0 ? rest + length : rest
  }

  private static func wrap(_ value: Int, _ count: Int) -> Int {
    ((value % count) + count) % count
  }
}
