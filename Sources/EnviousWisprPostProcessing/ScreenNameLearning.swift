import EnviousWisprCore

/// Is a name that the window fixed worth a place in the Dictionary (#5556)? Only a broken spelling
/// is: a word or a name that exists may be what somebody else really said. A name that only gained
/// its letter marks is worth it too (#5716): nobody can say a mark.
package enum ScreenNameLearning {
  /// False when a word list or the Mac dictionary cannot be asked.
  package static func isWorthSaving(_ pair: ScreenPair, words: ScreenNames.WordKnowledge?) -> Bool {
    guard let words else { return false }
    // #5716: the window showed it as a name, so no word list is asked.
    if let marked = AccentName.markedWords(heard: pair.heard, shown: pair.shown),
      marked.allSatisfy({ $0.heard.first?.isUppercase == true })
    {
      return true
    }
    guard ScreenGivenNames.isAvailable,
      pair.heard.filter(\.isLetter).count >= 3,
      pair.heard.lowercased() != pair.shown.lowercased()
    else { return false }
    return pair.heard.split(whereSeparator: \.isWhitespace).map(String.init).allSatisfy {
      !words.isOrdinary($0) && !ScreenGivenNames.contains($0) && !words.isKnownSpelling($0)
    }
  }

  /// The pairs worth saving, in their order. Off the main actor: each word can be a question to the
  /// Mac dictionary.
  @concurrent package static func worthSaving(
    _ pairs: [ScreenPair], words: @Sendable () -> ScreenNames.WordKnowledge?
  ) async -> [ScreenPair] {
    let words = words()
    return pairs.filter { isWorthSaving($0, words: words) }
  }
}
