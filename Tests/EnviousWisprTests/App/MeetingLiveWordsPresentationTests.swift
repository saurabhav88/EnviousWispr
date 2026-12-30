import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprLivePreview

/// #3973 plan §3.5, §7: what History says about a meeting's live words. When these fail, a
/// meeting says "No words yet." beside a reason there will be none, repeats one reason twice,
/// says the recording stopped when only live words did, or names a remedy that does not exist.
@MainActor
@Suite("Meeting live words presentation (#3973)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct MeetingLiveWordsPresentationTests {
  typealias P = MeetingsPresentation
  typealias Status = MeetingLiveWords.Status

  static let intro = "Live Preview, as people speak. The full transcript comes after the meeting."
  static let removal = "Live Preview stopped while the Universal engine is being removed."
  static let skipped =
    "Some Live Preview text was skipped. The full transcript comes after the meeting."
  /// #4355 PR B: echo is removed while recording, so a recording meeting never says this
  /// sentence again (it was shown while recording before PR B).
  static let retiredEcho = "Echo is hidden when the meeting ends."

  static func live(
    _ mic: Status?, _ call: Status?, dropped: Set<MeetingTrackKind> = [],
    lines: [LiveWordsAssembler.Line] = []
  ) -> MeetingLiveWords.Transcript {
    var tracks: [MeetingTrackKind: MeetingLiveWords.TrackState] = [:]
    if let mic {
      tracks[.microphone] = .init(status: mic, droppedAudio: dropped.contains(.microphone))
    }
    if let call {
      tracks[.callSound] = .init(status: call, droppedAudio: dropped.contains(.callSound))
    }
    return .init(meetingID: UUID(), lines: lines, tracks: tracks)
  }

  static let line = LiveWordsAssembler.Line(
    id: "m-1", track: .microphone, kind: .confirmed, startMs: 0, endMs: 900, text: "Hello there.",
    pieces: MeetingTimedPiece.untimed("Hello there."))

  /// #4325: when this fails, Apple shows a meeting's live words for a Universal choice and the
  /// page does not say why, so the user thinks Universal is running.
  @Test("Apple standing in for Universal is said, during and after the meeting")
  func appleStandInLine() {
    var standIn = Self.live(.running, .running)
    standIn.appleStandingIn = true
    #expect(
      P.liveStatusLines(standIn) == [
        Self.intro, "Apple is showing Live Preview until the Universal engine is downloaded.",
      ])
    #expect(
      P.liveStatusLines(standIn, recordingEnded: true).contains(
        "Apple showed Live Preview because the Universal engine was not downloaded yet."))
    #expect(P.liveStatusLines(Self.live(.running, .running)) == [Self.intro])
  }

  @Test("every track status says the approved sentence, or nothing while words can come")
  func everyStatus() {
    let cases: [(Status, String?)] = [
      (.starting, nil),
      (.running, nil),
      (.off(.notCaptured), nil),
      (
        .off(.notSetUp),
        "Live Preview is not set up. Choose an engine in EnviousMeet settings, Transcription, Live Preview."
      ),
      (
        .off(.engineNotDownloaded(engine: .universal, languageName: "German")),
        "Live Preview needs the Universal engine. Download it in EnviousMeet settings, Transcription, Live Preview."
      ),
      (
        .off(.engineNotDownloaded(engine: .apple, languageName: "German")),
        "Live Preview needs Apple's German model. Download it in EnviousMeet settings, Transcription, Live Preview."
      ),
      (
        .off(.previousStillClosing),
        "Live Preview is off for this meeting while the last one finishes closing."
      ),
      (.off(.couldNotStart), "Live Preview is not available for this meeting."),
      (.off(.unavailable), "Live Preview is not available for this meeting."),
      (.off(.modelBeingRemoved), Self.removal),
      (.stopped(.engineFailed), "Live Preview stopped for You. The recording continues."),
      (.stopped(.restartTimedOut), "Live Preview stopped for You. The recording continues."),
      (.stopped(.restartFailed), "Live Preview stopped for You. The recording continues."),
      (.stopped(.modelRemoved), Self.removal),
    ]
    for (status, expected) in cases {
      #expect(P.trackLine(.microphone, status) == expected, "\(status)")
    }
    #expect(
      P.trackLine(.callSound, .stopped(.engineFailed))
        == "Live Preview stopped for Call. The recording continues.")
  }

  @Test("the status lines across mixed tracks, dropped audio and echo, each said once")
  func statusMatrix() {
    // Both running, no call sound recorded: only what live words are.
    #expect(
      P.liveStatusLines(Self.live(.running, .running)) == [Self.intro])
    // One captured track: the other says nothing.
    #expect(
      P.liveStatusLines(Self.live(.running, .off(.notCaptured)))
        == [Self.intro])
    // The same reason on both tracks is said once.
    #expect(
      P.liveStatusLines(
        Self.live(.stopped(.modelRemoved), .stopped(.modelRemoved)))
        == [Self.intro, Self.removal])
    #expect(
      P.liveStatusLines(
        Self.live(
          .off(.engineNotDownloaded(engine: .universal, languageName: "German")),
          .off(.engineNotDownloaded(engine: .universal, languageName: "German"))))
        == [
          Self.intro,
          "Live Preview needs the Universal engine. Download it in EnviousMeet settings, Transcription, Live Preview.",
        ])
    // Different outcomes per track: each said, microphone first.
    #expect(
      P.liveStatusLines(
        Self.live(.stopped(.engineFailed), .running, dropped: [.callSound]))
        == [
          Self.intro, "Live Preview stopped for You. The recording continues.", Self.skipped,
        ])
    // #4355 PR B (founder 2026-11-04): no live words line speaks of echo, while recording or
    // after Stop; the finished transcript's own echo toggle shows what the final pass hid.
    for status: Status in [.starting, .running, .stopped(.engineFailed)] {
      for ended in [false, true] {
        let lines = P.liveStatusLines(
          Self.live(status, status, dropped: [.microphone]), recordingEnded: ended)
        #expect(!lines.contains(Self.retiredEcho), "\(status) ended=\(ended)")
        #expect(
          !lines.contains { $0.localizedCaseInsensitiveContains("echo") },
          "\(status) ended=\(ended)")
      }
    }
    // Dropped audio on both tracks: one note.
    #expect(
      P.liveStatusLines(
        Self.live(.running, .running, dropped: [.microphone, .callSound]))
        == [Self.intro, Self.skipped])
  }

  static let noWordsYet = "No words yet."
  static let endedIntro =
    "Live Preview text from the recording. The full transcript replaces it when it is ready."

  @Test("No words yet shows only while recording and a track can still bring words")
  func waitingForWords() {
    #expect(P.emptyLiveWords(Self.live(.starting, .starting)) == Self.noWordsYet)
    #expect(P.emptyLiveWords(Self.live(.running, .off(.notCaptured))) == Self.noWordsYet)
    #expect(P.emptyLiveWords(Self.live(.running, .running, lines: [Self.line])) == nil)
    #expect(
      P.emptyLiveWords(
        Self.live(
          .off(.engineNotDownloaded(engine: .universal, languageName: "German")), .off(.notCaptured)
        )) == nil)
    #expect(P.emptyLiveWords(Self.live(.stopped(.modelRemoved), .stopped(.modelRemoved))) == nil)
    #expect(P.emptyLiveWords(Self.live(.stopped(.engineFailed), .off(.couldNotStart))) == nil)
  }

  @Test("after Stop the kept live words promise no more words and no recording going on")
  func afterStop() {
    let ended = { (live: MeetingLiveWords.Transcript) in
      P.liveStatusLines(live, recordingEnded: true)
    }
    // Empty tracks still starting or running when Stop came.
    #expect(ended(Self.live(.starting, .starting)) == [Self.endedIntro])
    #expect(
      P.emptyLiveWords(Self.live(.running, .running), recordingEnded: true)
        == "Live Preview heard no words.")
    #expect(
      P.emptyLiveWords(Self.live(.starting, .off(.notCaptured)), recordingEnded: true)
        == "Live Preview heard no words.")
    // Words kept: no empty note.
    #expect(
      P.emptyLiveWords(Self.live(.running, .running, lines: [Self.line]), recordingEnded: true)
        == nil)
    // An earlier failure, dropped audio and echo, in past terms.
    #expect(
      ended(Self.live(.stopped(.engineFailed), .running, dropped: [.microphone]))
        == [
          Self.endedIntro, "Live Preview stopped for You before the recording ended.", Self.skipped,
        ])
    #expect(
      ended(Self.live(.stopped(.modelRemoved), .off(.modelBeingRemoved)))
        == [Self.endedIntro, "Live Preview stopped while the Universal engine was being removed."])
    #expect(
      ended(Self.live(.off(.previousStillClosing), .off(.previousStillClosing)))
        == [Self.endedIntro, "Live Preview was not available for this meeting."])
    #expect(
      ended(
        Self.live(
          .off(.engineNotDownloaded(engine: .universal, languageName: "German")), .off(.notCaptured)
        ))
        == [
          Self.endedIntro,
          "Live Preview needed the Universal engine, which was not downloaded.",
        ])
    #expect(
      ended(
        Self.live(
          .off(.engineNotDownloaded(engine: .apple, languageName: "German")), .off(.notCaptured)))
        == [Self.endedIntro, "Live Preview needed Apple's German model, which was not downloaded."])
    #expect(
      ended(Self.live(.off(.notSetUp), .off(.notCaptured)))
        == [Self.endedIntro, "Live Preview was not set up for this meeting."])
    // No sentence after Stop speaks of a recording that goes on or words still to come.
    let every: [MeetingLiveWords.Status] = [
      .starting, .running, .off(.notCaptured), .off(.notSetUp),
      .off(.engineNotDownloaded(engine: .universal, languageName: "German")),
      .off(.engineNotDownloaded(engine: .apple, languageName: "German")),
      .off(.previousStillClosing),
      .off(.couldNotStart), .off(.unavailable), .off(.modelBeingRemoved), .stopped(.engineFailed),
      .stopped(.restartTimedOut), .stopped(.restartFailed), .stopped(.modelRemoved),
    ]
    for status in every {
      let all =
        ended(Self.live(status, status, dropped: [.microphone]))
        + [P.emptyLiveWords(Self.live(status, status), recordingEnded: true) ?? ""]
      for line in all {
        #expect(!line.contains("continues"), "\(status): \(line)")
        #expect(!line.contains("yet"), "\(status): \(line)")
        #expect(!line.contains("as people speak"), "\(status): \(line)")
        #expect(!line.contains("is being removed"), "\(status): \(line)")
        #expect(!line.contains("finishes closing"), "\(status): \(line)")
        #expect(!line.contains("when the meeting ends"), "\(status): \(line)")
      }
    }
  }

  @Test("speaker rails map You and remote voices consistently and keep light-mode headers readable")
  func speakerRailAndHeaderColors() {
    typealias V = MeetingLiveWordsView
    #expect(V.speakerColorIndex(for: .you) == 0)
    #expect(V.speakerColorIndex(for: .remote("1")) == 1)
    #expect(V.speakerColorIndex(for: .remote("6")) == 6)
    #expect(V.speakerColorIndex(for: .remote("0")) == nil)
    #expect(V.speakerColorIndex(for: .remote("-1")) == nil)
    #expect(V.speakerColorIndex(for: .remote("call")) == nil)
    #expect(V.speakerColorIndex(for: .unresolved) == nil)

    #expect(V.speakerRailColor(for: .you) != nil)
    #expect(V.speakerRailColor(for: .unresolved) == nil)
    #expect(V.speakerNameColor(for: .you, colorScheme: .dark) == Color.speakerColor(forIndex: 0))
    #expect(V.speakerNameColor(for: .you, colorScheme: .light) == .stTextPrimary)
    #expect(
      V.speakerNameColor(for: .remote("2"), colorScheme: .dark) == Color.speakerColor(forIndex: 2))
    #expect(V.speakerNameColor(for: .remote("2"), colorScheme: .light) == .stTextPrimary)
    #expect(V.speakerNameColor(for: .unresolved, colorScheme: .dark) == .stTextSecondary)
    #expect(V.speakerNameColor(for: .you, colorScheme: .dark, superseded: true) == .stTextSecondary)

    let firstRun = P.LiveBlock.Run(
      id: "l1#0", lineID: "l1", text: "Hello", kind: .confirmed, speaker: .you, startMs: 0)
    let secondRun = P.LiveBlock.Run(
      id: "l1#1", lineID: "l1", text: "Hi", kind: .confirmed, speaker: .remote("1"), startMs: 500)
    let singleRow = P.LiveRow(
      id: "l1", kind: .confirmed, header: .init(speaker: .you, startMs: 0),
      segments: [.init(header: nil, run: firstRun)])
    let mixedRow = P.LiveRow(
      id: "l1", kind: .confirmed, header: .init(speaker: .you, startMs: 0),
      segments: [
        .init(header: nil, run: firstRun),
        .init(header: .init(speaker: .remote("1"), startMs: 500), run: secondRun),
      ])
    #expect(V.rowRailColor(for: singleRow, superseded: true) != nil)
    #expect(V.rowRailColor(for: mixedRow, superseded: true) == nil)
  }

  @Test("sticky auto-scroll follows within 80 pt of the bottom and detaches past 80 pt")
  func stickyAutoScrollThreshold() {
    #expect(MeetingScrollPolicy.liveStickyBottomThreshold == 80)
    #expect(MeetingScrollPolicy.shouldFollowLive(distanceFromBottom: 0))
    #expect(MeetingScrollPolicy.shouldFollowLive(distanceFromBottom: 79.9))
    #expect(MeetingScrollPolicy.shouldFollowLive(distanceFromBottom: 80))
    #expect(!MeetingScrollPolicy.shouldFollowLive(distanceFromBottom: 80.1))
    #expect(!MeetingScrollPolicy.shouldFollowLive(distanceFromBottom: 240))
  }

  @Test("liveRows pins separate mic and call provisional rows at the bottom and keeps their IDs")
  func separateProvisionalRowsPinnedAtBottom() {
    let micProvisional = LiveWordsAssembler.Line(
      id: "microphone-provisional", track: .microphone, kind: .provisional, startMs: 100,
      endMs: 400, text: "I think we", pieces: MeetingTimedPiece.untimed("I think we"))
    let callConfirmed = LiveWordsAssembler.Line(
      id: "callSound-line-1", track: .callSound, kind: .confirmed, startMs: 500, endMs: 900,
      text: "Sounds good.", pieces: MeetingTimedPiece.untimed("Sounds good."))
    let callProvisional = LiveWordsAssembler.Line(
      id: "callSound-provisional", track: .callSound, kind: .provisional, startMs: 950,
      endMs: 1_100, text: "Let me check", pieces: MeetingTimedPiece.untimed("Let me check"))
    let rows = P.liveRows(
      P.liveBlocks([micProvisional, callConfirmed, callProvisional], labels: .init()))
    #expect(
      rows.map(\.id) == ["callSound-line-1", "microphone-provisional", "callSound-provisional"])
    #expect(rows.map(\.kind) == [.confirmed, .provisional, .provisional])
    #expect(rows.map { $0.header?.speaker } == [.unresolved, .you, .unresolved])
  }
}
