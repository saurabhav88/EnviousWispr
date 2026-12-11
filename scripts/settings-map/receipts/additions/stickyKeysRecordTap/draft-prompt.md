You are writing the search vocabulary for one place in the Settings search box of EnviousWispr, a macOS dictation app (you press a key and speak, it types your words into any app; optional "AI Polish" cleans the text with an on-device or cloud model). The interface ships in English, German, French and Spanish; people also type searches in 28 other languages.

Use ONLY this brief and the place description below. Do not open, search or read any file, folder, repository or website. Do not run commands.

For the place below, write a block for each of these languages:
ar, bg, cs, da, de, el, en, es, et, fi, fr, hi, hr, hu, it, ja, ko, lt, lv, mt, nl, pl, pt, ro, ru, sk, sl, sv, tr, uk, vi, zh.

- "title": for every language EXCEPT en, de, es and fr, the place's title in natural wording for that language (how an app in that language would label it; keep product names such as EG-1, Ollama, Claude, Parakeet unchanged). en, de, es and fr have NO title: the interface supplies theirs.
- "words": short words or terms people really type for this place that are not already in its title: everyday names, common synonyms, loanwords. 0 to 6. An empty list is fine when the title and phrases already carry the place.
- "phrases": 1 to 3 short everyday searches a native speaker would type, in their own words (German: everyday du form; French: vous form; Spanish: tú form, neutral for Spain and Latin America). At least one.

Rules:
- Describe only what the place really does, judging from its title, description, page, tab and section. Do not invent features.
- Do not use words that would fit a different place in the same section equally well.
- Actions (buttons) get fewer words and one phrase.
- Use lowercase except product names and nouns that a language capitalises.
- A title whose source is "dynamic" is named at runtime (for example a device or provider name); write words about the place's role, never an example name.

Output: one JSON object only, no commentary, no code fence, in exactly this shape:
{"id": "<the place id>", "blocks": [{"language": "ar", "title": "...", "words": [...], "phrases": [...]}, ..., {"language": "de", "words": [...], "phrases": [...]}, ..., {"language": "es", "words": [...], "phrases": [...]}, ..., {"language": "fr", "words": [...], "phrases": [...]}, ...]}
One block per language, in the order listed above.

The place (exported from the app's Settings Map; "entries" holds the place, "ancestors" its page, tab and section, outermost first):
{
  "ancestors" : [
    {
      "context" : [
        "window.settings"
      ],
      "declaredIn" : "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description" : null,
      "destination" : {
        "page" : "keybinds"
      },
      "dictionaryTab" : null,
      "fallbacks" : [

      ],
      "id" : "page.keybinds",
      "kind" : null,
      "parent" : "window.settings",
      "searchable" : false,
      "structure" : "page",
      "target" : null,
      "title" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Tastenkürzel",
        "en" : "Keybinds",
        "es" : "Atajos de teclado",
        "fr" : "Raccourcis clavier",
        "key" : "Keybinds",
        "source" : "resource",
        "table" : "Localizable"
      },
      "visibility" : "always"
    },
    {
      "context" : [
        "window.settings",
        "page.keybinds"
      ],
      "declaredIn" : "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description" : null,
      "destination" : {
        "page" : "keybinds"
      },
      "dictionaryTab" : null,
      "fallbacks" : [

      ],
      "id" : "section.keybindsRecording",
      "kind" : null,
      "parent" : "page.keybinds",
      "searchable" : false,
      "structure" : "section",
      "target" : null,
      "title" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Aufnahme",
        "en" : "Recording",
        "es" : "GRABACIÓN",
        "fr" : "ENREGISTREMENT",
        "key" : "keybinds.section.recording",
        "source" : "resource",
        "table" : "Localizable"
      },
      "visibility" : "always"
    }
  ],
  "entries" : [
    {
      "context" : [
        "window.settings",
        "page.keybinds",
        "section.keybindsRecording"
      ],
      "declaredIn" : "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Verwende eine einzelne Option- oder Control-Taste im Modus „Umschalten“ mit der macOS-Einfingerbedienung.",
        "en" : "Use a single Option or Control key in Toggle mode with macOS Sticky Keys.",
        "es" : "Usa una sola tecla Opción o Control en el modo «Interruptor» con las Teclas fáciles de macOS.",
        "fr" : "Utilisez une seule touche Option ou Contrôle en mode « Activer ou désactiver » avec les Touches à auto-maintien de macOS.",
        "key" : "Use a single Option or Control key in Toggle mode with macOS Sticky Keys.",
        "source" : "resource",
        "table" : "Localizable"
      },
      "destination" : {
        "page" : "keybinds"
      },
      "dictionaryTab" : null,
      "fallbacks" : [
        "recordKeybind"
      ],
      "id" : "stickyKeysRecordTap",
      "kind" : "setting",
      "parent" : "section.keybindsRecording",
      "searchable" : true,
      "structure" : "item",
      "target" : "stickyKeysRecordTap",
      "title" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Einfingerbedienung: Ein Tippen startet und stoppt",
        "en" : "Sticky Keys: one tap starts and stops",
        "es" : "Teclas fáciles: una pulsación inicia y detiene",
        "fr" : "Touches à auto-maintien : un appui démarre et arrête",
        "key" : "Sticky Keys: one tap starts and stops",
        "source" : "resource",
        "table" : "Localizable"
      },
      "visibility" : "stickyKeysTapAvailable"
    }
  ],
  "schema" : "settings-map-export",
  "version" : 2
}
