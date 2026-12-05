// #2705 test fixture, NOT part of any compiled target (lives outside every
// Tuist `sources` glob — see Project.swift). Invoked at test runtime with
// `swift Tests/Fixtures/frozen-app/FrozenAppHelper.swift`, never compiled in.
//
// A minimal, real AppKit app: nothing more than what an ordinary macOS app
// needs to register with the Accessibility subsystem and become a genuine
// target for `AXUIElementCreateApplication(pid)`. It does NOT freeze itself —
// the test freezes it from outside with SIGSTOP once it has confirmed the
// process is a real, responsive AX target, which is the actual shape of a
// third-party app that stops answering: the process is alive, just not
// servicing its run loop, whatever the reason.
//
// Optional flags:
// - `--with-editor`: installs a real menu bar (with Edit > Paste ⌘V after dummy menus) and
//   an activated window containing a first-responder editor so menu probing, `AXPress`,
//   `AXObserver`, and AppleScript `click menu item "Paste"` can be exercised against a real app.
//   The custom `paste(_:)` action prints `PASTE_INVOKED count=<n>` to stdout without touching
//   `NSPasteboard.general`.
// - `--no-paste-menu`: installs multiple top-level menus without any ⌘V Paste item so
//   `findPasteMenuItem` must traverse multiple menus before terminating.
import Cocoa

final class FixtureEditorView: NSTextView {
  private(set) var pasteCount = 0

  override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(paste(_:)) { return true }
    return super.validateMenuItem(menuItem)
  }

  override func paste(_ sender: Any?) {
    pasteCount += 1
    let existing = string
    string = existing + "[pasted-\(pasteCount)]"
    FileHandle.standardOutput.write(Data("PASTE_INVOKED count=\(pasteCount)\n".utf8))
    fflush(stdout)
  }
}

final class FixtureAppDelegate: NSObject, NSApplicationDelegate {
  let withEditor: Bool
  let omitPasteItem: Bool
  var window: NSWindow?
  var editor: FixtureEditorView?

  init(withEditor: Bool, omitPasteItem: Bool) {
    self.withEditor = withEditor
    self.omitPasteItem = omitPasteItem
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard withEditor || omitPasteItem else { return }

    let mainMenu = NSMenu()
    for title in ["App", "File", "View", "Window"] {
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let submenu = NSMenu(title: title)
      submenu.addItem(NSMenuItem(title: "\(title) Item 1", action: nil, keyEquivalent: ""))
      submenu.addItem(NSMenuItem(title: "\(title) Item 2", action: nil, keyEquivalent: ""))
      item.submenu = submenu
      mainMenu.addItem(item)
    }

    if withEditor {
      let editRoot = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
      let editMenu = NSMenu(title: "Edit")
      editMenu.autoenablesItems = true
      let pasteItem = NSMenuItem(
        title: "Paste", action: #selector(FixtureEditorView.paste(_:)), keyEquivalent: "v")
      pasteItem.keyEquivalentModifierMask = [.command]
      editMenu.addItem(pasteItem)
      editRoot.submenu = editMenu
      mainMenu.addItem(editRoot)

      let win = NSWindow(
        contentRect: NSRect(x: 80, y: 80, width: 320, height: 180),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false)
      let textView = FixtureEditorView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
      win.contentView = textView
      win.makeKeyAndOrderFront(nil)
      win.makeFirstResponder(textView)
      self.window = win
      self.editor = textView
    }

    NSApp.mainMenu = mainMenu
  }
}

let args = Set(CommandLine.arguments.dropFirst())
let withEditor = args.contains("--with-editor")
let omitPasteItem = args.contains("--no-paste-menu")

let app = NSApplication.shared
let delegate = FixtureAppDelegate(withEditor: withEditor, omitPasteItem: omitPasteItem)
app.delegate = delegate
app.setActivationPolicy(withEditor ? .regular : .accessory)
app.run()
