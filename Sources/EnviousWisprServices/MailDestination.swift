import Foundation

/// Answers one question for #5556: is the text box the user dictates into the message of an email?
///
/// Pure. `ScreenReader` supplies what Accessibility said. Every uncertain answer is "no", so a mail
/// app or site that is not listed here behaves as it always did.
package enum MailDestination {
  /// Mac apps whose only long text box is an email message.
  package static let appBundleIdentifiers: Set<String> = [
    "ch.protonmail.desktop",
    "com.apple.mail",
    "com.edisonmail.edisonmail",
    "com.emclient.mail.client",
    "com.frontapp.Front",
    "com.hey.app.desktop",
    "com.mailspring.mailspring",
    "com.microsoft.Outlook",
    "com.mimestream.Mimestream",
    "com.missiveapp.osx",
    "com.postbox-inc.postbox",
    "com.readdle.SparkDesktop",
    "com.readdle.smartemail-Mac",
    "com.superhuman.electron",
    "io.canarymail.mac",
    "it.bloop.airmail2",
    "org.mozilla.thunderbird",
  ]

  /// A web mail site. `paths` is set where the same host also serves a calendar, chat or files.
  private struct Site {
    let host: String
    var paths: [String] = []
  }

  private static let sites: [Site] = [
    Site(host: "mail.google.com", paths: ["/mail"]),
    Site(host: "outlook.live.com", paths: ["/mail", "/owa"]),
    Site(host: "outlook.office.com", paths: ["/mail", "/owa"]),
    Site(host: "outlook.office365.com", paths: ["/mail", "/owa"]),
    Site(host: "outlook.cloud.microsoft", paths: ["/mail"]),
    Site(host: "www.icloud.com", paths: ["/mail"]),
    Site(host: "mail.superhuman.com"),
    Site(host: "mail.yahoo.com"),
    Site(host: "mail.aol.com"),
    Site(host: "mail.proton.me"),
    Site(host: "mail.zoho.com"),
    Site(host: "mail.zoho.eu"),
    Site(host: "mail.missiveapp.com"),
    Site(host: "app.hey.com"),
    Site(host: "app.fastmail.com", paths: ["/mail"]),
    Site(host: "app.tuta.com"),
    Site(host: "app.frontapp.com"),
    Site(host: "app.shortwave.com"),
  ]

  /// Chat inside a mail page. One of these above the text box means "not an email".
  private static let chatHosts: Set<String> = ["chat.google.com", "teams.microsoft.com"]

  /// The focused text box, as Accessibility describes it.
  package struct Field: Equatable, Sendable {
    package let role: String
    /// Whether the app lets the box's value be set. Apple Mail's message is a web area: it can be
    /// set while composing and not while reading.
    package let isValueSettable: Bool

    package init(role: String, isValueSettable: Bool) {
      self.role = role
      self.isValueSettable = isValueSettable
    }
  }

  package static func isAppListed(_ bundleID: String) -> Bool {
    appBundleIdentifiers.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
  }

  /// A long text box, or a page being edited. A subject line, an address row, a search box and a
  /// browser's address bar are all single-line fields, so none of them passes.
  package static func isMessageBox(_ field: Field) -> Bool {
    switch field.role {
    case "AXTextArea": true
    case "AXWebArea": field.isValueSettable
    default: false
    }
  }

  /// `pages`: the address of every page that encloses the text box.
  package static func isWebMail(pages: [URL]) -> Bool {
    guard !pages.contains(where: isChat) else { return false }
    return pages.contains(where: isMail)
  }

  private static func isMail(_ page: URL) -> Bool {
    guard page.scheme?.lowercased() == "https", let host = page.host()?.lowercased() else {
      return false
    }
    return sites.contains { site in
      guard site.host == host else { return false }
      let path = page.path().lowercased()
      return site.paths.isEmpty || site.paths.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
  }

  private static func isChat(_ page: URL) -> Bool {
    guard let host = page.host()?.lowercased() else { return false }
    if chatHosts.contains(host) { return true }
    // Gmail shows its chat at `mail.google.com/mail/u/0/#chat/...`.
    return host == "mail.google.com"
      && (page.fragment()?.lowercased().hasPrefix("chat") == true
        || page.path().lowercased().hasPrefix("/chat"))
  }
}
