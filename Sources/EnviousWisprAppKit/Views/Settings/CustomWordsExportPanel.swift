import AppKit
import UniformTypeIdentifiers

/// The app's first save panel (#1680, PR-E1).
///
/// Nothing is read from the word list until this returns a destination, so
/// cancelling is a clean no-op rather than a snapshot taken and thrown away.
/// That ordering is load-bearing and is defended in `CustomWordsExportAction`:
/// refreshing before this point can migrate, archive, or publish library state,
/// so a cancelled export would stop being free (#1696, grounded review r2).
@MainActor
enum CustomWordsExportPanel {
  /// The one runtime authority for what an exported file is called (#1699).
  ///
  /// The import screen names this file so the user can recognise what they are
  /// holding. Two literals would let the exporter rename the file and leave the
  /// import copy describing one that no longer exists.
  static let defaultFilename = "EnviousWispr Words.json"
  /// The spreadsheet export's name (#1698): the same name, so the two files read as one pair.
  static let csvFilename = "EnviousWispr Words.csv"

  static func filename(for format: CustomWordsExportFormat) -> String {
    switch format {
    case .json: return defaultFilename
    case .csv: return csvFilename
    }
  }

  static func contentType(for format: CustomWordsExportFormat) -> UTType {
    switch format {
    case .json: return .json
    case .csv: return .commaSeparatedText
    }
  }

  /// The format choice's words, apart from the panel so a test can pin the English (#3142).
  static func formatName(_ format: CustomWordsExportFormat) -> String {
    switch format {
    case .json:
      return String(
        localized: "Complete copy for another Mac (.json)",
        comment:
          "Your Words export: file format choice in the save dialog. The file that keeps everything, for moving Macs or a backup; keep .json.")
    case .csv:
      return String(
        localized: "Spreadsheet to edit (.csv)",
        comment:
          "Your Words export: file format choice in the save dialog. A file to edit in Numbers or Excel, which does not keep every detail; keep .csv.")
    }
  }

  static var formatLabel: String {
    String(
      localized: "File format:",
      comment:
        "Your Words export: the label beside the file format choice in the save dialog, like the dialog's own \"Where:\" label.")
  }

  /// Where the panel starts (#1696).
  ///
  /// Split out from panel construction because an `NSSavePanel` cannot run in a
  /// test, so the nil branch would otherwise be unreachable from one. Production
  /// passes the user-domain Downloads URLs; tests pass an empty array.
  static func startingDirectory(searchResults: [URL]) -> URL? {
    searchResults.first
  }

  /// Says what Export will actually produce, read in the dialog that produces it
  /// (#1715).
  ///
  /// #1697 put this sentence on the Your Words screen instead, on the reasoning
  /// that a panel message must exist before the panel opens and the count could
  /// only come from a refresh the panel is not allowed to trigger. Half of that
  /// is true: the refresh must stay after the ask. But the count never needed
  /// one — it is read from the in-memory coordinator and handed in. Knowing the
  /// number and refreshing the library are independent, and conflating them put
  /// a paragraph on a screen of controls.
  ///
  /// There is no zero case: `CustomWordsExportAction.run` returns before opening
  /// a panel when the proposal is empty, so an empty export cannot be described
  /// here. That is enforced by the action, not defended by a branch here.
  static func exportSummary(exportableCount: Int) -> String {
    exportableCount == 1
      ? String(
        localized: "Exporting 1 word of your own. Vocabulary packs aren't included.",
        comment: "Your Words export: the line inside the save dialog, one word.")
      : String(
        localized:
          "Exporting \(String(exportableCount)) words of your own. Vocabulary packs aren't included.",
        comment:
          "Your Words export: the line inside the save dialog. %@ is the number of words, never 1.")
  }

  /// The panel's text, apart from the panel so a test can pin the English (#3142).
  static var titleText: String {
    String(
      localized: "Export your words",
      comment:
        "Your Words export: the button on the Your Words page, and the save dialog's title.")
  }

  static var promptText: String {
    String(
      localized: "fileExport.prompt",
      defaultValue: "Export",
      comment: "Save dialog: the button that writes the export file.")
  }

  /// The dialog's whole message: the count, then the privacy note as its own paragraph. Two
  /// complete paragraphs, so joining them splits no sentence.
  static func messageText(exportableCount: Int) -> String {
    exportSummary(exportableCount: exportableCount) + "\n\n" + privacyNote
  }

  static var privacyNote: String {
    String(
      localized:
        "Exported files may contain personal names and other private words. Usage history is not included.",
      comment: "Your Words export: the privacy note inside the save dialog, under the count.")
  }

  /// - Parameters:
  ///   - exportableCount: the size of the proposed snapshot the file
  ///     will be built from. The action re-derives and compares the whole payload
  ///     after a destination is chosen, so this number is what gets written or
  ///     nothing is.
  ///   - formats: what this export may write, first is the starting choice. With more than
  ///     one, the panel shows a File format choice; the bulk-delete backup passes `[.json]`
  ///     only, because the CSV does not keep everything a backup must (#1698).
  private struct ExportSelection: Sendable {
    let url: URL
    let format: CustomWordsExportFormat
  }

  static func chooseDestination(
    exportableCount: Int, formats: [CustomWordsExportFormat]
  ) async -> (URL, CustomWordsExportFormat)? {
    guard let initial = formats.first else { return nil }
    let selection: ExportSelection? = await MainRunLoopModal.runPanel {
      let panel = NSSavePanel()
      panel.title = titleText
      panel.prompt = promptText
      panel.nameFieldStringValue = filename(for: initial)
      panel.allowedContentTypes = [contentType(for: initial)]
      panel.allowsOtherFileTypes = false
      panel.canCreateDirectories = true
      panel.isExtensionHidden = false
      // Downloads every time, not "last used" (#1696). Today's behaviour is
      // whatever this app last wrote to, which on a fresh build is a temp path.
      // Nothing chose temp; we chose nothing. If Downloads cannot be resolved,
      // leave it unset — a missing start directory is not worth failing over.
      panel.directoryURL = startingDirectory(
        searchResults: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask))
      // Said before the choice, not after: the file lands wherever the user
      // points it, including a synced folder, and it can contain real names.
      panel.message = messageText(exportableCount: exportableCount)

      // The choice lives in a box the accessory writes and this function reads after the modal,
      // so the format returned is always the one the bytes will be built from.
      let choice = FormatChoice(initial)
      if formats.count > 1 {
        panel.accessoryView = FormatAccessoryView(formats: formats, selection: initial) {
          [weak panel] format in
          // Weak: the panel owns this view, so a strong capture would keep both alive.
          guard let panel else { return }
          choice.format = format
          // Keep the typed name, swap only a format extension (`.json`, `.csv`): a dot that is
          // part of the name (`Client.v2`) stays.
          let typed = panel.nameFieldStringValue
          let formatExtensions = Set(
            CustomWordsExportFormat.allCases.compactMap {
              contentType(for: $0).preferredFilenameExtension
            })
          let ext = (typed as NSString).pathExtension.lowercased()
          let base =
            formatExtensions.contains(ext) ? (typed as NSString).deletingPathExtension : typed
          panel.allowedContentTypes = [contentType(for: format)]
          panel.nameFieldStringValue =
            base + "." + (contentType(for: format).preferredFilenameExtension ?? "")
        }
      }

      return (panel, { response in
        guard response == .OK, let url = panel.url else { return nil }
        return ExportSelection(url: url, format: choice.format)
      })
    }
    return selection.map { ($0.url, $0.format) }
  }

  @MainActor
  private final class FormatChoice {
    var format: CustomWordsExportFormat
    init(_ format: CustomWordsExportFormat) { self.format = format }
  }

  /// The File format row: the Mac's own label and pop-up, as in TextEdit's save dialog, so it
  /// matches the save panel around it (founder 2026-12-03, DESIGN.md "Menus and drop-downs":
  /// the save-panel exception). Our `SettingsMenuPicker` face clashed with the system panel.
  private final class FormatAccessoryView: NSView {
    private let formats: [CustomWordsExportFormat]
    private let onChange: (CustomWordsExportFormat) -> Void
    private let popUp = NSPopUpButton(frame: .zero, pullsDown: false)

    init(
      formats: [CustomWordsExportFormat], selection: CustomWordsExportFormat,
      onChange: @escaping (CustomWordsExportFormat) -> Void
    ) {
      self.formats = formats
      self.onChange = onChange
      super.init(frame: .zero)
      let label = NSTextField(labelWithString: CustomWordsExportPanel.formatLabel)
      label.alignment = .right
      // The save panel's own labels ("Where:", "Tags:") are secondary grey.
      label.textColor = .secondaryLabelColor
      popUp.addItems(withTitles: formats.map(CustomWordsExportPanel.formatName))
      popUp.selectItem(at: formats.firstIndex(of: selection) ?? 0)
      popUp.target = self
      popUp.action = #selector(formatChosen(_:))
      popUp.setAccessibilityLabel(CustomWordsExportPanel.formatLabel)
      let row = NSStackView(views: [label, popUp])
      row.orientation = .horizontal
      row.alignment = .firstBaseline
      row.translatesAutoresizingMaskIntoConstraints = false
      addSubview(row)
      NSLayoutConstraint.activate([
        row.topAnchor.constraint(equalTo: topAnchor, constant: DesignSpacing.lg),
        row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DesignSpacing.lg),
        row.centerXAnchor.constraint(equalTo: centerXAnchor),
        row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: DesignSpacing.lg),
        row.trailingAnchor.constraint(
          lessThanOrEqualTo: trailingAnchor, constant: -DesignSpacing.lg),
      ])
      setFrameSize(fittingSize)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func formatChosen(_ sender: NSPopUpButton) {
      guard formats.indices.contains(sender.indexOfSelectedItem) else { return }
      onChange(formats[sender.indexOfSelectedItem])
    }
  }
}
