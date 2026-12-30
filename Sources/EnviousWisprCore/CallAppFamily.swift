import Foundation

/// A call app or meeting service EnviousMeet can notice (#4012 D4). Persisted on a meeting by
/// its raw value (`MeetingRecord.callAppRaw`) and sent as telemetry `call_app`, so raw values
/// never change; a value this build does not know reads as nil.
public enum CallAppFamily: String, Sendable, CaseIterable, Equatable {
  case zoom
  case teams
  case facetime
  case webex
  case slack
  case googleMeet = "google_meet"
  case whereby
  case jitsi
  case dialpadMeetings = "dialpad_meetings"
  case gather
  case lark
  case voov
  // #5458: calling services in a browser tab (Granola's calling-site list). They only offer.
  case googleVoice = "google_voice"
  case hubspot
  case outreach
  case trellus
  case nooks
  case highLevel = "highlevel"
  case quo
  case apollo
  case salesloft
  case simplePractice = "simplepractice"
  case amplemarket
  case lemlist
  case telemost = "yandex_telemost"
  case doxy = "doxy_me"
  case justCall = "justcall"
  case dialpad
  case aircall
  case intercom
  case ringover
  case orum
  case close
  case pexip
  // #5750: Ktalk (Kontur Talk) and user-added custom call apps. Ask-only, never auto-start.
  case ktalk
  case custom

  /// The name a meeting from this app gets when nothing better is known, and the name the
  /// "Record this call?" panel shows. Product names, never translated.
  public var displayName: String {
    switch self {
    case .zoom: "Zoom"
    case .teams: "Microsoft Teams"
    case .facetime: "FaceTime"
    case .webex: "Webex"
    case .slack: "Slack"
    case .googleMeet: "Google Meet"
    case .whereby: "Whereby"
    case .jitsi: "Jitsi"
    case .dialpadMeetings: "Dialpad Meetings"
    case .gather: "Gather"
    case .lark: "Lark"
    case .voov: "VooV Meeting"
    case .googleVoice: "Google Voice"
    case .hubspot: "HubSpot"
    case .outreach: "Outreach"
    case .trellus: "Trellus"
    case .nooks: "Nooks"
    case .highLevel: "HighLevel"
    case .quo: "Quo"
    case .apollo: "Apollo"
    case .salesloft: "Salesloft"
    case .simplePractice: "SimplePractice"
    case .amplemarket: "Amplemarket"
    case .lemlist: "lemlist"
    case .telemost: "Yandex Telemost"
    case .doxy: "doxy.me"
    case .justCall: "JustCall"
    case .dialpad: "Dialpad"
    case .aircall: "Aircall"
    case .intercom: "Intercom"
    case .ringover: "Ringover"
    case .orum: "Orum"
    case .close: "Close"
    case .pexip: "Pexip"
    case .ktalk: "Ktalk"
    case .custom: "Custom app"
    }
  }

  /// #5458: a calling service whose page cannot show that a call is connected (a voicemail
  /// greeting or voice note also uses the microphone). It offers the card in Ask and in Start
  /// by itself, never starts a recording by itself, and only offers while nothing records.
  public var alwaysAsks: Bool {
    switch self {
    case .zoom, .teams, .facetime, .webex, .slack, .googleMeet, .whereby, .jitsi,
      .dialpadMeetings, .gather, .lark, .voov:
      false
    case .googleVoice, .hubspot, .outreach, .trellus, .nooks, .highLevel, .quo, .apollo, .salesloft,
      .simplePractice, .amplemarket, .lemlist, .telemost, .doxy, .justCall, .dialpad, .aircall,
      .intercom, .ringover, .orum, .close, .pexip, .ktalk, .custom:
      true
    }
  }
}
