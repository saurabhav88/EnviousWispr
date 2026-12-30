import Darwin
import EnviousWisprCore
import Foundation

/// Which talker surface a recording's call app is, from the call family the recording was
/// started for and the kind of app that held the microphone (#4013 chunk 13A). Bound by app
/// family, one surface per recording, as Granola binds its speaker monitors
/// (`competitor-meeting-notes.md` FACT: granola-speaker-name-coverage-and-fallback).
package enum CallSpeakerSurfaceChoice {
  package static func surface(family: CallAppFamily, rule: CallAppCatalog.Rule)
    -> CallSpeakerSurface?
  {
    let inBrowser: Bool
    switch rule {
    case .browser: inBrowser = true
    case .callApp, .callWindow, .customApp: inBrowser = false
    }
    switch family {
    case .zoom: return inBrowser ? .zoomWeb : .zoomApp
    case .teams: return inBrowser ? .teamsWeb : .teamsApp
    case .googleMeet: return inBrowser ? .meet : nil
    case .slack: return inBrowser ? .slackWeb : .slackApp
    case .facetime: return .facetime
    case .webex: return .webex
    case .dialpadMeetings: return .dialpad
    case .gather: return .gather
    case .lark: return .lark
    case .voov: return .voov
    case .whereby: return .whereby
    case .jitsi: return .jitsi
    // #5466: Google Voice's in-call panel names the other party; it is only ever a web page.
    case .googleVoice: return inBrowser ? .googleVoice : nil
    // #5458: other calling sites have no talker surface; their meetings keep generic voice groups.
    case .hubspot, .outreach, .trellus, .nooks, .highLevel, .quo, .apollo, .salesloft,
      .simplePractice, .amplemarket, .lemlist, .telemost, .doxy, .justCall, .dialpad, .aircall,
      .intercom, .ringover, .orum, .close, .pexip, .ktalk, .custom:
      return nil
    }
  }

  /// The source a surface's reader writes, as `MeetingSpeakerNamer.evidenceRefusal` expects.
  package static func source(for surface: CallSpeakerSurface) -> CallSpeakerSource {
    switch surface {
    // Built-in readers in code: the app's own words, Zoom web's layout, Google Voice's panel.
    case .zoomApp, .teamsApp, .zoomWeb, .googleVoice: .app
    case .meet, .teamsWeb, .slackApp, .slackWeb: .rules
    case .facetime, .webex, .dialpad, .gather, .lark, .voov, .whereby, .jitsi: .roster
    }
  }

  /// Whether a surface has a talker reader this build runs live.
  package static func hasTalkerReader(_ surface: CallSpeakerSurface) -> Bool {
    source(for: surface) != .roster
  }

  /// What a copy of this app skips: Zoom's own app reads only its call (`CallAXCapturePolicy`);
  /// a browser, or any other app, is read whole.
  package static func capturePolicy(family: CallAppFamily, rule: CallAppCatalog.Rule)
    -> CallAXCapturePolicy
  {
    if case .browser = rule { return .standard }
    return family == .zoom ? .zoomApp : .standard
  }

  /// The copy's bounds: the Teams app gets its slower-answering bound; every other copy the
  /// standard one.
  package static func captureBounds(rule: CallAppCatalog.Rule)
    -> CallAXBounds
  {
    switch rule {
    case .callApp(.teams), .callWindow(.teams): .teamsApp
    case .callApp, .callWindow, .browser, .customApp: .standard
    }
  }

  /// Whether a web page belongs to `family`'s meeting.
  package static func isMeetingPage(_ url: String, family: CallAppFamily) -> Bool {
    CallMeetingURL.classify(url)?.family == family
  }

  /// Which web pages a copy of this app reads inside: in a browser only `family`'s meeting
  /// pages (other tabs stay unread); in the Teams app its own pages; in any other app only
  /// meeting pages, as before.
  package static func keepsPage(_ url: String, family: CallAppFamily, rule: CallAppCatalog.Rule)
    -> Bool
  {
    switch rule {
    case .callApp(.teams), .callWindow(.teams):
      // The Teams app's own pages: it draws its meeting window and its home window as web pages
      // on its hosts (observed 2026-10-31: `https://teams.live.com/v2/`), never with a meeting
      // link, so the meeting-page filter dropped the window holding the microphone button
      // (#4248). The hosts are `CallMeetingURL.teamsHosts` (#4436).
      guard let host = URLComponents(string: url)?.host?.lowercased() else { return false }
      return CallMeetingURL.teamsHosts.contains(host)
    case .callApp, .callWindow, .browser, .customApp:
      return isMeetingPage(url, family: family)
    }
  }
}

/// Reads one capture with the surface's reader. `nil` when the reader found nothing to read
/// (no meeting page, two meeting pages, or no reader for the surface).
package enum CallSpeakerSurfaceReader {
  /// `knownSelf` is the Zoom app's learned in-call identity (#4356); other surfaces ignore it.
  /// `zoomLabels` are the recording's frozen Zoom words (#4350); other surfaces ignore them.
  package static func read(
    surface: CallSpeakerSurface, capture: CallAXCapture, rules: TalkerRules,
    zoomLabels: ZoomLabels, knownSelf: String? = nil
  ) -> CallSpeakerReading? {
    switch surface {
    // Only the windows `zoomWindows` chooses; `nil` when it cannot choose (`scope` unresolved).
    case .zoomApp:
      // Share and count evidence come from the whole copy, before window choice (#4013 share
      // plan §3.0): the windows that carry them are not the ones the reading uses.
      zoomReading(capture, knownSelf: knownSelf, labels: zoomLabels)
    case .teamsApp: TeamsAppSpeakerReader.read(windows: capture.windows)
    case .zoomWeb: ZoomWebSpeakerReader.read(documents: capture.documents)
    case .googleVoice: GoogleVoicePanelReader.reading(documents: capture.documents)
    case .meet, .teamsWeb, .slackWeb:
      RulesSpeakerReader.read(documents: capture.documents, rule: rules.rule(for: surface))
    case .slackApp:
      RulesSpeakerReader.read(windows: capture.windows, rule: rules.rule(for: surface))
    case .facetime, .webex, .dialpad, .gather, .lark, .voov, .whereby, .jitsi: nil
    }
  }

  /// The Zoom app reading: the share context is read once from the whole copy and given to both
  /// window choice and the reader (#4013 share plan §3.0, review r2 R1).
  static func zoomReading(
    _ capture: CallAXCapture, knownSelf: String? = nil, labels: ZoomLabels
  ) -> CallSpeakerReading? {
    let share = ZoomAppSpeakerReader.shareContext(windows: capture.windows, labels: labels)
    return zoomWindows(capture.windows, share: share, labels: labels).map {
      var reading = ZoomAppSpeakerReader.read(
        windows: $0, accountTitles: capture.accountTitles, share: share, knownSelf: knownSelf,
        labels: labels)
      reading.follow = ZoomAppSpeakerReader.follow(
        windows: $0, share: share, reading: reading, labels: labels)
      return reading
    }
  }

  /// Whether the capture is about one call. A browser capture: exactly one meeting page of the
  /// family. The Teams app: every window showing meeting content belongs to one meeting, the
  /// compact view matched to its main window by title (observed 2026-10-27: "Meeting with
  /// <title>" and "Meeting compact view | Meeting with <title>"). The Zoom app: `zoomWindows`
  /// can choose the windows to read. Any other app capture comes from the one app instance
  /// resolved for the recording.
  package static func scope(
    surface: CallSpeakerSurface, capture: CallAXCapture, family: CallAppFamily,
    zoomLabels: ZoomLabels
  ) -> CallCaptureContext.Scope {
    switch surface {
    case .zoomWeb, .teamsWeb, .meet, .slackWeb, .googleVoice:
      let pages = capture.documents.filter {
        $0.url.map { CallSpeakerSurfaceChoice.isMeetingPage($0, family: family) } ?? false
      }
      return pages.count == 1 ? .resolved : .unresolved
    case .teamsApp:
      guard let titles = TeamsAppSpeakerReader.meetingTitles(windows: capture.windows) else {
        return .unresolved
      }
      return titles.count <= 1 ? .resolved : .unresolved
    case .zoomApp:
      let share = ZoomAppSpeakerReader.shareContext(windows: capture.windows, labels: zoomLabels)
      return zoomWindows(capture.windows, share: share, labels: zoomLabels) == nil
        ? .unresolved : .resolved
    default:
      return .resolved
    }
  }

  /// The Zoom app windows one reading uses, or `nil` when they cannot be chosen (#4013 reading
  /// resilience §3.2). Ported from Granola's `ZoomSpeakerSceneReader.acquire` and
  /// `fallbackWindows`: the meeting window is read; only when it shows no participant tile
  /// (`zoomTileCount`: thumbnails, not the large Speaker-view tile) does the single other window
  /// with strictly the most tiles supply them (full screen's floating video window, a popped-out
  /// video, the screen-share strip). Thumbnails therefore come from one window only; the
  /// meeting window adds at most its large tile and toolbar count.
  /// - Several meeting windows: `nil` (Granola takes the first; which call is ours cannot be
  ///   told).
  /// - The meeting window shows a tile: that window alone; other windows are ignored.
  /// - The meeting window shows none: it plus the strict winner, so its toolbar count stays in
  ///   the reading; with no other window showing tiles, the meeting window alone.
  /// - No meeting window: the strict winner alone.
  /// - A tie for most tiles, or no window at all with tiles when there is no meeting window:
  ///   `nil`.
  /// A popped-out participants list shows no tile, so it is never chosen. The capture comes from
  /// the one Zoom app instance resolved for the recording, so no other app is read.
  ///
  /// Rule 3b (#4013 share plan §3.1): during a screen share Zoom's collapsed floating window
  /// shows no tile, only `Talking: <Name>`. When `share` says a share is on, no copied window
  /// shows any tile (large tiles included) and exactly one compact window holds exactly one
  /// `Talking: ` text, that window is read (with the meeting window when there is one). Two such
  /// windows or two labels: `nil`. It runs after the thumbnail rules and before the tile-free
  /// meeting window is read alone.
  package static func zoomWindows(
    _ windows: [CallAXWindow], share: ZoomAppSpeakerReader.ShareContext,
    labels: ZoomLabels = .builtIn
  )
    -> [CallAXWindow]?
  {
    let meetings = windows.filter(isZoomMeeting)
    guard meetings.count <= 1 else { return nil }
    if let meeting = meetings.first, zoomTileCount(meeting, labels: labels) > 0 {
      return [meeting]
    }
    if meetings.isEmpty, !share.isSharing,
      !windows.contains(where: { showsAnyTile($0, labels: labels) })
    {
      // The minimized window with its video hidden (#4935): `Talking: <Name>` and no tile.
      let labelled = windows.filter { ZoomAppSpeakerReader.isTalkingOnly($0, labels: labels) }
      return labelled.count == 1 ? labelled : nil
    }
    let others = windows.filter { !isZoomMeeting($0) }.map {
      ($0, zoomTileCount($0, labels: labels))
    }
    .filter { $0.1 > 0 }
    let most = others.map(\.1).max()
    let winners = others.filter { $0.1 == most }
    if others.isEmpty, share.isSharing,
      !windows.contains(where: { showsAnyTile($0, labels: labels) })
    {
      let labelled = windows.filter { ZoomAppSpeakerReader.isCompactWindow($0, labels: labels) }
        .filter { !ZoomAppSpeakerReader.talkingLabels($0, labels: labels).isEmpty }
      if !labelled.isEmpty {
        guard labelled.count == 1,
          ZoomAppSpeakerReader.talkingLabels(labelled[0], labels: labels).count == 1
        else { return nil }
        return (meetings.first.map { [$0] } ?? []) + labelled
      }
    }
    if let meeting = meetings.first {
      if others.isEmpty { return [meeting] }
      return winners.count == 1 ? [meeting, winners[0].0] : nil
    }
    return winners.count == 1 ? [winners[0].0] : nil
  }

  /// Whether a window shows any participant tile, the large Speaker-view tile included.
  static func showsAnyTile(_ window: CallAXWindow, labels: ZoomLabels = .builtIn) -> Bool {
    window.root.allNodes.contains { node in
      node.role == "AXTabGroup"
        && node.label.flatMap { ZoomAppSpeakerReader.parseTile($0, labels: labels) } != nil
    }
  }

  /// The participant tiles a window shows: every `AXTabGroup` labelled with Zoom's tile
  /// structure (`ZoomAppSpeakerReader.parseTile`) that carries a video state, named or not.
  /// The large Speaker-view tile (no video state) is left out: it repeats a participant and
  /// identifies no one alone. In full screen Zoom keeps only that large tile in the meeting
  /// window and moves the thumbnails to its floating video window (live take 2026-11-02, #4013
  /// reading resilience UAT), so counting the large tile kept the meeting window alone and
  /// withheld every reading.
  static func zoomTileCount(_ window: CallAXWindow, labels: ZoomLabels = .builtIn) -> Int {
    window.root.allNodes.filter { node in
      node.role == "AXTabGroup"
        && node.label.flatMap { ZoomAppSpeakerReader.parseTile($0, labels: labels) }?
          .hasVideoState == true
    }.count
  }

  static func isZoomMeeting(_ window: CallAXWindow) -> Bool {
    ZoomCallWindow.isMeeting(identifier: window.root.identifier, title: window.title)
  }
}

/// Places a capture on the meeting timeline: milliseconds from the recorder's anchor (the host
/// time its timeline starts at) to the middle of the reads. `nil` for a capture that began
/// before the anchor, which no meeting audio can match.
package enum CallSpeakerTimeline {
  package static func observationMs(
    readStart: UInt64, readEnd: UInt64, anchor: UInt64,
    timebase: mach_timebase_info_data_t = liveTimebase
  ) -> Int? {
    guard readStart >= anchor, readEnd >= readStart else { return nil }
    let middle = readStart + (readEnd - readStart) / 2
    let ticks = middle - anchor
    let nanos = Double(ticks) * Double(timebase.numer) / Double(timebase.denom)
    let ms = nanos / 1_000_000
    guard ms < Double(Int.max) else { return nil }
    return Int(ms)
  }

  /// Microseconds between two host times; 0 when the end is not after the start.
  package static func microseconds(
    from start: UInt64, to end: UInt64, timebase: mach_timebase_info_data_t = liveTimebase
  ) -> Int {
    guard end > start else { return 0 }
    let nanos = Double(end - start) * Double(timebase.numer) / Double(timebase.denom)
    let us = nanos / 1_000
    return us < Double(Int.max) ? Int(us) : Int.max
  }

  package static let liveTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
  }()
}

/// One segment's speaker evidence as it is collected (#4013 chunk 13A, 13B), and the log it saves.
///
/// Observations: only `CallSpeakerAdmission.observationSpeaking` results are appended; `nil`
/// (withheld) appends nothing, `[]` is a valid quiet observation.
///
/// Roster: every reading whose capture was complete and about one call contributes, admitted or
/// withheld for an ambiguous or unnamed talker. Each name is kept as many times as the most
/// times any one such reading showed it, so a repeated snapshot never invents a second person
/// and a later snapshot never erases two people already seen sharing a name. Self names are
/// the union of the names a reader marked as the user. A name a reader proved two people share
/// (`CallSpeakerReading.sharedNames`) is kept at least twice, so the namer never names it.
///
/// Presence (`CallPresencePolicy`): a name shown by such a reading opens or extends a sighting.
/// Only a run of complete participant lists that all leave it out, read close together, closes
/// it as confirmed gone; any other reading, a dropped copy or a pause breaks the run.
///
/// Capacity (#4013 13B.5): a reading is kept whole or not at all. It is applied to a copy first;
/// when the recording's evidence (`baseline`, the closed segments, plus this segment) would
/// pass a cap in `limits`, nothing of it is kept and collection stops for good
/// (`capacityReached`), keeping what it had. A reading with a name no log may hold
/// (`CallSpeakerLog.isName`) is not kept either, and breaks runs of missing names.
///
/// Two-person stretches (#4013 chunk 14): a reading that proves a two-person call
/// (`pairEvidence`) opens or extends a `CallPairStretch`; the same two people and self marks,
/// read again within `CallPairStretch.maximumGapMs`, extend it. Any other kept reading, any
/// reading that could not be kept and every known interruption (dictation, a busy or stale copy,
/// missing permission, a lost source) ends it at its last reading, so a stretch never covers time
/// nothing was read.
///
/// Health: counts of how captures and ticks went (`CallCaptureHealth`), no names.
package struct CallSpeakerAccumulator: Sendable, Equatable {
  package let surface: CallSpeakerSurface
  package let rules: FrozenTalkerRules?
  package let lag: CallSpeakerLag?
  package let presencePolicy: CallPresencePolicy
  /// Where this segment starts on the recording clock.
  package let startMs: Int
  package private(set) var status: CallSpeakerObservationStatus?
  package private(set) var observations: [CallSpeakerObservation] = []
  package private(set) var health = CallCaptureHealth()
  /// The cap that stopped collection, if one did.
  package private(set) var capacityReached: CallEvidenceCapacity?
  private var names = Names()
  /// Names the segment's copies showed anywhere in Zoom (#4935); never saved.
  private var shownNames: Set<String> = []
  /// Whether a real talker mark was ever read: Zoom's moving tile (#4935) is then not needed.
  private var sawMark = false

  private struct Follow: Sendable, Equatable {
    let seen: CallSpeakerReading.ZoomFollow
    let lastMs: Int
    var movedMs: Int?
    var stampIndex = 0
    var stampMs: Int?
  }
  /// Whether any capture was complete and about one call.
  private var usable = false
  private let limits: CallEvidenceLimits
  /// What the recording's earlier segments use.
  private let baseline: CallEvidenceUsage
  /// This segment's runs, talker references and talker names, kept as observations are added.
  private var runs = 0
  private var speakingReferences = 0
  /// The bytes of every talker name this segment kept.
  private var speakingSpellings: Set<[UInt8]> = []

  /// Rosters and presence: small, so a reading is tried on a copy of them.
  private struct Names: Sendable, Equatable {
    var nameCounts: [String: Int] = [:]
    var nameOrder: [String] = []
    var selfNames: [String] = []
    var fromParticipantList = false
    var presenceOrder: [String] = []
    var presence: [String: Tracked] = [:]
    /// The time of the last complete participant list in the current unbroken run.
    var lastListMs: Int?
    /// Closed two-person stretches, and the one still being extended.
    var pairs: [CallPairStretch] = []
    var openPair: CallPairStretch?
    var follow: Follow?
    /// A calling site's panel (#5466): closed one-party stretches, the open one, and whether any
    /// reading showed two or more parties.
    var callers: [CallerStretch] = []
    var openCaller: CallerStretch?
    var multiParty = false

    /// Closed stretches plus the open one.
    var allPairs: [CallPairStretch] { pairs + (openPair.map { [$0] } ?? []) }
    var allCallers: [CallerStretch] { callers + (openCaller.map { [$0] } ?? []) }

    /// Ends every open stretch: a known interruption, or a reading that could not be kept.
    mutating func closePair() {
      closePairStretch()
      closeCaller()
    }

    mutating func closePairStretch() {
      if let openPair { pairs.append(openPair) }
      openPair = nil
      follow = nil
    }

    mutating func closeCaller() {
      if let openCaller { callers.append(openCaller) }
      openCaller = nil
    }
  }

  private struct Tracked: Sendable, Equatable {
    var sightings: [CallNamePresence.Sighting] = []
    var open: (first: Int, last: Int)?
    var absences: [CallNamePresence.Absence] = []
    var missingSince: Int?
    var missingCount = 0
    /// Seen again when no sighting could be opened.
    var full = false

    static func == (a: Tracked, b: Tracked) -> Bool {
      a.sightings == b.sightings && a.open?.first == b.open?.first && a.open?.last == b.open?.last
        && a.absences == b.absences && a.missingSince == b.missingSince
        && a.missingCount == b.missingCount && a.full == b.full
    }
  }

  package init(
    surface: CallSpeakerSurface, rules: FrozenTalkerRules?, lag: CallSpeakerLag?,
    status: CallSpeakerObservationStatus? = nil, presencePolicy: CallPresencePolicy = .current,
    startMs: Int = 0, limits: CallEvidenceLimits = .current,
    baseline: CallEvidenceUsage = CallEvidenceUsage()
  ) {
    self.startMs = startMs
    self.surface = surface
    self.rules = rules
    self.lag = lag
    self.status = status
    self.presencePolicy = presencePolicy
    self.limits = limits
    self.baseline = baseline
  }

  /// Adds one reading of a capture taken at `observationMs`.
  package mutating func add(
    _ reading: CallSpeakerReading?, context: CallCaptureContext, observationMs: Int,
    firstZoomReadFailure: ZoomReadFailure? = nil
  ) {
    health.captureAttempts += 1
    let followed = names.follow
    names.follow = nil
    // First, so that a copy nothing else uses still counts (#4935).
    if let people = context.shownPeople {
      if shownNames.count < 3 { shownNames.formUnion(people.names) }
      if people.aboveTwo || shownNames.count > 2 {
        health.thirdPersonSightings = (health.thirdPersonSightings ?? 0) + 1
      }
    }
    switch context.completeness {
    case .complete: health.completeCaptures += 1
    case .truncated: health.truncatedCaptures += 1
    case .unreadable, .unknown:
      if surface == .zoomApp, context.completeness == .unreadable, health.unreadableCaptures == 0 {
        health.firstZoomReadFailure = firstZoomReadFailure
      }
      health.unreadableCaptures += 1
    }
    guard context.completeness == .complete, context.scope == .resolved else {
      if context.completeness == .complete { health.unresolvedScopeCaptures += 1 }
      breakAbsenceRuns()
      names.closePair()
      if status == nil { status = .unreadable }
      return
    }
    usable = true
    status = .observed
    if reading?.talkerSource == .flag { sawMark = true }
    guard let reading else {
      breakAbsenceRuns()
      names.closePair()
      return
    }
    guard capacityReached == nil else {
      health.evidenceCapacityDrops = (health.evidenceCapacityDrops ?? 0) + 1
      return
    }
    let admission = CallSpeakerAdmission.admission(of: reading, context: context)
    let speaking: [String]? =
      if case .admitted = admission {
        CallSpeakerAdmission.observationSpeaking(reading, context: context) ?? []
      } else {
        nil
      }
    let shown =
      reading.roster.names + reading.roster.selfNames + reading.sharedNames + (speaking ?? [])
    guard shown.allSatisfy(CallSpeakerLog.isName) else {
      health.invalidNameReadings = (health.invalidNameReadings ?? 0) + 1
      breakAbsenceRuns()
      names.closePair()
      return
    }
    var trial = names
    Self.addRoster(reading, to: &trial)
    Self.notePresence(reading, at: observationMs, policy: presencePolicy, in: &trial)
    Self.notePair(Self.pairEvidence(reading), at: observationMs, in: &trial)
    Self.noteCaller(reading.callingSitePanel, at: observationMs, in: &trial)
    let observation = speaking.map {
      CallSpeakerObservation(observationMs: observationMs, speaking: $0)
    }
    if let capacity = usage(of: trial, adding: observation).exceeded(limits) {
      capacityReached = capacity
      health.evidenceCapacityDrops = (health.evidenceCapacityDrops ?? 0) + 1
      breakAbsenceRuns()
      names.closePair()
      return
    }
    names = trial
    switch admission {
    case .admitted:
      guard let observation else { return }
      if observation.speaking.isEmpty {
        health.admittedQuietObservations += 1
      } else {
        health.admittedSpeakingObservations += 1
      }
      if !CallSpeakerRun.continues(observations.last, with: observation) {
        runs += 1
        speakingReferences += observation.speaking.count
      }
      for name in observation.speaking { speakingSpellings.insert(Array(name.utf8)) }
      observations.append(observation)
      countMove(from: followed, to: reading.follow, at: observationMs)
    case .withheld(let reason):
      health.withheldByReason[reason.rawValue, default: 0] += 1
    }
  }

  /// One vote for a move of Zoom's tile (#4935): the reading 4 s after it, if the tile still holds
  /// 0.5 s later (lag 500). Zoom keeps a moved tile about 2.75 s whoever talks (42 live moves),
  /// then moves within 0.4 s, so nobody else was speaking at the vote, 3.5 s after the move.
  private mutating func countMove(
    from before: Follow?, to seen: CallSpeakerReading.ZoomFollow?, at ms: Int
  ) {
    guard !sawMark, let seen else { return }
    var now = Follow(seen: seen, lastMs: ms)
    defer { names.follow = now }
    guard let before, before.seen.place == seen.place, ms - before.lastMs <= 1_000, seen.mayVote
    else { return }
    if before.seen.name != seen.name { now.movedMs = ms }
    guard before.seen.name == seen.name, let moved = before.movedMs else { return }
    (now.stampIndex, now.stampMs) = (before.stampIndex, before.stampMs)
    let lag = lag?.milliseconds ?? 500
    if now.stampMs == nil, ms - lag - moved >= 3_500 {
      (now.stampIndex, now.stampMs) = (observations.count - 1, ms)
    }
    if let stamp = now.stampMs {
      guard stamp - lag - moved <= 4_000 else { return }
      if ms >= stamp - lag + 1_000 {
        return vote(for: seen.name, at: now.stampIndex)
      }
    }
    now.movedMs = moved
  }

  /// Turns a kept quiet observation into a talking one, unless that would pass a cap.
  private mutating func vote(for name: String, at index: Int) {
    var used = usage(of: names, adding: nil)
    used.insertNames([name])
    used.runs += 2
    used.speakingReferences += 1
    guard used.exceeded(limits) == nil else { return }
    let ms = observations[index].observationMs
    observations[index] = CallSpeakerObservation(observationMs: ms, speaking: [name])
    runs += 2
    speakingReferences += 1
    speakingSpellings.insert(Array(name.utf8))
    health.admittedQuietObservations -= 1
    health.admittedSpeakingObservations += 1
  }

  /// What the recording would use with `names` as this segment's and `observation` added; the
  /// same count `CallEvidenceUsage` makes of the saved segments.
  private func usage(of names: Names, adding observation: CallSpeakerObservation?)
    -> CallEvidenceUsage
  {
    var usage = baseline
    usage.insertNames(names.nameOrder)
    usage.insertNames(names.selfNames)
    usage.insertNames(names.presenceOrder)
    usage.names.formUnion(speakingSpellings)
    usage.rosterReferences += names.nameCounts.values.reduce(0, +) + names.selfNames.count
    usage.presenceEntries += names.presenceOrder.count
    for tracked in names.presence.values {
      usage.sightings += tracked.sightings.count + (tracked.open == nil ? 0 : 1)
      usage.absences += tracked.absences.count
    }
    for pair in names.allPairs {
      usage.insertNames(pair.names)
      usage.insertNames(pair.selfNames)
      usage.insertNames(pair.accountNames)
      usage.pairs += 1
    }
    for stretch in names.allCallers {
      usage.insertNames([stretch.caller])
      usage.pairs += 1
    }
    usage.runs += runs
    usage.samples += observations.count
    usage.speakingReferences += speakingReferences
    if let observation {
      usage.insertNames(observation.speaking)
      usage.samples += 1
      if !CallSpeakerRun.continues(observations.last, with: observation) {
        usage.runs += 1
        usage.speakingReferences += observation.speaking.count
      }
    }
    return usage
  }

  private static func addRoster(_ reading: CallSpeakerReading, to names: inout Names) {
    var counts: [String: Int] = [:]
    for name in reading.roster.names { counts[name, default: 0] += 1 }
    // In the order the reader showed them, each name once.
    for name in reading.roster.names where counts[name] != nil {
      if names.nameCounts[name] == nil { names.nameOrder.append(name) }
      names.nameCounts[name] = max(names.nameCounts[name] ?? 0, counts[name] ?? 0)
      counts[name] = nil
    }
    // A name the reader proved two people share stays at least twice, so a later reading that
    // shows it once never makes it nameable.
    for name in reading.sharedNames.sorted() {
      if names.nameCounts[name] == nil { names.nameOrder.append(name) }
      names.nameCounts[name] = max(names.nameCounts[name] ?? 0, 2)
    }
    for name in reading.roster.selfNames where !names.selfNames.contains(name) {
      names.selfNames.append(name)
    }
    if reading.rosterFromParticipantList { names.fromParticipantList = true }
  }

  private static func notePresence(
    _ reading: CallSpeakerReading, at ms: Int, policy: CallPresencePolicy, in names: inout Names
  ) {
    let shown = Set(reading.roster.names)
    for name in reading.roster.names {
      if names.presence[name] == nil {
        guard names.presenceOrder.count < CallSpeakerSegment.maximumPresenceNames else { continue }
        names.presenceOrder.append(name)
        names.presence[name] = Tracked()
      }
      guard var tracked = names.presence[name] else { continue }
      if let open = tracked.open {
        tracked.open = (open.first, ms)
      } else if tracked.sightings.count < CallNamePresence.maximumSightings {
        tracked.open = (ms, ms)
      } else {
        // Shown again with no room to record it: its last absence is no longer known to hold.
        tracked.full = true
      }
      tracked.missingSince = nil
      tracked.missingCount = 0
      names.presence[name] = tracked
    }
    guard reading.participantListComplete else {
      breakAbsenceRuns(in: &names)
      return
    }
    let continues = names.lastListMs.map { ms - $0 <= policy.maximumGapMs } ?? false
    for name in names.presenceOrder where !shown.contains(name) {
      guard var tracked = names.presence[name], let open = tracked.open else { continue }
      if let since = tracked.missingSince, continues {
        tracked.missingCount += 1
        if tracked.missingCount >= policy.absenceReadings,
          ms - since >= policy.minimumAbsenceSpanMs,
          tracked.absences.count < CallNamePresence.maximumSightings
        {
          tracked.sightings.append(
            .init(firstSeenMs: open.first, lastSeenMs: open.last, absenceConfirmed: true))
          tracked.absences.append(.init(firstMissingMs: since, confirmedAtMs: ms))
          tracked.open = nil
          tracked.missingSince = nil
          tracked.missingCount = 0
        }
      } else {
        tracked.missingSince = ms
        tracked.missingCount = 1
      }
      names.presence[name] = tracked
    }
    names.lastListMs = ms
  }

  /// The two people a reading proves are the whole call, with the user's app-marked names, or
  /// `nil` (R1.2 of the chunk-14 plan): a resolved capture whose participants are established
  /// and all named, nobody shown twice or shared, the app's own count saying exactly two, and the
  /// participants agreeing with the roster. Two names on screen alone never qualify. The app's
  /// signed-in account name rides along when it is a valid name (plan r4); it never makes a
  /// reading qualify.
  ///
  /// The count may instead be hidden by the user's own Zoom share (`countHiddenByShare`, #4013
  /// share plan §3.3, founder 2026-11-03 after Granola's `II()`, which accepts a headcount of two
  /// or unknown): Zoom then shows only the floating tiles and no count anywhere. A count that is
  /// shown and is not two, or counts that disagree, still refuse.
  static func pairEvidence(_ reading: CallSpeakerReading) -> PairEvidence? {
    let twoPeople =
      reading.participantCount == 2
      || (reading.participantCount == nil && reading.countHiddenByShare)
    guard reading.participantIdentityEstablished, reading.sharedNames.isEmpty,
      twoPeople, reading.participants.count == 2,
      reading.roster.names.count == 2, reading.roster.selfNames.count <= 2
    else { return nil }
    let named = reading.participants.compactMap(\.name)
    guard named.count == 2, Set(named).count == 2, Set(named) == Set(reading.roster.names) else {
      return nil
    }
    let account =
      reading.accountSelfNames.count == 1
        && reading.accountSelfNames.allSatisfy(CallSpeakerLog.isName)
      ? reading.accountSelfNames : []
    return PairEvidence(
      names: reading.roster.names, marked: reading.roster.selfNames, account: account)
  }

  struct PairEvidence: Equatable {
    let names: [String]
    let marked: [String]
    let account: [String]
  }

  private static func notePair(_ evidence: PairEvidence?, at ms: Int, in names: inout Names) {
    guard let evidence else {
      names.closePairStretch()
      return
    }
    if let open = names.openPair, ms - open.lastMs <= CallPairStretch.maximumGapMs,
      sameSpellings(open.names, evidence.names), sameSpellings(open.selfNames, evidence.marked),
      sameSpellings(open.accountNames, evidence.account)
    {
      names.openPair = CallPairStretch(
        names: open.names, selfNames: open.selfNames, accountNames: open.accountNames,
        firstMs: open.firstMs, lastMs: ms)
      return
    }
    names.closePairStretch()
    names.openPair = CallPairStretch(
      names: evidence.names, selfNames: evidence.marked, accountNames: evidence.account,
      firstMs: ms, lastMs: ms)
  }

  /// A calling site's panel (#5466): exactly one party with a name opens or extends a
  /// `CallerStretch` (the same name spelled the same, read again within
  /// `CallPairStretch.maximumGapMs`); two or more parties mark the call as merged for good; any
  /// other reading (no call, a number only, no panel) ends the stretch.
  private static func noteCaller(
    _ panel: CallingSitePanel?, at ms: Int, in names: inout Names
  ) {
    guard let panel else { return names.closeCaller() }
    if panel.parties.count > 1 { names.multiParty = true }
    guard panel.parties.count == 1, let caller = panel.parties[0].name else {
      return names.closeCaller()
    }
    if let open = names.openCaller, ms - open.lastMs <= CallPairStretch.maximumGapMs,
      Array(open.caller.utf8) == Array(caller.utf8)
    {
      names.openCaller = CallerStretch(caller: open.caller, firstMs: open.firstMs, lastMs: ms)
      return
    }
    names.closeCaller()
    names.openCaller = CallerStretch(caller: caller, firstMs: ms, lastMs: ms)
  }

  /// The same names spelled the same, in any order: a call app can list the same two people the
  /// other way round after a view change, and that is still the same stretch.
  private static func sameSpellings(_ a: [String], _ b: [String]) -> Bool {
    a.count == b.count
      && a.allSatisfy { x in b.contains { CallSpeakerRun.sameSpelling(x, $0) } }
      && b.allSatisfy { y in a.contains { CallSpeakerRun.sameSpelling(y, $0) } }
  }

  /// Anything that is not a complete participant list read in time: no run of them goes on.
  private mutating func breakAbsenceRuns() {
    Self.breakAbsenceRuns(in: &names)
  }

  private static func breakAbsenceRuns(in names: inout Names) {
    names.lastListMs = nil
    for name in names.presenceOrder where names.presence[name]?.missingSince != nil {
      names.presence[name]?.missingSince = nil
      names.presence[name]?.missingCount = 0
    }
  }

  /// Accessibility trust was missing for a capture. Earlier usable evidence keeps `observed`.
  package mutating func noteNoPermission() {
    health.missingPermissionTicks += 1
    breakAbsenceRuns()
    names.closePair()
    if !usable { status = .noPermission }
  }

  /// Dictation started or ended since the last tick, with no copy in flight to drop: a pause
  /// that breaks any run of missing lists, counted nowhere else.
  package mutating func noteInterruption() {
    breakAbsenceRuns()
    names.closePair()
  }

  /// A tick took no copy because dictation was running.
  package mutating func noteDictationSkip() {
    health.skippedDictationTicks += 1
    breakAbsenceRuns()
    names.closePair()
  }

  /// A tick took no copy because one was still being taken.
  package mutating func noteBusySkip() {
    health.skippedBusyTicks += 1
    names.closePair()
  }

  /// A copy was dropped at delivery because something changed while it was taken.
  package mutating func noteStaleDrop() {
    health.staleResultDrops += 1
    breakAbsenceRuns()
    names.closePair()
  }

  /// One copy's walk time and size.
  package mutating func noteWalk(
    durationUs: Int, nodes: Int, failedReads: Int = 0, prunedControls: Int = 0,
    skippedWindows: Int = 0, toleratedFailures: Int = 0, skippedPages: Int = 0,
    webContentOpened: Bool? = nil
  ) {
    health.noteWalk(
      durationUs: durationUs, nodes: nodes, failedReads: failedReads,
      prunedControls: prunedControls, skippedWindows: skippedWindows,
      toleratedFailures: toleratedFailures, skippedPages: skippedPages,
      webContentOpened: webContentOpened)
  }

  /// The log of this one segment, still open.
  package var log: CallSpeakerLog {
    CallSpeakerLog(
      rules: rules, presencePolicy: presencePolicy,
      segments: [segment(endMs: nil, endReason: nil)])
  }

  /// This segment as saved, open (`endMs` nil) or ended. A sighting still open at the end is
  /// saved unconfirmed: collection stopped, which says nothing about who left.
  package func segment(endMs: Int?, endReason: CallSpeakerSegmentEnd?) -> CallSpeakerSegment {
    CallSpeakerSegment(
      startMs: startMs, endMs: endMs, endReason: endReason, surface: surface,
      source: CallSpeakerSurfaceChoice.source(for: surface), status: status, lag: lag,
      roster: CallSpeakerRoster(
        names: names.nameOrder.flatMap {
          Array(repeating: $0, count: names.nameCounts[$0] ?? 0)
        },
        selfNames: names.selfNames),
      rosterFromParticipantList: names.fromParticipantList, observations: observations,
      presence: names.presenceOrder.compactMap { name in
        guard let tracked = names.presence[name] else { return nil }
        let open = tracked.open.map {
          CallNamePresence.Sighting(
            firstSeenMs: $0.first, lastSeenMs: $0.last, absenceConfirmed: false)
        }
        return CallNamePresence(
          name: name, sightings: tracked.sightings + (open.map { [$0] } ?? []),
          absences: tracked.absences, sightingsFull: tracked.full ? true : nil)
      },
      health: health, pairs: names.allPairs,
      callers: surface == .googleVoice
        ? CallSpeakerCallers(stretches: names.allCallers, multiParty: names.multiParty) : nil)
  }
}
