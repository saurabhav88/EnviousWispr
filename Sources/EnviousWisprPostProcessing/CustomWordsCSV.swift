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
    /// Every spelling of the word, in order. Each is a Hard swap unless `self_learning` names it.
    case aliases
    /// Which spellings are Self-Learning (founder naming, #5075): the on-device check decides in
    /// context before changing them. Stored as `CustomWord.learnedAliases`. A spelling named here
    /// but missing from `aliases` is added too. Without this column a CSV round trip would
    /// quietly turn every Self-Learning spelling into a Hard swap.
    case selfLearning = "self_learning"
    /// `true` when Self-Learning created the whole word from an edit (`CustomWord.learnedAt`),
    /// which makes EVERY spelling of it Self-Learning, including case variants that
    /// `self_learning` alone cannot keep (persistence keeps one mark per spelling key). The
    /// date is not carried; import stamps the import time, and nothing reads the date itself.
    case selfLearningWord = "self_learning_word"
    case replacement
    case category
    case caseSensitive = "case_sensitive"
    case forceReplace = "force_replace"
    case priority
    case strictness
  }

  /// What the export writes, in this order: the columns a person edits come first.
  static let exportColumns: [Column] = [
    .word, .aliases, .selfLearning, .selfLearningWord, .category, .caseSensitive, .forceReplace,
    .priority, .strictness,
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
  /// Escapes by Unicode SCALAR, as the reader splits: a `;` followed by a combining mark is one
  /// Character to Swift, so a Character-level replace would miss it and the reader would still
  /// split there.
  static func encodeList(_ values: [String]) -> String {
    values.map { value in
      var out = String.UnicodeScalarView()
      for scalar in value.unicodeScalars {
        if scalar == "\\" || scalar == ";" { out.append("\\") }
        out.append(scalar)
      }
      return String(out)
    }.joined(separator: ";")
  }

  /// Splits on unescaped `;`, undoes `\\` and `\;`, keeps any other `\x` as typed (a Windows
  /// path in a hand-made file), trims each piece and drops empty ones.
  static func decodeList(_ cell: String) throws -> [String] {
    var values: [String] = []
    var current = ""
    var iterator = cell.unicodeScalars.makeIterator()
    let ceiling = CustomWordsImportLimits.maximumExportedStoredValues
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
        // One cell can never hold more spellings than a whole export may.
        if values.count > ceiling {
          throw ImportFileError.tooManyStoredValues(found: values.count, limit: ceiling)
        }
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
  /// By Unicode scalar, for the same reason as `encodeList`.
  static func quoted(_ cell: String) -> String {
    var out = String.UnicodeScalarView()
    out.append("\"")
    for scalar in cell.unicodeScalars {
      if scalar == "\"" { out.append("\"") }
      out.append(scalar)
    }
    out.append("\"")
    return String(out)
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
      // `aliases` lists EVERY spelling in stored order, because order matters to the corrector
      // (the first spelling owns a shared no-space form); `self_learning` marks which of them
      // are Self-Learning.
      // `CustomWord.isCheckerOnly(alias:)`'s rule, with the learned list looked up as a set so a
      // word with thousands of spellings encodes in linear time.
      let learned = word.learnedAliasKeys
      let selfLearning = word.learnedAt != nil ? word.aliases : word.aliases.filter {
        learned.contains(CustomWord.persistedSpellingKey($0))
      }
      let cells = [
        word.canonical,
        encodeList(word.aliases),
        encodeList(selfLearning),
        String(word.learnedAt != nil),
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
    guard let decoded = PlainTextImportFileParser.decode(data) else {
      throw ImportFileError.unreadable
    }
    let (text, declared) = Self.removingSeparatorDeclaration(decoded)
    let delimiter = declared ?? Self.delimiter(of: text)
    var reader = Reader(delimiter: delimiter)
    do {
      // A real row has at most our nine columns plus a few notes; the bound stops a crafted
      // row of millions of empty cells while the scanner reads it, not after.
      try SnippetCSVParser.scanWithLines(text, delimiter: delimiter, maximumFields: 256) {
        cells, _, line, quoted in
        try reader.read(cells, quoted: quoted, line: line)
      }
    } catch SnippetImportSourceError.malformedCSV(let line) {
      throw ImportFileError.csvMalformed(line: line)
    } catch let tooMany as SnippetCSVParser.TooManyFields {
      throw ImportFileError.csvTooManyFields(line: tooMany.line)
    }
    return reader.finished()
  }

  /// Excel's `sep=,` / `sep=;` first line declares the separator. It is used, and blanked (its
  /// line break kept, so later line numbers stay true) so it is never read as a word.
  private static func removingSeparatorDeclaration(_ text: String) -> (String, Unicode.Scalar?) {
    // The CSV reader's line breaks only: LF, CR, and CRLF (one Swift Character). Not
    // `isNewline`, which also matches U+2028 and friends that the reader keeps as text.
    let firstLineEnd =
      text.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) ?? text.endIndex
    let firstLine = text[..<firstLineEnd].trimmingCharacters(in: .whitespaces)
      .replacingOccurrences(of: "\u{FEFF}", with: "")
    guard firstLine.lowercased().hasPrefix("sep="), firstLine.unicodeScalars.count == 5,
      let separator = firstLine.unicodeScalars.last, separator == "," || separator == ";"
    else { return (text, nil) }
    return (String(text[firstLineEnd...]), separator)
  }

  private struct FirstRecord: Error { let cells: [String] }

  /// `;` only when the first non-blank record, read with `;`, is a header: two or more cells,
  /// one of them a column name (the file Excel saves as "CSV" where the decimal mark is a
  /// comma). Otherwise `,`. The header is the only evidence that settles it: a headerless line
  /// such as `Acme;` reads validly both ways, so it never switches the file to `;`.
  private static func delimiter(of text: String) -> Unicode.Scalar {
    do {
      try SnippetCSVParser.scanWithLines(text, delimiter: ";", maximumFields: 256) {
        cells, _, _, _ in
        let trimmed = cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if trimmed.contains(where: { !$0.isEmpty }) { throw FirstRecord(cells: trimmed) }
      }
    } catch let first as FirstRecord {
      let namesAColumn = first.cells.contains {
        CustomWordsCSV.column(forHeader: $0) != nil || CustomWordsCSV.isNoteColumn($0)
      }
      return first.cells.count > 1 && namesAColumn ? ";" : ","
    } catch {
      return ","  // the real scan reports a malformed or oversized record with its line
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

    let delimiter: Unicode.Scalar
    private var mode = Mode.undecided

    init(delimiter: Unicode.Scalar) { self.delimiter = delimiter }
    private(set) var candidates: [CustomWordsImportCandidate] = []
    private var storedValues = 0
    /// Per word (persistence key): the rows that said `self_learning_word` true, and whether
    /// any row of the same word did not. Kept to settle disagreement after the scan.
    private var learnedWordRows: [String: [Int]] = [:]
    private var plainWordKeys = Set<String>()

    /// The candidates, with one disagreement settled: when rows of the same word disagree on
    /// `self_learning_word` (two exports combined), the word is NOT marked learned as a whole,
    /// because the word-level flag would turn the other rows' Hard swaps Self-Learning when the
    /// rows merge. Each true row already lists all its spellings as Self-Learning, so its own
    /// spellings stay checked.
    func finished() -> [CustomWordsImportCandidate] {
      var out = candidates
      for (key, rows) in learnedWordRows where plainWordKeys.contains(key) {
        for row in rows { out[row].learnedAt = .unspecified }
      }
      return out
    }

    mutating func read(_ cells: [String], quoted: [Bool], line: Int) throws {
      if candidates.count.isMultiple(of: 1_000) { try Task.checkCancellation() }
      let trimmed = cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      // A quote anywhere in an UNQUOTED field (` "Claude, Jr."`, `ACME "Labs, Inc."`) is not
      // quoting to the scanner, so a comma inside it split the value. RFC 4180 allows quotes
      // only in quoted fields; the words import refuses the row as malformed rather than
      // store half a name. (Snippets keep their literal-quote reading.)
      if trimmed.indices.contains(where: {
        trimmed[$0].unicodeScalars.contains("\"") && !($0 < quoted.count && quoted[$0])
      }) {
        throw ImportFileError.csvMalformed(line: line)
      }
      // A blank line, or a row of empty cells a spreadsheet wrote, is nothing.
      if trimmed.allSatisfy(\.isEmpty) { return }
      switch mode {
      case .undecided:
        // No guessing (code-design-rules.md RULE: parse-structured-input-dont-regex-and-iterate:
        // ambiguous input is refused). A first row naming ANY column we recognise is a header
        // and must be a complete, readable one. A first row naming none means no header, and
        // then every row must be a single word: a two-column file without a header cannot say
        // which column is the right word (`canonical,alias` and Wispr Flow's
        // `misheard,right` look the same), so it is refused with the header to add.
        if Self.isHeaderRow(trimmed) {
          mode = try Self.header(trimmed)
          headerCells = trimmed
          return
        }
        mode = .headerless
        try readHeaderless(trimmed, quoted: quoted, line: line)
      case .header(let columns):
        try refuseRepeatedHeader(trimmed, line: line)
        try readWithHeader(trimmed, columns: columns, quoted: quoted, line: line)
      case .headerless:
        try readHeaderless(trimmed, quoted: quoted, line: line)
      }
    }

    // The header row as written, kept to refuse a value under a column with no name and to
    // recognise the same header repeated further down.
    private var headerCells: [String] = []

    /// A row of ONE cell is a header only when it is exactly `word` or `term`, as every app that
    /// writes such a file spells it: a capitalised "Word" (Microsoft Word) at the top of a
    /// plain list is a word. A row with several cells, padding included (`Word;`), is a header
    /// if any names a column, the same rule the delimiter choice uses.
    private static func isHeaderRow(_ cells: [String]) -> Bool {
      if cells.count == 1 { return cells[0] == "word" || cells[0] == "term" }
      return cells.contains(where: isColumnName)
    }

    private static func isColumnName(_ cell: String) -> Bool {
      CustomWordsCSV.column(forHeader: cell) != nil || CustomWordsCSV.isNoteColumn(cell)
    }

    /// A later row of two or more cells that repeats the header's own text, cell for cell and
    /// ignoring case, is the header again (two files joined into one, `Word,Replacement` under
    /// `word,replacement`). Read as data it would store `Replacement` as a word with `Word` as
    /// its spelling, so it is refused with its line. Text, never column-name matching, so
    /// entries such as `Word,category` or `Term,Notes` under `term,note` stay data.
    private func refuseRepeatedHeader(_ cells: [String], line: Int) throws {
      // Every named header position must match and nothing else may be filled, so a real row
      // that happens to equal part of the header (`word,aliases` under
      // `word,aliases,category`) stays data.
      let named = headerCells.indices.filter { !headerCells[$0].isEmpty }
      let filled = cells.indices.filter { !cells[$0].isEmpty }
      let repeats =
        named.count >= 2 && filled == named
        && named.allSatisfy { cells[$0].lowercased() == headerCells[$0].lowercased() }
      if repeats { throw ImportFileError.csvRepeatedHeader(line: line) }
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

    private mutating func readHeaderless(_ cells: [String], quoted: [Bool], line: Int) throws {
      // Blank trailing cells are spreadsheet padding; a second value needs a header row.
      if cells.dropFirst().contains(where: { !$0.isEmpty }) {
        throw ImportFileError.csvHeaderlessTooManyColumns(
          line: line, header: "word" + String(delimiter) + "replacement")
      }
      guard !cells[0].isEmpty else { throw ImportFileError.csvMissingWord(line: line) }
      try refuseHiddenSemicolonColumns(
        cells[0], quoted: quoted.first ?? false, line: line, hasHeader: false)
      try append(CustomWordsImportCandidate(canonical: cells[0]))
    }

    /// In a comma file whose rows are single values, an unquoted `;` most likely separates
    /// columns that the first line could not reveal (`Claude` then `clawed;Cloud`, or `Acme;`).
    /// Taking it as one word could merge two columns, so the row is refused with the semicolon
    /// header to add. A quoted value (`"A;B"`) is one field by construction and stays; padding
    /// cells beside it (`clawed;Claude,`) do not count as quoting.
    /// With a one-column header the advice is to REPLACE that row, not add another, or the old
    /// heading would import as a word.
    private func refuseHiddenSemicolonColumns(
      _ value: String, quoted: Bool, line: Int, hasHeader: Bool
    ) throws {
      guard delimiter == ",", !quoted, value.unicodeScalars.contains(";") else { return }
      if hasHeader {
        throw ImportFileError.csvSemicolonsUnderOneColumnHeader(
          line: line, header: "word;replacement")
      }
      throw ImportFileError.csvHeaderlessTooManyColumns(line: line, header: "word;replacement")
    }

    private mutating func readWithHeader(
      _ cells: [String], columns: [CustomWordsCSV.Column: Int], quoted: [Bool], line: Int
    ) throws {
      // A value beyond the header, or under a header cell left blank (a cleared column
      // name), belongs to no column: ignoring it could drop the right word.
      if cells.indices.contains(where: {
        !cells[$0].isEmpty && ($0 >= headerCells.count || headerCells[$0].isEmpty)
      }) {
        throw ImportFileError.csvTooManyFields(line: line)
      }
      func cell(_ column: CustomWordsCSV.Column) -> String {
        guard let index = columns[column], index < cells.count else { return "" }
        return cells[index]
      }
      let word = cell(.word)
      // The header names one column (notes count as named), so a semicolon may be a column
      // separator the header did not declare.
      if headerCells.filter({ !$0.isEmpty }).count == 1 {
        let wordIndex = columns[.word] ?? 0
        try refuseHiddenSemicolonColumns(
          word, quoted: wordIndex < quoted.count && quoted[wordIndex], line: line,
          hasHeader: true)
      }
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
      let listed = replacement.isEmpty ? try CustomWordsCSV.decodeList(cell(.aliases)) : [word]
      // `aliases` keeps its order; a Self-Learning spelling not listed there is added after it.
      // Exact duplicates only. Case variants stay, exactly as the JSON door passes them, and
      // persistence then marks every spelling whose key (trim, lowercase) is Self-Learning.
      var learnedSeen = Set<String>()
      let selfLearning = try CustomWordsCSV.decodeList(cell(.selfLearning))
        .filter { learnedSeen.insert($0).inserted }
      var seen = Set<String>()
      let spellings = (listed + selfLearning).filter { seen.insert($0).inserted }
      // A whole learned word makes every spelling Self-Learning; say so per spelling too, so the
      // row stays right if a disagreeing row of the same word drops the word-level flag.
      let learnedWord =
        try Self.boolean(cell(.selfLearningWord), column: .selfLearningWord, line: line)
        == .supplied(true)
      let checked = learnedWord ? spellings : selfLearning
      let key = CustomWordsImportCompareEngine.persistenceKey(canonical)
      if learnedWord {
        learnedWordRows[key, default: []].append(candidates.count)
      } else {
        plainWordKeys.insert(key)
      }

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
          learnedAliases: checked.isEmpty ? .unspecified : .supplied(checked),
          learnedAt: learnedWord ? .supplied(Date()) : .unspecified))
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
