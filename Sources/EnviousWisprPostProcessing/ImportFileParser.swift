import EnviousWisprCore
import Foundation
import UniformTypeIdentifiers

/// Why a chosen file could not become import candidates (#1683, PR-U1).
package enum ImportFileError: LocalizedError, Sendable, Equatable {
  case unreadable
  case unsupportedType(String)
  case tooLarge
  case tooManyWords(found: Int, limit: Int)
  case tooManyStoredValues(found: Int, limit: Int)
  case exportedWords(CustomWordsTransferError)
  // Spreadsheet (CSV) refusals (#1698). Each names the physical line the row starts on, which
  // is the row number a spreadsheet shows, so the person can find it. Nothing is imported.
  case csvMalformed(line: Int)
  case csvDuplicateColumn(name: String)
  case csvReplacementConflict
  case csvUnknownColumn(name: String)
  case csvNoWordColumn
  case csvRepeatedHeader(line: Int)
  case csvMissingWord(line: Int)
  case csvTooManyFields(line: Int)
  case csvHeaderlessTooManyColumns(line: Int, header: String)
  case csvSemicolonsUnderOneColumnHeader(line: Int, header: String)
  case csvBadValue(line: Int, column: String)

  package var errorDescription: String? {
    switch self {
    case .unreadable:
      return String(
        localized:
          "That file couldn't be read.",
        comment:
          "Your Words, import: error. The file could not be read.")
    case .tooLarge:
      return String(
        localized:
          "That file is too big to be a word list. Check you picked the right one.",
        comment:
          "Your Words, import: error. The file is too large.")
    case .tooManyWords(_, let limit):
      // Says "more than", never an exact figure. On the text path the count is
      // a stop-sentinel — scanning halts one past the limit rather than
      // counting a file it is going to refuse — so printing it would state a
      // number nobody measured (Codex review, #1683). The associated value is
      // kept for tests and telemetry, which can tell the two cases apart.
      return String(
        localized:
          "That file has more than \(String(limit)) words, which is more than EnviousWispr can import at once. Try splitting it into smaller files.",
        comment:
          "Your Words, import: error. %@ is a large limit (never 1).")
    case .tooManyStoredValues(_, let limit):
      // Distinct from tooManyWords on purpose: this file trips the ceiling on
      // total words PLUS alternate spellings, so reporting it as a word count
      // would state a number the user cannot see anywhere and advise splitting
      // a file whose word count is fine (Codex review, #1683).
      return String(
        localized:
          "That file has more than \(String(limit)) words and alternate spellings combined, which is more than EnviousWispr can import at once.",
        comment:
          "Your Words, import: error. %@ is a large limit (never 1).")
    case .unsupportedType(let name):
      return String(
        localized:
          "EnviousWispr can't read \(name) files yet. Try a file you exported from EnviousWispr, a spreadsheet saved as CSV, or a plain text list.",
        comment:
          "Your Words, import: error. %@ is the file's type, such as a file extension.")
    case .exportedWords(let underlying):
      // The decoder already distinguishes "not ours", "from a newer
      // version", and "damaged"; passing its sentence through keeps the user
      // from being told something less true by a wrapper.
      return underlying.errorDescription
    case .csvMalformed(let line):
      // The same sentence the snippet importer shows for the same scanner failure: one
      // string, one translation, generic to any CSV.
      return SnippetImportSourceError.malformedCSV(line: line).errorDescription
    case .csvDuplicateColumn(let name):
      return String(
        localized:
          "That spreadsheet has two “\(name)” columns. Keep one, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. %@ is a column name such as word or aliases; keep it in English.")
    case .csvReplacementConflict:
      return String(
        localized:
          "That spreadsheet has a “replacement” column and an “aliases” or “self_learning” column. Use one way to list spellings, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. replacement, aliases and self_learning are column names; keep them in English.")
    case .csvUnknownColumn(let name):
      return String(
        localized:
          "That spreadsheet has a “\(CustomWordsImportValidationError.displayable(String(name.prefix(40))))” column EnviousWispr doesn't know. If it holds the right spelling, rename it “replacement”. If it holds your own notes, rename it “notes”. Otherwise delete it, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. %@ is the column's name, or the first value, from the file's first row; replacement and notes are column names, keep them in English.")
    case .csvNoWordColumn:
      return String(
        localized:
          "The first row of that spreadsheet names columns, but none of them is “word”. Add a “word” column, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. word is a column name; keep it in English.")
    case .csvRepeatedHeader(let line):
      return String(
        localized:
          "Line \(String(line)) of that spreadsheet repeats the column names, as if two files were joined. Delete that line, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. %@ is the line number in the file.")
    case .csvMissingWord(let line):
      return String(
        localized:
          "Line \(String(line)) of that spreadsheet has spellings or settings but no word. Add the word or delete the line, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. %@ is the line number in the file.")
    case .csvTooManyFields(let line):
      return String(
        localized:
          "Line \(String(line)) of that spreadsheet has more values than its first row has column names. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. %@ is the line number in the file.")
    case .csvHeaderlessTooManyColumns(let line, let header):
      // `header` uses the file's own separator, so typing it in keeps the file readable.
      return String(
        localized:
          "Line \(String(line)) of that spreadsheet has more than one value, but the file has no first row naming its columns. Add one, such as “\(header)” for a misheard spelling followed by the right word, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file with no header row. The first %@ is the line number; the second is a header row to type, such as word,replacement, shown as it must be typed.")
    case .csvSemicolonsUnderOneColumnHeader(let line, let header):
      return String(
        localized:
          "Line \(String(line)) of that spreadsheet looks like it uses semicolons between columns, but its first row names only one column. Change the first row to “\(header)” for a misheard spelling followed by the right word, then try again. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. The first %@ is the line number; the second is the header row to type instead, such as word;replacement, shown as it must be typed.")
    case .csvBadValue(let line, let column):
      return String(
        localized:
          "Line \(String(line)) of that spreadsheet has a value EnviousWispr can't read in the “\(column)” column. Nothing was imported.",
        comment:
          "Your Words, import: error for a spreadsheet (CSV) file. The first %@ is the line number, the second a column name such as priority; keep the column name in English.")
    }
  }
}

/// One file format the picker can read.
///
/// A registry rather than a switch so CSV (and later Excel) is a pure addition:
/// a new conformer and one registry entry, with nothing existing rewritten.
/// That seam is the reason the plan asked for a registry at all, and it stays
/// even though v1 registers only two formats.
package protocol ImportFileParser: Sendable {
  /// Stable identifier carried in the import batch for source attribution.
  /// No consumer reads it today (#2052).
  var identifier: String { get }
  /// What the user sees.
  var displayName: String { get }
  /// Content types this parser claims. Used ONLY to populate the open panel.
  var contentTypes: [UTType] { get }
  /// Filename extensions this parser claims, lowercased and without the dot.
  ///
  /// Dispatch reads THIS, not `contentTypes`, so routing never depends on
  /// Launch Services resolving an extension to the same static `UTType`. In a
  /// restricted environment it resolves to `dyn.*` instead and every supported
  /// upload was rejected before the file was read (Codex review, #1683).
  /// A literal map is also simply less machinery than round-tripping a
  /// filename through system services to get back a fact we already know.
  var fileExtensions: [String] { get }
  /// How many words this format may carry, or nil for "as many as the file
  /// size allows".
  ///
  /// The ceiling exists to bound UNTRUSTED input — a pasted or hand-made list
  /// of unknown provenance. It is a property of the format, not of importing
  /// in general, which is why it lives here rather than at the one call site.
  var maximumCandidates: Int? { get }
  /// How many BYTES a file of this format may be.
  ///
  /// Same reasoning as the word ceiling, and it has to move with it: capping
  /// the words but not the bytes left the identical round-trip hole one layer
  /// down, since the byte check runs BEFORE the parser is consulted.
  var maximumBytes: Int { get }
  /// Whether words newly added from this format should enter the bulk-import
  /// enrichment queue (#1701 Chunk 2). Defaults `true` — every format opts
  /// out deliberately, with a stated reason. Read off the matched parser by
  /// `FileImportSource.loadRawCandidates()` and carried as a batch-level flag
  /// (never per-candidate — `CustomWordsImportCandidate` deliberately cannot
  /// carry provenance, and one Upload conformer serves multiple parsers, so
  /// this is the correct, and only, seam for the decision).
  var enrichmentEligible: Bool { get }
  func parse(data: Data) throws -> [CustomWordsImportCandidate]
}

extension ImportFileParser {
  /// Formats default to the shared ceilings; a format opts out deliberately.
  package var maximumCandidates: Int? { CustomWordsImportLimits.maximumCandidates }
  package var maximumBytes: Int { CustomWordsImportLimits.maximumImportFileBytes }
  package var enrichmentEligible: Bool { true }
}

/// The file EnviousWispr itself exports.
///
/// Deliberately not called a "backup": the product has two ideas, import and
/// export, and naming the exported file a third thing invented a concept the
/// user never asked for (founder, 2026-07-19). Without this parser an export
/// could be produced but never read back, which would make Export a promise
/// the app could not keep.
package struct ExportedWordsFileParser: ImportFileParser {
  package let identifier = "exported-words"
  package let displayName = "EnviousWispr words file"
  package let contentTypes: [UTType] = [.json]
  package let fileExtensions = ["json"]

  /// No word ceiling, because this file is the user's OWN library coming home.
  ///
  /// Nothing caps how many words a library may accumulate — contacts import
  /// and hand-added terms both grow it freely — so the shared ceiling made the
  /// app able to WRITE a file it would then refuse to read, advising the user
  /// to split a JSON file by hand (cloud review, #1683). An export you cannot
  /// import is not an export.
  ///
  /// The byte ceiling moves with it, for the same reason: capping the words
  /// but not the bytes left the identical hole one layer down, since the size
  /// check runs BEFORE the parser is consulted (cloud review, #1683). Fixing
  /// the word count alone was a fix to the instance, not to the rule.
  ///
  /// Raised, NOT removed. The "this is an EnviousWispr export" marker is
  /// self-declared and unsigned, so treating it as a licence for an unbounded
  /// candidate set trusts a claim anyone can make: a crafted 64 MB file could
  /// otherwise produce hundreds of thousands of rows and hang the review
  /// screen (Codex review, #1683). A ceiling far above any real library still
  /// keeps the round trip whole while giving a hostile file a known worst
  /// case.
  package let maximumCandidates: Int? = CustomWordsImportLimits.maximumExportedCandidates
  package let maximumBytes = CustomWordsImportLimits.maximumExportedFileBytes

  /// The user's own backup restore is already as complete as it will ever
  /// get — whatever aliases it carries are what a prior enrichment run (or
  /// hand-tuning) already produced. Re-enriching it would spend a model call
  /// improving data this parser's own doc comment above says needs no
  /// improving (#1701 Chunk 2). The sole override in this protocol; every
  /// other parser inherits `true` unless it states an equally explicit reason.
  package let enrichmentEligible = false

  package init() {}

  package func parse(data: Data) throws -> [CustomWordsImportCandidate] {
    do {
      let document = try CustomWordsTransferDocument(data: data)
      // Checked on the DECODED count, before expanding into candidates and
      // minting a UUID for each. Checking afterwards spends the CPU and memory
      // the ceiling exists to save — the same parse-then-check shape already
      // fixed on the plain-text side, which is why both parsers now bound
      // their own output (Codex review, #1683).
      let ceiling = CustomWordsImportLimits.maximumExportedCandidates
      guard document.words.count <= ceiling else {
        throw ImportFileError.tooManyWords(found: document.words.count, limit: ceiling)
      }
      // Words are one dimension; the work is proportional to the total stored
      // SURFACE. Few words carrying millions of aliases fits under both the
      // word and byte ceilings and still floods validation, comparison, and
      // the collision index (Codex review, #1683).
      let surface = document.words.reduce(0) { $0 + 1 + $1.aliases.count }
      let surfaceCeiling = CustomWordsImportLimits.maximumExportedStoredValues
      guard surface <= surfaceCeiling else {
        throw ImportFileError.tooManyStoredValues(found: surface, limit: surfaceCeiling)
      }
      return try document.candidatesForImport()
    } catch let error as CustomWordsTransferError {
      throw ImportFileError.exportedWords(error)
    }
  }
}

/// A plain list of words.
///
/// Deliberately the SAME parser the Paste screen uses, not a second
/// implementation: a word list is a word list whether it was typed into a box
/// or saved to a file, and two parsers would eventually disagree about what
/// "C++" or "Envious Labs" means.
package struct PlainTextImportFileParser: ImportFileParser {
  package let identifier = "plain-text"
  package let displayName = "Plain text"
  package let contentTypes: [UTType] = [.plainText, .utf8PlainText, .text]
  /// Deliberately NOT csv/tsv: those conform to plain text but a comma is a
  /// COLUMN separator there, so the plain-text parser would read one row as
  /// several words, header included.
  package let fileExtensions = ["txt", "text", "md", "list"]

  package init() {}

  package func parse(data: Data) throws -> [CustomWordsImportCandidate] {
    guard let text = Self.decode(data) else { throw ImportFileError.unreadable }
    // Bounded at the parse itself, so a huge list is refused without first
    // building every entry (Codex review, #1683).
    return try PasteWordsParser.parse(
      text, limit: CustomWordsImportLimits.maximumCandidates
    ).map { CustomWordsImportCandidate(canonical: $0) }
  }

  /// Turns file bytes into text, or refuses.
  ///
  /// Only two things are trusted: a byte-order mark, which NAMES its encoding,
  /// and UTF-8, which fails loudly when the bytes are not UTF-8. Everything
  /// else is a guess, and four review rounds were spent learning that guesses
  /// here corrupt data quietly (cloud reviews, #1683):
  ///
  ///  - Latin-1 cannot fail, so as a fallback it is a catch-all that turned
  ///    UTF-16 into `ÿþK\0u\0…` and imported it as words.
  ///  - Trying each encoding and keeping what "looks like text" picks the
  ///    WRONG one confidently: `Beyoncé\nJalapeño` read as UTF-16 decodes to
  ///    敂潹据૩慊慬数濱 — real letters, no symbols.
  ///  - Inferring byte order from where the NUL bytes fall is not proof
  ///    either: UTF-16LE `一` is `00 4E`, indistinguishable from big-endian
  ///    `N`.
  ///
  /// That last one is not a bug to fix, it is the shape of the problem: with
  /// no mark, BOTH byte orders decode to something for ANY even-length input,
  /// so no evidence in the bytes can settle it. So unmarked UTF-16 is refused
  /// rather than guessed at. Real UTF-16 writers emit a mark — that is what it
  /// is for — and refusing a file beats silently importing the wrong word.
  ///
  /// There is deliberately NO legacy fallback. Latin-1 cannot fail — every
  /// byte is a valid Latin-1 character — so as a last resort it is not a
  /// fallback at all but a catch-all that renames "I could not read this" to
  /// a confident wrong answer. It let `qg¬N` through as a word, and a
  /// "does it look like words" guard only narrowed which wrong answers
  /// survived: a Windows-1252 or mixed-encoding file still lands as plausible
  /// mojibake (Codex import taxonomy audit, #1683 — class C01).
  ///
  /// So the supported set is exactly what can be known: UTF-8, and UTF-16 or
  /// UTF-8 carrying a byte-order mark. Anything else is refused. If a real
  /// legacy list ever needs importing, the answer is an explicit user choice
  /// of encoding — evidence from the person who has it — not a guess.
  static func decode(_ data: Data) -> String? {
    // A recognised mark is AUTHORITATIVE: if it says UTF-16 and the bytes then
    // fail to decode, the file is broken, not secretly something else. Falling
    // through on failure re-created the bug the alignment check was added to
    // fix — `[FF FE E9]` is a truncated UTF-16 file, and Latin-1 turned it
    // into the plausible-looking word `ÿþé` (Codex review, #1683).
    // Decoders strip the mark themselves, so what comes back here is already
    // clean. Stripping again at this level read as if it were the only place
    // it happened — a reviewer took the redundant call for the real one and
    // reported valid UTF-16 as broken. One stripping site, no ambiguity.
    if hasByteOrderMark(data) {
      guard let marked = decodeUsingByteOrderMark(data),
        CustomWordsImportTextPolicy.isPlausiblyText(marked)
      else { return nil }
      return marked
    }
    guard let utf8 = String(data: data, encoding: .utf8),
      CustomWordsImportTextPolicy.isPlausiblyText(utf8)
    else { return nil }
    return utf8
  }

  private static func hasByteOrderMark(_ data: Data) -> Bool {
    let bom = Array(data.prefix(3))
    return bom.starts(with: [0xFF, 0xFE]) || bom.starts(with: [0xFE, 0xFF])
      || bom.starts(with: [0xEF, 0xBB, 0xBF])
  }

  private static func decodeUsingByteOrderMark(_ data: Data) -> String? {
    let bom = Array(data.prefix(3))
    if bom.starts(with: [0xFF, 0xFE]) {
      return decodeUTF16(data, as: .utf16LittleEndian)
    }
    if bom.starts(with: [0xFE, 0xFF]) {
      return decodeUTF16(data, as: .utf16BigEndian)
    }
    if bom.starts(with: [0xEF, 0xBB, 0xBF]) {
      return String(data: data, encoding: .utf8).map(strippingBOM)
    }
    return nil
  }

  /// UTF-16 needs an even byte count, and Foundation does NOT enforce it: a
  /// partially written file with a dangling byte decodes silently to its
  /// prefix, so a truncated list imported as if complete (Codex review,
  /// #1683). Same principle as reading to EOF rather than trusting one read —
  /// a partial answer must be recognisable as partial.
  private static func decodeUTF16(_ data: Data, as encoding: String.Encoding) -> String? {
    guard data.count.isMultiple(of: 2) else { return nil }
    return String(data: data, encoding: encoding).map(strippingBOM)
  }

  /// The mark itself is metadata, not a character the user typed. Left in, it
  /// rides along on the first word and imports as a different term than the
  /// same word further down the file.
  private static func strippingBOM(_ text: String) -> String {
    text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
  }
}

/// Chooses a parser for a file and runs it.
package struct ImportFileRegistry: Sendable {
  package let parsers: [any ImportFileParser]

  /// The file we author ourselves, a plain word list, and a spreadsheet (#1698). CSV was
  /// held back until the quoted-field question was settled: it reuses the snippet importer's
  /// hand-rolled RFC 4180 scanner rather than a dependency (decision 2026-10-04 on #1698).
  package static let v1 = ImportFileRegistry(
    parsers: [ExportedWordsFileParser(), PlainTextImportFileParser(), CSVWordsImportFileParser()])

  package init(parsers: [any ImportFileParser]) {
    self.parsers = parsers
  }

  /// Content types for the open panel, built from the registered EXTENSIONS
  /// as well as the declared types.
  ///
  /// Declared types alone could hide a file the registry actually accepts: on
  /// a system where `.list` resolves to an unregistered dynamic type it
  /// conforms to no generic text type, so the panel greyed out a file the
  /// parser claims (Codex review, #1683). Routing still reads extensions only;
  /// this is the panel's view of the same set.
  package var acceptedContentTypes: [UTType] {
    let declared = parsers.flatMap(\.contentTypes)
    let fromExtensions =
      parsers
      .flatMap(\.fileExtensions)
      .compactMap { UTType(filenameExtension: $0) }
    var seen = Set<UTType>()
    return (declared + fromExtensions).filter { seen.insert($0).inserted }
  }

  package func parser(for url: URL) -> (any ImportFileParser)? {
    // Matched on the extension itself. EXACT membership, deliberately not
    // UTType conformance: csv and tsv conform to plain text, so a conformance
    // match handed a spreadsheet to the plain-text parser and one row of
    // `canonical,alias,category` imported as THREE words, header included.
    // Unclaimed extensions are refused, which is what keeps that structural.
    let ext = url.pathExtension.lowercased()
    guard !ext.isEmpty else { return nil }
    return parsers.first { $0.fileExtensions.contains(ext) }
  }
}

/// Reads a user-chosen file and turns it into a batch.
package struct FileImportSource: CustomWordsImportSource {
  /// Shared with every other import source, so no door has a different limit.
  package static var maximumCandidates: Int { CustomWordsImportLimits.maximumCandidates }

  private let url: URL
  private let registry: ImportFileRegistry

  package init(url: URL, registry: ImportFileRegistry = .v1) {
    self.url = url
    self.registry = registry
  }

  /// `@concurrent` so reading and parsing always leave the caller's actor.
  /// The import model is `@MainActor`, and a plain `async` witness would
  /// inherit that isolation — a large, network-mounted, or cloud-backed file
  /// would then freeze the settings window while it was read (code review).
  @concurrent package func loadRawCandidates() async throws -> CustomWordsImportBatch {
    guard let parser = registry.parser(for: url) else {
      let name = url.pathExtension.isEmpty ? "those" : ".\(url.pathExtension.lowercased())"
      throw ImportFileError.unsupportedType(name)
    }

    try Task.checkCancellation()

    // Bound the READ itself, rather than checking the size and then reading
    // separately, and loop to EOF rather than trusting one read: both properties
    // are owned by `BoundedFileRead` (#2997), which returns whatever it read up to
    // one byte past the ceiling and leaves "too big" to this site. Cancellation
    // between short reads passes through unchanged; only the reader's own
    // failures become `.unreadable`.
    let data: Data
    do {
      data = try BoundedFileRead.read(at: url, ceiling: parser.maximumBytes)
    } catch is BoundedFileRead.Failure {
      throw ImportFileError.unreadable
    }
    guard data.count <= parser.maximumBytes else {
      throw ImportFileError.tooLarge
    }

    try Task.checkCancellation()

    let candidates = try parser.parse(data: data)
    if let ceiling = parser.maximumCandidates, candidates.count > ceiling {
      throw ImportFileError.tooManyWords(found: candidates.count, limit: ceiling)
    }

    return CustomWordsImportBatch(
      sourceID: parser.identifier,
      sourceDisplayName: parser.displayName,
      candidates: candidates,
      enrichmentEligible: parser.enrichmentEligible
    )
  }
}
