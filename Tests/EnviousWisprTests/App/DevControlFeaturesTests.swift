#if DEBUG
  import CoreAudio
  import EnviousWisprAppKitTestSupport
  import EnviousWisprCore
  import EnviousWisprServices
  import Foundation
  import Testing

  @testable import EnviousWisprAppKit
  @testable import EnviousWisprAudio
  @testable import EnviousWisprPostProcessing

  /// Dev control for snippets, packs, updates, sample pills and Fast Bluetooth Mode.
  ///
  /// Harness Contract: agents drive the dev build through these. When this fails, a script
  /// changes the wrong thing or reads a wrong answer. No customer sees it.
  @Suite(.tags(.harnessContract))
  @MainActor
  struct DevControlFeaturesTests {
    private let settings = SettingsManager(defaults: TestDefaults.suite("features-\(UUID())")!)
    private let rig = AudioDeviceListSnapshotTests.Rig([.init(snapshot: Self.headset, gated: false)])

    private static let headset = AudioDeviceSnapshot(
      listReadSucceeded: true,
      devices: [
        .init(
          id: 1, name: "Private Headset", uid: "private-uid", inputChannelCount: 1,
          rawTransport: kAudioDeviceTransportTypeBluetooth)
      ],
      channelsComplete: true, identitiesComplete: true, resolvedAutoDeviceID: 1, defaultDeviceID: 1,
      defaultDeviceTransport: kAudioDeviceTransportTypeBluetooth, defaultInputDeviceUID: "private-uid")

    private func features(busy: Bool = false, snippetsFile: URL? = nil) -> DevControlFeatures {
      let folder = TestTemporaryDirectory.url.appendingPathComponent("features-\(UUID())")
      let overlay = OverlayTestDouble.headlessDirector()
      return DevControlFeatures(
        snippets: SnippetsCoordinator(
          manager: SnippetsManager(
            fileURL: snippetsFile ?? folder.appendingPathComponent("snippets.json"))),
        packs: VocabularyPackManager(
          overridesStore: VocabularyPackOverridesStore(
            fileURL: folder.appendingPathComponent("packs.json")),
          defaults: TestDefaults.suite("features-packs-\(UUID())")!),
        updates: { nil },
        pills: PillPreviewController(
          presenter: overlay, isPipelineBusy: { busy },
          overlayIsEmpty: { overlay.renderModel.state.presentation == nil }),
        bluetooth: FastBluetoothMode(settings: settings, devices: rig.list))
    }

    private func ok(_ result: DevControlDispatcher.Result) throws -> [String: Any] {
      guard case .ok(let reply, _) = result else { throw Refused(result: "\(result)") }
      return reply
    }
    private struct Refused: Error { let result: String }

    private func code(_ result: DevControlDispatcher.Result) -> String? {
      if case .error(let code, _) = result { return code }
      return nil
    }

    @Test("a snippet is added, changed and removed; blank, duplicate and unknown ones are refused")
    func snippets() async throws {
      let door = features()
      await door.snippets.started()
      let added = try ok(
        await door.snippetsAdd(["trigger": " zebra note ", "expansion": " kept \n"]))
      let snippet = try #require(added["snippet"] as? [String: Any])
      #expect(snippet["trigger"] as? String == "zebra note")
      #expect(snippet["expansion"] as? String == " kept \n")
      let id = try #require(snippet["id"] as? String)

      #expect(code(await door.snippetsAdd(["trigger": "x", "expansion": " "])) == "checkFailed")
      #expect(
        code(await door.snippetsAdd(["trigger": "zebra note", "expansion": "b"])) == "rejected")
      #expect(code(await door.snippetsUpdate(["id": id])) == "badArgs")
      #expect(code(await door.snippetsRemove(["id": UUID().uuidString])) == "notFound")

      _ = try ok(await door.snippetsUpdate(["id": id, "expansion": "new"]))
      let saved = try #require(door.snippets.snippets.first { $0.id.uuidString == id })
      #expect(saved.trigger == "zebra note" && saved.expansion == "new")
      _ = try ok(await door.snippetsRemove(["id": id]))
      #expect(!door.snippets.snippets.contains { $0.id.uuidString == id })

      #expect(try ok(await door.snippetsKeyword(["keyword": "summon"]))["keyword"] as? String == "summon")
      #expect(
        try ok(await door.snippetsKeyword(["keyword": ""]))["keyword"] as? String
          == SnippetVocabulary.defaultKeyword)
    }

    @Test("an update keeps text another copy of the app saved, and a big library is paged")
    func snippetsAreFreshAndPaged() async throws {
      let file = TestTemporaryDirectory.url.appendingPathComponent("shared-\(UUID()).json")
      let door = features(snippetsFile: file)
      await door.snippets.started()
      let mine = try #require(door.snippets.snippets.first)
      var edited = mine
      edited.expansion = "saved elsewhere"
      let otherCopy = SnippetsManager(fileURL: file)
      try otherCopy.upsert(edited)
      _ = try ok(await door.snippetsUpdate(["id": mine.id.uuidString, "trigger": "zebra note"]))
      #expect(door.snippets.snippets.first { $0.id == mine.id }?.expansion == "saved elsewhere")

      for index in 0..<3 {
        try otherCopy.upsert(
          Snippet(trigger: "page \(index)", expansion: String(repeating: "x", count: 250_000)))
      }
      var seen = 0
      var offset: Int? = 0
      while let start = offset {
        let page = try ok(await door.snippetsList(["offset": start]))
        seen += (page["snippets"] as? [Any])?.count ?? 0
        offset = page["nextOffset"] as? Int
        #expect(try JSONSerialization.data(withJSONObject: page).count < DevControlDoor.maxFrameBytes)
      }
      #expect(seen == door.snippets.snippets.count && seen > 3)
    }

    @Test("a pack is switched by name; an unknown pack and a stopped updater are refused")
    func packsAndUpdates() throws {
      let door = features()
      #expect(try ok(door.packsSet(["pack": "tech", "enabled": true]))["enabled"] as? Bool == true)
      #expect(door.packs.isEnabled(.tech) && !door.packs.isEnabled(.medical))
      #expect(code(door.packsSet(["pack": "nope", "enabled": true])) == "notFound")
      #expect(code(door.packsSet(["pack": "tech", "enabled": 1])) == "badArgs")
      #expect(code(door.updatesSet(["enabled": true])) == "notWired")
    }

    @Test("a sample pill shows and clears; a dictation refuses it")
    func pills() throws {
      let door = features()
      let id = try #require(door.pills.entries.first { $0.kind == .starParty }?.id)
      #expect(try ok(door.pillsShow(["id": id]))["state"] as? String == "shown")
      door.pills.selectedID = "another"
      #expect(try ok(door.pillsStatus([:]))["id"] as? String == id, "the one that played")
      #expect(try ok(door.pillsDismiss([:]))["state"] as? String != "shown")
      #expect(code(door.pillsShow(["id": "nope"])) == "notFound")
      #expect(code(features(busy: true).pillsShow(["id": id])) == "checkFailed")
    }

    @Test("Fast Bluetooth Mode needs the headset in use, and no reply names it")
    func bluetooth() async throws {
      defer { rig.finish() }
      let door = features()
      #expect(code(door.bluetoothSet(["enabled": true])) == "checkFailed", "no headset in use")
      rig.list.fastBluetoothDevice = Self.headset.displayDevices[0]
      rig.list.requestRefresh()
      try #require(await rig.events.next("applied"))

      let on = try ok(door.bluetoothSet(["enabled": true]))
      #expect(on["status"] as? String == "enabled" && on["savedHeadsets"] as? Int == 1)
      #expect(!"\(on)".lowercased().contains("private"))
      settings.setFastBluetooth(true, for: "other-uid", name: "Other")
      rig.list.fastBluetoothDevice = nil
      _ = try ok(door.bluetoothSet(["enabled": false]))
      _ = try ok(door.bluetoothSet(["enabled": false]))
      #expect(settings.fastBluetoothByDeviceUID == ["other-uid": "Other"], "only the one in use")
    }
  }
#endif
