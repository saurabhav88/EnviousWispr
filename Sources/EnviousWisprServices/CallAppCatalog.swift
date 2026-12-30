import EnviousWisprCore
import Foundation

/// The one table of apps and meeting websites EnviousMeet can notice (#4012 D4, §3.2, c1 C1).
///
/// A process that starts using the microphone is looked up here by bundle identifier. A row
/// says which call app it is and what else must be true before it counts as a call:
/// - `.callApp`: the app itself is a calling app; its microphone use is a call.
/// - `.callWindow`: the app also uses the microphone outside calls (Zoom's main window, Slack
///   messages); only its meeting window or huddle counts.
/// - `.browser`: a web browser; only a meeting page in its front window counts
///   (`CallMeetingURL`).
/// Membership follows two shipped competitors' tables (Wispr Flow 1.6.1147, FluidVoice) and the
/// founder's list; Firefox, Discord and WhatsApp stay out until a live check proves their
/// evidence (#4012 D4 rule, Gate 1 addendum).
public enum CallAppCatalog {
  /// A browser whose front window can show a meeting page.
  public enum Browser: String, Sendable, CaseIterable, Equatable {
    case chrome, safari, arc, dia, edge, brave, opera, vivaldi, zen, comet, atlas, yab

    /// The browser app whose window holds the page (helpers report the parent's sound).
    public var appBundleIDs: [String] {
      switch self {
      case .chrome:
        [
          "com.google.chrome", "com.google.chrome.beta", "com.google.chrome.canary",
          "com.google.chrome.dev",
        ]
      case .safari: ["com.apple.safari"]
      case .arc: ["company.thebrowser.browser"]
      case .dia: ["company.thebrowser.dia"]
      case .edge: ["com.microsoft.edgemac"]
      case .brave: ["com.brave.browser"]
      case .opera: ["com.operasoftware.opera"]
      case .vivaldi: ["com.vivaldi.vivaldi"]
      case .zen: ["app.zen-browser.zen"]
      case .comet: ["ai.perplexity.comet"]
      case .atlas: ["com.openai.atlas"]
      case .yab: ["dev.serafim.fast"]
      }
    }
  }

  public enum Rule: Sendable, Equatable {
    case callApp(CallAppFamily)
    case callWindow(CallAppFamily)
    case browser(Browser)
    /// #5750: a user-added desktop call app matched by its exact lowercased bundle identifier.
    case customApp(bundleID: String)
  }

  /// The per-app switch a rule belongs to (`SettingsManager.meetingCallAppsOff`): each native
  /// app has its own, every browser shares "browser", each custom app uses "custom:<bundleID>".
  public static func switchID(for rule: Rule) -> String {
    switch rule {
    case .callApp(let family), .callWindow(let family): family.rawValue
    case .browser: browserSwitchID
    case .customApp(let bundleID): customSwitchID(for: bundleID)
    }
  }

  public static let browserSwitchID = "browser"
  public static let customSwitchPrefix = "custom:"

  public static func customSwitchID(for bundleID: String) -> String {
    customSwitchPrefix + bundleID.lowercased()
  }

  public enum CustomBundleValidation: Equatable, Sendable {
    case valid(String)
    case invalid
    case ownApp
    case builtIn
  }

  /// Validates a single user-added custom call-app bundle ID against formatting, self-exclusion,
  /// and optional built-in catalog exclusion rules.
  public static func validateCustomBundleID(
    _ raw: String, excludingBuiltIns: Bool = true, ownBundleID: String? = nil
  ) -> CustomBundleValidation {
    let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !id.isEmpty, !id.contains(","),
      id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    else { return .invalid }
    let own = ownBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let own, !own.isEmpty, id == own { return .ownApp }
    if excludingBuiltIns, rule(forBundleID: id) != nil { return .builtIn }
    return .valid(id)
  }

  /// Normalizes user-added custom call-app bundle IDs via `validateCustomBundleID`, deduplicating
  /// valid entries while preserving order.
  public static func normalizedCustomBundleIDs(
    _ raw: [String], excludingBuiltIns: Bool = true, ownBundleID: String? = nil
  ) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for entry in raw {
      guard
        case .valid(let id) = validateCustomBundleID(
          entry, excludingBuiltIns: excludingBuiltIns, ownBundleID: ownBundleID)
      else { continue }
      if seen.insert(id).inserted { result.append(id) }
    }
    return result
  }

  /// The native call apps, in settings order, with the bundle identifiers of the app itself
  /// (not its helpers): the settings page lists a switch for each one installed (D5).
  public static let nativeApps: [(family: CallAppFamily, appBundleIDs: [String])] = [
    (.zoom, ["us.zoom.xos"]),
    (.teams, ["com.microsoft.teams2", "com.microsoft.teams"]),
    (.facetime, ["com.apple.FaceTime"]),
    (.webex, ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp"]),
    (.slack, ["com.tinyspeck.slackmacgap"]),
    (.dialpadMeetings, ["com.electron.uberconference"]),
    (.gather, ["com.gather.Gather"]),
    (.lark, ["com.larksuite.larkApp"]),
    (.voov, ["com.tencent.tencentmeeting"]),
    (.ktalk, ["kontur.talk"]),
  ]

  /// The switched-off ids stored in `SettingsManager.meetingCallAppsOff` ("zoom,browser").
  public static func appsOff(from stored: String) -> Set<String> {
    Set(stored.split(separator: ",").map(String.init).filter { !$0.isEmpty })
  }

  public static func encodeAppsOff(_ ids: Set<String>) -> String {
    ids.sorted().joined(separator: ",")
  }

  /// The native call apps on this Mac, `isInstalled` being asked per bundle identifier.
  public static func installedNativeApps(isInstalled: (String) -> Bool) -> [CallAppFamily] {
    nativeApps.filter { $0.appBundleIDs.contains(where: isInstalled) }.map(\.family)
  }

  /// Bundle identifiers, lowercased, of the processes that hold the microphone for each app.
  /// Helper processes map to their app.
  private static let rules: [String: Rule] = {
    var table: [String: Rule] = [:]
    func add(_ rule: Rule, _ ids: [String]) { for id in ids { table[id] = rule } }
    add(.callWindow(.zoom), ["us.zoom.xos"])
    add(
      .callApp(.teams),
      ["com.microsoft.teams", "com.microsoft.teams2", "com.microsoft.teams2.modulehost"])
    add(.callApp(.facetime), ["com.apple.facetime", "com.apple.avconferenced"])
    add(.callApp(.webex), ["com.cisco.webexmeetingsapp", "cisco-systems.spark"])
    add(
      .callApp(.dialpadMeetings),
      ["com.electron.uberconference", "com.electron.uberconference.helper"])
    add(.callApp(.gather), ["com.gather.gather", "com.gather.gather.helper"])
    add(.callApp(.lark), ["com.larksuite.larkapp", "com.larksuite.larkapp.helper"])
    add(.callApp(.voov), ["com.tencent.tencentmeeting"])
    add(.callApp(.ktalk), ["kontur.talk", "kontur.talk.helper", "kontur.talk.helper.renderer"])
    add(.callWindow(.slack), ["com.tinyspeck.slackmacgap", "com.tinyspeck.slackmacgap.helper"])
    for browser in Browser.allCases {
      add(.browser(browser), browser.appBundleIDs)
      add(.browser(browser), browser.appBundleIDs.map { $0 + ".helper" })
    }
    // Safari's audio runs in the shared WebKit GPU process; it counts only with a meeting page
    // in Safari's own window.
    add(.browser(.safari), ["com.apple.webkit.gpu"])
    add(
      .browser(.chrome), ["com.google.chrome.helper.renderer", "com.google.chrome.helper.plugin"])
    add(.browser(.atlas), ["com.openai.atlas.web.helper"])
    // Yab's pages run in its embedded YabCore app, which holds the microphone, but the window
    // with the page belongs to the outer Yab app (#5319, Yab 0.51.0). YabCore is a holder only:
    // listed as a browser app, its windowless process would be chosen as the window owner.
    add(
      .browser(.yab),
      [
        "dev.serafim.fast.core", "dev.serafim.fast.helper.renderer",
        "dev.serafim.fast.helper.plugin",
      ])
    return table
  }()

  /// The rule for a microphone-holding process, or nil when it is not a call app.
  public static func rule(forBundleID bundleID: String) -> Rule? {
    rule(forBundleID: bundleID, customBundleIDs: [])
  }

  /// Built-in catalog rules always win; user-added custom apps match strictly by exact lowercased
  /// bundle identifier (no generic prefix matching; helpers resolve via their enclosing `.app`).
  public static func rule(forBundleID bundleID: String, customBundleIDs: Set<String>) -> Rule? {
    let id = bundleID.lowercased()
    if let builtIn = rules[id] { return builtIn }
    if customBundleIDs.contains(id) { return .customApp(bundleID: id) }
    return nil
  }

  /// Every bundle identifier in the table, for the watcher's candidate filter.
  public static var bundleIDs: Set<String> { Set(rules.keys) }

  /// Whether a process whose executable could not be read may still be a call app: it reports
  /// no bundle identifier, or one inside a call app's (a helper not in the table). Such a
  /// process, holding the microphone, keeps every call from being confirmed over.
  public static func mayBeCallApp(bundleID: String?) -> Bool {
    mayBeCallApp(bundleID: bundleID, customBundleIDs: [])
  }

  public static func mayBeCallApp(bundleID: String?, customBundleIDs: Set<String>) -> Bool {
    guard let id = bundleID?.lowercased(), !id.isEmpty else { return true }
    if customBundleIDs.contains(id) { return true }
    return rules.keys.contains { id == $0 || id.hasPrefix($0 + ".") }
  }

  /// The app bundle a helper's executable lives in, when a process reports no bundle id
  /// of its own: `/Applications/Zoom.app/Contents/Frameworks/.../zoom Helper` → the path of
  /// `Zoom.app`. Nil when the path is not inside an app bundle.
  public static func owningAppPath(ofExecutable path: String) -> String? {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
    return parts[...index].joined(separator: "/")
  }
}

/// A meeting page address, classified (#4012 §3.2). Parses with `URLComponents`; https only.
/// A URL is START evidence only: it never keeps a call alive (R4).
public enum CallMeetingURL {
  public struct Match: Sendable, Equatable {
    public let family: CallAppFamily
    /// Room code, meeting number or path: tells one meeting from the next. Never logged or
    /// sent; the policy keeps only a hash of it.
    public let room: String

    /// What a tab showing this address proves on its own. A calling site (#5458,
    /// `CallAppFamily.alwaysAsks`) proves only that its page holds the microphone, so it may
    /// offer the card but never start a recording; every other match is call evidence.
    package var startEvidence: CallEvidenceReader.Evidence {
      family.alwaysAsks
        ? .microphoneOnly(family: family, room: room) : .call(family: family, room: room)
    }
  }

  /// #5458: calling services in a browser tab, by exact host (Granola 7.907.0's calling-site
  /// list without WhatsApp Web, whose voice notes use the microphone, and one company's own
  /// contact center). The host is the room: one call per site at a time.
  package static let callingSiteHosts: [String: CallAppFamily] = [
    "voice.google.com": .googleVoice,
    "app.hubspot.com": .hubspot, "app-eu1.hubspot.com": .hubspot, "app-na2.hubspot.com": .hubspot,
    "app-ap1.hubspot.com": .hubspot, "app-na3.hubspot.com": .hubspot,
    "web.outreach.io": .outreach, "sidebar.outreach.io": .outreach,
    "app.trellus.ai": .trellus,
    "app.nooks.in": .nooks, "app2.nooks.in": .nooks,
    "app.gohighlevel.com": .highLevel,
    "my.quo.com": .quo,
    "app.apollo.io": .apollo,
    "app.salesloft.com": .salesloft,
    "video.simplepractice.com": .simplePractice,
    "app.amplemarket.com": .amplemarket,
    "app.lemlist.com": .lemlist,
    "telemost.yandex.ru": .telemost,
    "doxy.me": .doxy,
    "app.justcall.io": .justCall, "salesdialer.justcall.io": .justCall,
    "dialpad.com": .dialpad,
    "workspace.aircall.io": .aircall,
    "app.intercom.com": .intercom,
    "app.ringover.com": .ringover,
    "orum.com": .orum,
    "app.close.com": .close,
    "pexip.me": .pexip,
  ]

  private static let personalTeamsHost = "teams.live.com"
  private static let teamsGuestLaunchPath = "/light-meetings/launch"
  private static let teamsGuestCodeKey = "p"

  /// Use the classifier's room key to identify the verified Teams guest route.
  static func isTeamsGuestLaunchRoom(_ room: String) -> Bool {
    room.lowercased().hasPrefix(
      personalTeamsHost + teamsGuestLaunchPath + "?" + teamsGuestCodeKey + "=")
  }

  /// Every Teams web host, exact (#4436): personal (`teams.live.com`), commercial and GCC
  /// (`teams.microsoft.com`, and `teams.cloud.microsoft`, the domain Microsoft is moving company
  /// Teams to, Message Center MC1465764), GCC High (`gov.teams.microsoft.us`) and DoD
  /// (`dod.teams.microsoft.us`), as Microsoft's sovereign-cloud Teams client table lists them.
  /// The one list: `classify` applies its meeting paths to it, and
  /// `CallSpeakerSurfaceChoice.keepsPage` keeps the Teams app's own pages on it. China
  /// (`teams.microsoftonline.cn`) is not included.
  package static let teamsHosts: Set<String> = [
    personalTeamsHost, "teams.microsoft.com", "teams.cloud.microsoft", "gov.teams.microsoft.us",
    "dod.teams.microsoft.us",
  ]

  public static func classify(_ text: String) -> Match? {
    guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespaces)),
      components.scheme?.lowercased() == "https", let host = components.host?.lowercased()
    else { return nil }
    let path = components.path
    let segments = path.split(separator: "/").map(String.init)

    func hostIs(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }

    if host == "meet.google.com" {
      // A room is the first segment (/abc-defg-hij), or the second after "meet": signed-in Meet
      // can show /meet/abc-defg-hij for the same room (#4135). Both give the same room code.
      func isRoomCode(_ text: String) -> Bool {
        text.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil
      }
      if let code = segments.first, isRoomCode(code) {
        return Match(family: .googleMeet, room: code)
      }
      if segments.count == 2, segments[0] == "meet", isRoomCode(segments[1]) {
        return Match(family: .googleMeet, room: segments[1])
      }
    }
    if hostIs("zoom.us") || hostIs("zoomgov.com") {
      // /j/123, /s/123, /wc/join/123, /wc/123/join, /wc/123/start
      if segments.count >= 2, ["j", "s"].contains(segments[0]), Int(segments[1]) != nil {
        return Match(family: .zoom, room: segments[1])
      }
      if segments.count >= 3, segments[0] == "wc" {
        if segments[1] == "join", Int(segments[2]) != nil {
          return Match(family: .zoom, room: segments[2])
        }
        if Int(segments[1]) != nil, ["join", "start"].contains(segments[2]) {
          return Match(family: .zoom, room: segments[1])
        }
      }
      return nil
    }
    if teamsHosts.contains(host) {
      // Only a meeting link counts (r3 F2): a join link (/l/meetup-join/…) or a personal room
      // (/meet/<id>). The web app's chat and calendar pages share the host and are not calls;
      // a meeting the web app opens without one of these paths is missed, never guessed.
      let lower = path.lowercased()
      if lower.hasPrefix("/l/meetup-join/") || (lower.hasPrefix("/meet/") && segments.count >= 2) {
        return Match(family: .teams, room: host + path)
      }
      // #4162: a teams.live.com meeting link hands the browser on to
      // /light-meetings/launch?p=<code>, the page that holds the call. Only that path with a
      // code counts, and only on teams.live.com, where it was seen; the code is the room.
      if host == personalTeamsHost, lower == teamsGuestLaunchPath,
        let code = components.queryItems?.first(where: { $0.name == teamsGuestCodeKey })?.value,
        !code.isEmpty
      {
        return Match(family: .teams, room: host + path + "?" + teamsGuestCodeKey + "=" + code)
      }
      return nil
    }
    if hostIs("webex.com") {
      // Only a meeting link counts (r3 F2): a personal room (/meet/<name>), a join page
      // (j.php, /wbxmjs/joinservice/) or the web app's meeting page; webex.com's own pages
      // (pricing, downloads) are not calls.
      let lower = path.lowercased()
      let meeting =
        (lower.hasPrefix("/meet/") && segments.count >= 2) || lower.hasSuffix("/j.php")
        || lower.contains("/wbxmjs/joinservice/") || lower.contains("/webappng/sites/")
      // The meeting number rides in the query of a join page (j.php?MTID=…): part of the room,
      // so two meetings on one page address are two calls (review r4 F7).
      // Only the meeting number counts, so the same meeting with its parameters in another
      // order is the same call (review r15 F3).
      let number = components.queryItems?.first { $0.name.lowercased() == "mtid" }?.value
      let room = host + path + (number.map { "?MTID=" + $0 } ?? "")
      return meeting ? Match(family: .webex, room: room) : nil
    }
    if host == "whereby.com", let room = segments.first,
      !["user", "information", "login", "org"].contains(room.lowercased())
    {
      return Match(family: .whereby, room: room)
    }
    if host == "meet.jit.si", let room = segments.first {
      return Match(family: .jitsi, room: room)
    }
    if hostIs("slack.com"), path.contains("/huddle/") {
      return Match(family: .slack, room: path)
    }
    // #5750: Ktalk (Kontur Talk) room URLs are single-segment tenant routes (`https://<tenant>.ktalk.ru/<room>`).
    // Exclude entry pages (`app.ktalk.ru`, `www.ktalk.ru`), bare `ktalk.ru`, root `/`, and multi-segment paths.
    if host.hasSuffix(".ktalk.ru"), host != "app.ktalk.ru", host != "www.ktalk.ru",
      segments.count == 1, !segments[0].isEmpty
    {
      return Match(family: .ktalk, room: "\(host)/\(segments[0].lowercased())")
    }
    if let family = callingSiteHosts[host] {
      return Match(family: family, room: host)
    }
    return nil
  }
}
