import EnviousWisprCore
import Foundation
import Testing

@Suite("MeetingSummarySourceLookup (#5747)", .tags(.productOutcome))
struct MeetingSummarySourceLookupTests {
  private struct Case {
    let name: String
    let claim: String
    let turns: [MeetingSummarySourceLookup.TurnCandidate]
    let notes: [MeetingSummarySourceLookup.NoteCandidate]
    let expected: MeetingSummarySourceLookup.Target?
  }

  private static func turn(_ id: String, _ text: String, _ startMs: Int = 1_000)
    -> MeetingSummarySourceLookup.TurnCandidate
  {
    MeetingSummarySourceLookup.TurnCandidate(
      id: id, speaker: "Speaker", text: text, startMs: startMs)
  }

  private static func note(_ id: UUID, _ text: String, _ ms: Int? = 2_000)
    -> MeetingSummarySourceLookup.NoteCandidate
  {
    MeetingSummarySourceLookup.NoteCandidate(blockID: id, text: text, startedAtMs: ms)
  }

  @Test(
    "labeled eval matrix: paraphrases, repeated figures, negations, unit/currency conflicts, reversals, ambiguity"
  )
  func labeledMatrix() {
    let n1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let n2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    let cases: [Case] = [
      // Valid paraphrases / exact matches
      Case(
        name: "paraphrase pricing renewal",
        claim: "Customer expects Acme renewal pricing around $45,000 before October",
        turns: [
          Self.turn("t1", "We opened with introductions and agenda items.", 100),
          Self.turn(
            "t2", "For the Acme renewal, pricing should land around $45,000 before October closes.",
            200),
          Self.turn("t3", "Let us check the weather forecast.", 300),
        ],
        notes: [],
        expected: .turn("t2")),
      Case(
        name: "note match",
        claim: "Send migration checklist to Diana by Thursday",
        turns: [Self.turn("t1", "We talked briefly about quarterly hiring goals.")],
        notes: [Self.note(n1, "Action: send migration checklist to Diana by Thursday")],
        expected: .note(n1)),
      Case(
        name: "numeric anchor uniquely identifies turn",
        claim: "Tax savings estimated at $14,000 per year",
        turns: [
          Self.turn("t1", "Jersey City housing options looked promising for safety.", 100),
          Self.turn(
            "t2", "Moving out of the city gives roughly $14,000 per year in tax savings.", 200),
        ],
        notes: [],
        expected: .turn("t2")),
      Case(
        name: "markdown bullet prefix stripped",
        claim: "- [ ] Share **SOC2** audit report with compliance",
        turns: [
          Self.turn("t1", "Please share the SOC2 audit report with compliance right away.", 100),
          Self.turn("t2", "Thanks everyone for joining today.", 200),
        ],
        notes: [],
        expected: .turn("t1")),
      Case(
        name: "specific multi-word decision",
        claim: "Approved moving staging database to Oregon region",
        turns: [
          Self.turn("t1", "We discussed analytics dashboards and chart colors.", 100),
          Self.turn(
            "t2", "Everyone approved moving the staging database to the Oregon region.", 200),
        ],
        notes: [],
        expected: .turn("t2")),
      Case(
        name: "security review note match",
        claim: "Schedule SSO penetration test with external vendor",
        turns: [Self.turn("t1", "Lunch break is at noon tomorrow.")],
        notes: [Self.note(n2, "Schedule SSO penetration test with external vendor next sprint")],
        expected: .note(n2)),
      Case(
        name: "latency benchmark match",
        claim: "Parakeet decoder averaged 420 ms on M4 hardware",
        turns: [
          Self.turn(
            "t1", "The Parakeet decoder averaged 420 ms on M4 hardware during testing.", 100),
          Self.turn("t2", "Marketing wants fresh screenshots for the homepage.", 200),
        ],
        notes: [],
        expected: .turn("t1")),
      Case(
        name: "onboarding flow match",
        claim: "FaceTime detection defaults off for fresh installations",
        turns: [
          Self.turn(
            "t1", "FaceTime detection defaults off on fresh installations so users opt in.", 100),
          Self.turn("t2", "Next topic is office snacks.", 200),
        ],
        notes: [],
        expected: .turn("t1")),

      // Negation / polarity conflicts (must reject)
      Case(
        name: "negation contradiction (claim positive, turn negated)",
        claim: "Approved shipping the legacy importer this week",
        turns: [Self.turn("t1", "We did not approve shipping the legacy importer this week.")],
        notes: [],
        expected: nil),
      Case(
        name: "negation contradiction (claim negated, turn positive)",
        claim: "Team never agreed to raise enterprise pricing",
        turns: [Self.turn("t1", "The team agreed to raise enterprise pricing next quarter.")],
        notes: [],
        expected: nil),
      Case(
        name: "cancelled contradiction",
        claim: "Proceed with Friday migration window",
        turns: [
          Self.turn("t1", "We cancelled and refused to proceed with the Friday migration window.")
        ],
        notes: [],
        expected: nil),
      Case(
        name: "rejected option",
        claim: "Selected annual billing discount for pilot",
        turns: [Self.turn("t1", "We rejected the selected annual billing discount for the pilot.")],
        notes: [],
        expected: nil),

      // Period / unit / currency conflicts (must reject)
      Case(
        name: "period conflict year vs month",
        claim: "Subscription costs $120 per year",
        turns: [Self.turn("t1", "The subscription costs $120 per month on the standard tier.")],
        notes: [],
        expected: nil),
      Case(
        name: "currency conflict USD vs GBP",
        claim: "Budget cap is $5000 for design assets",
        turns: [Self.turn("t1", "Budget cap is £5000 for design assets.")],
        notes: [],
        expected: nil),
      Case(
        name: "numeric mismatch on same topic",
        claim: "Contract renewal increased by 25 percent",
        turns: [Self.turn("t1", "Contract renewal increased by 10 percent after discount.")],
        notes: [],
        expected: nil),

      // Ambiguous close ties / repeated figures (must reject)
      Case(
        name: "ambiguous identical runner-up turns",
        claim: "Review Q3 roadmap milestones with engineering",
        turns: [
          Self.turn("t1", "Let us review Q3 roadmap milestones with engineering today.", 100),
          Self.turn("t2", "Let us review Q3 roadmap milestones with engineering tomorrow.", 200),
        ],
        notes: [],
        expected: nil),
      Case(
        name: "repeated bare figure across unrelated turns",
        claim: "Discussed budget figure 15000",
        turns: [
          Self.turn("t1", "Travel budget figure 15000 was estimated.", 100),
          Self.turn("t2", "Events budget figure 15000 was estimated.", 200),
        ],
        notes: [],
        expected: nil),

      Case(
        name: "shared dollar amount alone never links unrelated topic (Codex R1 P2)",
        claim: "Acme renewal approved at $15,000",
        turns: [
          Self.turn("t1", "For Acme, that gets the green light. It comes to fifteen thousand.", 100),
          Self.turn("t2", "The office catering estimate is $15,000.", 200),
        ],
        notes: [],
        expected: nil),
      Case(
        name: "conflicting figure rejected even when Q3 label matches (Cloud Codex P2)",
        claim: "Q3 contract renewal increased by 25 percent",
        turns: [
          Self.turn("t1", "Q3 contract renewal increased by 10 percent after discount.", 100),
        ],
        notes: [],
        expected: nil),
      Case(
        name: "curly apostrophe negation rejected (Cloud Codex P2)",
        claim: "Ship the legacy importer this week",
        turns: [
          Self.turn("t1", "We don\u{2019}t ship the legacy importer this week.", 100),
        ],
        notes: [],
        expected: nil),
      Case(
        name: "unit conflict ms vs seconds rejected (Cloud Codex P2)",
        claim: "Decoder latency averaged 420 ms",
        turns: [
          Self.turn("t1", "Decoder latency averaged 420 seconds during testing.", 100),
        ],
        notes: [],
        expected: nil),
      // Weak overlap (must reject)
      Case(
        name: "weak unrelated claim",
        claim: "Reflected on personal communication style during stressful moments",
        turns: [
          Self.turn("t1", "Deployment pipeline finished in four minutes."),
          Self.turn("t2", "Database backup rotated cleanly overnight."),
        ],
        notes: [],
        expected: nil),
    ]

    var returned = 0
    var truePositives = 0
    var eligible = 0
    var correctEligible = 0

    for testCase in cases {
      let result = MeetingSummarySourceLookup.bestMatch(
        for: testCase.claim, turns: testCase.turns, notes: testCase.notes)
      if let expected = testCase.expected {
        eligible += 1
        if result?.target == expected {
          correctEligible += 1
        }
      }
      if let target = result?.target {
        returned += 1
        if target == testCase.expected {
          truePositives += 1
        }
      }
      #expect(
        result?.target == testCase.expected,
        "Case '\(testCase.name)' expected \(String(describing: testCase.expected)) got \(String(describing: result?.target))"
      )
    }

    let precision = returned > 0 ? Double(truePositives) / Double(returned) : 1.0
    let coverage = eligible > 0 ? Double(correctEligible) / Double(eligible) : 1.0
    print(
      String(
        format:
          "MeetingSummarySourceLookup eval: precision=%.1f%% (%d/%d), coverage=%.1f%% (%d/%d)",
        precision * 100, truePositives, returned, coverage * 100, correctEligible, eligible))
    #expect(precision >= 0.90)
    #expect(coverage >= 0.85)
  }
}
