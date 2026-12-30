import AppKit
import Foundation
import SwiftParser
import SwiftSyntax
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #2381 — every keybind row's Reset offers the value a fresh install actually gets.
///
/// When this fails the user presses Reset on a shortcut row and lands on a chord that is NOT the
/// default, so their "back to how it shipped" stops matching a colleague's fresh install, every
/// screenshot, and every support answer. It compiles, it looks right, and nothing goes red.
///
/// **The first version of this suite was a guard over three hard-coded literals in the view.** It
/// worked, and it was the wrong shape: a guard fires after the mistake is made, and it left three
/// unlinked copies of one value in place. `ShortcutRole.defaultBinding` now owns the value and the
/// view, the service and `SettingsDefaultValues` all read it, so the drift is unwriteable rather
/// than detected. What survives here is what a constant cannot do for itself: pin the VALUES so
/// changing one is a conscious act, and keep a literal from creeping back into a row.
///
/// Swept over all five rows, not just the new one — an entity sweep finds wrong statements, a
/// member sweep finds omissions, and the new row is the one its author is certain to have checked.
@Suite("Keybind defaults have one owner (#2381)", .tags(.driftGuard))
struct KeybindRowDefaultsTests {

  // MARK: - The values themselves

  @Test("The shipped shortcut for each role is the founder-ratified one")
  func shippedShortcutsAreTheRatifiedOnes() {
    #expect(
      ShortcutRole.record.defaultBinding
        == .keyboard(keyCode: ModifierKeyCodes.rightOption, modifiers: []))
    #expect(ShortcutRole.cancel.defaultBinding == .keyboard(keyCode: 53, modifiers: []))
    #expect(ShortcutRole.recordUnpolished.defaultBinding == .unbound)
    #expect(ShortcutRole.recordTranslated.defaultBinding == .unbound)
    #expect(
      ShortcutRole.quickAdd.defaultBinding
        == .keyboard(keyCode: 13, modifiers: [.control, .shift]))
    // #3106: Wispr Flow's own defaults for the same two actions (founder decision).
    #expect(
      ShortcutRole.pasteLast.defaultBinding
        == .keyboard(keyCode: 9, modifiers: [.control, .command]))
    #expect(
      ShortcutRole.copyLast.defaultBinding
        == .keyboard(keyCode: 8, modifiers: [.control, .command]))
  }

  @Test("Quick Add ships as a CHORD, which is what keeps it out of an unsuspecting user's way")
  func quickAddShipsAsAChord() {
    // Not a property of the number: a bare modifier would take the NSEvent path AND be reachable by
    // anyone who rests a finger on it. The persona review's hard requirement is that someone who
    // has never heard of this feature never triggers it.
    #expect(ShortcutRole.quickAdd.defaultBinding.isBareModifier == false)
    #expect(ShortcutRole.quickAdd.defaultBinding.isCarbonRegistrable)
    // The paired case: record ships as a bare modifier, so this is not a check that passes for
    // every role.
    #expect(ShortcutRole.record.defaultBinding.isBareModifier)
  }

  // MARK: - Everyone reads the owner

  @Test("What a fresh install stores is what the owner says, for every role")
  func storedDefaultsMatchTheOwner() {
    // True by construction now. Pinned because "by construction" is a property of today's code, and
    // a future edit that re-inlines a number here would be silent.
    #expect(SettingsDefaultValues.toggleKeyCode == Int(ShortcutRole.record.defaultKeyCode))
    #expect(
      SettingsDefaultValues.toggleModifiersRaw == ShortcutRole.record.defaultModifiers.rawValue)
    #expect(SettingsDefaultValues.cancelKeyCode == Int(ShortcutRole.cancel.defaultKeyCode))
    #expect(
      SettingsDefaultValues.cancelModifiersRaw == ShortcutRole.cancel.defaultModifiers.rawValue)
    #expect(SettingsDefaultValues.quickAddKeyCode == Int(ShortcutRole.quickAdd.defaultKeyCode))
    #expect(
      SettingsDefaultValues.quickAddModifiersRaw == ShortcutRole.quickAdd.defaultModifiers.rawValue)
    #expect(SettingsDefaultValues.pasteLastKeyCode == Int(ShortcutRole.pasteLast.defaultKeyCode))
    #expect(
      SettingsDefaultValues.pasteLastModifiersRaw
        == ShortcutRole.pasteLast.defaultModifiers.rawValue)
    #expect(SettingsDefaultValues.copyLastKeyCode == Int(ShortcutRole.copyLast.defaultKeyCode))
    #expect(
      SettingsDefaultValues.copyLastModifiersRaw == ShortcutRole.copyLast.defaultModifiers.rawValue)
  }

  // `@MainActor` on this case alone rather than the suite: `SettingsManager` is main-actor isolated
  // and the source-reading cases below are not, so hoisting it would isolate tests that do not need
  // it.
  @MainActor
  @Test("A fresh install's live settings are the shipped shortcuts")
  func aFreshInstallGetsTheShippedShortcuts() {
    // The end-to-end version of the above, through the object the app actually reads. Ephemeral
    // suite so nothing touches the host process.
    let name = "ew.keybindDefaultsTest." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    suite.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: suite)

    #expect(settings.toggleKeyCode == ShortcutRole.record.defaultKeyCode)
    #expect(settings.cancelKeyCode == ShortcutRole.cancel.defaultKeyCode)
    #expect(settings.quickAddKeyCode == ShortcutRole.quickAdd.defaultKeyCode)
    #expect(settings.quickAddModifiers == ShortcutRole.quickAdd.defaultModifiers)
    #expect(settings.shortcutBindings == .shipped, "all five, through the value the menu reads")
  }

  @MainActor
  @Test("A newly constructed service carries the shipped shortcuts, before any settings arrive")
  func serviceFallbacksMatchTheOwner() {
    // The gap that hid an incomplete migration: converting one fallback and leaving two produced no
    // failure anywhere, because no case built a service. A hard-coded fallback is invisible in every
    // other assertion here — it shows up only as a fresh service holding a stale binding until
    // `HotkeyController` pushes settings over it.
    let service = HotkeyService(effects: RecordingDesktopHotkeyEffects())

    #expect(service.recordBinding == ShortcutRole.record.defaultBinding)
    #expect(service.cancelBinding == ShortcutRole.cancel.defaultBinding)
    #expect(service.recordUnpolishedBinding == .unbound)
    #expect(service.recordTranslatedBinding == .unbound)
    #expect(
      service.recordTranslatedEligible == false, "greyed until the model is known to translate")
    #expect(service.quickAddBinding == ShortcutRole.quickAdd.defaultBinding)
    #expect(service.binding(for: .pasteLast) == ShortcutRole.pasteLast.defaultBinding)
    #expect(service.binding(for: .copyLast) == ShortcutRole.copyLast.defaultBinding)
  }

  // MARK: - The one source question left

  /// Comment-free source, from a real parse.
  ///
  /// **A hand-rolled comment strip was tried twice and found wanting twice** — first it handled only
  /// full-line comments, then a trailing `// ...` walked past it, and block selection happened before
  /// stripping so a commented label could pick the wrong row. That is a DESCRIPTION of Swift's
  /// comment grammar, and a description always has a next counterexample.
  ///
  /// `swift-patterns.md` RULE: scan-swift-source-with-swiftparser-never-a-hand-rolled-lexer settles
  /// it: `swift-syntax` is already a test-target dependency, comments are TRIVIA, and dropping
  /// trivia removes every spelling of a comment at once rather than one at a time.
  private static func executableSource() throws -> String {
    let url = RepoRoot.sourceURL(
      "Sources/EnviousWisprAppKit/Views/Settings/KeybindsSettingsView.swift")
    let parsed = CachedSwiftParser.parse(source: try String(contentsOf: url, encoding: .utf8))
    return CommentStripper().rewrite(parsed).description
  }

  /// Locate actual constructor calls by role, rather than splitting source at labels.
  private final class RowFinder: SyntaxVisitor {
    var rows: [FunctionCallExprSyntax] = []
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
      if node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
        == "KeybindSettingsRow"
      {
        rows.append(node)
      }
      return .visitChildren
    }
  }

  private static func rowBlock(role: String) throws -> String {
    let finder = RowFinder(viewMode: .sourceAccurate)
    finder.walk(CachedSwiftParser.parse(source: try executableSource()))
    let matches = finder.rows.filter { call in
      call.arguments.contains { argument in
        argument.label?.text == "role"
          && argument.expression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == role
      }
    }
    let row = try #require(
      matches.count == 1 ? matches.first : nil,
      "expected exactly one KeybindSettingsRow for \(role), found \(matches.count)")
    return row.description
  }

  @Test("Every row binds its own setting, so no shortcut is edited from two rows")
  func everyRowBindsItsOwnSetting() throws {
    // #3765 PR-C, #5109: a row's ROLE decides its whole binding through
    // `ShortcutSettings.binding(for:in:)` and `ShortcutSettings.write(_:to:in:)`, which
    // `ShortcutSettingsTests` checks for all five roles. What is left for source text: no row is
    // handed a setting beside its role, which would put a second, unchecked link back.
    // Every role, from the enum: a new role cannot be left without its own row (#5005 round 1 H).
    for role in ShortcutRole.allCases.map({ "\($0)" }) {
      let block = try Self.rowBlock(role: role)
      #expect(block.contains("role: .\(role)"))
      #expect(block.contains("$settings") == false, "\(role): \(block)")
      #expect(block.contains("keyCode:") == false && block.contains("modifiers:") == false)
    }
    // And the row asks for exactly its OWN role's binding: a lookup fixed to one role would make
    // every row edit that role's shortcut, with the owner itself still correct.
    let tree = CachedSwiftParser.parse(source: try Self.executableSource())
    let readCalls = MicrophoneSettingsWiringTests.calls(
      named: "ShortcutSettings.binding", in: tree)
    #expect(readCalls.count == 1, "\(readCalls)")
    #expect(readCalls.allSatisfy { $0.arguments == ["role", "settings"] }, "\(readCalls)")
    let writeCalls = MicrophoneSettingsWiringTests.calls(
      named: "ShortcutSettings.write", in: tree)
    #expect(writeCalls.count == 1, "\(writeCalls)")
    #expect(writeCalls.allSatisfy { $0.arguments == ["$0", "role", "settings"] }, "\(writeCalls)")
  }

  // MARK: - Record and translate (#5005)

  @Test(
    "The Keybinds page lists Record and translate after Record without AI Polish, with its map id")
  func recordTranslatedRowIsListed() throws {
    let block = try Self.rowBlock(role: "recordTranslated")
    #expect(block.contains("map: .id(.recordTranslatedKeybind)"), "\(block)")
    #expect(block.contains("icon: \"character.bubble\""), "\(block)")
    #expect(block.contains("help: KeybindsSettingsCopy.recordTranslatedHelp"), "\(block)")
    // The row itself mounts the language accessory for this role (#5374), pinned in
    // `rowReadsThePublishedEligibility` below.
    // Order on the page: the role's severity order, which puts it after Record without AI Polish.
    let finder = RowFinder(viewMode: .sourceAccurate)
    finder.walk(CachedSwiftParser.parse(source: try Self.executableSource()))
    let order = finder.rows.compactMap { call in
      call.arguments.first { $0.label?.text == "role" }?.expression
        .as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }
    #expect(
      order == [
        "record", "recordUnpolished", "recordTranslated", "cancel", "quickAdd", "pasteLast",
        "copyLast",
        "toggleMeeting",
      ], "\(order)")
    // The node a search lands on: always present, on Keybinds, its own arrival target.
    let node = SettingsMap.node(.recordTranslatedKeybind)
    #expect(node.destination == .keybinds && node.visibility == .always)
    #expect(node.target == .recordTranslatedKeybind && node.parent == .sectionKeybindsRecording)
    #expect(String(localized: KeybindsSettingsCopy.recordTranslatedTitle) == "Record and translate")
  }

  @Test("The key field shows exactly when the published eligibility allows it; the note otherwise")
  func captureFollowsPublishedEligibility() {
    for role in ShortcutRole.allCases {
      for eligible in [false, true] {
        let enabled = KeybindRowAvailability.captureEnabled(
          role: role, recordTranslatedEligible: eligible)
        #expect(enabled == (role != .recordTranslated || eligible), "\(role) eligible=\(eligible)")
      }
    }
    // #5374: the note replaces the key field and language line; focus never goes to a Change that
    // is not drawn.
    for eligible in [false, true] {
      let model = TranslateKeyAccessoryModel(isEligible: eligible, languageName: "Spanish")
      #expect(model.showsReason == !eligible)
      #expect(model.returnsFocusToChange == eligible, "focus never goes to an absent Change")
    }
    #expect(KeybindRowAvailability.showsTranslateUnavailableNote(recordTranslatedEligible: false))
    #expect(!KeybindRowAvailability.showsTranslateUnavailableNote(recordTranslatedEligible: true))
  }

  /// When this fails, a greyed Record and translate row tells the person another app took its keys
  /// and to choose another, about a key that is not even trying to work, or a live row hides a real
  /// refusal.
  @Test(
    "A greyed Record and translate row hides the taken-by-another-app status; live rows show it")
  func externalConflictFollowsEligibility() throws {
    for role in ShortcutRole.allCases {
      for eligible in [false, true] {
        // Nothing refused: no row ever shows it.
        #expect(
          !KeybindRowAvailability.showsExternalConflict(
            role: role, recordTranslatedEligible: eligible, isCurrentBindingConflicted: false),
          "\(role) eligible=\(eligible)")
        // Refused: shown, except on the greyed Record and translate row.
        let shown = KeybindRowAvailability.showsExternalConflict(
          role: role, recordTranslatedEligible: eligible, isCurrentBindingConflicted: true)
        #expect(shown == (role != .recordTranslated || eligible), "\(role) eligible=\(eligible)")
      }
    }
    // The row's status asks the service through this helper and nowhere else.
    let source = try Self.executableSource()
    let reads =
      source.components(separatedBy: "dictationRuntime.isCurrentBindingConflicted(")
      .count - 1
    #expect(reads == 1, "the row reads the refusal once, inside the helper call")
    let tree = CachedSwiftParser.parse(source: source)
    let row = try #require(
      tree.statements.compactMap { $0.item.as(StructDeclSyntax.self) }
        .first { $0.name.text == "KeybindSettingsRow" })
    let calls = CallCollector(viewMode: .sourceAccurate)
    calls.walk(row)
    let helper = calls.calls.filter { $0.memberName == "showsExternalConflict" }
    #expect(helper.count == 1, "\(helper.map(\.description))")
    #expect(helper.first?.argument("role") == "role")
    #expect(
      helper.first?.argument("recordTranslatedEligible")
        == "dictationRuntime.recordTranslatedEligible")
    #expect(
      helper.first?.argument("isCurrentBindingConflicted")
        == "dictationRuntime.isCurrentBindingConflicted(role)")
  }

  @Test("The key field and Change have distinct VoiceOver names")
  func accessibilityNames() {
    let live = TranslateKeyAccessoryModel(isEligible: true, languageName: "Spanish")
    #expect(live.changeAccessibilityLabel == "Change translation language, Spanish")
    #expect(live.changeAccessibilityLabel != String(localized: "Record and translate keybind"))
  }

  @Test("The reason note's link opens the AI Polish page")
  @MainActor
  func reasonLinkOpensAIPolish() {
    let navigation = NavigationCoordinator()
    navigation.request(.history)
    TranslateKeyAccessoryModel.openAIPolish(navigation)
    #expect(navigation.pendingDestination == .aiPolish)
    #expect(navigation.pendingExternalReveal == nil)
    // No navigation installed (render harness): the link does nothing rather than crash.
    TranslateKeyAccessoryModel.openAIPolish(nil)
  }

  @Test("The note draws AI Polish as an inline link in the sentence and the link runs its action")
  @MainActor
  func noteHasInlineLinkThatRunsItsAction() throws {
    let model = TranslateKeyAccessoryModel(isEligible: false, languageName: "Spanish")
    let attributed = InsetNotice<EmptyView>.linkedText(markdown: model.reasonMarkdown)
    #expect(String(attributed.characters) == "To turn this on, choose a cloud model in AI Polish.")
    let links = attributed.runs.filter { $0.link != nil }
    #expect(links.count == 1)
    #expect(InsetNotice<EmptyView>.linkName(in: attributed) == "AI Polish")
    // The link sits inside the sentence: text follows it.
    let run = try #require(links.first)
    #expect(attributed[run.range].characters.count == "AI Polish".count)
    #expect(attributed.characters.last == ".")

    let navigation = NavigationCoordinator()
    navigation.request(.history)
    let notice = InsetNotice(linkedMarkdown: model.reasonMarkdown) {
      TranslateKeyAccessoryModel.openAIPolish(navigation)
    }
    // The notice's own handler value, the one `bodyText` installs as the Text's openURL action:
    // using the link through it reaches the AI Polish navigation.
    let handler = try #require(notice.linkHandler)
    handler(try #require(URL(string: "enviouswispr://settings/ai-polish")))
    #expect(navigation.pendingDestination == .aiPolish)
    // A note built the old way has no link action.
    #expect(InsetNotice(verbatim: "Plain").linkHandler == nil)
  }

  /// The accessory's controls, read structurally: which value enables Change and what each button's
  /// action calls. A press cannot be driven offscreen (SwiftUI builds its accessibility tree lazily,
  /// `RenderedPillHarness`), so the wiring is pinned here and the press itself is a Live UAT row.
  @Test(
    "The row reads the eligibility the hotkey service uses and binds every control to the model")
  func rowReadsThePublishedEligibility() throws {
    let source = try Self.executableSource()
    // The one published value (`DictationRuntime.recordTranslatedEligible`) feeds the row, the
    // help panel and the conflict status; nothing on the page asks the predicate itself.
    #expect(source.contains("dictationRuntime.recordTranslatedEligible"))
    #expect(!source.contains("TranslationAvailability"), "the view must not recompute eligibility")
    #expect(!source.contains("llmProvider") && !source.contains("ollamaModel"))

    let tree = CachedSwiftParser.parse(source: source)
    let accessory = try #require(
      tree.statements.compactMap { $0.item.as(StructDeclSyntax.self) }
        .first { $0.name.text == "TranslateKeyLanguageAccessory" })
    let row = try #require(
      tree.statements.compactMap { $0.item.as(StructDeclSyntax.self) }
        .first { $0.name.text == "KeybindSettingsRow" })
    let calls = CallCollector(viewMode: .sourceAccurate)
    calls.walk(accessory)
    // Change: exactly one settings button, small (.regular) size, never greyed (#5374: it is
    // drawn only while the key can be used).
    let buttons = calls.calls.filter { $0.memberName == "settingsButton" }
    #expect(buttons.count == 1, "\(buttons.map(\.description))")
    #expect(buttons.first?.argument("isEnabled") == "true")
    #expect(buttons.first?.argument("size") == ".regular")
    // The Change action, by the Button trailing closure's own statements; the AI Polish link is
    // the note's inline link, whose handler is the InsetNotice's trailing closure (no second Button).
    let actions = calls.calls.filter { $0.calleeName == "Button" }.map(\.trailingClosureBody)
    #expect(actions == ["showsLanguageWindow = true"], "\(actions)")
    let notices = calls.calls.filter { $0.calleeName == "InsetNotice" }
    #expect(notices.count == 1, "\(notices.map(\.description))")
    #expect(notices.first?.argument("linkedMarkdown") == "model.reasonMarkdown")
    #expect(
      notices.first?.trailingClosureBody == "TranslateKeyAccessoryModel.openAIPolish(navigation)")
    #expect(
      calls.calls.contains {
        $0.memberName == "accessibilityLabel"
          && $0.description.contains("model.changeAccessibilityLabel")
      })
    #expect(
      calls.calls.contains {
        $0.memberName == "sheet" && $0.argument("onDismiss") == "returnFocusToChange"
      })
    // #5374: the note and the language line are the two branches of one `model.showsReason`.
    let accessoryIfs = IfCollector(viewMode: .sourceAccurate)
    accessoryIfs.walk(accessory)
    let noteIf = try #require(
      accessoryIfs.ifs.first { $0.conditions.trimmedDescription == "model.showsReason" })
    #expect(noteIf.body.trimmedDescription.contains("InsetNotice("))
    #expect(!noteIf.body.trimmedDescription.contains("settingsButton"))
    let languageBranch = try #require(noteIf.elseBody?.trimmedDescription)
    #expect(languageBranch.contains("settingsButton") && !languageBranch.contains("InsetNotice"))
    // The key field is drawn only while it can capture, and the accessory is mounted in both
    // states with the row's own eligibility (one read, no second one on the page).
    let rowCalls = CallCollector(viewMode: .sourceAccurate)
    rowCalls.walk(row)
    #expect(!rowCalls.calls.contains { $0.memberName == "disabled" })
    let recorder = try #require(rowCalls.calls.first { $0.calleeName == "HotkeyRecorderView" })
    #expect(recorder.argument("unavailableReason") == nil)
    let rowIfs = IfCollector(viewMode: .sourceAccurate)
    rowIfs.walk(row)
    let fieldIf = try #require(
      rowIfs.ifs.first { $0.conditions.trimmedDescription == "captureEnabled" })
    #expect(fieldIf.body.statements.trimmedDescription == "recorder" && fieldIf.elseBody == nil)
    let accessoryCall = try #require(
      rowCalls.calls.first { $0.calleeName == "TranslateKeyLanguageAccessory" })
    #expect(accessoryCall.argument("isEligible") == "captureEnabled")
    let accessoryIf = try #require(
      rowIfs.ifs.first { $0.conditions.trimmedDescription == "role == .recordTranslated" })
    #expect(accessoryIf.body.trimmedDescription.contains("TranslateKeyLanguageAccessory("))
    #expect(!source.contains("accessory: AnyView"), "the page hands the row no accessory")
  }

  @Test("The old AI Polish translation picker and its map node are gone")
  func oldPickerIsGone() throws {
    #expect(SettingsMapID(rawValue: "dictationOutputLanguage") == nil)
    #expect(SettingsMap.nodes.allSatisfy { $0.id.rawValue != "dictationOutputLanguage" })
    let url = RepoRoot.sourceURL(
      "Sources/EnviousWisprAppKit/Views/Settings/AIPolishSettingsView.swift")
    let parsed = CachedSwiftParser.parse(source: try String(contentsOf: url, encoding: .utf8))
    let code = CommentStripper().rewrite(parsed).description
    #expect(code.contains("struct AIPolishSettingsView"), "positive control: the page was read")
    for gone in [
      "dictationOutputLanguage", "translateKeyTarget", "translationLabel", "canTranslate",
      "translationLanguageRows",
    ] {
      #expect(!code.contains(gone), "AI Polish still has \(gone)")
    }
  }

  @Test("A comment cannot satisfy the row check")
  func commentsCannotSatisfyTheRowCheck() throws {
    let finder = RowFinder(viewMode: .sourceAccurate)
    finder.walk(
      CachedSwiftParser.parse(
        source: """
          // KeybindSettingsRow(role: .quickAdd)
          /* KeybindSettingsRow(role: .cancel) */
          KeybindSettingsRow(role: .record) // KeybindSettingsRow(role: .copyLast)
          """))
    let actual = try #require(finder.rows.count == 1 ? finder.rows.first : nil)
    #expect(actual.arguments.first?.expression.trimmedDescription == ".record")
    let block = try Self.rowBlock(role: "quickAdd")
    #expect(block.contains("//") == false)
    #expect(block.contains("role: .quickAdd"), "the strip must not have eaten the code too")
  }
}

/// Drops every COMMENT and nothing else.
///
/// Comments are trivia in SwiftSyntax, so filtering the comment PIECES removes all of their
/// spellings at once — line, block, doc, and trailing — while spaces and newlines survive untouched.
/// Dropping trivia wholesale was tried first and is wrong for this job: it collapses the spacing the
/// assertions read, so `accessibilityLabel: "x"` comes back as `accessibilityLabel : "x"` and every
/// match fails. The failure was loud, which is the only reason that draft cost minutes.
private final class CommentStripper: SyntaxRewriter {
  private func withoutComments(_ trivia: Trivia) -> Trivia {
    Trivia(
      pieces: trivia.filter { piece in
        switch piece {
        case .lineComment, .blockComment, .docLineComment, .docBlockComment: false
        default: true
        }
      })
  }

  override func visit(_ token: TokenSyntax) -> TokenSyntax {
    token
      .with(\.leadingTrivia, withoutComments(token.leadingTrivia))
      .with(\.trailingTrivia, withoutComments(token.trailingTrivia))
  }
}

/// Every `if` in a subtree (#5374: which branch draws the note, the language line, the key field).
private final class IfCollector: SyntaxVisitor {
  var ifs: [IfExprSyntax] = []
  override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
    ifs.append(node)
    return .visitChildren
  }
}

/// Every call in a subtree, with the bits the #5005 accessory checks read.
private final class CallCollector: SyntaxVisitor {
  struct Call {
    let node: FunctionCallExprSyntax
    var description: String { node.trimmedDescription }
    /// `.name(...)` or `base.name(...)`.
    var memberName: String? {
      node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }
    /// `Name(...)`.
    var calleeName: String? {
      node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
    }
    func argument(_ label: String) -> String? {
      node.arguments.first { $0.label?.text == label }?.expression.trimmedDescription
    }
    var firstArgument: String? { node.arguments.first?.expression.trimmedDescription }
    var trailingClosureBody: String {
      node.trailingClosure?.statements.trimmedDescription ?? ""
    }
  }
  var calls: [Call] = []
  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    calls.append(Call(node: node))
    return .visitChildren
  }
}

/// Item 11: the one line under Start / stop recording names the ACTIVE mode and spells the saved key.
@Suite("Recording guide line (controls item 11)", .tags(.productOutcome))
struct RecordingGuideCopyTests {
  @Test("Push to Talk says hold and release, with the key spelled out")
  func pushToTalkLine() {
    let line = RecordingGuideCopy.sentence(isPushToTalk: true, keys: "Right ⌥")
    #expect(line == "Hold Right ⌥ to record. Release to stop.")
  }

  @Test("Toggle says press once and again, with the key spelled out")
  func toggleLine() {
    let line = RecordingGuideCopy.sentence(isPushToTalk: false, keys: "Right ⌥")
    #expect(line == "Press Right ⌥ to start recording. Press again to stop.")
  }
}
