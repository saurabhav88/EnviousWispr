/// Password managers (#5556). The app never reads their screen, whatever the user's own list says.
///
/// Bundle identifiers come from each app's Homebrew cask, and from the app itself for Apple's two.
package enum PasswordApp {
  package static let bundleIdentifiers: Set<String> = [
    "com.apple.Passwords",
    "com.apple.keychainaccess",
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.bitwarden.desktop",
    "com.hicknhacksoftware.MacPass",
    "com.keepersecurity.passwordmanager",
    "com.lastpass.LastPass",
    "com.lastpass.lastpassmacdesktop",
    "com.nordsec.nordpass",
    "com.sibersystems.RoboFormMac",
    "com.SiberSystems.RoboForm",
    "in.sinew.Enpass-Desktop",
    "in.sinew.Enpass-Desktop.App",
    "me.proton.pass.electron",
    "org.keepassx.keepassxc",
    "org.keepassxc.keepassxc",
  ]

  package static func contains(_ bundleID: String) -> Bool {
    bundleIdentifiers.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
  }
}
