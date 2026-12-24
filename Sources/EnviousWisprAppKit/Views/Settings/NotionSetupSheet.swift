import EnviousWisprCore
import EnviousWisprNoteApps
import SwiftUI

extension EnvironmentValues {
  /// The Notion sign-in and what the Note Apps tab asks Notion.
  @Entry var notionAccess: NotionAccess? = nil
}

/// Sets up Notion, and changes or turns off the setup (#5652). The page list takes the place of
/// the setup in the same window.
struct NotionSetupSheet: View {
  @Bindable var model: NotionSetupModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    // One view around both, so that it disappears only when the window closes.
    ZStack {
      if model.isPicking {
        NotionPagePicker(model: model)
      } else {
        setup
      }
    }
    .task { model.opened() }
    .onDisappear { model.close() }
  }

  private var setup: some View {
    NoteAppSetupLayout(
      app: .notion, title: NoteAppsCopy.setUpNotion, turnOnTitle: NotionSetupCopy.turnOn,
      isChange: model.isChange, parts: $model.parts, sample: model.sample, problem: model.problem,
      canSave: model.canSave,
      turnOff: { if model.turnOff() { dismiss() } },
      save: { if model.save() { dismiss() } },
      place: {
        accountSection
        pageSection
      },
      more: { EmptyView() })
  }

  // MARK: - The account

  private var accountSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      NoteAppSetupHeading(NotionSetupCopy.account)
      switch model.account {
      case .waiting:
        accountRow(NotionSetupCopy.waiting) { spinner }
        buttons {
          Button(action: model.openBrowserAgain) {
            EnviousButtonLabel(NotionSetupCopy.openBrowserAgain)
          }
          .settingsButton(isEnabled: true)
          Button(action: model.cancelSignIn) {
            EnviousButtonLabel(NotionSetupCopy.cancelSignIn)
          }
          .settingsButton(.quiet, isEnabled: true)
        }
      case .finishing:
        accountRow(NotionSetupCopy.finishing) { spinner }
      case .signedOut:
        accountRow(NotionSetupCopy.signedOut) {
          Button(action: model.startSignIn) { EnviousButtonLabel(NotionSetupCopy.signIn) }
            .settingsButton(isEnabled: true)
        }
      case .notAllowed:
        problem(String(localized: NotionSetupCopy.notAllowed))
      case .failed(let reason):
        problem(NotionSetupCopy.signInFailed(reason))
      case .ready(let workspace):
        NoteAppFolderField(
          name: NotionSetupCopy.workspace(workspace),
          path: String(localized: NotionSetupCopy.yourWorkspace), icon: "person.2",
          nameFont: LanguageWindowFonts.title
        ) { readyMark }
        buttons {
          Button(action: model.useAnotherWorkspace) {
            EnviousButtonLabel(NotionSetupCopy.useAnotherWorkspace)
          }
          .settingsButton(.quiet, isEnabled: true)
          Button {
            Task { await model.signOut() }
          } label: {
            EnviousButtonLabel(NotionSetupCopy.signOut)
          }
          .settingsButton(.quiet, isEnabled: true)
        }
      }
      if model.signOutUnconfirmed {
        NoteAppSetupLine(text: String(localized: NotionSetupCopy.signOutUnconfirmed))
      }
    }
  }

  private func accountRow<Trailing: View>(
    _ text: LocalizedStringResource, @ViewBuilder trailing: () -> Trailing
  ) -> some View {
    NoteAppFolderField(
      name: String(localized: text), path: "", icon: "person.2", trailing: trailing)
  }

  private var spinner: some View {
    ProgressView().controlSize(.small).accessibilityHidden(true)
  }

  private var readyMark: some View {
    HStack(spacing: 4) {
      Image(systemName: "checkmark")
        .accessibilityHidden(true)
      Text(NotionSetupCopy.ready)
    }
    .font(.stHelper)
    .foregroundStyle(.stSuccess)
    .fixedSize()
  }

  private func problem(_ text: String) -> some View {
    InsetNotice(verbatim: text, systemImage: "exclamationmark.triangle", tint: .stWarning) {
      Button {
        Task { await model.tryAgain() }
      } label: {
        EnviousButtonLabel(NotionSetupCopy.tryAgain)
      }
      .settingsButton(isEnabled: true)
    }
  }

  /// Side by side, or one above the other in a language with longer words.
  private func buttons<Buttons: View>(@ViewBuilder _ content: () -> Buttons) -> some View {
    let content = content()
    return ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { content }
      VStack(alignment: .leading, spacing: 8) { content }
    }
  }

  // MARK: - The page

  private var pageSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      NoteAppSetupHeading(NotionSetupCopy.putNotesIn)
      if let page = model.page {
        NoteAppFolderField(
          name: NotionSetupCopy.title(page.place.displayName),
          path: NotionSetupCopy.pageLine(page), icon: "doc.text"
        ) {
          Button(action: model.showPages) { EnviousButtonLabel(verbatim: MeetingSendCopy.change) }
            .settingsButton(.quiet, isEnabled: model.canPickPage)
            .accessibilityLabel(Text(NotionSetupCopy.changePage))
        }
      } else {
        NoteAppFolderField(
          name: String(localized: NotionSetupCopy.noPage), path: "", icon: "doc.text"
        ) {
          Button(action: model.showPages) { EnviousButtonLabel(NotionSetupCopy.choosePage) }
            .settingsButton(isEnabled: model.canPickPage)
        }
      }
      NoteAppSetupLine(text: String(localized: NotionSetupCopy.onTheirServers))
    }
  }
}

/// The words of the Notion setup window and its page list.
enum NotionSetupCopy {
  static let turnOn = LocalizedStringResource(
    "Turn on Notion", comment: "Notion setup window: the button that turns Notion on.")
  static let tryAgain = LocalizedStringResource(
    "Try again",
    comment: "Notion setup window: button that signs in again, or reads the pages again.")

  // MARK: - The account

  static let account = LocalizedStringResource(
    "Notion account", comment: "Notion setup window: heading above the sign-in.")
  static let waiting = LocalizedStringResource(
    "Waiting for Notion in your browser",
    comment: "Notion setup window: the sign-in page is open in the browser.")
  static let openBrowserAgain = LocalizedStringResource(
    "Open browser again",
    comment: "Notion setup window: button that opens Notion's sign-in page again.")
  static let cancelSignIn = LocalizedStringResource(
    "Cancel", comment: "Notion setup window: button that stops waiting for the browser.")
  static let finishing = LocalizedStringResource(
    "Finishing the sign-in…",
    comment: "Notion setup window: the user allowed it in the browser, and we save the sign-in.")
  static let signedOut = LocalizedStringResource(
    "You are not signed in to Notion.",
    comment: "Notion setup window: there is no sign-in. A Sign in button is beside it.")
  static let signIn = LocalizedStringResource(
    "Sign in", comment: "Notion setup window: button that opens Notion's sign-in page.")
  static let notAllowed = LocalizedStringResource(
    "You did not allow EnviousWispr in Notion.",
    comment: "Notion setup window: the user said no on Notion's own page.")
  static let signInNotFinished = LocalizedStringResource(
    "The sign-in did not finish.",
    comment: "Notion setup window: the sign-in ended without an answer.")
  static let yourWorkspace = LocalizedStringResource(
    "Your Notion workspace",
    comment: "Notion setup window: the line under the name of the Notion workspace.")
  static let ready = LocalizedStringResource(
    "Ready", comment: "Notion setup window: the user is signed in to Notion.")
  static let useAnotherWorkspace = LocalizedStringResource(
    "Use a different workspace",
    comment:
      "Notion setup window: button that signs out and signs in to another Notion workspace.")
  static let signOut = LocalizedStringResource(
    "Sign out", comment: "Notion setup window: button that signs out of Notion.")
  static let signOutUnconfirmed = LocalizedStringResource(
    "Notion did not confirm that you signed out. You can remove EnviousWispr in the Notion settings, under Connections.",
    comment:
      "Notion setup window: the user is signed out on this Mac, and Notion gave no answer. Connections is a page in Notion's settings."
  )

  /// Why the last sign-in did not work.
  static func problem(_ phase: NotionSignInCoordinator.Phase) -> String? {
    switch phase {
    case .notAllowed: String(localized: notAllowed)
    case .failed(let reason): signInFailed(reason)
    case .idle, .waitingForBrowser, .finishing, .signedIn: nil
    }
  }

  static func signInFailed(_ reason: NoteSendFailure) -> String {
    if reason == .signInNeeded { return String(localized: signInNotFinished) }
    return MeetingSendCopy.words(reason, NotionSetupModel.about(place: ""))
  }

  /// Notion can leave the name out.
  static func workspace(_ name: String) -> String {
    name.isEmpty ? MeetingSendCopy.appName(.notion) : name
  }

  // MARK: - The page

  static let putNotesIn = LocalizedStringResource(
    "Put meeting notes in",
    comment: "Notion setup window: heading above the Notion page that gets the notes.")
  static let noPage = LocalizedStringResource(
    "No page yet", comment: "Notion setup window: no Notion page is chosen yet.")
  static let choosePage = LocalizedStringResource(
    "Choose a page…", comment: "Notion setup window: button that shows the list of pages.")
  static let changePage = LocalizedStringResource(
    "Change page",
    comment: "VoiceOver: the button that changes which Notion page gets the notes.")
  static let onTheirServers = LocalizedStringResource(
    "Notion stores these notes on its servers.",
    comment: "Notion setup window: the line under the page that gets the notes.")

  static func pageLine(_ page: NotionSetupModel.Page) -> String {
    guard let parent = page.parent else {
      return String(
        localized: "A page in your Notion",
        comment: "Notion setup window: the line under the name of the saved page.")
    }
    return String(
      localized: "Under \(title(parent)) in your Notion",
      comment:
        "Notion setup window: the line under the name of the page that gets the notes. %@ is the page that the user chose; ours is under it."
    )
  }

  /// A page's name, or a word for a page without one.
  static func title(_ title: String) -> String {
    guard title.isEmpty else { return title }
    return String(localized: "Untitled", comment: "Notion setup window: a page without a title.")
  }

  // MARK: - The page list

  static let choosePageTitle = LocalizedStringResource(
    "Choose a Notion page", comment: "Notion page list: the title.")
  static let search = LocalizedStringResource(
    "Search your pages", comment: "Notion page list: the search field.")
  static let clearSearch = LocalizedStringResource(
    "Clear search",
    comment: "VoiceOver and tooltip, Notion page list: the button that empties the search field.")
  static let cancelPicking = LocalizedStringResource(
    "Cancel", comment: "Notion page list: button that goes back to the setup window.")
  static let looking = LocalizedStringResource(
    "Looking for your pages…", comment: "Notion page list: Notion is asked for the pages.")
  static let nothingFound = LocalizedStringResource(
    "No page was found.", comment: "Notion page list: the list is empty.")
  static let readOnlyPage = LocalizedStringResource(
    "You cannot add notes to this page",
    comment: "Notion page list: the line under a page that the user may only read.")
  static let chooseWritablePage = LocalizedStringResource(
    "Choose a page you can add notes to.",
    comment: "Notion page list: above the list, after a click on a page that is read only.")
  static let unclearPage = LocalizedStringResource(
    "We could not confirm the new page. Try again.",
    comment: "Notion page list: above the list, when Notion gave no answer after a click on a page."
  )

  static func underPage(in workspaceName: String) -> String {
    String(
      localized: "Meeting notes go under this page in \(workspace(workspaceName)).",
      comment: "Notion page list: the line under the title. %@ is the Notion workspace.")
  }
}
