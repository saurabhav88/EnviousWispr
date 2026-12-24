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
