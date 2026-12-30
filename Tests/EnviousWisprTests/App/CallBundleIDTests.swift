import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4840: when these fail, a call in one browser is looked for in another browser's window, so
/// it is never noticed. Dia's helpers carry Arc's helper bundle id; only the app folder they live
/// in tells the two apart. Paths are the ones Core Audio reported on a Mac running both.
@Suite("Call app name from the helper's app folder", .tags(.productOutcome))
struct CallBundleIDTests {
  private static let installed: [String: String] = [
    "/Applications/Dia.app": "company.thebrowser.dia",
    "/Applications/Arc.app": "company.thebrowser.browser",
    "/Applications/Google Chrome.app": "com.google.Chrome",
    "/Applications/zoom.us.app": "us.zoom.xos",
    "/Applications/Some Other App.app": "com.example.other",
  ]

  private static func name(_ bundle: String, _ path: String?) -> String? {
    CallSourceDiscovery.callBundleID(
      bundle: bundle, executablePath: path, bundleIDAt: { installed[$0] })
  }

  private static func browser(_ bundle: String, _ path: String?) -> CallAppCatalog.Rule? {
    name(bundle, path).flatMap(CallAppCatalog.rule(forBundleID:))
  }

  private static let aperitif =
    "Contents/Frameworks/ArcCore.framework/Versions/A/Helpers/Browser Helper (Aperitif).app/"
    + "Contents/MacOS/Browser Helper (Aperitif)"

  @Test("A Dia helper reporting Arc's helper id is Dia")
  func diaHelperIsDia() {
    #expect(
      Self.browser("company.thebrowser.browser.helper", "/Applications/Dia.app/" + Self.aperitif)
        == .browser(.dia))
  }

  @Test("An Arc helper is still Arc")
  func arcHelperIsArc() {
    #expect(
      Self.browser("company.thebrowser.browser.helper", "/Applications/Arc.app/" + Self.aperitif)
        == .browser(.arc))
  }

  @Test("A Chrome helper inside Chrome stays Chrome")
  func chromeHelperIsChrome() {
    let path =
      "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/"
      + "Versions/131.0.6778.86/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
    #expect(Self.browser("com.google.Chrome.helper", path) == .browser(.chrome))
  }

  @Test("A process outside any app folder keeps its own id (Safari's WebKit audio process)")
  func outsideAnyAppKeepsOwnID() {
    let path =
      "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/"
      + "com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
    #expect(Self.name("com.apple.WebKit.GPU", path) == "com.apple.webkit.gpu")
    #expect(Self.name("com.apple.WebKit.GPU", nil) == "com.apple.webkit.gpu")
  }

  @Test("A known helper inside an app the catalog does not know keeps its own id")
  func unknownOwnerKeepsOwnID() {
    #expect(
      Self.browser(
        "company.thebrowser.browser.helper", "/Applications/Some Other App.app/" + Self.aperitif)
        == .browser(.arc))
  }

  @Test("A helper with no id of its own takes its app's id")
  func namelessHelperTakesAppID() {
    let path = "/Applications/zoom.us.app/Contents/Frameworks/cpthost.app/Contents/MacOS/cpthost"
    #expect(Self.name("", path) == "us.zoom.xos")
  }

  /// #5319: Yab 0.51.0 nests YabCore.app, which runs Chromium and holds the microphone, inside
  /// yab.app, which owns the window with the page. Paths and ids from a live Jitsi call.
  @Test("Yab's YabCore holds the microphone, and the outer Yab window is the one read")
  func yabCoreIsHolderOnly() {
    let yab = "/Applications/yab.app"
    let core = yab + "/Contents/Frameworks/YabCore.app"
    #expect(
      CallSourceDiscovery.callBundleID(
        bundle: "dev.serafim.fast.core", executablePath: core + "/Contents/MacOS/YabCore",
        bundleIDAt: { $0 == yab ? "dev.serafim.fast" : nil }) == "dev.serafim.fast")
    #expect(CallAppCatalog.rule(forBundleID: "dev.serafim.fast.core") == .browser(.yab))
    // Running apps a Yab call shows: the outer app (pid 61785) and YabCore (63046, the holder,
    // started by the outer app). Only browser apps are window-owner candidates.
    let running: [(pid: Int32, bundle: String, path: String)] = [
      (61785, "dev.serafim.fast", yab), (63046, "dev.serafim.fast.core", core),
    ]
    let copies = running.filter { CallAppCatalog.Browser.yab.appBundleIDs.contains($0.bundle) }
      .map { (pid: $0.pid, bundlePath: Optional($0.path)) }
    #expect(
      CallEvidenceReader.chooseBrowserCopy(
        holderPID: 63046, ancestorPIDs: [61785], copies: copies, holderAppPath: yab) == 61785)
  }

  @Test("Custom call apps match enclosing app or exact ID only, never unrelated prefixes")
  func customAppExactMatchAndOwner() {
    let custom: Set<String> = ["com.vendor.dialer"]
    #expect(
      CallSourceDiscovery.callBundleID(
        bundle: "com.vendor.dialer.helper",
        executablePath: "/Applications/Dialer.app/Contents/MacOS/helper",
        customBundleIDs: custom,
        bundleIDAt: { $0 == "/Applications/Dialer.app" ? "com.vendor.dialer" : nil })
        == "com.vendor.dialer")
    #expect(
      CallAppCatalog.rule(forBundleID: "com.vendor.dialer", customBundleIDs: custom)
        == .customApp(bundleID: "com.vendor.dialer"))
    #expect(
      CallAppCatalog.rule(forBundleID: "com.vendor.dialer.other", customBundleIDs: custom) == nil)
    #expect(
      CallSourceDiscovery.callBundleID(
        bundle: "com.vendor.dialer.other",
        executablePath: "/Applications/Other.app/Contents/MacOS/Other",
        customBundleIDs: custom,
        bundleIDAt: { _ in "com.vendor.other" }) == nil)
    #expect(
      CallAppCatalog.normalizedCustomBundleIDs(
        [" COM.Vendor.Dialer ", "us.zoom.xos", "com.vendor.dialer", "bad,id", "com.me.app"],
        ownBundleID: "com.me.app") == ["com.vendor.dialer"])
    #expect(
      CallAppCatalog.validateCustomBundleID(" COM.Vendor.Dialer ", ownBundleID: "com.me.app")
        == .valid("com.vendor.dialer"))
    #expect(
      CallAppCatalog.validateCustomBundleID("bad,id", ownBundleID: "com.me.app") == .invalid)
    #expect(
      CallAppCatalog.validateCustomBundleID("   ", ownBundleID: "com.me.app") == .invalid)
    #expect(
      CallAppCatalog.validateCustomBundleID("com.me.app", ownBundleID: "com.me.app") == .ownApp)
    #expect(
      CallAppCatalog.validateCustomBundleID("us.zoom.xos", ownBundleID: "com.me.app") == .builtIn)
  }

  /// #5319 review: Yab's Teams guest lobby is unverified, so Start by itself needs the joined
  /// proof there, as in Chrome and Brave; Ask is unaffected.
  @Test("Yab's Teams guest page needs proof of joining before an automatic start")
  func yabTeamsGuestNeedsJoinedProof() {
    #expect(
      CallEvidenceReader.requiresJoinedTeamsGuest(
        rule: .browser(.yab), family: .teams, room: "teams.live.com/light-meetings/launch?p=code"))
  }

  @Test("A process no app in the catalog owns is not a call app")
  func unknownIsNotCallApp() {
    let path = "/Applications/Some Other App.app/Contents/MacOS/Some Other App"
    #expect(Self.name("com.example.other", path) == nil)
  }
}
