import EnviousWisprCore
import SwiftUI

/// The saved choice belongs to Settings. Listening changes only the temporary preview.
struct RecordingChimesContent: View {
  @Binding var playsChimes: Bool
  let selected: RecordingSoundPairing
  let isDictationActive: Bool
  let onSelect: (RecordingSoundPairing) -> Void
  let onPreview: (RecordingSoundPairing) -> Void
  var previewing: RecordingSoundPairing? = nil

  private typealias Copy = DictationSettingsCopy.Chimes

  var body: some View {
    SettingsContentView {
      BrandedSection {
        BrandedRow(showDivider: false) {
          SettingsRow(
            map: .id(.recordingChimes), icon: "bell.and.waveform",
            runtimeShort: Copy.status(
              enabled: playsChimes, name: RecordingChimeCatalog.name(for: selected)),
            resolvedHelp: String(localized: Copy.toggleHelp)
          ) {
            Toggle("", isOn: $playsChimes)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(Copy.toggleTitle))
          }
        }
      }

      VStack(alignment: .leading, spacing: DesignSpacing.md) {
        SettingsSectionHeading(map: .id(.sectionChimes)) {
          let help = String(localized: Copy.choiceHelp)
          SettingsInfoButton(rowTitle: String(localized: Copy.sectionHeading), tooltip: help) {
            SettingsHelpText(text: help)
          }
        }
        .fixedSize()
        // The instruction, the unavailable reason and the sounds share ONE map registration, so a
        // search arrival highlights the block that holds the instruction text it matched.
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          // The short play/select instruction sits directly under the "Choose a sound" heading.
          Text(Copy.previewExplanation)
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          if isDictationActive {
            Label {
              Text(Copy.previewUnavailable)
            } icon: {
              Image(systemName: "info.circle")
            }
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          }
          BrandedSection {
            soundHeader
            RecordingChimeGrid {
              ForEach(RecordingSoundPairing.allCases, id: \.self) { pairing in
                RecordingChimeCard(
                  pairing: pairing,
                  isSelected: Self.cardIsSelected(
                    pairing, saved: selected, previewing: previewing),
                  isPreviewEnabled: !isDictationActive,
                  onSelect: { onSelect(pairing) },
                  onPreview: { onPreview(pairing) },
                  isPreviewing: previewing == pairing)
              }
            }
            .overlay {
              GeometryReader { proxy in
                if RecordingChimeGrid.columns(forWidth: proxy.size.width) == 2 {
                  Color.stDivider.frame(width: 1).frame(maxWidth: .infinity)
                }
              }
              .allowsHitTesting(false)
            }
          }
        }
        .settingsMapRegistration(.recordingChime)
      }
    }
  }

  /// The check mark follows the SAVED sound only. A preview in flight or chimes switched off
  /// never moves it. Pure so a test pins the mapping.
  static func cardIsSelected(
    _ pairing: RecordingSoundPairing, saved: RecordingSoundPairing,
    previewing: RecordingSoundPairing?
  ) -> Bool {
    pairing == saved
  }

  private var soundHeader: some View {
    let sound = previewing ?? selected
    let name = RecordingChimeCatalog.name(for: sound)
    return HStack(spacing: DesignSpacing.md) {
      Text(verbatim: Copy.summary(previewing: previewing != nil, name: name))
        .font(.stRowLabel)
        .foregroundStyle(.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
      Spacer(minLength: 0)
      RecordingChimeWaveform(pairing: sound)
        .frame(maxWidth: 140)
    }
    .padding(.horizontal, DesignSpacing.xl)
    .padding(.vertical, DesignSpacing.md)
    .frame(minHeight: 42)
    .background(Color.stAccentLight.opacity(0.4))
  }
}

/// The two adjacent buttons fill each row. A longer translation sets the height
/// for both cells in a wide window.
struct RecordingChimeGrid: Layout {
  // After page insets, two 317 pt cells fit just above a 680 pt window pane.
  static let maxColumns = 2
  static let minimumCardWidth: CGFloat = 317

  static func columns(forWidth width: CGFloat) -> Int {
    guard width.isFinite, width > 0 else { return 1 }
    let fit = Int((width / minimumCardWidth).rounded(.down))
    return min(maxColumns, max(1, fit))
  }

  private struct Plan {
    let columns: Int
    let cardWidth: CGFloat
    let rowHeights: [CGFloat]
  }

  private func plan(width: CGFloat, subviews: Subviews) -> Plan {
    let columns = Self.columns(forWidth: width)
    let cardWidth = max(0, width / CGFloat(columns))
    let proposal = ProposedViewSize(width: cardWidth, height: nil)
    let rowHeights = stride(from: 0, to: subviews.count, by: columns).map { start in
      subviews[start..<min(start + columns, subviews.count)]
        .map { $0.sizeThatFits(proposal).height }.max() ?? 0
    }
    return Plan(columns: columns, cardWidth: cardWidth, rowHeights: rowHeights)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? Self.minimumCardWidth * CGFloat(Self.maxColumns)
    let plan = plan(width: width, subviews: subviews)
    let height = plan.rowHeights.reduce(0, +)
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let plan = plan(width: bounds.width, subviews: subviews)
    var y = bounds.minY
    for (row, rowHeight) in plan.rowHeights.enumerated() {
      for column in 0..<plan.columns {
        let index = row * plan.columns + column
        guard index < subviews.count else { break }
        let x = bounds.minX + CGFloat(column) * plan.cardWidth
        subviews[index].place(
          at: CGPoint(x: x, y: y), anchor: .topLeading,
          proposal: ProposedViewSize(width: plan.cardWidth, height: rowHeight))
      }
      y += rowHeight
    }
  }
}

struct RecordingChimeCard: View {
  let pairing: RecordingSoundPairing
  let isSelected: Bool
  let isPreviewEnabled: Bool
  let onSelect: () -> Void
  let onPreview: () -> Void

  /// Resolved copy can be supplied by another host; app callers use its main catalog.
  struct TextContent {
    let name: String
    let description: String
  }
  var isPreviewing = false
  var text: TextContent? = nil

  private var name: String { text?.name ?? RecordingChimeCatalog.name(for: pairing) }
  private var description: String {
    text?.description ?? RecordingChimeCatalog.description(for: pairing)
  }
  static let previewDiameter: CGFloat = 32
  static let previewRegionSide: CGFloat = 44

  /// The chime's Settings Map choice (#3482). Exhaustive, so a new chime must be given a node.
  nonisolated static func mapID(for pairing: RecordingSoundPairing) -> SettingsMapID {
    switch pairing {
    case .dustMote: .recordingChimeDustMote
    case .velvetHush: .recordingChimeVelvetHush
    case .mutedConfirm: .recordingChimeMutedConfirm
    case .whisperTick: .recordingChimeWhisperTick
    case .roundPebble: .recordingChimeRoundPebble
    case .paperTap: .recordingChimePaperTap
    case .softHush: .recordingChimeSoftHush
    case .lowNod: .recordingChimeLowNod
    case .cloudPop: .recordingChimeCloudPop
    case .velvetTap: .recordingChimeVelvetTap
    case .satinShift: .recordingChimeSatinShift
    case .airGlint: .recordingChimeAirGlint
    }
  }

  var body: some View {
    card.settingsMapRegistration(Self.mapID(for: pairing))
  }

  private var card: some View {
    HStack(spacing: 0) {
      previewButton
      selectButton
    }
    .background(isSelected ? Color.stAccentLight : Color.clear)
    .overlay(alignment: .top) {
      Color.stDivider.frame(height: 1).allowsHitTesting(false)
    }
  }

  private var previewButton: some View {
    let label =
      isPreviewing
      ? DictationSettingsCopy.Chimes.stopPreview(name: name)
      : SettingsMapRef.dynamic(.recordingChimePreview, .chime(name: name)).title
    return Button(action: onPreview) {
      Image(systemName: isPreviewing ? "stop.fill" : "play.fill")
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(isPreviewing ? Color.white : Color.stAccent)
        .frame(width: Self.previewDiameter, height: Self.previewDiameter)
        .background(isPreviewing ? Color.stAccentSolid : Color.stAccentLight, in: Circle())
        .frame(width: Self.previewRegionSide)
        .frame(minHeight: Self.previewRegionSide)
        .padding(.leading, 6)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .settingsHoverRow(cornerRadius: DesignRadius.md, isEnabled: isPreviewEnabled)
    }
    .buttonStyle(.plain)
    .disabled(!isPreviewEnabled)
    .help(
      isPreviewEnabled ? label : String(localized: DictationSettingsCopy.Chimes.previewUnavailable)
    )
    .accessibilityLabel(label)
  }

  private var selectButton: some View {
    Button(action: onSelect) {
      HStack(spacing: DesignSpacing.md) {
        VStack(alignment: .leading, spacing: 2) {
          cardName
          Text(verbatim: description)
            .font(.stRowHelper)
            .foregroundStyle(Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        selectionMark
          .opacity(isSelected ? 1 : 0)
      }
      .padding(.leading, 4)
      .padding(.trailing, DesignSpacing.lg)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .settingsHoverRow(cornerRadius: DesignRadius.md)
    }
    .buttonStyle(.plain)
    .settingsArrivalFocusControl()
    .accessibilityLabel(name)
    .accessibilityHint(description)
    .accessibilityValue(isSelected ? SettingsCopy.selectedValue : "")
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
  }

  var cardName: some View {
    Text(verbatim: name)
      .font(.stRowLabel)
      .foregroundStyle(isSelected ? Color.stAccent : Color.stTextPrimary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var selectionMark: some View {
    Image(systemName: "checkmark.circle.fill")
      .font(.system(size: 18, weight: .semibold))
      .foregroundStyle(Color.stAccent)
      .frame(width: 20)
      .accessibilityHidden(true)
  }
}
