import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// One stretch of the meeting timeline, half-open: `startMs` is inside, `endMs` is not.
package struct MeetingNamingInterval: Sendable, Equatable {
  package let startMs: Int
  package let endMs: Int

  /// `nil` for an empty or reversed stretch, which can hold no evidence.
  package init?(startMs: Int, endMs: Int) {
    guard startMs < endMs else { return nil }
    self.startMs = startMs
    self.endMs = endMs
  }

  func contains(_ ms: Int) -> Bool { startMs <= ms && ms < endMs }
}

/// A stretch the pass wrote a marker for instead of speech (#4013 r3 F1): a piece that failed
/// twice, or audio that exists but cannot be read. `endMs` is `nil` when nothing bounds it (a
/// damaged last file); such a marker excludes everything from its start on, never a guessed end.
/// A marker belongs to one track: only a call-sound marker removes call-sound evidence.
package struct MeetingNamingMarker: Sendable, Equatable {
  package let track: MeetingTrackKind
  package let startMs: Int
  package let endMs: Int?

  package init(track: MeetingTrackKind, startMs: Int, endMs: Int?) {
    self.track = track
    self.startMs = startMs
    self.endMs = endMs
  }
}

/// What the processing pass knows before composition discards piece provenance (#4013 r3 F1),
/// supplied with the composition so naming never infers it from rendered marker text.
///
/// The pass builds this from its `MeetingTrackInput` values (built after #3973 PR C lands);
/// tests supply it directly, which proves the policy, not that extraction.
package struct MeetingNamingEligibility: Sendable, Equatable {
  /// Genuine diarized call-sound speaker ids as composed (`sys:<diarizer id>`). The call
  /// fallback `sys:call`, microphone ids, Both and Unknown are never genuine and are ignored
  /// even if listed.
  package let callSpeakerIDs: Set<String>
  /// Where the call sound held transcribed speech.
  package let callSpeech: [MeetingNamingInterval]
  /// Markers on both tracks. Every call-sound marker is excluded, whichever speaker composition
  /// gave it; a microphone marker says nothing about the call sound and is not.
  package let markers: [MeetingNamingMarker]

  package init(
    callSpeakerIDs: Set<String>, callSpeech: [MeetingNamingInterval],
    markers: [MeetingNamingMarker]
  ) {
    self.callSpeakerIDs = callSpeakerIDs
    self.callSpeech = callSpeech
    self.markers = markers
  }
}

/// Proposed display names for call-sound speakers and why there are none when there are none.
/// Proposals only: the committed count of automatic names is the durable History write's
/// answer (#4013 r3 F4), because manual names may displace these.
package struct MeetingNamingResult: Sendable, Equatable {
  package enum Outcome: String, Sendable, Equatable {
    /// At least one proposal.
    case named
    /// No call-speaker evidence was saved for this meeting.
    case noLog
    /// The call app could not be read: no Accessibility permission.
    case noPermission
    /// The call app was found but could not be read.
    case unreadable
    /// The saved evidence is from a call app with no talker reader, or does not say which
    /// app, or its source does not match that app's reader.
    case unsupported
    /// A rules-driven call app whose frozen rules are missing, no longer decode, or could not
    /// have reported a talker.
    case rulesUnusable
    /// The saved evidence does not say how observation went (an older or newer log).
    case statusUnknown
    /// The saved log has no indicator correction (an older log, or a surface with none
    /// configured when it recorded); votes cannot be placed on the audio.
    case lagUnmeasured
    /// No genuine call-sound speaker has eligible speech, or eligibility was not supplied.
    case noEligibleSpeakers
    /// No usable talking evidence fell inside eligible speech.
    case noSignal
    /// Evidence existed but no speaker reached a unique, qualifying name.
    case ambiguous
  }

  /// Display names keyed by the composition's speaker id.
  package let proposals: [String: String]
  package let outcome: Outcome
  /// How many of `proposals` the one-on-one rule added (#4013 chunk 14); a local count only.
  package var pairProposals = 0
}

/// Automatic speaker naming (#4013 §3 item 5, r2 items 7-8, r3 F1). Pure and deterministic: the
/// same composition, eligibility and log always give the same proposals, on a fresh pass and on
/// one that reused checkpointed words. It never changes the composition.
///
/// For each genuine call-sound speaker, every saved observation whose audio-aligned time
/// (`observationMs - lag`) falls inside that speaker's eligible speech is one vote for the one
/// non-self name the app showed talking. A speaker is named when its top name has at least
/// `minimumVotes` votes and at least `minimumShare` of ALL its votes (competing names included),
/// and no other speaker claims that name as strongly. Anything less leaves "Speaker N".
///
/// One-on-one rule (#4013 chunk 14, after Granola 7.668.3's `zN`; #4477): where the saved
/// evidence proves a two-person call (`CallPairStretch`) and the app marked which of the two is
/// the user, the call sound in that stretch can only be the other person. A proven two-person
/// stretch may name its dominant call-sound speaker when it has enough speech
/// (`minimumPairSpeechMs`) and the required share (`minimumPairVoiceShare`); other clusters
/// retain their labels. A name applies to the whole speaker, including speech outside the
/// stretch. Vote proposals and reserved names win: the rule only fills speakers votes left as
/// "Speaker N".
package enum MeetingSpeakerNamer {
  /// Proposed in the plan, to be confirmed by the real-call measurements (C1).
  package static let minimumVotes = 3
  package static let minimumShare = 0.7
  /// A two-person stretch counts only after this long (Granola `zN`: 15,000 ms). Granola also
  /// waives it when only one remote was ever seen; that shortcut is not taken here, because a
  /// saved recording cannot prove nobody else was present while it was not being read (#4206).
  /// That reason still governs the duration: this minimum is never waived. Separately, a stretch
  /// may now be proven without a shown count when the user's own Zoom share hides every count
  /// (founder 2026-11-03, after Granola's `II()`, which accepts a headcount of two or unknown;
  /// `CallSpeakerAccumulator.pairEvidence`); it still has to last this long. Zoom app stretches
  /// may add up to it and to the speech (`pieces`, #4935): only read time, never a gap.
  package static let minimumPairStretchMs = 15_000
  /// Minimum eligible speech from the dominant speaker inside one stretch.
  /// Engineering threshold, not a Granola constant.
  package static let minimumPairSpeechMs = 3_000
  /// Founder decision (#4477): share of all eligible call-speaker time in the window. It
  /// replaces the old "no other call voice at all" rule (#4013 R1.5), whose premise that the
  /// diarizer keeps one remote voice as one speaker failed on a real 2026-11-10 call. Two
  /// comparable voices (two people sharing one laptop) still give nothing.
  package static let minimumPairVoiceShare = 0.9

  package static func propose(
    composition: MeetingComposition, eligibility: MeetingNamingEligibility?, log: CallSpeakerLog?
  ) -> MeetingNamingResult {
    func none(_ outcome: MeetingNamingResult.Outcome) -> MeetingNamingResult {
      MeetingNamingResult(proposals: [:], outcome: outcome)
    }
    // A log with no segment read no call at all.
    guard let log, !log.segments.isEmpty else { return none(.noLog) }
    // Each segment is evidence on its own: its status, its surface and source, its own lag.
    // A calling site's panel (#5466) gives no talker votes, so it needs no lag.
    var usable: [(segment: CallSpeakerSegment, lag: CallSpeakerLag?)] = []
    var refusals: [MeetingNamingResult.Outcome] = []
    for segment in log.segments {
      if let refusal = segmentRefusal(segment, rules: log.rules) {
        refusals.append(refusal)
      } else {
        usable.append((segment, segment.lag))
      }
    }
    if usable.isEmpty {
      // One reason when every segment gives the same one; mixed reasons are not guessed at.
      let reasons = Set(refusals)
      return none(reasons.count == 1 ? refusals[0] : .statusUnknown)
    }
    // `rosterFromParticipantList` is provenance only (#4013 r5 item 1): a tile roster names
    // people too. Only observations admitted by `CallSpeakerAdmission` were saved, and a name
    // two distinct participants share is excluded below.
    guard let eligibility else { return none(.noEligibleSpeakers) }

    let speech = eligibleSpeech(composition: composition, eligibility: eligibility)
    guard !speech.isEmpty else { return none(.noEligibleSpeakers) }

    // A name is nameable only where its own segment shows it once, and never when any segment
    // shows it shared or as the user. Votes from every segment add up before any name is chosen.
    let selfNames = Set(log.segments.flatMap(\.roster.selfNames))
    let shared = Set(
      log.segments.flatMap { segment -> [String] in
        var counts: [String: Int] = [:]
        for name in segment.roster.names { counts[name, default: 0] += 1 }
        return counts.filter { $0.value > 1 }.map(\.key)
      })
    var votes: [String: [String: Int]] = [:]
    for (segment, lag) in usable {
      guard let lag else { continue }
      let nameable = uniqueRosterNames(segment.roster).subtracting(shared).subtracting(selfNames)
      let presence = Dictionary(
        (segment.presence ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
      for observation in segment.observations {
        let others = observation.speaking.filter { !selfNames.contains($0) }
        // Exactly one person talking, and that name names one person on this call.
        guard others.count == 1, let name = others.first, nameable.contains(name) else {
          continue
        }
        // A name the participant list had confirmed gone at that moment contradicts the vote.
        // Presence is on the recording clock, like the observation before its lag.
        if presence[name]?.isConfirmedAbsent(at: observation.observationMs) == true { continue }
        let (aligned, overflow) = observation.observationMs.subtractingReportingOverflow(
          lag.milliseconds)
        // The voice it points to must lie in this segment's own stretch, start included and end
        // excluded (the next segment may start there), so a lag never carries a vote onto
        // another call's speech or into a gap nothing read.
        guard !overflow, aligned >= segment.startMs, aligned < segment.endMs ?? Int.max else {
          continue
        }
        // At most one vote per speaker per observation, however many of its turns overlap.
        for (speaker, intervals) in speech where intervals.contains(where: { $0.contains(aligned) })
        {
          votes[speaker, default: [:]][name, default: 0] += 1
        }
      }
    }
    // Each speaker's qualifying name, if any.
    var claims: [String: [(speaker: String, votes: Int)]] = [:]
    for (speaker, tally) in votes {
      let total = tally.values.reduce(0, +)
      guard let top = tally.values.max() else { continue }
      let leaders = tally.filter { $0.value == top }
      guard leaders.count == 1, let winner = leaders.first,
        top >= minimumVotes, Double(top) >= minimumShare * Double(total)
      else { continue }
      claims[winner.key, default: []].append((speaker, top))
    }
    // A name goes only to its unique strongest claimant; an equal claim assigns it to none.
    var proposals: [String: String] = [:]
    for (name, claimants) in claims {
      guard let strongest = claimants.map(\.votes).max() else { continue }
      let atTop = claimants.filter { $0.votes == strongest }
      if atTop.count == 1 { proposals[atTop[0].speaker] = name }
    }
    let voteOutcome: MeetingNamingResult.Outcome =
      votes.isEmpty ? .noSignal : (proposals.isEmpty ? .ambiguous : .named)

    let added = pairProposals(
      segments: usable.map(\.segment), speech: speech, shared: shared,
      votes: votes, voteProposals: proposals)
    let merged = proposals.merging(added) { vote, _ in vote }
    var result = MeetingNamingResult(
      proposals: merged, outcome: merged.isEmpty ? voteOutcome : .named)
    result.pairProposals = merged.count - proposals.count
    return result
  }

  /// The one-on-one rule's names for speakers votes did not name (plan R1.5, R2.4, R3.2).
  static func pairProposals(
    segments: [CallSpeakerSegment],
    speech: [String: [MeetingNamingInterval]], shared: Set<String>,
    votes: [String: [String: Int]], voteProposals: [String: String]
  ) -> [String: String] {
    // Windows that name one speaker, by speaker and name.
    var windows: [String: [String: [MeetingNamingInterval]]] = [:]
    // A calling-site call that was ever merged with another (#5466) names nobody from its panel,
    // in any segment: who spoke after the merge cannot be told apart.
    let merged = segments.contains { $0.callers?.multiParty == true }
    for segment in segments {
      var groups: [(remote: String, windows: [MeetingNamingInterval])] = []
      var pieces: [String: [MeetingNamingInterval]] = [:]
      // The panel's one named party is the whole far side; the panel never shows the user.
      for stretch in merged ? [] : segment.callers?.stretches ?? [] {
        guard !shared.contains(stretch.caller),
          let window = MeetingNamingInterval(startMs: stretch.firstMs, endMs: stretch.lastMs),
          length([window]) >= minimumPairStretchMs,
          speech.values.reduce(0, { $0 + length(intersect($1, [window])) }) >= minimumPairSpeechMs
        else { continue }
        groups.append((stretch.caller, [window]))
      }
      for stretch in segment.pairs ?? [] {
        guard let remote = remote(in: stretch, segmentSelf: segment.roster.selfNames),
          !shared.contains(remote),
          let window = MeetingNamingInterval(startMs: stretch.firstMs, endMs: stretch.lastMs)
        else { continue }
        // Decided alone with enough speech, so a second voice never drowns in the sum.
        if length([window]) >= minimumPairStretchMs,
          speech.values.reduce(0, { $0 + length(intersect($1, [window])) }) >= minimumPairSpeechMs
        {
          groups.append((remote, [window]))
        } else if neverShowedAThirdPerson(segment, pair: stretch.names) {
          pieces[remote, default: []].append(window)
        }
      }
      groups += pieces.filter { length($0.value) >= minimumPairStretchMs }
        .map { ($0.key, $0.value) }
      for (remote, group) in groups {
        // Count every genuine voice, including vote-named voices, in the denominator.
        var heard: [(speaker: String, ms: Int)] = []
        for (speaker, intervals) in speech {
          let ms = length(intersect(intervals, normalized(group)))
          if ms > 0 { heard.append((speaker, ms)) }
        }
        // A top-duration tie cannot pass the share (each tied leader holds at most half), so
        // Dictionary order never changes an accepted speaker.
        guard let top = heard.max(by: { $0.ms < $1.ms }),
          top.ms >= minimumPairSpeechMs,
          Double(top.ms) >= minimumPairVoiceShare * Double(heard.reduce(0) { $0 + $1.ms })
        else { continue }
        windows[top.speaker, default: [:]][remote, default: []] += group
      }
    }

    // Each speaker's claim: its overlapping windows counted once, per name.
    var claims: [String: [(speaker: String, ms: Int)]] = [:]
    for (speaker, byName) in windows where voteProposals[speaker] == nil {
      let measured = byName.mapValues { length(intersect(speech[speaker] ?? [], normalized($0))) }
      let total = measured.values.reduce(0, +)
      guard let top = measured.values.max(), total > 0 else { continue }
      let leaders = measured.filter { $0.value == top }
      guard leaders.count == 1, let winner = leaders.first,
        Double(top) >= minimumShare * Double(total)
      else { continue }
      // Talker votes for this speaker that point at anyone else contradict the rule unless
      // they are a minority (#4477: Zoom's tag flickers between guests before one leaves).
      // No votes permits naming; otherwise competing votes must be a minority.
      let tally = votes[speaker] ?? [:]
      let own = tally[winner.key, default: 0]
      let others = tally.filter { $0.key != winner.key }.values.reduce(0, +)
      if others > 0, others >= own { continue }
      claims[winner.key, default: []].append((speaker, top))
    }
    let reserved = Set(voteProposals.values)
    var proposals: [String: String] = [:]
    for (name, claimants) in claims where !reserved.contains(name) {
      guard let strongest = claimants.map(\.ms).max() else { continue }
      let atTop = claimants.filter { $0.ms == strongest }
      if atTop.count == 1 { proposals[atTop[0].speaker] = name }
    }
    return proposals
  }

  /// Whether short stretches may add up (#4935): a Zoom app segment that showed only the pair.
  static func neverShowedAThirdPerson(_ segment: CallSpeakerSegment, pair: [String]) -> Bool {
    segment.surface == .zoomApp && segment.health?.thirdPersonSightings == 0
      && Set(segment.roster.names + segment.roster.selfNames).isSubset(of: pair)
  }

  /// The other person in a two-person stretch, or `nil` when the evidence does not identify
  /// exactly one of the two as the user (plan R3.2, r4). Identity comes from the stretch itself:
  /// the app's mark during the stretch, else the signed-in account name read with it when it is
  /// exactly one of the two (the founder's D5 exception, plan r4). The segment's marks, which may
  /// be from earlier in the call, can only confirm: one that names anyone else abstains.
  static func remote(in stretch: CallPairStretch, segmentSelf: [String]) -> String? {
    let pair = Set(stretch.names)
    guard pair.count == 2 else { return nil }
    let stretchSelf = Set(stretch.selfNames)
    // A mark for someone not on this two-person call is a contradiction, not an absence.
    guard stretchSelf.isSubset(of: pair), stretchSelf.count <= 1 else { return nil }
    let user: String
    if let marked = stretchSelf.first {
      user = marked
    } else {
      let account = Set(stretch.accountNames).intersection(pair)
      guard stretch.accountNames.count == 1, account.count == 1, let named = account.first else {
        return nil
      }
      user = named
    }
    guard Set(segmentSelf).isSubset(of: [user]) else { return nil }
    return pair.subtracting([user]).first
  }

  static func length(_ intervals: [MeetingNamingInterval]) -> Int {
    intervals.reduce(0) { $0 + ($1.endMs - $1.startMs) }
  }

  /// Why a segment is not naming evidence, in the order a single-surface log was judged: its
  /// status, then its reader, then its lag. `nil` when it may vote.
  static func segmentRefusal(_ segment: CallSpeakerSegment, rules: FrozenTalkerRules?)
    -> MeetingNamingResult.Outcome?
  {
    switch segment.status {
    case .observed: break
    case .noPermission: return .noPermission
    case .unreadable: return .unreadable
    case .unsupported: return .unsupported
    case nil: return .statusUnknown
    }
    if let refusal = evidenceRefusal(segment, rules: rules) { return refusal }
    // A calling site's panel (#5466) is not timed against the audio, so it needs no lag.
    if segment.surface == .googleVoice { return nil }
    return segment.lag == nil ? .lagUnmeasured : nil
  }

  /// Whether the segment could only have come from a reader that reports talkers: a talker
  /// surface, the source that surface's reader writes, and for a rules-driven surface frozen
  /// rules that still decode (the rules store's own decoder) and allow that surface to report a
  /// talker.
  static func evidenceRefusal(_ segment: CallSpeakerSegment, rules frozenRules: FrozenTalkerRules?)
    -> MeetingNamingResult.Outcome?
  {
    guard let surface = segment.surface else { return .unsupported }
    switch surface {
    // Native readers: the app's own words, or Zoom web's layout, never selector rules.
    case .zoomApp, .teamsApp, .zoomWeb, .googleVoice:
      return segment.source == .app ? nil : .unsupported
    case .meet, .teamsWeb, .slackApp, .slackWeb:
      guard segment.source == .rules else { return .unsupported }
      guard let frozen = frozenRules, let rules = TalkerRulesSnapshot.thaw(frozen),
        rules.rule(for: surface).mayReportTalker
      else { return .rulesUnusable }
      return nil
    case .facetime, .webex, .dialpad, .gather, .lark, .voov, .whereby, .jitsi:
      return .unsupported
    }
  }

  /// Each genuine call-sound speaker's turns, cut to call speech and with every marker removed.
  /// Speakers left with no eligible time are absent.
  static func eligibleSpeech(
    composition: MeetingComposition, eligibility: MeetingNamingEligibility
  ) -> [String: [MeetingNamingInterval]] {
    let genuine = eligibility.callSpeakerIDs.filter(isGenuineCallSpeaker)
    let callSpeech = normalized(eligibility.callSpeech)
    var result: [String: [MeetingNamingInterval]] = [:]
    for turn in composition.turns where genuine.contains(turn.speakerId) {
      guard let start = turn.startMs, let end = turn.endMs,
        let interval = MeetingNamingInterval(startMs: start, endMs: end)
      else { continue }
      result[turn.speakerId, default: []].append(interval)
    }
    for (speaker, turns) in result {
      var kept = intersect(normalized(turns), callSpeech)
      for marker in eligibility.markers where marker.track == .callSound {
        kept = subtract(marker, from: kept)
      }
      result[speaker] = kept.isEmpty ? nil : kept
    }
    return result
  }

  static func isGenuineCallSpeaker(_ id: String) -> Bool {
    let prefix = "\(MeetingTrackKind.callSound.speakerPrefix):"
    return id.hasPrefix(prefix) && id.count > prefix.count
      && id != MeetingTranscriptComposer.fallbackCallSpeakerID
  }

  /// Roster names that appear exactly once; self names are never candidates.
  static func uniqueRosterNames(_ roster: CallSpeakerRoster) -> Set<String> {
    var counts: [String: Int] = [:]
    for name in roster.names { counts[name, default: 0] += 1 }
    let selfNames = Set(roster.selfNames)
    return Set(counts.filter { $0.value == 1 && !selfNames.contains($0.key) }.keys)
  }

  // MARK: - Interval sets (sorted, disjoint, half-open)

  static func normalized(_ intervals: [MeetingNamingInterval]) -> [MeetingNamingInterval] {
    let sorted = intervals.sorted { ($0.startMs, $0.endMs) < ($1.startMs, $1.endMs) }
    var merged: [MeetingNamingInterval] = []
    for interval in sorted {
      if let last = merged.last, interval.startMs <= last.endMs {
        if interval.endMs > last.endMs,
          let joined = MeetingNamingInterval(
            startMs: last.startMs, endMs: interval.endMs)
        {
          merged[merged.count - 1] = joined
        }
      } else {
        merged.append(interval)
      }
    }
    return merged
  }

  static func intersect(_ a: [MeetingNamingInterval], _ b: [MeetingNamingInterval])
    -> [MeetingNamingInterval]
  {
    var result: [MeetingNamingInterval] = []
    var i = 0
    var j = 0
    while i < a.count, j < b.count {
      if let overlap = MeetingNamingInterval(
        startMs: max(a[i].startMs, b[j].startMs), endMs: min(a[i].endMs, b[j].endMs))
      {
        result.append(overlap)
      }
      if a[i].endMs < b[j].endMs { i += 1 } else { j += 1 }
    }
    return result
  }

  static func subtract(_ marker: MeetingNamingMarker, from intervals: [MeetingNamingInterval])
    -> [MeetingNamingInterval]
  {
    intervals.flatMap { interval -> [MeetingNamingInterval] in
      // An open-ended marker reaches past every interval.
      let markerEnd = marker.endMs ?? Int.max
      // A zero-length bounded marker covers no time; an open-ended one at its start does.
      guard marker.startMs < markerEnd, marker.startMs < interval.endMs,
        markerEnd > interval.startMs
      else { return [interval] }
      return [
        MeetingNamingInterval(startMs: interval.startMs, endMs: marker.startMs),
        MeetingNamingInterval(startMs: markerEnd, endMs: interval.endMs),
      ].compactMap { $0 }
    }
  }
}
