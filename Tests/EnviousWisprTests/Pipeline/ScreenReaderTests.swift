import ApplicationServices
import EnviousWisprCore
import EnviousWisprStorage
import Foundation
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprServices

/// #5556: when this fails, the app looks at a screen the user told it to leave alone, or an ordinary
/// text box is treated as an email.
@MainActor
@Suite("What the app may see of the screen (#5556)", .tags(.productOutcome))
struct ScreenReaderTests {
  /// A made-up screen. Every question about it is counted, and so is the load of the name check.
  private final class Screen: @unchecked Sendable {
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    var isTrusted = true
    var isSecureInputOn = false
    var subrole: (AXError, CFTypeRef?) = (.noValue, nil)
    var role = "AXTextArea"
    var isSettable = false
    var page: String?
    /// Holds the read at its first question until the test lets go.
    var gate: DispatchSemaphore?

    nonisolated(unsafe) static let box = AXUIElementCreateApplication(101)
    nonisolated(unsafe) static let web = AXUIElementCreateApplication(102)

    var system: ScreenReader.System {
      ScreenReader.System(
        isTrusted: { self.isTrusted },
        isSecureInputOn: { self.isSecureInputOn },
        focusedElement: { _, _ in
          self.requests.withLock { $0.append("focus") }
          self.gate?.wait()
          return Self.box
        },
        attribute: { element, name, _ in
          self.requests.withLock { $0.append(name) }
          let isBox = CFEqual(element, Self.box)
          switch name {
          case kAXSubroleAttribute: return self.subrole
          case kAXRoleAttribute: return (.success, (isBox ? self.role : "AXWebArea") as CFString)
          case kAXParentAttribute where isBox && self.page != nil: return (.success, Self.web)
          case kAXURLAttribute where !isBox:
            return (.success, self.page.flatMap(URL.init(string:)) as CFTypeRef?)
          default: return (.noValue, nil)
          }
        },
        isSettable: { _, _, _ in self.isSettable },
        lineEdges: { _ in nil },
        wait: { _ in })
    }

    @MainActor func load() { requests.withLock { $0.append("load") } }
    @MainActor func loadCode() { requests.withLock { $0.append("load code") } }
  }

  private static func target(_ bundleID: String?, remote: Bool = false) -> ScreenReader.Target {
    ScreenReader.Target(pid: 1, bundleID: bundleID, isRemoteDesktop: remote)
  }

  private static func read(
    _ screen: Screen, in bundleID: String = "com.google.Chrome"
  ) async -> ScreenReader {
    let reader = ScreenReader(system: screen.system)
    await reader.begin(
      target(bundleID), enabled: true, skippedApps: [], willReadNames: screen.load)?.value
    return reader
  }

  @Test("Nothing is asked of a screen that is off limits")
  func refusesBeforeAsking() async {
    let mail = Self.target("com.apple.mail")
    let cases:
      [(String, ScreenReader.Target?, Bool, [String], (Screen) -> Void, ScreenReader.Outcome)] =
        [
          ("switch off", mail, false, [], { _ in }, .off),
          ("no permission", mail, true, [], { $0.isTrusted = false }, .noAccess),
          ("skipped app", mail, true, ["COM.apple.Mail"], { _ in }, .skipped),
          ("password app", Self.target("com.1password.1password"), true, [], { _ in }, .skipped),
          ("our own app", Self.target("com.enviouswispr.app"), true, [], { _ in }, .skipped),
          ("remote desktop", Self.target("com.x.y", remote: true), true, [], { _ in }, .skipped),
          ("password entry", mail, true, [], { $0.isSecureInputOn = true }, .skipped),
          ("unknown app", Self.target(nil), true, [], { _ in }, .unreadable),
          ("no app", nil, true, [], { _ in }, .unreadable),
        ]
    for (name, target, enabled, skipped, change, expected) in cases {
      let screen = Screen()
      change(screen)
      let reader = ScreenReader(system: screen.system)
      await reader.begin(
        target, enabled: enabled, skippedApps: skipped, willReadNames: screen.load)?.value
      #expect(reader.outcome == expected, "\(name)")
      #expect(screen.requests.withLock { $0 } == [], "\(name)")
      #expect(!reader.isMailBody(Screen.box), "\(name)")
    }
  }

  @Test("A password box, or a box that may be one, is asked nothing more")
  func stopsAtAPasswordBox() async {
    for subrole: (AXError, CFTypeRef?) in [
      (.success, kAXSecureTextFieldSubrole as CFString), (.cannotComplete, nil),
    ] {
      let screen = Screen()
      screen.subrole = subrole
      let reader = await Self.read(screen, in: "com.apple.mail")
      #expect(reader.outcome == .skipped)
      #expect(screen.requests.withLock { $0 } == ["focus", kAXSubroleAttribute])
    }
  }

  @Test("The message box is an email, in a mail app and on a mail page")
  func findsTheMessage() async {
    let cases: [(app: String, role: String, settable: Bool, page: String?, isMail: Bool)] = [
      ("com.apple.mail", "AXWebArea", true, nil, true),
      ("com.apple.mail", "AXWebArea", false, nil, false),
      ("com.apple.mail", "AXTextField", true, nil, false),
      ("com.microsoft.Outlook", "AXTextArea", true, nil, true),
      ("com.google.Chrome", "AXTextArea", true, "https://mail.google.com/mail/u/0/#inbox", true),
      ("com.google.Chrome", "AXTextField", true, "https://mail.google.com/mail/u/0/#inbox", false),
      ("com.google.Chrome", "AXTextArea", true, "https://mail.google.com/mail/u/0/#chat/x", false),
      ("com.google.Chrome", "AXTextArea", true, "https://mail.google.com.example.com/mail", false),
      ("org.mozilla.firefox", "AXTextArea", true, "https://outlook.office.com/mail/", true),
      ("org.mozilla.firefox", "AXTextArea", true, "https://outlook.office.com/calendar/", false),
      ("com.apple.Safari", "AXTextArea", true, "https://docs.google.com/document/d/1", false),
      ("com.tinyspeck.slackmacgap", "AXTextArea", true, nil, false),
    ]
    for item in cases {
      let screen = Screen()
      (screen.role, screen.isSettable, screen.page) = (item.role, item.settable, item.page)
      let reader = await Self.read(screen, in: item.app)
      #expect(reader.outcome == .ready, "\(item)")
      #expect(reader.isMailBody(Screen.box) == item.isMail, "\(item)")
      #expect(!reader.isMailBody(Screen.web), "another box, \(item)")
    }
  }

  @Test("A slow answer is not used, and a late one never reaches the next dictation")
  func neverWaits() async {
    let screen = Screen()
    let gate = DispatchSemaphore(value: 0)
    screen.gate = gate
    let reader = ScreenReader(system: screen.system)
    let read = reader.begin(Self.target("com.apple.mail"), enabled: true, skippedApps: [])
    #expect(reader.outcome == .late)
    #expect(!reader.isMailBody(Screen.box))
    reader.end()
    gate.signal()
    await read?.value
    #expect(!reader.isMailBody(Screen.box))
    // None when the take ended before the read had started.
    #expect(screen.requests.withLock { $0.count } <= 1, "the old read asks nothing more")
  }

  private typealias Window = [pid_t: (answers: [String: CFTypeRef], children: [pid_t])]

  /// A window with names in it. 101 is the text box, 110 the part around it, which also lists itself.
  private static let window: Window = {
    func at(_ y: CGFloat) -> CFTypeRef {
      var point = CGPoint(x: 10, y: y)
      return AXValueCreate(.cgPoint, &point)!
    }
    var size = CGSize(width: 100, height: 100)
    let small: CFTypeRef = AXValueCreate(.cgSize, &size)!
    size = CGSize(width: 800, height: 600)
    let large: CFTypeRef = AXValueCreate(.cgSize, &size)!
    let (group, root) = (AXUIElementCreateApplication(110), AXUIElementCreateApplication(120))
    func text(_ value: String, y: CGFloat = 10) -> [String: CFTypeRef] {
      [
        kAXRoleAttribute: kAXStaticTextRole as CFString, kAXValueAttribute: value as CFString,
        kAXPositionAttribute: at(y), kAXSizeAttribute: small,
      ]
    }
    return [
      101: (
        [
          kAXRoleAttribute: kAXTextAreaRole as CFString, kAXParentAttribute: group,
          kAXWindowAttribute: root,
        ], []
      ),
      110: (
        [kAXRoleAttribute: kAXGroupRole as CFString, kAXParentAttribute: root],
        [101, 110, 111, 112, 113, 114, 115]
      ),
      111: (text("SessionStore.swift"), []),
      112: (
        text("SecretToken").merging([
          kAXRoleAttribute: kAXTextFieldRole as CFString,
          kAXSubroleAttribute: kAXSecureTextFieldSubrole as CFString,
        ]) { $1 }, []
      ),
      113: (text("ScrolledAway", y: 5_000), []),
      114: (text("Bryan Keller"), []),
      115: (text("n8n"), []),
      120: (
        [
          kAXRoleAttribute: kAXWindowRole as CFString,
          kAXTitleAttribute: "token_budget.swift" as CFString,
          kAXPositionAttribute: at(0), kAXSizeAttribute: large,
        ], [110]
      ),
    ]
  }()

  /// `screen` with that window around its text box. `onWindow` runs at the first question about it.
  private static func withWindow(
    _ screen: Screen, _ window: Window = window, onWindow: @escaping @Sendable () -> Void = {}
  ) -> ScreenReader.System {
    nonisolated(unsafe) let window = window
    @Sendable func id(_ element: AXUIElement) -> pid_t {
      var id: pid_t = 0
      AXUIElementGetPid(element, &id)
      return id
    }
    var system = screen.system
    system.values = { element, names, _ in
      if names == [kAXWindowAttribute] { onWindow() }
      let id = id(element)
      screen.requests.withLock { $0 += names.map { "\(id) \($0)" } }
      return names.map { window[id]?.answers[$0] }
    }
    system.list = { element, _, part, _ in
      Array((window[id(element)]?.children ?? []).dropFirst(part.lowerBound).prefix(part.count))
        .map(AXUIElementCreateApplication)
    }
    system.words = { .sample }
    return system
  }

  @Test(
    "All names come from one look at what the window shows, and a password in it is never asked for",
    arguments: [
      "com.microsoft.VSCode", "com.jetbrains.goland", "com.apple.Terminal", "com.googlecode.iterm2",
      "com.mitchellh.ghostty", "com.openai.codex", "com.anthropic.claudefordesktop",
      "com.google.antigravity", "com.microsoft.Outlook", "com.google.Chrome",
    ])
  func readsTheNamesInTheWindow(app: String) async throws {
    let isEditor = ["com.microsoft.VSCode", "com.jetbrains.goland"].contains(app)
    let showsCode = !["com.microsoft.Outlook", "com.google.Chrome"].contains(app)
    let screen = Screen()
    let reader = ScreenReader(system: Self.withWindow(screen))
    await reader.begin(
      Self.target(app), enabled: true, skippedApps: [], willReadNames: screen.load,
      didSeeCodeNames: screen.loadCode)?.value

    let names = try #require(reader.fileNames)
    let requests = screen.requests.withLock { $0 }
    #expect(requests.filter { $0 == "111 \(kAXValueAttribute)" }.count == 1)
    #expect(requests.filter { $0 == "load" }.count == 1)
    for hidden in ["112", "113"] {
      for text in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
        #expect(!requests.contains("\(hidden) \(text)"))
      }
    }
    #expect(names.edits(in: "Open session store dot swift").map(\.shown) == ["SessionStore.swift"])
    let draft = reader.spelling?.draft("Ask Brian about lunch.", saved: [])
    #expect(draft?.text == "Ask Bryan about lunch.")
    // In a code editor such a word is code.
    let tool = reader.spelling?.draft("Open n eight n today.", saved: [])
    #expect((tool?.text == "Open n8n today.") == !isEditor)
    // Only where the window shows code, spoken words can be a name from it.
    let code = reader.codeNames?.draft("Raise the token budget.", saved: [])
    #expect(code?.questions.map(\.word) == (showsCode ? ["token_budget"] : nil))
    #expect(requests.contains("load code") == showsCode)
    reader.settingsChanged(enabled: false, skippedApps: [])
    #expect(reader.fileNames == nil && reader.codeNames == nil && reader.spelling == nil)
    #expect(!reader.isBox(Screen.box))
    // macOS 14 has no check for code names, so it reads none.
    await reader.begin(Self.target(app), enabled: true, skippedApps: [])?.value
    #expect(reader.fileNames != nil && reader.codeNames == nil)
  }

  @Test(
    "A long text is read around the cursor, and from its start when the app gives an impossible place",
    arguments: [
      (5_000, nil, 3_000), (5_000, 6_000, 6_000), (5_000, NSNotFound, 3_000), (NSNotFound, nil, 0),
      (Int.min, -1, 0),
    ] as [(Int, Int?, Int)])
  func readsLongText(cursor: Int, visible: Int?, from: Int) async throws {
    func range(_ location: Int) throws -> CFTypeRef {
      var range = CFRange(location: location, length: 10)
      return try #require(AXValueCreate(.cfRange, &range))
    }
    var window = Self.window
    window[101]?.answers[kAXNumberOfCharactersAttribute] = 9_000 as CFNumber
    window[101]?.answers[kAXSelectedTextRangeAttribute] = try range(cursor)
    window[101]?.answers["AXVisibleCharacterRange"] = try visible.map(range)
    var system = Self.withWindow(Screen(), window)
    let starts = OSAllocatedUnfairLock(initialState: [Int]())
    system.text = { _, range, _ in
      starts.withLock { $0.append(range.location) }
      return "far_away.txt"
    }
    let reader = ScreenReader(system: system)
    await reader.begin(Self.target("com.microsoft.VSCode"), enabled: true, skippedApps: [])?.value
    #expect(starts.withLock { $0 } == [from])
    #expect(reader.fileNames?.edits(in: "Open far away dot txt").map(\.shown) == ["far_away.txt"])
  }

  @Test("A slow window gives the names near the text box before it is read to the end")
  func givesNamesOnTheWay() async {
    let rest = DispatchSemaphore(value: 0)
    var system = Self.withWindow(Screen())
    nonisolated(unsafe) let answers = system.values
    system.values = { element, names, timeout in
      if CFEqual(element, AXUIElementCreateApplication(114)) {
        rest.wait()
        rest.signal()
      }
      return answers(element, names, timeout)
    }
    let reader = ScreenReader(system: system, pace: .init(limit: 600, handOuts: [0]))
    let read = reader.begin(Self.target("com.microsoft.VSCode"), enabled: true, skippedApps: [])
    for _ in 0..<2_000 where reader.fileNames == nil {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(reader.fileNames != nil)
    func ask() -> String? { reader.spelling?.draft("Ask Brian about lunch.", saved: []).text }
    #expect(ask() != "Ask Bryan about lunch.", "that name was not read yet")
    rest.signal()
    await read?.value
    #expect(ask() == "Ask Bryan about lunch.")
  }

  @Test("A dictionary that hangs does not hide a file name that was read later")
  func givesFileNamesWhileTheDictionaryHangs() async {
    let (asked, dictionary) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    var system = Self.withWindow(Screen())
    nonisolated(unsafe) let answers = system.values
    system.values = { element, names, timeout in
      let found = answers(element, names, timeout)
      guard CFEqual(element, AXUIElementCreateApplication(114)),
        found.contains(where: { $0 != nil })
      else { return found }
      // The dictionary already has the names near the text box.
      asked.wait()
      asked.signal()
      return zip(names, found).map { name, answer in
        name == kAXValueAttribute ? "late_report.swift\nBryan Keller" as CFString : answer
      }
    }
    system.words = {
      asked.signal()
      dictionary.wait()
      dictionary.signal()
      return .sample
    }
    let reader = ScreenReader(system: system, pace: .init(limit: 600, handOuts: [0]))
    let read = reader.begin(Self.target("com.microsoft.VSCode"), enabled: true, skippedApps: [])
    func write() -> [String]? {
      reader.fileNames?.edits(in: "Open late report dot swift").map(\.shown)
    }
    for _ in 0..<2_000 where write() != ["late_report.swift"] {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(write() == ["late_report.swift"] && reader.spelling == nil)
    dictionary.signal()
    await read?.value
    #expect(write() == ["late_report.swift"])
    let draft = reader.spelling?.draft("Ask Brian about lunch.", saved: [])
    #expect(draft?.text == "Ask Bryan about lunch.")
  }

  @Test("Without the dictionary the file names still work")
  func readsWithoutWordKnowledge() async {
    var system = Self.withWindow(Screen())
    system.words = { nil }
    let reader = ScreenReader(system: system)
    await reader.begin(Self.target("com.microsoft.VSCode"), enabled: true, skippedApps: [])?.value
    #expect(reader.fileNames != nil && reader.spelling == nil)
  }

  @Test(
    "A dictation that is sure to end in another language looks at the text box only",
    arguments: [
      (nil, nil, true), ("en-GB", .german, true), ("de", .english, true), ("de", nil, false),
      ("de", .hindi, false),
    ] as [(String?, DictationTranslationTarget?, Bool)])
  func readsNoNamesInVain(
    spoken: String?, written: DictationTranslationTarget?, reads: Bool
  ) async {
    let config = DictationSessionConfig.testDefault(
      languageMode: spoken.map { .locked($0) } ?? .auto, translationTarget: written)
    let screen = Screen()
    let reader = ScreenReader(system: Self.withWindow(screen))
    await reader.begin(
      Self.target("com.microsoft.Outlook"), enabled: true, skippedApps: [],
      namesWanted: ScreenReader.canUseNames(config), willReadNames: screen.load)?.value
    #expect(reader.isMailBody(Screen.box))
    #expect((reader.fileNames != nil) == reads && (reader.spelling != nil) == reads)
    let requests = screen.requests.withLock { $0 }
    #expect(requests.contains("load") == reads)
    #expect(
      requests.contains { $0.first?.isNumber == true } == reads, "a question about the window")
  }

  #if DEBUG
    /// The driver as the app makes it. Only the screen, the text box's app and the model are made up.
    @Test(
      "A dictation reads the names and loads their check, but not when it ends in another language",
      arguments: [(LanguageMode.auto, true), (.locked("de"), false)])
    func dictationReadsTheNames(language: LanguageMode, reads: Bool) async {
      let loads = OSAllocatedUnfairLock(initialState: 0)
      var checks = KernelDictationDriverFactory.ScreenChecks()
      let check = ScreenNameCheck(
        load: {
          loads.withLock { $0 += 1 }
          throw OutputClassifierError.disabled(.missingFile)
        }, sound: { _, _ in (0, "", "", false) })
      let codeCheck = CodeNameCheck(resourceURL: nil)
      (checks.names, checks.codeNames) = (check, codeCheck)
      let audio = FakeAudioCapture()
      let driver = KernelDictationDriverFactory.makeForParakeet(
        inputs: .init(
          audioCapture: audio, asrManager: StubParakeetASRManager(),
          parakeetUpgrade: .legacyForTesting(),
          vadSignalSource: KernelDictationDriverFactory.makeSharedVADSignalSource(
            audioCapture: audio),
          historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: TranscriptStore()),
          keychainManager: KeychainManager(), localPolishers: .llamaForTests,
          captureTelemetry: CaptureTelemetryState(),
          pasteCompletionRegistry: PasteCompletionRegistry(),
          engineMutationScope: .alwaysAllowedForTesting, revealPatience: PasteRevealPatience(),
          snippetStartup: .alreadyReady, isSharedEngineHeldByOtherWorkload: { false },
          screenChecks: checks))
      let context = driver.contextForTesting
      #expect(context.screenNameCheck as? ScreenNameCheck === check, "delivery asks the same one")
      let reader = ScreenReader(system: Self.withWindow(Screen()))
      context.screenReader = reader

      let config = DictationSessionConfig.testDefault(
        screenAwareness: true, languageMode: language, llmProvider: .appleIntelligence)
      await driver.beginScreenRead(of: Self.target("com.microsoft.VSCode"), for: config)?.value
      await check.loading?.value
      #expect(reader.isBox(Screen.box))
      #expect((reader.fileNames != nil) == reads && (reader.spelling != nil) == reads)
      #expect(loads.withLock { $0 } == (reads ? 1 : 0))
      // Its load fails at once here, and a load that never began says so.
      await codeCheck.loading?.value
      await #expect(throws: reads ? SmallModelFailure.unavailable(.missingFile) : .notReady) {
        try await context.codeNameCheck?.decide([])
      }
      context.rememberedNameCheck = RememberedNameCheck(check)
      context.rememberedCodeNameCheck = RememberedNameCheck(codeCheck)
      driver.screenAwarenessChanged(enabled: false, skippedApps: [])
      #expect(context.rememberedNameCheck == nil, "the switch drops the answers with the names")
      #expect(context.rememberedCodeNameCheck == nil)
    }

    /// When this fails, a dictation on macOS 14 can stop the app.
    @Test("macOS 14 gets no small model, and later versions get both", arguments: [14, 15, 27])
    func smallModels(macOS: Int) {
      let checks = KernelDictationDriverFactory.makeScreenChecks(macOS: macOS)
      #expect((checks.names != nil) == (macOS > 14) && (checks.codeNames != nil) == (macOS > 14))
    }
  #endif

  @Test("To, Cc and Bcc name the receivers in a mail, and nobody outside one")
  func findsTheReceivers() async throws {
    let fields = [
      (kAXIdentifierAttribute, "toTextField"), (kAXIdentifierAttribute, "ccTextField"),
      (kAXIdentifierAttribute, "bccTextField"), (kAXDescriptionAttribute, "To:"),
      (kAXTitleAttribute, "Cc"), (kAXDescriptionAttribute, "Bcc recipients"),
      (kAXDescriptionAttribute, "Subject"),
    ]
    for (app, page, isMail) in [
      ("com.apple.mail", nil, true), ("com.tinyspeck.slackmacgap", nil, false),
      ("com.google.Chrome", "https://mail.google.com/mail/u/0/#inbox", true),
    ] {
      for (attribute, name) in fields {
        let screen = Screen()
        screen.page = page
        var window = Self.window
        window[111]?.answers = [
          kAXRoleAttribute: kAXTextFieldRole as CFString, attribute: name as CFString,
          kAXValueAttribute: "Mehwish Keller" as CFString,
        ]
        let reader = ScreenReader(system: Self.withWindow(screen, window))
        await reader.begin(Self.target(app), enabled: true, skippedApps: [])?.value
        // Only a receiver takes a greeting that sounds this different.
        let draft = try #require(reader.spelling).draft("Hi Mavis, are you free?", saved: [])
        let isReceiver = draft.text == "Hi Mehwish, are you free?"
        #expect(isReceiver == (isMail && name != "Subject"), "\(app) \(name)")
      }
    }
  }

  @Test("Each app shows in its own way who the message goes to")
  func findsTheReceiverInEachApp() async throws {
    let gmail = "https://mail.google.com/mail/u/0/#inbox"
    func field(_ text: String, in window: inout Window) {
      window[111] = (
        [
          kAXRoleAttribute: kAXTextFieldRole as CFString,
          kAXIdentifierAttribute: "Mail.toField" as CFString,
          kAXValueAttribute: "\u{FFFC}" as CFString,
        ], [116]
      )
      window[116] = (
        [kAXRoleAttribute: kAXTextFieldRole as CFString, kAXValueAttribute: text as CFString], []
      )
    }
    func line(_ text: String, in window: inout Window) {
      window[111]?.answers[kAXValueAttribute] = text as CFString
    }
    func title(_ text: String, in window: inout Window) {
      window[120]?.answers[kAXTitleAttribute] = text as CFString
    }
    let cases:
      [(
        app: String, page: String?, show: (String, inout Window) -> Void, text: String, found: Bool
      )] =
        [
          ("com.apple.mail", nil, field, "Mehwish Keller", true),
          ("com.google.Chrome", gmail, line, "Mehwish Keller (mehwish@example.com)", true),
          ("com.google.Chrome", nil, line, "Mehwish Keller (mehwish@example.com)", false),
          ("com.google.Chrome", gmail, line, "Mehwish Keller (from the office)", false),
          ("com.apple.MobileSMS", nil, title, "Mehwish Keller", true),
          ("com.example.chat", nil, title, "Mehwish Keller", false),
          ("com.hnc.Discord", nil, title, "@Mehwish Keller - Discord", true),
          ("com.hnc.Discord", nil, title, "#general | Mehwish Keller - Discord", false),
        ]
    for item in cases {
      let screen = Screen()
      screen.page = item.page
      var window = Self.window
      item.show(item.text, &window)
      let reader = ScreenReader(system: Self.withWindow(screen, window))
      await reader.begin(Self.target(item.app), enabled: true, skippedApps: [])?.value
      let draft = try #require(reader.spelling).draft("Hi Mavis, are you free?", saved: [])
      #expect(
        (draft.text == "Hi Mehwish, are you free?") == item.found, "\(item.app) \(item.text)")
    }
  }

  @Test("A line without a value gives its description")
  func readsDescriptions() async throws {
    var window = Self.window
    window[114]?.answers[kAXValueAttribute] = nil
    window[114]?.answers[kAXDescriptionAttribute] = "Bryan Keller" as CFString
    let reader = ScreenReader(system: Self.withWindow(Screen(), window))
    await reader.begin(Self.target("com.apple.MobileSMS"), enabled: true, skippedApps: [])?.value
    let draft = try #require(reader.spelling).draft("Ask Brian about lunch.", saved: [])
    #expect(draft.text == "Ask Bryan about lunch.")
  }

  @Test("The names of an ended dictation never reach the next one")
  func dropsLateNames() async {
    let gate = DispatchSemaphore(value: 0)
    let (asked, ask) = AsyncStream.makeStream(of: Void.self)
    let reader = ScreenReader(
      system: Self.withWindow(Screen()) {
        ask.yield()
        gate.wait()
      })
    let read = reader.begin(Self.target("com.microsoft.VSCode"), enabled: true, skippedApps: [])
    for await _ in asked { break }
    #expect(reader.outcome == .ready && reader.fileNames == nil)
    reader.end()
    gate.signal()
    await read?.value
    #expect(reader.fileNames == nil && reader.spelling == nil)
  }

  @Test("Turning the switch off or skipping the app also ends the dictation in progress")
  func settingsReachTheTake() async {
    let off = await Self.read(Screen(), in: "com.apple.mail")
    #expect(off.isMailBody(Screen.box))
    off.settingsChanged(enabled: false, skippedApps: [])
    #expect(off.outcome == .off && !off.isMailBody(Screen.box))

    let skipped = await Self.read(Screen(), in: "com.apple.mail")
    skipped.settingsChanged(enabled: true, skippedApps: ["com.apple.mail"])
    #expect(skipped.outcome == .skipped && !skipped.isMailBody(Screen.box))
  }
}
