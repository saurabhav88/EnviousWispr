import SwiftUI

// "What you get back" where three big cards do not fit side by side: three still rows, so all
// of them are seen in a half screen window (#5613).

struct TranscribeFileSmallCards: View {
  let pageHeight: CGFloat

  /// The least page height that holds the drop panel and three tall rows without scrolling.
  static let tallPageHeight: CGFloat = 720
  private static let tallRow: ClosedRange<CGFloat> = 84...110

  /// Nil on a short page, whose rows are slim.
  private var rowHeight: CGFloat? {
    guard pageHeight >= Self.tallPageHeight else { return nil }
    // The rows share the height a taller page adds, up to the point where one looks empty.
    let share = (pageHeight - Self.tallPageHeight) / CGFloat(TranscribeFileFeature.allCases.count)
    return min(Self.tallRow.upperBound, Self.tallRow.lowerBound + share)
  }

  var body: some View {
    if rowHeight == nil {
      // The sentences only where all three fit beside their titles, so the rows look alike.
      ViewThatFits(in: .horizontal) {
        rows(showSentences: true)
        rows(showSentences: false)
      }
    } else {
      rows(showSentences: true)
    }
  }

  private func rows(showSentences: Bool) -> some View {
    VStack(spacing: rowHeight == nil ? DesignSpacing.sm : DesignSpacing.lg) {
      ForEach(TranscribeFileFeature.allCases, id: \.self) {
        TranscribeFileSmallCard(feature: $0, height: rowHeight, showsSentence: showSentences)
      }
    }
  }
}

/// A small picture, the title and one sentence; one VoiceOver element.
private struct TranscribeFileSmallCard: View {
  let feature: TranscribeFileFeature
  /// Nil for a slim row.
  let height: CGFloat?
  let showsSentence: Bool

  private static let slimPicture = CGSize(width: 40, height: 28)
  private static let tallPictureWidth: CGFloat = 120

  var body: some View {
    let isSlim = height == nil
    let padding = isSlim ? DesignSpacing.xs : DesignSpacing.md
    HStack(spacing: DesignSpacing.xl) {
      TranscribeFileSmallPicture(feature: feature, isSlim: isSlim)
        .frame(
          width: isSlim ? Self.slimPicture.width : Self.tallPictureWidth,
          height: height.map { $0 - 2 * padding } ?? Self.slimPicture.height
        )
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      if isSlim {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.md) {
          title
          if showsSentence { sentence.fixedSize() }
        }
      } else {
        VStack(alignment: .leading, spacing: DesignSpacing.xs) {
          title
          sentence.fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .padding(.horizontal, DesignSpacing.xl)
    .padding(.vertical, padding)
    .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
    .transcribeFileCardSurface()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(verbatim: feature.spoken))
  }

  private var title: some View {
    Text(verbatim: feature.title)
      .font(.stCardTitle)
      .foregroundStyle(Color.stTextPrimary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var sentence: some View {
    Text(verbatim: feature.sentence)
      .font(.stHelper)
      .foregroundStyle(Color.stTextSecondary)
  }
}

/// The big card's drawing, made small and held still.
private struct TranscribeFileSmallPicture: View {
  let feature: TranscribeFileFeature
  let isSlim: Bool

  /// The two waves are drawn at this size and scaled to the room.
  private static let waves = CGSize(width: 120, height: 84)

  var body: some View {
    switch feature {
    case .polish:
      TranscribeFileWand(moment: TranscribeFilePolishMoment(time: nil), time: nil)
    case .speakers:
      GeometryReader { area in
        let moment = TranscribeFileSpeakersMoment(time: nil)
        let picture = TranscribeFileSpeakersPicture(time: nil)
        VStack(spacing: DesignSpacing.xs) {
          ForEach(0..<2, id: \.self) { picture.wave($0, moment).frame(height: 40) }
        }
        .frame(width: Self.waves.width, height: Self.waves.height)
        .scaleEffect(
          min(1, area.size.width / Self.waves.width, area.size.height / Self.waves.height)
        )
        .frame(width: area.size.width, height: area.size.height)
      }
    case .subtitles:
      TranscribeFileSubtitlePicture(time: nil, showsCaptions: false, showsVideo: !isSlim)
    }
  }
}
