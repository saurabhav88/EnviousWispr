import AppKit
import EnviousWisprContacts
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLlamaEngine
import EnviousWisprLocalPolish
import EnviousWisprModelDelivery
@testable import EnviousWisprPostProcessing
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices
import EnviousWisprAppKitTestSupport

/// The `learnFromEdits` setting (#996 §3.9): ON by default, written to the store
/// only when the key is absent, and an explicit choice survives reconstruction
/// in both directions.
@MainActor
@Suite("Learn-from-edits setting (#996)", .tags(.productOutcome))
struct LearnFromEditsSettingTests {

  private static func freshSuite() -> UserDefaults {
    let name = "ew.learn.settings.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test(
    "a fresh install is ON, and the absent key is written so a later default flip cannot change it")
  func absentKeyIsWrittenOn() {
    let suite = Self.freshSuite()
    #expect(suite.object(forKey: "learnFromEdits") == nil, "precondition: absent")
    let settings = SettingsManager(defaults: suite)
    #expect(settings.learnFromEdits)
    #expect(suite.object(forKey: "learnFromEdits") as? Bool == true)
  }

  @Test("an explicit OFF survives reconstruction and is never rewritten to the default")
  func explicitFalseSurvives() {
    let suite = Self.freshSuite()
    suite.set(false, forKey: "learnFromEdits")
    #expect(SettingsManager(defaults: suite).learnFromEdits == false)
    #expect(suite.object(forKey: "learnFromEdits") as? Bool == false)
    let settings = SettingsManager(defaults: suite)
    settings.learnFromEdits = true
    #expect(SettingsManager(defaults: suite).learnFromEdits)
  }

  @Test("an explicit ON stays ON, and turning it off persists and fires the change key")
  func explicitTrueAndChange() {
    let suite = Self.freshSuite()
    suite.set(true, forKey: "learnFromEdits")
    let settings = SettingsManager(defaults: suite)
    #expect(settings.learnFromEdits)
    var changed: [SettingsManager.SettingKey] = []
    settings.onChange = { changed.append($0) }
    settings.learnFromEdits = false
    #expect(changed == [.learnFromEdits])
    #expect(SettingsManager(defaults: suite).learnFromEdits == false)
  }

  @Test("learned fixes default on and keep their saved choice when learning or Dictionary changes")
  func learnedFixingChoiceIsIndependent() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.fixLearnedWords == true)

    var changed: [SettingsManager.SettingKey] = []
    settings.onChange = { changed.append($0) }
    settings.fixLearnedWords = false
    #expect(changed == [.fixLearnedWords])

    settings.learnFromEdits = false
    settings.wordCorrectionEnabled = false
    settings.wordCorrectionEnabled = true

    let restored = SettingsManager(defaults: suite)
    #expect(restored.fixLearnedWords == false)
    #expect(restored.learnFromEdits == false)
    #expect(restored.wordCorrectionEnabled == true)
  }

  @Test("the key is unified across builds")
  func inUnifiedKeySet() {
    #expect(SettingsManager.unifiedDefaultsKeys.contains("learnFromEdits"))
    #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == "learnFromEdits" }.count == 1)
  }
}

// MARK: - Learning row

@Suite("Self-Learning Dictionary row (#996 §3.9)", .tags(.productOutcome))
struct LearnFromEditsRowTests {

  @Test("an arm enables the row with no reason line; each unavailable reason disables it with its own line")
  func mappings() {
    let rules = LearnFromEditsSettingsPresentation(selection: .arm(.rules))
    #expect(rules.isEnabled && rules.secondaryLine == nil)
    let afm = LearnFromEditsSettingsPresentation(selection: .arm(.afm))
    #expect(afm.isEnabled && afm.secondaryLine == nil)
    let none = LearnFromEditsSettingsPresentation(selection: .unavailable(.noQualifiedArm))
    #expect(!none.isEnabled && none.secondaryLine == "Not available on this version of macOS yet")
    let off = LearnFromEditsSettingsPresentation(selection: .unavailable(.afmUnavailableNoRulesFallback))
    #expect(
      off.isEnabled == false
        && off.secondaryLine == "Apple Intelligence isn't available for suggestions on this Mac")
    #expect(LearnFromEditsSettingsPresentation.unwired == none, "before wiring the row is disabled")
    let classifier = LearnFromEditsSettingsPresentation(selection: .arm(.classifier), judge: .ready)
    #expect(classifier.isEnabled && classifier.secondaryLine == nil && classifier.action == nil)
    // #5006: the status word is decided with the state.
    #expect([rules, afm, classifier].allSatisfy { $0.readiness == .ready })
    #expect(none.readiness == .notAvailable && off.readiness == .notAvailable)
    #expect(LearnFromEditsSettingsPresentation(selection: .unavailable(.noQualifiedArm), judge: .downloadedNotLoaded).readiness == .ready)
  }

  @Test("#996 phase D: every delivered-judge phase disables the row with its own line and its one action, and a ready judge on an unqualified macOS still says so")
  @MainActor func deliveryPhases() {
    typealias P = LearnFromEditsSettingsPresentation
    let none: CorrectionJudgeArmSelection = .unavailable(.noQualifiedArm)
    let table: [(P.JudgePhase, String, P.Action?)] = [
      (.notInstalled, "The correction model is not downloaded yet", .download),
      (.downloading(fractionCompleted: 0.5, bytesWritten: 161_405_824, totalBytes: 322_811_647),
       "Downloading the correction model (154 of 308 MB)", .cancel),
      (.verifying, "Checking the correction model", nil),
      (.loading, "Loading the correction model", nil),
      (.cancelled, "The download was cancelled", .download),
      (.deliveryFailed, "The correction model could not be downloaded", .download),
      (.loadFailed, "The correction model could not be loaded", .retryLoad),
      (.identityMismatch, "The downloaded correction model is not the one this version was tested with", .removeAndDownload),
      (.pausedByKillSwitch, "Model downloads are paused by Envious Labs", nil),
      (.waitingForOnboarding, "The correction model downloads after setup finishes", nil),
      (.waitingForSpeechModel, "The correction model downloads after the speech model", nil),
      (.debugLoading, "Loading the test judge from the UAT door", nil),
      (.debugFailed, "The test judge from the UAT door failed to load", nil),
      (.removalFailed, "The correction model could not be fully removed", .removeAndDownload),
      (.ready, "Not available on this version of macOS yet", nil),
      (.none, "Not available on this version of macOS yet", nil),
    ]
    for (phase, line, action) in table {
      let p = P(selection: none, judge: phase)
      #expect(!p.isEnabled, "\(phase)")
      #expect(p.secondaryLine == line, "\(phase)")
      #expect(p.action == action, "\(phase)")
      #expect(p.readiness == ([.ready, .none].contains(phase) ? .notAvailable : .notReady), "\(phase)")
    }
    // A total of zero bytes (size unknown yet) drops the count.
    #expect(P.downloadingLine(written: 0, total: 0) == "Downloading the correction model")
    // The availability object routes each action to its bound closure.
    let availability = LearnFromEditsAvailability(presentation: P(selection: none, judge: .notInstalled))
    var fired: [String] = []
    availability.download = { fired.append("download") }
    availability.cancel = { fired.append("cancel") }
    availability.retryLoad = { fired.append("retry") }
    availability.removeAndDownload = { fired.append("remove") }
    for action in [P.Action.download, .cancel, .retryLoad, .removeAndDownload] { availability.perform(action) }
    #expect(fired == ["download", "cancel", "retry", "remove"])
    availability.publish(P(selection: .arm(.classifier), judge: .ready))
    #expect(availability.presentation.isEnabled)
  }

  @Test("the row is the founder's 2026-09-21 copy, word for word, with the help article behind Learn more")
  func rowCopy() {
    #expect(LearnFromEditsSettingsPresentation.rowTitle == "Learn new words")
    let copy = LearnFromEditsSettingsPresentation.rowCopy
    #expect(
      copy
        == "Automatically detects when you correct a dictation and adds the corrected word to your dictionary. Undo it from the notification, or remove it later in Your Words.")
    #expect(copy.contains("stay on this Mac") == false)
    // The ask-first design is gone (2026-09-21 pivot): the row never points at
    // a Pending tab or at suggestions to review.
    #expect(copy.contains("Pending") == false && copy.contains("suggest") == false)
    // The privacy sentences moved to the article; the row must not half-carry them.
    #expect(copy.contains("Envious Labs") == false)
    #expect(LearnFromEditsSettingsPresentation.learnMoreLabel == "Learn more")
    let url = URL(string: LearnFromEditsSettingsPresentation.learnMoreURL)
    #expect(url?.host() == "enviouswispr.com")
    #expect(url?.path() == "/help/self-learning-dictionary/")
  }

  @Test("the Learning row renders enabled and disabled without a Contacts coordinator crash")
  @MainActor func learningRowRenders() async throws {
    func host<V: View>(_ view: V) -> NSHostingView<AnyView> {
      let host = NSHostingView(rootView: AnyView(view.frame(width: 640)))
      host.layoutSubtreeIfNeeded()
      return host
    }
    let name = "ew.learn.row.settings.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: defaults)
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-learning-row-\(UUID().uuidString)", isDirectory: true)
    // The default provider only wraps a `CNContactStore`; nothing here asks it
    // for access, so no permission prompt and no Contacts read.
    let words = CustomWordsCoordinator(
      manager: CustomWordsManager(fileURL: dir.appendingPathComponent("custom-words.json")))
    let contacts = ContactsImportCoordinator(
      customWords: words,
      stateStore: ImportedContactsStateStore(
        fileURL: dir.appendingPathComponent("imported-contacts-state.json")))
    // #3105: the row also reads the learned-word check's eligibility. No
    // manifest and no server binary, so it reports the check as unavailable.
    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/EnviousWispr/Resources")
    let checker = LearnedWordCheckerEligibility(
      delivery: ModelDeliveryHome(
        engineMutationScope: .live(
          tryBegin: { true }, end: { true }, wake: {}, onRefused: { _ in }),
        manifestBundle: try #require(Bundle(url: resources)),
        appSupportOverride: dir.appendingPathComponent("delivery", isDirectory: true)),
      engines: [
        .egOne(.full): .init(
          base: nil, promptTemplateID: nil,
          runtime: LocalPolishRuntime(
            manifest: nil, serverBinaryURL: nil, delivery: nil,
            engine: TestLocalPolishEngine()),
          debugThreshold: nil)
      ])
    let enabled = host(
      SelfLearningSection().environment(settings).environment(contacts).environment(checker)
        .environment(words)
        .environment(LearnFromEditsAvailability(presentation: LearnFromEditsSettingsPresentation(selection: .arm(.rules)))))
    let disabled = host(
      SelfLearningSection().environment(settings).environment(contacts).environment(checker)
        .environment(words)
        .environment(LearnFromEditsAvailability(presentation: .unwired)))
    #expect(enabled.fittingSize.height > 0)
    #expect(disabled.fittingSize.height >= enabled.fittingSize.height, "the reason line replaces the available status")

    // #3975 §3.4: the learning memory row appears only while the memory holds
    // something, and Forget clears it from the same place. The mutations go
    // straight to the memory, as Undo and the watcher do, with no manual
    // refresh: an open tab follows them.
    let key = CorrectionPairKey.make(original: "kumala", corrected: "Kwmala")
    // The hosted views follow the memory live now, so take the height before it changes.
    let heightWithoutMemory = enabled.fittingSize.height
    await words.learnMemory.recordJudgeRefusal(key)
    #expect(words.learnMemoryStored && words.learnMemoryBlockedCount == 0)
    await words.learnMemory.recordUndo(key)
    await words.learnMemory.recordUndo(key)
    #expect(words.learnMemoryStored && words.learnMemoryBlockedCount == 1)
    let withMemory = host(
      SelfLearningSection().environment(settings).environment(contacts).environment(checker)
        .environment(words)
        .environment(LearnFromEditsAvailability(presentation: LearnFromEditsSettingsPresentation(selection: .arm(.rules)))))
    #expect(withMemory.fittingSize.height > heightWithoutMemory, "the memory row adds a line")
    await words.forgetLearnMemory().result()
    #expect(!words.learnMemoryStored && words.learnMemoryBlockedCount == 0)
    #expect(!words.learnMemoryForgetFailed)
    #expect(
      !FileManager.default.fileExists(atPath: dir.appendingPathComponent(LearnMemory.fileName).path))
    #expect(
      [0, 1, 5].map(LearnFromEditsSettingsPresentation.blockedCount) == ["0 blocked", "1 blocked", "5 blocked"])
  }

  // MARK: Blocked words window (#4930 phase 6)

  /// The window's three memory actions, each answered when the test completes its receipt.
  @MainActor private final class ScriptedBlockedWords: BlockedWordsActions {
    typealias Receipt = SerialCommandDrain.Receipt
    var blockedPairs: [LearnMemory.BlockedPair] = []
    var unblocks: [Receipt<CustomWordsCoordinator.UnblockResult>] = []
    var forgets: [Receipt<Bool>] = []
    var undos = 0
    func unblock(_ pair: LearnMemory.BlockedPair) -> Receipt<CustomWordsCoordinator.UnblockResult> {
      unblocks.append(Receipt())
      return unblocks[unblocks.count - 1]
    }
    func undoUnblock(_ token: LearnMemory.UnblockToken) -> Receipt<
      CustomWordsCoordinator.UndoUnblockResult
    > {
      undos += 1
      return Receipt()
    }
    func forgetLearnMemory() -> Receipt<Bool> {
      forgets.append(Receipt())
      return forgets[forgets.count - 1]
    }
    func canUndoUnblock(_ token: LearnMemory.UnblockToken) -> Bool { true }
  }

  @Test("a Remove answered after Forget was clicked offers no Undo; a Remove with no Forget does")
  @MainActor func lateRemoveAnswerAfterForgetOffersNoUndo() async {
    let store = ScriptedBlockedWords()
    let model = BlockedWordsModel(store: store)
    let pair = LearnMemory.BlockedPair(key: "k", heard: "senate", fixed: "CENIT")
    let entry = LearnMemory.Entry(judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: Date())
    let token = LearnMemory.UnblockToken(key: "k", entry: entry, fileID: UUID())

    model.remove(pair, next: nil)
    store.unblocks[0].complete(.removed(token))
    #expect(await waitUntil { !model.isBusy })
    #expect(model.undoToken == token, "control: an answered Remove offers its Undo")

    model.remove(pair, next: nil)
    model.forgetAll()
    store.forgets[0].complete(true)
    #expect(await waitUntil { !model.isForgetting })
    store.unblocks[1].complete(.removed(token))
    #expect(await waitUntil { !model.isBusy })
    #expect(model.undoToken == nil, "Forget cleared the Undo and the late answer offered none")
  }

  @Test("while Forget is pending, Remove and Undo are refused")
  @MainActor func removeAndUndoWaitForForget() async {
    let store = ScriptedBlockedWords()
    let model = BlockedWordsModel(store: store)
    let pair = LearnMemory.BlockedPair(key: "k", heard: "senate", fixed: "CENIT")
    let entry = LearnMemory.Entry(judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: Date())
    model.remove(pair, next: nil)
    store.unblocks[0].complete(.removed(LearnMemory.UnblockToken(key: "k", entry: entry, fileID: UUID())))
    #expect(await waitUntil { !model.isBusy })
    model.forgetAll()
    model.remove(pair, next: nil)
    model.undo()
    #expect(store.unblocks.count == 1 && store.undos == 0, "neither was admitted behind Forget")
  }
}

// MARK: - Dictionary tabs

/// The Pending tab left with the ask-first design (#996, 2026-09-21 pivot); #5007
/// moved the tabs to the top strip and split Learn from... into Self-Learning and
/// Contacts, with Help in place of Quick Add.
@Suite("Dictionary tabs: five, in order (#5007)", .tags(.driftGuard))
struct DictionaryTabTests {
  @Test("five tabs, in order; every tab has a label, an icon, a search description and a map id")
  func fiveTabs() {
    #expect(DictionaryTab.allCases == [.yourWords, .vocabularyPacks, .selfLearning, .contacts, .help])
    #expect(
      DictionaryTab.allCases.map(\.label)
        == ["Your Words", "Vocabulary Packs", "Self-Learning", "Contacts", "Help"])
    #expect(
      DictionaryTab.allCases.map(\.rawValue)
        == ["yourWords", "vocabularyPacks", "selfLearning", "contacts", "help"],
      "the raw values are what analytics receives")
    for tab in DictionaryTab.allCases {
      #expect(!tab.icon.isEmpty, "\(tab)")
      #expect(!String(localized: tab.searchDescriptionResource).isEmpty, "\(tab)")
      #expect(SettingsMap.node(tab.mapID).dictionaryTab == tab, "\(tab)")
    }
  }

  @Test("Enable Dictionary off: one paused line on every tab but Help")
  func pausedLines() {
    for tab in DictionaryTab.allCases {
      #expect((DictionaryPausedNotice.text(for: tab) == nil) == (tab == .help), "\(tab)")
    }
  }
}
