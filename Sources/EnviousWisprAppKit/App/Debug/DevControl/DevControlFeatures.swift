#if DEBUG
  import EnviousWisprAudio
  import EnviousWisprCore
  import EnviousWisprPostProcessing
  import EnviousWisprServices
  import Foundation

  /// Dev control for the features that are not plain settings: snippets, vocabulary packs,
  /// automatic updates, sample pills and Fast Bluetooth Mode.
  ///
  /// It owns no feature logic. Each command makes the call the matching screen control makes,
  /// on the same owner, so a refusal here is the owner's or the screen's own.
  @MainActor
  struct DevControlFeatures {
    typealias Result = DevControlDispatcher.Result

    let snippets: SnippetsCoordinator
    let packs: VocabularyPackManager
    /// The live update coordinator; nil until the updater has started.
    let updates: @MainActor () -> UpdateCoordinator?
    let pills: PillPreviewController
    let bluetooth: FastBluetoothMode

    // MARK: - Snippets

    func snippetsList(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "snippets.list takes no arguments") }
      return .ok([
        "snippets": snippets.snippets.map(Self.project), "keyword": snippets.keyword,
        "storeUnreadable": snippets.storeUnreadable,
      ])
    }

    /// `{trigger, expansion}`. As in the sheet: neither may be blank, the trigger is trimmed and
    /// the expansion is kept exactly as sent.
    func snippetsAdd(_ args: [String: Any]) async -> Result {
      guard Set(args.keys) == ["trigger", "expansion"], let trigger = args["trigger"] as? String,
        let expansion = args["expansion"] as? String
      else { return .failure(.badArgs, "snippets.add takes trigger and expansion, both strings") }
      return await save(id: UUID(), trigger: trigger, expansion: expansion, createdAt: Date())
    }

    /// `{id, trigger?, expansion?}`, at least one of the two.
    func snippetsUpdate(_ args: [String: Any]) async -> Result {
      guard Set(args.keys).isSubset(of: ["id", "trigger", "expansion"]), args.count >= 2,
        args["trigger"].map({ $0 is String }) ?? true,
        args["expansion"].map({ $0 is String }) ?? true
      else {
        return .failure(.badArgs, "snippets.update takes id, and trigger, expansion or both")
      }
      switch existingSnippet(args) {
      case .failure(let result): return result
      case .success(let saved):
        return await save(
          id: saved.id, trigger: args["trigger"] as? String ?? saved.trigger,
          expansion: args["expansion"] as? String ?? saved.expansion, createdAt: saved.createdAt)
      }
    }

    func snippetsRemove(_ args: [String: Any]) async -> Result {
      guard Set(args.keys) == ["id"] else {
        return .failure(.badArgs, "snippets.remove takes id only")
      }
      switch existingSnippet(args) {
      case .failure(let result): return result
      case .success(let saved):
        if case .failed(let message) = await snippets.admitDelete(saved).result() {
          return .failure(.rejected, message)
        }
        return .ok(["removed": saved.id.uuidString])
      }
    }

    /// `{keyword}`: the spoken word before a trigger. Blank restores the default, as the field does.
    func snippetsKeyword(_ args: [String: Any]) async -> Result {
      guard Set(args.keys) == ["keyword"], let keyword = args["keyword"] as? String else {
        return .failure(.badArgs, "snippets.keyword takes keyword only, a string")
      }
      if let receipt = snippets.submitKeyword(keyword), case .failed(let message) = await receipt.result()
      {
        return .failure(.rejected, message)
      }
      return .ok(["keyword": snippets.keyword])
    }

    private enum SnippetLookup {
      case success(Snippet)
      case failure(Result)
    }

    private func existingSnippet(_ args: [String: Any]) -> SnippetLookup {
      guard let id = (args["id"] as? String).flatMap(UUID.init(uuidString:)) else {
        return .failure(.failure(.badArgs, "id must be a UUID string"))
      }
      guard let saved = snippets.snippets.first(where: { $0.id == id }) else {
        return .failure(.failure(.notFound, "no snippet has that id"))
      }
      return .success(saved)
    }

    private func save(id: UUID, trigger: String, expansion: String, createdAt: Date) async -> Result
    {
      let trigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trigger.isEmpty,
        !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return .failure(.checkFailed, "trigger and expansion must not be blank") }
      let snippet = Snippet(
        id: id, trigger: trigger, expansion: expansion, createdAt: createdAt)
      if case .failed(let message) = await snippets.admitSave(snippet).result() {
        return .failure(.rejected, message)
      }
      return .ok(["snippet": Self.project(snippet)])
    }

    private static func project(_ snippet: Snippet) -> [String: Any] {
      [
        "id": snippet.id.uuidString, "trigger": snippet.trigger, "expansion": snippet.expansion,
      ]
    }

    // MARK: - Vocabulary packs

    func packsList(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "packs.list takes no arguments") }
      return .ok(["packs": packs.availablePackIDs.map(project)])
    }

    /// `{pack, enabled}`.
    func packsSet(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["pack", "enabled"], let name = args["pack"] as? String,
        let enabled = args["enabled"].flatMap(DevControlSettings.Codec.bool)
      else { return .failure(.badArgs, "packs.set takes pack (a string) and enabled (a boolean)") }
      guard let id = packs.availablePackIDs.first(where: { $0.rawValue == name }) else {
        return .failure(.notFound, "no such vocabulary pack in this build")
      }
      packs.setEnabled(id, enabled)
      return .ok(project(id))
    }

    private func project(_ id: VocabularyPackID) -> [String: Any] {
      ["pack": id.rawValue, "enabled": packs.isEnabled(id), "words": packs.termCount(id)]
    }

    // MARK: - Automatic updates

    func updatesStatus(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "updates.status takes no arguments") }
      return updatesReply()
    }

    /// `{enabled}`: App Settings > Install updates automatically.
    func updatesSet(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["enabled"],
        let enabled = args["enabled"].flatMap(DevControlSettings.Codec.bool)
      else { return .failure(.badArgs, "updates.set takes enabled only, a boolean") }
      updates()?.setAutomaticallyInstallsUpdates(enabled)
      return updatesReply()
    }

    private func updatesReply() -> Result {
      guard let coordinator = updates() else {
        return .failure(.notWired, "the updater has not started in this build")
      }
      return .ok(["automaticallyInstallsUpdates": coordinator.automaticallyInstallsUpdates])
    }

    // MARK: - Sample pills

    func pillsList(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "pills.list takes no arguments") }
      return .ok([
        "pills": pills.entries.map { ["id": $0.id, "group": $0.group, "title": $0.title] }
      ])
    }

    /// `{id}`: Pill Preview's Play. It refuses while a dictation or a real pill is on screen. The
    /// host can answer later, so `pending` means read `pills.status`.
    func pillsShow(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["id"], let id = args["id"] as? String else {
        return .failure(.badArgs, "pills.show takes id only, a string")
      }
      guard pills.entries.contains(where: { $0.id == id }) else {
        return .failure(.notFound, "no sample pill has that id")
      }
      pills.selectedID = id
      pills.play()
      if case .notShown(let reason) = pills.outcome { return .failure(.checkFailed, reason) }
      return pillsReply()
    }

    func pillsStatus(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "pills.status takes no arguments") }
      return pillsReply()
    }

    /// Clears only this door's or Pill Preview's own sample, never a real pill.
    func pillsDismiss(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "pills.dismiss takes no arguments") }
      pills.dismiss()
      return pillsReply()
    }

    private func pillsReply() -> Result {
      let state: String
      var reason: Any = NSNull()
      switch pills.outcome {
      case .idle: state = "idle"
      case .pending: state = "pending"
      case .shown: state = "shown"
      case .notShown(let why):
        state = "notShown"
        reason = why
      }
      return .ok([
        "id": pills.selectedID, "state": state, "reason": reason,
        "lastEvent": pills.lastEvent ?? NSNull(),
      ])
    }

    // MARK: - Fast Bluetooth Mode

    func bluetoothStatus(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "bluetooth.status takes no arguments") }
      return .ok(bluetoothReply())
    }

    /// `{enabled}`: the Microphone page's switch. On needs the compatible headset in use now, the
    /// check `FastBluetoothMode.set` makes. Off takes the selected headset, also while macOS blocks
    /// it, or the only saved one when it is not selected. Replies never carry a headset's name or id.
    func bluetoothSet(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["enabled"],
        let enabled = args["enabled"].flatMap(DevControlSettings.Codec.bool)
      else { return .failure(.badArgs, "bluetooth.set takes enabled only, a boolean") }
      let saved = bluetooth.settings.fastBluetoothByDeviceUID
      let device: FastBluetoothDevice
      if enabled {
        guard let current = bluetooth.current else {
          return .failure(
            .checkFailed, "no compatible headset is in use (\(statusName)); read bluetooth.status")
        }
        device = current
      } else if saved.isEmpty {
        return .ok(bluetoothReply())
      } else if let input = bluetooth.selectedInput, let name = saved[input.uid] {
        device = FastBluetoothDevice(id: input.uid, name: name)
      } else if saved.count == 1, let only = saved.first {
        device = FastBluetoothDevice(id: only.key, name: only.value)
      } else {
        return .failure(.checkFailed, "several headsets are saved; connect the one to turn off")
      }
      DevControlSettings.attributed(bluetooth.settings) { bluetooth.set(enabled, for: device) }
      return .ok(bluetoothReply())
    }

    private var statusName: String {
      switch bluetooth.status {
      case .checking: return "checking"
      case .unavailable: return "unavailable"
      case .enabled: return "enabled"
      case .available: return "available"
      }
    }

    private func bluetoothReply() -> [String: Any] {
      [
        "shown": bluetooth.isShown, "support": bluetooth.devices.fastBluetoothSupport.rawValue,
        "status": statusName,
        "savedHeadsets": bluetooth.settings.fastBluetoothByDeviceUID.count,
        "prepared": bluetooth.devices.fastBluetoothPrepared,
      ]
    }
  }
#endif
