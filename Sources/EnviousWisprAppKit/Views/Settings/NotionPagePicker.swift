import EnviousWisprNoteApps
import SwiftUI

/// The pages in the user's Notion, one of which will hold the meeting notes (#5652). A click makes
/// our page under it.
struct NotionPagePicker: View {
  let model: NotionSetupModel
  @FocusState private var searchFocused: Bool

  private var isMaking: Bool { model.makingPageID != nil }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        Text(NotionSetupCopy.choosePageTitle)
          .font(LanguageWindowFonts.title)
          .foregroundStyle(.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
        NoteAppSetupLine(text: NotionSetupCopy.underPage(in: model.workspaceName))
      }
      searchField
      if let problem = model.pageProblem {
        InsetNotice(verbatim: problem, systemImage: "exclamationmark.triangle", tint: .stWarning) {
          EmptyView()
        }
      }
      list
      HStack(spacing: 8) {
        // Under the old list, so that no row moves under the pointer.
        if model.isReading, model.pages != nil { looking }
        Spacer()
        Button(action: model.cancelPicking) { EnviousButtonLabel(NotionSetupCopy.cancelPicking) }
          .settingsButton(isEnabled: !isMaking, shortcut: .cancelAction)
      }
    }
    .noteAppSetupWindow()
    .onAppear { searchFocused = true }
  }

  private var searchField: some View {
    SearchFieldBox(focused: $searchFocused) {
      TextField(
        String(localized: NotionSetupCopy.search),
        text: Binding(get: { model.words }, set: { model.search($0) })
      )
      .focused($searchFocused)
      .accessibilityLabel(Text(NotionSetupCopy.search))
    } trailing: {
      SearchFieldClearButton(
        isVisible: !model.words.isEmpty, label: NotionSetupCopy.clearSearch
      ) {
        model.search("")
        searchFocused = true
      }
    }
    .disabled(isMaking)
  }

  private var looking: some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small).accessibilityHidden(true)
      NoteAppSetupLine(text: String(localized: NotionSetupCopy.looking))
    }
  }

  private var list: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let pages = model.pages {
        if !pages.isEmpty {
          ScrollView {
            LazyVStack(spacing: 8) {
              ForEach(pages) { row($0) }
            }
          }
        } else if !model.isReading {
          NoteAppSetupLine(text: String(localized: NotionSetupCopy.nothingFound))
        }
      } else if model.isReading {
        looking
      } else if let problem = model.listProblem {
        InsetNotice(verbatim: problem, systemImage: "exclamationmark.triangle", tint: .stWarning) {
          Button(action: model.readAgain) { EnviousButtonLabel(NotionSetupCopy.tryAgain) }
            .settingsButton(isEnabled: !isMaking)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func row(_ page: NotionPageChoice) -> some View {
    let isReadOnly = model.readOnlyPageIDs.contains(page.id)
    let isChosen = model.makingPageID == page.id
    return Button {
      Task { await model.choose(page) }
    } label: {
      NoteAppFolderField(
        name: NotionSetupCopy.title(page.title),
        path: isReadOnly ? String(localized: NotionSetupCopy.readOnlyPage) : "", icon: "doc.text"
      ) {
        if isChosen { ProgressView().controlSize(.small).accessibilityHidden(true) }
      }
      .settingsHoverCard(cornerRadius: SettingsLayout.sectionRadius, isEnabled: !isMaking)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    // The clicked page stays bright. A second click on it does nothing.
    .disabled(isReadOnly || (isMaking && !isChosen))
  }
}
