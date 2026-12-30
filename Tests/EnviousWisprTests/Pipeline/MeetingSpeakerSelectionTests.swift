import Foundation
import Testing

@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprPipeline

enum MeetingNeuralSpeakerTestData {
  /// `stray` adds one more voice of that many ms, in two stretches.
  static func analysis(_ count: Int, stray: Int? = nil, outcome: MeetingSpeakerOutcome? = nil) -> MeetingSpeakerAnalysis {
    let extra = stray.map { ms in [1_000, 20_000].map {
      SpeakerSegment(speakerId: "N\(count)", startMs: $0, endMs: $0 + ms / 2, quality: 1)
    } } ?? []
    return .init(outcome: outcome ?? (count == 1 ? .single : .labeled), segments: (0..<count).map {
      SpeakerSegment(speakerId: "N\($0)", startMs: 0, endMs: 30_000, quality: 1)
    } + extra)
  }

  static func pairLog() -> CallSpeakerLog {
    .init(rules: nil, segments: [
      CallSpeakerSegment(
        startMs: 0, endMs: 30_000, endReason: .recordingEnded, surface: .zoomApp, source: .app,
        status: .observed, lag: CallSpeakerLag(milliseconds: 0),
        roster: CallSpeakerRoster(names: ["User", "Alex Rivera"], selfNames: ["User"]),
        rosterFromParticipantList: true, observations: [],
        pairs: [CallPairStretch(names: ["User", "Alex Rivera"], selfNames: ["User"],
          accountNames: [], firstMs: 0, lastMs: 30_000)])
    ])
  }
}

/// #4424: model failure, finite-slot saturation or a refused comparison (#4945) must retain the old result;
/// decoded evidence alone must not enroll unknown calls or microphone audio into new grouping.
@Suite(.tags(.productOutcome)) struct MeetingSpeakerSelectionTests {
  @Test func frozenCountRoute() {
    typealias Data = MeetingNeuralSpeakerTestData
    let legacy = Data.analysis(4)
    let cases: [(MeetingSpeakerAnalysis, MeetingSpeakerAnalysis, MeetingSpeakerSelection.Reason)] = [
      (Data.analysis(1), Data.analysis(1), .selected), (Data.analysis(7), Data.analysis(7), .selected),
      (Data.analysis(1), Data.analysis(2), .disagreement), (Data.analysis(8), Data.analysis(7), .saturated),
      (Data.analysis(7), Data.analysis(8), .saturated), (Data.analysis(0), Data.analysis(0), .probeFailed),
      // #4945: a voice under 2 s in the whole meeting does not make low's count the larger one.
      (Data.analysis(2), Data.analysis(2, stray: 1_990), .selected),
      (Data.analysis(2), Data.analysis(2, stray: 2_000), .disagreement),
      (Data.analysis(3), Data.analysis(2), .selected), (Data.analysis(7), Data.analysis(7, stray: 140), .selected),
      // Equal raw counts stay selected even when offline's extra voice is short.
      (Data.analysis(2, stray: 1_000), Data.analysis(3), .selected),
    ]
    for (offline, low, reason) in cases {
      let decision = MeetingSpeakerSelection.choose(legacy: legacy, offline: offline, low: low)
      #expect(decision.reason == reason)
      #expect(decision.analysis.segments == (reason == .selected ? offline : legacy).segments)
    }
  }

  @Test func failedUnavailableAndLegacyCapacity() {
    let legacy = MeetingNeuralSpeakerTestData.analysis(2)
    for failure in [MeetingSpeakerOutcome.failed, .timedOut, .noSpeech] {
      let decision = MeetingSpeakerSelection.choose(
        legacy: legacy, offline: MeetingNeuralSpeakerTestData.analysis(0, outcome: failure),
        low: MeetingNeuralSpeakerTestData.analysis(1))
      #expect(decision.reason == .probeFailed)
      #expect(decision.analysis.segments == legacy.segments)
    }
    #expect(MeetingSpeakerSelection.choose(legacy: legacy, offline: nil, low: nil).reason == .probeFailed)
    #expect(MeetingSpeakerSelection.choose(
      legacy: MeetingNeuralSpeakerTestData.analysis(9), offline: nil, low: nil).reason == .capacity)
    #expect(MeetingSpeakerSelection.choose(
      legacy: MeetingNeuralSpeakerTestData.analysis(0, outcome: .failed),
      offline: MeetingNeuralSpeakerTestData.analysis(1), low: MeetingNeuralSpeakerTestData.analysis(1)
    ).reason == .legacyFailed)
  }

  @Test func eligibilityUsesExistingEvidenceAuthority() {
    let valid = MeetingCallSpeakerEvidence.usable(MeetingNeuralSpeakerTestData.pairLog())
    #expect(MeetingSpeakerSelection.eligible(track: .callSound, evidence: valid))
    #expect(!MeetingSpeakerSelection.eligible(track: .microphone, evidence: valid))
    #expect(!MeetingSpeakerSelection.eligible(track: .callSound, evidence: .absent))
    #expect(!MeetingSpeakerSelection.eligible(track: .callSound, evidence: .unusable(.invalid)))
    #expect(!MeetingSpeakerSelection.eligible(
      track: .callSound, evidence: .usable(CallSpeakerLog(rules: nil, segments: []))))
    let unsupported = CallSpeakerLog(rules: nil, segments: [
      CallSpeakerSegment(
        startMs: 0, endMs: 30_000, endReason: .recordingEnded, surface: .facetime, source: .app,
        status: .observed, lag: CallSpeakerLag(milliseconds: 0),
        roster: .init(names: ["User", "Alex Rivera"], selfNames: ["User"]),
        rosterFromParticipantList: true, observations: [])
    ])
    #expect(!MeetingSpeakerSelection.eligible(track: .callSound, evidence: .usable(unsupported)))
  }

  private static func flickerAnalysis(
    blipStart: Int = 10_000, blipMs: Int = 640, extra: [SpeakerSegment] = [],
    dominantEnd: Int = 30_000
  ) -> MeetingSpeakerAnalysis {
    let blipEnd = blipStart + blipMs
    var segments: [SpeakerSegment] = []
    if blipStart > 0 { segments.append(SpeakerSegment(speakerId: "N0", startMs: 0, endMs: blipStart, quality: 1)) }
    segments.append(SpeakerSegment(speakerId: "N1", startMs: blipStart, endMs: blipEnd, quality: 0.5))
    if blipEnd < dominantEnd {
      segments.append(SpeakerSegment(speakerId: "N0", startMs: blipEnd, endMs: dominantEnd, quality: 1))
    }
    return MeetingSpeakerAnalysis(outcome: .labeled, segments: segments + extra)
  }

  private static func callLog(
    status: CallSpeakerObservationStatus = .observed,
    pairs: [CallPairStretch]? = [
      CallPairStretch(names: ["User", "Alex Rivera"], selfNames: ["User"], firstMs: 0, lastMs: 30_000)
    ],
    observations: [CallSpeakerObservation] = [],
    callers: CallSpeakerCallers? = nil,
    roster: CallSpeakerRoster = CallSpeakerRoster(names: ["User", "Alex Rivera"], selfNames: ["User"])
  ) -> CallSpeakerLog {
    CallSpeakerLog(rules: nil, segments: [
      CallSpeakerSegment(
        startMs: 0, endMs: 30_000, endReason: .recordingEnded, surface: .zoomApp, source: .app,
        status: status, lag: CallSpeakerLag(milliseconds: 0), roster: roster,
        rosterFromParticipantList: true, observations: observations, pairs: pairs, callers: callers)
    ])
  }

  @Test("corroborated 640 ms mid-sentence blip is reassigned with timings preserved",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5739", "suppress corroborated sub-2s neural flicker"))
  func suppressesCorroboratedFlicker() {
    let offline = Self.flickerAnalysis()
    let single = MeetingNeuralSpeakerTestData.analysis(1)
    let evidence = MeetingCallSpeakerEvidence.usable(Self.callLog())
    let decision = MeetingSpeakerSelection.choose(legacy: single, offline: offline, low: single)
    #expect(decision.reason == .selected)
    let corrected = MeetingSpeakerSelection.suppressCorroboratedFlicker(
      decision: decision, legacy: single, low: single, track: .callSound, evidence: evidence)
    #expect(corrected.outcome == .single)
    #expect(corrected.segments.count == offline.segments.count)
    #expect(corrected.segments.map(\.speakerId) == ["N0", "N0", "N0"])
    #expect(corrected.segments.map(\.startMs) == offline.segments.map(\.startMs))
    #expect(corrected.segments.map(\.endMs) == offline.segments.map(\.endMs))
    #expect(MeetingSpeakerSelection.count(offline) == 2)
    #expect(MeetingSpeakerSelection.countedVoices(offline) == 1)
  }

  @Test("negative controls leave the sub-2s speaker slot untouched",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5739", "never suppress real or uncorroborated voices"))
  func flickerSuppressionNegativeControls() {
    let single = MeetingNeuralSpeakerTestData.analysis(1)
    let validEvidence = MeetingCallSpeakerEvidence.usable(Self.callLog())
    let blip = Self.flickerAnalysis()
    let legacySwitch = MeetingSpeakerAnalysis(outcome: .labeled, segments: [
      SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 10_000, quality: 1),
      SpeakerSegment(speakerId: "S2", startMs: 10_000, endMs: 10_640, quality: 1),
      SpeakerSegment(speakerId: "S1", startMs: 10_640, endMs: 30_000, quality: 1),
    ])
    let legacyGap = MeetingSpeakerAnalysis(outcome: .single, segments: [
      SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 10_000, quality: 1),
      SpeakerSegment(speakerId: "S1", startMs: 10_640, endMs: 30_000, quality: 1),
    ])
    let lowOverlap = MeetingSpeakerAnalysis(outcome: .labeled, segments: [
      SpeakerSegment(speakerId: "L0", startMs: 0, endMs: 30_000, quality: 1),
      SpeakerSegment(speakerId: "L1", startMs: 10_100, endMs: 10_500, quality: 1),
    ])
    let overlappingOffline = Self.flickerAnalysis(
      extra: [SpeakerSegment(speakerId: "N0", startMs: 10_000, endMs: 10_640, quality: 1)])
    let multiPartyOffline = Self.flickerAnalysis(
      extra: [SpeakerSegment(speakerId: "N2", startMs: 15_000, endMs: 17_000, quality: 1)])
    let multiPartyLegacy = MeetingNeuralSpeakerTestData.analysis(2)
    let twoFlickers = Self.flickerAnalysis(
      extra: [SpeakerSegment(speakerId: "N2", startMs: 15_000, endMs: 15_500, quality: 1)])
    let atStart = Self.flickerAnalysis(blipStart: 0)
    let atEnd = Self.flickerAnalysis(blipStart: 29_360)
    let twoSeconds = Self.flickerAnalysis(blipMs: MeetingSpeakerSelection.minimumVoiceMs)
    let unreadableGap = CallSpeakerLog(rules: nil, segments: [
      CallSpeakerSegment(
        startMs: 0, endMs: 10_000, endReason: .sourceLost, surface: .zoomApp, source: .app,
        status: .observed, lag: CallSpeakerLag(milliseconds: 0),
        roster: .init(names: ["User", "Alex Rivera"], selfNames: ["User"]),
        rosterFromParticipantList: true, observations: [],
        pairs: [CallPairStretch(names: ["User", "Alex Rivera"], selfNames: ["User"], firstMs: 0, lastMs: 10_000)]),
      CallSpeakerSegment(
        startMs: 10_000, endMs: 30_000, endReason: .recordingEnded, surface: .zoomApp, source: .app,
        status: .unreadable, lag: CallSpeakerLag(milliseconds: 0),
        roster: .empty, rosterFromParticipantList: nil, observations: []),
    ])
    let cases: [(MeetingSpeakerAnalysis, MeetingSpeakerAnalysis, MeetingSpeakerAnalysis, MeetingSpeakerSelection.Reason, MeetingCallSpeakerEvidence)] = [
      (blip, legacySwitch, single, .selected, validEvidence),
      (blip, legacyGap, single, .selected, validEvidence),
      (blip, single, lowOverlap, .selected, validEvidence),
      (overlappingOffline, single, single, .selected, validEvidence),
      (multiPartyOffline, single, single, .selected, validEvidence),
      (blip, multiPartyLegacy, single, .selected, validEvidence),
      (twoFlickers, single, single, .selected, validEvidence),
      (atStart, single, single, .selected, validEvidence),
      (atEnd, single, single, .selected, validEvidence),
      (twoSeconds, single, single, .selected, validEvidence),
      (blip, single, single, .disagreement, validEvidence),
      (blip, single, single, .selected, .usable(Self.callLog(pairs: nil))),
      (blip, single, single, .selected, .usable(Self.callLog(pairs: []))),
      (blip, single, single, .selected, .usable(Self.callLog(pairs: [
        CallPairStretch(names: ["User", "Alex Rivera"], selfNames: ["User"], firstMs: 0, lastMs: 14_999)
      ]))),
      (blip, single, single, .selected, .usable(Self.callLog(observations: [
        CallSpeakerObservation(observationMs: 10_200, speaking: ["Priya Shah"])
      ]))),
      (blip, single, single, .selected, .usable(Self.callLog(observations: [
        CallSpeakerObservation(observationMs: 10_200, speaking: ["Alex Rivera", "Priya Shah"])
      ]))),
      (blip, single, single, .selected, .usable(Self.callLog(
        callers: CallSpeakerCallers(stretches: [], multiParty: true)))),
      (blip, single, single, .selected, .usable(unreadableGap)),
    ]
    for (offline, legacy, low, reason, evidence) in cases {
      let result = MeetingSpeakerSelection.suppressCorroboratedFlicker(
        decision: .init(analysis: offline, reason: reason),
        legacy: legacy, low: low, track: .callSound, evidence: evidence)
      #expect(result.segments == offline.segments)
      #expect(result.outcome == offline.outcome)
    }
  }
}
