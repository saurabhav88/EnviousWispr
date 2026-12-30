import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprServices

/// #5458: calling sites in a browser (Google Voice, HubSpot, Aircall and Granola's list) offer the
/// card in Ask and in Start by itself, never start by themselves, and only offer while idle. When
/// these fail, a Google Voice caller gets no offer, a voicemail greeting records by itself, or a
/// HubSpot tab opened during a call stops the recording.
@Suite("Calling sites in a browser", .tags(.productOutcome))
struct CallingSiteDetectionTests {
  typealias Policy = CallDetectionPolicy
  typealias Story = CallDetectionPolicyTests.Story
  let base = CallDetectionPolicyTests()

  /// Written out by hand from Granola 7.907.0's calling-site list (minus WhatsApp Web and the
  /// DoorDash contact center), not read from `callingSiteHosts`, so a dropped host fails.
  static let callingSites: [(host: String, family: CallAppFamily)] = [
    ("voice.google.com", .googleVoice), ("app.hubspot.com", .hubspot),
    ("app-eu1.hubspot.com", .hubspot), ("app-na2.hubspot.com", .hubspot),
    ("app-ap1.hubspot.com", .hubspot), ("app-na3.hubspot.com", .hubspot),
    ("web.outreach.io", .outreach), ("sidebar.outreach.io", .outreach),
    ("app.trellus.ai", .trellus), ("app.nooks.in", .nooks), ("app2.nooks.in", .nooks),
    ("app.gohighlevel.com", .highLevel), ("my.quo.com", .quo), ("app.apollo.io", .apollo),
    ("app.salesloft.com", .salesloft), ("video.simplepractice.com", .simplePractice),
    ("app.amplemarket.com", .amplemarket), ("app.lemlist.com", .lemlist),
    ("telemost.yandex.ru", .telemost), ("doxy.me", .doxy), ("app.justcall.io", .justCall),
    ("salesdialer.justcall.io", .justCall), ("dialpad.com", .dialpad),
    ("workspace.aircall.io", .aircall), ("app.intercom.com", .intercom),
    ("app.ringover.com", .ringover), ("orum.com", .orum), ("app.close.com", .close),
    ("pexip.me", .pexip),
  ]

  static let voiceCall = "https://voice.google.com/u/0/calls?a=nc,%2B18005551212"
  static let hubspotContact = "https://app.hubspot.com/contacts/123/record/0-1/456"

  /// A browser holder whose evidence is what the reader gives for this address.
  static func site(_ input: Policy.Input, url: String, pid: Int32 = 200) -> Policy.Holder {
    let evidence = CallMeetingURL.classify(url)?.startEvidence ?? CallEvidenceReader.Evidence.none
    return .init(pid: pid, rule: .browser(.chrome), input: input, evidence: evidence)
  }

  @Test("calling sites: every listed host offers only, by exact https host")
  func callingSiteAddresses() {
    #expect(CallMeetingURL.callingSiteHosts.count == Self.callingSites.count)
    for (host, family) in Self.callingSites {
      let match = CallMeetingURL.classify("https://\(host)/some/page?x=1")
      #expect(match == CallMeetingURL.Match(family: family, room: host), "\(host)")
      #expect(
        match?.startEvidence == .microphoneOnly(family: family, room: host),
        "\(host) offers but never proves a call")
      #expect(family.alwaysAsks)
    }
    // The families that always ask are the calling-site list plus Ktalk and custom apps (#5750).
    let expectedAlwaysAsks = Set(Self.callingSites.map(\.family)).union([.ktalk, .custom])
    #expect(Set(CallAppFamily.allCases.filter(\.alwaysAsks)) == expectedAlwaysAsks)
    for refused in [
      "http://voice.google.com/u/0/calls", "https://voice.google.com.evil.example/calls",
      "https://evilvoice.google.com/calls", "https://www.hubspot.com/products/calling",
      "https://google.com/voice", "https://hubspot.com/", "https://aircall.io/",
    ] {
      #expect(CallMeetingURL.classify(refused) == nil, "\(refused)")
    }
    #expect(
      CallMeetingURL.classify(CallDetectionPolicyTests.meetA)?.startEvidence
        == .call(family: .googleMeet, room: "abc-defg-hij"), "video meeting sites keep call proof")
  }

  @Test(
    "calling sites: Ask and Start by itself both show the card; Off and the browser switch show nothing",
    arguments: [Policy.Mode.ask, .startByItself, .off])
  func callingSiteCardByMode(mode: Policy.Mode) {
    var s = Story()
    s.mode = mode
    s.ready([Self.site(.active, url: Self.voiceCall)])
    #expect(base.isAsk(s.interaction, .googleVoice) == (mode != .off))
    #expect(s.starts.isEmpty, "a calling site never records by itself")
    s.hold([Self.site(.active, url: Self.voiceCall)], for: 10)
    #expect(s.starts.isEmpty)

    var off = Story()
    off.mode = mode
    off.appsOff = [CallAppCatalog.browserSwitchID]
    off.ready([Self.site(.active, url: Self.voiceCall)])
    #expect(off.interaction == .none)
  }

  @Test(
    "calling sites: after No and a hang-up, the next call on the same site gets a new card",
    arguments: [Policy.Mode.ask, .startByItself])
  func callingSiteNextCallAsksAgain(mode: Policy.Mode) {
    var s = Story()
    s.mode = mode
    s.ready([Self.site(.active, url: Self.voiceCall)])
    #expect(base.isAsk(s.interaction, .googleVoice))
    s.press(.no)
    base.release(&s, [Self.site(.inactive, url: Self.voiceCall)])
    s.hold([Self.site(.inactive, url: Self.voiceCall)], for: Policy.questionInterval)
    s.ready([Self.site(.active, url: Self.voiceCall)])
    #expect(base.isAsk(s.interaction, .googleVoice), "the second call was never asked about")
    #expect(s.starts.isEmpty)
  }

  @Test(
    "calling sites: a Start by itself card records on Start and ends with the release countdown")
  func callingSiteStartByItselfAccepted() {
    var s = Story()
    s.mode = .startByItself
    // The reader names the browser run for every read, with no page proof either way.
    s.observeCall(.unknown, holder: Self.site(.active, url: Self.voiceCall))
    s.ready([Self.site(.active, url: Self.voiceCall)])
    s.press(.yes)
    #expect(s.starts == [.googleVoice])
    s.startFinished(.recording(meetingID: UUID()))
    s.hold([Self.site(.active, url: Self.voiceCall)], for: Policy.minRecordingAge)
    #expect(!base.isSwitch(s.interaction))
    base.release(&s, [Self.site(.inactive, url: Self.voiceCall)])
    #expect(base.isCountdown(s.interaction))
  }

  @Test(
    "calling sites: a HubSpot tab during a recording shows no switch card and keeps the countdown")
  func callingSiteDuringRecording() {
    // Recording a Google Voice call: opening HubSpot asks nothing, even after the interval.
    var s = Story()
    s.ready([Self.site(.active, url: Self.voiceCall)])
    s.press(.yes)
    s.startFinished(.recording(meetingID: UUID()))
    s.wait(Policy.questionInterval)
    s.hold([Self.site(.active, url: Self.hubspotContact)], for: 10)
    #expect(!base.isSwitch(s.interaction))
    #expect(s.stops == 0)

    // A Zoom recording counting down: a calling site using the microphone does not cancel it.
    var z = base.armedZoom()
    base.release(&z)
    #expect(base.isCountdown(z.interaction))
    z.read([
      CallDetectionPolicyTests.zoom(.inactive), Self.site(.active, url: Self.voiceCall, pid: 201),
    ])
    #expect(base.isCountdown(z.interaction), "the calling site does not reset the countdown")
  }

  @Test("calling sites: moving from Google Voice to HubSpot in one browser withdraws the old card")
  func callingSiteMoveWithdraws() {
    var s = Story()
    s.ready([Self.site(.active, url: Self.voiceCall)])
    #expect(base.isAsk(s.interaction, .googleVoice))
    s.read([Self.site(.active, url: Self.hubspotContact)])
    #expect(!base.isAsk(s.interaction, .googleVoice))
  }

  @Test("Ktalk: tenant room URLs classify distinctly without query/fragment; entry pages refused")
  func ktalkRoomURLsAndDesktopRules() {
    let roomA = CallMeetingURL.classify("https://acme.ktalk.ru/room-alpha?pinCode=6468#top")
    let roomAPlain = CallMeetingURL.classify("https://acme.ktalk.ru/ROOM-ALPHA")
    let roomB = CallMeetingURL.classify("https://acme.ktalk.ru/room-beta")
    #expect(roomA == CallMeetingURL.Match(family: .ktalk, room: "acme.ktalk.ru/room-alpha"))
    #expect(roomAPlain == roomA)
    #expect(roomB == CallMeetingURL.Match(family: .ktalk, room: "acme.ktalk.ru/room-beta"))
    #expect(
      roomA?.startEvidence == .microphoneOnly(family: .ktalk, room: "acme.ktalk.ru/room-alpha"))
    for refused in [
      "http://acme.ktalk.ru/room-alpha",
      "https://app.ktalk.ru/room-alpha",
      "https://www.ktalk.ru/room-alpha",
      "https://ktalk.ru/room-alpha",
      "https://acme.ktalk.ru/",
      "https://acme.ktalk.ru/a/b",
      "https://acme.ktalk.ru.evil.example/room-alpha",
    ] {
      #expect(CallMeetingURL.classify(refused) == nil, "\(refused)")
    }
    #expect(CallAppCatalog.rule(forBundleID: "kontur.talk") == .callApp(.ktalk))
    #expect(CallAppCatalog.rule(forBundleID: "kontur.talk.helper") == .callApp(.ktalk))
    #expect(CallAppCatalog.rule(forBundleID: "kontur.talk.helper.renderer") == .callApp(.ktalk))
  }

  @Test("Slack web remains huddle-verified only")
  func slackNonHuddleRefused() {
    #expect(CallMeetingURL.classify("https://app.slack.com/client/T123/C456") == nil)
    #expect(CallMeetingURL.classify("https://team.slack.com/archives/C123") == nil)
    #expect(
      CallMeetingURL.classify("https://app.slack.com/huddle/T123/C456")?.family == .slack)
  }
}
