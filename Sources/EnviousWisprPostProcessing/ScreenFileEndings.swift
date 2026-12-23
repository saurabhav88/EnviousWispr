import Foundation

/// The endings of file names, and how people and speech engines say them (#5556 part 3).
enum ScreenFileEndings {
  /// How surely `said` is the ending `ending`: 1 for the same letters, 0 for another one.
  ///
  /// - Parameter strict: without a spoken "dot" only the letters themselves count.
  static func fit(_ said: String, _ ending: String, strict: Bool = false) -> Double {
    if said == ending { return 1 }
    if isSpelled(said[...], ending[...]) || said == "jason" && ending == "json" { return 0.98 }
    guard !strict else { return 0 }
    if words[ending]?.contains(said) == true { return 0.96 }
    // Another real ending was said.
    guard said.count >= 2, !known.contains(said), !web.contains(said) else { return 0 }
    let letters = ending.map { letterNames[$0]?.first ?? String($0) }.joined()
    let likeness = max(
      ending.count < 3 ? 0 : ScreenFileSound.likeness(said, ending, anyStart: true),
      ScreenFileSound.likeness(said, letters, anyStart: true))
    return likeness >= 0.7 ? 0.9 * likeness : 0
  }

  /// "p d eff" for `pdf`: each letter as itself or by its name.
  private static func isSpelled(_ said: Substring, _ ending: Substring) -> Bool {
    guard let letter = ending.first else { return said.isEmpty }
    return ([String(letter)] + (letterNames[letter] ?? [])).contains {
      said.hasPrefix($0) && isSpelled(said.dropFirst($0.count), ending.dropFirst())
    }
  }

  private static let letterNames: [Character: [String]] = [
    "a": ["ay"], "b": ["bee", "be"], "c": ["cee", "see", "sea"], "d": ["dee", "de"], "e": ["ee"],
    "f": ["eff", "ef"], "g": ["gee"], "h": ["aitch"], "i": ["eye"], "j": ["jay"], "k": ["kay"],
    "l": ["ell", "el"], "m": ["em"], "n": ["en"], "o": ["oh"], "p": ["pee", "pe"],
    "q": ["cue", "queue"],
    "r": ["ar", "are"], "s": ["ess", "es"], "t": ["tee", "tea", "te"], "u": ["you"],
    "v": ["vee", "we"],
    "w": ["doubleyou", "doubleu"], "x": ["ex"], "y": ["why"], "z": ["zee", "zed"],
  ]

  /// Endings that are said as a word.
  private static let words: [String: Set<String>] = [
    "py": ["pie", "pi"], "md": ["markdown"], "yaml": ["yml"], "yml": ["yaml"], "jpg": ["jpeg"],
    "jpeg": ["jpg"], "tif": ["tiff"], "tiff": ["tif"], "htm": ["html"], "html": ["htm"],
    "docx": ["doc", "docs"], "xlsx": ["xls", "excel"], "pptx": ["ppt"], "sh": ["shell"],
    "rs": ["rust"],
    "rb": ["ruby"], "sql": ["sequel"],
  ]

  /// These endings are also said without the "dot": "package json". They mean nothing but a kind of file:
  /// "the front door lock" is no `front_door.lock`.
  static let saidWithoutDot: Set<String> = [
    "json", "md", "yaml", "yml", "toml", "py", "ts", "tsx", "js", "jsx",
  ]
  /// The same for names of two words and more. "The budget PDF" is common speech.
  static let longSaidWithoutDot = saidWithoutDot.union([
    "pdf", "doc", "docx", "xls", "xlsx", "csv", "tsv", "ppt", "pptx", "txt", "rtf", "png", "jpg",
    "jpeg", "gif", "svg", "heic", "webp", "mp3", "mp4", "m4a", "wav", "mov", "html", "htm", "css",
    "scss", "sql", "xml", "jsonl", "ipynb",
  ])

  /// Files whose name nobody puts in front of a person called Jason.
  static let saidAsJason: Set<String> = [
    "package", "packagelock", "tsconfig", "jsconfig", "composer", "manifest", "config", "settings",
  ]

  /// Products that are named like a file.
  static let scriptProducts: Set<String> = [
    "node", "next", "vue", "nuxt", "react", "three", "3", "chart", "express", "d3", "p5", "ember",
    "backbone", "alpine",
    "angular", "discord", "moment", "solid", "nest", "electron",
  ]

  /// Never the ending of a file that stands in a list.
  static let web: Set<String> = [
    "com", "org", "net", "io", "co", "ai", "dev", "app", "edu", "gov", "us", "uk", "de", "fr", "es",
    "me", "tv", "info",
  ]

  static let known = Set(
    """
    swift ts tsx js jsx mjs cjs py rb go rs java kt kts c h cpp hpp cc m mm cs php sh zsh bash ps1 bat sql json
    jsonl ndjson geojson yaml yml toml xml html htm css scss sass less vue svelte astro md mdx txt log env ini cfg
    conf lock gradle plist entitlements xcconfig xcstrings strings storyboard xib xcodeproj xcworkspace pbxproj
    xcprivacy xcframework resolved metal ipynb r lua dart ex exs erl tf tfvars hcl proto prisma graphql scala clj
    hs pl groovy nix wasm sol zig jl csv tsv parquet db sqlite pdf doc docx odt rtf xls xlsx ods ppt pptx key
    pages numbers epub mobi tex bib png jpg jpeg gif svg heic webp tif tiff bmp raw psd ai sketch fig xd indd eps
    icns avif blend stl obj step dwg mp3 mp4 m4a m4v wav aif aiff flac ogg mov avi mkv webm srt vtt aep prproj
    zip gz tar tgz 7z rar dmg pkg iso exe msi apk ipa jar deb rpm bin dll so dylib map ttf otf woff woff2 ics vcf
    eml msg bak tmp diff patch pem crt cer p12 har arb webmanifest csproj sln onnx gguf safetensors mlmodel pt
    pkl npy npz mod sum
    """.split(whereSeparator: \.isWhitespace).map(String.init))
}
