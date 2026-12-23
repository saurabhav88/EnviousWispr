import AppKit
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI
import UniformTypeIdentifiers

/// The Done step's export half, moved off `TranscribeFileView` as a semantic no-op (#2938):
/// the readable title and date, the Marked up renderer the turn view shares, the Copied
/// presentation, and the two side-effecting actions (clipboard, save panel). The view keeps
/// its layout, its `copiedAt` state and the Share button, which is a control. Every causal
/// comment travels with its code verbatim (workflow-process RULE:
/// move-recorded-reasons-before-simplifying); nothing here is simplified in the move.
///
/// The enum is not actor-isolated, so its rendering and presentation helpers remain
/// callable from synchronous nonisolated code (the tests already did). The two actions that
/// touch AppKit are `@MainActor`. Explicit `nonisolated` annotations travel unchanged.
enum TranscribeFileExport {
  /// "1-emma-chamberlain-like-literally.mp4" becomes "Emma chamberlain like literally".
  ///
  /// Drops the extension, separator punctuation INCLUDING em and en dashes, and a leading
  /// ordering number. It does not title-case every word, which turns a name into Title Case
  /// Nonsense, and it falls back to the raw name when the result would be empty: an unnamed
  /// document is worse than an ugly one.
  ///
  /// **Only a SHORT leading number, and only before a non-number.** The first version dropped
  /// every consecutive leading numeric token, so "2026-09-10-board-meeting" lost its date and
  /// "1984-book-club" lost the book. Three digits or fewer, followed by a word, is an ordering
  /// prefix; anything else is part of the name. Found by Codex.
  ///
  /// This remains a FILENAME HEURISTIC. It cannot infer what a meeting was called, and it is
  /// not trying to.
  static func readableTitle(fromFileName name: String) -> String {
    var stem = name
    if let dot = stem.lastIndex(of: "."), dot != stem.startIndex {
      stem = String(stem[..<dot])
    }
    var words = stem.split { $0.isWhitespace || "-_.\u{2014}\u{2013}".contains($0) }
      .map(String.init)
    if words.count > 1, words[0].count <= 3, words[0].allSatisfy(\.isNumber),
      !words[1].allSatisfy(\.isNumber)
    {
      words.removeFirst()
    }
    let joined = words.joined(separator: " ")
    guard !joined.isEmpty else { return name }
    return joined.prefix(1).uppercased() + joined.dropFirst()
  }

  /// "4 September 2026" (#2772); the pattern is translated because German writes the day with
  /// a period ("4. September 2026"). Month names follow the interface language.
  static let documentDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = String(
      localized: "d MMMM yyyy",
      comment:
        "Transcribe a File: date pattern under the document title (Unicode date symbols, not words: d = day, MMMM = month name, yyyy = year). Translate only the order and punctuation.")
    return formatter
  }()

  /// The founder's two treatments (#2773). A removed word is struck through, which reads
  /// without colour; a new word is highlighted AND heavier, so colour is never the only
  /// carrier. A replaced word is one of each, side by side (#5613). The colours are existing
  /// tokens, so light and dark are handled by what handles every other surface. Static so
  /// `TranscribeFileDoneHeaderTests` can read the attributes it sets.
  ///
  /// Neighbours of one kind on one line are one run, spaces included: "are going to" is one
  /// highlight and "you know" one strike, as History's dictation cards draw them, and a long
  /// passage is a few runs instead of one for each word.
  static func markedUpText(_ segments: [WordDiff.Segment]) -> AttributedString {
    var out = AttributedString()
    var text = ""
    for (index, segment) in segments.enumerated() {
      text += segment.text
      if index + 1 < segments.count, segments[index + 1].kind == segment.kind,
        !segment.trailing.contains(where: \.isNewline)
      {
        text += segment.trailing
        continue
      }
      var run = AttributedString(text)
      text = ""
      // Colours from `MarkUpPalette`, shared with the per-turn renderer in `TurnDocumentView`
      // (#2817 finding 5: the old secondary-grey strike and faint accent wash vanished on the
      // dark section background).
      switch segment.kind {
      case .same:
        run.foregroundColor = Color.stTextBody
      case .removed:
        run.foregroundColor = MarkUpPalette.removed
        run.strikethroughStyle = .single
      case .added:
        run.foregroundColor = MarkUpPalette.addedText
        run.backgroundColor = MarkUpPalette.addedBackground
        run.inlinePresentationIntent = MarkUpPalette.addedIntent
      }
      out.append(run)
      // Never an invented space: `WordDiff` already put one before an addition that needs it.
      out.append(AttributedString(segment.trailing))
    }
    return out
  }

  /// The marks in words, for a screen reader: strikethrough and highlight say nothing aloud.
  static func markedUpAccessibilityText(_ segments: [WordDiff.Segment]) -> String {
    segments.map { segment in
      switch segment.kind {
      case .same: return segment.text + segment.trailing
      case .removed:
        return String(
          localized: "Removed: \(segment.text).",
          comment: "VoiceOver, marked-up transcript: a word the cleanup removed. %@ is the word.")
          + " "
      case .added:
        return String(
          localized: "Added: \(segment.text).",
          comment: "VoiceOver, marked-up transcript: a word the cleanup added. %@ is the word.")
          + " "
      }
    }.joined()
  }

  /// One door for the clipboard (`PasteService`, the same one History's Copy uses), then
  /// the on-screen and spoken feedback. The write returns nothing, so "Copied" reports the
  /// press, not a verified board change; `copyToClipboardReturningChangeCount` exists if
  /// that ever needs gating.
  @MainActor static func copy(_ text: String) {
    PasteService.copyToClipboard(text, kind: .kept)
    NSAccessibility.post(
      element: NSApp.mainWindow as Any,
      notification: .announcementRequested,
      userInfo: [
        .announcement: String(
          localized: "Copied", comment: "VoiceOver announcement after the transcript is copied."),
        .priority: NSAccessibilityPriorityLevel.medium.rawValue as NSNumber,
      ])
  }

  /// How long the button says "Copied" after a press.
  nonisolated static let copiedHoldSeconds: Double = 2

  /// The button's title and symbol: "Copied" with a checkmark while a press is within
  /// `holdSeconds` of `now`, else `label` (which follows the view: "Copy everything" on
  /// Cleaned and Original, "Copy cleaned" on Marked up) with the copy symbol. Pure, so the
  /// hold and the revert-to-the-right-label rule are pinned by `TranscribeFileCopiedTests`.
  nonisolated static func copyButtonPresentation(
    label: String, copiedAt: Date?, now: Date, holdSeconds: Double = copiedHoldSeconds
  ) -> (title: String, systemImage: String) {
    if let copiedAt, now.timeIntervalSince(copiedAt) < holdSeconds, now >= copiedAt {
      return (
        String(
          localized: "Copied",
          comment: "Transcribe a File: the Copy button's title for two seconds after a press."),
        "checkmark"
      )
    }
    return (label, "doc.on.doc")
  }

  /// What Save did: the file it wrote, or the error; nil when the panel was cancelled.
  enum SaveOutcome {
    case saved(fileName: String)
    case failed(any Error)
  }

  /// The suggested file name when the recording has none (#3142). Its own key: History's
  /// "Transcript" is a title as well as a file name, and one word can need two translations.
  static var defaultName: String {
    String(
      localized: "transcribeFile.save.defaultName",
      defaultValue: "Transcript",
      comment:
        "Transcribe a File: the suggested file name when saving a transcript of an unnamed recording."
    )
  }

  /// Runs the save panel off Swift concurrency's main-queue job, suggesting the
  /// recording's name without its extension. `text` is read only after the user confirms
  /// and `isEligible()` remains true.
  @MainActor static func save(
    suggestedName: String?,
    isEligible: @escaping @MainActor () -> Bool = { true },
    text: @escaping @MainActor () -> String
  ) async -> SaveOutcome? {
    let url = await MainRunLoopModal.runPanel(isEligible: isEligible) {
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.plainText]
      panel.nameFieldStringValue =
        (suggestedName as NSString?)?.deletingPathExtension ?? defaultName
      return (panel, { response in
        response == .OK ? panel.url : nil
      })
    }
    guard let url, !Task.isCancelled, isEligible() else { return nil }
    do {
      try text().write(to: url, atomically: true, encoding: .utf8)
      return .saved(fileName: url.lastPathComponent)
    } catch {
      return .failed(error)
    }
  }

  /// Delegates subtitle export from Transcribe a File's Done step to the shared `HistoryDelivery`
  /// save panel adapter (#5044).
  @MainActor static func saveSubtitles(
    coordinator: FileImportCoordinator, format: SubtitleFormat,
    capabilities: SubtitleCapabilities? = nil
  ) {
    HistoryDelivery.saveWizardSubtitles(
      coordinator: coordinator, format: format, capabilities: capabilities)
  }
}
