import CryptoKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprStorage
import Foundation
import Observation
import os

/// Writes each meeting's summary after its transcript is ready (#3972 R39, R44, R46, R50, R54),
/// with the user's own AI Polish provider and key, held by `MeetingCoordinator`.
///
/// - **When.** The coordinator asks `decide()` before the ready barrier, writes the owed mark
///   (`documents.json` `summaryPending`) before the meeting is ready, sends `meeting.ended` with
///   the decision, then calls `startOwed`. The mark stays until the attempt is settled, so a quit
///   at any point leaves the summary owed and a relaunch finishes it (`resumeOwed`).
/// - **Dictation and meeting work first.** A local model (Ollama on this Mac, Apple
///   Intelligence) is called one call at a time, each admitted only when dictation is idle, no
///   meeting engine unit runs and no final pass is due (`MeetingLocalModelLane`); local attempts
///   run one after another. A hosted model is called at once.
/// - **Never stale, never over the user.** The inputs are read from what History shows (echo
///   hidden), the saved notes and the speaker names, and checked again before and after the
///   save; the store refuses to replace the user's own summary unless the user confirmed
///   replacing exactly that text ("Write again").
/// - **One telemetry row per settled attempt** (`meeting.summary_finished`). An attempt a quit
///   stopped, or whose owed mark could not be cleared, is not settled: it stays owed and its one
///   row is sent when a later run settles it.
/// - **Drains.** A deletion waits until its logical attempt (and document save) has settled,
///   without touching meeting files afterwards; physical exclusion holds the local lane until the
///   underlying model call exits (#5027). An attempt calling a model or saving holds a relaunch
///   (`hasWorkInFlight`); one only waiting for its turn does not.
@MainActor
@Observable
final class MeetingSummaryOwner {
  struct Dependencies {
    /// "Write a summary when a meeting ends".
    var isEnabled: @MainActor () -> Bool
    /// #5747: user-defined custom summary templates.
    var customTemplates: @MainActor () -> [MeetingSummaryCustomTemplate] = { [] }
    /// The AI Polish provider and the model it uses now.
    var selection: @MainActor () -> (provider: LLMProvider, model: String)
    /// #4353 D6: the cloud model list in use now. Read once per attempt, beside `selection`,
    /// and never part of the selection-change checks: a background refresh does not cancel
    /// an attempt already underway.
    var cloudModelList: @MainActor () -> CloudModelList?
    /// The call for a provider and model under the attempt's captured cloud model list, or why
    /// there is none (`MeetingSummaryProviders`).
    var prepare:
      @MainActor (LLMProvider, String, CloudModelList?) async -> Result<
        MeetingSummaryProviders.Prepared, MeetingSummaryProviders.Unavailable
      >
    /// What History shows for a ready meeting, echo hidden, and its speaker names. Nil when
    /// the meeting is not ready, gone, or has nothing visible.
    var visibleTranscript: @MainActor (UUID) -> VisibleTranscript?
    /// #4148: true only for known, ready inputs with no visible transcript text. False when
    /// the meeting is not ready, gone, or its facts cannot be read.
    var hasNoWords: @MainActor (UUID) -> Bool
    /// #4286: what the summary is told about the meeting (its record's start, recorded length
    /// and call app, and its saved calendar facts). Nil when the meeting is not known.
    var promptFacts: @MainActor (UUID) -> MeetingPromptFacts? = { _ in nil }
    /// True when a local model call may start: dictation idle, no meeting engine unit running,
    /// no final pass due.
    /// #4319: per provider, because an EG-1 summary also waits while a file import holds a
    /// bundled server (it would otherwise borrow the server the import is using).
    var isLocalTurn: @MainActor (LLMProvider) -> Bool
    /// Pokes for inputs of `isLocalTurn` that Observation cannot see.
    var wakes: MeetingWakeSignal?
    var emitFinished: @MainActor (MeetingSummaryFinishedTelemetry) -> Void
    var log: @MainActor (String) -> Void
    var presentLimit: @MainActor (LimitFailure, @escaping @MainActor () -> Bool) -> Void = { _, _ in
    }
    /// #4012 D8, R6: names a meeting that has no name yet with the summary's AI title
    /// (`MeetingCoordinator.assignAITitle`).
    var assignTitle: @MainActor (UUID, String) async -> Void = { _, _ in }
    /// #5652: work on the summary has ended, with its links and its title or without a summary:
    /// the meeting's note may go.
    var contentReady: @MainActor (UUID) -> Void = { _ in }
    /// #3147 PR4A (D5): the meeting's visible turns (the same projection `visibleTranscript`
    /// reads, echo hidden) and its note blocks, for a summary with references. Nil when they
    /// are not known; read only on a qualified route.
    var referenceSources: @MainActor (UUID) -> MeetingSummaryReferenceSources? = { _ in nil }
    /// #3147 PR4A (D5): whether a provider and model write summaries with references. The app
    /// keeps the qualification table's answer; tests name a route.
    var writesReferences: @MainActor (LLMProvider, String) -> Bool = {
      MeetingSummaryReferences.isQualified(provider: $0, model: $1)
    }
    /// #3147 PR4A (D5): saves the reference document beside the summary just saved (nil
    /// removes an older one), through the meeting's writer. False when it could not be saved:
    /// the summary stays readable and simply has no links.
    var saveReferences: @MainActor (UUID, MeetingSummaryDocument?) async -> Bool = { _, _ in
      true
    }
    /// The summary writer; the real one in the app, a fake in tests.
    var write:
      @MainActor (
        _ transcript: String, _ notes: String, _ facts: String,
        _ window: MeetingSummary.Window, _ timeoutSeconds: Double,
        _ references: MeetingSummary.ReferenceRequest?,
        _ admit: @escaping MeetingSummary.Admit, _ complete: @escaping MeetingSummary.Complete
      ) async throws -> MeetingSummary.Written = {
        transcript, notes, facts, window, timeout, references, admit, complete in
        try await MeetingSummary.write(
          transcript: transcript, notes: notes, facts: facts, window: window,
          callTimeoutSeconds: timeout, references: references, admit: admit, complete: complete)
      }
    /// Time limits for one model call. Policies until R51's measurements: a local model writes
    /// 1,500 tokens in about a minute on an M-series Mac, a hosted reasoning model in under two.
    var localCallTimeoutSeconds: Double = Self.defaultLocalCallTimeoutSeconds
    var hostedCallTimeoutSeconds: Double = 180
    /// #4319: the one local call limit, read by these dependencies and by EG-1's preparation
    /// (its request waits this plus ten seconds, so this limit fires first).
    static let defaultLocalCallTimeoutSeconds: Double = 300
    /// #4319: the weights' revision for a provider whose model name is fixed while its weights
    /// change (EG-M), so a new release makes an older summary out of date; nil for the rest.
    var artifactRevision: @MainActor (LLMProvider) -> String? = { _ in nil }
    /// True while EG-M is downloading/preparing/verifying or pending automatic background
    /// download, so owed summaries stay pending on disk until the model is admitted.
    var isEGMWaitingForDownload: @MainActor () -> Bool = { false }
    /// Ready, non-deleted meetings whose owed summaries may be resumed when EG-M finishes
    /// downloading.
    var readyMeetingIDs: @MainActor () -> [UUID] = { [] }
    /// #4319: the app is quitting; an engine lent to a summary must not be loaded or restored.
    var beginTermination: @MainActor () -> Void = {}
    /// Installed physical memory on this Mac (injectable for 8 GB vs 16 GB+ tests).
    var physicalMemoryBytes: @MainActor () -> UInt64 = { ProcessInfo.processInfo.physicalMemory }
  }

  struct VisibleTranscript: Equatable {
    let text: String
    let speakerNames: [String: String]
    /// #3973 C2: the History row's transcript attempt; nil for a row written before attempts.
    var transcriptAttemptID: UUID? = nil
  }

  /// What the Summary tab shows about a summary being written or that could not be.
  enum Activity: Equatable {
    /// A local model waits for dictation or for meeting work to finish.
    case waiting
    case writing
    case failed(Problem)
  }

  struct LimitFailure: Equatable {
    enum Reason: Equatable {
      case tooLong
      case truncated
    }

    let reason: Reason
    let provider: LLMProvider
    let attempt: UUID
  }

  enum Problem: Equatable {
    case noProvider
    /// S1-mini, EG-1 through Ollama, or a model whose window is too small.
    case notForSummaries
    /// Ollama is not running or lacks the model, or Apple Intelligence is not available.
    case notReady
    case ollamaTooOld
    case modelLimit(LimitFailure)
    /// The provider failed, timed out or answered with nothing.
    case providerFailed
    /// The notes could not be read, so the summary would leave them out.
    case notesUnreadable
    /// The meeting's files could not be written; the summary stays owed.
    case storageFailed
    /// #4353 D9: OpenAI, Gemini or Claude with no model chosen. Nothing was sent.
    case cloudNoModel(LLMProvider)
    /// #4353 D9: the provider answered that this model does not exist. The provider and model
    /// are the attempt's own frozen selection, never the setting read afterwards.
    case cloudModelUnavailable(LLMProvider, String)
  }

  private(set) var activity: [UUID: Activity] = [:]
  private(set) var previews: [UUID: Preview] = [:]
  private(set) var writeProgress: [UUID: SummaryWriteProgress] = [:]
  /// #5747: inline error when an alternate-template run fails (prior summary stays active).
  private(set) var templateError: [UUID: String] = [:]
  private var activeProgressAttempt: [UUID: UUID] = [:]

  private let deps: Dependencies
  private let documents: MeetingDocumentsOwner
  private let lane: MeetingLocalModelLane
  /// Every attempt still physically running, by attempt id, until it has ended: a replaced
  /// attempt still draining stays here, so a deletion waits for it too.
  private struct Running {
    let meetingID: UUID
    let task: Task<Void, Never>
    var provider: LLMProvider?
    let isPreview: Bool
    var providerKind: MeetingSummaryFinishedTelemetry.ProviderKind
  }
  private var attempts: [UUID: Running] = [:]
  /// The meeting's current attempt; a replaced one is no longer current.
  private var currentAttempt: [UUID: UUID] = [:]
  /// Attempts (by attempt id) calling a model or saving right now: a relaunch waits for them.
  /// Not set while an attempt waits for its turn between calls (it is owed on disk).
  private var busy: Set<UUID> = []
  /// Local attempts run one after another: each waits for the one before it.
  private var localChain: Task<Void, Never>?
  /// #4287: the local call the lane admitted, with the provider and model its attempt
  /// captured. The lane admits one local call at a time, so one value suffices. `started`
  /// marks that the physical call began: from then only `callEnded` (the call's own end)
  /// clears it, so a write that gave up early cannot release protection while the call
  /// still runs; before then the write's own exit clears it.
  private struct RunningLocalCall {
    let attempt: UUID
    let provider: LLMProvider
    let model: String
    var started = false
  }
  private var runningLocalCall: RunningLocalCall?
  /// #4287: told when a running local Ollama call releases its model, so an Ollama eviction
  /// deferred for that pin is retried (`PipelineSettingsSync.retryDeferredOllamaEviction`).
  /// Set by the composition root; nil in tests that do not care.
  var onOllamaModelReleased: (@MainActor () -> Void)?
  /// #3853 (#4360): the Ollama model of each summary attempt, from `start` to the end of `run`
  /// (every exit: owed-mark failure, preparation failure, hosted, cancel, finish). Registered
  /// before a replaced attempt is cancelled, so a replacement never leaves a gap in which the
  /// model looks unneeded. `PipelineSettingsSync` keeps these models wanted.
  private var ollamaDemand: [UUID: String] = [:]
  var ollamaSummaryDemand: Set<String> { Set(ollamaDemand.values) }
  /// Meetings whose owed EG-M summary is waiting for the EG-M download to finish.
  private var waitingForModelDownload: Set<UUID> = []
  /// #3853: told when a LOCAL attempt reaches the queue for an Ollama model (the model: it may
  /// now be loaded there, so it is owed an unload) and when an attempt's demand ends (nil), so
  /// `PipelineSettingsSync` checks residency again. Set by the composition root; nil in tests
  /// that do not care.
  var onOllamaSummaryWorkChanged: (@MainActor (_ usedModel: String?) -> Void)?
  private var terminating = false

  init(dependencies: Dependencies, documents: MeetingDocumentsOwner, lane: MeetingLocalModelLane) {
    self.deps = dependencies
    self.documents = documents
    self.lane = lane
  }

  /// A summary is being written for the meeting (waiting, calling or saving).
  func isWriting(_ meetingID: UUID) -> Bool { currentAttempt[meetingID] != nil }

  /// #5652: why a note with the summary in it does not go by itself yet.
  enum NoteHold {
    /// A summary is being written, or a new one waits for the user's choice.
    case working
    /// A summary that was asked for could not be written or kept, and the page says so.
    case failed
  }

  func noteHold(_ meetingID: UUID) -> NoteHold? {
    if isWriting(meetingID) || requesting.contains(meetingID) || savingFirst.contains(meetingID) {
      return .working
    }
    switch previews[meetingID] {
    case .generating, .comparing: return .working
    case .failed, .modelLimit: return .failed
    case nil: break
    }
    if case .failed = activity[meetingID] { return .failed }
    return firstSaveRefused.contains(meetingID) ? .failed : nil
  }

  /// #5652: work on the meeting's summary has ended, with or without a new one. Without one, a
  /// note for an app that does not get the summary may still go.
  private func summaryWorkEnded(_ meetingID: UUID) {
    guard !terminating, !documents.isForgotten(meetingID) else { return }
    deps.contentReady(meetingID)
  }

  private func updateWriteProgress(
    _ meetingID: UUID, attempt: UUID, _ progress: SummaryWriteProgress
  ) {
    guard activeProgressAttempt[meetingID] == attempt else { return }
    let floor = writeProgress[meetingID]?.fraction ?? 0
    writeProgress[meetingID] = SummaryWriteProgress(
      stage: progress.stage, fraction: max(floor, progress.fraction))
  }

  private func clearWriteProgress(_ meetingID: UUID, attempt: UUID) {
    guard activeProgressAttempt[meetingID] == attempt else { return }
    activeProgressAttempt[meetingID] = nil
    writeProgress[meetingID] = nil
  }

  func writingProvider(for meetingID: UUID) -> LLMProvider? {
    guard activity[meetingID] == .writing, let attempt = currentAttempt[meetingID] else {
      return nil
    }
    return attempts[attempt]?.provider
  }

  /// #4724: the meeting's summary entered the queue for a model on this Mac and still waits
  /// for its turn (dictation or other meeting work). Set by the same execution decision that
  /// queues it, so a hosted model (Ollama included) that is only preparing never reads waiting.
  func waitsForLocalTurn(_ meetingID: UUID) -> Bool {
    guard activity[meetingID] == .waiting, let attempt = currentAttempt[meetingID] else {
      return false
    }
    return localQueued.contains(attempt)
  }
  /// #4724: attempts that entered the local queue.
  private var localQueued: Set<UUID> = []

  /// A local summary call runs (a final pass unit waits for it).
  var localSummaryCallRunning: Bool { lane.summaryCallRunning }
  /// #4287: the Ollama model a running local summary call is using, from the attempt's own
  /// captured selection (never the live setting), for `PipelineSettingsSync`'s eviction check.
  var summaryPinnedOllamaModel: String? {
    guard let call = runningLocalCall, call.provider == .ollama else { return nil }
    return call.model
  }
  /// #4287 PR 3: the provider of the summary call the lane admitted on a local engine, from the
  /// attempt's own captured selection (never the live setting), from admission until the call
  /// physically ends. A dictation polishing with the same local engine skips polish meanwhile
  /// (`SummaryEngineClash`). Hosted calls are never recorded here.
  var runningLocalSummaryProvider: LLMProvider? { runningLocalCall?.provider }

  /// An attempt is calling a model or saving: a relaunch must wait. One waiting for its turn
  /// does not hold it (it is owed on disk and resumes).
  var hasWorkInFlight: Bool { !busy.isEmpty }

  // MARK: - Starting attempts

  /// The decision when a meeting becomes ready, from the setting and the selected provider and
  /// model. No side effects: the coordinator makes it durable, then calls `startOwed`.
  func decide() -> MeetingEndedTelemetry.SummaryPlan {
    guard deps.isEnabled() else { return .off }
    let selection = deps.selection()
    // #4353 D9: no cloud model chosen schedules nothing; the Summary tab explains it from the
    // setting (`configurationProblem`), and Write summary works once a model is chosen.
    if MeetingSummaryProviders.isCloudWithNoModel(selection.provider, model: selection.model) {
      return .unsupported
    }
    switch MeetingSummary.capability(
      selection.provider, model: selection.model, ollamaModelIsRemote: nil,
      physicalMemoryBytes: deps.physicalMemoryBytes())
    {
    case .noProvider: return .noProvider
    case .notForSummaries: return .unsupported
    case .supported: return .scheduled
    }
  }

  /// Starts the attempt for a meeting whose owed mark is written.
  func startOwed(_ meetingID: UUID) {
    cancelComparingPreviewIfNeeded(meetingID)
    previews[meetingID] = nil
    start(meetingID, approvedUserEdit: nil, owedAlready: true)
  }

  /// The owed mark of a scheduled summary could not be written at ready: no attempt starts
  /// (a quit could lose it), and the failure is settled now with its one row; the Summary tab
  /// offers Write again.
  func settleUnwritableMark(_ meetingID: UUID) {
    let provider = deps.selection().provider
    let kind = Self.providerKind(provider)
    deps.emitFinished(
      MeetingSummaryFinishedTelemetry(
        outcome: kind == .none ? .noProvider : .failed,
        providerKind: kind,
        provider: provider,
        failureReason: kind == .none ? nil : .storageFailed))
    deps.log("meeting summary not started; owed mark unwritable")
    activity[meetingID] = .failed(.storageFailed)
    summaryWorkEnded(meetingID)
  }

  /// #5747: resolved template instructions for a single generation attempt.
  struct TemplateRequest: Equatable, Sendable {
    let key: String
    let name: String
    let spec: MeetingSummaryTemplateSpec?
  }

  /// "Write again": a new attempt. `replacing` is the SHA-256 of the user's own summary the
  /// user confirmed replacing; nil keeps any user-edited summary.
  /// Audit Fix 3: regenerates using the active template's CURRENT definition if non-Auto.
  private func resolveActiveTemplateRequest(_ meetingID: UUID) -> (ok: Bool, req: TemplateRequest?)
  {
    let activeKey = documents.activeSummaryTemplateKey(meetingID)
    guard activeKey != MeetingSummaryTemplateBuiltIn.auto.rawValue else { return (true, nil) }
    guard
      let resolved = MeetingSummaryTemplatesCodec.resolve(
        key: activeKey, customTemplates: deps.customTemplates())
    else {
      templateError[meetingID] = String(
        localized: "That custom template was deleted. Your previous summary is unchanged.",
        comment: "History meeting summary: deleted custom template cannot regenerate.")
      return (false, nil)
    }
    return (true, TemplateRequest(key: activeKey, name: resolved.name, spec: resolved.spec))
  }

  func writeAgain(_ meetingID: UUID, replacing approvedUserEdit: String?) {
    templateError[meetingID] = nil
    let (ok, req) = resolveActiveTemplateRequest(meetingID)
    guard ok else { return }
    start(
      meetingID, approvedUserEdit: approvedUserEdit, owedAlready: false, templateRequest: req)
  }

  /// #5747: clears any inline template-switch error banner for `meetingID`.
  func clearTemplateError(_ meetingID: UUID) {
    templateError[meetingID] = nil
  }

  private func clearSettledPreview(_ meetingID: UUID) {
    switch previews[meetingID] {
    case .failed?, .modelLimit?: previews[meetingID] = nil
    case .generating?, .comparing?, nil: break
    }
  }

  /// #5747: switches immediately if `templateKey` is already cached (and `!regenerate`),
  /// otherwise resolves the template definition once and generates it atomically without
  /// disturbing the active summary on failure or Highlights fallback.
  @discardableResult
  func selectOrGenerateTemplate(
    _ meetingID: UUID, templateKey: String, regenerate: Bool = false,
    approvedUserEdit: String? = nil
  ) async -> Bool {
    guard currentAttempt[meetingID] == nil, !requesting.contains(meetingID) else { return false }
    templateError[meetingID] = nil
    if !regenerate {
      if documents.activeSummaryTemplateKey(meetingID) == templateKey,
        documents.summary(meetingID) != nil
      {
        return true
      }
      if documents.summaryTemplateCache(meetingID)?.entries[templateKey] != nil {
        if case .comparing = previews[meetingID] { discardPreview(meetingID) }
        let switched = await documents.switchSummaryTemplate(meetingID, to: templateKey)
        if switched { clearSettledPreview(meetingID) }
        return switched
      }
    }
    guard
      let resolved = MeetingSummaryTemplatesCodec.resolve(
        key: templateKey, customTemplates: deps.customTemplates())
    else {
      templateError[meetingID] = String(
        localized: "That custom template was deleted. Your previous summary is unchanged.",
        comment: "History meeting summary: deleted custom template cannot regenerate.")
      return false
    }
    let req: TemplateRequest? =
      templateKey == MeetingSummaryTemplateBuiltIn.auto.rawValue
        && documents.summaryTemplateCache(meetingID) == nil
      ? nil
      : TemplateRequest(key: templateKey, name: resolved.name, spec: resolved.spec)
    start(
      meetingID, approvedUserEdit: approvedUserEdit, owedAlready: false, templateRequest: req)
    return true
  }

  /// #5747: true when the active summary came from a template whose current definition was
  /// edited since this version was generated.
  func isTemplateDefinitionChanged(_ meetingID: UUID) -> Bool {
    guard let inputs = documents.manifest(meetingID)?.summary?.inputs,
      let key = inputs.templateKey, let recordedFP = inputs.templateFingerprint,
      let resolved = MeetingSummaryTemplatesCodec.resolve(
        key: key, customTemplates: deps.customTemplates()),
      let currentSpec = resolved.spec
    else { return false }
    return currentSpec.fingerprintSHA256 != recordedFP
  }

  /// #5747: display name of the active summary's template (preserves deleted custom names).
  func activeTemplateName(_ meetingID: UUID) -> String {
    let activeKey = documents.activeSummaryTemplateKey(meetingID)
    if let cached = documents.summaryTemplateCache(meetingID)?.entries[activeKey] {
      return cached.templateName
    }
    if let resolved = MeetingSummaryTemplatesCodec.resolve(
      key: activeKey, customTemplates: deps.customTemplates())
    {
      return resolved.name
    }
    return MeetingSummaryTemplateBuiltIn.auto.displayName
  }

  /// At launch: finishes the summaries still owed, for these ready meetings.
  func resumeOwed(readyMeetingIDs: [UUID]) async {
    for meetingID in readyMeetingIDs {
      guard await documents.load(meetingID),
        documents.manifest(meetingID)?.summaryPending == true, currentAttempt[meetingID] == nil
      else { continue }
      startOwed(meetingID)
    }
  }

  /// Resumes any owed summaries once EG-M becomes admitted.
  func resumeAfterModelDownload() async {
    guard !terminating else { return }
    let candidates = Set(waitingForModelDownload).union(deps.readyMeetingIDs())
    waitingForModelDownload.removeAll()
    for meetingID in candidates {
      guard !terminating else { return }
      guard await documents.load(meetingID),
        documents.manifest(meetingID)?.summaryPending == true, currentAttempt[meetingID] == nil
      else { continue }
      startOwed(meetingID)
    }
  }

  /// Cancels and drains any active EG-M summary attempts before removing EG-M files from disk.
  func cancelEGMAttemptsForRemoval() async {
    while true {
      let egmRunning = attempts.values.filter { $0.provider == .egM }
      if egmRunning.isEmpty { break }
      for running in egmRunning { running.task.cancel() }
      for running in egmRunning { await running.task.value }
    }
  }

  /// The meeting is being deleted: its attempt ends, and this returns once logical attempt and
  /// document work has settled (so nothing it does later touches the meeting's files; for
  /// abandoned Apple calls on macOS 26, physical lane exclusion still waits for call exit).
  func cancelAndWait(_ meetingID: UUID) async {
    waitingForModelDownload.remove(meetingID)
    cancelComparingPreviewIfNeeded(meetingID)
    previews[meetingID] = nil
    activity[meetingID] = nil
    templateError[meetingID] = nil
    let mine = attempts.values.filter { $0.meetingID == meetingID }
    for running in mine { running.task.cancel() }
    for running in mine { await running.task.value }
    // After the drain, so a finishing attempt cannot keep this meeting's hashes (#4001)
    // or leave a failed mark or preview for a deleted meeting (#4503).
    waitingForModelDownload.remove(meetingID)
    previews[meetingID] = nil
    activity[meetingID] = nil
    fingerprints[meetingID] = nil
  }

  /// A newer transcript of the meeting is ready: every attempt over the old one is cancelled
  /// and this returns once each has settled (mark cleared, one row sent), so the new
  /// transcript's owed mark is written after them and none of them can clear it.
  func settleBeforeNewTranscript(_ meetingID: UUID) async {
    waitingForModelDownload.remove(meetingID)
    cancelComparingPreviewIfNeeded(meetingID)
    previews[meetingID] = nil
    if case .failed(.modelLimit)? = activity[meetingID] { activity[meetingID] = nil }
    let mine = attempts.values.filter { $0.meetingID == meetingID }
    for running in mine { running.task.cancel() }
    for running in mine { await running.task.value }
  }

  /// The app quits: every attempt stops and stays owed, so a relaunch finishes it and sends
  /// its one row. Active and unaccepted comparison previews (not already saving via `keepPreview`)
  /// are settled synchronously as cancelled before clearing, so quit never loses them.
  func prepareForTermination() {
    if !terminating {
      for meetingID in previews.keys { cancelComparingPreviewIfNeeded(meetingID) }
      for (attemptID, running) in attempts where running.isPreview {
        guard keepingCandidate[running.meetingID] != attemptID,
          let provider = running.provider
        else { continue }
        emitAndLogFinished(
          end: .cancelled, kind: running.providerKind, provider: provider,
          fallback: nil, failureReason: nil)
      }
    }
    terminating = true
    previews.removeAll()
    deps.beginTermination()
    for running in attempts.values { running.task.cancel() }
  }

  enum Preview {
    case generating(UUID)
    case comparing(Candidate)
    case failed
    case modelLimit(LimitFailure)
  }

  struct Candidate {
    let id: UUID
    let current: String?
    let text: String
    /// #5745: parsed AI title carried so manual first-summary saves can name untitled meetings.
    let title: String?
    /// #5769: parsed AI subheader saved alongside this summary version.
    let subtitle: String?
    let choice: HistoryPolishChoice
    fileprivate let providerKind: MeetingSummaryFinishedTelemetry.ProviderKind
    fileprivate let base: MeetingDocumentsManifest.Summary?
    fileprivate let inputs: Inputs
    fileprivate let answer: MeetingSummary.Written
    fileprivate let templateRequest: TemplateRequest?

    /// The meeting had no saved summary when this one was written, so there is nothing to
    /// compare it with: it is kept at once instead of opening the comparison (founder
    /// 2026-11-19, #4719). A saved summary the user emptied still has a base and is compared.
    var replacesNoSummary: Bool { base == nil }
  }

  /// #4719: meetings whose first summary is being kept (the page shows Saving…), and meetings
  /// whose first summary could not be kept (the page shows "The saved summary changed.").
  private(set) var savingFirst: Set<UUID> = []
  private(set) var firstSaveRefused: Set<UUID> = []

  func dismissFirstSaveRefusal(_ meetingID: UUID) {
    firstSaveRefused.remove(meetingID)
    summaryWorkEnded(meetingID)
  }

  func startPreview(_ meetingID: UUID, with choice: HistoryPolishChoice) {
    guard currentAttempt[meetingID] == nil, !requesting.contains(meetingID), !terminating,
      choice.provider != .none, choice.provider != .s1Mini
    else { return }
    templateError[meetingID] = nil
    let (ok, req) = resolveActiveTemplateRequest(meetingID)
    guard ok else { return }
    firstSaveRefused.remove(meetingID)
    start(
      meetingID, approvedUserEdit: nil, owedAlready: false, preview: choice, templateRequest: req)
  }

  func defaultPreviewChoice(in choices: [HistoryPolishChoice]) -> HistoryPolishChoice? {
    let current = deps.selection()
    return choices.first {
      $0.provider == current.provider && $0.model == current.model
    }
  }

  func discardPreview(_ meetingID: UUID) {
    cancelComparingPreviewIfNeeded(meetingID)
    if case .generating(let id) = previews[meetingID] { attempts[id]?.task.cancel() }
    if previews.removeValue(forKey: meetingID) != nil { summaryWorkEnded(meetingID) }
  }

  /// The meeting page closed. A first summary still being written keeps going and is kept when
  /// it is ready (#4719): nothing would be compared, so leaving the page must not lose it. Any
  /// other new summary is dropped, as Cancel does. A settled limit remains actionable in
  /// History when the person returns, including when the pill could not appear.
  func closePreview(_ meetingID: UUID) {
    switch previews[meetingID] {
    case .generating(let id)?:
      // A first summary: known from the attempt once it read the saved summary, else from the
      // meeting's documents when they are read. Unread documents (the page closed within the
      // read) give no answer, so the new summary is dropped as Cancel does.
      let first =
        firstAttempts[id]
        ?? (documents.loadState(meetingID) == .loaded
          && documents.manifest(meetingID)?.summary == nil)
      if first { return }
      discardPreview(meetingID)
    case .comparing(let candidate)? where candidate.replacesNoSummary:
      // A first summary being kept.
      return
    case .modelLimit?:
      return
    default:
      discardPreview(meetingID)
    }
  }

  /// #4719: preview attempt -> whether it writes the meeting's first summary, known once `write`
  /// has read the saved summary.
  private var firstAttempts: [UUID: Bool] = [:]
  /// #4722: preview attempt -> its written summary, held until the attempt has ended.
  private var pendingCandidates: [UUID: Candidate] = [:]
  /// #4443: meeting -> candidate id currently committing via `keepPreview`, so overlapping
  /// cancellation handlers do not double-emit for the same attempt.
  private var keepingCandidate: [UUID: UUID] = [:]

  private func cancelComparingPreviewIfNeeded(_ meetingID: UUID) {
    guard !terminating,
      case .comparing(let candidate) = previews[meetingID],
      keepingCandidate[meetingID] != candidate.id
    else { return }
    let recovery = candidate.answer.recoveryReason
    emitAndLogFinished(
      end: .cancelled, kind: candidate.providerKind, provider: candidate.choice.provider,
      fallback: recovery != nil ? .highlights : nil, failureReason: recovery)
  }

  func keepPreview(_ meetingID: UUID, candidateID: UUID) async -> Bool {
    guard !terminating, currentAttempt[meetingID] == nil, !requesting.contains(meetingID),
      case .comparing(let candidate) = previews[meetingID], candidate.id == candidateID
    else { return false }
    requesting.insert(meetingID)
    keepingCandidate[meetingID] = candidateID
    defer {
      keepingCandidate[meetingID] = nil
      requesting.remove(meetingID)
      summaryWorkEnded(meetingID)
    }
    let recovery = candidate.answer.recoveryReason
    let recoveryFallback: MeetingSummaryFinishedTelemetry.Fallback? =
      recovery != nil ? .highlights : nil
    let selection = (provider: candidate.choice.provider, model: candidate.choice.model)
    guard !documents.hasUnsavedNotes(meetingID), !documents.hasUnsavedSummary(meetingID),
      currentInputs(
        meetingID, selection: selection, override: candidate.choice, withSources: true,
        template: candidate.templateRequest?.spec)
        == candidate.inputs
    else {
      previews[meetingID] = nil
      emitAndLogFinished(
        end: documents.isForgotten(meetingID) ? .cancelled : .stale,
        kind: candidate.providerKind, provider: candidate.choice.provider,
        fallback: recoveryFallback, failureReason: recovery)
      return false
    }
    if let templateRequest = candidate.templateRequest {
      let matchingDoc = candidate.answer.document.flatMap {
        MeetingDocumentHash.sameBytes(
          $0.renderedMarkdownSHA256, MeetingDocumentHash.sha256(candidate.text))
          ? $0 : nil
      }
      let result = await documents.saveTemplateSummary(
        meetingID, templateKey: templateRequest.key, templateName: templateRequest.name,
        templateFingerprint: templateRequest.spec?.fingerprintSHA256, text: candidate.text,
        inputs: candidate.inputs.summaryInputs, writtenInParts: candidate.answer.inParts,
        writer: candidate.answer.writer, references: matchingDoc,
        approvedUserEdit: candidate.base?.sha256, publication: .replacing(candidate.base),
        subtitle: candidate.answer.writer == .excerpts ? nil : candidate.subtitle)
      if case .comparing(let current) = previews[meetingID], current.id == candidateID {
        previews[meetingID] = nil
      }
      switch result {
      case .saved?:
        let unchanged =
          currentInputs(
            meetingID, selection: selection, override: candidate.choice, withSources: true,
            template: templateRequest.spec) == candidate.inputs
        await assignTitleIfWanted(
          meetingID, title: candidate.title, unchanged: unchanged,
          allowed: candidate.replacesNoSummary, writer: candidate.answer.writer)
        let end: End =
          documents.isForgotten(meetingID) ? .cancelled : (unchanged ? .written : .stale)
        emitAndLogFinished(
          end: end, kind: candidate.providerKind, provider: candidate.choice.provider,
          fallback: recoveryFallback, failureReason: recovery)
        return true
      case .userEditKept?, .notesChanged?, .baseChanged?:
        emitAndLogFinished(
          end: .stale, kind: candidate.providerKind, provider: candidate.choice.provider,
          fallback: recoveryFallback, failureReason: recovery)
        return false
      case nil:
        emitAndLogFinished(
          end: documents.isForgotten(meetingID) ? .cancelled : .problem(.storageFailed),
          kind: candidate.providerKind, provider: candidate.choice.provider,
          fallback: recoveryFallback, failureReason: recovery)
        return false
      }
    }
    let saved = await documents.publishGeneratedSummary(
      meetingID, text: candidate.text, inputs: candidate.inputs.summaryInputs,
      writtenInParts: candidate.answer.inParts, writer: candidate.answer.writer,
      approvedUserEdit: candidate.base?.sha256,
      publication: .replacing(candidate.base),
      subtitle: candidate.answer.writer == .excerpts ? nil : candidate.subtitle)
    if case .comparing(let current) = previews[meetingID], current.id == candidateID {
      previews[meetingID] = nil
    }
    switch saved {
    case .saved:
      let unchanged =
        currentInputs(
          meetingID, selection: selection, override: candidate.choice, withSources: true)
        == candidate.inputs
      let end: End =
        documents.isForgotten(meetingID) ? .cancelled : (unchanged ? .written : .stale)
      emitAndLogFinished(
        end: end, kind: candidate.providerKind,
        provider: candidate.choice.provider,
        fallback: recoveryFallback, failureReason: recovery)
      await publishReferences(meetingID, answer: candidate.answer, text: candidate.text)
      let unchangedForTitle =
        currentInputs(
          meetingID, selection: selection, override: candidate.choice, withSources: true)
        == candidate.inputs
      await assignTitleIfWanted(
        meetingID, title: candidate.title, unchanged: unchangedForTitle,
        allowed: candidate.replacesNoSummary, writer: candidate.answer.writer)
      return true
    case .userEditKept, .notesChanged, .baseChanged:
      emitAndLogFinished(
        end: documents.isForgotten(meetingID) ? .cancelled : .stale,
        kind: candidate.providerKind, provider: candidate.choice.provider,
        fallback: recoveryFallback, failureReason: recovery)
      return false
    case nil:
      let cancelled = documents.isForgotten(meetingID) || Task.isCancelled || terminating
      emitAndLogFinished(
        end: cancelled ? .cancelled : .problem(.storageFailed),
        kind: candidate.providerKind, provider: candidate.choice.provider,
        fallback: recoveryFallback,
        failureReason: cancelled ? recovery : .storageFailed)
      return false
    }
  }

  private func start(
    _ meetingID: UUID, approvedUserEdit: String?, owedAlready: Bool,
    preview: HistoryPolishChoice? = nil, templateRequest: TemplateRequest? = nil
  ) {
    guard !terminating else { return }
    waitingForModelDownload.remove(meetingID)
    // #3853: the selection is read once, here, and carried to `run`, so the demand registered
    // below and the model the attempt uses are the same.
    let selection = preview.map { (provider: $0.provider, model: $0.model) } ?? deps.selection()
    let attempt = UUID()
    if selection.provider == .ollama { ollamaDemand[attempt] = selection.model }
    // A newer attempt replaces one still running (a Retry made a new transcript, or Write
    // again); the old one ends as cancelled and stays tracked until it has ended.
    if let previous = currentAttempt[meetingID] { attempts[previous]?.task.cancel() }
    activity[meetingID] = .waiting
    if preview != nil {
      cancelComparingPreviewIfNeeded(meetingID)
      previews[meetingID] = .generating(attempt)
    } else if templateRequest != nil {
      clearSettledPreview(meetingID)
    } else if case .modelLimit? = previews[meetingID] {
      previews[meetingID] = nil
    }
    let task = Task { [weak self] () -> Void in
      guard let self else { return }
      await self.run(
        meetingID, attempt: attempt, selection: selection, approvedUserEdit: approvedUserEdit,
        owedAlready: owedAlready, preview: preview, templateRequest: templateRequest)
    }
    attempts[attempt] = Running(
      meetingID: meetingID, task: task, provider: selection.provider,
      isPreview: preview != nil, providerKind: Self.providerKind(selection.provider))
    currentAttempt[meetingID] = attempt
  }

  // MARK: - One attempt

  fileprivate struct Inputs: Equatable {
    let transcript: VisibleTranscript
    let notes: String
    /// #4286: the rendered facts block ("" when none), frozen for the attempt: the exact text
    /// the summary is told and `summaryInputs.contextSHA256` records.
    let factsBlock: String
    let summaryInputs: SummaryInputs
    /// #3147 PR4A (D5): the tagged sources on a qualified route whose sources match the
    /// transcript; nil writes the plain summary exactly as before.
    let sources: MeetingSummaryReferenceSources?
  }

  private enum End: Equatable {
    case written
    case preview
    case stale
    case cancelled
    /// #4148: known inputs had no visible transcript text; no model call was made.
    case nothingToSummarize
    /// #4443: owed summary kept pending while EG-M finishes downloading/verifying.
    case waitingForModelDownload
    case problem(Problem)
  }

  /// How an attempt ended, and whether no owed mark is left to clear (the save cleared it, or
  /// none was written).
  private struct Ending {
    let end: End
    var savedMark = false
    var failureReason: MeetingSummaryFinishedTelemetry.FailureReason?
    var fallback: MeetingSummaryFinishedTelemetry.Fallback? = nil
  }

  private func run(
    _ meetingID: UUID, attempt: UUID, selection: (provider: LLMProvider, model: String),
    approvedUserEdit: String?, owedAlready: Bool, preview: HistoryPolishChoice?,
    templateRequest: TemplateRequest? = nil
  ) async {
    // Where the model runs is known from the selection before anything can fail, so every row
    // pairs `none` with `noProvider` only (R57). No provider ends the attempt at once. The
    // selection was read once in `start` (#3853).
    attempts[attempt]?.provider = selection.provider
    // #4353 D6: captured with the selection, before the first suspension, and carried to
    // `prepare`; planning and every request of this attempt use it.
    let cloudModelList = deps.cloudModelList()
    var kind = Self.providerKind(selection.provider)
    let ending: Ending
    if selection.provider == .none {
      ending = Ending(end: .problem(.noProvider))
    } else {
      ending = await attemptOnce(
        meetingID, attempt: attempt, selection: selection, cloudModelList: cloudModelList,
        approvedUserEdit: approvedUserEdit, owedAlready: owedAlready, preview: preview,
        templateRequest: templateRequest, kind: &kind)
    }
    defer {
      busy.remove(attempt)
      attempts[attempt] = nil
      firstAttempts[attempt] = nil
      pendingCandidates[attempt] = nil
      localQueued.remove(attempt)
      // #3853: this attempt no longer needs its Ollama model; residency is checked again.
      if ollamaDemand.removeValue(forKey: attempt) != nil { onOllamaSummaryWorkChanged?(nil) }
    }
    if preview != nil {
      let written = pendingCandidates.removeValue(forKey: attempt)
      let current = currentAttempt[meetingID] == attempt
      if current {
        currentAttempt[meetingID] = nil
        activity[meetingID] = nil
      }
      if current, case .generating(let id) = previews[meetingID], id == attempt {
        if let written, ending.end == .preview, !Task.isCancelled, !terminating {
          // The checks `write` made, again: the meeting may have changed during cleanup. A
          // changed meeting ends as a stale write does.
          let selection = (provider: written.choice.provider, model: written.choice.model)
          let unchanged =
            documents.manifest(meetingID)?.summary == written.base
            && !documents.hasUnsavedSummary(meetingID)
            && currentInputs(
              meetingID, selection: selection, override: written.choice, withSources: true,
              template: written.templateRequest?.spec)
              == written.inputs
          previews[meetingID] = unchanged ? .comparing(written) : .failed
          if !unchanged {
            let recovery = written.answer.recoveryReason
            let fallback: MeetingSummaryFinishedTelemetry.Fallback? =
              recovery != nil ? .highlights : nil
            if !documents.isForgotten(meetingID) {
              emitAndLogFinished(
                end: .stale, kind: kind, provider: selection.provider,
                fallback: fallback, failureReason: recovery)
            } else {
              emitAndLogFinished(
                end: .cancelled, kind: kind, provider: selection.provider,
                fallback: nil, failureReason: nil)
            }
          }
        } else if case .problem(.modelLimit(let failure)) = ending.end,
          !Task.isCancelled, !terminating, !documents.isForgotten(meetingID)
        {
          previews[meetingID] = .modelLimit(failure)
          presentLimit(failure, meetingID: meetingID)
          emitAndLogFinished(
            end: ending.end, kind: kind, provider: selection.provider,
            fallback: ending.fallback, failureReason: ending.failureReason)
        } else {
          let cancelled = Task.isCancelled || documents.isForgotten(meetingID)
          previews[meetingID] = cancelled || terminating ? nil : .failed
          if !terminating {
            emitAndLogFinished(
              end: cancelled ? .cancelled : ending.end, kind: kind, provider: selection.provider,
              fallback: cancelled ? nil : ending.fallback,
              failureReason: cancelled ? nil : ending.failureReason)
          }
        }
      } else if !terminating {
        emitAndLogFinished(
          end: .cancelled, kind: kind, provider: selection.provider,
          fallback: nil, failureReason: nil)
      }
      if current, case .comparing(let candidate)? = previews[meetingID], candidate.id == attempt,
        candidate.replacesNoSummary, !terminating
      {
        // #4719: a first summary has nothing to compare with, so it is kept now, after the
        // attempt has ended, with Keep new's checks.
        savingFirst.insert(meetingID)
        let kept = await keepPreview(meetingID, candidateID: attempt)
        savingFirst.remove(meetingID)
        if !kept, !terminating { firstSaveRefused.insert(meetingID) }
      } else if current, previews[meetingID] == nil {
        // Cancelled: this attempt held the note until now.
        summaryWorkEnded(meetingID)
      }
      return
    }
    // A quit leaves the attempt owed and unsettled: the relaunch finishes it.
    let quit = terminating && ending.end == .cancelled
    var settled = !quit
    // A replaced attempt (or an alternate-template run) leaves the mark alone.
    if settled, !ending.savedMark, templateRequest == nil, currentAttempt[meetingID] == attempt,
      !documents.isForgotten(meetingID)
    {
      // The mark goes with the attempt; if it cannot, the attempt stays owed and unsettled, so
      // a later run settles it and sends its one row (never two).
      settled = await documents.setSummaryPending(
        meetingID, false, missed: ending.end != .nothingToSummarize)
      // Replaced during that wait: the newer attempt owns the mark now and settles it, so this
      // attempt is settled whatever its own clear did.
      if !settled, currentAttempt[meetingID] != attempt { settled = true }
    }
    // Read after that wait: a newer attempt may have replaced this one meanwhile.
    // Audit Fix 3: on a failed alternate-template attempt, keep the previous summary active
    // and surface templateError instead of sticking activity in .failed.
    let isTemplateFailure =
      templateRequest != nil
      && {
        if case .problem = ending.end { return true }
        return ending.end == .stale
      }()
    if isTemplateFailure, currentAttempt[meetingID] == attempt, !documents.isForgotten(meetingID) {
      if templateError[meetingID] == nil {
        templateError[meetingID] = String(
          localized:
            "Couldn't write this summary with the selected template. Your previous summary is unchanged.",
          comment: "History meeting summary: alternate template run failed.")
      }
      currentAttempt[meetingID] = nil
      activity[meetingID] = nil
      if settled {
        emitAndLogFinished(
          end: ending.end, kind: kind, provider: selection.provider,
          fallback: ending.fallback, failureReason: ending.failureReason)
      }
      summaryWorkEnded(meetingID)
      return
    }
    finish(
      meetingID, end: settled ? ending.end : .problem(.storageFailed),
      kind: kind, provider: selection.provider,
      fallback: settled ? ending.fallback : nil,
      failureReason: settled ? ending.failureReason : nil, settled: settled,
      current: currentAttempt[meetingID] == attempt)
  }

  private func attemptOnce(
    _ meetingID: UUID, attempt: UUID, selection: (provider: LLMProvider, model: String),
    cloudModelList: CloudModelList?, approvedUserEdit: String?, owedAlready: Bool,
    preview: HistoryPolishChoice?, templateRequest: TemplateRequest? = nil,
    kind: inout MeetingSummaryFinishedTelemetry.ProviderKind
  ) async -> Ending {
    if !owedAlready, preview == nil, templateRequest == nil {
      // No mark was written, so there is none to clear: the attempt settles at once.
      guard await documents.setSummaryPending(meetingID, true) else {
        return Ending(
          end: documents.isForgotten(meetingID) || Task.isCancelled
            ? .cancelled : .problem(.storageFailed),
          savedMark: true)
      }
    }
    let prepared: MeetingSummaryProviders.Prepared
    let preparation = await deps.prepare(selection.provider, selection.model, cloudModelList)
    // #4319: a successful preparation is unpacked before anything else, so its `finish` runs
    // exactly once on every path from here, a cancel included.
    switch preparation {
    case .success(let ready): prepared = ready
    case .failure(let unavailable):
      // A quit or deletion during preparation is a cancel, whatever the provider answered.
      if Task.isCancelled { return Ending(end: .cancelled) }
      switch unavailable {
      case .noProvider: return Ending(end: .problem(.noProvider))
      case .notForSummaries: return Ending(end: .problem(.notForSummaries))
      case .notReady:
        if preview == nil, templateRequest == nil, selection.provider == .egM,
          deps.isEGMWaitingForDownload()
        {
          return Ending(end: .waitingForModelDownload, savedMark: true)
        }
        return Ending(end: .problem(.notReady))
      case .ollamaTooOld: return Ending(end: .problem(.ollamaTooOld))
      case .noModelChosen: return Ending(end: .problem(.cloudNoModel(selection.provider)))
      }
    }
    if Task.isCancelled {
      await prepared.finish()
      return Ending(end: .cancelled)
    }
    kind = prepared.execution == .local ? .local : .hosted
    attempts[attempt]?.providerKind = kind

    guard prepared.execution == .local else {
      let ending = await write(
        meetingID, attempt: attempt, selection: selection, prepared: prepared,
        approvedUserEdit: approvedUserEdit, preview: preview, templateRequest: templateRequest)
      await prepared.finish()
      return ending
    }
    lane.summaryQueued()
    localQueued.insert(attempt)
    // #3853: from here this Mac's Ollama may load the model; it is owed an unload once nothing
    // needs it.
    if selection.provider == .ollama { onOllamaSummaryWorkChanged?(selection.model) }
    defer { lane.summaryFinished() }
    // This attempt's whole write runs after the previous local attempt's whole write. A
    // cancelled attempt stops waiting at once (a final pass may be waiting for it to settle,
    // whole-diff review r2 F1), but the chain link it leaves still waits for the previous
    // attempt too, so the next attempt is never ordered behind anything but the real owner.
    let previous = localChain
    // #4319: the attempt's cleanup (`prepared.finish`, which gives a borrowed engine back) runs
    // inside the body, so the chain link, and with it the next local attempt, waits for it.
    let body = Task { @MainActor [weak self] () -> Ending in
      if let previous, !(await Self.waitUnlessCancelled(previous)) {
        await prepared.finish()
        return Ending(end: .cancelled)
      }
      guard let self else {
        await prepared.finish()
        return Ending(end: .cancelled)
      }
      let ending = await self.write(
        meetingID, attempt: attempt, selection: selection, prepared: prepared,
        approvedUserEdit: approvedUserEdit, preview: preview, templateRequest: templateRequest)
      await prepared.finish()
      return ending
    }
    localChain = Task {
      await previous?.value
      _ = await body.value
    }
    return await withTaskCancellationHandler {
      await body.value
    } onCancel: {
      body.cancel()
    }
  }

  /// True once `task` has finished; false as soon as the waiting task is cancelled.
  static func waitUnlessCancelled(_ task: Task<Void, Never>) async -> Bool {
    let shot = OneShot()
    Task {
      await task.value
      shot.resolve(true)
    }
    return await withTaskCancellationHandler {
      await shot.wait()
    } onCancel: {
      shot.resolve(false)
    }
  }

  /// One answer, from whichever side gives it first; safe from any thread.
  final class OneShot: Sendable {
    private let state = OSAllocatedUnfairLock<
      (waiter: CheckedContinuation<Bool, Never>?, value: Bool?)
    >(
      initialState: (nil, nil))

    func wait() async -> Bool {
      await withCheckedContinuation { continuation in
        let ready = state.withLock { state -> Bool? in
          if let value = state.value { return value }
          state.waiter = continuation
          return nil
        }
        if let ready { continuation.resume(returning: ready) }
      }
    }

    func resolve(_ value: Bool) {
      let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
        guard state.value == nil else { return nil }
        state.value = value
        defer { state.waiter = nil }
        return state.waiter
      }
      waiter?.resume(returning: value)
    }
  }

  private func write(
    _ meetingID: UUID, attempt: UUID, selection: (provider: LLMProvider, model: String),
    prepared: MeetingSummaryProviders.Prepared, approvedUserEdit: String?,
    preview: HistoryPolishChoice?, templateRequest: TemplateRequest? = nil
  ) async -> Ending {
    if Task.isCancelled { return Ending(end: .cancelled) }
    // Notes are saved first, so the summary names the revision it read.
    let notes = await documents.ensureNotesDurable(meetingID)
    // A deletion meanwhile makes the notes unknown; that is a cancel, not a failure.
    if Task.isCancelled { return Ending(end: .cancelled) }
    switch notes {
    case .failed, .unknown: return Ending(end: .problem(.notesUnreadable))
    case .none, .saved: break
    }
    if preview != nil {
      guard await documents.flushSummary(meetingID) else {
        return Ending(end: .problem(.storageFailed))
      }
      if Task.isCancelled { return Ending(end: .cancelled) }
    }
    let hadNoSavedSummary = documents.manifest(meetingID)?.summary == nil
    let baseSummary = preview == nil ? nil : documents.manifest(meetingID)?.summary
    if preview != nil { firstAttempts[attempt] = baseSummary == nil }
    let currentSummary = preview == nil ? nil : documents.summary(meetingID)
    // Nil inputs are a cancel (gone, not ready) unless the meeting is known and wordless (#4148).
    guard
      let inputs = currentInputs(
        meetingID, selection: selection,
        // The attempt's own captured revision when its preparation carries one (EG-1); a
        // provider whose preparation carries none is read as before.
        attemptRevision: prepared.artifactRevision.map { Optional($0) },
        override: preview, withSources: true, template: templateRequest?.spec)
    else {
      return Ending(end: deps.hasNoWords(meetingID) ? .nothingToSummarize : .cancelled)
    }

    let local = prepared.execution == .local
    let admit: MeetingSummary.Admit
    let complete: MeetingSummary.Complete
    if local {
      admit = { @MainActor [weak self, borrow = prepared.borrow] in
        try await self?.admitLocalCall(
          meetingID, attempt: attempt, selection: selection, borrow: borrow)
      }
    } else {
      admit = { @MainActor [weak self] in
        try Task.checkCancellation()
        self?.busy.insert(attempt)
        self?.activity[meetingID] = .writing
      }
    }
    // Each call holds the lane (local) and the busy mark until it has physically ended, however
    // it ends; the waits between calls hold neither.
    let call = prepared.complete
    complete = { [weak self] instructions, prompt in
      if local {
        guard await self?.claimLocalCallStart(attempt) == true else { throw CancellationError() }
      }
      do {
        let answer = try await call(instructions, prompt)
        await self?.callEnded(attempt, local: local)
        return answer
      } catch {
        await self?.callEnded(attempt, local: local)
        throw error
      }
    }

    // R11: an AI title only when "Write a summary when a meeting ends" is on, here and again
    // after the save; a Write again with it off writes the summary alone (#4012). Manual
    // first-summary previews (`keepPreview` with `replacesNoSummary`) name untitled meetings
    // even when auto-summary is off (#5745).
    let titleWanted = preview == nil && templateRequest == nil && deps.isEnabled()
    // #3147 PR4A (D5): on a qualified route the model reads tagged turns and note blocks; the
    // notes are tagged only when their blocks are known, so no notes are lost.
    let references = inputs.sources.map {
      MeetingSummary.ReferenceRequest(sources: $0, inputs: inputs.summaryInputs)
    }
    let transcriptText = inputs.sources?.taggedTranscript ?? inputs.transcript.text
    let notesText =
      inputs.sources.flatMap { $0.notes.isEmpty ? nil : $0.taggedNotes } ?? inputs.notes
    let answer: MeetingSummary.Written
    activeProgressAttempt[meetingID] = attempt
    writeProgress[meetingID] = nil
    defer { clearWriteProgress(meetingID, attempt: attempt) }
    let emitProgress: @Sendable (SummaryWriteProgress) -> Void = { [weak self] progress in
      Task { @MainActor [weak self] in
        self?.updateWriteProgress(meetingID, attempt: attempt, progress)
      }
    }
    prepared.registerProgress?(emitProgress)
    var window = prepared.window
    window.onProgress = emitProgress
    if let spec = templateRequest?.spec {
      window = MeetingSummary.Window(
        contextTokens: window.contextTokens,
        outputReserveTokens: window.outputReserveTokens,
        listTarget: window.listTarget,
        endReminder: window.endReminder,
        recovery: .none,
        abandonsTimedOutCall: window.abandonsTimedOutCall,
        usesEGMRecipe: window.usesEGMRecipe,
        customVocabularyHint: window.customVocabularyHint,
        template: spec,
        onProgress: emitProgress)
    }
    do {
      let callTimeout =
        local
        ? (selection.provider == .egM
          ? max(deps.localCallTimeoutSeconds, EGMSummaryEngine.callTimeoutSeconds)
          : deps.localCallTimeoutSeconds)
        : deps.hostedCallTimeoutSeconds
      answer = try await deps.write(
        transcriptText, notesText, inputs.factsBlock, window,
        callTimeout, references, admit,
        complete)
    } catch let failure as MeetingSummary.Failure {
      if local {
        releaseUnstartedLocalCall(attempt)
      }
      switch failure {
      case .cancelled: return Ending(end: .cancelled)
      case .tooLong, .truncated:
        return Ending(
          end: .problem(
            .modelLimit(
              LimitFailure(
                reason: failure == .tooLong ? .tooLong : .truncated,
                provider: selection.provider, attempt: attempt))))
      case .windowTooSmall: return Ending(end: .problem(.notForSummaries))
      case .providerFailed:
        return Ending(end: .problem(.providerFailed), failureReason: .providerFailed)
      case .empty:
        return Ending(end: .problem(.providerFailed), failureReason: .empty)
      case .timedOut:
        return Ending(end: .problem(.providerFailed), failureReason: .timedOut)
      case .rejected(let reason):
        // #4353 D9: a cloud model problem only when the shared reading says this attempt's
        // captured model cannot be used; anything else keeps its existing explanation.
        return Ending(end: .problem(Self.rejectedProblem(reason, selection)))
      }
    } catch {
      if local {
        releaseUnstartedLocalCall(attempt)
      }
      return Ending(
        end: Task.isCancelled ? .cancelled : .problem(.providerFailed),
        failureReason: Task.isCancelled ? nil : .providerFailed)
    }
    if local {
      releaseUnstartedLocalCall(attempt)
    }
    if Task.isCancelled { return Ending(end: .cancelled) }
    // #5747: reject fallback Highlights (.excerpts) as a failed alternate-template attempt.
    if templateRequest?.spec != nil, answer.writer == .excerpts {
      templateError[meetingID] = String(
        localized:
          "Couldn't write this summary with the selected template. Your previous summary is unchanged.",
        comment: "History meeting summary: alternate template run failed.")
      return Ending(
        end: .problem(.providerFailed), failureReason: answer.recoveryReason ?? .providerFailed)
    }
    // Leading Title:/Subtitle: lines are never part of the saved summary, usable or not (R6, #5769).
    let header = MeetingSummary.splitHeader(answer.text)
    let title = header.title
    let subtitle = answer.writer == .excerpts ? nil : header.subtitle
    let text = header.summary
    // An answer that was only Title:/Subtitle: is no summary: the one saved before stays (review r4 F5).
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return Ending(end: .problem(.providerFailed), failureReason: .empty)
    }

    let recovery = answer.recoveryReason
    let recoveryFallback: MeetingSummaryFinishedTelemetry.Fallback? =
      recovery != nil ? .highlights : nil
    // The meeting changed while the summary was written (a rename, new notes, a Retry, a model
    // change): the answer describes something else and is not saved.
    let latestSelection = preview == nil ? deps.selection() : selection
    guard
      currentInputs(
        meetingID, selection: latestSelection, override: preview, withSources: true,
        template: templateRequest?.spec) == inputs
    else {
      return Ending(end: .stale, failureReason: recovery, fallback: recoveryFallback)
    }
    if let preview {
      guard case .generating(let id) = previews[meetingID], id == attempt,
        documents.manifest(meetingID)?.summary == baseSummary,
        !documents.hasUnsavedSummary(meetingID)
      else { return Ending(end: .stale, failureReason: recovery, fallback: recoveryFallback) }
      // #4722: shown by `run` once the attempt has ended, so Keep new is never refused as
      // still writing while the model cleans up.
      pendingCandidates[attempt] = Candidate(
        id: attempt, current: currentSummary, text: text, title: title, subtitle: subtitle,
        choice: preview,
        providerKind: local ? .local : .hosted, base: baseSummary, inputs: inputs, answer: answer,
        templateRequest: templateRequest)
      return Ending(end: .preview)
    }
    // Every answer of the checked save also ends the owed mark. The save holds a relaunch.
    busy.insert(attempt)
    defer { busy.remove(attempt) }
    if let templateRequest {
      let matchingDoc = answer.document.flatMap {
        MeetingDocumentHash.sameBytes($0.renderedMarkdownSHA256, MeetingDocumentHash.sha256(text))
          ? $0 : nil
      }
      switch await documents.saveTemplateSummary(
        meetingID, templateKey: templateRequest.key, templateName: templateRequest.name,
        templateFingerprint: templateRequest.spec?.fingerprintSHA256,
        text: text, inputs: inputs.summaryInputs, writtenInParts: answer.inParts,
        writer: answer.writer, references: matchingDoc, approvedUserEdit: approvedUserEdit,
        subtitle: subtitle)
      {
      case .saved?:
        templateError[meetingID] = nil
        let unchanged =
          currentInputs(
            meetingID, selection: deps.selection(), withSources: true,
            template: templateRequest.spec) == inputs
        await assignTitleIfWanted(
          meetingID, title: title, unchanged: unchanged, allowed: hadNoSavedSummary,
          writer: answer.writer)
        return Ending(
          end: unchanged ? .written : .stale, savedMark: true,
          failureReason: recovery, fallback: recoveryFallback)
      case .userEditKept?, .notesChanged?, .baseChanged?:
        return Ending(
          end: .stale, savedMark: true, failureReason: recovery, fallback: recoveryFallback)
      case nil:
        templateError[meetingID] = String(
          localized: "Couldn't save this template summary. Your previous summary is unchanged.",
          comment: "History meeting summary: saving template cache failed.")
        return Ending(end: .problem(.storageFailed), savedMark: true)
      }
    }
    switch await documents.publishGeneratedSummary(
      meetingID, text: text, inputs: inputs.summaryInputs, writtenInParts: answer.inParts,
      writer: answer.writer, approvedUserEdit: approvedUserEdit, subtitle: subtitle)
    {
    case .saved:
      await publishReferences(meetingID, answer: answer, text: text)
      // Checked once more after the save: a change during the write makes the saved summary
      // show as out of date (its recorded inputs differ), and the attempt counts as stale.
      let unchanged =
        currentInputs(meetingID, selection: deps.selection(), withSources: true) == inputs
      await assignTitleIfWanted(
        meetingID, title: title, unchanged: unchanged, allowed: titleWanted && deps.isEnabled(),
        writer: answer.writer)
      return Ending(
        end: unchanged ? .written : .stale, savedMark: true,
        failureReason: recovery, fallback: recoveryFallback)
    case .userEditKept, .notesChanged, .baseChanged:
      return Ending(
        end: .stale, savedMark: true, failureReason: recovery, fallback: recoveryFallback)
    case nil:
      let forgottenOrCancelled = documents.isForgotten(meetingID) || Task.isCancelled
      return Ending(
        end: forgottenOrCancelled ? .cancelled : .problem(.storageFailed),
        fallback: forgottenOrCancelled ? nil : recoveryFallback)
    }
  }

  /// Single owner for AI title assignment checks across scheduled, Write again, template, and
  /// manual preview save paths (#5745).
  private func assignTitleIfWanted(
    _ meetingID: UUID, title: String?, unchanged: Bool, allowed: Bool,
    writer: MeetingDocumentsManifest.Writer
  ) async {
    guard unchanged, allowed, writer != .excerpts, let title, !Task.isCancelled else { return }
    await deps.assignTitle(meetingID, title)
  }

  /// Publish links only for the exact accepted text. A failed save costs only the links.
  private func publishReferences(_ meetingID: UUID, answer: MeetingSummary.Written, text: String)
    async
  {
    let textSHA = MeetingDocumentHash.sha256(text)
    let document = answer.document.flatMap {
      MeetingDocumentHash.sameBytes($0.renderedMarkdownSHA256, textSHA) ? $0 : nil
    }
    if document == nil {
      guard let current = documents.summary(meetingID),
        MeetingDocumentHash.sameBytes(MeetingDocumentHash.sha256(current), textSHA)
      else { return }
    }
    if !(await deps.saveReferences(meetingID, document)) {
      deps.log("meeting summary references not saved")
    }
  }

  /// A call has physically ended: only the matching owner releases the local lane and identity.
  private func callEnded(_ attempt: UUID, local: Bool) {
    if local, let call = runningLocalCall, call.attempt == attempt {
      lane.endSummaryCall()
      runningLocalCall = nil
      if call.provider == .ollama { onOllamaModelReleased?() }
    }
    busy.remove(attempt)
  }

  /// Claims physical execution for `attempt`. A late worker arriving after cancellation, deadline
  /// loss, or early release fails this claim atomically and must skip invoking the provider (#5027).
  private func claimLocalCallStart(_ attempt: UUID) -> Bool {
    guard !Task.isCancelled, !CancellableDeadlineScope.isAborted,
      let call = runningLocalCall, call.attempt == attempt
    else {
      return false
    }
    runningLocalCall?.started = true
    return true
  }

  /// A write that ends (or gives up) after admission but before its call began never reaches
  /// `callEnded`, so it releases both the lane and the identity here. A started call keeps them
  /// until its own physical exit (`callEnded`).
  private func releaseUnstartedLocalCall(_ attempt: UUID) {
    if let call = runningLocalCall, call.attempt == attempt, !call.started {
      lane.endSummaryCall()
      runningLocalCall = nil
    }
  }

  /// Waits until a local call may start, then takes the lane in the same main-actor step.
  private func admitLocalCall(
    _ meetingID: UUID, attempt: UUID, selection: (provider: LLMProvider, model: String),
    borrow: (@Sendable () async throws -> MeetingSummaryProviders.BorrowOutcome)? = nil
  ) async throws {
    activity[meetingID] = .waiting
    while true {
      let provider = selection.provider
      await MeetingWorkAdmission.waitUntil(
        { [deps, lane] in deps.isLocalTurn(provider) && !lane.summaryCallRunning },
        wakes: deps.wakes)
      try Task.checkCancellation()
      if deps.isLocalTurn(provider), !lane.summaryCallRunning {
        lane.beginSummaryCall()
        // #4287: the attempt's own captured selection; only local calls are admitted here.
        runningLocalCall = RunningLocalCall(
          attempt: attempt, provider: selection.provider, model: selection.model)
        busy.insert(attempt)
        activity[meetingID] = .writing
        // #4319: EG-1 takes the shared server here. A file import holding it wins: the lane
        // and the busy mark go back and the attempt waits for its next turn (the import's pin
        // keeps the turn closed until the import lets go, so this does not spin).
        guard let borrow, try await borrow() == .retryLater else { return }
        lane.endSummaryCall()
        runningLocalCall = nil
        busy.remove(attempt)
        activity[meetingID] = .waiting
        continue
      }
    }
  }

  /// `attemptRevision`: given by a running attempt, the artifact revision it was PREPARED with
  /// (#4473), so what it saves names the model that wrote it even when Settings changed while
  /// it waited. Not given: the revision a new attempt would use now, for "is this out of date".
  /// `withSources` (#3147 PR4A): read the reference sources too (an attempt, and its checks
  /// before and after the save). Off for "is this out of date", which a view asks often and
  /// which the recorded summary inputs alone decide.
  private func currentInputs(
    _ meetingID: UUID, selection: (provider: LLMProvider, model: String),
    attemptRevision: String?? = nil, override: HistoryPolishChoice? = nil,
    withSources: Bool = false, template: MeetingSummaryTemplateSpec? = nil
  ) -> Inputs? {
    guard let transcript = deps.visibleTranscript(meetingID) else {
      fingerprints[meetingID] = nil
      return nil
    }
    let notes = documents.notes(meetingID)
    let hashes = fingerprint(meetingID, transcript)
    // #4286: the facts block exactly as the summary is told it, so a changed fact makes the
    // summary out of date.
    let factsBlock = deps.promptFacts(meetingID).map { MeetingSummary.factsBlock($0) } ?? ""
    let factsHash = factsBlock.isEmpty ? nil : MeetingDocumentHash.sha256(factsBlock)
    // #3147 PR4A (D5): the route alone decides the prompt version, so "out of date" never
    // depends on the sources. The sources are used only when they make exactly the transcript
    // this summary is hashed from; otherwise the plain prompt runs and no document is made.
    let referencing = deps.writesReferences(selection.provider, selection.model)
    let sources =
      referencing && withSources
      ? deps.referenceSources(meetingID).flatMap {
        MeetingDocumentHash.sameBytes($0.plainTranscript, transcript.text) ? $0 : nil
      } : nil
    let revision = deps.artifactRevision(selection.provider)
    return Inputs(
      transcript: transcript, notes: notes, factsBlock: factsBlock,
      summaryInputs: SummaryInputs(
        transcriptSHA256: hashes.textSHA,
        notesRevision: documents.manifest(meetingID)?.notes?.revision ?? 0,
        speakerNamesSHA256: hashes.namesSHA,
        promptVersion: referencing
          ? MeetingSummaryReferences.promptVersion : MeetingSummary.promptVersion,
        providerID: selection.provider.rawValue,
        configurationSHA256: MeetingSummary.configurationFingerprint(
          provider: selection.provider, model: selection.model,
          artifactRevision: attemptRevision ?? revision, template: template),
        transcriptAttemptID: transcript.transcriptAttemptID, contextSHA256: factsHash,
        modelOverride: override.map { .init(model: $0.model, egOneSize: $0.egOneSize?.rawValue) },
        templateKey: template?.key,
        templateFingerprint: template?.fingerprintSHA256),
      sources: sources)
  }

  /// #4148: true when the meeting is ready and has no visible transcript text, so the Summary
  /// tab says there is nothing to summarize instead of offering Write summary.
  func hasNothingToSummarize(_ meetingID: UUID) -> Bool {
    deps.hasNoWords(meetingID)
  }

  /// The meeting's summary was written from inputs that differ from the meeting now (a rename,
  /// new notes, a Retry, another model or prompt): it is shown as out of date, never as current
  /// (R60). False when there is no summary or it records no inputs (the user wrote it).
  /// Typed notes not yet saved count as changed notes, and a meeting whose current facts cannot
  /// be read counts as changed, never as current.
  func isOutOfDate(_ meetingID: UUID) -> Bool {
    guard let recorded = documents.manifest(meetingID)?.summary?.inputs else { return false }
    var selection = deps.selection()
    var choice: HistoryPolishChoice?
    if let manual = recorded.modelOverride {
      guard let provider = LLMProvider(rawValue: recorded.providerID) else { return true }
      selection = (provider, manual.model)
      choice = HistoryPolishChoice(
        provider: provider, model: manual.model, egOneSize: manual.egOneSize.flatMap(EGOneSize.init)
      )
    }
    var activeTemplateSpec: MeetingSummaryTemplateSpec? = nil
    if let key = recorded.templateKey {
      guard
        let resolved = MeetingSummaryTemplatesCodec.resolve(
          key: key, customTemplates: deps.customTemplates())
      else {
        guard let current = currentInputs(meetingID, selection: selection, override: choice) else {
          return true
        }
        return recorded.transcriptSHA256 != current.summaryInputs.transcriptSHA256
          || recorded.notesRevision != current.summaryInputs.notesRevision
          || recorded.speakerNamesSHA256 != current.summaryInputs.speakerNamesSHA256
          || recorded.transcriptAttemptID != current.summaryInputs.transcriptAttemptID
          || recorded.contextSHA256 != current.summaryInputs.contextSHA256
          || documents.hasUnsavedNotes(meetingID)
      }
      activeTemplateSpec = resolved.spec
    }
    guard
      let current = currentInputs(
        meetingID, selection: selection, override: choice, template: activeTemplateSpec)
    else { return true }
    return recorded != current.summaryInputs || documents.hasUnsavedNotes(meetingID)
  }

  /// #4611: what changed since the summary was written, for the notice's wording. One cause
  /// only when exactly one kind of input differs; anything else (several, or the current
  /// meeting cannot be read) is `.several`.
  enum StaleCause: Equatable, Sendable {
    case notes
    case transcript
    case speakerNames
    case meetingDetails
    case summarySetup
    case several
  }

  /// #4611: the out-of-date notice to draw, or nil when the summary is current or the person
  /// dismissed the notice for the meeting as it is now. `current` is what Dismiss records.
  struct StaleNotice: Equatable {
    let cause: StaleCause
    let current: SummaryInputs?
  }

  func staleNotice(_ meetingID: UUID) -> StaleNotice? {
    guard isOutOfDate(meetingID), let manifest = documents.manifest(meetingID),
      let recorded = manifest.summary?.inputs
    else { return nil }
    var selection = deps.selection()
    var choice: HistoryPolishChoice?
    if let manual = recorded.modelOverride,
      let provider = LLMProvider(rawValue: recorded.providerID)
    {
      selection = (provider, manual.model)
      choice = HistoryPolishChoice(
        provider: provider, model: manual.model, egOneSize: manual.egOneSize.flatMap(EGOneSize.init)
      )
    }
    let isDeletedCustom =
      recorded.templateKey.map {
        MeetingSummaryTemplatesCodec.resolve(key: $0, customTemplates: deps.customTemplates())
          == nil
      } ?? false
    let activeTemplateSpec = recorded.templateKey.flatMap {
      MeetingSummaryTemplatesCodec.resolve(key: $0, customTemplates: deps.customTemplates())?.spec
    }
    var current = currentInputs(
      meetingID, selection: selection, override: choice, template: activeTemplateSpec)?
      .summaryInputs
    if isDeletedCustom, var adjusted = current {
      adjusted.configurationSHA256 = recorded.configurationSHA256
      adjusted.templateKey = recorded.templateKey
      adjusted.templateFingerprint = recorded.templateFingerprint
      current = adjusted
    }
    let unsaved = documents.hasUnsavedNotes(meetingID)
    guard
      Self.noticeShows(
        current: current, dismissed: manifest.summaryNoticeDismissed, unsavedNotes: unsaved)
    else { return nil }
    return StaleNotice(
      cause: Self.staleCause(recorded: recorded, current: current, unsavedNotes: unsaved),
      current: current)
  }

  /// Hidden only while the meeting still matches the state the notice was dismissed at; typed
  /// notes not yet saved are a newer change.
  nonisolated static func noticeShows(
    current: SummaryInputs?, dismissed: SummaryInputs?, unsavedNotes: Bool
  ) -> Bool {
    guard let current, let dismissed, !unsavedNotes else { return true }
    return current != dismissed
  }

  nonisolated static func staleCause(
    recorded: SummaryInputs, current: SummaryInputs?, unsavedNotes: Bool
  ) -> StaleCause {
    guard let current else { return .several }
    var causes: [StaleCause] = []
    if recorded.notesRevision != current.notesRevision || unsavedNotes { causes.append(.notes) }
    // The transcript's text carries the speaker names, so a rename changes its hash too: with
    // the same transcript attempt, a changed text beside changed names counts as the rename. The
    // recorded hash cannot tell a word edit made as well (a kept polish) from the names, so the
    // names sentence names what surely changed and never says it was the only change.
    let namesChanged = recorded.speakerNamesSHA256 != current.speakerNamesSHA256
    if recorded.transcriptAttemptID != current.transcriptAttemptID
      || (recorded.transcriptSHA256 != current.transcriptSHA256 && !namesChanged)
    {
      causes.append(.transcript)
    }
    if namesChanged { causes.append(.speakerNames) }
    if recorded.contextSHA256 != current.contextSHA256 { causes.append(.meetingDetails) }
    if recorded.promptVersion != current.promptVersion || recorded.providerID != current.providerID
      || recorded.configurationSHA256 != current.configurationSHA256
      || recorded.modelOverride != current.modelOverride
    {
      causes.append(.summarySetup)
    }
    return causes.count == 1 ? causes[0] : .several
  }

  /// Why no summary can be written with the current setting, whatever any attempt did: no
  /// provider, or a provider or model that cannot summarize. Nil when one can be tried.
  func configurationProblem() -> Problem? {
    let selection = deps.selection()
    // #4353 D9: an empty cloud choice is explained from the setting itself, before any request.
    if MeetingSummaryProviders.isCloudWithNoModel(selection.provider, model: selection.model) {
      return .cloudNoModel(selection.provider)
    }
    switch MeetingSummary.capability(
      selection.provider, model: selection.model, ollamaModelIsRemote: nil,
      physicalMemoryBytes: deps.physicalMemoryBytes())
    {
    case .noProvider: return .noProvider
    case .notForSummaries: return .notForSummaries
    case .supported: return nil
    }
  }

  /// What a Write summary or Write again press found (`requestWrite`).
  enum WriteRequest: Equatable {
    case started
    /// The summary is the user's own text: confirm, then `writeAgain(replacing:)` with this
    /// SHA-256.
    case needsConfirmation(String)
    /// Nothing started: a press is already being handled, an attempt runs, or the documents
    /// could not be read or saved (shown as the meeting's activity).
    case refused
  }

  /// Meetings whose Write press is being handled: a second press does nothing.
  private(set) var requesting: Set<UUID> = []

  /// A Write summary or Write again press: the documents read, typing saved, then either an
  /// attempt or a confirmation. Reserved before any wait, so two presses start one attempt.
  func requestWrite(_ meetingID: UUID) async -> WriteRequest {
    guard !requesting.contains(meetingID), currentAttempt[meetingID] == nil else {
      return .refused
    }
    requesting.insert(meetingID)
    defer { requesting.remove(meetingID) }
    guard await documents.load(meetingID) else {
      activity[meetingID] = .failed(.notesUnreadable)
      return .refused
    }
    guard await documents.flushSummary(meetingID) else {
      activity[meetingID] = .failed(.storageFailed)
      return .refused
    }
    if let summary = documents.manifest(meetingID)?.summary, summary.origin == .userEdited {
      return .needsConfirmation(summary.sha256)
    }
    writeAgain(meetingID, replacing: nil)
    return currentAttempt[meetingID] != nil ? .started : .refused
  }

  /// #4353 D9: what a refused request means for the attempt that got it, read with its own
  /// captured provider and model.
  static func rejectedProblem(
    _ reason: PolishFailureReason, _ selection: (provider: LLMProvider, model: String)
  ) -> Problem {
    reason.meansCloudModelUnavailable(provider: selection.provider, model: selection.model)
      ? .cloudModelUnavailable(selection.provider, selection.model) : .providerFailed
  }

  static func providerKind(_ provider: LLMProvider) -> MeetingSummaryFinishedTelemetry.ProviderKind
  {
    switch provider {
    case .openAI, .gemini, .claude: return .hosted
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini: return .local
    case .none: return .none
    }
  }

  /// #4001 step 2b-C: the transcript and speaker-name hashes of the last transcript this
  /// meeting was judged against, reused while the words and names are byte-identical, so a
  /// summary keystroke does not hash the whole meeting again. Only these two hashes are kept;
  /// notes, provider, model and prompt are read fresh by `currentInputs` every time.
  private struct Fingerprint {
    let text: String
    let names: [String: String]
    let textSHA: String
    let namesSHA: String
  }

  @ObservationIgnored private var fingerprints: [UUID: Fingerprint] = [:]

  #if DEBUG
    /// How many times the two hashes were computed rather than reused.
    @ObservationIgnored var fingerprintBuildsForTesting = 0
  #endif

  private func fingerprint(_ meetingID: UUID, _ transcript: VisibleTranscript) -> Fingerprint {
    if let kept = fingerprints[meetingID],
      MeetingDocumentHash.sameBytes(kept.text, transcript.text),
      MeetingDocumentHash.sameBytes(kept.names, transcript.speakerNames)
    {
      return kept
    }
    #if DEBUG
      fingerprintBuildsForTesting += 1
    #endif
    let made = Fingerprint(
      text: transcript.text, names: transcript.speakerNames,
      textSHA: MeetingDocumentHash.sha256(transcript.text),
      namesSHA: Self.speakerNamesSHA256(transcript.speakerNames))
    fingerprints[meetingID] = made
    return made
  }

  /// SHA-256 of the speaker names in a fixed order, so a rename makes a summary out of date.
  static func speakerNamesSHA256(_ names: [String: String]) -> String {
    let canonical = names.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
      .joined(separator: "\n")
    return MeetingDocumentHash.sha256(canonical)
  }

  // MARK: - Ending

  private func finish(
    _ meetingID: UUID, end: End,
    kind: MeetingSummaryFinishedTelemetry.ProviderKind, provider: LLMProvider,
    fallback endingFallback: MeetingSummaryFinishedTelemetry.Fallback? = nil,
    failureReason endingFailureReason: MeetingSummaryFinishedTelemetry.FailureReason?,
    settled: Bool, current: Bool
  ) {
    if current { currentAttempt[meetingID] = nil }
    if case .waitingForModelDownload = end {
      if current, !terminating, !documents.isForgotten(meetingID) {
        waitingForModelDownload.insert(meetingID)
        activity[meetingID] = nil
        // The summary stays owed, so only an app that does not get it may take the note now.
        summaryWorkEnded(meetingID)
      }
      return
    }
    if settled {
      if case .preview = end { return }
      emitAndLogFinished(
        end: end, kind: kind, provider: provider, fallback: endingFallback,
        failureReason: endingFailureReason)
    } else {
      deps.log("meeting summary unsettled; stays owed")
    }
    guard current, !terminating else { return }
    defer { summaryWorkEnded(meetingID) }
    switch end {
    case .problem(.modelLimit(let failure)):
      guard settled, !Task.isCancelled, !documents.isForgotten(meetingID) else {
        activity[meetingID] = nil
        return
      }
      activity[meetingID] = .failed(.modelLimit(failure))
      presentLimit(failure, meetingID: meetingID)
    case .problem(let problem): activity[meetingID] = .failed(problem)
    case .written, .preview, .stale, .cancelled, .nothingToSummarize, .waitingForModelDownload:
      activity[meetingID] = nil
    }
  }

  private func emitAndLogFinished(
    end: End, kind: MeetingSummaryFinishedTelemetry.ProviderKind, provider: LLMProvider,
    fallback endingFallback: MeetingSummaryFinishedTelemetry.Fallback? = nil,
    failureReason endingFailureReason: MeetingSummaryFinishedTelemetry.FailureReason?
  ) {
    let outcome: MeetingSummaryFinishedTelemetry.Outcome
    let failureReason: MeetingSummaryFinishedTelemetry.FailureReason?
    switch end {
    case .written:
      outcome = .written
      failureReason = endingFailureReason
    case .preview, .waitingForModelDownload: return
    case .stale:
      outcome = .stale
      failureReason = endingFailureReason
    case .cancelled:
      outcome = .cancelled
      failureReason = endingFailureReason
    case .nothingToSummarize:
      outcome = .nothingToSummarize
      failureReason = nil
    case .problem(.noProvider):
      outcome = .noProvider
      failureReason = nil
    // #4353 D9: no cloud model chosen is a setup state like an engine that cannot summarize;
    // nothing was attempted, so it never reads as a provider failure.
    case .problem(.notForSummaries), .problem(.notReady), .problem(.ollamaTooOld),
      .problem(.cloudNoModel):
      outcome = .unsupported
      failureReason = nil
    case .problem(.modelLimit(let limit)):
      if limit.reason == .tooLong {
        outcome = .unsupported
        failureReason = nil
      } else {
        outcome = .failed
        failureReason = .truncated
      }
    case .problem(.providerFailed):
      outcome = .failed
      failureReason = endingFailureReason ?? .providerFailed
    case .problem(.notesUnreadable):
      outcome = .failed
      failureReason = .notesUnreadable
    case .problem(.storageFailed):
      outcome = .failed
      failureReason = .storageFailed
    case .problem(.cloudModelUnavailable):
      outcome = .failed
      failureReason = .cloudModelUnavailable
    }
    // R57, enforced here for every path: `none` exactly with `noProvider`. A provider other
    // than none never yields `none` (`providerKind`), and none always ends as `noProvider`.
    let resolvedKind: MeetingSummaryFinishedTelemetry.ProviderKind =
      outcome == .noProvider ? .none : kind
    let resolvedProvider: LLMProvider = outcome == .noProvider ? .none : provider
    let row = MeetingSummaryFinishedTelemetry(
      outcome: outcome, providerKind: resolvedKind, provider: resolvedProvider,
      fallback: endingFallback, failureReason: failureReason)
    deps.emitFinished(row)
    let fallbackTag = row.fallback.map { " fallback=\($0.rawValue)" } ?? ""
    let reason = row.failureReason.map { " reason=\($0.rawValue)" } ?? ""
    deps.log(
      "meeting summary finished outcome=\(row.outcome.rawValue) provider=\(row.providerKind.rawValue)\(fallbackTag)\(reason)"
    )
  }

  private func presentLimit(_ failure: LimitFailure, meetingID: UUID) {
    deps.presentLimit(failure) { [weak self] in
      guard let self, !terminating, !documents.isForgotten(meetingID) else { return false }
      if case .modelLimit(let current)? = previews[meetingID], current == failure { return true }
      return activity[meetingID] == .failed(.modelLimit(failure))
    }
  }
}
