import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// The words that `LearnedWordCheckStep` froze for an English take.
struct LearnedAccents: Sendable {
  let learned: [LearnedWord]
  let knownSpellings: [String]
}

/// Writes the letter marks of a learned name ("Jose" becomes "José") where only they are missing
/// (#5716). No model is asked: `AccentName.isSure` decides.
///
/// It runs after inverse text normalization, which writes the spoken addresses, tags and paths, so
/// a name inside one ("jose@gmail.com") is seen there and stays plain.
///
/// A limb: when it does not run, the text stays as heard.
@MainActor
final class LearnedAccentStep: TextProcessingStep {
  let name = "Learned Accents"
  let isEnabled = true
  let maxDuration: Duration = .milliseconds(500)

  /// The take's `dictation.terminal` row. A seam so tests observe the count.
  var recordApplied: @MainActor (String, Int) -> Void = {
    TelemetryService.shared.recordLearnedAccents(takeID: $0, applied: $1)
  }

  /// Off unless the English clean-up read this text: no other route writes the addresses.
  func isEnabled(for context: TextProcessingContext) -> Bool {
    context.learnedAccents != nil && context.cleanupRoute == .english
  }

  func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    guard let accents = context.learnedAccents else { return context }
    let places = LearnedWordCandidates.search(
      for: context.text, learned: accents.learned, knownSpellings: accents.knownSpellings,
      accentNames: true
    ).accents
    let result = LearnedWordSpanApplier.apply(
      text: context.text, questions: places,
      decisions: places.map {
        LearnedWordCheckDecision(
          questionID: $0.id, approved: !Self.isInAddress($0.range, in: $0.sentence))
      },
      scoresComparable: false)
    if let takeID = context.takeID { recordApplied(takeID, result.applied) }
    let (found, applied) = (places.count, result.applied)
    Task {
      await AppLogger.shared.log(
        "LearnedAccents: found=\(found) applied=\(applied)", level: .info, category: "Pipeline")
    }
    var updated = context
    updated.text = result.text
    return updated
  }

  /// Is the place in an email or web address, a handle, a tag, a file name or a path: a token with
  /// "_" or a slash, or with "@", "#" or "." before a letter or digit?
  static func isInAddress(_ place: Range<String.Index>, in text: String) -> Bool {
    let start = text[..<place.lowerBound].lastIndex(where: \.isWhitespace) ?? text.startIndex
    let end = text[place.upperBound...].firstIndex(where: \.isWhitespace) ?? text.endIndex
    return text[start..<end].range(
      of: #"[_/\\]|[@#.][\p{L}\p{N}]"#, options: .regularExpression) != nil
  }
}
