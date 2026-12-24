#if DEBUG
  import EnviousWisprCore
  import EnviousWisprNoteApps
  import EnviousWisprStorage
  import Foundation

  /// #5652: the notes apps through the DEBUG control door. Setup goes through
  /// `NoteAppsModel.save` and every send through `MeetingNoteSender`, and each reply is read
  /// back from them. No reply holds note text or a meeting title; folder and page names and ids,
  /// note ids, client names and mail domains only with `paths: true`.
  ///
  /// Obsidian is set up here; Apple Notes and Notion are set up in their windows, where macOS or
  /// Notion asks the user. The door never signs in, asks for a permission or makes a folder.
  /// A `folder` is a relative path in the Obsidian vault, and for Apple Notes and Notion the shown
  /// name of one folder or page that the app lists.
  extension DevControlMeetings {
    /// What `meeting.sent.act` can ask, one per `MeetingNoteSender` call.
    enum NoteAction: String, CaseIterable {
      case update, keepTheirs, replaceTheirs, undo, confirmRemove, keepNote, cancel, tryNow
      case sendAgain, confirmSendAgain, closeUnclear, sendWithoutTranscript, open
    }

    private static let partNames = ["summary", "ownNotes", "transcript"]
    /// 50 ms each: how long a saved transcript row may take to be read.
    private static let contentPolls = 60

    // MARK: - Setup

    /// `{paths?}`: what is set up for each app, the clients and everyone else.
    func noteAppsGet(_ args: [String: Any]) -> Result {
      guard Set(args.keys).isSubset(of: ["paths"]) else {
        return .failure(.badArgs, "meeting.noteApps.get takes paths only")
      }
      guard let paths = Self.flag(args, "paths") else {
        return .failure(.badArgs, "paths must be a JSON boolean")
      }
      guard let model = sources.noteApps?() else { return unwiredResult }
      return .ok(Self.setupReply(model, paths: paths))
    }

    /// `{app: "obsidian", on: true, vault, folder?, parts?}`, `{app, on: true, parts?}` for an
    /// Apple Notes or Notion that was set up in its window, or `{app, on: false}`. Another vault
    /// takes the client folders with it, as the setup sheet does. Turning off keeps the rest. With
    /// `client` or `everyoneElse` it changes only that.
    func noteAppsSet(_ args: [String: Any]) async -> Result {
      if args["client"] != nil { return await clientSet(args) }
      if args["everyoneElse"] != nil { return everyoneElseSet(args) }
      guard Set(args.keys).isSubset(of: ["app", "on", "vault", "folder", "parts"]) else {
        return .failure(.badArgs, "meeting.noteApps.set takes app, on, vault, folder and parts")
      }
      guard let app = Self.app(args["app"]) else {
        return .failure(.badArgs, "app must be a NoteApp name")
      }
      guard let raw = args["on"], let on = DevControlSettings.Codec.bool(raw) else {
        return .failure(.badArgs, "on must be a JSON boolean")
      }
      var vaultFolder: URL?
      var folder: String?
      var parts: NoteParts?
      if on {
        switch app {
        case .obsidian:
          guard let path = args["vault"] as? String, path.hasPrefix("/") else {
            return .failure(.badArgs, "vault must be an absolute folder path")
          }
          vaultFolder = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
          if let value = args["folder"] {
            guard let name = Self.folderText(value, for: app) else { return Self.badFolder(app) }
            folder = name
          }
        case .notion, .appleNotes:
          guard args["vault"] == nil, args["folder"] == nil else {
            return .failure(.badArgs, "\(app.rawValue) takes parts only")
          }
        }
        if let value = args["parts"] {
          guard let chosen = Self.parts(value) else { return Self.badParts }
          parts = chosen
        }
      } else if args["vault"] != nil || args["folder"] != nil || args["parts"] != nil {
        return .failure(.badArgs, "on: false takes app only")
      }
      var vault: ObsidianVault?
      if let vaultFolder {
        switch await ObsidianVaults().look(at: vaultFolder) {
        case .vault(let there): vault = there
        case .notAVault: return .failure(.badValue, "that folder is not an Obsidian vault")
        case .noAnswer: return .failure(.rejected, "the disk of that folder does not answer")
        }
      }
      guard let model = sources.noteApps?() else { return unwiredResult }
      guard model.state != .readOnly else { return Self.setupReadOnly }
      switch app {
      case .obsidian: break
      case .notion, .appleNotes:
        guard !on || model.setup[app] != nil else {
          return .failure(.rejected, "set up that app in its window first")
        }
      }
      let saved = model.save { [vault] setup in
        guard on else {
          setup[app]?.isOn = false
          return
        }
        // Only the vault of Obsidian gives a new Meetings folder.
        if let vault {
          let before = setup[app]
          setup.useVault(vault)
          var name = folder
          if name == nil, case .obsidian(_, _, let current)? = before?.meetings { name = current }
          let meetings = NotePlace.folder(name ?? "Meetings", in: vault)
          if setup[app] == nil {
            setup[app] = .init(isOn: true, parts: NoteParts(), meetings: meetings)
          } else {
            setup[app]?.meetings = meetings
          }
        }
        setup[app]?.isOn = true
        if let parts { setup[app]?.parts = parts }
      }
      guard saved else { return Self.setupNotSaved }
      return .ok(Self.setupReply(model, paths: false))
    }

    /// `{app, paths?}`: how many folders or pages the app offers near its saved Meetings place,
    /// with `paths: true` also their shown names.
    func noteAppsPlaces(_ args: [String: Any]) async -> Result {
      guard Set(args.keys).isSubset(of: ["app", "paths"]) else {
        return .failure(.badArgs, "meeting.noteApps.places takes app and paths")
      }
      guard let app = Self.app(args["app"]) else {
        return .failure(.badArgs, "app must be a NoteApp name")
      }
      guard let paths = Self.flag(args, "paths") else {
        return .failure(.badArgs, "paths must be a JSON boolean")
      }
      guard let model = sources.noteApps?(), let sender = sources.coordinator()?.noteSender else {
        return unwiredResult
      }
      guard let meetings = model.setup[app]?.meetings else { return Self.notSetUp }
      switch await sender.places(near: meetings) {
      case .failure(let reason): return .failure(.rejected, reason.rawValue)
      case .success(let places):
        var reply: [String: Any] = ["app": app.rawValue, "count": places.count]
        if paths { reply["names"] = places.map { $0.displayName(among: places) } }
        return .ok(reply)
      }
    }

    /// `{client: "add", name, domains, app, folder?}`, `{client: "switch", id, on}` or
    /// `{client: "remove", id}`. A new client starts with its switch off.
    private func clientSet(_ args: [String: Any]) async -> Result {
      let keys: Set<String>
      switch args["client"] as? String {
      case "add": keys = ["client", "name", "domains", "app", "folder"]
      case "switch": keys = ["client", "id", "on"]
      case "remove": keys = ["client", "id"]
      default: return .failure(.badArgs, "client must be add, switch or remove")
      }
      guard Set(args.keys).isSubset(of: keys) else {
        return .failure(
          .badArgs, "this client command takes \(keys.sorted().joined(separator: ", "))")
      }
      guard keys.contains("id") else { return await clientAdd(args) }
      guard let id = (args["id"] as? String).flatMap(UUID.init(uuidString:)) else {
        return .failure(.badArgs, "id must be a client id")
      }
      let on = args["on"].flatMap(DevControlSettings.Codec.bool)
      if keys.contains("on"), on == nil {
        return .failure(.badArgs, "on must be a JSON boolean")
      }
      return changeSetup { model in
        guard let client = model.setup.clients.first(where: { $0.id == id }) else {
          return .failure(.notFound, "no client has that id")
        }
        guard let on else { return model.removeClient(id) ? nil : Self.setupNotSaved }
        // A second "on" keeps the date of the first.
        guard on != (client.automaticSince != nil) else { return nil }
        return model.setAutomatic(on, client: id) ? nil : Self.setupNotSaved
      }
    }

    private func clientAdd(_ args: [String: Any]) async -> Result {
      guard let app = Self.app(args["app"]) else {
        return .failure(.badArgs, "app must be a NoteApp name")
      }
      guard let name = args["name"] as? String, name.contains(where: { !$0.isWhitespace }) else {
        return .failure(.badArgs, "name must not be empty")
      }
      guard let domains = args["domains"] as? [String], !domains.isEmpty,
        domains.allSatisfy(Self.isDomain)
      else { return .failure(.badArgs, "domains must be a list of mail domains, at least one") }
      var folder: String?
      if let value = args["folder"] {
        guard let text = Self.folderText(value, for: app) else { return Self.badFolder(app) }
        folder = text
      }
      guard let model = sources.noteApps?() else { return unwiredResult }
      guard model.state != .readOnly else { return Self.setupReadOnly }
      guard let meetings = model.setup[app]?.meetings else { return Self.notSetUp }
      var place = meetings
      if let folder {
        guard let sender = sources.coordinator()?.noteSender else { return unwiredResult }
        switch await Self.place(folder, near: meetings, from: sender) {
        case .failure(let result): return result
        case .success(let chosen): place = chosen
        }
      }
      return changeSetup { model in
        model.addClient(name: name, domains: domains, place: place) ? nil : Self.setupNotSaved
      }
    }

    /// `{everyoneElse: true, app}` or `{everyoneElse: false}`. Unlike the switch in the tab it does
    /// not make the Meetings folder.
    private func everyoneElseSet(_ args: [String: Any]) -> Result {
      guard Set(args.keys).isSubset(of: ["everyoneElse", "app"]) else {
        return .failure(.badArgs, "everyoneElse takes app only")
      }
      guard let on = args["everyoneElse"].flatMap(DevControlSettings.Codec.bool) else {
        return .failure(.badArgs, "everyoneElse must be a JSON boolean")
      }
      guard on else {
        guard args["app"] == nil else {
          return .failure(.badArgs, "everyoneElse: false takes no app")
        }
        return changeSetup { $0.turnOffEveryoneElse() ? nil : Self.setupNotSaved }
      }
      guard let app = Self.app(args["app"]) else {
        return .failure(.badArgs, "app must be a NoteApp name")
      }
      return changeSetup { model in
        guard model.setup[app]?.isOn == true else {
          return .failure(.rejected, "that app is not on")
        }
        guard model.setup.everyoneElse?.app != app else { return nil }
        return model.turnOnEveryoneElse(app: app) ? nil : Self.setupNotSaved
      }
    }

    /// Runs one change of the setup; nil from `change` means that it is saved.
    private func changeSetup(_ change: (NoteAppsModel) -> Result?) -> Result {
      guard let model = sources.noteApps?() else { return unwiredResult }
      guard model.state != .readOnly else { return Self.setupReadOnly }
      return change(model) ?? .ok(Self.setupReply(model, paths: false))
    }

    // MARK: - Send and read

    /// `{meetingID, app, folder?, parts?}`: Send. The sender decides whether it applies, so
    /// `changed` says whether anything we can read moved.
    func send(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID", "app", "folder", "parts"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let app = Self.app(args["app"]) else {
        return .failure(.badArgs, "app must be a NoteApp name")
      }
      var folder: String?
      if let value = args["folder"] {
        guard let text = Self.folderText(value, for: app) else { return Self.badFolder(app) }
        folder = text
      }
      var parts: NoteParts?
      if let value = args["parts"] {
        guard let chosen = Self.parts(value) else { return Self.badParts }
        parts = chosen
      }
      let owners: NoteOwners
      switch noteOwners(meetingID) {
      case .failure(let result): return result
      case .success(let found): owners = found
      }
      guard let model = sources.noteApps?() else { return unwiredResult }
      await settle(meetingID, owners)
      guard let setup = model.setup[app] else { return Self.notSetUp }
      var place = setup.meetings
      if let folder {
        switch await Self.place(folder, near: place, from: owners.sender) {
        case .failure(let result): return result
        case .success(let chosen): place = chosen
        }
      }
      let reply = await asked(meetingID, app, owners, paths: false) {
        owners.sender.send(meetingID, app: app, place: place, parts: parts ?? setup.parts)
      }
      return .ok(reply)
    }

    /// `{meetingID, app?, paths?}`: the menu state, the lines and our record, per app, and what
    /// the send pop-up suggests.
    func sentGet(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID", "app", "paths"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      var apps = NoteApp.allCases
      if let value = args["app"] {
        guard let app = Self.app(value) else {
          return .failure(.badArgs, "app must be a NoteApp name")
        }
        apps = [app]
      }
      guard let paths = Self.flag(args, "paths") else {
        return .failure(.badArgs, "paths must be a JSON boolean")
      }
      switch noteOwners(meetingID) {
      case .failure(let result): return result
      case .success(let owners):
        await settle(meetingID, owners)
        var reply = await sentReply(meetingID, apps, owners, paths: paths)
        reply["suggestion"] = Self.encode(
          MeetingSendSuggestion(for: meetingID, from: owners.coordinator.sendRules), paths: paths)
        return .ok(reply)
      }
    }

    /// `{meetingID, app, action, paths?}`: one button of the page or item of the menu. The
    /// sender decides whether it applies; `changed` says whether anything we can read moved.
    func sentAct(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID", "app", "action", "paths"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let app = Self.app(args["app"]) else {
        return .failure(.badArgs, "app must be a NoteApp name")
      }
      guard let raw = args["action"] as? String, let action = NoteAction(rawValue: raw) else {
        let names = NoteAction.allCases.map(\.rawValue).joined(separator: ", ")
        return .failure(.badArgs, "action must be one of: \(names)")
      }
      guard let paths = Self.flag(args, "paths") else {
        return .failure(.badArgs, "paths must be a JSON boolean")
      }
      let owners: NoteOwners
      switch noteOwners(meetingID) {
      case .failure(let result): return result
      case .success(let found): owners = found
      }
      await settle(meetingID, owners)
      let sender = owners.sender
      var reply = await asked(meetingID, app, owners, paths: paths) {
        switch action {
        case .update: sender.update(meetingID, app)
        case .keepTheirs: sender.keepTheirs(meetingID, app)
        case .replaceTheirs: sender.replaceTheirs(meetingID, app)
        case .undo: sender.undo(meetingID, app)
        case .confirmRemove: sender.confirmRemove(meetingID, app)
        case .keepNote: sender.keepNote(meetingID, app)
        case .cancel: sender.cancel(meetingID, app)
        case .tryNow: sender.tryNow(meetingID, app)
        case .sendAgain: sender.sendAgain(meetingID, app)
        case .confirmSendAgain: sender.confirmSendAgain(meetingID, app)
        case .closeUnclear: sender.closeUnclear(meetingID, app)
        case .sendWithoutTranscript: sender.sendWithoutTranscript(meetingID, app)
        case .open: sender.open(meetingID, app)
        }
      }
      reply["action"] = action.rawValue
      return .ok(reply)
    }

    // MARK: - Owners

    struct NoteOwners {
      let coordinator: MeetingCoordinator
      let sender: MeetingNoteSender
    }

    private enum OwnerLookup {
      case success(NoteOwners)
      case failure(Result)
    }

    private func noteOwners(_ meetingID: UUID) -> OwnerLookup {
      guard let coordinator = sources.coordinator(), let sender = coordinator.noteSender else {
        return .failure(unwiredResult)
      }
      guard let record = coordinator.record(id: meetingID) else {
        return .failure(.failure(.notFound, "no meeting has that id"))
      }
      guard !record.deletionRequested else {
        return .failure(.failure(.rejected, "that meeting is being deleted"))
      }
      return .success(NoteOwners(coordinator: coordinator, sender: sender))
    }

    /// Reads what the meeting page reads, so the sender answers as it does with the page open.
    private func settle(_ meetingID: UUID, _ owners: NoteOwners) async {
      await owners.coordinator.documents.load(meetingID)
      if owners.coordinator.record(id: meetingID)?.state == .ready {
        for _ in 0..<Self.contentPolls where !isContentReady(meetingID, owners.coordinator) {
          try? await Task.sleep(for: .milliseconds(50))
        }
      }
      _ = owners.sender.lines(for: meetingID)
      await owners.sender.waitUntilIdle()
    }

    private func isContentReady(_ meetingID: UUID, _ coordinator: MeetingCoordinator) -> Bool {
      guard let transcripts = sources.transcripts() else { return true }
      return MeetingWiring.noteSource(coordinator, transcripts, meetingID: meetingID) != nil
    }

    // MARK: - Replies

    /// Runs one call on the sender and answers with what it left, and whether that differs.
    private func asked(
      _ meetingID: UUID, _ app: NoteApp, _ owners: NoteOwners, paths: Bool, _ call: () -> Void
    ) async -> [String: Any] {
      let before = await sentReply(meetingID, [app], owners, paths: true)
      call()
      await owners.sender.waitUntilIdle()
      let after = await sentReply(meetingID, [app], owners, paths: true)
      var reply = paths ? after : await sentReply(meetingID, [app], owners, paths: false)
      reply["changed"] = !NSDictionary(dictionary: before).isEqual(to: after)
      return reply
    }

    private func sentReply(
      _ meetingID: UUID, _ apps: [NoteApp], _ owners: NoteOwners, paths: Bool
    ) async -> [String: Any] {
      let load = await owners.coordinator.noteRecords.load(meetingID)
      let recordName: String
      var notes = SentNotes()
      switch load {
      case .loaded(let found):
        recordName = "loaded"
        notes = found
      case .absent: recordName = "absent"
      case .unreadable: recordName = "unreadable"
      case .newerFormat: recordName = "newerFormat"
      }
      let lines = owners.sender.lines(for: meetingID)
      var byApp: [String: Any] = [:]
      for app in apps {
        let note = notes[app]
        let menu = owners.sender.menuState(meetingID, app)
        var entry: [String: Any] = [
          "menu": Self.name(menu),
          "lines": lines.filter { $0.about.app == app }.map { Self.line($0, paths: paths) },
          "pendingPhase": note?.pending?.phase.rawValue as Any? ?? NSNull(),
          "pendingAction": note?.pending?.action.rawValue as Any? ?? NSNull(),
          "receipt": note?.receipt != nil,
          "stopped": note?.stoppedAt != nil,
          "problem": note?.problem?.reason.rawValue as Any? ?? NSNull(),
        ]
        if case .sent(let canUpdate) = menu { entry["canUpdate"] = canUpdate }
        if let receipt = note?.receipt {
          entry["sentAt"] = receipt.sentAt.timeIntervalSince1970
        }
        if paths {
          entry["noteID"] = note?.receipt?.noteID as Any? ?? NSNull()
          let place = owners.sender.place(of: meetingID, app)
          entry["place"] = place.map { Self.encode($0) as Any } ?? NSNull()
        }
        byApp[app.rawValue] = entry
      }
      return ["meetingID": meetingID.uuidString, "record": recordName, "apps": byApp]
    }

    private static func setupReply(_ model: NoteAppsModel, paths: Bool) -> [String: Any] {
      let state: String
      switch model.state {
      case .ready: state = "ready"
      case .needsSetupAgain: state = "needsSetupAgain"
      case .readOnly: state = "readOnly"
      }
      let setup = model.setup
      var apps: [String: Any] = [:]
      for app in NoteApp.allCases {
        let chosen = setup[app]
        var entry: [String: Any] = [
          "setUp": chosen != nil, "on": chosen?.isOn ?? false,
          "parts": chosen.map { names($0.parts) as Any } ?? NSNull(),
        ]
        if paths { entry["meetings"] = chosen.map { encode($0.meetings) as Any } ?? NSNull() }
        apps[app.rawValue] = entry
      }
      return [
        "state": state, "apps": apps, "clientCount": setup.clients.count,
        "clients": setup.clients.map { encode($0, paths: paths) },
        "everyoneElse": setup.everyoneElse?.app.rawValue as Any? ?? NSNull(),
      ]
    }

    private static func encode(
      _ client: NoteAppsSetup.ClientRule, paths: Bool
    ) -> [String: Any] {
      var entry: [String: Any] = [
        "id": client.id.uuidString, "app": client.place.app.rawValue,
        "automatic": client.automaticSince != nil,
        "automaticSince": client.automaticSince?.timeIntervalSince1970 as Any? ?? NSNull(),
      ]
      if paths {
        entry["name"] = client.name
        entry["domains"] = client.domains
        entry["place"] = encode(client.place)
      }
      return entry
    }

    private static func encode(
      _ suggestion: MeetingSendSuggestion, paths: Bool
    ) -> [String: Any] {
      let kind: String
      switch suggestion.who {
      case .client: kind = "client"
      case .interview: kind = "interview"
      case .meetings: kind = "meetings"
      }
      var entry: [String: Any] = ["kind": kind]
      if let client = suggestion.client {
        entry["clientID"] = client.rule?.id.uuidString as Any? ?? NSNull()
        if paths {
          entry["name"] = client.name
          entry["domains"] = client.domains
        }
      }
      return entry
    }

    private static func line(_ line: MeetingNoteSender.Line, paths: Bool) -> [String: Any] {
      var name: String
      var reason: String?
      switch line {
      case .sending: name = "sending"
      case .saved: name = "saved"
      case .changed: name = "changed"
      case .conflict: name = "conflict"
      case .askRemove: name = "askRemove"
      case .cannotSeeChanges: name = "cannotSeeChanges"
      case .waiting: name = "waiting"
      case .notByItself(_, _, let why):
        name = "notByItself"
        reason = Self.name(why)
      case .excerptsOnly: name = "excerptsOnly"
      case .notSent(_, let why):
        name = "notSent"
        reason = why.rawValue
      case .unclear: name = "unclear"
      case .secondCopy: name = "secondCopy"
      case .noteGone: name = "noteGone"
      case .folderGone: name = "folderGone"
      case .vaultGone: name = "vaultGone"
      case .signIn: name = "signIn"
      case .signInUnreadable: name = "signInUnreadable"
      case .placeReadOnly: name = "placeReadOnly"
      case .blockedByAdmin: name = "blockedByAdmin"
      case .permissionRefused: name = "permissionRefused"
      case .noteLocked: name = "noteLocked"
      case .holdsPages: name = "holdsPages"
      case .otherWorkspace: name = "otherWorkspace"
      case .holdsFiles: name = "holdsFiles"
      case .tooLarge: name = "tooLarge"
      case .appChanged: name = "appChanged"
      case .typingNotSaved: name = "typingNotSaved"
      case .failed: name = "failed"
      }
      var body: [String: Any] = [
        "name": name, "action": line.about.action?.rawValue ?? "none",
        "canChoosePlace": line.about.canChoosePlace,
      ]
      if let reason { body["reason"] = reason }
      if paths { body["place"] = line.about.place }
      return body
    }

    private static func name(_ reason: MeetingNoteSender.Line.Reason) -> String {
      switch reason {
      case .declined: return "declined"
      case .twoEvents: return "twoEvents"
      case .severalCompanies: return "severalCompanies"
      case .notConfirmed: return "notConfirmed"
      case .summaryOutOfDate: return "summaryOutOfDate"
      case .calendarOff: return "calendarOff"
      }
    }

    private static func name(_ menu: MeetingNoteSender.MenuState) -> String {
      switch menu {
      case .notSetUp: return "notSetUp"
      case .canSend: return "canSend"
      case .sending: return "sending"
      case .cannotSendNow: return "cannotSendNow"
      case .sent: return "sent"
      case .readOnly: return "readOnly"
      }
    }

    private static func encode(_ place: NotePlace) -> [String: Any] {
      switch place {
      case .obsidian(let vaultPath, _, let folder):
        return ["vaultPath": vaultPath, "folder": folder]
      case .notion(let pageID, let name, _): return ["pageID": pageID, "name": name]
      case .appleNotes(let accountID, let folderID, let name, _):
        return ["accountID": accountID, "folderID": folderID, "name": name]
      }
    }

    private static func names(_ parts: NoteParts) -> [String] {
      zip(partNames, [parts.summary, parts.ownNotes, parts.transcript]).filter(\.1).map(\.0)
    }

    // MARK: - Arguments

    private static var notSetUp: Result {
      .failure(.rejected, "that app is not set up")
    }

    private static var setupReadOnly: Result {
      .failure(.rejected, "a newer version saved the notes apps setup")
    }

    private static var setupNotSaved: Result {
      .failure(.storeFailed, "the notes apps setup was not saved")
    }

    private enum PlaceLookup {
      case success(NotePlace)
      case failure(Result)
    }

    /// The `folder` argument as `app` takes it. Nil: it is not one.
    private static func folderText(_ value: Any, for app: NoteApp) -> String? {
      guard let text = value as? String else { return nil }
      switch app {
      case .obsidian: return isRelativeFolder(text) ? text : nil
      case .notion, .appleNotes: return text
      }
    }

    private static func badFolder(_ app: NoteApp) -> Result {
      switch app {
      case .obsidian: .failure(.badArgs, "folder must be a relative path inside the vault")
      case .notion, .appleNotes:
        .failure(.badArgs, "folder must be the shown name of a folder or page")
      }
    }

    /// Obsidian: another folder of the same vault. Apple Notes and Notion: the one folder or page
    /// that the app lists under that shown name, never a choice between two.
    private static func place(
      _ folder: String, near meetings: NotePlace, from sender: MeetingNoteSender
    ) async -> PlaceLookup {
      switch meetings {
      case .obsidian(let vaultPath, let bookmark, _):
        return .success(.obsidian(vaultPath: vaultPath, bookmark: bookmark, folder: folder))
      case .notion, .appleNotes:
        switch await sender.places(near: meetings) {
        case .failure(let reason):
          return .failure(.failure(.rejected, reason.rawValue))
        case .success(let places):
          let matches = places.filter {
            $0.displayName == folder || $0.displayName(among: places) == folder
          }
          guard let first = matches.first else {
            return .failure(.failure(.notFound, "no folder has that name"))
          }
          guard matches.count == 1 else {
            return .failure(.failure(.rejected, "\(matches.count) folders have that name"))
          }
          return .success(first)
        }
      }
    }

    private static func isDomain(_ text: String) -> Bool {
      let labels = text.split(separator: ".", omittingEmptySubsequences: false)
      return labels.count > 1
        && labels.allSatisfy { label in
          !label.isEmpty && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    private static var badParts: Result {
      .failure(.badArgs, "parts must be a list of summary, ownNotes, transcript, at least one")
    }

    private static func app(_ value: Any?) -> NoteApp? {
      (value as? String).flatMap(NoteApp.init(rawValue:))
    }

    private static func parts(_ value: Any) -> NoteParts? {
      guard let names = value as? [String], !names.isEmpty,
        Set(names).isSubset(of: Set(partNames))
      else { return nil }
      return NoteParts(
        summary: names.contains("summary"), ownNotes: names.contains("ownNotes"),
        transcript: names.contains("transcript"))
    }

    /// An absent flag is false; a value that is not a JSON boolean is nil.
    private static func flag(_ args: [String: Any], _ key: String) -> Bool? {
      guard let raw = args[key] else { return false }
      return DevControlSettings.Codec.bool(raw)
    }

    /// Empty is the vault itself.
    private static func isRelativeFolder(_ folder: String) -> Bool {
      guard !folder.isEmpty else { return true }
      return folder.split(separator: "/", omittingEmptySubsequences: false)
        .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
  }
#endif
