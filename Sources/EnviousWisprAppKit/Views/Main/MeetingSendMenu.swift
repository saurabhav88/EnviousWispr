import EnviousWisprCore
import Foundation

/// The pop-up that is open on a meeting page (#5652).
struct MeetingSendPopUp: Equatable {
  enum Mode: Equatable {
    /// Send, to one of these apps.
    case send([NoteApp])
    /// Another folder or page for the note that did not go.
    case choosePlace(NoteApp)
  }

  let meetingID: UUID
  let mode: Mode

  /// False after a change of page or the meeting's deletion, so the pop-up closes.
  func isShown(on meetingID: UUID, meetingExists: Bool) -> Bool {
    self.meetingID == meetingID && meetingExists
  }
}

/// The send items at the top of the meeting page's More menu (#5652).
enum MeetingSendMenu {
  struct Actions {
    /// No app is set up: open the setup.
    var setUp: () -> Void
    var send: ([NoteApp]) -> Void
    var open: (NoteApp) -> Void
    var update: (NoteApp) -> Void
    var remove: (NoteApp) -> Void
  }

  /// `state`: the sender's answer for each app. `appsOn`: the apps that are set up and on.
  static func items(
    appsOn: [NoteApp], state: (NoteApp) -> MeetingNoteSender.MenuState, actions: Actions
  ) -> [HistoryMenuItem] {
    var sent: [HistoryMenuItem] = []
    var toSend: [(app: NoteApp, canSend: Bool)] = []
    var hasSentOrSending = false
    for app in NoteApp.allCases {
      switch state(app) {
      case .readOnly:
        return [
          .init(
            id: "send-read-only", title: MeetingSendCopy.updateTheApp, systemImage: "paperplane",
            isEnabled: false, kind: .action {})
        ]
      case .sending:
        hasSentOrSending = true
        sent.append(
          .init(
            id: "sending-\(app.rawValue)", title: MeetingSendCopy.sending(app),
            systemImage: "paperplane", isEnabled: false, kind: .action {}))
      case .sent(let canUpdate):
        hasSentOrSending = true
        var children: [HistoryMenuItem] = [
          .init(
            id: "open-\(app.rawValue)", title: MeetingSendCopy.open, systemImage: "arrow.up.right",
            kind: .action { actions.open(app) })
        ]
        if canUpdate {
          children.append(
            .init(
              id: "update-\(app.rawValue)", title: MeetingSendCopy.update,
              systemImage: "arrow.clockwise", kind: .action { actions.update(app) }))
        }
        children.append(
          .init(
            id: "remove-\(app.rawValue)", title: MeetingSendCopy.menuRemove(app),
            systemImage: "trash", isDestructive: true, kind: .action { actions.remove(app) }))
        sent.append(
          .init(
            id: "sent-\(app.rawValue)", title: MeetingSendCopy.menuSent(app),
            systemImage: "paperplane", kind: .submenu(children)))
      case .canSend:
        if appsOn.contains(app) { toSend.append((app, true)) }
      case .cannotSendNow, .notSetUp:
        if appsOn.contains(app) { toSend.append((app, false)) }
      }
    }

    var items = sent
    if !toSend.isEmpty {
      let ready = toSend.filter(\.canSend).map(\.app)
      let title =
        toSend.count == 1
        ? MeetingSendCopy.menuSend(toSend[0].app) : MeetingSendCopy.menuSendSeveral()
      items.append(
        .init(
          id: "send", title: title, systemImage: "paperplane", isEnabled: !ready.isEmpty,
          kind: .action { actions.send(ready) }))
    } else if appsOn.isEmpty, !hasSentOrSending {
      items.append(
        .init(
          id: "send-set-up", title: MeetingSendCopy.menuSetUp(), systemImage: "paperplane",
          kind: .action { actions.setUp() }))
    }
    return items
  }

  /// `send` first, then a divider, then `rest` as it is.
  static func menu(_ send: [HistoryMenuItem], before rest: [HistoryMenuItem]) -> [HistoryMenuItem] {
    send.isEmpty ? rest : send + [.divider("send-divider")] + rest
  }
}
