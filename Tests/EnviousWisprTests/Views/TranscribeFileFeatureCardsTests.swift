import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPipeline
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5613: when this fails, a person sees a feature card on Choose a file that is unfinished
/// with motion turned off, or that jumps each time its loop starts over.
@Suite("Transcribe a File feature cards (#5613)", .tags(.productOutcome))
struct TranscribeFileFeatureCardsTests {
  @Test("the still picture shows the clean text, all three speaker labels and a subtitle")
  func stillPictureIsFinished() {
    let polish = TranscribeFilePolishMoment(time: nil)
    #expect(polish.cleanOpacity == [1, 1])
    #expect(polish.cleanBlur == [0, 0])
    #expect(TranscribeFileSpeakersMoment(time: nil).turnLabels == [1, 1, 1])
    let subtitles = TranscribeFileSubtitleMoment(time: nil)
    #expect(subtitles.captions.contains(1))
    #expect(subtitles.words.allSatisfy { $0 == [1, 1] })
  }

  @Test("no picture jumps when its loop starts over")
  func loopsAreSeamless() {
    expectSeamless(TranscribeFilePolishMoment.period) { TranscribeFilePolishMoment(time: $0) }
    expectSeamless(TranscribeFileSpeakersMoment.period) { TranscribeFileSpeakersMoment(time: $0) }
    expectSeamless(TranscribeFileSubtitleMoment.period) { TranscribeFileSubtitleMoment(time: $0) }
  }

  private func expectSeamless<Moment>(_ period: Double, _ moment: (TimeInterval) -> Moment) {
    let first = numbers(moment(0))
    let last = numbers(moment(period - 0.0001))
    #expect(!first.isEmpty)
    #expect(first.keys.sorted() == last.keys.sorted())
    for (name, value) in first {
      // The progress line returns to its start while it is faded out, where no one sees it.
      if name == ".played", first[".playedOpacity"] == 0, (last[".playedOpacity"] ?? 1) < 0.05 {
        continue
      }
      #expect(abs(value - (last[name] ?? .infinity)) < 0.05, "\(Moment.self) \(name) jumps")
    }
  }

  /// Every number a moment holds, by where it sits, so a new one is checked without an edit here.
  private func numbers(_ value: Any, _ path: String = "") -> [String: Double] {
    if let number = value as? Double { return [path: number] }
    var found: [String: Double] = [:]
    let mirror = Mirror(reflecting: value)
    for (index, child) in mirror.children.enumerated() {
      // A dictionary has no fixed order, so its entries are named by their key.
      if mirror.displayStyle == .dictionary,
        let entry = child.value as? (key: Int, value: TranscribeFileSpeakersMoment.Bar)
      {
        found.merge(numbers(entry.value, "\(path).\(entry.key)")) { $1 }
      } else {
        found.merge(numbers(child.value, "\(path).\(child.label ?? String(index))")) { $1 }
      }
    }
    return found
  }
}

/// #5613: when this fails, a person with a half screen window has to scroll to see what a file
/// comes back with.
@MainActor
@Suite("Transcribe a File first page fits its window (#5613)", .tags(.productOutcome))
struct TranscribeFileFirstPageFitTests {
  init() { _ = NSApplication.shared }

  /// The page area of a 756x850 window and of an 820x620 one.
  @Test(
    "the drop panel and all three cards are seen without scrolling",
    arguments: [CGSize(width: 514, height: 783), CGSize(width: 578, height: 553)])
  func fits(size: CGSize) async throws {
    let heights = try await Self.pageHeights(size)
    #expect(heights.content <= heights.visible, "\(heights)")
  }

  /// The measurement above can fail: the smallest window's page is taller than its room.
  @Test("the smallest window scrolls")
  func smallestScrolls() async throws {
    let heights = try await Self.pageHeights(CGSize(width: 508, height: 333))
    #expect(heights.content > heights.visible, "\(heights)")
  }

  private struct Heights {
    var content: CGFloat
    var visible: CGFloat
  }

  /// The real page's scrolling content and the room it scrolls in.
  private static func pageHeights(_ size: CGSize) async throws -> Heights {
    let (_, _, meetings) = try SettingsMapRenderingTests.meetingsEnvironment()
    let coordinator = FileImportCoordinator(
      decode: { _ in throw CancellationError() },
      transcribe: { _, _, _, _ in throw CancellationError() },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      beginRun: { _ in
        .init(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne, ollamaModel: nil,
          polishModel: "eg-1", backendType: .parakeet)
      },
      saveToHistory: { _ in },
      updateHistoryRow: { _ in true },
      mergeSpeakerFields: { _, _, _, _ in true },
      historyRowExists: { _ in true },
      processParts: serialFileImportTestProcessor { part, _ in
        FileImportRunner.PartOutcome(text: part, polishedText: part)
      })
    defer { coordinator.stop() }
    var measured: Heights?
    let hook = SettingsMapRenderingTests.CaptureHook(
      size: size, appearance: try #require(NSAppearance(named: .aqua)),
      wrap: { view in
        AnyView(view.environment(\.locale, Locale(identifier: "en_US")))
      },
      capture: { host, window in
        DesignPageCaptures.settle(host, window)
        measured = scrollViews(in: host)
          .compactMap { scroll in
            scroll.documentView.map {
              Heights(content: $0.frame.height, visible: scroll.contentView.bounds.height)
            }
          }
          .max { $0.visible < $1.visible }
      })
    let page = meetings(AnyView(TranscribeFileView().environment(coordinator)))
    _ = try await SettingsMapRenderingTests.$captureHook.withValue(hook) {
      try await SettingsMapRenderingTests.registrations(page)
    }
    return try #require(measured, "the page has no scroll view to measure")
  }

  private static func scrollViews(in view: NSView) -> [NSScrollView] {
    ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
  }
}
