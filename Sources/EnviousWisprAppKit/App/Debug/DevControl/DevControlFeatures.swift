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

    /// Half of the door's reply limit, so a page always fits with its envelope.
    private static let pageBytes = DevControlDoor.maxFrameBytes / 2

    /// `{offset?}`. A library can be larger than one reply, so a page holds what fits and
    /// `nextOffset` names the next one. An expansion too large for any page is left out and marked.
    func snippetsList(_ args: [String: Any]) async -> Result {
      let offset = DevControlSettings.Codec.exactInteger(args["offset"] ?? 0, Int.self)
      guard Set(args.keys).isSubset(of: ["offset"]), let offset, offset >= 0 else {
        return .failure(.badArgs, "snippets.list takes offset only, an integer from 0")
      }
      if let failure = await refreshSnippets() { return failure }
      let all = snippets.snippets
      var page: [[String: Any]] = []
      var bytes = 0
      for snippet in all.dropFirst(offset) {
        var row = Self.project(snippet)
        var size = Self.encodedBytes(row)
        if size > Self.pageBytes {
          row["expansion"] = NSNull()
          row["expansionOmitted"] = true
          size = Self.encodedBytes(row)
        }
        if !page.isEmpty, bytes + size > Self.pageBytes { break }
        page.append(row)
        bytes += size
      }
      let next = offset + page.count
      return .ok([
        "snippets": page, "total": all.count, "keyword": snippets.keyword,
        "nextOffset": next < all.count ? next as Any : NSNull(),
      ])
    }

    private static func encodedBytes(_ row: [String: Any]) -> Int {
      (try? JSONSerialization.data(withJSONObject: row))?.count ?? pageBytes
    }

    /// Another EnviousWispr copy can write the same file, so every command starts from a fresh
    /// read: an update that keeps a field must keep the saved one, not this app's older copy.
    private func refreshSnippets() async -> Result? {
      switch await snippets.admitRefresh().result() {
      case .verified: return nil
      case .unreadable: return .failure(.storeFailed, "the snippets file cannot be read")
      case .notVerified: return .failure(.busy, "the snippets file is busy; try again")
      }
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
      switch await existingSnippet(args) {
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
      switch await existingSnippet(args) {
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
      if case .failed(let message) = await snippets.admitKeyword(keyword).result() {
        return .failure(.rejected, message)
      }
      return .ok(["keyword": snippets.keyword])
    }

    private enum SnippetLookup {
      case success(Snippet)
      case failure(Result)
    }

    private func existingSnippet(_ args: [String: Any]) async -> SnippetLookup {
      guard let id = (args["id"] as? String).flatMap(UUID.init(uuidString:)) else {
        return .failure(.failure(.badArgs, "id must be a UUID string"))
      }
      if let failure = await refreshSnippets() { return .failure(failure) }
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
      return updatesReply { $0.setAutomaticallyInstallsUpdates(enabled) }
    }

    private func updatesReply(after change: (UpdateCoordinator) -> Void = { _ in }) -> Result {
      guard let coordinator = updates() else {
        return .failure(.notWired, "the updater has not started in this build")
      }
      change(coordinator)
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
        "id": pills.playedID ?? NSNull(), "state": state, "reason": reason,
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
    /// it, and never another saved one. Replies never carry a headset's name or id.
    func bluetoothSet(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["enabled"],
        let enabled = args["enabled"].flatMap(DevControlSettings.Codec.bool)
      else { return .failure(.badArgs, "bluetooth.set takes enabled only, a boolean") }
      let device: FastBluetoothDevice
      if enabled {
        guard let current = bluetooth.current else {
          return .failure(
            .checkFailed, "no compatible headset is in use (\(statusName)); read bluetooth.status")
        }
        device = current
      } else {
        guard let input = bluetooth.selectedInput else {
          return .failure(.checkFailed, "no Bluetooth headset is the microphone in use")
        }
        device = FastBluetoothDevice(id: input.uid, name: input.name)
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
        "kind": bluetooth.devices.fastBluetoothKind.rawValue,
        "status": statusName,
        "savedHeadsets": bluetooth.settings.fastBluetoothByDeviceUID.count,
        "prepared": bluetooth.devices.fastBluetoothPrepared,
      ]
    }
  }
#endif
