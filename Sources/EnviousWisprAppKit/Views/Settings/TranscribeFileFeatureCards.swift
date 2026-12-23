import AppKit
import SwiftUI

// "What you get back" on Transcribe a File: three cards whose pictures move (#5613), and the
// floating file sheets of the drop panel. Every picture is drawn from a pure function of time;
// nil is the finished still picture, which Reduce Motion shows.

// MARK: - Timing

/// The approved page's keyframes: stops in percent of a loop, eased from one to the next.
enum TranscribeFileKeyframes {
  typealias Stop = (at: Double, value: Double)

  /// Where `time` falls in a loop of `period` seconds, in percent.
  static func percent(_ time: TimeInterval, period: Double) -> Double {
    time.truncatingRemainder(dividingBy: period) / period * 100
  }

  static func value(_ percent: Double, _ stops: [Stop]) -> Double {
    guard let first = stops.first, let last = stops.last else { return 0 }
    if percent <= first.at { return first.value }
    for (from, to) in zip(stops, stops.dropFirst()) where percent <= to.at {
      guard to.at > from.at else { return to.value }
      return from.value + (to.value - from.value) * ease((percent - from.at) / (to.at - from.at))
    }
    return last.value
  }

  /// There and back again, for a drift with no visible loop: 0...1, `half` seconds each way.
  static func swing(_ time: TimeInterval, half: Double) -> Double {
    (1 - cos(time / half * .pi)) / 2
  }

  private static func ease(_ fraction: Double) -> Double {
    fraction * fraction * (3 - 2 * fraction)
  }
}

/// Card 1 at one moment: the filler words are crossed out, the wand tips, light runs along the
/// arrow and the clean words appear.
struct TranscribeFilePolishMoment {
  static let period = 8.0

  var fillerOpacity = 0.46
  var fillerDrop = 0.0
  var firstStrike = 1.0
  var secondStrike = 1.0
  var wandDegrees = 0.0
  var arrow = 1.0
  var arrowOpacity = 1.0
  var arrowHead = 1.0
  /// How far the arrowhead still is from its place: it slides in as it appears.
  var arrowHeadShift = 0.0
  var lightPosition = 0.0
  var lightOpacity = 0.0
  /// The two lines of the clean sentence, which appear one after the other.
  var cleanOpacity = [1.0, 1.0]
  var cleanBlur = [0.0, 0.0]
  var glow = 1.0
  var halo = 0.45

  init(time: TimeInterval?) {
    guard let time else { return }
    let p = TranscribeFileKeyframes.percent(time, period: Self.period)
    func at(_ stops: [TranscribeFileKeyframes.Stop]) -> Double {
      TranscribeFileKeyframes.value(p, stops)
    }
    fillerOpacity = at([(0, 0), (7, 0.95), (20, 0.95), (36, 0.46), (92, 0.46), (100, 0)])
    fillerDrop = at([(0, 4), (7, 0), (92, 0), (100, 4)])
    firstStrike = at([(16, 0), (27, 1), (99, 1), (100, 0)])
    secondStrike = at([(22, 0), (34, 1), (99, 1), (100, 0)])
    wandDegrees = at([(22, 0), (31, -13), (42, 9), (54, 0)])
    arrow = at([(30, 0), (47, 1), (99, 1), (100, 0)])
    arrowOpacity = at([(0, 0), (30, 1), (92, 1), (99, 0)])
    arrowHead = at([(42, 0), (50, 1), (92, 1), (99, 0)])
    // Back to its start only once the head cannot be seen.
    arrowHeadShift = at([(42, 1), (50, 0), (99, 0), (100, 1)])
    lightPosition = at([(38, 0), (60, 1), (100, 0)])
    lightOpacity = at([(38, 0), (41, 0.9), (56, 0.9), (60, 0)])
    let starts = [46.0, 53.0]
    cleanOpacity = starts.map { at([($0, 0.1), ($0 + 15, 1), (92, 1), (100, 0.1)]) }
    cleanBlur = starts.map { at([($0, 5), ($0 + 15, 0), (92, 0), (100, 5)]) }
    glow = at([(46, 0.15), (66, 1), (84, 0.6), (100, 0.15)])
    halo = at([(22, 0.45), (38, 1), (60, 0.45)])
  }
}

/// Card 2 at one moment: the recording plays left to right, the sound of whoever speaks lights
/// up, then that person's label.
struct TranscribeFileSpeakersMoment {
  static let period = 9.0
  /// Who speaks, as parts of the recording: start, end and speaker (0 or 1).
  static let turns: [(start: Double, end: Double, speaker: Int)] = [
    (0, 0.345, 0), (0.355, 0.655, 1), (0.665, 1, 0),
  ]
  static let barsPerWave = 39
  /// The recording plays between these percents of the loop.
  private static let playStart = 4.0
  private static let playEnd = 90.0

  struct Bar {
    var opacity = 1.0
    var scale = 1.0
  }

  /// One per place on a wave that somebody speaks at, by place.
  var bars: [Int: Bar] = [:]
  /// How lit each speaker's name beside their wave is.
  var names = [0.0, 0.0]
  /// How lit each of the three turn labels is.
  var turnLabels = [1.0, 1.0, 1.0]
  var playhead = 0.0
  var playheadOpacity = 0.0

  static func turn(at place: Int) -> (start: Double, end: Double, speaker: Int)? {
    let u = Double(place) / Double(barsPerWave - 1)
    return turns.first { $0.start <= u && u <= $0.end }
  }

  private static func playPercent(_ u: Double) -> Double {
    playStart + (playEnd - playStart) * u
  }

  init(time: TimeInterval?) {
    for place in 0..<Self.barsPerWave where Self.turn(at: place) != nil {
      bars[place] = Bar()
    }
    guard let time else { return }
    let p = TranscribeFileKeyframes.percent(time, period: Self.period)
    func at(_ stops: [TranscribeFileKeyframes.Stop]) -> Double {
      TranscribeFileKeyframes.value(p, stops)
    }
    for place in bars.keys {
      let start = Self.playPercent(Double(place) / Double(Self.barsPerWave - 1)) - 1.5
      let settled = min(start + 10, 99)
      let hold = max(94, settled)
      bars[place] = Bar(
        opacity: at([(max(start, 0), 0.42), (start + 2.5, 1), (hold, 1), (100, 0.42)]),
        scale: at([
          (max(start, 0), 0.6), (start + 2.5, 1.14), (start + 6, 0.88), (settled, 1), (hold, 1),
          (100, 0.6),
        ]))
    }
    let marks = Self.turns.map { (Self.playPercent($0.start), Self.playPercent($0.end)) }
    let (a0, b0) = marks[0]
    let (a1, b1) = marks[1]
    let (a2, b2) = marks[2]
    names = [
      at([
        (0, 0), (a0 + 3, 1), (b0, 1), (b0 + 5, 0), (a2 - 1, 0), (a2 + 4, 1), (b2, 1), (b2 + 6, 0),
      ]),
      at([(a1 - 1, 0), (a1 + 4, 1), (b1, 1), (b1 + 5, 0)]),
    ]
    turnLabels = marks.map { at([($0.0 + 2, 0), ($0.0 + 11, 1), (94, 1), (100, 0)]) }
    // The head moves at an even speed, unlike the eased stops.
    let played = (p - Self.playStart) / (Self.playEnd - Self.playStart)
    playhead = played >= 0 && played <= 1 ? played : 0
    playheadOpacity = at([
      (Self.playStart, 0), (Self.playStart + 4, 1), (Self.playEnd - 4, 1), (Self.playEnd, 0),
    ])
  }
}

/// Card 3 at one moment: subtitles come on in time, and each one goes into the file.
struct TranscribeFileSubtitleMoment {
  static let period = 10.0

  /// A subtitle leaving the video for the file.
  struct Flight {
    var opacity = 0.0
    var x = 0.0
    var y = 0.0
    var scaleX = 1.0
    var scaleY = 1.0
  }

  var played = 0.4
  var playedOpacity = 1.0
  var captions = [1.0, 0.0]
  /// Each subtitle builds in two groups of words.
  var words = [[1.0, 1.0], [1.0, 1.0]]
  var flights = [Flight(), Flight()]
  var fileFlash = 0.0
  var arrowLift = 0.0
  var glow = 0.6

  init(time: TimeInterval?) {
    guard let time else { return }
    let p = TranscribeFileKeyframes.percent(time, period: Self.period)
    func at(_ stops: [TranscribeFileKeyframes.Stop]) -> Double {
      TranscribeFileKeyframes.value(p, stops)
    }
    // An even speed, like a real progress line. It stays full while it fades, and is back at
    // the start only once it cannot be seen.
    played = min(p / 96, 1)
    playedOpacity = at([(0, 0), (1, 1), (96, 1), (100, 0)])
    for (index, start) in [3.0, 52.0].enumerated() {
      let out = start + 37
      captions[index] = at([(start, 0), (start + 1, 1), (out, 1), (out + 4, 0)])
      // They empty again only once the subtitle cannot be seen.
      words[index] = [(start, start + 6), (start + 7, start + 14)].map { from, full in
        at([(from, 0), (full, 1), (out + 4, 1), (out + 5, 0)])
      }
      flights[index] = Flight(
        opacity: at([(out - 6, 0), (out - 1, 0.34), (out + 6, 0.42), (out + 9, 0)]),
        x: at([(out - 1, 0), (out + 6, 70), (out + 9, 105), (100, 0)]),
        y: at([(out - 1, 0), (out + 6, -12), (out + 9, -10), (100, 0)]),
        scaleX: at([(out - 1, 1), (out + 6, 0.55), (out + 9, 0.3), (100, 1)]),
        scaleY: at([(out - 1, 1), (out + 6, 0.62), (out + 9, 0.4), (100, 1)]))
    }
    fileFlash = at([(43, 0), (48, 0.34), (58, 0), (92, 0), (97, 0.34), (100, 0)])
    arrowLift = at([(43, 0), (47, -3.5), (53, 0), (92, 0), (96, -3.5), (100, 0)])
    glow = at([(43, 0.6), (49, 1), (60, 0.6), (92, 0.6), (97, 1), (100, 0.6)])
  }
}

// MARK: - Inks

/// What is drawn on top of a purple or blue fill: white in light (the card color), the near
/// white of text in dark.
private enum TranscribeFileCardInk {
  static func onFill(dark: Bool) -> Color { dark ? .stTextPrimary : .stSectionBg }
}

// MARK: - The cards

/// The three things a file comes back with, in the order shown.
enum TranscribeFileFeature: CaseIterable {
  case polish, speakers, subtitles

  var title: String {
    switch self {
    case .polish:
      String(
        localized: "AI-Polished Text",
        comment: "Transcribe a File, Choose a file step: title of a feature card.")
    case .speakers:
      String(
        localized: "Speaker Labels",
        comment: "Transcribe a File, Choose a file step: title of a feature card.")
    case .subtitles:
      String(
        localized: "Export SRT",
        comment:
          "Transcribe a File, Choose a file step: title of a feature card. SRT is a subtitle file type."
      )
    }
  }

  var sentence: String {
    switch self {
    case .polish:
      String(
        localized: "Filler words are removed, leaving clean, ready text.",
        comment: "Transcribe a File, Choose a file step: what the AI polish feature card does.")
    case .speakers:
      String(
        localized: "The text shows who is speaking at each moment.",
        comment: "Transcribe a File, Choose a file step: what the speaker labels feature card does.")
    case .subtitles:
      String(
        localized: "Save timed subtitles for your video as an SRT file.",
        comment:
          "Transcribe a File, Choose a file step: what the subtitle feature card does. SRT is a subtitle file type."
      )
    }
  }

  /// What VoiceOver reads for the card.
  var spoken: String { "\(title). \(sentence)" }
}

/// The heading and the three cards: big and moving side by side, or small and still in rows
/// when the width does not hold three big ones.
struct TranscribeFileFeatureCards: View {
  /// The room across the page, which decides the form.
  let width: CGFloat
  /// The page's height, which decides how tall the small cards are.
  let pageHeight: CGFloat

  private static let minimumCardWidth: CGFloat = 240

  static func showsBigCards(width: CGFloat) -> Bool {
    let count = CGFloat(TranscribeFileFeature.allCases.count)
    return width >= count * minimumCardWidth + (count - 1) * DesignSpacing.xxl
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      Text(
        String(
          localized: "What you get back",
          comment: "Transcribe a File, Choose a file step: heading over three feature cards.")
      )
      .font(.stCardTitle)
      .foregroundStyle(Color.stTextSecondary)
      .accessibilityAddTraits(.isHeader)
      if Self.showsBigCards(width: width) {
        HStack(spacing: DesignSpacing.xxl) {
          ForEach(TranscribeFileFeature.allCases, id: \.self) { card($0) }
        }
      } else {
        TranscribeFileSmallCards(pageHeight: pageHeight)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  @ViewBuilder
  private func card(_ feature: TranscribeFileFeature) -> some View {
    switch feature {
    case .polish:
      TranscribeFileFeatureCard(feature: feature) { TranscribeFilePolishPicture(time: $0) }
    case .speakers:
      TranscribeFileFeatureCard(feature: feature) { TranscribeFileSpeakersPicture(time: $0) }
    case .subtitles:
      TranscribeFileFeatureCard(feature: feature) { TranscribeFileSubtitlePicture(time: $0) }
    }
  }
}

/// A picture, a divider and a title; one VoiceOver element.
private struct TranscribeFileFeatureCard<Picture: View>: View {
  let feature: TranscribeFileFeature
  /// The picture at a time, nil for the still one.
  @ViewBuilder let picture: (TimeInterval?) -> Picture

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // The still picture gives the card its size and the moving one lies over it. Moving in the
      // layout itself, every frame measured the whole page again: one core of an M1, all the time.
      picture(nil)
        .hidden()
        .overlay { TranscribeFileMotion(restsInBackground: true) { picture($0) } }
        .padding(DesignSpacing.xl)
        .frame(maxWidth: .infinity, minHeight: 184, maxHeight: .infinity)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      Divider()
      Text(verbatim: feature.title)
        .font(.stCardTitle)
        .foregroundStyle(Color.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, DesignSpacing.xxl)
        .padding(.vertical, SettingsLayout.rowPaddingV)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .transcribeFileCardSurface()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(verbatim: feature.spoken))
  }
}

extension View {
  /// The ground, border and corners of a feature card, big or small.
  func transcribeFileCardSurface() -> some View {
    background(.sunlitCard(.stSectionBg))
      .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
      .overlay(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).strokeBorder(Color.stDivider)
      )
  }
}

/// The soft purple light behind a picture: a gradient that fades to nothing at its edge.
private struct TranscribeFileGlow: View {
  let strength: Double

  var body: some View {
    EllipticalGradient(
      colors: [
        Color.stAccent.opacity(strength), Color.stAccent.opacity(strength * 0.35),
        Color.stAccent.opacity(0),
      ])
  }
}

// MARK: - Card 1, the polished words

private struct TranscribeFilePolishPicture: View {
  let time: TimeInterval?

  var body: some View {
    let moment = TranscribeFilePolishMoment(time: time)
    // No sample line ever wraps, so each strike stays through its own words. A narrow card or
    // a longer language takes a smaller row, and then one part under the other.
    ViewThatFits(in: .horizontal) {
      row(moment, .stPageTitleShort, wand: CGSize(width: 82, height: 92))
      row(moment, .stRowTitle, wand: CGSize(width: 60, height: 68))
      row(moment, .stHelper, wand: CGSize(width: 44, height: 50))
      VStack(spacing: DesignSpacing.xs) {
        parts(moment, .stRowTitle, wand: CGSize(width: 44, height: 50))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func row(_ moment: TranscribeFilePolishMoment, _ font: Font, wand: CGSize) -> some View {
    HStack(spacing: DesignSpacing.xs) { parts(moment, font, wand: wand) }
  }

  /// The filler words, the wand and the clean words.
  @ViewBuilder
  private func parts(_ moment: TranscribeFilePolishMoment, _ font: Font, wand: CGSize)
    -> some View
  {
    VStack(spacing: DesignSpacing.xs) {
      struck(
        String(
          localized: "um... like,",
          comment:
            "Transcribe a File, feature card sample: the first filler words of a sentence that gets crossed out."
        ), moment.firstStrike)
      struck(
        String(
          localized: "you know...",
          comment:
            "Transcribe a File, feature card sample: more filler words that get crossed out."),
        moment.secondStrike)
    }
    .font(font)
    .fontWeight(.regular)
    .foregroundStyle(Color.stTextPrimary)
    .opacity(moment.fillerOpacity)
    .offset(y: moment.fillerDrop)
    .frame(maxWidth: .infinity)
    TranscribeFileWand(moment: moment, time: time)
      .frame(width: wand.width, height: wand.height)
    VStack(spacing: DesignSpacing.xs) {
      clean(
        String(
          localized: "Clean,",
          comment:
            "Transcribe a File, feature card sample: first line of the sentence after AI polish, which reads 'Clean, ready text.'"
        ), moment, line: 0)
      clean(
        String(
          localized: "ready text.",
          comment:
            "Transcribe a File, feature card sample: second line of the sentence after AI polish, which reads 'Clean, ready text.'"
        ), moment, line: 1)
    }
    .font(font)
    .fontWeight(.semibold)
    .foregroundStyle(Color.stTextPrimary)
    .frame(maxWidth: .infinity)
    .background(TranscribeFileGlow(strength: 0.24 * moment.glow).padding(-DesignSpacing.xl))
  }

  private func struck(_ words: String, _ drawn: Double) -> some View {
    Text(verbatim: words)
      .fixedSize()
      .overlay(alignment: .leading) {
        GeometryReader { text in
          Rectangle()
            .frame(width: text.size.width * drawn, height: 1.5)
            .frame(maxHeight: .infinity, alignment: .center)
        }
      }
  }

  private func clean(_ words: String, _ moment: TranscribeFilePolishMoment, line: Int)
    -> some View
  {
    Text(verbatim: words)
      .fixedSize()
      .opacity(moment.cleanOpacity[line])
      .blur(radius: moment.cleanBlur[line])
  }
}

/// The wand, its stars and the arrow, drawn on the approved picture's own coordinates.
struct TranscribeFileWand: View {
  let moment: TranscribeFilePolishMoment
  let time: TimeInterval?
  @Environment(\.colorScheme) private var colorScheme

  private static let drawing = CGRect(x: 135, y: 36, width: 78, height: 84)

  var body: some View {
    let ink = TranscribeFileCardInk.onFill(dark: colorScheme == .dark)
    return Canvas { context, size in
      let scale = min(size.width / Self.drawing.width, size.height / Self.drawing.height)
      context.translateBy(
        x: (size.width - Self.drawing.width * scale) / 2,
        y: (size.height - Self.drawing.height * scale) / 2)
      context.scaleBy(x: scale, y: scale)
      context.translateBy(x: -Self.drawing.minX, y: -Self.drawing.minY)
      let accent = GraphicsContext.Shading.color(.stAccent)

      context.fill(
        Path(ellipseIn: CGRect(x: 144, y: 44, width: 60, height: 60)),
        with: .radialGradient(
          Gradient(colors: [Color.stAccent.opacity(0.36 * moment.halo), Color.stAccent.opacity(0)]),
          center: CGPoint(x: 174, y: 74), startRadius: 0, endRadius: 30))

      var wand = context
      // It tips about its lower end, where a hand would hold it.
      wand.translateBy(x: 164, y: 79)
      wand.rotate(by: .degrees(moment.wandDegrees))
      wand.translateBy(x: 11, y: -11)
      wand.rotate(by: .degrees(45))
      let rod = Path(
        roundedRect: CGRect(x: -3.4, y: -16, width: 6.8, height: 32),
        cornerSize: CGSize(width: 2.2, height: 2.2))
      wand.fill(rod, with: .color(.stSectionBg))
      wand.stroke(rod, with: accent, lineWidth: 1.9)
      wand.stroke(
        Path {
          $0.move(to: CGPoint(x: -3.4, y: -8.5))
          $0.addLine(to: CGPoint(x: 3.4, y: -8.5))
        },
        with: accent, lineWidth: 1.9)

      for (x, y, reach, delay) in [
        (159.0, 58.0, 5.0, 0.0), (169, 49.5, 3.6, 1.3), (191, 79, 5.6, 2.6),
      ] {
        let pulse = time.map { TranscribeFileKeyframes.swing($0 + delay, half: 1.95) } ?? 0.5
        let s = reach * (0.72 + 0.36 * pulse)
        let inner = s * 0.16
        var star = Path()
        star.move(to: CGPoint(x: x, y: y - s))
        star.addQuadCurve(to: CGPoint(x: x + s, y: y), control: CGPoint(x: x + inner, y: y - inner))
        star.addQuadCurve(to: CGPoint(x: x, y: y + s), control: CGPoint(x: x + inner, y: y + inner))
        star.addQuadCurve(to: CGPoint(x: x - s, y: y), control: CGPoint(x: x - inner, y: y + inner))
        star.addQuadCurve(to: CGPoint(x: x, y: y - s), control: CGPoint(x: x - inner, y: y - inner))
        context.fill(star, with: .color(.stAccent.opacity(0.55 + 0.45 * pulse)))
      }

      let arc = Path {
        $0.move(to: CGPoint(x: 143, y: 111))
        $0.addCurve(
          to: CGPoint(x: 204, y: 107), control1: CGPoint(x: 157, y: 95),
          control2: CGPoint(x: 183, y: 93))
      }
      let round = StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
      var line = context
      line.opacity = moment.arrowOpacity
      line.stroke(
        arc.trimmedPath(from: 0, to: moment.arrow),
        with: .linearGradient(
          Gradient(colors: [Color.stAccent.opacity(0), Color.stAccent]),
          startPoint: CGPoint(x: 141, y: 0), endPoint: CGPoint(x: 195, y: 0)),
        style: round)
      var head = context
      head.opacity = moment.arrowHead
      head.translateBy(x: -4 * moment.arrowHeadShift, y: -2 * moment.arrowHeadShift)
      head.stroke(
        Path {
          $0.move(to: CGPoint(x: 196.5, y: 94.5))
          $0.addLine(to: CGPoint(x: 205.5, y: 108))
          $0.addLine(to: CGPoint(x: 189.5, y: 111.5))
        }, with: accent, style: round)
      if moment.lightOpacity > 0 {
        var light = context
        light.opacity = moment.lightOpacity
        light.stroke(
          arc.trimmedPath(
            from: max(0, moment.lightPosition * 1.16 - 0.16),
            to: min(1, moment.lightPosition * 1.16)),
          with: .color(ink), style: round)
      }
    }
  }
}

// MARK: - Card 2, who speaks

struct TranscribeFileSpeakersPicture: View {
  let time: TimeInterval?

  var body: some View {
    let moment = TranscribeFileSpeakersMoment(time: time)
    VStack(spacing: DesignSpacing.xl) {
      ForEach(0..<2, id: \.self) { speaker in
        HStack(spacing: DesignSpacing.md) {
          TranscribeFileSpeakerName(
            number: speaker + 1, color: Self.color(speaker), fill: Self.fill(speaker),
            lit: moment.names[speaker]
          )
          .frame(minWidth: 82)
          .fixedSize()
          wave(speaker, moment)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
        }
      }
      // Side by side while every label fits on one line, else one under the other: a narrow
      // card must not break a longer language's word for "Speaker" in the middle.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.sm) { turnLabels(moment) }
        VStack(spacing: DesignSpacing.xs) { turnLabels(moment) }
      }
      .padding(.top, DesignSpacing.md)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func turnLabels(_ moment: TranscribeFileSpeakersMoment) -> some View {
    ForEach(0..<TranscribeFileSpeakersMoment.turns.count, id: \.self) { index in
      let speaker = TranscribeFileSpeakersMoment.turns[index].speaker
      TranscribeFileSpeakerTurn(
        number: speaker + 1, color: Self.color(speaker), fill: Self.fill(speaker),
        lit: moment.turnLabels[index])
    }
  }

  private static func color(_ speaker: Int) -> Color {
    speaker == 0 ? .stAccent : .stSpeaker1
  }

  /// A filled label carries white text, so the first speaker takes the solid purple.
  private static func fill(_ speaker: Int) -> Color {
    speaker == 0 ? .stAccentSolid : .stSpeaker1
  }

  func wave(_ speaker: Int, _ moment: TranscribeFileSpeakersMoment) -> some View {
    Canvas { context, size in
      // One lookup for the whole wave: an app color costs more to look up than a bar to draw.
      let ink = context.resolve(.color(Self.color(speaker)))
      var dots = context
      dots.opacity = 0.55
      let inset: CGFloat = 2
      let span = size.width - 2 * inset
      let middle = size.height / 2
      var head = context
      head.opacity = moment.playheadOpacity
      head.fill(
        Path(CGRect(x: inset + span * moment.playhead, y: 0, width: 1.5, height: size.height)),
        with: .color(.stTextSecondary.opacity(0.35)))
      for place in 0..<TranscribeFileSpeakersMoment.barsPerWave {
        let u = Double(place) / Double(TranscribeFileSpeakersMoment.barsPerWave - 1)
        let x = inset + span * u
        guard let turn = TranscribeFileSpeakersMoment.turn(at: place), turn.speaker == speaker,
          let bar = moment.bars[place]
        else {
          dots.fill(
            Path(ellipseIn: CGRect(x: x - 1.1, y: middle - 1.1, width: 2.2, height: 2.2)),
            with: ink)
          continue
        }
        let part = (u - turn.start) / (turn.end - turn.start)
        let swell = pow(max(0, sin(.pi * part)), 1.05)
        let full =
          3 + 33 * swell * (0.3 + 0.7 * abs(sin(Double(place) * 2.1 + Double(speaker) * 1.9 + 0.4)))
        let height = full * bar.scale
        var lit = context
        lit.opacity = bar.opacity
        lit.fill(
          Path(
            roundedRect: CGRect(x: x - 1.15, y: middle - height / 2, width: 2.3, height: height),
            cornerSize: CGSize(width: 1.15, height: 1.15)),
          with: ink)
      }
    }
  }
}

/// A speaker's name beside their wave: filled in their color, fuller while they speak.
private struct TranscribeFileSpeakerName: View {
  let number: Int
  let color: Color
  let fill: Color
  let lit: Double
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let dark = colorScheme == .dark
    Text(verbatim: TranscribeFileSpeakerTurn.name(number))
      .font(.stRowLabel)
      .foregroundStyle(TranscribeFileCardInk.onFill(dark: dark))
      .padding(.horizontal, DesignSpacing.md)
      .padding(.vertical, DesignSpacing.xs)
      .frame(maxWidth: .infinity)
      .background {
        ZStack {
          Capsule(style: .circular).fill(fill.opacity(dark ? 0.28 : 0.86))
          Capsule(style: .circular).fill(fill.opacity((dark ? 0.55 : 1) * lit))
        }
      }
      // Circular: the continuous curve's border leaves a small tick at each end.
      .overlay(Capsule(style: .circular).strokeBorder(color, lineWidth: 1.2))
  }
}

/// One turn's label under the waves: faint until the recording reaches it.
private struct TranscribeFileSpeakerTurn: View {
  let number: Int
  let color: Color
  let fill: Color
  let lit: Double
  @Environment(\.colorScheme) private var colorScheme

  static func name(_ number: Int) -> String {
    // The number goes in as text, so this is the same catalog entry History uses for a voice.
    String(
      localized: "Speaker \(String(number))",
      comment: "Transcribe a File, feature card sample: a speaker's label.")
  }

  var body: some View {
    let dark = colorScheme == .dark
    let shape = RoundedRectangle(cornerRadius: DesignRadius.xs)
    ZStack {
      words(.stTextSecondary)
        .background(shape.fill(color.opacity(0.1)))
        .overlay(shape.strokeBorder(color.opacity(0.5)))
      words(TranscribeFileCardInk.onFill(dark: dark))
        .background(shape.fill(fill.opacity(dark ? 0.4 : 1)))
        .overlay(shape.strokeBorder(color))
        .opacity(lit)
    }
  }

  private func words(_ ink: Color) -> some View {
    Text(verbatim: Self.name(number))
      .font(.stHelper)
      .foregroundStyle(ink)
      .fixedSize()
      .padding(.horizontal, DesignSpacing.xxs)
      .padding(.vertical, DesignSpacing.xs)
      .frame(maxWidth: .infinity)
  }
}

// MARK: - Card 3, the subtitle file

/// The two pictures of card 3, made for this app with an image tool: the person is not real.
@MainActor
private enum TranscribeFileCardArt {
  static let person = load("transcribe-card-person")
  static let room = load("transcribe-card-room")

  private static func load(_ name: String) -> NSImage? {
    Bundle.module.url(forResource: name, withExtension: "webp").flatMap { NSImage(contentsOf: $0) }
  }
}

struct TranscribeFileSubtitlePicture: View {
  let time: TimeInterval?
  var showsCaptions = true
  /// False draws the subtitle file alone.
  var showsVideo = true

  /// The part of the approved drawing this picture shows, and the video inside it.
  private var drawing: CGRect {
    showsVideo
      ? CGRect(x: 45, y: 22, width: 255, height: 150)
      : CGRect(x: 218, y: 70, width: 75, height: 97)
  }
  private static let video = CGRect(x: 54, y: 31, width: 192, height: 120)

  var body: some View {
    let moment = TranscribeFileSubtitleMoment(time: time)
    GeometryReader { area in
      let scale = min(
        area.size.width / drawing.width, area.size.height / drawing.height)
      ZStack(alignment: .topLeading) {
        if showsVideo {
          TranscribeFileGlow(strength: 0.45 * moment.glow)
            .frame(width: 144 * scale, height: 116 * scale)
            .offset(x: 139 * scale, y: 52 * scale)
          videoFrame(moment, scale)
            .offset(
              x: (Self.video.minX - drawing.minX) * scale,
              y: (Self.video.minY - drawing.minY) * scale)
        }
        fileAndFlights(moment, scale)
      }
      .frame(
        width: drawing.width * scale, height: drawing.height * scale,
        alignment: .topLeading
      )
      .frame(width: area.size.width, height: area.size.height)
    }
    // A video is dark in either appearance, so its words and the file on it keep dark colors.
    .environment(\.colorScheme, .dark)
  }

  private func videoFrame(_ moment: TranscribeFileSubtitleMoment, _ scale: CGFloat) -> some View {
    let width = Self.video.width * scale
    let height = Self.video.height * scale
    let drift = time.map { TranscribeFileKeyframes.swing($0, half: 12) } ?? 0.5
    let shape = RoundedRectangle(cornerRadius: DesignRadius.md)
    return ZStack {
      Color.stWindowBg
      picture(TranscribeFileCardArt.room, scale)
        .scaleEffect(1.03 + 0.04 * drift)
        .offset(x: (-2 + 4.5 * drift) * scale)
      // The person sits left of center, clear of the file.
      picture(TranscribeFileCardArt.person, scale)
        .scaleEffect(1.02 + 0.025 * drift, anchor: .bottomTrailing)
        .offset(x: (-13 + 2.5 - 5.5 * drift) * scale)
      LinearGradient(
        colors: [Color.stWindowBg.opacity(0), Color.stWindowBg.opacity(0.6)],
        startPoint: .center, endPoint: .bottom)
    }
    .frame(width: width, height: height)
    // The progress line, before the clip so that it follows the video's rounded corners.
    .overlay(alignment: .bottomLeading) {
      Rectangle().fill(Color.stTextPrimary.opacity(0.22)).frame(height: 2.5)
    }
    .overlay(alignment: .bottomLeading) {
      Rectangle().fill(Color.stAccent)
        .frame(width: width * moment.played, height: 2.5)
        .opacity(moment.playedOpacity)
    }
    .clipShape(shape)
    .overlay(alignment: .bottomLeading) {
      if showsCaptions {
        captions(moment)
          .frame(maxWidth: width * 0.8, alignment: .leading)
          .padding(.leading, 6 * scale)
          .padding(.bottom, 8 * scale)
      }
    }
    .overlay(shape.strokeBorder(Color.stTextPrimary.opacity(0.2)))
  }

  @ViewBuilder
  private func picture(_ image: NSImage?, _ scale: CGFloat) -> some View {
    if let image {
      Image(nsImage: image).resizable().interpolation(.high)
        .aspectRatio(contentMode: .fill)
        .frame(width: 204 * scale, height: 136 * scale)
    }
  }

  private func captions(_ moment: TranscribeFileSubtitleMoment) -> some View {
    // Both subtitles sit in one place and take turns. The first one's "[CC]" stays for both.
    ZStack(alignment: .topLeading) {
      subtitle(
        String(
          localized: "Timestamped",
          comment:
            "Transcribe a File, feature card sample: first part of the video subtitle 'Timestamped subtitles'."
        ),
        String(
          localized: "subtitles",
          comment:
            "Transcribe a File, feature card sample: second part of the video subtitle 'Timestamped subtitles'."
        ), moment.words[0], shown: moment.captions[0], mark: .stAccent)
      subtitle(
        String(
          localized: "Matched",
          comment:
            "Transcribe a File, feature card sample: first part of the video subtitle 'Matched to your video'."
        ),
        String(
          localized: "to your video",
          comment:
            "Transcribe a File, feature card sample: second part of the video subtitle 'Matched to your video'."
        ), moment.words[1], shown: moment.captions[1], mark: .clear)
    }
    .fixedSize(horizontal: false, vertical: true)
    .font(.stHelper)
    .padding(.horizontal, DesignSpacing.sm)
    .padding(.vertical, DesignSpacing.xxs)
    .background(Color.stWindowBg.opacity(0.74), in: RoundedRectangle(cornerRadius: DesignRadius.xs))
  }

  /// One subtitle after "[CC]", wrapping as one sentence while each group of words comes on by
  /// itself. "[CC]" is part of the text so a narrow video does not break a long word.
  private func subtitle(
    _ first: String, _ second: String, _ words: [Double], shown: Double, mark: Color
  ) -> Text {
    var badge = AttributedString("[CC] ")
    badge.foregroundColor = mark
    var start = AttributedString(first)
    start.foregroundColor = Color.stTextPrimary.opacity(shown * words[0])
    var rest = AttributedString(" " + second)
    rest.foregroundColor = Color.stTextPrimary.opacity(shown * words[1])
    return Text(badge + start + rest)
  }

  private func fileAndFlights(_ moment: TranscribeFileSubtitleMoment, _ scale: CGFloat)
    -> some View
  {
    let bob = time.map { -1.8 + 3.8 * TranscribeFileKeyframes.swing($0, half: 3.4) } ?? 0
    return Canvas { context, _ in
      context.scaleBy(x: scale, y: scale)
      context.translateBy(x: -drawing.minX, y: -drawing.minY)
      for flight in moment.flights where flight.opacity > 0 {
        let rect = CGRect(
          x: 146 + flight.x - 58 * flight.scaleX, y: 133 + flight.y - 8 * flight.scaleY,
          width: 116 * flight.scaleX, height: 16 * flight.scaleY)
        context.fill(
          Path(roundedRect: rect, cornerSize: CGSize(width: 5, height: 5)),
          with: .color(.stAccent.opacity(flight.opacity)))
      }

      context.translateBy(x: 0, y: bob)
      let page = Path {
        $0.move(to: CGPoint(x: 228, y: 72.5))
        $0.addLine(to: CGPoint(x: 265, y: 72.5))
        $0.addLine(to: CGPoint(x: 290.5, y: 98))
        $0.addLine(to: CGPoint(x: 290.5, y: 156.5))
        $0.addQuadCurve(to: CGPoint(x: 282.5, y: 164.5), control: CGPoint(x: 290.5, y: 164.5))
        $0.addLine(to: CGPoint(x: 228.5, y: 164.5))
        $0.addQuadCurve(to: CGPoint(x: 220.5, y: 156.5), control: CGPoint(x: 220.5, y: 164.5))
        $0.addLine(to: CGPoint(x: 220.5, y: 80))
        $0.addQuadCurve(to: CGPoint(x: 228, y: 72.5), control: CGPoint(x: 220.5, y: 72.5))
        $0.closeSubpath()
      }
      context.fill(
        page,
        with: .linearGradient(
          Gradient(colors: [.stAccentSolid, .stAccentSolidHover]),
          startPoint: CGPoint(x: 255, y: 72), endPoint: CGPoint(x: 255, y: 164)))
      context.stroke(page, with: .color(.stAccent), lineWidth: 2)
      context.fill(page, with: .color(.stTextPrimary.opacity(moment.fileFlash)))
      let fold = Path {
        $0.move(to: CGPoint(x: 265, y: 72.5))
        $0.addLine(to: CGPoint(x: 265, y: 91))
        $0.addQuadCurve(to: CGPoint(x: 272, y: 98), control: CGPoint(x: 265, y: 98))
        $0.addLine(to: CGPoint(x: 290.5, y: 98))
        $0.closeSubpath()
      }
      context.fill(fold, with: .color(.stAccentSolidHover))
      context.stroke(
        fold, with: .color(.stAccent), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))

      var name = context.resolve(Text(verbatim: ".SRT").font(.stCardTitle))
      name.shading = .color(.stTextPrimary)
      context.draw(name, at: CGPoint(x: 255.5, y: 117))

      let line = StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round)
      context.stroke(
        Path {
          $0.move(to: CGPoint(x: 246.5, y: 146))
          $0.addLine(to: CGPoint(x: 246.5, y: 152.5))
          $0.addLine(to: CGPoint(x: 264.5, y: 152.5))
          $0.addLine(to: CGPoint(x: 264.5, y: 146))
        }, with: .color(.stTextPrimary), style: line)
      context.translateBy(x: 0, y: moment.arrowLift)
      context.stroke(
        Path {
          $0.move(to: CGPoint(x: 255.5, y: 133))
          $0.addLine(to: CGPoint(x: 255.5, y: 146.5))
          $0.move(to: CGPoint(x: 250.5, y: 141.8))
          $0.addLine(to: CGPoint(x: 255.5, y: 146.8))
          $0.addLine(to: CGPoint(x: 260.5, y: 141.8))
        }, with: .color(.stTextPrimary), style: line)
    }
  }
}

// MARK: - The floating sheets of the drop panel

/// Three file sheets (a voice, sound, film) that drift a few points up and down. Decoration,
/// left out near the smallest window.
struct TranscribeFileFloatingSheets: View {
  @Environment(\.transcribeFilePageSize) private var size

  var body: some View {
    if !size.isShort {
      TranscribeFileMotion(restsInBackground: true) { TranscribeFileSheetsPicture(time: $0) }
        .frame(width: 196, height: 92)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }
}

private struct TranscribeFileSheetsPicture: View {
  let time: TimeInterval?
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let dark = colorScheme == .dark
    Canvas { context, _ in
      // The two back sheets drift half a loop apart.
      let voiceDrift = time.map { TranscribeFileKeyframes.swing($0, half: 2.6) }
      let filmDrift = time.map { TranscribeFileKeyframes.swing($0 + 2.6, half: 2.6) }
      let front = time.map { -2 + 4.5 * TranscribeFileKeyframes.swing($0, half: 3.05) } ?? 0

      let voice = sheet(
        &context, at: CGPoint(x: 48, y: 50), turned: -13, lift: Self.lift(voiceDrift),
        tip: Self.tip(voiceDrift),
        size: CGSize(width: 50, height: 62), front: false, dark: dark)
      let ink = GraphicsContext.Shading.color(.stAccent)
      let pen = StrokeStyle(lineWidth: 2, lineCap: .round)
      voice.stroke(
        Path(
          roundedRect: CGRect(x: -4.5, y: -9, width: 9, height: 15),
          cornerSize: CGSize(width: 4.5, height: 4.5)), with: ink, style: pen)
      voice.stroke(
        Path {
          $0.addArc(
            center: CGPoint(x: 0, y: 2), radius: 9, startAngle: .degrees(0),
            endAngle: .degrees(180), clockwise: false)
          $0.move(to: CGPoint(x: 0, y: 11))
          $0.addLine(to: CGPoint(x: 0, y: 16))
        }, with: ink, style: pen)

      let film = sheet(
        &context, at: CGPoint(x: 148, y: 50), turned: 13, lift: Self.lift(filmDrift),
        tip: Self.tip(filmDrift),
        size: CGSize(width: 50, height: 62), front: false, dark: dark)
      film.stroke(
        Path(
          roundedRect: CGRect(x: -14, y: -6, width: 28, height: 20),
          cornerSize: CGSize(width: 4, height: 4)), with: ink, style: pen)
      film.fill(
        Path {
          $0.move(to: CGPoint(x: -3.5, y: -0.5))
          $0.addLine(to: CGPoint(x: -3.5, y: 8.5))
          $0.addLine(to: CGPoint(x: 4.5, y: 4))
          $0.closeSubpath()
        }, with: ink)

      let sound = sheet(
        &context, at: CGPoint(x: 98, y: 46), turned: 0, lift: front, tip: 0,
        size: CGSize(width: 62, height: 78), front: true, dark: dark)
      for (index, full) in [10.0, 22, 30, 18, 26, 12].enumerated() {
        let beat = time.map {
          0.62 + 0.38 * TranscribeFileKeyframes.swing($0 + Double(index) * 0.27, half: 0.95)
        }
        let height = full * (beat ?? 1)
        sound.fill(
          Path(
            roundedRect: CGRect(
              x: -17 + Double(index) * 6.4, y: 4 - height / 2, width: 3.6, height: height),
            cornerSize: CGSize(width: 1.8, height: 1.8)),
          with: .color(dark ? .stTextPrimary : .stAccent))
      }
    }
  }

  private static func lift(_ drift: Double?) -> Double { drift.map { 2 - 5 * $0 } ?? 0 }

  private static func tip(_ drift: Double?) -> Double { drift.map { -1 + 2 * $0 } ?? 0 }

  /// Draws one sheet with a folded corner and returns the context its symbol is drawn in.
  private func sheet(
    _ context: inout GraphicsContext, at center: CGPoint, turned: Double, lift: Double,
    tip: Double, size: CGSize, front: Bool, dark: Bool
  ) -> GraphicsContext {
    var local = context
    local.translateBy(x: center.x, y: center.y)
    local.rotate(by: .degrees(turned))
    local.translateBy(x: 0, y: lift)
    local.rotate(by: .degrees(tip))
    let w = size.width / 2
    let h = size.height / 2
    let outline = Path {
      $0.move(to: CGPoint(x: -w, y: -h + 8))
      $0.addQuadCurve(to: CGPoint(x: -w + 8, y: -h), control: CGPoint(x: -w, y: -h))
      $0.addLine(to: CGPoint(x: w - 15, y: -h))
      $0.addLine(to: CGPoint(x: w, y: -h + 15))
      $0.addLine(to: CGPoint(x: w, y: h - 8))
      $0.addQuadCurve(to: CGPoint(x: w - 8, y: h), control: CGPoint(x: w, y: h))
      $0.addLine(to: CGPoint(x: -w + 8, y: h))
      $0.addQuadCurve(to: CGPoint(x: -w, y: h - 8), control: CGPoint(x: -w, y: h))
      $0.closeSubpath()
    }
    let edge = GraphicsContext.Shading.color(.stAccent.opacity(front ? 0.9 : 0.45))
    local.fill(outline, with: .color(front && dark ? .stInputBg : .stSectionBg))
    if !front || dark { local.fill(outline, with: .color(.stAccentLight)) }
    local.stroke(outline, with: edge, lineWidth: 1.5)
    local.stroke(
      Path {
        $0.move(to: CGPoint(x: w - 15, y: -h))
        $0.addLine(to: CGPoint(x: w - 15, y: -h + 11))
        $0.addQuadCurve(to: CGPoint(x: w - 11, y: -h + 15), control: CGPoint(x: w - 15, y: -h + 15))
        $0.addLine(to: CGPoint(x: w, y: -h + 15))
      }, with: edge, lineWidth: 1.5)
    return local
  }
}
