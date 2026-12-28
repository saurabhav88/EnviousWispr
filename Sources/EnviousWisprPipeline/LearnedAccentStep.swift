import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// The words that `LearnedWordCheckStep` froze for an English take, and the model for them.
struct LearnedAccents: Sendable {
  let learned: [LearnedWord]
  let knownSpellings: [String]
  /// Nil when the model already failed or was late in this take: it is not waited for twice.
  var checker: (any LearnedWordChecking)?
}

/// Writes the letter marks of a learned name ("Jose" becomes "José") where only they are missing
/// (#5716). `AccentName.isSure` decides a place alone. The model is asked about the other places
/// ("Muller", or "jose" with a small letter), at most 16 of them.
///
/// It runs after inverse text normalization, which writes the spoken addresses, tags and paths, so
/// a name inside one ("jose@gmail.com") is seen there and stays plain. Each decision is made on the
/// text that it changes.
///
/// A limb: when it does not run, or the model is late, those places stay as heard.
@MainActor
final class LearnedAccentStep: TextProcessingStep {
  let name = "Learned Accents"
  let isEnabled = true
  /// As in `LearnedWordCheckStep`: the step's own deadline is inside the runner's cap.
  let maxDuration: Duration = .milliseconds(1500)
  var answerDeadline: Duration = .milliseconds(1200)

  /// The take's `dictation.terminal` row. A seam so tests observe the count.
  var recordApplied: @MainActor (String, Int) -> Void = {
    TelemetryService.shared.recordLearnedAccents(takeID: $0, applied: $1)
  }

  func isEnabled(for context: TextProcessingContext) -> Bool { context.learnedAccents != nil }

  func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    guard let accents = context.learnedAccents else { return context }
    let places = LearnedWordCandidates.search(
      for: context.text, learned: accents.learned, knownSpellings: accents.knownSpellings,
      accentsApart: true
    ).accents.filter { !Self.isInAddress($0.range, in: $0.sentence) }
    // Without the model only when the English clean-up read this text.
    let sure = Set(
      places.filter {
        context.cleanupRoute == .english
          && AccentName.isSure(heard: String($0.sentence[$0.range]), saved: $0.word)
      }.map(\.id))
    let unsure = Array(places.filter { !sure.contains($0.id) }.prefix(16))
    var decisions = sure.map { LearnedWordCheckDecision(questionID: $0, approved: true) }
    if !unsure.isEmpty, let checker = accents.checker,
      case .decided(let answer) = await BoundedWordCheck.decide(
        checker, unsure, within: answerDeadline),
      answer.map(\.questionID).sorted() == unsure.map(\.id)
    {
      decisions += answer
    }
    let result = LearnedWordSpanApplier.apply(
      text: context.text, questions: places, decisions: decisions,
      scoresComparable: accents.checker?.scoresAreComparable ?? false)
    if let takeID = context.takeID { recordApplied(takeID, result.applied) }
    let (found, asked, applied) = (places.count, unsure.count, result.applied)
    Task {
      await AppLogger.shared.log(
        "LearnedAccents: found=\(found) unsure=\(asked) applied=\(applied)", level: .info,
        category: "Pipeline")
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
