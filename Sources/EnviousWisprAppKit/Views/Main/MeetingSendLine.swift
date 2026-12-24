import AppKit
import EnviousWisprCore
import EnviousWisprNoteApps
import SwiftUI

/// One app's line under a meeting's title (#5652). It asks `MeetingNoteSender` for everything.
struct MeetingSendLine: View {
  let meetingID: UUID
  let line: MeetingNoteSender.Line
  let sender: MeetingNoteSender
  let noteApps: NoteAppsModel?
  /// Opens the Note Apps settings.
  let openNoteApps: () -> Void
  /// Brings this window forward again.
  let showWindow: () -> Void
  let choosePlace: (NoteApp) -> Void

  @Environment(\.openURL) private var openURL
  @Environment(\.notionAccess) private var notion
  /// Why the chosen vault was not taken.
  @State private var vaultProblem: String?

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      let content = self.content
      let signIn =
        content.buttons.contains { $0.action == .signIn } ? notion?.signIn.phase : nil
      MeetingSendLineBody(
        content: signIn.flatMap(MeetingSendCopy.signingIn) ?? content, perform: perform)
      if let problem = vaultProblem ?? signIn.flatMap(NotionSetupCopy.problem) {
        Text(verbatim: problem)
          .font(.stHelper)
          .foregroundStyle(.stError)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .onChange(of: line) { vaultProblem = nil }
  }

  private var content: MeetingSendLineContent {
    var vaultName: String?
    if case .obsidian(let path, _, _) = sender.place(of: meetingID, line.about.app) {
      vaultName = URL(filePath: path).lastPathComponent
    }
    return MeetingSendCopy.content(for: line, vaultName: vaultName)
  }

  private func perform(_ action: MeetingSendAction) {
    vaultProblem = nil
    Self.perform(
      action, meetingID: meetingID, app: line.about.app, sender: sender,
      others: .init(
        signIn: startSignIn, openBrowserAgain: { notion?.signIn.openBrowserAgain() },
        cancelSignIn: { notion?.signIn.cancel() }, choosePlace: choosePlace,
        chooseVault: chooseVault, openNoteApps: openNoteApps, openURL: { openURL($0) }))
  }

  /// What a button does that the sender does not do.
  struct Others {
    let signIn: () -> Void
    let openBrowserAgain: () -> Void
    let cancelSignIn: () -> Void
    let choosePlace: (NoteApp) -> Void
    let chooseVault: () -> Void
    let openNoteApps: () -> Void
    let openURL: (URL) -> Void
  }

  /// Opens Notion in the browser, and comes back to this meeting.
  private func startSignIn() {
    guard let notion, let noteApps else { return openNoteApps() }
    notion.signIn.start(showing: { [weak noteApps, openNoteApps, showWindow] in
      // After a sign-in to another workspace Notion is off until a page there is chosen.
      if noteApps?.setup.appsOn.contains(.notion) == true { showWindow() } else { openNoteApps() }
    })
  }

  /// What each button of a line does.
  static func perform(
    _ action: MeetingSendAction, meetingID: UUID, app: NoteApp, sender: some MeetingSendActing,
    others: Others
  ) {
    switch action {
    case .open: sender.open(meetingID, app)
    case .undo: sender.undo(meetingID, app)
    case .update: sender.update(meetingID, app)
    case .keepTheirs: sender.keepTheirs(meetingID, app)
    case .replaceTheirs: sender.replaceTheirs(meetingID, app)
    case .remove: sender.confirmRemove(meetingID, app)
    case .keepNote: sender.keepNote(meetingID, app)
    case .tryNow: sender.tryNow(meetingID, app)
    case .cancel: sender.cancel(meetingID, app)
    case .sendAgain: sender.sendAgain(meetingID, app)
    case .confirmSendAgain: sender.confirmSendAgain(meetingID, app)
    case .closeUnclear: sender.closeUnclear(meetingID, app)
    case .choosePlace: others.choosePlace(app)
    case .createFolder: sender.createMissingFolder(meetingID, app)
    case .chooseVault: others.chooseVault()
    case .signIn: others.signIn()
    case .openBrowserAgain: others.openBrowserAgain()
    case .cancelSignIn: others.cancelSignIn()
    case .openSetup: others.openNoteApps()
    case .openSystemSettings:
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
      {
        others.openURL(url)
      }
    case .sendWithoutTranscript: sender.sendWithoutTranscript(meetingID, app)
    }
  }

  private func chooseVault() {
    let app = line.about.app
    Task { @MainActor in
      let url: URL? = await MainRunLoopModal.runPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return (panel, { response in response == .OK ? panel.url : nil })
      }
      guard let url, let noteApps else { return }
      vaultProblem = await Self.takeVault(url, meetingID: meetingID, app: app, sender, noteApps)
    }
  }

  /// Keeps the vault for all later notes and sends the waiting one into it. Returns why not.
  static func takeVault(
    _ folder: URL, meetingID: UUID, app: NoteApp, _ sender: MeetingNoteSender,
    _ noteApps: NoteAppsModel, list: ObsidianVaults = ObsidianVaults()
  ) async -> String? {
    let vault: ObsidianVault
    switch await list.look(at: folder) {
    case .vault(let there): vault = there
    case .notAVault: return MeetingSendCopy.notAVault
    case .noAnswer: return MeetingSendCopy.vaultNotSaved
    }
    let place = sender.place(of: meetingID, app)
    guard noteApps.save({ $0.useVault(vault) }) else { return MeetingSendCopy.vaultNotSaved }
    if let place { sender.chooseAnotherPlace(meetingID, place.moved(to: vault)) }
    return nil
  }
}

/// What a line's buttons ask of `MeetingNoteSender`.
@MainActor
protocol MeetingSendActing {
  func open(_ meetingID: UUID, _ app: NoteApp)
  func undo(_ meetingID: UUID, _ app: NoteApp)
  func update(_ meetingID: UUID, _ app: NoteApp)
  func keepTheirs(_ meetingID: UUID, _ app: NoteApp)
  func replaceTheirs(_ meetingID: UUID, _ app: NoteApp)
  func confirmRemove(_ meetingID: UUID, _ app: NoteApp)
  func keepNote(_ meetingID: UUID, _ app: NoteApp)
  func tryNow(_ meetingID: UUID, _ app: NoteApp)
  func cancel(_ meetingID: UUID, _ app: NoteApp)
  func sendAgain(_ meetingID: UUID, _ app: NoteApp)
  func confirmSendAgain(_ meetingID: UUID, _ app: NoteApp)
  func closeUnclear(_ meetingID: UUID, _ app: NoteApp)
  func createMissingFolder(_ meetingID: UUID, _ app: NoteApp)
  func sendWithoutTranscript(_ meetingID: UUID, _ app: NoteApp)
}

extension MeetingNoteSender: MeetingSendActing {}

/// Where each button of a line is, in the line's own space.
struct MeetingSendButtonFrames: PreferenceKey {
  static let defaultValue: [MeetingSendAction: CGRect] = [:]

  static func reduce(
    value: inout [MeetingSendAction: CGRect], nextValue: () -> [MeetingSendAction: CGRect]
  ) {
    value.merge(nextValue()) { _, new in new }
  }
}

/// The drawing of a line: the app's quiet notice with its buttons, which wrap when they do not fit.
struct MeetingSendLineBody: View {
  static let space = "meetingSendLine"

  let content: MeetingSendLineContent
  let perform: (MeetingSendAction) -> Void

  var body: some View {
    Group {
      if content.buttons.isEmpty {
        InsetNotice(
          verbatim: content.text, title: content.title, systemImage: content.systemImage,
          tint: tint, busy: content.busy
        ) { EmptyView() }
      } else {
        InsetNotice(
          verbatim: content.text, title: content.title, systemImage: content.systemImage,
          tint: tint, busy: content.busy, actionsBeside: true
        ) {
          WrappingHStack(spacing: DesignSpacing.md) {
            ForEach(content.buttons, id: \.action) { button in
              view(for: button)
                .background {
                  GeometryReader { geometry in
                    Color.clear.preference(
                      key: MeetingSendButtonFrames.self,
                      value: [button.action: geometry.frame(in: .named(Self.space))])
                  }
                }
            }
          }
        }
      }
    }
    .coordinateSpace(.named(Self.space))
  }

  private var tint: Color {
    switch content.tone {
    case .accent: .stAccent
    case .success: .stSuccess
    case .warning: .stWarning
    case .error: .stError
    }
  }

  @ViewBuilder private func view(for button: MeetingSendButton) -> some View {
    switch button.style {
    case .primary, .quiet:
      Button {
        perform(button.action)
      } label: {
        EnviousButtonLabel(
          verbatim: button.label,
          systemImage: button.action == .update ? "arrow.clockwise" : nil)
      }
      .settingsButton(button.style == .quiet ? .quiet : .outlined, isEnabled: true)
      .fixedSize()
    case .destructive:
      Button(role: .destructive) {
        perform(button.action)
      } label: {
        EnviousButtonLabel(verbatim: button.label)
      }
      .settingsButton(.outlined, isEnabled: true)
      .fixedSize()
    case .close:
      Button {
        perform(button.action)
      } label: {
        EnviousCloseGlyph()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(verbatim: button.label))
    }
  }
}
