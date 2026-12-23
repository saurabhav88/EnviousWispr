import SwiftUI

// #5613: the file from start to end as one thin bar under the Working page's scene.

/// What each part of the file has reached, as a pure value: transcribed, then the speaker who
/// talks most in it, then cleaned. Its inputs only go forward within one run, so no part ever
/// steps back.
struct TranscribeFileTimelineModel: Equatable {
  static let partCount = 120

  enum Part: Equatable {
    case quiet
    case transcribed
    case speaker(colorIndex: Int, cleaned: Bool)

    var colorIndex: Int? {
      guard case .speaker(let index, _) = self else { return nil }
      return index
    }
  }

  let parts: [Part]

  static func make(
    transcribingFraction: Double?, transcriptLanded: Bool,
    spans: [FileImportCoordinator.SpeakerSpan]?, cleaningFraction: Double?, fileSeconds: Double,
    reportsProgress: Bool = true
  ) -> TranscribeFileTimelineModel {
    // #5414: a model that reports no progress has nothing to show until its words land.
    let fraction = transcriptLanded ? 1 : (reportsProgress ? transcribingFraction ?? 0 : 0)
    let reached = wholeParts(fraction)
    let cleaned = wholeParts(cleaningFraction ?? 0)
    let speakers = held(loudest(spans ?? [], fileSeconds: fileSeconds))
    return TranscribeFileTimelineModel(
      parts: (0..<partCount).map { index in
        if let speaker = speakers[index] {
          return .speaker(colorIndex: speaker, cleaned: index < cleaned)
        }
        return index < reached ? .transcribed : .quiet
      })
  }

  /// A pause belongs to the turn before it, and a silent start to the first speaker, so a
  /// part with no talk does not show as a stripe between two parts of one turn.
  private static func held(_ speakers: [Int?]) -> [Int?] {
    var last = speakers.compactMap { $0 }.first
    return speakers.map { speaker in
      last = speaker ?? last
      return last
    }
  }

  /// The parts that lie wholly inside `fraction` of the file.
  private static func wholeParts(_ fraction: Double) -> Int {
    Int(min(max(fraction, 0), 1) * Double(partCount) + 1e-9)
  }

  /// For each part, the color of the speaker who talks longest inside it; nil where nobody does.
  private static func loudest(_ spans: [FileImportCoordinator.SpeakerSpan], fileSeconds: Double)
    -> [Int?]
  {
    var talk = [[Int: Double]](repeating: [:], count: partCount)
    let partMs = fileSeconds * 1_000 / Double(partCount)
    if partMs > 0 {
      for span in spans {
        let first = max(0, Int(Double(span.startMs) / partMs))
        let last = min(partCount - 1, Int(Double(span.endMs) / partMs))
        guard first <= last else { continue }
        for index in first...last {
          let overlap =
            min(Double(span.endMs), Double(index + 1) * partMs)
            - max(Double(span.startMs), Double(index) * partMs)
          if overlap > 0 { talk[index][span.colorIndex, default: 0] += overlap }
        }
      }
    }
    return talk.map { times in
      times.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key
    }
  }
}

/// 0:00, the bar, the file's length. The rows and counts say the same to VoiceOver, so it is
/// hidden from it.
struct TranscribeFileTimeline: View {
  let model: TranscribeFileTimelineModel
  let fileSeconds: Double

  var body: some View {
    HStack(spacing: DesignSpacing.xl) {
      time(0)
      Canvas { context, size in
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.stDivider))
        let width = size.width / CGFloat(model.parts.count)
        // Whole-point edges, so translucent neighbours neither overlap nor leave a seam.
        for (index, part) in model.parts.enumerated() where part != .quiet {
          let start = (width * CGFloat(index)).rounded()
          let end = (width * CGFloat(index + 1)).rounded()
          let rect = CGRect(x: start, y: 0, width: end - start, height: size.height)
          context.fill(Path(rect), with: .color(Self.color(part)))
        }
      }
      .frame(height: 10)
      .clipShape(Capsule())
      time(fileSeconds)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func time(_ seconds: Double) -> some View {
    Text(verbatim: MeetingsPresentation.clock(ms: Int(seconds * 1_000)))
      .font(.stHelper)
      .monospacedDigit()
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize()
  }

  private static func color(_ part: TranscribeFileTimelineModel.Part) -> Color {
    switch part {
    case .quiet: return .stDivider
    case .transcribed: return .stAccent
    case .speaker(let index, let cleaned):
      return Color.speakerColor(forIndex: index).opacity(cleaned ? 1 : 0.45)
    }
  }
}
