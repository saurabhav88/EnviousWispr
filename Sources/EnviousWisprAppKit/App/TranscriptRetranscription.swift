import EnviousWisprCore
import Foundation
import Observation

/// #3147 PR3 (founder-delegated R7): Transcribe again with REPLACES an import's text in place,
/// after the user confirmed, keeping its id; History never shows two copies of one file.
///
/// **The one owner of every row's job state.** Every window showing a row reads this instance,
/// so two windows show one job, and a start from the second window while the first runs answers
/// `.busy` rather than starting a second job.
///
/// **Nothing runs before `startConfirmed`.** The confirmation is the caller's; this type is never
/// asked before it.
///
/// **The row changes only through History's replacement ticket.** The ticket is taken first, so
/// any change the row sees during the run (a speaker rename, a relink, a deletion, a newer
/// ticket, a Cancel) makes the commit refuse and the old row stays. A title rename is the one
/// exception (#4611): it is independent of the content, and the commit keeps the new title. A failed transcription, an
/// unavailable original or a failed write leaves the old row as it was; no new row is ever
/// written.
@MainActor
@Observable
final class TranscriptRetranscription: ImportedTranscriptRetranscribing {
  private(set) var states: [UUID: ImportedRetranscriptionState] = [:]

  @ObservationIgnored private let history: TranscriptCoordinator
  @ObservationIgnored private let sources: any ImportedSourceAccessing
  @ObservationIgnored private let transcriber: ImportedFileTranscriber
  @ObservationIgnored private let models: @MainActor () -> [ImportedASRChoice]
  @ObservationIgnored private var jobs: [UUID: Job] = [:]

  private struct Job {
    let id: UUID
    let task: Task<ImportedRetranscriptionOutcome, Never>
  }

  init(
    history: TranscriptCoordinator, sources: any ImportedSourceAccessing,
    transcriber: ImportedFileTranscriber,
    models: @escaping @MainActor () -> [ImportedASRChoice]
  ) {
    self.history = history
    self.sources = sources
    self.transcriber = transcriber
    self.models = models
  }

  /// The run physically holding the engine claim, for the settings gates (see
  /// `ImportedFileTranscriber.heldRun`).
  var heldRun: ImportedFileTranscriber.FrozenRun? { transcriber.heldRun }
  var isEngineHeld: Bool { transcriber.isEngineHeld }

  /// The models the menu lists for an import, in the composition's order (`models` reads
  /// delivery's admitted installs and never downloads). Empty for a row that is gone or not an
  /// import.
  ///
  /// **Current is marked only when the row says so.** A row written since #5414 stores its model;
  /// an older one stores only its engine, and what is installed today does not say which model
  /// made old text. Parakeet is never marked: the row does not record which Parakeet version ran.
  func choices(for rowID: UUID) -> [ImportedASRChoice] {
    guard let row = history.currentRow(id: rowID), row.isImported else { return [] }
    let current = row.speechModel
    return models().map { model in
      ImportedASRChoice(
        id: model.id, title: model.title, modelID: model.modelID, selection: model.selection,
        isCurrent: model.modelID != .parakeet && model.modelID == current)
    }
  }

  func languageQuestion(rowID: UUID, model: SpeechModelID) -> SpeechLanguageQuestion? {
    guard let row = history.currentRow(id: rowID),
      case .ask(let question) = languageAnswer(for: row, model: model)
    else { return nil }
    return question
  }

  /// The row's saved language, checked against the model. A row that never learned its language
  /// runs on Automatic; dictation's language is never used.
  private func languageAnswer(for row: Transcript, model: SpeechModelID)
    -> SpeechLanguageQuestion.Answer
  {
    let code = row.language.flatMap(LanguageNormalizer.baseCode)
    return SpeechLanguageQuestion.answer(
      model: model, language: code.map(LanguageMode.locked) ?? .auto,
      ready: models().filter(\.isInstalled).map(\.modelID))
  }

  func state(for rowID: UUID) -> ImportedRetranscriptionState {
    states[rowID] ?? .idle
  }

  func startConfirmed(rowID: UUID, selection: ImportedASRSelection) async
    -> ImportedRetranscriptionOutcome
  {
    // One job per row; a job that is cancelling still counts until its work has exited.
    guard jobs[rowID] == nil else { return .busy }
    guard let row = history.currentRow(id: rowID) else { return .stale }
    // The menu asked already (`languageQuestion`). Asked again here so no caller can start a
    // model on a language it does not know.
    guard case .run(let language) = languageAnswer(for: row, model: selection.modelID) else {
      return .failed
    }
    let jobID = UUID()
    states[rowID] = .running(
      ImportedRetranscriptionProgress(
        model: selection.modelID,
        modelTitle: models().first { $0.selection == selection }?.title
          ?? selection.modelID.displayName,
        startedAt: Date(), fraction: nil))
    let onProgress: @MainActor @Sendable (Double) -> Void = { [weak self] fraction in
      self?.note(fraction: fraction, rowID: rowID, jobID: jobID)
    }
    let task = Task {
      await self.run(
        rowID: rowID, selection: selection, language: language, onProgress: onProgress)
    }
    jobs[rowID] = Job(id: jobID, task: task)
    let outcome = await task.value
    if jobs[rowID]?.id == jobID {
      jobs[rowID] = nil
      states[rowID] = .finished(outcome)
    }
    return outcome
  }

  private func note(fraction: Double, rowID: UUID, jobID: UUID) {
    guard jobs[rowID]?.id == jobID, case .running(var progress) = states[rowID] else { return }
    progress.fraction = fraction
    states[rowID] = .running(progress)
  }

  /// Cancels the row's job. The ticket goes stale at once, so a commit already under way
  /// refuses; the job then drains its engine work, unloads and releases the engine once, and
  /// finishes `.cancelled` with the old row unchanged.
  func cancel(rowID: UUID) {
    guard let job = jobs[rowID] else { return }
    states[rowID] = .cancelling
    history.invalidateImportedReplacement(for: rowID)
    job.task.cancel()
  }

  private func run(
    rowID: UUID, selection: ImportedASRSelection, language: LanguageMode,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void
  ) async -> ImportedRetranscriptionOutcome {
    let ticket: ImportedReplacementTicket
    do {
      guard let minted = try await history.beginImportedReplacement(for: rowID) else {
        return Task.isCancelled ? .cancelled : .stale
      }
      ticket = minted
    } catch {
      return Task.isCancelled || error is CancellationError ? .cancelled : .failed
    }
    let outcome = await replace(
      rowID: rowID, selection: selection, language: language, ticket: ticket,
      onProgress: onProgress)
    if outcome != .replaced { history.invalidateImportedReplacement(for: rowID) }
    return outcome
  }

  private func replace(
    rowID: UUID, selection: ImportedASRSelection, language: LanguageMode,
    ticket: ImportedReplacementTicket,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void
  ) async -> ImportedRetranscriptionOutcome {
    guard !Task.isCancelled else { return .cancelled }
    guard case .available(let source) = await sources.state(for: rowID) else {
      return Task.isCancelled ? .cancelled : .sourceUnavailable
    }
    guard !Task.isCancelled else { return .cancelled }
    // The file found now must be the one the ticket's row links to.
    guard source.rowID == rowID, source.reference == ticket.source else { return .stale }

    let result: Transcript
    switch await transcriber.transcribe(
      url: source.url, identity: source.identity, selection: selection, language: language,
      onProgress: onProgress)
    {
    case .success(let transcript): result = transcript
    case .failure(.busy): return .busy
    case .failure(.sourceChanged): return .sourceUnavailable
    case .failure(.cancelled): return .cancelled
    // #5414: an incomplete transcription never replaces a whole one.
    case .failure(.modelUnavailable), .failure(.noSpeech), .failure(.incomplete),
      .failure(.failed):
      return .failed
    }
    let timingSidecar = transcriber.takeLastTimingSidecar(for: result)
    guard !Task.isCancelled else { return .cancelled }
    do {
      if try await history.commitImportedReplacement(
        result, timingSidecar: timingSidecar, ticket: ticket)
      {
        return .replaced
      }
      // A Cancel during the command makes it refuse; that is the user's Cancel, not a change.
      return Task.isCancelled ? .cancelled : .stale
    } catch {
      return Task.isCancelled || error is CancellationError ? .cancelled : .failed
    }
  }
}
