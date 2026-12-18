import AppKit
import SwiftUI

// MARK: - Sunlit: the light-mode look (#5452)
//
// Founder 2026-12-17: light mode shows the website's lavender wall with still, rosy-peach
// sunrise rays behind frosted cards, on every light-mode surface. Dark mode keeps every
// surface's own fill, pixel for pixel. With macOS Reduce transparency or Increase contrast on,
// light mode shows plain lavender and solid cards.
//
// One owner decides what sits behind light-mode content:
// - `SunlitBackdrop` paints a surface's background (the window canvas or a page layer);
// - `SunlitCardStyle` fills a card that sits on it;
// - `SunlitRule` is the one switch both read for the plain look.
// The pictures are painted from the website hero by scripts/design/generate-sunlit-art.py.

/// Which Sunlit picture a surface shows.
enum SunlitLayer {
  /// The stronger wall between the main window's two cards.
  case canvas
  /// The lighter wall under pages, the sidebar, sheets, pop-ups and floating cards.
  case page

  fileprivate var resource: String {
    switch self {
    case .canvas: "sunlit-canvas"
    case .page: "sunlit-page"
    }
  }

  /// The plain lavender drawn for Reduce transparency / Increase contrast, or if the picture is
  /// missing from the bundle.
  var plainColor: Color {
    switch self {
    case .canvas: .stSunlitCanvasShade
    case .page: .stSunlitPageShade
    }
  }
}

/// The one rule for when light mode drops the pictures and the frost: Reduce transparency or
/// Increase contrast (builder decision 5), or a quiet surface (`.sunlitQuiet()`).
enum SunlitRule {
  static func isPlain(reduceTransparency: Bool, contrast: ColorSchemeContrast, quiet: Bool) -> Bool {
    reduceTransparency || contrast == .increased || quiet
  }
}

/// The bundled Sunlit pictures, loaded once.
@MainActor
enum SunlitArt {
  private static var cache: [String: NSImage] = [:]

  static func image(_ layer: SunlitLayer) -> NSImage? {
    if let hit = cache[layer.resource] { return hit }
    guard let url = Bundle.module.url(forResource: layer.resource, withExtension: "jpg"),
      let image = NSImage(contentsOf: url)
    else {
      assertionFailure("Sunlit picture \(layer.resource).jpg is missing from the bundle")
      return nil
    }
    cache[layer.resource] = image
    return image
  }
}

/// The coordinate space a surface root names, so every backdrop inside one window or sheet
/// paints the same window-fixed picture and the rays run on across card gaps.
enum SunlitSpace {
  static let name = "sunlitSurface"
}

private struct SunlitSurfaceRectKey: EnvironmentKey {
  static let defaultValue: CGRect? = nil
}

private struct SunlitQuietKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  /// True inside `.sunlitQuiet()`: light mode draws the plain lavender and solid cards.
  var sunlitQuiet: Bool {
    get { self[SunlitQuietKey.self] }
    set { self[SunlitQuietKey.self] = newValue }
  }

  /// The surface root's full rectangle (including the area under a transparent titlebar) in
  /// `SunlitSpace`; nil outside a `sunlitSurfaceRoot()`.
  var sunlitSurfaceRect: CGRect? {
    get { self[SunlitSurfaceRectKey.self] }
    set { self[SunlitSurfaceRectKey.self] = newValue }
  }
}

/// A surface's background. In light it paints the Sunlit picture, fixed to the surface root so
/// scrolling never moves it; in dark it paints `base`, the fill the surface had before Sunlit
/// (nil keeps the system's own chrome).
struct SunlitBackdrop: View {
  let layer: SunlitLayer
  let base: Color?

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.sunlitSurfaceRect) private var surfaceRect
  @Environment(\.sunlitQuiet) private var quiet

  var body: some View {
    if colorScheme == .dark {
      base ?? Color.clear
    } else if SunlitRule.isPlain(reduceTransparency: reduceTransparency, contrast: contrast, quiet: quiet) {
      layer.plainColor
    } else if let image = SunlitArt.image(layer) {
      GeometryReader { proxy in
        let own = proxy.frame(in: .named(SunlitSpace.name))
        let surface = surfaceRect ?? CGRect(origin: own.origin, size: proxy.size)
        Image(nsImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
          // The light comes from the upper right, so the picture keeps that corner.
          .frame(width: surface.width, height: surface.height, alignment: .topTrailing)
          .clipped()
          .offset(x: surface.minX - own.minX, y: surface.minY - own.minY)
      }
      .clipped()
    } else {
      layer.plainColor
    }
  }
}

/// Measures a surface root's full rectangle (under the titlebar too) for its backdrops.
private struct SunlitSurfaceRoot: ViewModifier {
  @State private var rect: CGRect?

  func body(content: Content) -> some View {
    content
      .environment(\.sunlitSurfaceRect, rect)
      .background {
        GeometryReader { proxy in
          Color.clear
            .onAppear { rect = proxy.frame(in: .named(SunlitSpace.name)) }
            .onChange(of: proxy.frame(in: .named(SunlitSpace.name))) { _, new in rect = new }
        }
        .ignoresSafeArea()
      }
      .coordinateSpace(.named(SunlitSpace.name))
  }
}

/// A pop-up's Sunlit background: the page picture in light, lined up with the pop-up itself;
/// in dark the pop-up keeps `base`, or the system's own look when `base` is nil.
private struct SunlitPopoverBackground: ViewModifier {
  let base: Color?
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    if colorScheme == .dark {
      if let base { content.presentationBackground(base) } else { content }
    } else {
      content.presentationBackground {
        SunlitBackdrop(layer: .page, base: base)
          // A pop-up is its own surface: it never lines up with the window under it.
          .environment(\.sunlitSurfaceRect, nil)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }
  }
}

extension View {
  /// Gives a pop-up (`.popover`) the Sunlit page picture in light mode.
  func sunlitPopoverBackground(base: Color? = nil) -> some View {
    modifier(SunlitPopoverBackground(base: base))
  }

  /// Paints a surface's Sunlit background (see `SunlitBackdrop`). `base` is the fill the
  /// surface had before Sunlit, drawn unchanged in dark mode.
  func sunlitBackground(_ layer: SunlitLayer, base: Color?) -> some View {
    background {
      SunlitBackdrop(layer: layer, base: base)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .ignoresSafeArea()
    }
  }

  /// A sheet's Sunlit background: the page picture in light, the system's own sheet in dark.
  func sunlitSheet() -> some View {
    sunlitBackground(.page, base: nil).sunlitSurfaceRoot()
  }

  /// A quiet Sunlit surface: plain lavender (`stSunlitPageShade`) and solid cards in light mode,
  /// without the sunlight picture, for a small window where the rays distract from the content
  /// (the Setup window, founder 2026-12-17). Dark mode is unchanged. Pop-ups shown from inside
  /// inherit it.
  func sunlitQuiet() -> some View {
    environment(\.sunlitQuiet, true)
  }

  /// Marks a standalone surface (a window's root view, a sheet, a pop-up or a floating card):
  /// every Sunlit backdrop inside it lines its picture up with this surface.
  func sunlitSurfaceRoot() -> some View {
    modifier(SunlitSurfaceRoot())
  }
}

/// The fill of a card that sits on a Sunlit backdrop: frosted in light, and `base` (the card's
/// solid fill before Sunlit) in dark and under the plain look (Reduce transparency, Increase
/// contrast, the quiet Setup window). The plain look keeps each card's own fill so a box inside a
/// card (white in lavender, lavender in white) stays visible; `plain` replaces it there.
/// Never use it on a surface that floats over other apps: frost would show them through.
struct SunlitCardStyle: ShapeStyle {
  let base: Color
  var plain: Color? = nil

  func resolve(in environment: EnvironmentValues) -> Color.Resolved {
    let color: Color
    if environment.colorScheme == .dark {
      color = base
    } else if SunlitRule.isPlain(
      reduceTransparency: environment.accessibilityReduceTransparency,
      contrast: environment.colorSchemeContrast, quiet: environment.sunlitQuiet)
    {
      color = plain ?? base
    } else {
      color = .stFrostedCardBg
    }
    return color.resolve(in: environment)
  }
}

/// A card that must hide what scrolls under it (a pinned header) yet look like the frosted
/// cards beside it: the page picture with the frost on top. Dark and the plain look draw the
/// same solid fill as `SunlitCardStyle`.
struct SunlitOpaqueCardFill: View {
  let base: Color

  var body: some View {
    ZStack {
      SunlitBackdrop(layer: .page, base: base)
      Rectangle().fill(.sunlitCard(base))
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// A selected choice's fill: its tint over the frosted card in light, so its text keeps its
/// contrast on the sunlight, and over the solid plain card under the plain rule. Dark draws the
/// tint alone, as before Sunlit.
struct SunlitSelectedFill<S: Shape>: View {
  let shape: S
  let tint: Color

  var body: some View {
    ZStack {
      shape.fill(SunlitCardStyle(base: .clear, plain: .stSunlitCardPlain))
      shape.fill(tint)
    }
  }
}

extension ShapeStyle where Self == SunlitCardStyle {
  /// A Sunlit card fill over `base` (the card's fill before Sunlit, kept in dark mode).
  static func sunlitCard(_ base: Color) -> SunlitCardStyle { SunlitCardStyle(base: base) }
}

/// Keeps a window's titlebar see-through in Sunlit light mode, so the picture runs up under it,
/// and opaque everywhere else (dark mode, Reduce transparency, Increase contrast), as before.
/// It only styles the window: the presenter keeps its delegate and close handling.
@MainActor
final class SunlitTitlebar {
  private weak var window: NSWindow?
  private var appearanceObservation: NSKeyValueObservation?
  // Read only by `deinit` (nonisolated) to remove the observer; written once in `init`.
  nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?

  /// The titlebar's height, measured before the content runs up under it. A presenter adds it to
  /// a content size it sets, so the area below the titlebar keeps its size.
  let titlebarHeight: CGFloat

  init(window: NSWindow) {
    self.window = window
    titlebarHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
    window.styleMask.insert(.fullSizeContentView)
    appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) {
      [weak self] _, _ in
      MainActor.assumeIsolated { self?.update() }
    }
    accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.update() }
    }
    update()
  }

  deinit {
    if let accessibilityObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
    }
  }

  private func update() {
    guard let window else { return }
    let isLight = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
    let workspace = NSWorkspace.shared
    window.titlebarAppearsTransparent =
      isLight && !workspace.accessibilityDisplayShouldReduceTransparency
      && !workspace.accessibilityDisplayShouldIncreaseContrast
  }
}
