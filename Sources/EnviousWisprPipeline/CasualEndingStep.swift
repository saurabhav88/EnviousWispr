import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation

/// #5556: the full stop Casual mode left off each text of one take, or nil where it removed nothing.
struct CasualEndingResult: Equatable, Sendable {
  var textMark: Character?
  var polishedMark: Character?
}

/// #3737 Casual mode: the LAST step of the dictation chain. Leaves off the full stop at the very end of
/// the take (`CasualEnding` owns which mark that is).
///
/// Last, after polish and emoji restore, so it holds with every engine and every polish provider: no
/// later step re-adds a final full stop. Before `SnippetFinalizer` (which runs after the runner): a take
/// that ends with a snippet ends with that snippet's sentinel here, so the snippet's own saved ending is
/// never touched.
///
/// Applied to `text` AND `polishedText` with the same inputs, so whichever one is delivered or stored
/// (`polishedText ?? text`, the empty-output floor, the snippet sentinel-loss fallback) ends the same way.
///
/// Live-mutable like the other Engine-page switches (filler, emoji, spoken punctuation): settings sync
/// writes `casualModeEnabled` on both kernel drivers; crash recovery replays the record-time value; file
/// import freezes it to off (an imported recording is a document, not a reply).
@MainActor
final class CasualEndingStep: TextProcessingStep {
  let name = "Casual Ending"

  var casualModeEnabled = false

  var isEnabled: Bool { casualModeEnabled }

  /// Pure string work on one character at the end; a runaway backstop, like `EmojiRestoreStep`.
  var maxDuration: Duration { .milliseconds(50) }

  func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    // The digit-dot rule asks "is this take English?". The ITN gate already answered that for this take
    // (a nil language on a non-LID engine runs the English route); reuse its answer, never re-derive it.
    let language: String?
    switch context.cleanupRoute {
    case .some(.english):
      language = "en"
    case .some(.language(let code)):
      language = code
    case .some(.neutral(_)), .none:
      language = context.language
    }

    var ctx = context
    ctx.text = CasualEnding.removingFinalFullStop(
      context.text, language: language, spokenFinalFullStop: context.spokenFinalFullStop)
    if let polished = context.polishedText {
      ctx.polishedText = CasualEnding.removingFinalFullStop(
        polished, language: context.acceptedTranslationTarget?.rawValue ?? language,
        spokenFinalFullStop: context.spokenFinalFullStop)
    }
    ctx.casualEnding = CasualEndingResult(
      textMark: Self.removedMark(from: context.text, to: ctx.text),
      polishedMark: context.polishedText.flatMap { before in
        ctx.polishedText.flatMap { Self.removedMark(from: before, to: $0) }
      })
    return ctx
  }

  /// `CasualEnding` removes at most one mark, and only the last visible character.
  private static func removedMark(from before: String, to after: String) -> Character? {
    before == after ? nil : before.last { !$0.isWhitespace }
  }
}
