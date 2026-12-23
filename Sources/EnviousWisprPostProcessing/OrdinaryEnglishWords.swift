import Foundation

/// The bundled list of ordinary lower-case English words (#5620), asked one question: is this word
/// ordinary English? The spoken-email rule uses it to tell a mailbox name from a word of a sentence.
///
/// The file is sorted ASCII, one word per line. It is memory-mapped and searched as bytes, so
/// nothing is parsed or copied at launch.
struct OrdinaryEnglishWords: Sendable {
  private static let resourceName = "ordinary-words"

  /// The process-wide list, or nil when the resource cannot be read. A caller that gets nil must
  /// take the answer that joins nothing.
  static let shared: OrdinaryEnglishWords? = Bundle.module
    .url(forResource: resourceName, withExtension: "txt")
    .flatMap { OrdinaryEnglishWords(contentsOf: $0) }

  private let bytes: Data

  init?(contentsOf url: URL) {
    guard let data = try? Data(contentsOf: url, options: .alwaysMapped), !data.isEmpty else {
      return nil
    }
    bytes = data
  }

  /// Whether `word`, in any case, is on the list, with or without a trailing possessive.
  func contains(_ word: String) -> Bool {
    let lower = word.lowercased()
    if containsExactly(lower) { return true }
    for possessive in ["'s", "’s"] where lower.hasSuffix(possessive) {
      return containsExactly(String(lower.dropLast(possessive.count)))
    }
    return false
  }

  /// Binary search over the lines of the file.
  private func containsExactly(_ word: String) -> Bool {
    let key = Array(word.utf8)
    guard !key.isEmpty else { return false }
    let newline = UInt8(ascii: "\n")
    return bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
      // `low` and `high` are always line starts (or the end of the file).
      var low = 0
      var high = buffer.count
      while low < high {
        var start = low + (high - low) / 2
        while start > low, buffer[start - 1] != newline { start -= 1 }
        var end = start
        while end < buffer.count, buffer[end] != newline { end += 1 }
        let line = buffer[start..<end]
        if line.elementsEqual(key) { return true }
        if line.lexicographicallyPrecedes(key) {
          low = min(end + 1, buffer.count)
        } else {
          high = start
        }
      }
      return false
    }
  }
}
