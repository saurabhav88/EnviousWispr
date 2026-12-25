/// Code editors (#5556). Only here is "session store" also the name of something in the code.
package enum CodingApp {
  private static let bundleIdentifiers: Set<String> = [
    "com.apple.dt.xcode",
    "com.exafunction.windsurf",
    "com.google.android.studio",
    "com.google.antigravity-ide",
    "com.microsoft.vscode",
    "com.microsoft.vscodeinsiders",
    "com.panic.nova",
    "com.sublimetext.3",
    "com.sublimetext.4",
    "com.todesktop.230313mzl4w4u92",  // Cursor
    "com.vscodium",
    "dev.zed.zed",
  ]

  package static func contains(_ bundleID: String) -> Bool {
    let id = bundleID.lowercased()
    return bundleIdentifiers.contains(id) || id.hasPrefix("com.jetbrains.")
  }
}

/// Apps whose window shows code: the editors, the terminals and the apps of coding agents (#5556). Only here
/// can spoken words become a name from the code.
package enum CodeNameApp {
  private static let agents: Set<String> = [
    "com.anthropic.claudefordesktop",
    "com.google.antigravity",
    "com.openai.codex",
  ]

  package static func contains(_ bundleID: String) -> Bool {
    CodingApp.contains(bundleID) || TerminalSurface(bundleIdentifier: bundleID) != nil
      || agents.contains(bundleID.lowercased())
  }
}
