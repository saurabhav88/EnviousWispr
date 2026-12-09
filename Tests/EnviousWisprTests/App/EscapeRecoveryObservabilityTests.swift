import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage
import EnviousWisprAppKitTestSupport

/// The local support trail for Escape Recovery. These cases protect what can be
/// diagnosed after a press, not whether the user's text was restored.
@MainActor
@Suite("Escape Recovery observability (#2087)", .tags(.observabilityContract))
struct EscapeRecoveryObservabilityTests {

  @MainActor
  private final class RestoreLogBox {
    var logs: [(outcome: String, ageMs: Int?, takeID: String?)] = []
    var reports: [(result: EscapeRecoveryPasteResult, takeID: String)] = []
    var deliveryCount = 0
  }

  @MainActor
  private final class KeepLogBox {
    var logs: [(outcome: String, takeID: String?)] = []
  }

  @Test("an id-less Undo is logged even though telemetry cannot join it")
  func idlessUndoStillLogs() async {
    let box = RestoreLogBox()
    let payload = CancelUndoPayload(
      transcriptID: UUID(), targetApp: nil, targetElement: nil, targetWindow: nil,
      takeFacts: .testNone)

    await EscapeRecoveryPasteAction.paste(
      payload: payload,
      restorable: { _ in ("kept", Date(timeIntervalSinceNow: -1), nil) },
      deliver: { _, _, _ in
        box.deliveryCount += 1
        return HeldTextDeliveryResult(outcome: .clipboardOnly, fallbackClipboardChangeCount: 3)
      },
      presentNotice: { _, _, _, _ in },
      presentTranslationWarning: { _, _ in },
      report: { _, result, takeID in box.reports.append((result, takeID)) },
      recordLog: { box.logs.append(($0, $1, $2)) })

    #expect(box.deliveryCount == 1, "control: the restore reached its terminal path")
    #expect(box.reports.isEmpty, "without a take id, telemetry must stay silent")
    #expect(box.logs.count == 1)
    #expect(box.logs.first?.outcome == EscapeRecoveryPasteResult.clipboardOnly.rawValue)
    #expect((box.logs.first?.ageMs ?? -1) >= 1_000)
    #expect(box.logs.first?.takeID == nil)
  }

  @Test("an Undo pressed after its row lapses records the refusal")
  func missingRowLogsTheRefusal() async {
    let box = RestoreLogBox()

    await EscapeRecoveryPasteAction.paste(
      payload: CancelUndoPayload(
        transcriptID: UUID(), targetApp: nil, targetElement: nil, targetWindow: nil,
        takeFacts: .testNone),
      restorable: { _ in nil },
      deliver: { _, _, _ in
        box.deliveryCount += 1
        return HeldTextDeliveryResult(outcome: .pasted, fallbackClipboardChangeCount: nil)
      },
      presentNotice: { _, _, _, _ in },
      presentTranslationWarning: { _, _ in },
      report: { _, result, takeID in box.reports.append((result, takeID)) },
      recordLog: { box.logs.append(($0, $1, $2)) })

    #expect(box.deliveryCount == 0)
    #expect(box.reports.isEmpty)
    #expect(box.logs.count == 1)
    #expect(box.logs.first?.outcome == "no-row")
    #expect(box.logs.first?.ageMs == nil)
    #expect(box.logs.first?.takeID == nil)
  }

  @Test("a Keep pressed after its row lapses records the refusal")
  func refusedKeepStillLogs() async {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let box = KeepLogBox()
    let coordinator = TranscriptCoordinator(
      store: store,
      recordEscapeRecoveryKeep: { box.logs.append(($0, $1)) })
    let vanished = held(takeID: "take-late")

    await coordinator.keep(vanished)

    #expect(box.logs.count == 1)
    #expect(box.logs.first?.outcome == "refused-not-offerable")
    #expect(box.logs.first?.takeID == "take-late")
  }

  @Test("a successful Keep records its join key")
  func successfulKeepLogs() async throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let box = KeepLogBox()
    let row = held(takeID: "take-kept")
    try store.savePending(row)
    let coordinator = TranscriptCoordinator(
      store: store,
      emitEscapeRecoveryKept: { _, _ in },
      recordEscapeRecoveryKeep: { box.logs.append(($0, $1)) })

    // #4075 S1: Keep acts on a row History shows; one it does not hold is refused.
    coordinator.load()
    await coordinator.diskReconcilerForTesting.waitForLoadForTesting()
    await coordinator.keep(row)

    #expect(box.logs.count == 1)
    #expect(box.logs.first?.outcome == "kept")
    #expect(box.logs.first?.takeID == "take-kept")
  }

  @Test("a successful Keep without a join key records the anomaly")
  func unreportedKeepLogs() async throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let box = KeepLogBox()
    let row = held(takeID: nil)
    try store.savePending(row)
    let coordinator = TranscriptCoordinator(
      store: store,
      recordEscapeRecoveryKeep: { box.logs.append(($0, $1)) })

    // #4075 S1: Keep acts on a row History shows; one it does not hold is refused.
    coordinator.load()
    await coordinator.diskReconcilerForTesting.waitForLoadForTesting()
    await coordinator.keep(row)

    #expect(box.logs.count == 1)
    #expect(box.logs.first?.outcome == "kept-unreported")
    #expect(box.logs.first?.takeID == nil)
  }

  private func makeStore() -> (TranscriptStore, URL) {
    let directory = TestTemporaryDirectory.url
      .appendingPathComponent("ew-2177-observability-\(UUID().uuidString)", isDirectory: true)
    return (TranscriptStore(directory: directory), directory)
  }

  private func held(takeID: String?) -> Transcript {
    Transcript(
      text: "held", backendType: .parakeet,
      escapeRecoveredAt: Date(timeIntervalSinceNow: -60),
      escapeRecoveryTakeID: takeID)
  }
}
