import AppKit
import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprLivePreview
import EnviousWisprModelDelivery
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4105: the state and commands behind the Live words row.
///
/// **What the user sees when this fails:** opening Settings downloads something, Download starts
/// a transfer while a meeting records, a second download of the same language starts after
/// closing and reopening Settings, the row calls a language "Downloading" when it only reads the
/// list, switching engines loses or invents a language, an older lookup overwrites the user's
/// newer pick, or a finished download is shown under another language.
@MainActor
@Suite("Meeting live words row (#4105)", .tags(.productOutcome, .localParallel))
struct MeetingLiveWordsRowModelTests {
  typealias Choice = MeetingLiveWordsChoice
  typealias Status = MeetingLiveWordsRowModel.Status

  /// This Mac: Apple's meeting module and the Universal engine, shared by the inventory the
  /// choice reads and the catalogue that installs, as on a real Mac.
  final class FakeMac: @unchecked Sendable {
    let lock = NSLock()
    var appleAvailable = true
    var supported = ["de-DE", "en-GB", "en-US", "fr-FR"]
    var installed = ["en-US"]
    var universalInstalled = false
    var installCalls: [String] = []
    var installFails = false
    /// Held: an Apple install waits here until opened.
    var installGate: BoundedWait.Signal?
    let installEntered = BoundedWait.Signal()
    /// Held: the inventory read waits here until opened (for stale-lookup tests).
    var inventoryGate: BoundedWait.Signal?
    let inventoryEntered = BoundedWait.Signal()
    /// Held: Apple's equivalent of a code waits here until opened (for stale-bridge tests).
    var equivalentGate: BoundedWait.Signal?
    let equivalentEntered = BoundedWait.Signal()

    func equivalent(_ code: String) async -> String? {
      let gate = lock.withLock { equivalentGate }
      if let gate {
        equivalentEntered.fire()
        try? await BoundedWait.until(gate)
      }
      return ["de": "de-DE", "en": "en-US", "fr": "fr-FR"][Choice.baseCode(code)]
    }

    func inventory() async -> Choice.Inventory {
      let gate = lock.withLock { inventoryGate }
      if let gate {
        inventoryEntered.fire()
        try? await BoundedWait.until(gate)
      }
      return lock.withLock {
        Choice.Inventory(
          appleAvailable: appleAvailable, appleSupportedTags: supported,
          appleInstalledTags: installed, universalInstalled: universalInstalled,
          universalCodes: ["de", "en", "fr", "ja"])
      }
    }

    func install(_ tag: String) async throws {
      let gate = lock.withLock { () -> BoundedWait.Signal? in
        installCalls.append(tag)
        return installGate
      }
      installEntered.fire()
      if let gate { try? await BoundedWait.until(gate) }
      let fails = lock.withLock { installFails }
      if fails { throw CocoaError(.featureUnsupported) }
      lock.withLock { if !installed.contains(tag) { installed.append(tag) } }
    }
  }

  final class FakeUniversal {
    var state: DeliveryState? = .notReady
    /// What `startPreviewDownload` answers: false when it refuses (no delivery, kill switch).
    var scheduled = true
    /// What `previewDownloadRefused` reads: set by a refused press, cleared by a scheduled one.
    var refused = false
    var starts = 0
    var cancels = 0
    /// #4325
    var queued = false
    var choiceChanges = 0
    var removes = 0
    var removeAccepted = true
  }

  private actor TagBox {
    private var tags: [String] = []
    func locales() -> [Locale] { tags.map { Locale(identifier: $0) } }
    func add(_ tag: String) -> Bool {
      if tags.contains(tag) { return false }
      tags.append(tag)
      return true
    }
    func remove(_ tag: String) -> Bool {
      guard let i = tags.firstIndex(of: tag) else { return false }
      tags.remove(at: i)
      return true
    }
  }

  private static func claims(maximum: Int = 5) -> LocaleClaims {
    let box = TagBox()
    return LocaleClaims(
      keptStore: .ephemeral(),
      inventory: LocaleInventory(
        reserved: { await box.locales() },
        reserve: { await box.add($0.identifier(.bcp47)) },
        release: { await box.remove($0.identifier(.bcp47)) },
        maximumReserved: { maximum }), copies: .alone)
  }

  struct Rig {
    let mac = FakeMac()
    let universal = FakeUniversal()
    let settings: SettingsManager
    let choice: Choice.Initializer
    let model: MeetingLiveWordsRowModel
    let catalog: ApplePackCatalog

    @MainActor
    init(
      dictation: LanguageMode = .locked("en"),
      meetingActive: @escaping @MainActor () -> Bool = { false },
      claimsMaximum: Int = 5
    ) {
      settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
      settings.languageMode = dictation
      let mac = self.mac
      let universal = self.universal
      choice = Choice.Initializer(
        environment: .init(
          settings: settings, inventory: { await mac.inventory() },
          appleEquivalent: { await mac.equivalent($0) }))
      catalog = ApplePackCatalog(
        dependencies: .init(
          supportedTags: { mac.lock.withLock { mac.supported } },
          installedTags: { mac.lock.withLock { mac.installed } },
          install: { try await mac.install($0) }),
        claims: MeetingLiveWordsRowModelTests.claims(maximum: claimsMaximum))
      model = MeetingLiveWordsRowModel(
        environment: .init(
          choice: choice, settings: settings, isMeetingActive: meetingActive,
          appleCatalog: catalog, universalState: { universal.state },
          startUniversalDownload: {
            universal.starts += 1
            universal.refused = !universal.scheduled
            return universal.scheduled
          },
          universalDownloadRefused: { universal.refused },
          cancelUniversalDownload: { universal.cancels += 1 },
          universalDownloadQueued: { universal.queued },
          previewChoiceChanged: { universal.choiceChanges += 1 },
          removeUniversal: {
            universal.removes += 1
            return universal.removeAccepted
          }))
    }
  }

  /// A meeting activity flag the rig's closure reads live.
  final class Activity { var active = false }

  // MARK: - Reading

  @Test(
    "opening the row saves the first ready guess through the shared owner and downloads nothing")
  func appearMaterializesWithoutDownloading() async throws {
    let rig = Rig()
    #expect(rig.model.status == .loading, "nothing read yet: loading, never downloading")
    await rig.model.appear()
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US")
    #expect(rig.model.status == .ready(engine: .apple, language: "en-US"))
    // The same owner Start asks: a Start now returns the saved choice, with no second save.
    #expect(await rig.choice.materializeIfUnset() == .ready(engine: .apple, language: "en-US"))
    await rig.model.refresh()
    #expect(rig.mac.installCalls.isEmpty)
    #expect(rig.universal.starts == 0)
  }

  @Test(
    "a guess that needs a download is suggested, not saved, and Apple unavailability is its own state"
  )
  func notSetUpAndUnavailable() async throws {
    let german = Rig(dictation: .locked("de"))
    await german.model.appear()
    #expect(german.model.status == .notSetUp(suggestion: .init(engine: .apple, language: "de-DE")))
    #expect(german.settings.meetingLiveWordsEngine == nil)

    let old = Rig()
    old.mac.appleAvailable = false
    old.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await old.model.refresh()
    #expect(old.model.status == .appleUnavailable)
    #expect(old.model.isAppleAvailable == false)
    #expect(old.model.languages(for: .apple).isEmpty)
  }

  @Test("Apple lists exact runtime tags by name, Universal base codes; neither offers Auto")
  func languageLists() async throws {
    let rig = Rig()
    await rig.model.refresh()
    let apple = rig.model.languages(for: .apple).map(\.code)
    #expect(Set(apple) == ["de-DE", "en-GB", "en-US", "fr-FR"])
    #expect(
      rig.model.languages(for: .apple).allSatisfy {
        $0.name == ApplePackCatalog.localizedName(for: $0.code)
      })
    #expect(Set(rig.model.languages(for: .universal).map(\.code)) == ["de", "en", "fr", "ja"])
    for engine in [LivePreviewEngineChoice.apple, .universal] {
      #expect(!rig.model.languages(for: engine).contains { $0.code.lowercased() == "auto" })
    }
  }

  @Test("the Universal row follows the existing delivery state, progress included")
  func universalStatusFollowsDelivery() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    #expect(rig.model.status == .notDownloaded(engine: .universal, language: "de"))
    rig.universal.state = .preparing(validatingExistingCache: false)
    #expect(rig.model.status == .downloading(engine: .universal, language: "de", fraction: nil))
    rig.universal.state = .downloading(fractionCompleted: 0.4, bytesWritten: 4, totalBytes: 10)
    #expect(rig.model.status == .downloading(engine: .universal, language: "de", fraction: 0.4))
    rig.universal.state = .failed(DeliveryFailure(reason: .sourceUnreachable, detail: nil))
    #expect(rig.model.status == .failed(engine: .universal, language: "de"))
    rig.universal.state = .admitted
    #expect(rig.model.status == .ready(engine: .universal, language: "de"))
  }

  // MARK: - Choosing

  @Test("switching engines keeps a language the new engine has and clears one it does not")
  func engineSwitchKeepsOrClears() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.selectEngine(.universal)
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "de")
    await rig.model.selectEngine(.apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "de-DE", "back to Apple's German")

    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "ja")
    await rig.model.selectEngine(.apple)
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == nil, "Apple has no Japanese here")

    await rig.model.selectLanguage("en-GB")
    #expect(rig.settings.meetingLiveWordsLanguage == "en-GB", "an exact Apple pick stays exact")
  }

  @Test("choosing an engine on a row not set up saves it with the preselected language, kept after dictation changes")
  func engineFromUnsetPreselectsLanguage() async throws {
    let rig = Rig(dictation: .locked("de"))
    await rig.model.appear()
    #expect(rig.model.status == .notSetUp(suggestion: .init(engine: .apple, language: "de-DE")))
    await rig.model.selectEngine(.universal)
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "de", "the language menu shows German")
    #expect(rig.model.status == .notDownloaded(engine: .universal, language: "de"))
    #expect(rig.model.download() == .started)
    rig.settings.languageMode = .locked("fr")
    await rig.model.refresh()
    #expect(rig.settings.meetingLiveWordsLanguage == "de", "dictation's language no longer steers it")
    #expect(rig.model.selectedLanguage == "de")
  }

  @Test("an engine switch still looking up its language never overwrites a newer pick")
  func staleEngineSwitchLoses() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    let gate = BoundedWait.Signal()
    rig.mac.lock.withLock { rig.mac.inventoryGate = gate }
    let model = rig.model
    let switching = Task { await model.selectEngine(.universal) }
    try await BoundedWait.until(rig.mac.inventoryEntered)
    rig.mac.lock.withLock { rig.mac.inventoryGate = nil }
    await rig.model.selectLanguage("fr-FR")
    gate.fire()
    _ = try await BoundedWait.result(of: switching).get()
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "fr-FR")
  }

  // MARK: - Downloading

  /// #4325: Apple's installer still waits for the meeting; a Universal Download press goes to
  /// the shared door, which queues it until the meeting ends (covered in ModelDeliveryHomeTests).
  @Test("During a meeting Apple's download waits; Universal's goes to the shared door")
  func downloadRefusedDuringMeeting() async throws {
    let activity = Activity()
    activity.active = true
    let rig = Rig(dictation: .locked("de"), meetingActive: { activity.active })
    await rig.model.appear()
    #expect(rig.model.downloadRefusal == "Available after the meeting.")
    #expect(rig.model.download() == .refusedDuringMeeting)
    #expect(rig.mac.installCalls.isEmpty)
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    #expect(rig.model.downloadRefusal == nil, "Universal offers Download during the meeting")
    #expect(rig.model.download() == .started)
    #expect(rig.universal.starts == 1, "the shared door decides whether to queue")
    activity.active = false
    #expect(rig.model.download() == .started)
    #expect(rig.universal.starts == 2)
  }

  @Test(
    "an Apple download is one transfer with no percentage, kept across reopening and a meeting Start"
  )
  func appleDownloadIsOwnedAndIndeterminate() async throws {
    let activity = Activity()
    let rig = Rig(dictation: .locked("de"), meetingActive: { activity.active })
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.appear()
    let gate = BoundedWait.Signal()
    rig.mac.lock.withLock { rig.mac.installGate = gate }
    #expect(rig.model.download() == .started)
    #expect(rig.model.status == .downloading(engine: .apple, language: "de-DE", fraction: nil))
    try await BoundedWait.until(rig.mac.installEntered)

    // Settings closed and reopened, a second press, and a meeting starting: still one transfer.
    await rig.model.appear()
    #expect(rig.model.status == .downloading(engine: .apple, language: "de-DE", fraction: nil))
    #expect(rig.model.download() == .notNeeded, "already downloading")
    // Choosing another language mid-transfer never relabels the transfer, and its Download
    // waits for the first one.
    await rig.model.selectLanguage("fr-FR")
    #expect(rig.model.status == .notDownloaded(engine: .apple, language: "fr-FR"))
    #expect(rig.model.appleDownloadingTag == "de-DE")
    #expect(rig.model.download() == .busy)
    await rig.model.selectLanguage("de-DE")
    // A meeting starting now does not stop the transfer it did not start.
    activity.active = true

    gate.fire()
    let task = try #require(rig.model.appleDownloadTask)
    _ = try await BoundedWait.result(of: task).get()
    #expect(rig.mac.installCalls == ["de-DE"], "one install")
    #expect(rig.model.status == .ready(engine: .apple, language: "de-DE"))
    #expect(rig.model.appleDownloadingTag == nil)
  }

  @Test("a failed Apple download offers a retry once the system's list says it is still missing")
  func appleFailureThenRetry() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.refresh()
    rig.mac.lock.withLock { rig.mac.installFails = true }
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.model.status == .failed(engine: .apple, language: "de-DE"))
    rig.mac.lock.withLock { rig.mac.installFails = false }
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.model.status == .ready(engine: .apple, language: "de-DE"))
  }

  /// #5123: a Mac that can keep no language refuses with a sentence, not a "did not finish".
  @Test("a refused Apple download says why and offers no retry")
  func appleRefusalSaysWhy() async throws {
    let rig = Rig(claimsMaximum: 1)  // limit 0: nothing can be kept
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.refresh()
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.model.visibleAppleNotice == LivePreviewSettingsCopy.keptZeroCapacity)
    #expect(rig.model.appleFailedTag == nil)
    #expect(rig.mac.installCalls.isEmpty, "refused before any download")
    // A sentence about German must not stay beside French.
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "fr-FR")
    await rig.model.refresh()
    #expect(rig.model.visibleAppleNotice == nil)
  }

  /// #5282 review: Universal cannot decode Cantonese, so a saved Universal Cantonese moves to
  /// Apple's Cantonese once, never offering a Universal download that cannot help.
  @Test("a saved Universal Cantonese moves to Apple's Cantonese on first read")
  func savedUniversalCantoneseMovesToApple() async throws {
    let rig = Rig()
    rig.mac.lock.withLock {
      rig.mac.supported = ["zh-CN", "zh-HK", "yue-CN"]
      rig.mac.installed = ["yue-CN"]
    }
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "yue")
    let resolution = await rig.choice.materializeIfUnset()
    #expect(resolution == .ready(engine: .apple, language: "yue-CN"))
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "yue-CN")
    #expect(rig.universal.starts == 0, "no Universal download")
    // Any other Universal choice is left alone.
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    _ = await rig.choice.materializeIfUnset()
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "de")
  }

  /// #5282 review: one Apple download runs at a time across the app. One started elsewhere (the
  /// Dictation sheet) refuses this one, and the sentence never says THIS language is downloading.
  @Test("an Apple download running elsewhere makes this one wait, with an honest sentence")
  func downloadElsewhereSaysWait() async throws {
    let rig = Rig()
    let gate = BoundedWait.Signal()
    rig.mac.lock.withLock { rig.mac.installGate = gate }
    let elsewhere = Task { [catalog = rig.catalog] in try? await catalog.install(tag: "fr-FR") }
    try await BoundedWait.until(rig.mac.installEntered)
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.refresh()
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(
      rig.model.visibleAppleNotice
        == String(localized: MeetingTranscriptionCopy.downloadSlotBusy))
    #expect(rig.model.visibleAppleNotice != LivePreviewSettingsCopy.packDownloadInProgress)
    #expect(rig.mac.installCalls == ["fr-FR"], "German never started")
    gate.fire()
    _ = await elsewhere.value
  }

  @Test("the kept-limit sentence clears once a language is removed elsewhere")
  func limitRefusalClearsWhenRoomIsMade() async throws {
    let rig = Rig(claimsMaximum: 2)  // limit 1
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.refresh()
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "fr-FR")
    await rig.model.refresh()
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.model.visibleAppleNotice == LivePreviewSettingsCopy.meetingKeptFull)

    _ = await rig.catalog.remove(tag: "de-DE")  // the user's Remove in Live Preview settings
    await rig.model.refresh()
    #expect(rig.model.visibleAppleNotice == nil, "no \"remove a language\" once there is room")
  }

  /// Every read state against every transfer state (Codex chunk 6 r2: precedence defects in two
  /// rounds), with each outcome written out.
  @Test("status precedence: a running transfer, then what is true now, then a past failure")
  func statusPrecedenceTable() {
    typealias T = MeetingLiveWordsRowModel.Transfer
    let suggestion = Choice.Suggestion(engine: .apple, language: "de-DE")
    let ready = Status.ready(engine: .apple, language: "de-DE")
    let missing = Status.notDownloaded(engine: .apple, language: "de-DE")
    let suggested = Status.notSetUp(suggestion: suggestion)
    let spinning = Status.downloading(engine: .apple, language: "de-DE", fraction: nil)
    let partway = Status.downloading(engine: .apple, language: "de-DE", fraction: 0.3)
    let failed = Status.failed(engine: .apple, language: "de-DE")
    let table: [(Status, T, Status)] = [
      (ready, .none, ready), (missing, .none, missing), (suggested, .none, suggested),
      (ready, .active(fraction: nil), spinning), (missing, .active(fraction: nil), spinning),
      (suggested, .active(fraction: 0.3), partway),
      (ready, .arrived, ready), (missing, .arrived, ready), (suggested, .arrived, ready),
      (ready, .gone, missing), (missing, .gone, missing), (suggested, .gone, suggested),
      (ready, .failed, ready), (missing, .failed, failed), (suggested, .failed, failed),
    ]
    #expect(table.count == 3 * 5, "every read state against every transfer state")
    for (read, transfer, expected) in table {
      let got = MeetingLiveWordsRowModel.status(
        read: read, engine: .apple, language: "de-DE", transfer: transfer)
      #expect(got == expected, "\(read) + \(transfer)")
    }
  }

  @Test("a failure the system later resolves reads ready after a refresh, with no second install")
  func resolvedFailureReadsReady() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
    await rig.model.refresh()
    rig.mac.lock.withLock { rig.mac.installFails = true }
    #expect(rig.model.download() == .started)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.model.status == .failed(engine: .apple, language: "de-DE"))
    // macOS finishes the language later (another app, or a retry by the system).
    rig.mac.lock.withLock { rig.mac.installed.append("de-DE") }
    await rig.model.refresh()
    #expect(rig.model.status == .ready(engine: .apple, language: "de-DE"))
    #expect(rig.model.appleFailedTag == nil)
    #expect(rig.model.download() == .notNeeded)
    #expect(rig.mac.installCalls == ["de-DE"], "one install")
  }

  @Test("a suggested Apple download shows its spinner and failure, and is saved once it is ready")
  func suggestedAppleDownload() async throws {
    let rig = Rig(dictation: .locked("de"))
    await rig.model.appear()
    let gate = BoundedWait.Signal()
    rig.mac.lock.withLock {
      rig.mac.installGate = gate
      rig.mac.installFails = true
    }
    #expect(rig.model.download() == .started)
    #expect(rig.model.status == .downloading(engine: .apple, language: "de-DE", fraction: nil))
    #expect(rig.model.download() == .notNeeded, "a second press starts nothing")
    gate.fire()
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.model.status == .failed(engine: .apple, language: "de-DE"))
    #expect(rig.settings.meetingLiveWordsEngine == nil, "an unready guess is never saved")
    rig.mac.lock.withLock {
      rig.mac.installGate = nil
      rig.mac.installFails = false
    }
    #expect(rig.model.download() == .started, "retry")
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "de-DE")
    #expect(rig.model.status == .ready(engine: .apple, language: "de-DE"))
  }

  @Test("a suggested Universal download shows progress, can be cancelled, and reads ready on arrival")
  func suggestedUniversalDownload() async throws {
    let rig = Rig(dictation: .locked("ja"))
    await rig.model.appear()
    #expect(rig.model.status == .notSetUp(suggestion: .init(engine: .universal, language: "ja")))
    #expect(rig.model.download() == .started)
    #expect(rig.universal.starts == 1)
    rig.universal.state = .downloading(fractionCompleted: 0.5, bytesWritten: 5, totalBytes: 10)
    #expect(rig.model.status == .downloading(engine: .universal, language: "ja", fraction: 0.5))
    #expect(rig.model.download() == .notNeeded)
    rig.model.cancelDownload()
    #expect(rig.universal.cancels == 1)
    rig.universal.state = .cancelled(resumable: true)
    #expect(rig.model.status == .notSetUp(suggestion: .init(engine: .universal, language: "ja")))
    rig.universal.state = .failed(DeliveryFailure(reason: .sourceUnreachable, detail: nil))
    #expect(rig.model.status == .failed(engine: .universal, language: "ja"))
    #expect(rig.model.download() == .started, "retry")
    rig.universal.state = .admitted
    #expect(rig.model.status == .ready(engine: .universal, language: "ja"))
    #expect(rig.settings.meetingLiveWordsEngine == nil, "saved by the next appearance or Start")
    rig.mac.universalInstalled = true
    await rig.model.appear()
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "ja")
  }

  /// #5282 review: the language window lists the suggestion's engine through its download.
  @Test("#5282: with nothing saved, the window keeps Universal's list while its suggested download runs")
  func windowKeepsSuggestedEngineDuringDownload() async throws {
    let rig = Rig(dictation: .locked("ja"))
    await rig.model.appear()
    try #require(rig.settings.meetingLiveWordsEngine == nil)
    #expect(rig.model.effectiveEngine == .universal)
    #expect(rig.model.download() == .started)
    rig.universal.state = .downloading(fractionCompleted: 0.5, bytesWritten: 5, totalBytes: 10)
    #expect(rig.model.effectiveEngine == .universal, "not Apple's list while Universal downloads")
  }

  @Test("a ready Universal choice reads not downloaded once the engine is removed")
  func removedUniversalIsNotReady() async throws {
    let rig = Rig()
    rig.mac.universalInstalled = true
    rig.universal.state = .admitted
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    #expect(rig.model.status == .ready(engine: .universal, language: "de"))
    rig.universal.state = .notReady
    #expect(rig.model.status == .notDownloaded(engine: .universal, language: "de"))
    #expect(rig.model.download() == .started)
  }

  @Test("a Universal Download the delivery refuses says so, and a later accepted one clears it")
  func refusedUniversalDownloadIsReported() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    rig.universal.scheduled = false
    #expect(rig.model.download() == .unavailable)
    #expect(rig.model.universalDownloadUnavailable)
    #expect(rig.model.status == .notDownloaded(engine: .universal, language: "de"))
    // Reopening Settings keeps the message and the Download beside it.
    await rig.model.appear()
    #expect(rig.model.universalDownloadUnavailable)
    #expect(rig.model.status == .notDownloaded(engine: .universal, language: "de"))
    rig.universal.scheduled = true
    #expect(rig.model.download() == .started, "the retry after the cause is fixed")
    #expect(rig.model.universalDownloadUnavailable == false)
    // A refusal that arrives once the scheduled work ran (an unwritable replacement record).
    rig.universal.refused = true
    #expect(rig.model.universalDownloadUnavailable)
  }

  /// #4325: when this fails, picking Universal in EnviousMeet saves a choice that never downloads,
  /// picking Apple leaves a download nobody wants running, or a queued download cannot be
  /// cancelled from the card.
  @Test("picking Universal asks for its download; picking Apple reports the change")
  func pickingUniversalRequestsTheDownload() async throws {
    let rig = Rig(dictation: .locked("de"))
    await rig.model.appear()
    await rig.model.selectEngine(.universal)
    #expect(rig.universal.starts == 1, "the pick went to the shared door")
    #expect(rig.universal.choiceChanges == 0)
    await rig.model.selectEngine(.apple)
    #expect(rig.universal.choiceChanges == 1, "the door decides whether anything stops")
    #expect(rig.universal.starts == 1)
  }

  @Test("a queued Universal download shows as waiting and Cancel clears it")
  func queuedDownloadCancels() async throws {
    let rig = Rig(dictation: .locked("de"))
    await rig.model.appear()
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    rig.universal.queued = true
    #expect(rig.model.universalDownloadQueued == true)
    rig.model.cancelDownload()
    #expect(rig.universal.cancels == 1)
  }

  @Test("Universal Remove shows once installed and waits for an active meeting")
  func universalRemove() async throws {
    let activity = Activity()
    let rig = Rig(dictation: .locked("de"), meetingActive: { activity.active })
    await rig.model.appear()
    #expect(rig.model.universalInstalled == false)
    rig.universal.state = .admitted
    #expect(rig.model.universalInstalled == true)
    #expect(rig.model.downloadRefusalForRemove == nil)
    #expect(rig.model.removeUniversal() == true)
    #expect(rig.universal.removes == 1)
    activity.active = true
    #expect(rig.model.downloadRefusalForRemove == "Available after the meeting.")
  }

  @Test("Apple fills in for a Universal language only where an installed Apple tag has it")
  func appleStandInAvailability() async throws {
    // #5282: the stand-in is read for the saved Universal language, the only one the card shows.
    let rig = Rig(dictation: .locked("de"))
    rig.mac.lock.withLock { rig.mac.installed = ["en-US"] }
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "en")
    await rig.model.appear()
    #expect(rig.model.appleCanStandIn(forUniversal: "en") == (rig.model.isAppleAvailable))
    #expect(rig.model.appleCanStandIn(forUniversal: "de") == false, "not the saved language")
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    #expect(rig.model.appleCanStandIn(forUniversal: "de") == false, "no German Apple tag installed")
  }

  @Test("Universal Download and Cancel go to the existing delivery commands")
  func universalCommands() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    rig.model.cancelDownload()
    #expect(rig.universal.cancels == 0, "nothing to cancel")
    #expect(rig.model.download() == .started)
    #expect(rig.universal.starts == 1)
    rig.universal.state = .downloading(fractionCompleted: 0.1, bytesWritten: 1, totalBytes: 10)
    #expect(rig.model.download() == .notNeeded, "already downloading")
    rig.model.cancelDownload()
    #expect(rig.universal.cancels == 1)
    #expect(rig.mac.installCalls.isEmpty)
  }

  // MARK: - The engine cards

  /// The Live words card draws its Apple card from `MeetingLiveWordsEngineCards`, which this
  /// checks; the dimmed card on screen is a Live UAT row.
  @Test("Apple is listed but cannot be picked where this Mac cannot run it, and choosing it changes nothing")
  func unavailableAppleIsDisabled() async throws {
    #expect(MeetingLiveWordsEngineCards.order == [.apple, .universal])
    #expect(!MeetingLiveWordsEngineCards.isSelectable(.apple, appleAvailable: false))
    #expect(MeetingLiveWordsEngineCards.isSelectable(.universal, appleAvailable: false))
    #expect(
      MeetingLiveWordsEngineCards.order.allSatisfy {
        MeetingLiveWordsEngineCards.isSelectable($0, appleAvailable: true)
      })
    let rig = Rig()
    rig.mac.appleAvailable = false
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    await rig.model.refresh()
    await rig.model.selectEngine(.apple)
    #expect(rig.settings.meetingLiveWordsEngine == .universal, "an unavailable Apple is refused")
    #expect(rig.settings.meetingLiveWordsLanguage == "de")
  }

  // MARK: - Transcript language

  @Test(
    "#5282: the bridge offers the transcript language for Live Preview only when they differ, and only a press writes it"
  )
  func transcriptLanguageAndBridge() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    #expect(rig.model.transcriptLanguage == .auto)
    #expect(rig.model.bridge == nil, "Auto never shows the bridge")
    rig.settings.meetingLanguageMode = .locked("de")
    await rig.model.refresh()
    #expect(rig.model.bridge == .useSame(transcript: "de", tag: "de-DE"))
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US", "live words unchanged until pressed")
    rig.settings.meetingLanguageMode = .locked("en")
    await rig.model.refresh()
    #expect(rig.model.bridge == nil, "en-US and en are the same language")
    rig.settings.meetingLanguageMode = .locked("ja")
    await rig.model.refresh()
    let universal = try #require(rig.model.bridge)
    #expect(universal == .useUniversal(transcript: "ja", code: "ja"), "Apple has no Japanese")
    await rig.model.applyBridge(universal)
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "ja")
    #expect(rig.universal.starts == 1, "Universal's download is asked for with the switch")
  }

  @Test("#5282: a bridge to an Apple language not on this Mac says it downloads, and downloads")
  func bridgeToMissingAppleLanguageDownloads() async throws {
    let activity = Activity()
    let rig = Rig(meetingActive: { activity.active })
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    rig.settings.meetingLanguageMode = .locked("de")
    await rig.model.refresh()
    let shown = try #require(rig.model.bridge)
    #expect(rig.model.bridgeDownloads(shown))
    #expect(
      MeetingTranscriptLanguageRow.bridgeTitle(shown, downloads: true)
        == MeetingTranscriptionCopy.useForLiveAndDownload(LanguageCatalog.entry(for: "de").displayName))
    // During a meeting the download cannot start: the working choice stays.
    activity.active = true
    #expect(!rig.model.bridgeCanStart(shown))
    await rig.model.applyBridge(shown)
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US")
    activity.active = false
    #expect(rig.model.bridgeCanStart(shown))
    await rig.model.applyBridge(shown)
    #expect(rig.settings.meetingLiveWordsLanguage == "de-DE")
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.mac.installCalls == ["de-DE"], "the press downloaded it")
  }

  @Test("#5282: a bridge download refused by a download elsewhere keeps the working language")
  func refusedBridgeKeepsWorkingLanguage() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    rig.settings.meetingLanguageMode = .locked("de")
    await rig.model.refresh()
    let shown = try #require(rig.model.bridge)
    // Dictation holds the app-wide download slot.
    let gate = BoundedWait.Signal()
    rig.mac.lock.withLock { rig.mac.installGate = gate }
    let elsewhere = Task { [catalog = rig.catalog] in try? await catalog.install(tag: "fr-FR") }
    try await BoundedWait.until(rig.mac.installEntered)
    await rig.model.applyBridge(shown)
    _ = try await BoundedWait.result(of: try #require(rig.model.appleDownloadTask)).get()
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US", "the working choice is back")
    #expect(
      rig.model.visibleAppleNotice == String(localized: MeetingTranscriptionCopy.downloadSlotBusy))
    gate.fire()
    _ = await elsewhere.value
  }

  @Test("#5282: Cantonese's Universal footer asks for a language instead of promising a download")
  func cantoneseFooterAsksForLanguage() async throws {
    let rig = Rig()
    rig.mac.lock.withLock {
      rig.mac.supported.append("zh-HK")
      rig.mac.installed.append("zh-HK")
    }
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "zh-HK")
    await rig.model.refresh()
    let offer = try #require(LanguagePickerContent.meetingLive(model: rig.model, query: "") {}.footerOffer)
    #expect(offer.button.title == String(localized: MeetingTranscriptionCopy.chooseUniversalLanguage))
    rig.model.chooseUniversalLanguage()
    #expect(rig.model.windowEngine == .universal, "the window lists Universal's languages")
    #expect(rig.settings.meetingLiveWordsEngine == .apple, "nothing saved before a pick")
    #expect(rig.settings.meetingLiveWordsLanguage == "zh-HK")
    #expect(rig.universal.starts == 0, "nothing downloaded before a pick")
    #expect(rig.model.languagePickStartsUniversalDownload, "the pick then says it downloads")
    rig.model.endBrowsing()  // Cancel
    #expect(rig.model.windowEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "zh-HK", "closing keeps the working choice")
    rig.model.chooseUniversalLanguage()
    await rig.model.selectLanguage("de", listedFor: .universal)
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "de")
    #expect(rig.universal.starts == 1)
    #expect(!rig.model.browsingUniversal)
    // A refused Universal download puts the working Apple choice back and says why.
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "zh-HK")
    await rig.model.refresh()
    rig.universal.scheduled = false
    await rig.model.useUniversal(for: "ja")
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "zh-HK")
    #expect(
      rig.model.visibleAppleNotice
        == String(localized: MeetingTranscriptionCopy.universalSwitchRefused))
    // The footer's Use Universal (an engine switch that keeps the language) does the same.
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    await rig.model.selectEngine(.universal)
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US")
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    let english = try #require(LanguagePickerContent.meetingLive(model: rig.model, query: "") {}.footerOffer)
    #expect(english.button.title == String(localized: MeetingTranscriptionCopy.useUniversalAndDownload))
  }

  @Test("#5282: a switch to Universal for a language Apple lacks waits for the meeting to end")
  func universalBridgeWaitsForMeeting() async throws {
    let activity = Activity()
    let rig = Rig(meetingActive: { activity.active })
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    rig.settings.meetingLanguageMode = .locked("ja")
    await rig.model.refresh()
    let shown = try #require(rig.model.bridge)
    activity.active = true
    #expect(!rig.model.bridgeCanStart(shown))
    // The Apple window's Universal list says the pick waits, instead of a pick that does nothing.
    rig.model.chooseUniversalLanguage()
    let german = try #require(
      LanguagePickerContent.meetingLive(model: rig.model, query: "") {}.rows.first { $0.code == "de" })
    #expect(german.subtitle == MeetingDownloadAdmission.refusal)
    rig.model.endBrowsing()
    // Universal removed elsewhere: the live delivery state says so before the next inventory read.
    rig.universal.state = .notReady
    #expect(rig.model.universalNeedsDownload)
    activity.active = false
    #expect(rig.model.bridgeCanStart(shown))
  }

  @Test("#5282: the languages-differ line shows even when no one-click switch exists")
  func differsWithoutBridge() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "en")
    rig.settings.meetingLanguageMode = .locked("yue")
    await rig.model.refresh()
    #expect(rig.model.bridge == nil, "Universal has no Cantonese")
    #expect(rig.model.liveDiffersFromTranscript)
    rig.settings.meetingLanguageMode = .locked("en")
    #expect(!rig.model.liveDiffersFromTranscript)
  }

  @Test("#5282: a bridge press after the transcript language changed writes nothing")
  func staleBridgeWritesNothing() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    rig.settings.meetingLanguageMode = .locked("de")
    await rig.model.refresh()
    let shown = try #require(rig.model.bridge)
    rig.settings.meetingLanguageMode = .locked("fr")
    await rig.model.applyBridge(shown)
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US")
  }

  @Test("#5282: a bridge press after an engine switch whose refresh has not landed writes nothing")
  func bridgeAfterEngineSwitchWritesNothing() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    rig.settings.meetingLanguageMode = .locked("de")
    await rig.model.refresh()
    let shown = try #require(rig.model.bridge)
    // The engine changes elsewhere; the row has not re-read yet.
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "en")
    await rig.model.applyBridge(shown)
    #expect(rig.settings.meetingLiveWordsEngine == .universal, "the switch is not undone")
    #expect(rig.settings.meetingLiveWordsLanguage == "en")
  }

  @Test("#5282: an engine picked while a bridge press is still looking up its language wins")
  func enginePickDuringBridgeLookupWins() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    rig.settings.meetingLanguageMode = .locked("de")
    await rig.model.refresh()
    let shown = try #require(rig.model.bridge)
    let model = rig.model
    let equivalentGate = BoundedWait.Signal()
    rig.mac.lock.withLock { rig.mac.equivalentGate = equivalentGate }
    let bridging = Task { await model.applyBridge(shown) }
    try await BoundedWait.until(rig.mac.equivalentEntered)
    // The engine pick starts while the bridge press waits, and is still reading when it ends.
    let inventoryGate = BoundedWait.Signal()
    rig.mac.lock.withLock {
      rig.mac.equivalentGate = nil
      rig.mac.inventoryGate = inventoryGate
    }
    let switching = Task { await model.selectEngine(.universal) }
    try await BoundedWait.until(rig.mac.inventoryEntered)
    rig.mac.lock.withLock { rig.mac.inventoryGate = nil }
    equivalentGate.fire()
    _ = try await BoundedWait.result(of: bridging).get()
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US", "the older bridge press writes nothing")
    inventoryGate.fire()
    _ = try await BoundedWait.result(of: switching).get()
    #expect(rig.settings.meetingLiveWordsEngine == .universal, "the newer engine pick is kept")
  }

  @Test("#5282: a second Remove keeps watching the first language until macOS deletes it")
  func secondRemoveKeepsFirstWatch() async throws {
    let rig = Rig()
    rig.model.removalRecheck = (.milliseconds(1), 2_000)
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    for tag in ["fr-FR", "de-DE"] {
      #expect(rig.model.selectAndDownloadApple(tag) == .started)
      await rig.model.appleDownloadTask?.value
    }
    await rig.model.refresh()
    rig.model.removeApplePack("fr-FR")
    await rig.model.appleRemoveTask?.value
    rig.model.removeApplePack("de-DE")
    await rig.model.appleRemoveTask?.value
    #expect(rig.model.appleInstalled("fr-FR"), "control: macOS still lists it right after")
    // macOS deletes the first language now; the second stays listed.
    rig.mac.lock.withLock { rig.mac.installed.removeAll { $0 == "fr-FR" } }
    let watch = try #require(rig.model.removalWatches["fr-FR"])
    _ = try await BoundedWait.result(of: watch).get()
    #expect(!rig.model.appleInstalled("fr-FR"), "the first removal is seen, not left Ready")
  }

  @Test("#5282: where macOS keeps no languages, the window says so instead of asking for a Remove")
  func zeroCapacityWindowSaysSo() async throws {
    let rig = Rig(claimsMaximum: 1)  // limit 0
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    try #require(rig.model.appleKeepLimit == 0)
    let content = LanguagePickerContent.meetingLive(model: rig.model, query: "") {}
    let german = try #require(content.extraSections.flatMap(\.rows).first { $0.code == "de-DE" })
    #expect(german.subtitle == LivePreviewSettingsCopy.keptZeroCapacity)
    #expect(content.managedSection == nil, "no kept list and nothing to explain")
    _ = rig.model.selectAndDownloadApple("de-DE")
    for _ in 0..<50 where rig.model.selectedLanguage != "de-DE" { await rig.model.refresh() }
    #expect(
      rig.model.downloadRefusal == LivePreviewSettingsCopy.keptZeroCapacity,
      "the row never asks for a Remove that cannot exist")
  }

  /// #5282 review: a pick that will start the Universal download says so before the click.
  @Test("#5282: Universal language rows say a pick downloads the model, only when it will")
  func universalPickSaysItDownloads() async throws {
    let rig = Rig()
    rig.settings.meetingLiveWordsEngine = .universal
    rig.settings.meetingLiveWordsLanguage = nil
    await rig.model.refresh()
    let line = String(localized: MeetingTranscriptionCopy.downloadsUniversalWhenChosen)
    #expect(rig.model.languagePickStartsUniversalDownload)
    let german = try #require(
      LanguagePickerContent.meetingLive(model: rig.model, query: "") {}.rows.first { $0.code == "de" })
    #expect(german.subtitle == line)
    await rig.model.selectLanguage("de", listedFor: .universal)
    #expect(rig.universal.starts == 1, "the line was true")
    #expect(!rig.model.languagePickStartsUniversalDownload, "a later change downloads nothing")
    let french = try #require(
      LanguagePickerContent.meetingLive(model: rig.model, query: "") {}.rows.first { $0.code == "fr" })
    #expect(french.subtitle != line)
  }

  @Test("#5282: an Apple row built before a switch to Universal landed never saves Apple again")
  func staleAppleRowsWriteNothing() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    // The switch saved Universal; the window's rows were built for Apple before it landed.
    rig.settings.commitMeetingLiveWordsChoice(engine: .universal, language: "en")
    #expect(rig.model.selectAndDownloadApple("de-DE") == .notNeeded)
    await rig.model.selectLanguage("fr-FR", listedFor: .apple)
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == "en")
    #expect(rig.mac.installCalls.isEmpty)
  }

  @Test("#5282: a switch to Universal that clears the language downloads nothing until a pick")
  func clearedSwitchWaitsForLanguage() async throws {
    let rig = Rig()
    rig.mac.supported.append("zh-HK")
    rig.mac.installed.append("zh-HK")
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "zh-HK")
    await rig.model.refresh()
    await rig.model.selectEngine(.universal)
    #expect(rig.settings.meetingLiveWordsEngine == .universal)
    #expect(rig.settings.meetingLiveWordsLanguage == nil, "Universal has no Cantonese")
    #expect(rig.universal.starts == 0, "no transfer hidden behind the missing language")
    await rig.model.selectLanguage("en", listedFor: .universal)
    #expect(rig.universal.starts == 1, "the pick that completes the choice asks for the download")
    await rig.model.selectLanguage("fr", listedFor: .universal)
    #expect(rig.universal.starts == 1, "a later language change asks nothing more")
  }

  @Test("#5282: a second Apple language waits for the running download, and the row says so")
  func secondAppleLanguageWaits() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    let gate = BoundedWait.Signal()
    rig.mac.lock.withLock { rig.mac.installGate = gate }
    #expect(rig.model.selectAndDownloadApple("fr-FR") == .started)
    try await BoundedWait.until(rig.mac.installEntered)
    _ = rig.model.selectAndDownloadApple("de-DE")
    #expect(rig.settings.meetingLiveWordsLanguage == "de-DE")
    // The pick's own refresh runs on the main actor; a newer read publishes once it settles.
    for _ in 0..<50 where rig.model.selectedLanguage != "de-DE" { await rig.model.refresh() }
    try #require(rig.model.status == .notDownloaded(engine: .apple, language: "de-DE"))
    #expect(
      rig.model.downloadRefusal
        == String(localized: MeetingTranscriptionCopy.waitsForCurrentDownload),
      "no Download that does nothing")
    rig.mac.lock.withLock { rig.mac.installGate = nil }
    gate.fire()
    await rig.model.appleDownloadTask?.value
    await rig.model.refresh()
    #expect(rig.model.downloadRefusal == nil, "Download works once the first one ends")
    #expect(rig.mac.installCalls == ["fr-FR"])
  }

  @Test("#5282: with no engine saved, the window lists the row's engine and a pick saves both")
  func pickWithNoEngineSaved() async throws {
    let rig = Rig(dictation: .locked("de"))
    await rig.model.appear()
    try #require(rig.settings.meetingLiveWordsEngine == nil, "a guess that needs a download")
    #expect(rig.model.effectiveEngine == .apple)
    #expect(!rig.model.languages(for: .apple).isEmpty)
    await rig.model.selectLanguage("en-US")
    #expect(rig.settings.meetingLiveWordsEngine == .apple)
    #expect(rig.settings.meetingLiveWordsLanguage == "en-US")

    let old = Rig(dictation: .locked("de"))
    old.mac.appleAvailable = false
    await old.model.appear()
    #expect(old.settings.meetingLiveWordsEngine == nil)
    #expect(old.model.effectiveEngine == .universal, "no Apple: Universal's languages")
    await old.model.selectLanguage("de")
    #expect(old.settings.meetingLiveWordsEngine == .universal)
    #expect(old.universal.starts == 1, "the first pick that saves Universal asks for its download")
    await old.model.selectLanguage("fr")
    #expect(old.universal.starts == 1, "a later language pick asks nothing more")
  }

  @Test("#5282: an Apple language that needs a download is saved and that exact tag downloads")
  func selectAndDownloadApple() async throws {
    let rig = Rig()
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    #expect(rig.model.selectAndDownloadApple("fr-FR") == .started)
    #expect(rig.settings.meetingLiveWordsLanguage == "fr-FR")
    await rig.model.appleDownloadTask?.value
    #expect(rig.mac.installCalls == ["fr-FR"])

    let activity = Activity()
    activity.active = true
    let busy = Rig(meetingActive: { activity.active })
    busy.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await busy.model.refresh()
    #expect(busy.model.selectAndDownloadApple("de-DE") == .refusedDuringMeeting)
    #expect(busy.settings.meetingLiveWordsLanguage == "de-DE", "the choice is still saved")
    #expect(busy.mac.installCalls.isEmpty, "nothing downloads during a meeting")
  }

  @Test("#5282: a full kept list blocks only a new language, and Remove from meetings frees it")
  func keptListAndRemove() async throws {
    let rig = Rig(claimsMaximum: 2)  // limit 1
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    await rig.model.refresh()
    #expect(rig.model.selectAndDownloadApple("fr-FR") == .started)
    await rig.model.appleDownloadTask?.value
    await rig.model.refresh()
    #expect(rig.model.appleKept.map(\.tag) == ["fr-FR"])
    #expect(rig.model.appleKeepLimit == 1)
    #expect(rig.model.appleKeptListBlocks("de-DE"), "a new language waits for room")
    #expect(!rig.model.appleKeptListBlocks("fr-FR"), "a kept language is never blocked")
    #expect(rig.model.selectAndDownloadApple("de-DE") == .notNeeded)
    #expect(rig.mac.installCalls == ["fr-FR"], "no download refused by the limit was started")
    for _ in 0..<50 where rig.model.selectedLanguage != "de-DE" { await rig.model.refresh() }
    #expect(
      rig.model.downloadRefusal == LivePreviewSettingsCopy.meetingKeptFull,
      "the row says why instead of offering a Download that is refused")
    rig.settings.commitMeetingLiveWordsChoice(engine: .apple, language: "fr-FR")
    await rig.model.refresh()

    rig.model.askToRemoveApplePack("fr-FR")
    #expect(rig.model.appleRemoveConfirming == "fr-FR", "Remove asks first")
    rig.model.removeApplePack("fr-FR")
    await rig.model.appleRemoveTask?.value
    #expect(rig.model.appleKept.isEmpty)
    #expect(!rig.model.appleKeptListBlocks("de-DE"))
    #expect(rig.model.appleRemoveNotice == nil)
  }

  // MARK: - The shown card follows a choice saved elsewhere

  @Test("an open Live words card shows the choice a meeting Start saves while Settings stays open")
  func openRowFollowsAChoiceStartSaves() async throws {
    let rig = Rig(dictation: .locked("de"))  // German is not ready yet: nothing is saved
    let host = NSHostingView(rootView: MeetingLiveWordsCard().environment(rig.model).environment(rig.settings))
    host.frame = CGRect(x: 0, y: 0, width: 700, height: 200)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }

    // deadline-fallback: a hang guard; each wait ends on the row's own state.
    func waitFor(_ done: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(10)
      while !done(), ContinuousClock.now < deadline {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
      }
    }
    try await waitFor { rig.model.snapshot != nil }
    try #require(rig.model.snapshot != nil, "the row read the stored choice on appear")
    try #require(rig.model.selectedEngine == nil, "nothing ready, nothing saved")

    // German becomes ready, then a meeting Start saves the first guess through the shared
    // initializer, as MeetingCoordinator does, with Settings still open.
    rig.mac.lock.withLock { rig.mac.installed.append("de-DE") }
    _ = await rig.choice.materializeIfUnset()
    #expect(rig.settings.meetingLiveWordsEngine == .apple)

    try await waitFor { rig.model.selectedEngine == .apple }
    #expect(rig.model.selectedEngine == .apple, "the open row shows the engine Start saved")
    #expect(rig.model.selectedLanguage == "de-DE", "and its language")
  }
}

/// A row model for rendering Settings in tests: a fixed inventory, no installer, no transfer.
extension MeetingLiveWordsRowModel {
  @MainActor
  static func renderFixture(
    settings: SettingsManager, appleAvailable: Bool = true,
    appleTags: [String] = ["de-DE", "en-US"]
  ) -> MeetingLiveWordsRowModel {
    let inventory = MeetingLiveWordsChoice.Inventory(
      appleAvailable: appleAvailable, appleSupportedTags: appleAvailable ? appleTags : [],
      appleInstalledTags: appleAvailable ? ["en-US"] : [], universalInstalled: false,
      universalCodes: ["de", "en"])
    let choice = MeetingLiveWordsChoice.Initializer(
      environment: .init(
        settings: settings, inventory: { inventory },
        appleEquivalent: { ["de": "de-DE", "en": "en-US"][MeetingLiveWordsChoice.baseCode($0)] }))
    return MeetingLiveWordsRowModel(
      environment: .init(
        choice: choice, settings: settings, isMeetingActive: { false },
        appleCatalog: ApplePackCatalog(
          dependencies: .init(supportedTags: { [] }, installedTags: { [] }, install: { _ in }),
          claims: LocaleClaims(
            keptStore: .ephemeral(),
            inventory: LocaleInventory(
              reserved: { [] }, reserve: { _ in false }, release: { _ in false },
              maximumReserved: { 0 }), copies: .alone)),
        universalState: { nil }, startUniversalDownload: { true }, universalDownloadRefused: { false },
        cancelUniversalDownload: {}))
  }
}
