import AppKit
import Combine
import SwiftUI

/// #3147 PR3: the detached transcript window's scene id and value. One window per History row:
/// SwiftUI's `WindowGroup(for: UUID.self)` brings an open row's window forward instead of
/// opening a second one.
package enum TranscriptWindowIdentity {
  package static let sceneID = "history.transcript"
  package static let title = String(
    localized: "Transcript", comment: "Window menu name for a transcript opened in its own window.")
}

/// The detached transcript window's root (#3147 PR3 §8). The same homes as the main window, so
/// the transcript, its player, Transcribe again with and the source owner are the very objects
/// History uses: a job started in one window shows in the other.
///
/// The window registers itself with `AppWindowCoordinator` once AppKit hands it a window, so
/// closing the main window keeps the Dock icon and app menu while this one is open. It is never
/// found by its title, which is the translated file name.
struct TranscriptWindowRoot: View {
  let b: WisprBootstrapper
  let rowID: UUID
  /// #4101: this window's Paste notice, held outside the replaceable transcript content.
  @State private var pasteNotice = HistoryPasteNotice()
  /// The window this root is in, so Paste brings back THIS window. Weak.
  @State private var hostWindow = WeakWindow()
  /// Whether anyone can see THIS window: its video stands still while nobody can (#5655).
  @State private var onScreen = WindowOnScreen()

  var body: some View {
    HistoryTranscriptView(
      rowID: rowID, context: .window, sources: b.importedSources,
      retranscription: b.transcriptRetranscription,
      // Already in its own window: another window for the same row would only bring this one
      // forward, so the action does nothing here.
      openInNewWindow: { _ in },
      showPasteNotice: pasteNotice.show,
      restorePasteSurface: { [hostWindow, coordinator = b.appWindowCoordinator] in
        if let window = hostWindow.window { coordinator.showTranscriptWindow(window) }
      }
    )
    .frame(minWidth: 520, minHeight: 420)
    .sunlitBackground(.page, base: .stPageBg)
    .sunlitSurfaceRoot()
    // The brand tint the main window sets (`SettingsView`), so controls here are not system blue.
    .tint(.stAccentSolid)
    // The transcript's own window is History too: rounded-rectangle buttons (founder #4611).
    .environment(\.enviousButtonShape, .roundedRect)
    .background(
      TranscriptWindowRegistrar(coordinator: b.appWindowCoordinator, hostWindow: hostWindow))
    .alert(
      pasteNotice.text ?? "",
      isPresented: Binding(
        get: { pasteNotice.text != nil }, set: { if !$0 { pasteNotice.dismiss() } })
    ) {
      Button(String(localized: "OK", comment: "History: closes the Paste message.")) {
        pasteNotice.dismiss()
      }
    }
    .task {
      b.importedSources.invalidateAll()
      await b.importedModelCatalog.refresh()
    }
    .task { await b.historyRepolish.refreshAvailability() }
    // A model installed or removed in the main window while this one stayed open: re-read the
    // installed models (and the original file) each time THIS window comes to the front, so the
    // Transcribe again with menu never offers a stale list (cloud review, PR #4559).
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      note in
      guard let window = note.object as? NSWindow, window === hostWindow.window else { return }
      b.importedSources.invalidateAll()
      Task { await b.importedModelCatalog.refresh() }
    }
    .modifier(TranscriptWindowSight(onScreen: onScreen, hostWindow: hostWindow))
    .appHomes(b)
  }
}

/// Tells the content of a transcript's own window whether anyone can see it (#5655), as
/// `MainWindowPresenter` does for the main window. Another window or Space over it, a sleeping
/// display and a locked screen all arrive as occlusion changes.
struct TranscriptWindowSight: ViewModifier {
  let onScreen: WindowOnScreen
  let hostWindow: WeakWindow
  /// Injected in tests, which have no window server occlusion.
  var canBeSeen: @MainActor (NSWindow) -> Bool = WindowOnScreen.canBeSeen

  private static let windowChanges = Publishers.MergeMany(
    [
      NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification,
    ].map { NotificationCenter.default.publisher(for: $0) })
  /// An occlusion change on unhide can arrive before the app stops reading as hidden.
  private static let appChanges = Publishers.MergeMany(
    [NSApplication.didHideNotification, NSApplication.didUnhideNotification]
      .map { NotificationCenter.default.publisher(for: $0) })

  func body(content: Content) -> some View {
    content
      .environment(onScreen)
      .onReceive(Self.windowChanges) { note in
        guard let window = note.object as? NSWindow, window === hostWindow.window else { return }
        onScreen.read(window, by: canBeSeen)
      }
      .onReceive(Self.appChanges) { _ in read() }
      // Once the registrar knows the window.
      .task { read() }
  }

  private func read() {
    if let window = hostWindow.window { onScreen.read(window, by: canBeSeen) }
  }
}

/// A weak reference to the transcript window, filled in by the registrar.
@MainActor
final class WeakWindow {
  weak var window: NSWindow?
}

/// Hands the hosting window to the coordinator once the view is in it.
private struct TranscriptWindowRegistrar: NSViewRepresentable {
  let coordinator: AppWindowCoordinator
  let hostWindow: WeakWindow

  func makeNSView(context: Context) -> RegistrarView {
    RegistrarView(coordinator: coordinator, hostWindow: hostWindow)
  }

  func updateNSView(_ nsView: RegistrarView, context: Context) {}

  final class RegistrarView: NSView {
    private let coordinator: AppWindowCoordinator
    private let hostWindow: WeakWindow

    init(coordinator: AppWindowCoordinator, hostWindow: WeakWindow) {
      self.coordinator = coordinator
      self.hostWindow = hostWindow
      super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window else { return }
      hostWindow.window = window
      coordinator.registerTranscriptWindow(window)
    }
  }
}
