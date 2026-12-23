import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Step 1 of Transcribe a File: the drop area, or the file already chosen.

extension TranscribeFileView {
  /// Choose a file: the one page without a pinned footer. Its button is in the drop area and
  /// the privacy line sits under it.
  func startPage(_ size: TranscribeFilePageSize) -> some View {
    pageScroll {
      startPageContent
      privacyLine(size)
    }
  }

  @ViewBuilder
  private var startPageContent: some View {
    switch coordinator.state {
    case .ready, .finished, .stopped, .transcribing, .polishing:
      chosenFileCard
    case .reading(let name):
      BrandedSection {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small)
          Text("Reading \(name)")
        }
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
    case .rejected:
      if let reason = visibleRejection {
        InsetNotice(
          verbatim: Self.sentence(for: reason), systemImage: "exclamationmark.triangle",
          tint: .orange
        )
      }
      dropZone
    case .idle:
      dropZone
    }
  }

  /// The empty state. A dashed target rather than a bare button, because the
  /// design accepts a dropped file as well as a chosen one and the shape has to
  /// say so before the sentence does.
  ///
  /// **The WHOLE box is the control** (#2772 finding 1). The prototype's drop zone is a
  /// `<button>`, and the founder's note is that only our inner button answered a click:
  /// aiming at a 400pt dashed rectangle and hitting nothing teaches people the target is
  /// decoration. The inner "Choose a file" stays because it is what the design draws and
  /// what says the box is pressable at all; it is `allowsHitTesting(false)` so the two
  /// cannot both fire, and the outer button carries the label VoiceOver reads.
  private var dropZone: some View {
    Button(action: { chooseFile() }) {
      dropZoneContent
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Choose a file")
    .accessibilityHint("Opens the file chooser. You can also drag a file here.")
    .onHover { dropAreaHovered = $0 }
    .onDrop(of: [.fileURL], isTargeted: $dropAreaTargeted) { providers in
      guard let provider = providers.first else { return false }
      _ = provider.loadObject(ofClass: URL.self) { url, _ in
        guard let url else { return }
        Task { @MainActor in coordinator.choose(url: url) }
      }
      return true
    }
  }

  private var dropZoneContent: some View {
    VStack(spacing: 7) {
      iconTile("arrow.up", size: 50, radius: 13)
      // `.large` is the prototype's `.btn.big`. Founder finding 2: the shipped one was
      // "noticeably" smaller than the mock's.
      //
      // NO ACTION, deliberately. This draws the button; the box around it IS the button.
      // A real `Button` here was a second actionable control in one target: hit-testing is
      // off for the pointer and says nothing about keyboard focus or VoiceOver activation,
      // so anyone not using a mouse met both. Found by Codex.
      wizardPrimary(
        String(
          localized: "Choose a file",
          comment: "Transcribe a File, Choose a file step: the button drawn inside the drop zone."),
        size: .large,
        showsArrow: false
      )
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      Text("or drag and drop here").foregroundStyle(Color.stTextSecondary)
      // One quiet group, not eight chips that read as buttons. Two fixed rows of four never
      // wrap, so no width leaves a lone format on its own line.
      VStack(spacing: 2) {
        Text("Supported formats").foregroundStyle(Color.stTextTertiary)
        ForEach(Self.supportedFormatRows, id: \.self) { row in
          Text(verbatim: row)
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(Color.stTextSecondary)
            .lineLimit(1)
            .fixedSize()
        }
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 30)
    .padding(.horizontal, 20)
    .background(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg))
    )
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(
          Self.dropAreaIsLit(hovered: dropAreaHovered, dragTargeted: dropAreaTargeted)
            ? Color.stAccent : Color.stDivider,
          style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
    )
    // Without this the click-through region is only the drawn glyphs and text, so the gaps
    // between them would still swallow a press on a box that now claims to be a button.
    .contentShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
  }

  /// The boundary lights for a pointer or a drag over it. Pure so a test pins the mapping.
  static func dropAreaIsLit(hovered: Bool, dragTargeted: Bool) -> Bool {
    hovered || dragTargeted
  }

  static let supportedFormats = ["m4a", "mp3", "wav", "aiff", "caf", "mp4", "mov", "flac"]

  /// The formats as two balanced rows of four, each one unbreakable line.
  static let supportedFormatRows: [String] = {
    let half = supportedFormats.count / 2
    return [supportedFormats[..<half], supportedFormats[half...]].map {
      $0.joined(separator: "   ")
    }
  }()

  /// The chosen file: ONE card, THREE rows, a full-width hairline between each pair.
  ///
  /// **This is the headline visual defect the founder named**, in his words: "you see how
  /// there are lines dividing everything vs you just smushed it all into 1 box". The shipped
  /// version smushed the file row and the checks together with no divider, and then exiled
  /// the action row into a SECOND detached card floating below. The prototype's `.selected`
  /// card is `.selhead` / `.selchecks` / `.selact`, each separated by a 1pt divider, all
  /// inside one border (#2772 findings 5, 5a, 5b).
  @ViewBuilder
  private var chosenFileCard: some View {
    if let file = coordinator.file {
      BrandedSection {
        VStack(alignment: .leading, spacing: 0) {
          fileHeadRow(file)
          Divider()
          fileChecksRow
          Divider()
          fileActionRow
        }
      }
    }
  }

  private func fileHeadRow(_ file: FileImportCoordinator.ChosenFile) -> some View {
    HStack(spacing: 12) {
      // The prototype's `.artwork`: a tinted rounded tile, not a bare glyph. The same tile
      // the hero card and the drop zone already draw, so there is one of them.
      iconTile("waveform", size: 40, radius: 10)
      VStack(alignment: .leading, spacing: 1) {
        Text(file.name).font(.stRowTitle)
          .lineLimit(1).truncationMode(.middle)
        Text(file.detailLine).foregroundStyle(Color.stTextTertiary)
      }
      Spacer(minLength: 12)
      wizardSecondary(
        String(
          localized: "Choose a different file",
          comment: "Transcribe a File, Choose a file step: button beside the chosen file."),
        isEnabled: !coordinator.isRunning
      ) {
        chooseFile()
      }
      // #2772 finding 4: the prototype's `.ellip`, a bordered square to the RIGHT of
      // "Choose a different file". The shipped card had no way to put the page back to an
      // empty drop zone at all — the only exit was choosing a different file, which is a
      // different intention.
      clearFileButton
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
  }

  /// The two checks, SPREAD across the row rather than crammed together on the left, which
  /// is the prototype's `.selchecks` grid (#2772 finding 5). Equal-width columns, so the
  /// second one starts at the halfway mark whatever the first one says.
  private var fileChecksRow: some View {
    HStack(spacing: 20) {
      check(
        String(
          localized: "Audio found", comment: "Transcribe a File: a check under the chosen file.")
      )
      .frame(maxWidth: .infinity, alignment: .leading)
      check(
        coordinator.readyInText(
          model: coordinator.fileSpeech.model, polishing: estimatePolishes)
      )
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private var fileActionRow: some View {
    HStack(spacing: 10) {
      Text("Nothing has run yet. You can still change everything.")
        .foregroundStyle(Color.stTextTertiary)
      Spacer(minLength: 12)
      wizardPrimary(
        String(
          localized: "Continue", comment: "Transcribe a File: button that goes to the next step.")
      ) {
        coordinator.advance()
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }
}
