import EnviousWisprCore
import Foundation
import UniformTypeIdentifiers

/// The Custom Words spreadsheet layout (#1698): one layout, read and written by the same code, so
/// a CSV the app exports always imports back (the asymmetry that cost #1683 several rounds).
///
/// Two shapes are read:
///   - OURS, with a header row naming the columns (`word,aliases,self_learning,category,...`),
///     one row per word, spellings joined with `;` inside one cell.
///   - The shape other dictation apps use (Wispr Flow, superwhisper, DictaFlow; survey
///     2026-11-29 on #1698): misheard spelling FIRST, right word SECOND, either headerless
///     (Wispr Flow) or under a `word,replacement` header (superwhisper). A row with only the
///     first value is a plain word. Reading their `word` as OUR `word` would store every
///     misspelling as a dictionary word, which is why `replacement` is a known column.
///
/// The export writes only our shape.
package enum CustomWordsCSV {
  /// Every column the reader understands. Anything else in a header (`note`, `notes`) is
  /// ignored, because people add their own columns in a spreadsheet.
  enum Column: String, CaseIterable, Sendable {
    case word
    case aliases
    /// Self-Learning spellings (founder naming, #5075): the on-device check decides in context
    /// before changing them. Stored as `CustomWord.learnedAliases`. Without this column a CSV
    /// round trip would quietly turn every Self-Learning spelling into a Hard swap.
    case selfLearning = "self_learning"
    case replacement
    case category
    case caseSensitive = "case_sensitive"
    case forceReplace = "force_replace"
    case priority
    case strictness
  }

  /// What the export writes, in this order: the columns a person edits come first.
  static let exportColumns: [Column] = [
    .word, .aliases, .selfLearning, .category, .caseSensitive, .forceReplace, .priority,
    .strictness,
  ]

  /// A header cell, normalised so `Self Learning`, `self-learning` and `SELF_LEARNING` agree.
  /// `term` is DictaFlow's name for the word column.
  static func column(forHeader cell: String) -> Column? {
    let key = headerKey(cell)
    return key == "term" ? .word : Column(rawValue: key)
  }

  /// Note columns people and DictaFlow (`term,note`) add. Never read, but RECOGNISED, so a
  /// header such as `note,term` (DictaFlow's columns swapped) is still known to be a header
  /// rather than read as a misheard spelling and its word.
  static func isNoteColumn(_ cell: String) -> Bool {
    ["note", "notes", "comment", "comments"].contains(headerKey(cell))
  }

  private static func headerKey(_ cell: String) -> String {
    cell.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      .replacingOccurrences(of: " ", with: "_")
      .replacingOccurrences(of: "-", with: "_")
  }

  // MARK: - Spelling lists inside one cell

  /// Joins spellings with `;`, escaping a literal `\` as `\\` and a literal `;` as `\;` so the
  /// split is exact: after escaping, every `\` is doubled and every `;` that is content is
  /// preceded by `\`, so reading left to right has one answer.
  static func encodeList(_ values: [String]) -> String {
    values.map {
      $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;")
    }.joined(separator: ";")
  }

  /// Splits on unescaped `;`, undoes `\\` and `\;`, keeps any other `\x` as typed (a Windows
  /// path in a hand-made file), trims each piece and drops empty ones.
  static func decodeList(_ cell: String) -> [String] {
    var values: [String] = []
    var current = ""
    var iterator = cell.unicodeScalars.makeIterator()
    while let scalar = iterator.next() {
      if scalar == "\\" {
        guard let next = iterator.next() else {
          current.unicodeScalars.append(scalar)
          break
        }
        if next == "\\" || next == ";" {
          current.unicodeScalars.append(next)
        } else {
          current.unicodeScalars.append(scalar)
          current.unicodeScalars.append(next)
        }
      } else if scalar == ";" {
        values.append(current)
        current = ""
      } else {
        current.unicodeScalars.append(scalar)
      }
    }
    values.append(current)
    return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
  }

  // MARK: - Writing

  /// First characters a spreadsheet may run as a formula, ASCII and full-width (OWASP CSV
  /// Injection). A cell starting with one gets a TAB inside its quotes, OWASP's Excel remedy.
  /// Reading needs no matching step: a stored value can never start with a TAB, and the reader
  /// trims every value, so the marker cannot collide with real content.
  static let formulaTriggers: Set<Unicode.Scalar> = [
    "=", "+", "-", "@", "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}",
  ]

  static func protectedCell(_ value: String) -> String {
    guard let first = value.unicodeScalars.first, formulaTriggers.contains(first) else {
      return value
    }
    return "\t" + value
  }

  /// Every field quoted, `"` doubled (RFC 4180 rules 6 and 7).
  static func quoted(_ cell: String) -> String {
    "\"" + cell.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }

  /// `loose` and `strict` for the editor's two named values, blank for Standard (nil), and the
  /// raw number for any other stored value so nothing is rounded away.
  static func strictnessCell(_ value: Double?) -> String {
    guard let value else { return "" }
    if value == CustomWordStrictness.loose { return "loose" }
    if value == CustomWordStrictness.strict { return "strict" }
    return String(value)
  }

  /// The export bytes: UTF-8 with a byte-order mark (so Excel opens it as UTF-8), CRLF line
  /// ends, every field quoted.
  package static func encoded(words: [CustomWord]) -> Data {
    var lines = [exportColumns.map { quoted($0.rawValue) }.joined(separator: ",")]
    lines.reserveCapacity(words.count + 1)
    for word in words {
      let selfLearning = word.aliases.filter { WordCorrector.isCheckerOnly(alias: $0, of: word) }
      let hardSwap = word.aliases.filter { !WordCorrector.isCheckerOnly(alias: $0, of: word) }
      let cells = [
        word.canonical,
        encodeList(hardSwap),
        encodeList(selfLearning),
        word.category.rawValue,
        String(word.caseSensitive),
        String(word.forceReplace),
        String(word.priority),
        strictnessCell(word.minSimilarityOverride),
      ]
      lines.append(cells.map { quoted(protectedCell($0)) }.joined(separator: ","))
    }
    return Data(("\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n").utf8)
  }
}

/// A spreadsheet of words (#1698). Registered by the exact `.csv` extension only: `.csv`
/// conforms to plain text, and handing one to the plain-text parser once imported a single row
/// as three words, header included (#1683).
package struct CSVWordsImportFileParser: ImportFileParser {
  package let identifier = "csv-words"
  package let displayName = "CSV spreadsheet"
  package let contentTypes: [UTType] = [.commaSeparatedText]
  package let fileExtensions = ["csv"]

  /// The same ceilings as our JSON export, not the smaller untrusted-list ones: a CSV the app
  /// exports must always import back, and the export can carry up to these. A hostile file of
  /// this size has the same known worst case as a hostile JSON one.
  package let maximumCandidates: Int? = CustomWordsImportLimits.maximumExportedCandidates
  package let maximumBytes = CustomWordsImportLimits.maximumExportedFileBytes

  package init() {}

  package func parse(data: Data) throws -> [CustomWordsImportCandidate] {
    guard let text = PlainTextImportFileParser.decode(data) else {
      throw ImportFileError.unreadable
    }
    var reader = Reader()
    do {
      let delimiter = try Self.delimiter(of: text)
      try SnippetCSVParser.scanWithLines(text, delimiter: delimiter) { cells, explicit, line in
        try reader.read(cells, explicit: explicit, line: line)
      }
    } catch SnippetImportSourceError.malformedCSV(let line) {
      throw ImportFileError.csvMalformed(line: line)
    }
    return reader.candidates
  }

  private struct FirstRecord: Error { let cells: [String] }

  /// `;` when the first non-blank record, read with commas, is ONE cell holding a `;`: the
  /// file Excel saves as "CSV" where the decimal mark is a comma (Germany, France, Spain...).
  /// Read with commas it would import each whole line as one word. Otherwise `,`. A quoted
  /// `;` (our alias lists) never triggers it, because our files always have several cells.
  private static func delimiter(of text: String) throws -> Unicode.Scalar {
    do {
      try SnippetCSVParser.scanWithLines(text) { cells, _, _ in
        if cells.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
          throw FirstRecord(cells: cells)
        }
      }
    } catch let first as FirstRecord {
      return first.cells.count == 1 && first.cells[0].contains(";") ? ";" : ","
    } catch SnippetImportSourceError.malformedCSV {
      return ","  // the real scan reports it with its line
    }
    return ","
  }

  /// One pass over the records. Decides header or headerless on the first non-blank record and
  /// enforces both ceilings per record, so an oversized file stops early.
  private struct Reader {
    private enum Mode {
      case undecided
      case header([CustomWordsCSV.Column: Int])
      case headerless
    }

    private var mode = Mode.undecided
    private(set) var candidates: [CustomWordsImportCandidate] = []
    private var storedValues = 0

    mutating func read(_ cells: [String], explicit: Bool, line: Int) throws {
      if candidates.count.isMultiple(of: 1_000) { try Task.checkCancellation() }
      let trimmed = cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      // A blank line, or a row of empty cells a spreadsheet wrote, is nothing.
      if trimmed.allSatisfy(\.isEmpty) { return }
      switch mode {
      case .undecided:
        // No guessing (code-design-rules.md RULE: parse-structured-input-dont-regex-and-iterate:
        // ambiguous input is refused). A first row naming ANY column we recognise is a header
        // and must then be a complete, readable one; a first row naming none is the headerless
        // two-column shape. So `correction,word` is refused (unknown column), never read as a
        // misheard spelling and its word, and a headerless list whose first row happens to
        // hold a column name (`clawed,term`) is refused rather than half-read.
        if trimmed.contains(where: Self.isColumnName) {
          mode = try Self.header(trimmed)
          namedColumns = Set(trimmed.indices.filter { !trimmed[$0].isEmpty })
          return
        }
        mode = .headerless
        try readHeaderless(trimmed, line: line)
      case .header(let columns):
        try refuseRepeatedHeader(trimmed, line: line)
        try readWithHeader(trimmed, columns: columns, line: line)
      case .headerless:
        try refuseRepeatedHeader(trimmed, line: line)
        try readHeaderless(trimmed, line: line)
      }
    }

    // The header's column positions, kept so a value under a column with no name is refused.
    private var namedColumns = Set<Int>()

    private static func isColumnName(_ cell: String) -> Bool {
      CustomWordsCSV.column(forHeader: cell) != nil || CustomWordsCSV.isNoteColumn(cell)
    }

    /// A later row of two or more column names, one of them the word column, is a second header
    /// (two files joined into one). Read as data it would store `replacement` as a word with
    /// `word` as its spelling, so it is refused with its line. A single cell is never one: the
    /// word "Word" (Microsoft Word) in a list must stay a word.
    private func refuseRepeatedHeader(_ cells: [String], line: Int) throws {
      let named = cells.filter { !$0.isEmpty }
      if named.count >= 2, named.contains(where: { CustomWordsCSV.column(forHeader: $0) == .word }),
        named.allSatisfy(Self.isColumnName)
      {
        throw ImportFileError.csvRepeatedHeader(line: line)
      }
    }

    private static func header(_ cells: [String]) throws -> Mode {
      var columns: [CustomWordsCSV.Column: Int] = [:]
      for (index, cell) in cells.enumerated() {
        guard let column = CustomWordsCSV.column(forHeader: cell) else { continue }
        guard columns[column] == nil else {
          throw ImportFileError.csvDuplicateColumn(name: column.rawValue)
        }
        columns[column] = index
      }
      if columns[.replacement] != nil, columns[.aliases] != nil || columns[.selfLearning] != nil {
        throw ImportFileError.csvReplacementConflict
      }
      // An unknown column may BE the right spellings under another name (`word,correction`):
      // ignoring it would store every misheard spelling as a word and drop the right one,
      // and a blank spelling column beside it does not settle which it is. So every column is
      // one we read or a note column; anything else is refused by name.
      if let unknown = cells.first(where: { !$0.isEmpty && !Self.isColumnName($0) }) {
        throw ImportFileError.csvUnknownColumn(name: unknown)
      }
      guard columns[.word] != nil else { throw ImportFileError.csvNoWordColumn }
      return .header(columns)
    }

    private mutating func readHeaderless(_ cells: [String], line: Int) throws {
      // Wispr Flow's shape: misheard, right. Blank trailing cells are spreadsheet padding.
      if cells.count > 2, cells[2...].contains(where: { !$0.isEmpty }) {
        throw ImportFileError.csvHeaderlessTooManyColumns(line: line)
      }
      let first = cells[0]
      let second = cells.count > 1 ? cells[1] : ""
      guard !first.isEmpty else { throw ImportFileError.csvMissingWord(line: line) }
      try append(
        second.isEmpty
          ? CustomWordsImportCandidate(canonical: first)
          : CustomWordsImportCandidate(canonical: second, aliases: .supplied([first])))
    }

    private mutating func readWithHeader(
      _ cells: [String], columns: [CustomWordsCSV.Column: Int], line: Int
    ) throws {
      // A value beyond the header, or under a header cell left blank (a cleared column
      // name), belongs to no column: ignoring it could drop the right word.
      if cells.indices.contains(where: { !cells[$0].isEmpty && !namedColumns.contains($0) }) {
        throw ImportFileError.csvTooManyFields(line: line)
      }
      func cell(_ column: CustomWordsCSV.Column) -> String {
        guard let index = columns[column], index < cells.count else { return "" }
        return cells[index]
      }
      let word = cell(.word)
      guard !word.isEmpty else {
        // Only unknown columns filled in (a note on its own) is not a word row.
        if columns.values.contains(where: { $0 < cells.count && !cells[$0].isEmpty }) {
          throw ImportFileError.csvMissingWord(line: line)
        }
        return
      }
      // superwhisper's shape: `word` is what was heard, `replacement` the right word. A blank
      // replacement means `word` is a plain word. The same mapping Smart Import uses for
      // Wispr Flow (`SmartImportSQLiteReader.word(canonical:alias:)`).
      let replacement = cell(.replacement)
      let canonical = replacement.isEmpty ? word : replacement
      let hardSwap = replacement.isEmpty ? CustomWordsCSV.decodeList(cell(.aliases)) : [word]
      // Exact duplicates only. Case variants stay, exactly as the JSON door passes them, and
      // persistence then marks every spelling whose key (trim, lowercase) is Self-Learning.
      var learnedSeen = Set<String>()
      let selfLearning = CustomWordsCSV.decodeList(cell(.selfLearning))
        .filter { learnedSeen.insert($0).inserted }
      var seen = Set<String>()
      let spellings = (hardSwap + selfLearning).filter { seen.insert($0).inserted }

      try append(
        CustomWordsImportCandidate(
          canonical: canonical,
          aliases: spellings.isEmpty ? .unspecified : .supplied(spellings),
          category: WordCategory(rawValue: cell(.category).lowercased()).map { .supplied($0) }
            ?? .unspecified,
          priority: try Self.integer(cell(.priority), column: .priority, line: line),
          forceReplace: try Self.boolean(cell(.forceReplace), column: .forceReplace, line: line),
          caseSensitive: try Self.boolean(
            cell(.caseSensitive), column: .caseSensitive, line: line),
          minSimilarityOverride: try Self.strictness(cell(.strictness), line: line),
          learnedAliases: selfLearning.isEmpty ? .unspecified : .supplied(selfLearning)))
    }

    private mutating func append(_ candidate: CustomWordsImportCandidate) throws {
      let ceiling = CustomWordsImportLimits.maximumExportedCandidates
      guard candidates.count < ceiling else {
        throw ImportFileError.tooManyWords(found: candidates.count + 1, limit: ceiling)
      }
      // One per canonical and one per spelling. Not `candidate.storedValues`, which lists a
      // Self-Learning spelling twice (it sits in `aliases` and `learnedAliases`): counting it
      // twice could refuse a CSV whose library the export just wrote.
      if case .supplied(let spellings) = candidate.aliases {
        storedValues += 1 + spellings.count
      } else {
        storedValues += 1
      }
      let surfaceCeiling = CustomWordsImportLimits.maximumExportedStoredValues
      guard storedValues <= surfaceCeiling else {
        throw ImportFileError.tooManyStoredValues(found: storedValues, limit: surfaceCeiling)
      }
      candidates.append(candidate)
    }

    // MARK: Values. Blank is "no opinion" (`.unspecified`); anything unreadable refuses with
    // its line and column, because a mistyped setting would otherwise change behaviour quietly.

    private static func boolean(
      _ cell: String, column: CustomWordsCSV.Column, line: Int
    ) throws -> CustomWordsImportField<Bool> {
      switch cell.lowercased() {
      case "": return .unspecified
      case "true", "yes", "1": return .supplied(true)
      case "false", "no", "0": return .supplied(false)
      default: throw ImportFileError.csvBadValue(line: line, column: column.rawValue)
      }
    }

    private static func integer(
      _ cell: String, column: CustomWordsCSV.Column, line: Int
    ) throws -> CustomWordsImportField<Int> {
      guard !cell.isEmpty else { return .unspecified }
      guard let value = Int(cell) else {
        throw ImportFileError.csvBadValue(line: line, column: column.rawValue)
      }
      return .supplied(value)
    }

    private static func strictness(_ cell: String, line: Int) throws -> CustomWordsImportField<
      Double?
    > {
      switch cell.lowercased() {
      case "": return .unspecified
      case "loose": return .supplied(CustomWordStrictness.loose)
      case "standard": return .supplied(nil)
      case "strict": return .supplied(CustomWordStrictness.strict)
      default:
        // A decimal comma (0,83) is what a comma-decimal region's spreadsheet writes.
        let number = Double(cell.replacingOccurrences(of: ",", with: "."))
        guard let value = number, value.isFinite, (0...1).contains(value) else {
          throw ImportFileError.csvBadValue(
            line: line, column: CustomWordsCSV.Column.strictness.rawValue)
        }
        return .supplied(value)
      }
    }
  }
}
