import EnviousWisprCore
import Foundation

/// The Parakeet and Whisper spec tables EnviousMeet's Transcript engine cards show, the shared
/// spec labels, sizes and the seconds format. #5414: the Speech model page, Setup and search read
/// `SpeechModelTable`; what is left here has a user outside them.
///
/// Model names stay verbatim product names. `ASRBackendType.displayName` is not the shipped
/// model name for Whisper, so the cards never read it.
enum EngineChoicePresentation {
  /// A spec-table value: translated copy, or a product name shown as written.
  enum SpecValue: Sendable {
    case localized(LocalizedStringResource)
    case verbatim(String)

    var resolved: String {
      switch self {
      case .localized(let resource): String(localized: resource)
      case .verbatim(let text): text
      }
    }
  }

  struct Spec: Sendable {
    let label: LocalizedStringResource
    let value: SpecValue
  }

  struct Choice: Sendable {
    let model: String
    let specs: [Spec]
  }

  /// #3546: the shipped Parakeet model, the default where no screen names the one the Mac
  /// presents.
  private static let fastModelName = ParakeetModel.ultra.displayName
  private static let allLanguagesModelName = "Whisper Large v3 Turbo"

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
  /// How many languages each card's engine covers: its Languages value.
  private static let parakeetCoverage = LocalizedStringResource(
    "25 European languages",
    comment: "Speech engine settings, engine card: how many languages it covers.")
  private static let whisperCoverage = LocalizedStringResource(
    "99+ languages",
    comment: "Speech engine settings, engine card: how many languages it covers.")

  /// The Runs on value for engines on the graphics processor (All Languages, and #4320
  /// EnviousMeet's Universal live engine).
  static let appleGPU = LocalizedStringResource(
    "Apple GPU",
    comment: "Speech engine settings, engine card: the chip it runs on, the graphics processor.")
  /// #3792: a time in seconds as the card shows it ("0.1 s", "1 s"). The number follows the
  /// Mac's region (a comma in Germany), so it is formatted here and only the unit is translated.
  static func seconds(_ value: Double) -> String {
    let number = value.formatted(.number.precision(.fractionLength(0...1)))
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

  /// The Fast card's download size follows the model the card names (#3546): v3 when the Mac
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

  // Every value is grounded: Parakeet's 25-language support is confirmed by the NVIDIA model
  // card AND a live in-app test (French/Spanish/German, 2026-07-03). The "Runs on" values are
  // read from the actual compute-unit config: Parakeet loads `.cpuAndNeuralEngine` (FluidAudio
  // AsrModels.defaultConfiguration); Whisper runs on transcribe.cpp's Metal (GPU) backend
  // (#3735; the retired WhisperKit also avoided the Neural Engine, #879). Both run entirely
  // on-device. Copy advertises Parakeet's 25 European languages, not just English (founder,
  // 2026-07-03).
  static let fast = fast(parakeetModel: fastModelName)

  static func fast(parakeetModel: String) -> Choice {
    Choice(
      model: parakeetModel,
      specs: [
        Spec(label: modelLabel, value: .verbatim(parakeetModel)),
        Spec(
          label: downloadSizeLabel,
          value: .localized(downloadSize(bytes: fastDownloadBytes(parakeetModel: parakeetModel)))),
        Spec(label: languagesLabel, value: .localized(parakeetCoverage)),
        Spec(
          label: runsOnLabel,
          value: .localized(
            LocalizedStringResource(
              "Apple Neural Engine",
              comment:
                "Speech engine settings, engine card: the chip it runs on. Use Apple's own name for the Neural Engine in your language."
            ))),
      ])
  }

  static let allLanguages = Choice(
    model: allLanguagesModelName,
    specs: [
      Spec(label: modelLabel, value: .verbatim(allLanguagesModelName)),
      Spec(label: downloadSizeLabel, value: .localized(downloadSize(bytes: whisperDownloadBytes))),
      Spec(label: languagesLabel, value: .localized(whisperCoverage)),
      Spec(label: runsOnLabel, value: .localized(appleGPU)),
    ])
}
