import EnviousWisprCore
import Foundation
import NaturalLanguage

/// Pure Swift port of the certified `v5.2m` grounded summarization recipe (`EG-M`).
public enum EGMSummaryRecipe {
  private static let languageNames: [String: String] = [
    "en": "English",
    "es": "Spanish",
    "fr": "French",
    "de": "German",
    "it": "Italian",
    "pt": "Portuguese",
    "nl": "Dutch",
    "ja": "Japanese",
    "zh": "Chinese",
    "hi": "Hindi",
    "hinglish": "Hindi (or Hinglish matching the transcript)",
    "ko": "Korean",
    "ru": "Russian",
    "pl": "Polish",
    "uk": "Ukrainian",
  ]

  private static let backchannelNoise: Set<String> = [
    "yeah", "yep", "yup", "kay", "'kay", "okay", "ok",
    "mm-hmm", "mmhmm", "uh-huh", "uhhuh", "mhm",
    "um", "uh", "hmm", "hm", "ah", "oh", "eh",
  ]

  private static let miniExtraRules =
    "\n7. SELF-IDENTITY, TONE & SPEAKER SEPARATION: 'You' in the transcript IS the user reading this summary, "
    + "and 'User's personal notes' were written by 'You' in first person ('I', 'me', 'my', or short subjectless notes). "
    + "Lead bullets with the concrete fact, topic, or decision directly (e.g. 'Next session moved to Jan 5') "
    + "instead of repetitive openers like 'You noted that...', 'You discussed...', or 'You reflected on...'. "
    + "Whenever referring to the user, ALWAYS write 'You' or 'your' (second person); "
    + "NEVER refer to the user in third person by their own name from 'About you', nor as 'the interviewer', 'the host', 'the user', or 'the speaker'. "
    + "Every speaker label ('You', 'Speaker 1', or a participant name) is a STRICTLY SEPARATE person: "
    + "NEVER merge two speakers' employers, career histories, observations, or commitments."
    + "\n8. STRICT ACRONYM RULE: NEVER expand an acronym or abbreviation (such as NSC, NSE, EY, OXM, TCM, AE) "
    + "unless the exact full expansion is spoken aloud verbatim in the transcript."
    + "\n9. COMPLETE BULLETS & REAL ACTION ITEMS ONLY: NEVER emit a blank or dangling `- [ ]` checkbox with no text after it. "
    + "Include ONLY genuine FUTURE follow-up tasks to be done after the meeting (never past-tense events, personal impressions, or call-logistics notes such as 'Joined early', 'Was told...', or 'Finished questions')."

  private static let mapV51PromptTemplate = """
    Part {part_idx} of {total_parts} of a long meeting ({lang_name}, <= 240 words). Extract ONLY strictly verified grounded facts; omit uncertain items.
    Never guess owners or unmentioned names. Preserve exact number qualifiers (target vs current, exception vs SLA, deadline type) and note ANY later reversal or unvoted status. No [T#]/[N#] tags.

    ### Observed Speakers
    - Speaker label -> spoken name/role/company ONLY if explicitly spoken
    ### Superseded / Rejected Options
    - Earlier option -> replaced/dropped
    ### Verified Facts & Exact Qualifiers
    - Concrete values + exact qualifier
    ### Explicit Unconditional Agreements vs Pending Proposals
    - Distinguish confirmed/chair-passed decisions vs unvoted/conditional proposals
    ### Action Items
    - Future task + committed owner ONLY if explicitly accepted aloud (else unassigned)
    ### Open Questions & User Notes
    - Unresolved items and grounding for user notes
    """

  private static let noteConditionGroups: [(String, [String])] = [
    ("finance", [#"financ"#, #"финанс"#, #"财务"#, #"財務"#, #"achats"#, #"бюджет"#]),
    (
      "approval",
      [
        #"\bok\b"#, #"\bок\b"#, #"approv"#, #"validat"#, #"confirm"#, #"одобр"#, #"соглас"#,
        #"утвержд"#, #"确认"#,
      ]
    ),
    ("rollback", [#"rollback"#, #"retour arrière"#, #"откат"#, #"ロールバック"#]),
    ("no_commit", [#"todo:\s*na"#, #"no commit"#, #"sin compromiso"#, #"без обязат"#]),
    ("non_automatic", [#"non-auto"#, #"not auto"#, #"no auto"#, #"не авто"#]),
  ]

  private static let englishUnits: [String: Int] = [
    "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
    "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
    "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
  ]

  private static let englishTens: [String: Int] = [
    "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
    "eighty": 80, "ninety": 90,
  ]

  private static let unitMultipliers: [String: Double] = [
    "k": 1_000,
    "千": 1_000,
    "万": 10_000,
    "m": 1_000_000,
    "million": 1_000_000,
    "млн": 1_000_000,
    "м": 1_000_000,
    "milliard": 1_000_000_000,
  ]

  private struct Message: Encodable {
    let role: String
    let content: String
  }

  private struct ParsedFacts {
    var startedLine: String = ""
    var callApp: String = ""
    var callWith: String = ""
    var calendarTitle: String = ""
    var aboutYou: String = ""
    var workProfile: String = ""
    var rawInvited: String = ""
  }

  // MARK: - Regex helpers

  private static func regex(_ pattern: String, options: NSRegularExpression.Options = [])
    -> NSRegularExpression
  {
    // Compile fixed literals safely; invalid pattern would be programmer error.
    try! NSRegularExpression(pattern: pattern, options: options)
  }

  private static let tPrefixRegex = regex(#"^\[T\d+\]\s*"#, options: [.anchorsMatchLines])
  private static let turnSplitRegex = regex(#"\n(?=\[T\d+\])"#)
  private static let paraSplitRegex = regex(#"\n\s*\n|\n(?=\[T\d+\])"#)
  private static let leadingTagRegex = regex(
    #"^\[T(\d+)\]\s*(.*)$"#, options: [.dotMatchesLineSeparators])
  private static let speakerLineRegex = regex(
    #"^([^:\n]{1,64}):\s*(.*)$"#, options: [.dotMatchesLineSeparators])
  private static let punctOnlyRegex = regex(#"^[\s.,!?;:\-—…'\"]+$"#)
  private static let edgePunctRegex = regex(#"^[\s.,!?;:\-—…\"]+|[\s.,!?;:\-—…\"]+$"#)
  private static let leadingNoteRegex = regex(#"^\[N(\d+)\]\s*(.*)$"#)
  private static let thinkBlockRegex = regex(
    #"<think>.*?</think>\s*"#, options: [.dotMatchesLineSeparators])
  private static let channelThinkRegex = regex(
    #"<\|?thought\|?>.*?<channel\|>\s*"#, options: [.dotMatchesLineSeparators])
  private static let checkboxDoneRegex = regex(
    #"^(\s*[-*]\s+)\[[xX]\]\s+"#, options: [.anchorsMatchLines])
  private static let emptyCheckboxLineRegex = regex(#"^\s*(?:[-*+]\s*)?\[[ xX]?\]\s*$"#)
  private static let emptyNegativeSectionBodyRegex = regex(
    #"^(?:[-*]\s*(?:\[[ xX]\]\s*)?)?(?:no\s+(?:firm|final|explicit|concrete|new|open|unresolved)?\s*(?:decisions?|votes?|agreements?|action\s+items?|tasks?|follow[- ]ups?|questions?)\b.*|none(?:\s+(?:recorded|noted|mentioned|identified|agreed|assigned|found))?\.?|n/?a\.?)$"#,
    options: [.caseInsensitive])
  private static let leadingOverviewNoDecisionRegex = regex(
    #"^No\s+(?:firm|final|explicit)\s+decisions?\s+(?:exists?|were\s+(?:made|recorded)|appear)[^.\n]*\.\s+"#,
    options: [.caseInsensitive])
  private static let inlineCheckboxPrefixRegex = regex(
    #"^(\s*[-*]\s+)\[[ xX]\]\s+"#, options: [.anchorsMatchLines])
  private static let numTokenRegex = regex(#"\d+(?:[.,\s]\d{3})*(?:[.,]\d+)?"#)
  private static let listNumPrefixRegex = regex(#"^\d+\.\s+"#)
  private static let notePrefixRegex = regex(#"^\[N\d+\]\s*(?:[-*]\s*(?:\[[ xX]\]\s*)?)?"#)
  private static let cyrillicKRegex = regex(#"(\d)\s*к(?![а-яёa-z])"#)
  private static let thousandCommaSpaceRegex = regex(#"(?<=\d)[,\s](?=\d{3}\b)"#)
  private static let euroThousandDotRegex = regex(#"(?<=\d)\.(?=\d{3}\b)"#)
  private static let euroDecimalCommaRegex = regex(#"(?<=\d),(?=\d+\b)"#)
  private static let trailingZeroWholeRegex = regex(#"\b(\d+)\.0+\b"#)
  private static let trailingZeroFracRegex = regex(#"\b(\d+\.\d*[1-9])0+\b"#)
  private static let unitExpansionRegex = regex(
    #"(\d+(?:[.,]\d+)?)\s*(k|千|万|m|million|milliard|млн|м)\b"#)
  private static let englishWordTokenRegex = regex(#"[a-z]+|\d+(?:\.\d+)?"#)
  private static let twoDecimalsRegex = regex(#"^\d+\.\d{1,2}$"#)
  private static let leadingZeroDigitsRegex = regex(#"^0\d+$"#)
  private static let digitsOnlyRegex = regex(#"^\d+$"#)
  private static let noteNumberAnchorRegex = regex(#"\d+(?:[.,/:-]\d+)*"#)

  private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return re.firstMatch(in: text, range: range) != nil
  }

  private static func replace(
    _ re: NSRegularExpression, in text: String, with template: String
  ) -> String {
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return re.stringByReplacingMatches(in: text, range: range, withTemplate: template)
  }

  private static func split(_ re: NSRegularExpression, _ text: String) -> [String] {
    let ns = text as NSString
    let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
    var parts: [String] = []
    var start = 0
    for match in matches {
      if match.range.location >= start {
        parts.append(
          ns.substring(with: NSRange(location: start, length: match.range.location - start)))
      }
      start = match.range.location + match.range.length
    }
    if start <= ns.length {
      parts.append(ns.substring(from: start))
    }
    return parts
  }

  private static func firstMatch(_ re: NSRegularExpression, in text: String) -> [String]? {
    let ns = text as NSString
    guard let match = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
      return nil
    }
    return (0..<match.numberOfRanges).map { idx in
      let r = match.range(at: idx)
      return r.location == NSNotFound ? "" : ns.substring(with: r)
    }
  }

  private static func allMatches(_ re: NSRegularExpression, in text: String) -> [[String]] {
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
      (0..<match.numberOfRanges).map { idx in
        let r = match.range(at: idx)
        return r.location == NSNotFound ? "" : ns.substring(with: r)
      }
    }
  }

  // MARK: - Language & token estimators

  static func detectLanguageCode(transcript: String) -> String {
    let sample = String(transcript.prefix(20_000))
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(sample)
    guard let lang = recognizer.dominantLanguage,
      let base = LanguageNormalizer.baseCode(lang.rawValue), !base.isEmpty
    else { return "en" }
    return base
  }

  private static func languageName(for code: String) -> String {
    let normalized = (code.isEmpty ? "en" : code).lowercased()
    if let known = languageNames[normalized] { return known }
    if let localized = Locale(identifier: "en").localizedString(forLanguageCode: normalized),
      !localized.isEmpty
    {
      return localized
    }
    return code.isEmpty ? "English" : code
  }

  static func estimateTallyTokens(_ text: String) -> Int {
    var asciiC = 0
    var digits = 0
    var latin = 0
    var other = 0
    for scalar in text.unicodeScalars {
      let cp = scalar.value
      if cp >= 0x30 && cp <= 0x39 {
        digits += 1
      } else if cp < 0x80 {
        asciiC += 1
      } else if cp < 0x250 {
        latin += 1
      } else {
        other += 1
      }
    }
    return (asciiC + 2) / 3 + digits + (latin + 1) / 2 + other
  }

  static func estimateGemmaTokens(_ text: String) -> Int {
    guard !text.isEmpty else { return 0 }
    var asciiChars = 0
    var total = 0
    for scalar in text.unicodeScalars {
      total += 1
      if scalar.value < 128 { asciiChars += 1 }
    }
    let nonAscii = total - asciiChars
    return Int(Double(asciiChars) / 3.6 + Double(nonAscii) / 1.35) + 16
  }

  // MARK: - Transcript / notes normalization & chunking

  private static func isBackchannelNoise(_ body: String) -> Bool {
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || matches(punctOnlyRegex, trimmed) { return true }
    let norm = replace(edgePunctRegex, in: trimmed, with: "").lowercased()
    return backchannelNoise.contains(norm)
      || backchannelNoise.contains(String(norm.drop(while: { $0 == "'" })))
  }

  static func ensureTaggedTurns(_ transcript: String) -> String {
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let paras = split(paraSplitRegex, trimmed)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    var kept: [(tid: Int, spk: String, body: String)] = []
    for (idx, p) in paras.enumerated() {
      let tid: Int
      let rest: String
      if let m = firstMatch(leadingTagRegex, in: p), let parsed = Int(m[1]) {
        tid = parsed
        rest = m[2].trimmingCharacters(in: .whitespacesAndNewlines)
      } else {
        tid = idx + 1
        rest = p
      }
      let spk: String
      let body: String
      if let sm = firstMatch(speakerLineRegex, in: rest) {
        spk = sm[1].trimmingCharacters(in: .whitespacesAndNewlines)
        body = sm[2].trimmingCharacters(in: .whitespacesAndNewlines)
      } else {
        spk = ""
        body = rest
      }
      if isBackchannelNoise(body) { continue }
      kept.append((tid, spk, body))
    }

    var merged: [(tid: Int, spk: String, body: String)] = []
    var i = 0
    while i < kept.count {
      let (tid, spk, body) = kept[i]
      if !merged.isEmpty, !spk.isEmpty, merged[merged.count - 1].spk == spk,
        merged[merged.count - 1].body.count + 1 + body.count <= 900
      {
        merged[merged.count - 1].body += " " + body
        i += 1
        continue
      }
      if !merged.isEmpty, !merged[merged.count - 1].spk.isEmpty {
        let prevBodyTrimmed = merged[merged.count - 1].body.trimmingCharacters(
          in: .whitespacesAndNewlines)
        let lastChar = prevBodyTrimmed.last
        let prevEndsSentence = lastChar == "." || lastChar == "?" || lastChar == "!"
        let wordCount = body.split(whereSeparator: \.isWhitespace).count
        if !prevEndsSentence, wordCount <= 3, i + 1 < kept.count,
          kept[i + 1].spk == merged[merged.count - 1].spk,
          merged[merged.count - 1].body.count + 1 + kept[i + 1].body.count <= 900
        {
          merged[merged.count - 1].body += " " + kept[i + 1].body
          merged.append((tid, spk, body))
          i += 2
          continue
        }
      }
      merged.append((tid, spk, body))
      i += 1
    }
    return merged.map { item in
      item.spk.isEmpty ? "[T\(item.tid)] \(item.body)" : "[T\(item.tid)] \(item.spk): \(item.body)"
    }.joined(separator: "\n")
  }

  static func ensureTaggedNotes(_ notes: String) -> String {
    let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let lines = trimmed.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    return lines.enumerated().map { idx, ln in
      if matches(leadingNoteRegex, ln) { return ln }
      return "[N\(idx + 1)] \(ln)"
    }.joined(separator: "\n")
  }

  static func stripTPrefixes(_ taggedTranscript: String) -> String {
    replace(tPrefixRegex, in: taggedTranscript, with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func splitTurns(_ text: String) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    return split(turnSplitRegex, trimmed)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  static func chunkTaggedTurns(
    _ taggedTranscript: String, chunkTokenBudget: Int, overlapTurns: Int = 1
  ) -> [String] {
    let turns = splitTurns(taggedTranscript)
    guard !turns.isEmpty else { return [] }
    if estimateTallyTokens(taggedTranscript) <= chunkTokenBudget {
      return [taggedTranscript]
    }
    var chunks: [String] = []
    var i = 0
    while i < turns.count {
      var cur: [String] = []
      var curTok = 0
      var j = i
      while j < turns.count {
        let tTok = estimateTallyTokens(turns[j]) + 1
        if !cur.isEmpty, curTok + tTok > chunkTokenBudget { break }
        cur.append(turns[j])
        curTok += tTok
        j += 1
      }
      chunks.append(cur.joined(separator: "\n"))
      if j >= turns.count { break }
      i = max(i + 1, j - overlapTurns)
    }
    return chunks
  }

  static func splitChunkInHalf(_ chunkText: String) -> (String, String)? {
    let turns = splitTurns(chunkText)
    if turns.count >= 2 {
      let costs = turns.map { estimateTallyTokens($0) }
      let target = Double(costs.reduce(0, +)) / 2.0
      var acc = 0
      var mid = 1
      for k in 1..<turns.count {
        acc += costs[k - 1]
        mid = k
        if Double(acc) >= target { break }
      }
      return (turns[0..<mid].joined(separator: "\n"), turns[mid...].joined(separator: "\n"))
    }
    let words = chunkText.split(whereSeparator: \.isWhitespace).map(String.init)
    if words.count >= 20 {
      let mid = words.count / 2
      return (words[0..<mid].joined(separator: " "), words[mid...].joined(separator: " "))
    }
    return nil
  }

  // MARK: - Grounded calendar facts & speaker metadata block

  private static func parseSwiftFactsBlock(_ rawFacts: String) -> ParsedFacts {
    var parsed = ParsedFacts()
    for line in rawFacts.components(separatedBy: .newlines) {
      let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if s.hasPrefix("Started:") {
        let rest = String(s.dropFirst("Started:".count)).trimmingCharacters(
          in: .whitespacesAndNewlines)
        parsed.startedLine = formatStartedWithWeekday(rest)
      } else if s.hasPrefix("Call app:") {
        let app = String(s.dropFirst("Call app:".count)).trimmingCharacters(
          in: .whitespacesAndNewlines)
        if !app.isEmpty { parsed.callApp = app }
      } else if s.hasPrefix("Call with:") {
        let party = String(s.dropFirst("Call with:".count)).trimmingCharacters(
          in: .whitespacesAndNewlines)
        if !party.isEmpty { parsed.callWith = party }
      } else if s.hasPrefix("Calendar event:") {
        let title = String(s.dropFirst("Calendar event:".count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { parsed.calendarTitle = title }
      } else if s.hasPrefix("About you:") {
        let about = String(s.dropFirst("About you:".count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !about.isEmpty { parsed.aboutYou = about }
      } else if s.hasPrefix("Optional work profile") {
        if let colon = s.firstIndex(of: ":") {
          let profile = String(s[s.index(after: colon)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
          if !profile.isEmpty { parsed.workProfile = profile }
        }
      } else if s.hasPrefix("Invited:") {
        let invited = String(s.dropFirst("Invited:".count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !invited.isEmpty { parsed.rawInvited = invited }
      }
    }
    return parsed
  }

  private static func formatStartedWithWeekday(_ startedBody: String) -> String {
    guard startedBody.count >= 16 else { return startedBody }
    let prefix16 = String(startedBody.prefix(16))
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = "yyyy-MM-dd HH:mm"
    guard let date = parser.date(from: prefix16) else { return startedBody }
    let weekdayFmt = DateFormatter()
    weekdayFmt.locale = Locale(identifier: "en_US_POSIX")
    weekdayFmt.dateFormat = "EEEE"
    return "\(weekdayFmt.string(from: date)), \(startedBody)"
  }

  private static func collectSpeakerLabels(_ cleanTx: String) -> [String] {
    var seen: Set<String> = []
    var ordered: [String] = []
    for raw in cleanTx.components(separatedBy: .newlines) {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty, let sm = firstMatch(speakerLineRegex, in: line) else { continue }
      let label = sm[1].trimmingCharacters(in: .whitespacesAndNewlines)
      if label.isEmpty || label.count > 48 { continue }
      let key = label.lowercased()
      if seen.insert(key).inserted {
        ordered.append(label)
        if ordered.count >= 25 { break }
      }
    }
    return ordered
  }

  static func renderGroundedFactsBlock(
    rawFacts: String, cleanTx: String, customVocabularyHint: String = ""
  ) -> String {
    let parsed = parseSwiftFactsBlock(rawFacts)
    var lines = [
      "Meeting facts & metadata (use to spell names, companies, roles, and dates accurately, and to identify 'You' vs other speakers; NEVER claim an unmentioned invitee spoke):"
    ]
    if !parsed.startedLine.isEmpty { lines.append("Started: \(parsed.startedLine)") }
    if !parsed.callApp.isEmpty { lines.append("Call app: \(parsed.callApp)") }
    if !parsed.callWith.isEmpty {
      lines.append("Call with (the other party on this phone call): \(parsed.callWith)")
    }
    if !parsed.calendarTitle.isEmpty {
      let t =
        parsed.calendarTitle.count > 200
        ? String(parsed.calendarTitle.prefix(199)) + "..." : parsed.calendarTitle
      lines.append("Calendar event: \(t)")
    }
    if !parsed.aboutYou.isEmpty {
      lines.append("About you ('You' in transcript & personal notes): \(parsed.aboutYou)")
    }
    if !parsed.workProfile.isEmpty {
      lines.append(
        "Optional day-job profile (IGNORE completely on personal or unrelated calls without corroborating evidence): \(parsed.workProfile)"
      )
    }
    if !parsed.rawInvited.isEmpty {
      lines.append("Calendar invitees: \(parsed.rawInvited)")
    }
    let speakers = collectSpeakerLabels(cleanTx)
    if !speakers.isEmpty {
      let hasYou = speakers.contains { $0.caseInsensitiveCompare("You") == .orderedSame }
      let others = speakers.filter { $0.caseInsensitiveCompare("You") != .orderedSame }
      var mapParts: [String] = []
      if hasYou {
        mapParts.append(
          "'You' = the user reading this summary (ALWAYS write 'You'/'your', never the user's own name in third person, never 'the interviewer'/'the host'/'the user')"
        )
      }
      if !others.isEmpty {
        mapParts.append("Other speaker(s) on call: \(others.joined(separator: ", "))")
      }
      if !mapParts.isEmpty {
        lines.append("Transcript speaker map: " + mapParts.joined(separator: "; "))
      }
    }
    let vocab = customVocabularyHint.trimmingCharacters(in: .whitespacesAndNewlines)
    if !vocab.isEmpty {
      lines.append(
        "Preferred spellings from user's dictionary (apply ONLY if those terms were spoken in the call): \(vocab)"
      )
    }
    return String(lines.joined(separator: "\n").prefix(2_400))
  }

  // MARK: - Prompts (v5.2m)

  private static func extractEndingWindow(_ cleanTx: String, maxTokens: Int = 2000) -> String {
    let lines = cleanTx.components(separatedBy: .newlines)
      .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    guard lines.count > 8 else { return "" }
    let targetLines = max(8, lines.count / 5)
    var selected: [String] = []
    var tokSum = 0
    for line in lines.suffix(targetLines).reversed() {
      let lt = estimateGemmaTokens(line)
      if tokSum + lt > maxTokens && !selected.isEmpty { break }
      selected.append(line)
      tokSum += lt
    }
    selected.reverse()
    return selected.joined(separator: "\n")
  }

  private static func templateHeadingList(_ template: MeetingSummaryTemplateSpec) -> String {
    template.markdownHeadings.map { "`\($0)`" }.joined(separator: ", ")
  }

  private static func templateFocusSuffix(_ template: MeetingSummaryTemplateSpec?) -> String {
    guard let template, !template.guidance.isEmpty else { return "" }
    return
      "\nTEMPLATE FOCUS (\(template.name), subordinate to rules 1-9 above): \(template.guidance)"
  }

  private static func headerSubtitleRule(langName: String) -> String {
    MeetingSummary.headerSubtitleInstruction(languagePhrase: "in pure \(langName) native script")
      + " Make Title: immediately recognizable as call kind plus verified person/client (for example 'Therapy with Edward', 'Internal EY Sync with Olivia', 'NewtonX Interview with Bryan', 'Release Check-in with Sam'; if solo or unnamed, use call kind + topic; NEVER invent names or guess 'Speaker 1'; no dates). "
      + "Make Subtitle: 1 to 2 crisp, fact-first plain sentences (~12 to 28 words, <= 200 chars, NO bullets, NO [T#]/[N#] tags, NO unverified numbers, do NOT repeat Title) summarizing what was discussed, decided, or planned."
  }

  static func buildV52mSystemPrompt(
    langCode: String, hasNotes: Bool, template: MeetingSummaryTemplateSpec? = nil
  ) -> String {
    let langName = languageName(for: langCode)
    let actionHeadingLabel =
      template.map { $0.actionSectionTitle.map { "`## \($0)`" } ?? "a future-tasks section" }
      ?? "`## Action items`"
    let observationTarget = template == nil ? "`## Key points`" : "the matching topic section"
    let notesClause =
      hasNotes
      ? "USER NOTES PROTECTION & CLASSIFICATION: 'User's personal notes' were typed by You in first person ('I', 'me', 'my', or short subjectless lines). Preserve EVERY substantive note item accurately, keeping exact numbers, status ('[ ]' open vs '[x]' done, NEVER emit '[x]' unless '[x]' appears in [N#]), and gating conditions (e.g., 'finance ok', 'no commit'). Put a note under \(actionHeadingLabel) ONLY if it is a concrete FUTURE follow-up task (or explicitly marked `[ ]` to-do). Past-tense events, personal impressions, or logistics remarks (such as 'Joined early', 'Was told I am a tough one', 'Finished generic questions') are NEVER action items: weave substantive personal facts into \(observationTarget) attributed accurately (NEVER attribute them to the other speaker) and drop trivial logistics remarks."
      : "This meeting has no user-typed notes."
    let overviewClause =
      template == nil
      ? "1. OPENING & DECISIONS GATE: Lead with 2-3 crisp, fact-first sentences explaining what happened, who was involved (addressing the user as 'You', never by name in third person), and the main takeaway or next step; NEVER begin with 'No firm decision exists' or negative boilerplate. For a very short recording where headings feel padded, write one concise paragraph with no headings. Under `## Decisions`, list ONLY explicitly finalized, unreversed, unconditional agreements or decisions reached on the call (or announced chair votes). Proposals, opinions, and pending items belong in `## Key points` or `## Open questions`, NOT `## Decisions`. If no decisions were finalized (such as interviews, 1:1s, personal calls, or status updates), OMIT `## Decisions` completely.\n"
      : "1. TEMPLATE & DECISIONS GATE: Open with crisp, fact-first sentences matching the selected template's headings; NEVER begin with 'No firm decision exists' or negative boilerplate. List ONLY explicitly finalized, unreversed, unconditional agreements as decisions, and OMIT any template section that has no substantive content.\n"
    let outputContract =
      template.map { spec in
        let actionNote =
          spec.actionSectionTitle.map {
            " Under `## \($0)`, use `- [ ]` ONLY for genuine FUTURE follow-up tasks (never emit `- [x]` unless `[x]` appears in [N#])."
          } ?? " Omit empty sections."
        return
          "6. OUTPUT CONTRACT: \(headerSubtitleRule(langName: langName)) Write ALL prose strictly in pure \(langName) native script using ONLY these \(spec.sections.count) section headings (\(templateHeadingList(spec))), completely OMITTING any section with no substantive content (and NEVER add `## User Notes` or write 'No decisions recorded').\(actionNote) Plain-text numbers (NO LaTeX `$...$`), zero `[T#]`/`[N#]` tags, zero meta commentary."
      }
      ?? "6. OUTPUT CONTRACT: \(headerSubtitleRule(langName: langName)) Write ALL prose strictly in pure \(langName) native script. For very short calls, a single brief paragraph without headings is allowed; otherwise use ONLY the 5 English section headings (`## Overview`, `## Key points`, `## Decisions`, `## Action items`, `## Open questions`), completely OMITTING any section with no substantive content (and NEVER add `## User Notes` or write 'No decisions recorded'). Plain-text numbers (NO LaTeX `$...$`), zero `[T#]`/`[N#]` tags, zero meta commentary."
    return
      "You summarize meeting transcripts strictly accurately in \(langName). "
      + "CORE PRIORITY: Accuracy strictly overrides completeness. Omitting an uncertain detail is GOOD; "
      + "stating ANY unverified decision, unconfirmed owner, unmentioned person, wrong number/qualifier, or superseded option is a critical failure.\n"
      + overviewClause
      + "2. CHRONOLOGICAL REVERSAL GATE: Inspect the FINAL section of the transcript first. When an option, tolerance, design, price, or date is later revised or rejected, report ONLY the final settled outcome and OMIT the superseded proposal.\n"
      + "3. OWNER & SPEAKER GATE: NEVER assign an action owner ('You', a speaker label, or a name) unless that exact person explicitly accepted a FUTURE task aloud (or in [N#] notes); otherwise list the task with NO owner. "
      + "NEVER list past events, observations, or speculative ideas as action items. NEVER promote an unmentioned calendar invitee.\n"
      + "4. NUMBER & QUALIFIER GATE: Include a number, date, percentage, or currency ONLY if BOTH its exact digits AND exact qualifier are verified (e.g., 'target 96%', 'currency conversion £16-17', 'deadline 20 Oct', 'exception 30 min'). "
      + "If speakers cite conflicting dates or numbers (e.g., 15 vs 20 Oct) without resolving which is final, state the conflict explicitly or omit the figure; NEVER guess one as settled. Omit any uncertain figure.\n"
      + "5. \(notesClause)\n"
      + outputContract
      + miniExtraRules
      + templateFocusSuffix(template)
  }

  static func buildV51OnePassPrompt(
    cleanTx: String, factsBlock: String, taggedNotes: String, langCode: String, txToks: Int,
    template: MeetingSummaryTemplateSpec? = nil
  ) -> String {
    let langName = languageName(for: langCode)
    let hasNotes = !taggedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let ending = txToks > 8000 ? extractEndingWindow(cleanTx) : ""
    let endingBlock =
      ending.isEmpty
      ? ""
      : "\n\n=== FINAL SECTION OF TRANSCRIPT (CHECK THIS FIRST FOR LATE REVERSALS AND ENDING STATE) ===\n\(ending)"
    let cbHint =
      "use '- [ ]' ONLY on concrete FUTURE tasks under `## Action items`; NEVER output '- [x]' unless '[x]' is in User's personal notes"
    let wordGuide: String
    if txToks < 3500 {
      wordGuide = "~160-230 words total"
    } else if txToks < 9000 {
      wordGuide = "~210-290 words total"
    } else if txToks < 20000 {
      wordGuide = "~260-360 words total"
    } else {
      wordGuide = "~300-400 words total"
    }
    let notesReq: String
    if !hasNotes {
      notesReq = ""
    } else if let spec = template {
      let actionLabel = spec.actionSectionTitle.map { "`## \($0)`" } ?? "a future-tasks section"
      notesReq =
        " Classify every [N#] personal note accurately: put real FUTURE follow-ups under \(actionLabel), substantive observations/context (by You) under the matching topic section or `## Overview`, and omit trivial call-logistics remarks."
    } else {
      notesReq =
        " Classify every [N#] personal note accurately: put real FUTURE follow-ups under `## Action items`, substantive observations/context (by You) under `## Key points` or `## Overview`, and omit trivial call-logistics remarks."
    }
    let isVeryShortAuto = template == nil && txToks < 250
    let sectionSpec =
      template.map { spec in
        let actionPart =
          spec.actionSectionTitle.map {
            " (use '- [ ]' ONLY on concrete FUTURE tasks under `## \($0)`; NEVER output '- [x]' unless '[x]' is in User's personal notes)"
          } ?? ""
        return "ONLY \(templateHeadingList(spec))\(actionPart) (OMIT any empty section)"
      }
      ?? "ONLY `## Overview`, `## Key points`, `## Decisions`, `## Action items` (\(cbHint)), `## Open questions` (OMIT any empty section; never output filler like 'No decisions recorded')"
    let leadInstruction =
      isVeryShortAuto
      ? "\(headerSubtitleRule(langName: langName)) Then write one concise, fact-first paragraph (~30-90 words) in pure \(langName) native script with NO section headings.\n"
        + "Verify carefully: (a) make Title: identify call kind + verified person/client and Subtitle: give a concise 1-2 sentence takeaway, (b) check late reversals and discard superseded options, "
        + "(c) lead with facts without 'You noted / You discussed' filler, and refer to the user ONLY as 'You'/'your' (never by their own name from 'About you', never 'the interviewer'/'the host'/'the user'), (d) double-check every digit, company, and qualifier verbatim against the transcript."
        + notesReq
      : "\(headerSubtitleRule(langName: langName)) Then write strictly in pure \(langName) native script (\(wordGuide)) using \(sectionSpec).\n"
        + "Verify carefully: (a) make Title: identify call kind + verified person/client and Subtitle: give a crisp 1-2 sentence takeaway, and lead naturally without 'No firm decision' boilerplate (omit empty sections), (b) check late-meeting reversals and discard superseded options, "
        + "(c) lead bullets with facts without 'You noted / You discussed' filler, refer to the user ONLY as 'You'/'your' (never by their own name from 'About you', never 'the interviewer'/'the host'/'the user'), never swap two companies or speakers, and leave uncertain action owners unassigned, (d) double-check every digit and qualifier verbatim against the transcript."
        + notesReq
    var parts = [leadInstruction]
    if !factsBlock.isEmpty { parts.append(factsBlock) }
    if !taggedNotes.isEmpty {
      parts.append("User's personal notes (written by You during the call):\n\(taggedNotes)")
    }
    parts.append("Transcript:\n\(cleanTx)\(endingBlock)")
    if !taggedNotes.isEmpty {
      parts.append(
        "Reminder of User's personal notes above (preserve substantive facts/conditions without printing [N#] tags, and NEVER turn past events or remarks into Action items):\n"
          + taggedNotes)
    }
    parts.append("Write ONLY the verified summary starting with 'Title: ' followed by 'Subtitle: '.")
    return parts.joined(separator: "\n\n")
  }

  static func buildV51ReducePrompt(
    joinedExtracts: String, factsBlock: String, taggedNotes: String, langCode: String,
    template: MeetingSummaryTemplateSpec? = nil
  ) -> String {
    let langName = languageName(for: langCode)
    let hasNotes = !taggedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let cbHint =
      "use '- [ ]' ONLY on concrete FUTURE tasks under `## Action items`; NEVER output '- [x]' unless '[x]' is in User's personal notes"
    let notesReq: String
    if !hasNotes {
      notesReq = ""
    } else if let spec = template {
      let actionLabel = spec.actionSectionTitle.map { "`## \($0)`" } ?? "a future-tasks section"
      notesReq =
        " Classify every [N#] personal note accurately (FUTURE follow-ups -> \(actionLabel), substantive remarks -> the matching topic section attributed to You, never add `## User Notes`)."
    } else {
      notesReq =
        " Classify every [N#] personal note accurately (FUTURE follow-ups -> `## Action items`, substantive remarks -> `## Key points` attributed to You, never add `## User Notes`)."
    }
    let reduceSectionSpec =
      template.map { spec in
        let actionPart =
          spec.actionSectionTitle.map {
            " (use '- [ ]' ONLY on concrete FUTURE tasks under `## \($0)`; NEVER output '- [x]' unless '[x]' is in User's personal notes)"
          } ?? ""
        return "ONLY \(templateHeadingList(spec))\(actionPart) (OMIT any empty section)"
      }
      ?? "ONLY `## Overview`, `## Key points`, `## Decisions`, `## Action items` (\(cbHint)), `## Open questions` (OMIT any empty section)"
    var parts = [
      "\(headerSubtitleRule(langName: langName)) Then write strictly in pure \(langName) native script (~280-390 words) using \(reduceSectionSpec).\n"
        + "Accuracy strictly overrides completeness: lead naturally and fact-first; whenever a later part reverses an earlier option, keep ONLY the final state and omit superseded items; "
        + "omit unfinalized proposals from decisions; lead bullets with facts without 'You noted / You discussed' filler; refer to the user ONLY as 'You'/'your' (never by their own name in third person, never 'the interviewer'/'the host'/'the user'); never swap two companies or speakers; omit unconfirmed action owners; and preserve exact qualifiers on all digits."
        + notesReq
    ]
    if !factsBlock.isEmpty { parts.append(factsBlock) }
    if !taggedNotes.isEmpty {
      parts.append("User's personal notes (written by You during the call):\n\(taggedNotes)")
    }
    parts.append("Chronological Evidence:\n\(joinedExtracts)")
    if !taggedNotes.isEmpty {
      parts.append(
        "Reminder of User's personal notes above (preserve substantive facts/conditions without printing [N#] tags, and NEVER turn past events or remarks into Action items):\n"
          + taggedNotes)
    }
    parts.append("Write ONLY the verified summary starting with 'Title: ' followed by 'Subtitle: '.")
    return parts.joined(separator: "\n\n")
  }

  private static func buildIndependentAuditorMessages(
    draft: String, cleanTx: String, factsBlock: String, taggedNotes: String, langCode: String,
    txToks: Int, flaggedNumbers: [String], missingNotes: [String],
    template: MeetingSummaryTemplateSpec? = nil
  ) -> [Message] {
    let langName = languageName(for: langCode)
    let hasNotes = !taggedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let ending = txToks > 8000 ? extractEndingWindow(cleanTx) : ""
    let endingBlock =
      ending.isEmpty
      ? ""
      : "\n\n=== FINAL SECTION OF TRANSCRIPT (CHECK THIS FIRST FOR LATE REVERSALS AND ENDING STATE) ===\n\(ending)"

    var alerts: [String] = []
    if !flaggedNumbers.isEmpty {
      let listText = "[" + flaggedNumbers.map { "'\($0)'" }.joined(separator: ", ") + "]"
      alerts.append(
        "- UNGROUNDED NUMBER ALERT: The digits \(listText) in the draft did NOT match verbatim in the source. "
          + "Verify every single one directly against the transcript/notes: fix any typo/wrong scale, OR DELETE uncertain digits."
      )
    }
    if !missingNotes.isEmpty {
      alerts.append(
        "- MISSING USER-NOTE ALERT: These user note item(s)/condition(s) appear missing or distorted in the draft: "
          + missingNotes.joined(separator: " | ")
          + ". Place future tasks in `## Action items` and factual remarks (attributed to You) in `## Key points` without adding a `## User Notes` heading."
      )
    }
    let alertsBlock =
      alerts.isEmpty ? "" : ("\n\nAUTOMATED CHECKER ALERTS:\n" + alerts.joined(separator: "\n"))

    let auditActionLabel =
      template.map { $0.actionSectionTitle.map { "`## \($0)`" } ?? "future tasks" }
      ?? "`## Action items`"
    let auditTopicLabel = template == nil ? "`## Key points`" : "the matching topic section"
    let notesReq =
      hasNotes
      ? "5. USER NOTES `[N#]` & ACTION ITEMS: Personal notes were written by 'You'. Remove any past-tense events or personal observations wrongly placed in \(auditActionLabel) (move substantive ones to \(auditTopicLabel) with accurate attribution). Verify every genuine future task and condition is kept cleanly without emitting `- [x]` unless `[x]` was in User's notes.\n"
      : "5. REAL ACTION ITEMS ONLY: Ensure \(auditActionLabel) contains only genuine future follow-up tasks (remove any past-tense events, observations, or empty checkboxes).\n"

    let auditTitleAndSectionCheck =
      template == nil
      ? "1. TITLE, SUBTITLE, REVERSALS & EMPTY SECTIONS: Verify `Title:` clearly names the call kind and verified person/client (no dates, never invent names) and `Subtitle:` is 1-2 accurate, fact-first sentences summarizing what was discussed, decided, or planned (no bullets, no tags, no unverified numbers). Remove negative 'No firm decision' boilerplate and omit empty sections (`## Decisions`, `## Action items`, `## Open questions`). Compare the draft against the final section of the transcript and DELETE any earlier option that was later changed or rejected.\n"
        + "2. DECISIONS: Verify EVERY bullet in `## Decisions` was explicitly finalized unconditionally; move tentative items to `## Key points` or `## Open questions`.\n"
      : "1. TITLE, SUBTITLE, REVERSALS & EMPTY SECTIONS: Verify `Title:` clearly names the call kind and verified person/client (no dates, never invent names) and `Subtitle:` is 1-2 accurate, fact-first sentences summarizing what was discussed, decided, or planned (no bullets, no tags, no unverified numbers). Remove negative 'No firm decision' boilerplate and omit any empty template section. Compare the draft against the final section of the transcript and DELETE any earlier option that was later changed or rejected.\n"
        + "2. DECISIONS: Verify any listed decision was explicitly finalized unconditionally; move tentative items out of decisions.\n"

    let auditorSys =
      "You are an adversarial, zero-hallucination fact-checker auditing a junior analyst's \(langName) meeting summary "
      + "against the source transcript, metadata, and user's personal notes. "
      + "Accuracy STRICTLY overrides completeness: deleting or softening an unverified claim is ALWAYS right; "
      + "letting a factual mistake survive is a failure. "
      + "\(headerSubtitleRule(langName: langName)) Output ONLY the corrected clean summary "
      + (template.map { spec in
        let actionKeep =
          spec.actionSectionTitle.map {
            " Keep `- [ ]` task markers ONLY under `## \($0)` for genuine future tasks."
          } ?? ""
        return
          "using ONLY \(templateHeadingList(spec)) (omitting empty sections; zero commentary, zero `[T#]`/`[N#]` tags).\(actionKeep)"
      }
        ?? "using ONLY `## Overview`, `## Key points`, `## Decisions`, `## Action items`, `## Open questions` (or one short paragraph with no headings for very brief calls; omitting empty sections; zero commentary, zero `[T#]`/`[N#]` tags).")
      + miniExtraRules
      + templateFocusSuffix(template)

    var userParts = [
      "AUDIT TASK: Verify EVERY claim in the DRAFT SUMMARY below against the source transcript and metadata, then output the corrected final summary.\n"
        + "Check all 5 points strictly:\n"
        + auditTitleAndSectionCheck
        + "3. SELF-IDENTITY, TONE & SPEAKERS: Lead bullets with facts without robotic 'You noted / You discussed' filler. Refer to the user ONLY as 'You'/'your' (NEVER third-person by their own name from 'About you', nor as 'the interviewer', 'the host', or 'the user'). Verify every named person/company actually matches the transcript (NEVER swap two companies or speakers or merge speakers).\n"
        + "4. NUMBERS & QUALIFIERS: Verify every number, price, percentage, and date + qualifier verbatim against the transcript/notes.\n"
        + notesReq
        + "Output ONLY the corrected summary in pure \(langName) starting with `Title: ` followed by `Subtitle: `.\(alertsBlock)",
      "DRAFT SUMMARY TO AUDIT:\n\(draft)",
    ]
    if !factsBlock.isEmpty { userParts.append(factsBlock) }
    if !taggedNotes.isEmpty {
      userParts.append("User's personal notes (written by You during the call):\n\(taggedNotes)")
    }
    userParts.append("Source Transcript:\n\(cleanTx)\(endingBlock)")
    return [
      Message(role: "system", content: auditorSys),
      Message(role: "user", content: userParts.joined(separator: "\n\n")),
    ]
  }

  // MARK: - Deterministic guards & output scrubbing

  private static func englishWordNumbers(_ text: String) -> String {
    let words = allMatches(englishWordTokenRegex, in: text).compactMap { $0.first }
    var out: [String] = []
    var i = 0
    while i < words.count {
      let w = words[i]
      var val: Int?
      if let u = englishUnits[w] {
        val = u
        i += 1
      } else if let t = englishTens[w] {
        var v = t
        i += 1
        if i < words.count, let u = englishUnits[words[i]], u < 10 {
          v += u
          i += 1
        }
        val = v
      } else {
        i += 1
        continue
      }
      if let v = val {
        if i + 1 < words.count, words[i] == "point", let dec = englishUnits[words[i + 1]], dec < 10
        {
          out.append("\(v).\(dec)")
          i += 2
        } else {
          out.append(String(v))
        }
      }
    }
    return out.joined(separator: " ")
  }

  private static func normalizedHaystack(_ cleanTx: String, _ taggedNotes: String) -> String {
    let raw = (cleanTx + "\n" + taggedNotes).lowercased()
    let cyrK = replace(cyrillicKRegex, in: raw, with: "$1k")
    let noCommas = replace(thousandCommaSpaceRegex, in: cyrK, with: "")
    let noEuDots = replace(euroThousandDotRegex, in: noCommas, with: "")
    let dotDec = replace(euroDecimalCommaRegex, in: noCommas, with: ".")
    var forms = [
      raw, cyrK, noCommas, noEuDots, dotDec,
      replace(trailingZeroWholeRegex, in: dotDec, with: "$1"),
      replace(trailingZeroFracRegex, in: dotDec, with: "$1"),
    ]
    let enNums = englishWordNumbers(raw)
    if !enNums.isEmpty { forms.append(enNums) }
    var expanded: [String] = []
    for m in allMatches(unitExpansionRegex, in: noCommas) {
      let valStr = m[1].replacingOccurrences(of: ",", with: ".")
      if let val = Double(valStr), let mult = unitMultipliers[m[2]] {
        expanded.append(String(Int((val * mult).rounded())))
      }
    }
    if !expanded.isEmpty { forms.append(expanded.joined(separator: " ")) }
    return forms.joined(separator: "\n")
  }

  private static func containsStandaloneToken(_ tok: String, in hay: String) -> Bool {
    guard !tok.isEmpty else { return false }
    let re = regex(#"(?<!\d)"# + NSRegularExpression.escapedPattern(for: tok) + #"(?!\d)"#)
    return matches(re, hay)
  }

  static func findUngroundedNumbers(_ text: String, cleanTx: String, taggedNotes: String)
    -> [String]
  {
    let hay = normalizedHaystack(cleanTx, taggedNotes)
    var flagged: [String] = []
    var seen: Set<String> = []
    for line in text.components(separatedBy: .newlines) {
      var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if s.isEmpty || s.hasPrefix("##") { continue }
      s = replace(listNumPrefixRegex, in: s, with: "")
      for m in allMatches(numTokenRegex, in: s) {
        let tok = m[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSep = tok.contains(",") || tok.contains(".")
        let norm = tok.replacingOccurrences(of: ",", with: "").replacingOccurrences(
          of: " ", with: "")
        let normDot = tok.replacingOccurrences(of: " ", with: "").replacingOccurrences(
          of: ",", with: ".")
        if !hasSep, matches(digitsOnlyRegex, norm), let v = Int(norm), v <= 31 { continue }
        var cands: Set<String> = [tok.lowercased(), norm, normDot]
        for baseC in [norm, normDot] where baseC.contains(".") {
          var stripped = baseC
          while stripped.hasSuffix("0") { stripped.removeLast() }
          if stripped.hasSuffix(".") { stripped.removeLast() }
          if !stripped.isEmpty { cands.insert(stripped) }
        }
        if norm.contains("."), !matches(twoDecimalsRegex, norm) {
          cands.insert(norm.replacingOccurrences(of: ".", with: ""))
        }
        if matches(leadingZeroDigitsRegex, norm), let v = Int(norm) {
          cands.insert(String(v))
        }
        if cands.contains(where: { matches(digitsOnlyRegex, $0) && (Int($0) ?? 99) <= 31 }) {
          continue
        }
        if cands.contains(where: { containsStandaloneToken($0, in: hay) }) { continue }
        if !seen.contains(tok) {
          seen.insert(tok)
          flagged.append(tok)
          if flagged.count >= 8 { return flagged }
        }
      }
    }
    return flagged
  }

  static func findMissingNotes(_ text: String, taggedNotes: String) -> [String] {
    guard !taggedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
    let textNorm = normalizedHaystack(text, "")
    var missing: [String] = []
    for rawLine in taggedNotes.components(separatedBy: .newlines) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty { continue }
      let body = replace(notePrefixRegex, in: line, with: "").trimmingCharacters(
        in: .whitespacesAndNewlines)
      let bodyLower = body.lowercased()

      var numAnchors: [(String, String)] = []
      for m in allMatches(noteNumberAnchorRegex, in: body) {
        let t = m[0]
        for part in t.components(separatedBy: CharacterSet(charactersIn: "/:-")) where !part.isEmpty
        {
          let strippedZero = String(
            part.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "0" }))
          let pClean = strippedZero.isEmpty ? "0" : strippedZero
          let pDot = pClean.replacingOccurrences(of: ",", with: ".")
          if pClean.count >= 2 || t.contains("/") || t.contains(".") || t.contains("-") {
            numAnchors.append((pClean, pDot))
          }
        }
      }
      var numHit = true
      if !numAnchors.isEmpty {
        numHit = false
        outer: for (a1, a2) in numAnchors {
          for cand in [a1, a2] where containsStandaloneToken(cand, in: textNorm) {
            numHit = true
            break outer
          }
        }
      }

      var condMissing = false
      for (_, pats) in noteConditionGroups {
        let inNote = pats.contains { matches(regex($0), bodyLower) }
        if inNote, !pats.contains(where: { matches(regex($0), textNorm) }) {
          condMissing = true
          break
        }
      }

      if (!numAnchors.isEmpty && !numHit) || condMissing {
        missing.append(line)
        if missing.count >= 6 { return missing }
      }
    }
    return missing
  }

  public static func stripInlineThink(_ text: String) -> String {
    var cleaned = text
    if cleaned.contains("<channel|>") {
      cleaned = replace(channelThinkRegex, in: cleaned, with: "")
      if let range = cleaned.range(of: "<channel|>", options: .backwards) {
        cleaned = String(cleaned[range.upperBound...])
      }
    }
    if cleaned.contains("<think>") {
      cleaned = replace(thinkBlockRegex, in: cleaned, with: "")
      if let range = cleaned.range(of: "<think>") {
        cleaned = String(cleaned[..<range.lowerBound])
      }
    }
    return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func sanitizeCheckboxes(_ text: String, taggedNotes: String) -> String {
    if taggedNotes.lowercased().contains("[x]") { return text }
    let repl = taggedNotes.contains("[ ]") ? "$1[ ] " : "$1"
    return replace(checkboxDoneRegex, in: text, with: repl)
  }

  static func scrubEmptyCheckboxes(_ text: String) -> String {
    let lines = text.components(separatedBy: .newlines)
    var kept: [String] = []
    var removed = false
    for line in lines {
      if matches(emptyCheckboxLineRegex, line) {
        removed = true
        continue
      }
      kept.append(line)
    }
    guard removed else { return text }

    var cleaned: [String] = []
    var i = 0
    while i < kept.count {
      let line = kept[i]
      if line.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("## ") {
        var j = i + 1
        while j < kept.count, kept[j].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          j += 1
        }
        if j == kept.count
          || kept[j].trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("## ")
        {
          i = j
          continue
        }
      }
      cleaned.append(line)
      i += 1
    }
    let joined = cleaned.joined(separator: "\n")
    return replace(regex(#"\n{3,}"#), in: joined, with: "\n\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func scrubEmptyPlaceholderSections(
    _ text: String, template: MeetingSummaryTemplateSpec? = nil
  ) -> String {
    let lines = text.components(separatedBy: .newlines)
    var sections: [(heading: String?, body: [String])] = []
    var currentHeading: String? = nil
    var currentBody: [String] = []
    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix("## ") {
        if currentHeading != nil || !currentBody.isEmpty {
          sections.append((currentHeading, currentBody))
        }
        currentHeading = trimmed
        currentBody = []
      } else {
        currentBody.append(line)
      }
    }
    if currentHeading != nil || !currentBody.isEmpty {
      sections.append((currentHeading, currentBody))
    }

    var keptBlocks: [String] = []
    for (heading, bodyLines) in sections {
      var trimmedBody = bodyLines
      while let first = trimmedBody.first,
        first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        trimmedBody.removeFirst()
      }
      while let last = trimmedBody.last,
        last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        trimmedBody.removeLast()
      }
      if let heading {
        let lowerHeading = heading.lowercased()
        let isOptionalSection =
          template.map { $0.optionalLowercasedHeadings.contains(lowerHeading) }
          ?? (lowerHeading == "## decisions" || lowerHeading == "## action items"
            || lowerHeading == "## open questions")
        let nonEmpty = trimmedBody.filter {
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if isOptionalSection {
          if nonEmpty.isEmpty { continue }
          if nonEmpty.allSatisfy({
            matches(
              emptyNegativeSectionBodyRegex, $0.trimmingCharacters(in: .whitespacesAndNewlines))
          }) {
            continue
          }
        }
        if lowerHeading == "## overview", !nonEmpty.isEmpty {
          var bodyText = trimmedBody.joined(separator: "\n")
          let stripped = replace(leadingOverviewNoDecisionRegex, in: bodyText, with: "")
          if !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyText = stripped
          }
          if template != nil {
            bodyText = replace(inlineCheckboxPrefixRegex, in: bodyText, with: "$1")
          }
          keptBlocks.append("\(heading)\n\(bodyText)")
          continue
        }
        let actionHeading =
          template.map { $0.actionSectionTitle.map { "## \($0.lowercased())" } ?? "" }
          ?? "## action items"
        if lowerHeading != actionHeading {
          let normalized = trimmedBody.map {
            replace(inlineCheckboxPrefixRegex, in: $0, with: "$1")
          }
          keptBlocks.append("\(heading)\n\(normalized.joined(separator: "\n"))")
          continue
        }
        keptBlocks.append("\(heading)\n\(trimmedBody.joined(separator: "\n"))")
      } else if !trimmedBody.isEmpty {
        keptBlocks.append(trimmedBody.joined(separator: "\n"))
      }
    }
    return keptBlocks.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Orchestration

  static func write(
    transcript: String, notes: String, facts: String, window: MeetingSummary.Window,
    callTimeoutSeconds: Double, admit: MeetingSummary.Admit,
    complete: @escaping MeetingSummary.Complete
  ) async throws -> MeetingSummary.Written {
    let taggedTx = ensureTaggedTurns(transcript)
    let taggedNotes = ensureTaggedNotes(notes)
    let cleanTx = stripTPrefixes(taggedTx)
    let lang = detectLanguageCode(transcript: cleanTx)
    let factsBlock = renderGroundedFactsBlock(
      rawFacts: facts, cleanTx: cleanTx, customVocabularyHint: window.customVocabularyHint)
    let hasNotes = !taggedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let template = window.template
    let system = buildV52mSystemPrompt(langCode: lang, hasNotes: hasNotes, template: template)
    let templatePromptOverhead =
      template.map { spec in
        estimateGemmaTokens(spec.markdownHeadings.joined(separator: " ") + " " + spec.guidance)
      } ?? 0

    let headroom = 3584
    let overhead =
      estimateGemmaTokens(system) + estimateGemmaTokens(factsBlock)
      + estimateGemmaTokens(taggedNotes) + templatePromptOverhead + headroom + 3600
    let singleLimit = min(max(4_000, window.contextTokens - overhead), 40_000)
    let txToks = estimateGemmaTokens(cleanTx)
    var calls = 0

    func invoke(_ messages: [Message], stage: String) async throws -> String {
      try Task.checkCancellation()
      try await admit()
      calls += 1
      let data = try JSONEncoder().encode(messages)
      guard let json = String(data: data, encoding: .utf8) else {
        throw MeetingSummary.Failure.providerFailed
      }
      let raw: String
      do {
        raw = try await withThrowingTimeout(seconds: callTimeoutSeconds) {
          try await complete(stage, json)
        }
      } catch is TimeoutError {
        throw MeetingSummary.Failure.timedOut
      } catch is CancellationError {
        throw MeetingSummary.Failure.cancelled
      }
      return stripInlineThink(raw)
    }

    func invokeCompactRetry(
      _ messages: [Message], stage: String, compactPrefix: String
    ) async throws -> String {
      do {
        return try await invoke(messages, stage: stage)
      } catch MeetingSummary.Failure.truncated {
        guard messages.count >= 2 else { throw MeetingSummary.Failure.truncated }
        let alt = [
          messages[0], Message(role: "user", content: compactPrefix + messages[1].content),
        ]
        return try await invoke(alt, stage: stage)
      }
    }

    func isContextOverflowError(_ error: Error) -> Bool {
      if case LLMError.classified(.inputTooLong) = error { return true }
      let msg = String(describing: error).lowercased()
      return msg.contains("inputtoolong") || msg.contains("exceed_context")
        || msg.contains("context")
    }

    func finalize(_ draft: String, sourceTx: String) async throws -> (text: String, auditRan: Bool)
    {
      let flaggedNums = findUngroundedNumbers(draft, cleanTx: cleanTx, taggedNotes: taggedNotes)
      let missingNotes = findMissingNotes(draft, taggedNotes: taggedNotes)
      let shouldAudit = !flaggedNums.isEmpty || !missingNotes.isEmpty
      var finalOut = draft
      var auditRan = false
      if shouldAudit {
        let auditMsgs = buildIndependentAuditorMessages(
          draft: draft, cleanTx: sourceTx, factsBlock: factsBlock, taggedNotes: taggedNotes,
          langCode: lang, txToks: txToks, flaggedNumbers: flaggedNums, missingNotes: missingNotes,
          template: template)
        auditRan = true
        do {
          let audited = try await invokeCompactRetry(
            auditMsgs, stage: "pass2_audit", compactPrefix: "KEEP CONCISE UNDER 320 WORDS.\n\n")
          if !audited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalOut = audited
          }
        } catch MeetingSummary.Failure.cancelled {
          throw MeetingSummary.Failure.cancelled
        } catch is CancellationError {
          throw MeetingSummary.Failure.cancelled
        } catch {
          finalOut = draft
        }
      }
      let sanitized = sanitizeCheckboxes(finalOut, taggedNotes: taggedNotes)
      let scrubbedEmpty = scrubEmptyCheckboxes(sanitized)
      let scrubbed = scrubEmptyPlaceholderSections(scrubbedEmpty, template: template)
      return (scrubbed, auditRan)
    }

    func runChunked(budgetCap: Int? = nil) async throws -> (text: String, auditRan: Bool) {
      let defaultChunk = min(18_000, max(6_000, Int(Double(max(singleLimit, 8_000)) * 0.72)))
      let chunkBudget = budgetCap.map { min($0, defaultChunk) } ?? defaultChunk
      let taggedChunks = chunkTaggedTurns(taggedTx, chunkTokenBudget: chunkBudget, overlapTurns: 1)
      let langName = languageName(for: lang)

      func mapChunk(_ taggedChunk: String, partIndex: Int, totalParts: Int, allowSplit: Bool)
        async throws -> [String]
      {
        let cleanChunk = stripTPrefixes(taggedChunk)
        let hdr =
          mapV51PromptTemplate
          .replacingOccurrences(of: "{part_idx}", with: "\(partIndex)")
          .replacingOccurrences(of: "{total_parts}", with: "\(totalParts)")
          .replacingOccurrences(of: "{lang_name}", with: langName)
        var mpParts = [hdr]
        if !factsBlock.isEmpty { mpParts.append(factsBlock) }
        if !taggedNotes.isEmpty {
          mpParts.append("User's personal notes (written by You):\n\(taggedNotes)")
        }
        mpParts.append("Transcript part \(partIndex) of \(totalParts):\n\(cleanChunk)")
        let mp = mpParts.joined(separator: "\n\n")
        do {
          return [
            try await invoke(
              [Message(role: "system", content: system), Message(role: "user", content: mp)],
              stage: "map:\(partIndex)/\(totalParts)")
          ]
        } catch {
          if error is CancellationError { throw error }
          if case MeetingSummary.Failure.cancelled = error { throw error }
          let shouldSplit =
            allowSplit
            && (({
              if case MeetingSummary.Failure.truncated = error { return true }
              return isContextOverflowError(error)
            })())
          if shouldSplit, let (left, right) = splitChunkInHalf(taggedChunk) {
            return try await mapChunk(
              left, partIndex: partIndex, totalParts: totalParts, allowSplit: false)
              + mapChunk(right, partIndex: partIndex, totalParts: totalParts, allowSplit: false)
          }
          throw error
        }
      }

      var extracts: [String] = []
      for (idx, chunk) in taggedChunks.enumerated() {
        extracts.append(
          contentsOf: try await mapChunk(
            chunk, partIndex: idx + 1, totalParts: taggedChunks.count, allowSplit: true))
      }
      let joined = extracts.enumerated()
        .map { "Part \($0.offset + 1) Evidence:\n\($0.element)" }
        .joined(separator: "\n\n")
      let rp = buildV51ReducePrompt(
        joinedExtracts: joined, factsBlock: factsBlock, taggedNotes: taggedNotes, langCode: lang,
        template: template)
      let draft = try await invokeCompactRetry(
        [Message(role: "system", content: system), Message(role: "user", content: rp)],
        stage: "pass1_reduce", compactPrefix: "KEEP CONCISE UNDER 320 WORDS.\n\n")
      return try await finalize(draft, sourceTx: joined)
    }

    let result: (text: String, auditRan: Bool)
    if txToks <= singleLimit {
      let p1 = buildV51OnePassPrompt(
        cleanTx: cleanTx, factsBlock: factsBlock, taggedNotes: taggedNotes, langCode: lang,
        txToks: txToks, template: template)
      do {
        let draft = try await invokeCompactRetry(
          [Message(role: "system", content: system), Message(role: "user", content: p1)],
          stage: "pass1", compactPrefix: "KEEP CONCISE UNDER 280 WORDS.\n\n")
        result = try await finalize(draft, sourceTx: cleanTx)
      } catch {
        if isContextOverflowError(error) {
          result = try await runChunked(
            budgetCap: min(18_000, max(8_000, Int(Double(singleLimit) * 0.55))))
        } else {
          throw error
        }
      }
    } else {
      result = try await runChunked()
    }

    let finalTrimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !finalTrimmed.isEmpty else { throw MeetingSummary.Failure.empty }
    return MeetingSummary.Written(
      text: finalTrimmed,
      inParts: calls > (result.auditRan ? 2 : 1))
  }
}
