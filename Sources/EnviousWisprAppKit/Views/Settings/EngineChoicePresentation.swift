import EnviousWisprCore
import Foundation

/// The spec labels of EnviousMeet's Live Preview engine cards, the download sizes and the seconds
/// format. #5414: every list of speech models reads `SpeechModelTable`; what is left here has a
/// user outside it or feeds it.
enum EngineChoicePresentation {
  /// #3546: the shipped Parakeet model's product name, the default where no screen names the one
  /// the Mac presents.
  static let parakeetModelName = ParakeetModel.ultra.displayName

  static let modelLabel = LocalizedStringResource(
    "Model", comment: "Speech engine settings, engine card: a row label in the card's spec table.")
  static let languagesLabel = LocalizedStringResource(
    "Languages",
    comment: "Speech engine settings, engine card: a row label in the card's spec table.")
  static let runsOnLabel = LocalizedStringResource(
    "Runs on", comment: "Speech engine settings, engine card: a row label in the card's spec table."
  )
  static let downloadSizeLabel = LocalizedStringResource(
    "Download size",
    comment: "Speech engine settings, engine card: a row label in the card's spec table.")
  /// The Runs on value for an engine on the graphics processor (#4320, EnviousMeet's Universal
  /// live engine).
  static let appleGPU = LocalizedStringResource(
    "Apple GPU",
    comment: "Speech engine settings, engine card: the chip it runs on, the graphics processor.")
  /// #3792: a time in seconds as the card shows it ("0.1 s", "1 s"). The number follows the
  /// Mac's region (a comma in Germany), so it is formatted here and only the unit is translated.
  ///
  /// Halves round UP on the decimal the founder reads, never down: 0.65 s shows "0.7 s", not
  /// "0.6 s". A Double such as 0.65 is stored a hair above or below the half, so the rounding runs
  /// on the Double's shortest decimal text, not on the binary value (#5414).
  static func seconds(_ value: Double, locale: Locale = .current) -> String {
    var exact = Decimal(string: "\(value)", locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(value)
    var rounded = Decimal()
    NSDecimalRound(&rounded, &exact, 1, .plain)
    let number = rounded.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
    return String(
      localized: "\(number) s",
      comment: "Speech engine settings, engine card: a time in seconds. %@ is the number.")
  }

  /// #3792: shipped download sizes, each the `totalBytes` of its delivery manifest
  /// (`parakeet-delivery-manifest.json`, `parakeet-v3-retired-manifest.json`,
  /// `whisper-delivery-manifest.json`). A test pins each to its manifest.
  static let parakeetUltraDownloadBytes: Int64 = 632_314_500
  static let whisperDownloadBytes: Int64 = 886_381_760
  /// #4320: the Universal preview engine (whisper-small), the `totalBytes` of
  /// `whisper-preview-delivery-manifest.json`; shown on EnviousMeet's Universal live card. A test
  /// pins it to the manifest.
  static let whisperPreviewDownloadBytes: Int64 = 269_751_136

  /// Parakeet's download size follows the model the screen names (#3546): v3 when the Mac
  /// presents v3, otherwise Ultra, the shipped model.
  static func fastDownloadBytes(parakeetModel: String) -> Int64 {
    parakeetModel == ParakeetModel.v3.displayName
      ? ParakeetModel.v3ShippedBytes : parakeetUltraDownloadBytes
  }

  /// Whole decimal megabytes, rounded: 632 MB, 483 MB, 886 MB. `ByteCountFormatter`'s file
  /// style shows one decimal (632.3 MB), which the founder did not choose.
  static func downloadSize(bytes: Int64) -> LocalizedStringResource {
    let megabytes = Int((Double(bytes) / 1_000_000).rounded())
    return LocalizedStringResource(
      "\(megabytes) MB",
      comment: "Speech engine settings, engine card: a model's download size in megabytes.")
  }
}
