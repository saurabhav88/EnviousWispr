import AVFoundation
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprStorage
import Foundation
import Observation
import os

/// One saved dictation recording read in fixed windows (#3147 §3.1): AAC decoded by Apple's
/// reader into mono 16 kHz Float32, the format the shared playback output plays. The file's own
/// frame count (the encoder's priming and padding already removed) is its length. Opened off the
/// main actor by the player's first window; the player never runs two reads at once.
final class DictationPlaybackAudio: PlaybackWindowAudio, @unchecked Sendable {
  enum Failure: Error, Equatable {
    /// The file is not 16 kHz mono audio this player can read.
    case unsupportedFormat
  }

  private let file: AVAudioFile
  private let lock = NSLock()
  let frames: Int64

  init(url: URL) throws {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    guard file.processingFormat.sampleRate == MeetingAudioFormat.sampleRate,
      file.processingFormat.channelCount == 1
    else { throw Failure.unsupportedFormat }
    self.file = file
    self.frames = file.length
  }

  /// The recording's length in whole milliseconds, read from the file itself.
  var durationMs: Int { Int(frames / Int64(MeetingPlaybackController.samplesPerMs)) }

  func window(startMs: Int, count: Int) throws -> [Float] {
    let perMs = MeetingPlaybackController.samplesPerMs
    let wanted = count * perMs
    var out = [Float](repeating: 0, count: wanted)
    let start = Int64(startMs * perMs)
    guard start < frames else { return out }
    let available = Int(min(Int64(wanted), frames - start))
    try lock.withLock {
      guard
        let buffer = AVAudioPCMBuffer(
          pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(available))
      else { throw Failure.unsupportedFormat }
      file.framePosition = start
      try file.read(into: buffer, frameCount: AVAudioFrameCount(available))
      let read = Int(buffer.frameLength)
      if read > 0 {
        out.withUnsafeMutableBufferPointer { target in
          target.baseAddress!.update(from: buffer.floatChannelData![0], count: read)
        }
      }
    }
    return out
  }
}

/// The one now-playing owner across History's windows (#3147 §3.1, §3.8): starting any meeting
/// or dictation recording pauses the one that was playing, and a deletion stops every player of
/// that recording and confirms physical silence before its files go. Players register when they
/// are made; the owner holds them weakly, while strong `SilenceReceipt`s track active/retiring
/// hardware sessions across view drops and implicit deallocation.
@MainActor
final class PlaybackArbiter {
  private final class Entry {
    weak var player: MeetingPlaybackController?
    init(_ player: MeetingPlaybackController) { self.player = player }
  }

  fileprivate enum PlaybackGroup: Hashable {
    case dictation
    case meeting
    case transcript

    init(_ id: PlaybackSourceID) {
      switch id {
      case .dictation: self = .dictation
      case .meeting: self = .meeting
      case .transcript: self = .transcript
      }
    }

    func uuid(for id: PlaybackSourceID) -> UUID? {
      switch (self, id) {
      case (.dictation, .dictation(let uuid)),
        (.meeting, .meeting(let uuid)),
        (.transcript, .transcript(let uuid)):
        return uuid
      default:
        return nil
      }
    }
  }

  /// Tokenized hold preventing playback of `ids` from starting while deletion or retirement runs.
  @MainActor
  final class DeletionHoldToken {
    fileprivate let ids: [PlaybackSourceID]
    private weak var arbiter: PlaybackArbiter?
    private var released = false

    fileprivate init(ids: [PlaybackSourceID], arbiter: PlaybackArbiter) {
      self.ids = ids
      self.arbiter = arbiter
    }

    func release() {
      guard !released else { return }
      released = true
      for id in ids { arbiter?.releaseDeletionHold(id) }
    }
  }

  /// Tokenized hold preventing playback in a group from starting while bulk deletion runs.
  @MainActor
  final class GroupHoldToken {
    private let group: PlaybackGroup
    private weak var arbiter: PlaybackArbiter?
    private var released = false

    fileprivate init(group: PlaybackGroup, arbiter: PlaybackArbiter) {
      self.group = group
      self.arbiter = arbiter
    }

    func release() {
      guard !released else { return }
      released = true
      arbiter?.releaseGroupHold(group)
    }
  }

  typealias AllDictationsHoldToken = GroupHoldToken
  typealias AllMeetingsHoldToken = GroupHoldToken
  typealias AllTranscriptsHoldToken = GroupHoldToken

  /// Strong per-session silence acknowledgment shared by explicit `halt()` and implicit `deinit`.
  final class SilenceReceipt: @unchecked Sendable {
    let sourceID: PlaybackSourceID?
    @MainActor weak var owner: MeetingPlaybackController?
    private weak var arbiter: PlaybackArbiter?
    private let state = OSAllocatedUnfairLock<(acknowledged: Bool, implicitDeinitPending: Bool)>(
      initialState: (false, false))
    private var mainSettled = false

    @MainActor
    fileprivate init(
      sourceID: PlaybackSourceID?, owner: MeetingPlaybackController, arbiter: PlaybackArbiter
    ) {
      self.sourceID = sourceID
      self.owner = owner
      self.arbiter = arbiter
    }

    var isAcknowledged: Bool { state.withLock { $0.acknowledged } }
    var isImplicitDeinitPending: Bool {
      state.withLock { $0.implicitDeinitPending && !$0.acknowledged }
    }

    func markImplicitDeinitStarted() {
      state.withLock {
        if !$0.acknowledged { $0.implicitDeinitPending = true }
      }
    }

    func acknowledgeFromDeinit() {
      let shouldNotify = state.withLock { s -> Bool in
        s.implicitDeinitPending = false
        guard !s.acknowledged else { return false }
        s.acknowledged = true
        return true
      }
      if shouldNotify {
        DispatchQueue.main.async { [self] in
          settleOnMain(wasExplicitStop: false)
        }
      }
    }

    @MainActor
    func acknowledgeOnMain(wasExplicitStop: Bool) {
      state.withLock { s in
        s.implicitDeinitPending = false
        s.acknowledged = true
      }
      settleOnMain(wasExplicitStop: wasExplicitStop)
    }

    @MainActor
    private func settleOnMain(wasExplicitStop: Bool) {
      guard !mainSettled else { return }
      mainSettled = true
      arbiter?.receiptSettled(self, wasExplicitStop: wasExplicitStop)
    }
  }

  private struct SilenceWaiter {
    let id: UUID
    let matches: (PlaybackSourceID) -> Bool
    let resume: @MainActor (Bool) -> Void
  }

  private var players: [PlaybackSourceID: [Entry]] = [:]
  private weak var nowPlaying: MeetingPlaybackController?
  private weak var requested: MeetingPlaybackController?
  private var activeHandoffReceipt: SilenceReceipt?
  private var handoffWaitingReceipts: [ObjectIdentifier: SilenceReceipt] = [:]
  private var beginWhenSilent: (@MainActor () -> Void)?

  private var liveReceipts: [PlaybackSourceID: [ObjectIdentifier: SilenceReceipt]] = [:]
  private var pendingExplicitSilence: [PlaybackSourceID: Int] = [:]
  private var silenceWaiters: [UUID: SilenceWaiter] = [:]

  /// Bumped for a recording whenever its audio is being deleted, so a view that began looking up
  /// that recording earlier never builds a player from the stale answer.
  private var deletions: [PlaybackSourceID: Int] = [:]
  private var heldStarts: Set<PlaybackSourceID> = []
  private var deletionHolds: [PlaybackSourceID: Int] = [:]
  private var groupHolds: [PlaybackGroup: Int] = [:]

  /// Precedent: `AudioUnitLane.retireLimit` (5s bounded audio-driver teardown limit).
  static let defaultSilenceTimeout: Duration = AudioUnitLane.retireLimit
  private let silenceTimeout: Duration
  private let sleep: @Sendable (Duration) async throws -> Void

  init(
    silenceTimeout: Duration = PlaybackArbiter.defaultSilenceTimeout,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.silenceTimeout = silenceTimeout
    self.sleep = sleep
  }

  func register(_ player: MeetingPlaybackController, as id: PlaybackSourceID) {
    var entries = players[id, default: []].filter { $0.player != nil }
    entries.append(Entry(player))
    players[id] = entries
  }

  /// #3147 PR4B: recordings whose files are being switched (a meeting's compacted copy being
  /// committed): their players may not start until the switch ends.
  func holdStarts(_ id: PlaybackSourceID) { heldStarts.insert(id) }
  func releaseStarts(_ id: PlaybackSourceID) { heldStarts.remove(id) }

  /// Whether a player of `id` may start playing now.
  func mayStart(_ id: PlaybackSourceID) -> Bool {
    guard !heldStarts.contains(id), deletionHolds[id, default: 0] == 0 else { return false }
    return groupHolds[PlaybackGroup(id), default: 0] == 0
  }

  func beginDeletionHold(_ id: PlaybackSourceID) -> DeletionHoldToken {
    beginDeletionHold([id])
  }

  private func beginDeletionHold(_ ids: [PlaybackSourceID]) -> DeletionHoldToken {
    for id in ids { deletionHolds[id, default: 0] += 1 }
    return DeletionHoldToken(ids: ids, arbiter: self)
  }

  private func releaseDeletionHold(_ id: PlaybackSourceID) {
    let next = deletionHolds[id, default: 0] - 1
    if next > 0 { deletionHolds[id] = next } else { deletionHolds.removeValue(forKey: id) }
  }

  private func beginGroupHold(_ group: PlaybackGroup) -> GroupHoldToken {
    groupHolds[group, default: 0] += 1
    return GroupHoldToken(group: group, arbiter: self)
  }

  private func releaseGroupHold(_ group: PlaybackGroup) {
    let next = max(0, groupHolds[group, default: 0] - 1)
    if next > 0 { groupHolds[group] = next } else { groupHolds.removeValue(forKey: group) }
  }

  func beginAllDictationsHold() -> AllDictationsHoldToken { beginGroupHold(.dictation) }

  func beginAllMeetingsHold() -> AllMeetingsHoldToken { beginGroupHold(.meeting) }

  func beginAllTranscriptsHold() -> AllTranscriptsHoldToken { beginGroupHold(.transcript) }

  func beginSession(for player: MeetingPlaybackController) -> SilenceReceipt {
    let receipt = SilenceReceipt(sourceID: player.sourceID, owner: player, arbiter: self)
    if let id = player.sourceID {
      liveReceipts[id, default: [:]][ObjectIdentifier(receipt)] = receipt
    }
    return receipt
  }

  func request(_ player: MeetingPlaybackController) {
    if let previous = requested, previous !== player { previous.pause() }
    requested = player
  }

  func handoff(
    to player: MeetingPlaybackController, currentReceipt: SilenceReceipt?,
    begin: @escaping @MainActor () -> Void
  ) {
    guard requested === player else { return }
    if let active = activeHandoffReceipt, active !== currentReceipt, active.owner !== player {
      activeHandoffReceipt = nil
      if !active.isAcknowledged {
        handoffWaitingReceipts[ObjectIdentifier(active)] = active
      }
      active.owner?.yieldToReplacement()
    } else if let old = nowPlaying, old !== player {
      old.yieldToReplacement()
    }
    beginWhenSilent = { [weak self, weak player] in
      guard let self, let player, requested === player else { return }
      begin()
    }
    startIfSilent()
  }

  func commitPlaying(_ player: MeetingPlaybackController, receipt: SilenceReceipt?) {
    if requested === player { requested = nil }
    nowPlaying = player
    if let receipt, !receipt.isAcknowledged {
      activeHandoffReceipt = receipt
    } else {
      activeHandoffReceipt = nil
    }
  }

  func withdraw(_ player: MeetingPlaybackController) {
    if requested === player {
      requested = nil
      beginWhenSilent = nil
    }
  }

  func willStop(_ player: MeetingPlaybackController, receipt: SilenceReceipt?) -> @MainActor () -> Void
  {
    withdraw(player)
    if nowPlaying === player { nowPlaying = nil }
    if let receipt, activeHandoffReceipt === receipt {
      activeHandoffReceipt = nil
      if !receipt.isAcknowledged {
        handoffWaitingReceipts[ObjectIdentifier(receipt)] = receipt
      }
    }
    if let id = player.sourceID {
      pendingExplicitSilence[id, default: 0] += 1
    }
    var finished = false
    let sourceID = player.sourceID
    return { [weak self, receipt] in
      guard !finished else { return }
      finished = true
      if let receipt {
        receipt.acknowledgeOnMain(wasExplicitStop: true)
      } else if let self, let sourceID {
        self.decrementExplicitSilence(for: sourceID)
      }
    }
  }

  private func decrementExplicitSilence(for id: PlaybackSourceID) {
    let next = pendingExplicitSilence[id, default: 0] - 1
    if next > 0 {
      pendingExplicitSilence[id] = next
    } else {
      pendingExplicitSilence.removeValue(forKey: id)
    }
    notifyWaitersIfSilent()
  }

  private func receiptSettled(_ receipt: SilenceReceipt, wasExplicitStop: Bool) {
    if activeHandoffReceipt === receipt { activeHandoffReceipt = nil }
    handoffWaitingReceipts.removeValue(forKey: ObjectIdentifier(receipt))
    if let id = receipt.sourceID {
      liveReceipts[id]?.removeValue(forKey: ObjectIdentifier(receipt))
      if liveReceipts[id]?.isEmpty == true { liveReceipts.removeValue(forKey: id) }
      if wasExplicitStop {
        let next = pendingExplicitSilence[id, default: 0] - 1
        if next > 0 {
          pendingExplicitSilence[id] = next
        } else {
          pendingExplicitSilence.removeValue(forKey: id)
        }
      }
    }
    notifyWaitersIfSilent()
    startIfSilent()
  }

  private func startIfSilent() {
    guard handoffWaitingReceipts.isEmpty else { return }
    let begin = beginWhenSilent
    beginWhenSilent = nil
    begin?()
  }

  func isSilencing(_ id: PlaybackSourceID) -> Bool {
    if pendingExplicitSilence[id, default: 0] > 0 { return true }
    return liveReceipts[id]?.values.contains { $0.isImplicitDeinitPending } ?? false
  }

  private func silencingIDs(in group: PlaybackGroup) -> Set<UUID> {
    var ids: Set<UUID> = []
    for (source, count) in pendingExplicitSilence where count > 0 {
      if let uuid = group.uuid(for: source) { ids.insert(uuid) }
    }
    for (source, receipts) in liveReceipts
    where receipts.values.contains(where: { $0.isImplicitDeinitPending }) {
      if let uuid = group.uuid(for: source) { ids.insert(uuid) }
    }
    return ids
  }

  func silencingDictationIDs() -> Set<UUID> { silencingIDs(in: .dictation) }

  func silencingMeetingIDs() -> Set<UUID> { silencingIDs(in: .meeting) }

  func silencingTranscriptIDs() -> Set<UUID> { silencingIDs(in: .transcript) }

  private func hasAnySilencing(matching predicate: (PlaybackSourceID) -> Bool) -> Bool {
    for (source, count) in pendingExplicitSilence where count > 0 && predicate(source) {
      return true
    }
    for (source, receipts) in liveReceipts
    where predicate(source) && receipts.values.contains(where: { $0.isImplicitDeinitPending }) {
      return true
    }
    return false
  }

  private func notifyWaitersIfSilent() {
    let ids = Array(silenceWaiters.keys)
    for waiterID in ids {
      guard let waiter = silenceWaiters[waiterID], !hasAnySilencing(matching: waiter.matches) else {
        continue
      }
      silenceWaiters.removeValue(forKey: waiterID)
      waiter.resume(true)
    }
  }

  /// Waits up to `silenceTimeout` until every active/retiring session matching `predicate` is silent.
  private func waitForSilence(matching predicate: @escaping (PlaybackSourceID) -> Bool) async -> Bool {
    guard hasAnySilencing(matching: predicate) else { return true }
    let waiterID = UUID()
    let sleep = sleep
    let timeout = silenceTimeout
    return await withCheckedContinuation { continuation in
      var settled = false
      let finish: @MainActor (Bool) -> Void = { [weak self] ok in
        guard !settled else { return }
        settled = true
        self?.silenceWaiters.removeValue(forKey: waiterID)
        continuation.resume(returning: ok)
      }
      silenceWaiters[waiterID] = SilenceWaiter(id: waiterID, matches: predicate, resume: finish)
      if !hasAnySilencing(matching: predicate) {
        finish(true)
        return
      }
      Task { @MainActor in
        try? await sleep(timeout)
        finish(!hasAnySilencing(matching: predicate))
      }
    }
  }

  func waitForSilence(for id: PlaybackSourceID) async -> Bool {
    await waitForSilence { $0 == id }
  }

  /// Acquires a deletion start gate, stops players of `id`, and waits boundedly for physical
  /// silence. Returns the held token when silent; releases and returns `nil` on timeout.
  func beginSilencePreflight(for id: PlaybackSourceID) async -> DeletionHoldToken? {
    await beginSilencePreflight(for: [id])
  }

  /// Acquires deletion start gates for all `ids`, stops them, and waits boundedly for physical
  /// silence across the set. Returns the held token when silent; releases and returns `nil` on timeout.
  func beginSilencePreflight(for ids: [PlaybackSourceID]) async -> DeletionHoldToken? {
    let token = beginDeletionHold(ids)
    for id in ids { stopForDeletion(id) }
    let idSet = Set(ids)
    let silent = await waitForSilence { idSet.contains($0) }
    if !silent {
      token.release()
      return nil
    }
    return token
  }

  private func beginGroupSilencePreflight(
    for group: PlaybackGroup, stopAll: () -> Void
  ) async -> (token: GroupHoldToken, unsilenced: Set<UUID>) {
    let token = beginGroupHold(group)
    stopAll()
    _ = await waitForSilence { group.uuid(for: $0) != nil }
    return (token, silencingIDs(in: group))
  }

  func beginAllDictationsSilencePreflight() async -> (
    token: AllDictationsHoldToken, unsilenced: Set<UUID>
  ) {
    await beginGroupSilencePreflight(for: .dictation, stopAll: stopAllDictationsForDeletion)
  }

  func beginAllMeetingsSilencePreflight() async -> (
    token: AllMeetingsHoldToken, unsilenced: Set<UUID>
  ) {
    await beginGroupSilencePreflight(for: .meeting, stopAll: stopAllMeetingsForDeletion)
  }

  func beginAllTranscriptsSilencePreflight() async -> (
    token: AllTranscriptsHoldToken, unsilenced: Set<UUID>
  ) {
    await beginGroupSilencePreflight(for: .transcript, stopAll: stopAllTranscriptsForDeletion)
  }

  /// Whether a player of `id` is open (playing, paused or idle), so background compaction
  /// never changes a recording under a page that is showing it.
  func hasPlayer(_ id: PlaybackSourceID) -> Bool {
    players[id]?.contains { $0.player != nil } ?? false
  }

  func isPlaying(_ id: PlaybackSourceID) -> Bool {
    players[id]?.contains { entry in
      guard let player = entry.player else { return false }
      return (player === nowPlaying && player.state == .playing)
        || (player === requested && player.state == .starting)
    } ?? false
  }

  /// The deletion count for `id`; a lookup that began under an older count is stale.
  func deletionCount(for id: PlaybackSourceID) -> Int { deletions[id, default: 0] }

  /// Stops every player of `id` for good, before its audio is deleted.
  func stopForDeletion(_ id: PlaybackSourceID) {
    deletions[id, default: 0] += 1
    for entry in players.removeValue(forKey: id) ?? [] { entry.player?.stopForDeletion() }
  }

  /// Delete All: stops every dictation player for good.
  func stopAllDictationsForDeletion() {
    dictationEpoch += 1
    for id in Array(players.keys) {
      if case .dictation = id { stopForDeletion(id) }
    }
  }

  /// Delete All: stops every meeting player for good.
  func stopAllMeetingsForDeletion() {
    for id in Array(players.keys) {
      if case .meeting = id { stopForDeletion(id) }
    }
  }

  /// Bumped by Delete All, so a dictation lookup that began before it is stale even for a row
  /// whose id the owner had never seen.
  private(set) var dictationEpoch = 0

  /// #3147 PR3: Delete All stops every imported transcript's player for good, too.
  func stopAllTranscriptsForDeletion() {
    transcriptEpoch += 1
    for id in Array(players.keys) {
      if case .transcript = id { stopForDeletion(id) }
    }
  }

  /// Bumped by `stopAllTranscriptsForDeletion`, so a transcript source lookup that began before
  /// it is stale even for a row the owner had never seen.
  private(set) var transcriptEpoch = 0
}

/// History's view of one dictation's recording (#3147 §3.4).
enum DictationRecordingStatus: Equatable, Sendable {
  case available(url: URL, durationMs: Int, pinned: Bool)
  /// No recording, with the reason (and an expiry's keep period) recorded when it happened
  /// (nil: legacy or unexplained).
  case absent(RecordedAbsence?)
  /// The recording or its metadata could not be read just now; nothing is concluded.
  case unreadable
}

/// Tells History views which dictation recordings changed, so a detail refreshes after a
/// publication, deletion or Keep change without polling the disk.
@MainActor
@Observable
final class DictationRecordingChanges {
  private(set) var revisions: [UUID: Int] = [:]
  private(set) var allRevision = 0
  /// Told after every change, so recording storage use is measured again (`RecordingRetention`).
  @ObservationIgnored var onChange: (@MainActor () -> Void)?

  /// Which rows have a recording, as last read (#4611). A card draws its final shape from this
  /// on first display (player space, or none for a dictation without a recording), so it never
  /// grows or shrinks when its own status read arrives.
  private var listed: Set<UUID>?
  private var read: [UUID: Bool] = [:]
  private var unread: Set<UUID> = []

  func changed(_ rowID: UUID) {
    revisions[rowID, default: 0] += 1
    if !unread.contains(rowID) { unread.insert(rowID) }
    onChange?()
  }

  func changedAll() {
    allRevision += 1
    listed = nil
    read = [:]
    unread = []
    onChange?()
  }

  /// Whether `rowID` has a recording; nil when not known (before the first listing, or after
  /// a change not yet read again).
  func hasRecording(_ rowID: UUID) -> Bool? {
    if unread.contains(rowID) { return nil }
    if let known = read[rowID] { return known }
    return listed?.contains(rowID)
  }

  /// The recordings folder's listing.
  func noteIndex(_ ids: Set<UUID>) {
    listed = ids
    read = [:]
    unread = []
  }

  /// A card's fresh status read. Writes only when the answer differs, so cards that agree with
  /// the listing never redraw each other.
  func note(_ rowID: UUID, hasRecording: Bool) {
    if unread.contains(rowID) { unread.remove(rowID) }
    guard self.hasRecording(rowID) != hasRecording else { return }
    read[rowID] = hasRecording
  }

  /// One number that moves whenever `rowID`'s recording may have changed.
  func revision(for rowID: UUID) -> Int { revisions[rowID, default: 0] &+ allRevision &* 1_000_003 }
}
