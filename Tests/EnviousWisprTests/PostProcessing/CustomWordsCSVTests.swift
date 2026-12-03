import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #1698: the Custom Words spreadsheet. When these fail, a person's dictionary comes back from a
/// CSV with a wrong word stored, a spelling lost, or a Self-Learning spelling turned into a
/// Hard swap.
@Suite("CustomWordsCSV", .tags(.productOutcome))
struct CustomWordsCSVTests {
  private func parse(_ text: String) throws -> [CustomWordsImportCandidate] {
    try CSVWordsImportFileParser().parse(data: Data(text.utf8))
  }

  private func aliases(_ candidate: CustomWordsImportCandidate) -> [String]? {
    if case .supplied(let values) = candidate.aliases { return values }
    return nil
  }

  @Test("an exported spreadsheet imports back with every portable field")
  func roundTrip() throws {
    let words = [
      CustomWord(
        canonical: "Kubernetes",
        aliases: ["k8s", "a;b", #"C:\path"#, "a;\u{0301}b", "\"\u{0301}x"],
        category: .brand,
        priority: 3, forceReplace: true, caseSensitive: true,
        minSimilarityOverride: CustomWordStrictness.loose),
      CustomWord(canonical: "Smith, Jones", minSimilarityOverride: 0.83),
      CustomWord(canonical: #"5" screen"#, minSimilarityOverride: CustomWordStrictness.strict),
      CustomWord(canonical: "=k8s", aliases: ["@handle"]),
      CustomWord(canonical: "東京", category: .domain),
      CustomWord(canonical: "Claude", aliases: ["clod", "Cloud"], learnedAliases: ["clod"]),
      CustomWord(
        canonical: "Tuist", aliases: ["twist", "Twist"], learnedAt: Date(timeIntervalSince1970: 1)),
    ]
    let data = CustomWordsCSV.encoded(words: words)
    let text = try #require(String(data: data, encoding: .utf8))
    #expect(data.starts(with: [0xEF, 0xBB, 0xBF]), "a byte-order mark, so Excel reads UTF-8")
    #expect(text.contains("\"word\",\"aliases\",\"self_learning\""))
    #expect(text.contains("\"\t=k8s\""), "a formula-leading cell is marked with a TAB")

    let back = try CSVWordsImportFileParser().parse(data: data)
    #expect(back.count == words.count)
    for (word, candidate) in zip(words, back) {
      #expect(candidate.canonical == word.canonical)
      #expect((aliases(candidate) ?? []) == word.aliases, "order matters to the corrector")
      #expect(candidate.category == .supplied(word.category))
      #expect(candidate.priority == .supplied(word.priority))
      #expect(candidate.forceReplace == .supplied(word.forceReplace))
      #expect(candidate.caseSensitive == .supplied(word.caseSensitive))
      let strictness: CustomWordsImportField<Double?> =
        word.minSimilarityOverride == nil ? .unspecified : .supplied(word.minSimilarityOverride)
      #expect(candidate.minSimilarityOverride == strictness)
      let selfLearning = word.aliases.filter { word.isCheckerOnly(alias: $0) }
      #expect(
        candidate.learnedAliases == (selfLearning.isEmpty ? .unspecified : .supplied(selfLearning)))
      #expect(
        (candidate.learnedAt != .unspecified) == (word.learnedAt != nil), "word-level Self-Learning"
      )
    }
  }

  @Test("other apps' two-column files store the right word, never the misspelling")
  func rivalShapes() throws {
    // A plain list needs no header; blank trailing cells are padding. A capitalised "Word"
    // on top is Microsoft Word, not a header.
    #expect(try parse("Kubernetes\ngithub,\n").map(\.canonical) == ["Kubernetes", "github"])
    #expect(try parse("Word\nClaude\n").map(\.canonical) == ["Word", "Claude"])
    #expect(try parse("word\n\"A;B\"\n").map(\.canonical) == ["A;B"], "quoted: one field")
    #expect(try parse("word,notes\nAcme; Labs,Company\n").map(\.canonical) == ["Acme; Labs"])
    #expect(try parse("Word;\nAcme;\n").map(\.canonical) == ["Acme"], "a padded heading")
    #expect(try parse("sep=,\nword\nClaude\n").map(\.canonical) == ["Claude"], "Excel's sep= line")
    // Windows line ends: Swift reads "\r\n" as one Character, so the sep= line must still end.
    #expect(try parse("sep=,\r\nword\r\nClaude\r\n").map(\.canonical) == ["Claude"], "sep=, CRLF")
    #expect(
      try parse("sep=;\r\nword;notes\r\nAcme, Labs;Company\r\n").map(\.canonical) == ["Acme, Labs"],
      "sep=; CRLF")
    // U+2028 is text to the CSV reader, so it does not end the sep= line: no declaration.
    #expect(
      try parse("sep=,\u{2028}\r\nClaude\r\n").map(\.canonical) == ["sep=", "Claude"],
      "U+2028 is not a line break")
    // superwhisper: `word` is what was heard; a blank replacement is a plain word.
    let superwhisper = try parse("word,replacement\nすーぱーうぃすぱー,Superwhisper\n山田太郎,\n")
    #expect(superwhisper.map(\.canonical) == ["Superwhisper", "山田太郎"])
    #expect(aliases(superwhisper[0]) == ["すーぱーうぃすぱー"])
    // DictaFlow, either column order; the note is never read.
    #expect(try parse("term,note\nEnvious Labs,my company\n").map(\.canonical) == ["Envious Labs"])
    #expect(try parse("note,term\nmy company,Envious Labs\n").map(\.canonical) == ["Envious Labs"])
    // A row that only looks like column names is data unless it repeats the header in place.
    #expect(
      try parse("term,note\nWord,category\nTerm,Notes\n").map(\.canonical) == ["Word", "Term"])
    #expect(try parse("word,aliases,category\nword,aliases\n").map(\.canonical) == ["word"])
  }

  @Test("our header: any order, unknown columns ignored, blank means no opinion")
  func ourHeaderRules() throws {
    let rows = try parse(
      "Notes,category,Word,case_sensitive,strictness,priority\n"
        + "x,Person,Anand,TRUE,standard,\n"
        + ",flavour,Kubernetes,,,\n")
    #expect(rows.map(\.canonical) == ["Anand", "Kubernetes"])
    #expect(rows[0].category == .supplied(.person) && rows[0].caseSensitive == .supplied(true))
    #expect(rows[0].minSimilarityOverride == .supplied(nil) && rows[0].priority == .unspecified)
    #expect(rows[1].category == .unspecified && rows[1].caseSensitive == .unspecified)
    #expect(rows[1].minSimilarityOverride == .unspecified)
  }

  @Test("a spelling in both columns is listed once and is Self-Learning")
  func selfLearningPrecedence() throws {
    let row = try #require(
      try parse("word,aliases,self_learning\nClaude,clod;Cloud,clod;clod\n").first)
    #expect(aliases(row) == ["clod", "Cloud"])
    #expect(row.learnedAliases == .supplied(["clod"]))
  }

  @Test(
    "two exports combined: rows of one word that disagree on self_learning_word keep each spelling's kind"
  )
  func combinedExportsKeepSpellingKinds() throws {
    let rows = try parse(
      "word,aliases,self_learning,self_learning_word\nTuist,to east,,false\nTuist,twist,twist,true\n"
    )
    let merged = try #require(try CustomWordsImportCompareEngine.coalesceDuplicates(rows).first)
    #expect(merged.learnedAt == .unspecified && merged.learnedAliases == .supplied(["twist"]))
    #expect(aliases(merged) == ["to east", "twist"])
  }

  @Test("Excel's semicolon CSV (comma-decimal regions) reads as columns, not whole lines")
  func semicolonSpreadsheet() throws {
    let rows = try parse("\"\"\n;;\n\"word\";\"replacement\";\nclawed;Claude;\nAnand;;\n")
    #expect(rows.map(\.canonical) == ["Claude", "Anand"] && aliases(rows[0]) == ["clawed"])
    #expect(try parse("word;strictness\nA;0,83\n")[0].minSimilarityOverride == .supplied(0.83))
  }

  @Test(
    "a spreadsheet it cannot read honestly is refused with its line",
    arguments: [
      ("word,Word\na,b\n", ImportFileError.csvDuplicateColumn(name: "word")),
      ("word,correction\nclawed,Claude\n", .csvUnknownColumn(name: "correction")),
      ("correction,word\nClaude,clawed\n", .csvUnknownColumn(name: "correction")),
      ("word,correction,aliases\nclawed,Claude,\n", .csvUnknownColumn(name: "correction")),
      ("clawed,term\n", .csvUnknownColumn(name: "clawed")),
      ("aliases,category\nk8s,brand\n", .csvNoWordColumn),
      ("word,replacement\na,b\nWord,Replacement\nc,d\n", .csvRepeatedHeader(line: 3)),
      ("word,\nclawed,Claude\n", .csvTooManyFields(line: 2)),
      ("word,replacement,aliases\na,b,c\n", .csvReplacementConflict),
      ("word,aliases\nA,a\n,orphan\n", .csvMissingWord(line: 3)),
      ("word\nA,extra\n", .csvTooManyFields(line: 2)),
      ("a,b,c\n", .csvHeaderlessTooManyColumns(line: 1, header: "word,replacement")),
      ("clawed,Claude\n", .csvHeaderlessTooManyColumns(line: 1, header: "word,replacement")),
      (
        "canonical,alias\nClaude,clawed\n",
        .csvHeaderlessTooManyColumns(line: 1, header: "word,replacement")
      ),
      ("clawed;Claude\n", .csvHeaderlessTooManyColumns(line: 1, header: "word;replacement")),
      ("Claude\nclawed;Cloud\n", .csvHeaderlessTooManyColumns(line: 2, header: "word;replacement")),
      ("Acme;\nClaude\n", .csvHeaderlessTooManyColumns(line: 1, header: "word;replacement")),
      (
        "word\nclawed;Claude,\n",
        .csvSemicolonsUnderOneColumnHeader(line: 2, header: "word;replacement")
      ),
      ("word,aliases\n \"Claude, Jr.\",x\n", .csvMalformed(line: 2)),
      ("word,aliases\nACME \"Labs, Inc.\"\n", .csvMalformed(line: 2)),
      ("word" + String(repeating: ",", count: 300) + "\n", .csvTooManyFields(line: 1)),
      ("word,priority\n\"two\nlines\",1\nB,high\n", .csvBadValue(line: 4, column: "priority")),
      ("word,strictness\nA,1.5\n", .csvBadValue(line: 2, column: "strictness")),
      ("word\n\"open\n", .csvMalformed(line: 2)),
    ])
  func refusals(text: String, expected: ImportFileError) throws {
    #expect(throws: expected) { _ = try parse(text) }
  }

  @Test("the spelling list escape reads back exactly for every short mix of ; \\ and letters")
  func listEscapeSweep() {
    let alphabet: [Character] = ["a", ";", "\\", " "]
    var values = [""]
    for _ in 0..<4 { values += values.flatMap { v in alphabet.map { v + String($0) } } }
    for value in Set(values)
    where !value.isEmpty && value == value.trimmingCharacters(in: .whitespaces) {
      #expect(
        (try? CustomWordsCSV.decodeList(CustomWordsCSV.encodeList([value, "b"]))) == [value, "b"])
    }
  }

  @Test("a word and its misspelling on separate rows become one word, in either order")
  func replacementRowsMergeWithTheirWord() throws {
    for text in [
      "word,replacement\nClaude,\nclawed,Claude\n", "word,replacement\nclawed,Claude\nClaude,\n",
    ] {
      let merged = try CustomWordsImportCompareEngine.coalesceDuplicates(try parse(text))
      #expect(merged.map(\.canonical) == ["Claude"] && aliases(merged[0]) == ["clawed"])
    }
  }

  @Test("more rows than an export can carry is refused while reading")
  func wordCeiling() {
    let limit = CustomWordsImportLimits.maximumExportedCandidates
    let text = (0...limit).map { "w\($0)" }.joined(separator: "\n")
    #expect(throws: ImportFileError.tooManyWords(found: limit + 1, limit: limit)) {
      _ = try parse(text)
    }
  }
}
