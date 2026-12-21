import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// #5466: when these fail, a Google Voice call recording loses the other party's name: the far
/// voice stays "Speaker 1", the meeting has no "Call with" title or summary line, or History
/// search cannot find the call by name or number. Some failures are worse: a phone number shown
/// as a speaker, or one name put on a call that was merged with a second caller.
///
/// The page trees copy the shape read from Google Voice in Chrome on 2026-12-18 (an outgoing call
/// to a number, to a saved contact, and an incoming call from a saved contact); the names and
/// numbers here are made up.
@Suite("Google Voice caller", .tags(.productOutcome))
struct GoogleVoiceCallerTests {
  private static let url = "https://voice.google.com/u/2/calls"
  private static let number = "\u{202A}(203) 555-0142\u{202C}"
  private static let dana = "Dana Lee"

  private static func text(_ value: String) -> CallAXNode {
    CallAXNode(role: "AXStaticText", value: value)
  }

  private static func party(_ texts: [String]) -> CallAXNode {
    CallAXNode(
      role: "AXGroup", description: texts.first,
      domClassList: ["cdk-visually-hidden", "ng-star-inserted"], children: texts.map(text))
  }

  private static func group(_ className: String, _ texts: [String]) -> CallAXNode {
    CallAXNode(role: "AXGroup", domClassList: [className, "ng-star-inserted"], children: texts.map(text))
  }

  /// The page as Google Voice draws it: `parties` empty means no call is ringing or running; the
  /// contact's number sits in the `remote-display-subtitle` group beside the party group, and the
  /// status in its own `status` group.
  private static func page(
    _ parties: [[String]]?, subtitle: [String] = [], status: String = "Calling…", url: String = url
  ) -> CallAXDocument {
    var panel: [CallAXNode] = []
    if let parties {
      panel.append(
        CallAXNode(
          role: "AXGroup", description: "Ongoing call",
          domClassList: ["active-call", "ng-tns-c3-1"],
          children: [
            CallAXNode(
              role: "AXHeading", title: "Ongoing call", domClassList: ["cdk-visually-hidden"])
          ] + parties.map(party) + [
            group("remote-display-subtitle", subtitle), group("status", [status]),
            CallAXNode(role: "AXButton", description: "Hang up"),
          ]))
    }
    return CallAXDocument(
      url: url,
      root: CallAXNode(
        role: "AXWebArea",
        children: [
          CallAXNode(
            role: "AXGroup", description: "Call panel", domClassList: ["root"], children: panel)
        ]))
  }

  // MARK: - Reading the page

  @Test("a number-only call reads the number without its direction marks, and no name")
  func readsANumber() {
    let panel = GoogleVoicePanelReader.read(documents: [Self.page([[Self.number]])])
    #expect(panel?.parties == [.init(name: nil, number: "(203) 555-0142")])
  }

  @Test("a saved contact reads its name and number; the localized status line is ignored")
  func readsAContact() {
    for status in ["Incoming call", "Elapsed time 13 seconds", "Appel en cours"] {
      let panel = GoogleVoicePanelReader.read(
        documents: [Self.page([[Self.dana]], subtitle: [Self.number], status: status)])
      #expect(panel?.parties == [.init(name: Self.dana, number: "(203) 555-0142")])
    }
    // A subtitle that is not a number (a place, a label) gives no number.
    let place = GoogleVoicePanelReader.read(
      documents: [Self.page([[Self.dana]], subtitle: ["Connecticut"])])
    #expect(place?.parties == [.init(name: Self.dana, number: nil)])
  }

  @Test("no call shows no party; no Google Voice page or two of them is not read at all")
  func readsOnlyOnePage() {
    #expect(GoogleVoicePanelReader.read(documents: [Self.page(nil)])?.parties == [])
    #expect(
      GoogleVoicePanelReader.read(documents: [Self.page([[Self.dana]], url: "https://example.com")])
        == nil)
    #expect(
      GoogleVoicePanelReader.read(documents: [Self.page([[Self.dana]]), Self.page([["Ana"]])])
        == nil)
  }

  @Test("a merged call reads both parties")
  func readsAMergedCall() {
    let panel = GoogleVoicePanelReader.read(
      documents: [
        Self.page([[Self.dana], ["\u{202A}+1 800-555-0199\u{202C}"]], subtitle: [Self.number])
      ])
    // With two parties the subtitle number belongs to no one.
    #expect(
      panel?.parties == [.init(name: Self.dana, number: nil), .init(name: nil, number: "+1 800-555-0199")])
  }

  @Test("a label is a number only when it is written like one, with 7 to 15 digits")
  func tellsNamesFromNumbers() {
    #expect(CallerLabel.kind(Self.number) == .number)
    #expect(CallerLabel.kind("+44 20 7946 0958") == .number)
    #expect(CallerLabel.kind("911") == .name)
    #expect(CallerLabel.kind("Suite 200 Desk") == .name)
    #expect(CallerLabel.digits(Self.number) == "2035550142")
  }

  // MARK: - Collecting stretches

  private static func collect(_ readings: [(Int, [[String]]?)]) -> CallSpeakerSegment {
    var accumulator = CallSpeakerAccumulator(surface: .googleVoice, rules: nil, lag: nil)
    for (ms, parties) in readings {
      let reading = parties.map { GoogleVoicePanelReader.reading(documents: [page($0)]) } ?? nil
      accumulator.add(
        reading, context: CallCaptureContext(completeness: .complete, scope: .resolved),
        observationMs: ms)
    }
    return accumulator.segment(endMs: 60_000, endReason: .recordingEnded)
  }

  @Test("one named party read every half second makes one stretch; a number only makes none")
  func collectsAStretch() {
    let named = Self.collect((0...40).map { ($0 * 500, [[Self.dana, Self.number, "x"]]) })
    #expect(
      named.callers?.stretches == [CallerStretch(caller: Self.dana, firstMs: 0, lastMs: 20_000)])
    #expect(named.callers?.multiParty == false)
    #expect(named.source == .app)
    let number = Self.collect((0...40).map { ($0 * 500, [[Self.number, "x"]]) })
    #expect(number.callers?.stretches == [])
  }

  @Test("a page with no Google Voice call ends the stretch; a second party marks the call merged")
  func endsAndMerges() {
    var readings: [(Int, [[String]]?)] = (0...10).map { ($0 * 500, [[Self.dana, "x"]]) }
    readings.append((5_500, []))
    readings += (12...20).map { ($0 * 500, [[Self.dana, "x"]]) }
    readings.append((10_500, [[Self.dana, "x"], ["Ana", "x"]]))
    let segment = Self.collect(readings.sorted { $0.0 < $1.0 })
    #expect(
      segment.callers?.stretches.first
        == CallerStretch(caller: Self.dana, firstMs: 0, lastMs: 5_000))
    #expect(segment.callers?.multiParty == true)
  }

  @Test("the saved file keeps the stretches and the merge mark")
  func savesStretches() throws {
    let segment = Self.collect((0...40).map { ($0 * 500, [[Self.dana, "x"]]) })
    let log = CallSpeakerLog(rules: nil, segments: [segment])
    let read = try JSONDecoder().decode(CallSpeakerLog.self, from: JSONEncoder().encode(log))
    #expect(read.segments.first?.callers == segment.callers)
    #expect(read.segments.first?.surface == .googleVoice)
  }

  // MARK: - Naming the far voice

  private static func turn(_ start: Int, _ end: Int) -> Turn {
    Turn(
      id: "t\(start)", speakerId: "sys:S1", startMs: start, endMs: end, originalTextRange: 0..<1,
      wasPolished: true, granularity: .word)
  }

  private static func propose(_ callers: CallSpeakerCallers) -> MeetingNamingResult {
    let segment = CallSpeakerSegment(
      startMs: 0, endMs: 60_000, endReason: .recordingEnded, surface: .googleVoice, source: .app,
      status: .observed, lag: nil, roster: CallSpeakerRoster(names: [dana], selfNames: []),
      rosterFromParticipantList: false, observations: [], callers: callers)
    return MeetingSpeakerNamer.propose(
      composition: MeetingComposition(
        text: "x", turns: [turn(1_000, 40_000)], speakerNames: ["sys:S1": "Speaker 1"],
        echoTurnIDs: [], speakerCount: 1),
      eligibility: MeetingNamingEligibility(
        callSpeakerIDs: ["sys:S1"], callSpeech: [MeetingNamingInterval(startMs: 0, endMs: 60_000)!],
        markers: []),
      log: CallSpeakerLog(rules: nil, segments: [segment]))
  }

  @Test("the caller names the call voice after 15 seconds; a shorter or merged call names nobody")
  func namesTheCaller() {
    let long = [CallerStretch(caller: Self.dana, firstMs: 0, lastMs: 30_000)]
    #expect(
      Self.propose(.init(stretches: long, multiParty: false)).proposals == ["sys:S1": Self.dana])
    #expect(Self.propose(.init(stretches: long, multiParty: true)).proposals.isEmpty)
    let short = [CallerStretch(caller: Self.dana, firstMs: 0, lastMs: 10_000)]
    #expect(Self.propose(.init(stretches: short, multiParty: false)).proposals.isEmpty)
    // The edge itself (#5466 G3: at least 15 s): 14,999 ms names nobody, 15,000 ms names.
    let under = [CallerStretch(caller: Self.dana, firstMs: 1_000, lastMs: 15_999)]
    #expect(Self.propose(.init(stretches: under, multiParty: false)).proposals.isEmpty)
    let edge = [CallerStretch(caller: Self.dana, firstMs: 1_000, lastMs: 16_000)]
    #expect(
      Self.propose(.init(stretches: edge, multiParty: false)).proposals == ["sys:S1": Self.dana])
  }

  // MARK: - Facts, summary, search and usage counts

  private static let context = MeetingContext(facts: [
    CallPartyFact(name: dana, number: "(203) 555-0142")!.fact(
      source: MeetingFact.googleVoicePageSource, capturedAt: Date(timeIntervalSinceReferenceDate: 0)
    ),
    CallPartyFact(name: nil, number: "+1 800-555-0199")!.fact(
      source: MeetingFact.googleVoicePageSource, capturedAt: Date(timeIntervalSinceReferenceDate: 0)
    ),
  ])

  @Test("the summary is told the caller's name, never a number, on both summary routes")
  func tellsTheSummary() {
    let facts = MeetingPromptFacts(
      startedAt: Date(timeIntervalSinceReferenceDate: 0), recordedDurationMs: 60_000,
      callApp: .googleVoice, context: Self.context)
    let block = MeetingSummary.factsBlock(facts, timeZone: TimeZone(identifier: "UTC")!)
    #expect(block.contains("Call with: Dana Lee"))
    #expect(!block.contains("555"))
    let grounded = EGMSummaryRecipe.renderGroundedFactsBlock(rawFacts: block, cleanTx: "")
    #expect(grounded.contains("Call with (the other party on this phone call): Dana Lee"))
  }

  @Test("History search finds the call by name, by the number as shown and by its digits")
  func searchesTheCall() {
    let terms = Self.context.searchTerms
    #expect(terms.contains(Self.dana))
    #expect(terms.contains("(203) 555-0142"))
    #expect(terms.contains("2035550142"))
    #expect(terms.contains("18005550199"))
  }

  @Test("meeting.ended says whether the caller was read, as a yes or no, and only when known")
  @MainActor func reportsTheRead() {
    func props(_ read: Bool?) -> [String: Any] {
      TelemetryService.meetingEndedProperties(
        MeetingEndedTelemetry(
          outcome: .ready, entryPoint: .menu, durationSeconds: 60, microphoneTrack: .captured,
          callSoundTrack: .captured, engine: .parakeet, speakerCount: 2, processingSeconds: 5,
          audioSeconds: 60, yieldCount: 0, gapCount: 0, echoHiddenCount: 0, diskStopped: false,
          summaryPlan: .off, hasNotes: false, callerRead: read))
    }
    #expect(props(true)["caller_read"] as? Bool == true)
    #expect(props(false)["caller_read"] as? Bool == false)
    #expect(props(nil)["caller_read"] == nil)
  }
}
