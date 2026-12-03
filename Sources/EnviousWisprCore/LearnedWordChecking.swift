import Foundation

/// One possible learned-word replacement in the full post-correction text.
public struct LearnedWordCheckQuestion: Sendable, Equatable {
  public let id: Int
  public let sentence: String
  public let range: Range<String.Index>
  public let contextRange: Range<String.Index>
  public let word: String

  public init(
    id: Int, sentence: String, range: Range<String.Index>, contextRange: Range<String.Index>,
    word: String
  ) {
    precondition(sentence.startIndex <= contextRange.lowerBound
      && contextRange.lowerBound <= range.lowerBound
      && range.upperBound <= contextRange.upperBound
      && contextRange.upperBound <= sentence.endIndex)
    self.id = id
    self.sentence = sentence
    self.range = range
    self.contextRange = contextRange
    self.word = word
  }

  public var contextText: String { String(sentence[contextRange]) }

  public var contextRewritten: String {
    // Mutating the context slice can truncate its end when a pasted word is Foundation-backed.
    let prefix = sentence[contextRange.lowerBound..<range.lowerBound]
    let suffix = sentence[range.upperBound..<contextRange.upperBound]
    return String(prefix) + word + suffix
  }

  public var rewritten: String {
    var result = sentence
    result.replaceSubrange(range, with: word)
    return result
  }
}

/// A score exists only when the checker arm produces a calibrated, comparable value.
public struct LearnedWordCheckDecision: Sendable, Equatable {
  public let questionID: Int
  public let approved: Bool
  public let score: Double?

  public init(questionID: Int, approved: Bool, score: Double? = nil) {
    self.questionID = questionID
    self.approved = approved
    self.score = score
  }
}

public protocol LearnedWordChecking: Sendable {
  var armName: String { get }
  var scoresAreComparable: Bool { get }
  func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision]
}
