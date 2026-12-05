import AppKit
import EnviousWisprPostProcessing
import UniformTypeIdentifiers

/// The open panel for choosing a file to import (#1683, PR-U1).
///
/// Content types come from the parser registry rather than a hardcoded list,
/// so registering a new format also makes it selectable — no second place to
/// update and no chance of offering a file the app then refuses to read.
@MainActor
enum CustomWordsImportFilePanel {
  /// The panel's text, apart from the panel so a test can pin the English (#3142).
  static var titleText: String {
    String(
      localized: "Choose a file to import",
      comment: "Your Words import: the title of the file picker.")
  }

  static var promptText: String {
    String(
      localized: "fileImport.prompt",
      defaultValue: "Import",
      comment: "File picker: the button that imports the chosen file.")
  }

  static var messageText: String {
    String(
      localized: "Choose a file you exported from EnviousWispr, a spreadsheet saved as CSV, or a plain text list of words.",
      comment:
        "Your Words import: which files can be imported, shown in the import sheet and the file picker. EnviousWispr is the app name; keep it."
    )
  }

  static func chooseFile(registry: ImportFileRegistry = .v1) async -> URL? {
    await MainRunLoopModal.runPanel {
      let panel = NSOpenPanel()
      panel.title = titleText
      panel.prompt = promptText
      panel.message = messageText
      panel.allowedContentTypes = registry.acceptedContentTypes
      panel.allowsMultipleSelection = false
      panel.canChooseDirectories = false
      panel.canChooseFiles = true

      let delegate = RegistryFilter(registry: registry)
      panel.delegate = delegate

      // Keep the delegate alive through the modal panel since NSOpenPanel holds delegate weakly.
      return (panel, { response in
        withExtendedLifetime(delegate) {
          response == .OK ? panel.url : nil
        }
      })
    }
  }

  /// Enables only the files the import can actually read.
  private final class RegistryFilter: NSObject, NSOpenSavePanelDelegate {
    private let registry: ImportFileRegistry

    init(registry: ImportFileRegistry) {
      self.registry = registry
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
      // Directories stay enabled or the user cannot navigate to their file.
      let isDirectory =
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
      if isDirectory { return true }
      return registry.parser(for: url) != nil
    }
  }
}
