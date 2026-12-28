import Foundation

/// Resolves the Silero VAD model file bundled directly into the caller's own process bundle
/// (#1224): the detector never downloads it. The bundle is passed explicitly rather than
/// assumed to be `.main`, because this framework links into more than one executable.
///
/// The detector left Core ML because the app crashed inside it on macOS 14.0 to 14.3 (#1780).
enum BundledVADModelLoader {
  enum LoadError: Error {
    case resourceNotFound
  }

  /// The Silero build this app ships, **chosen by benchmark and pinned** (#2184).
  ///
  /// v6.0 and v6.2.1 were swept together from threshold 0.05 to 0.85 over 72 labelled
  /// recordings and compared at matched false-alarm rate: **v6.0 wins at every operating
  /// point**, with loud-environment recall of 100/98/86/84/81% against v6.2.1's
  /// 87/76/64/61/57%. On 1,915 real takes, 6.2 at the same edges also lost more words (#1780).
  ///
  /// So do not move to a newer version without rerunning the sweep. `BundledVADModelPinTests`
  /// pins this name and the file's SHA-256.
  static let pinnedModelName = "silero-vad-v6.0"

  static func weightsURL(in bundle: Bundle) throws -> URL {
    guard let url = bundle.url(forResource: pinnedModelName, withExtension: "bin") else {
      throw LoadError.resourceNotFound
    }
    return url
  }
}
