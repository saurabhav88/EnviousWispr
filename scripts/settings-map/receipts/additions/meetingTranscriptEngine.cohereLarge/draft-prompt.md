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
        "page" : "meetings",
        "tab" : "general"
      },
      "dictionaryTab" : null,
      "fallbacks" : [

      ],
      "id" : "page.meetings",
      "kind" : null,
      "parent" : "window.settings",
      "searchable" : false,
      "structure" : "page",
      "target" : null,
      "title" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "EnviousMeet",
        "en" : "EnviousMeet",
        "es" : "EnviousMeet",
        "fr" : "EnviousMeet",
        "key" : "EnviousMeet",
        "source" : "resource",
        "table" : "Localizable"
      },
      "visibility" : "always"
    },
    {
      "context" : [
        "window.settings",
        "page.meetings"
      ],
      "declaredIn" : "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description" : null,
      "destination" : {
        "page" : "meetings",
        "tab" : "models"
      },
      "dictionaryTab" : null,
      "fallbacks" : [

      ],
      "id" : "meetings.tab.models",
      "kind" : "feature",
      "parent" : "page.meetings",
      "searchable" : true,
      "structure" : "tab",
      "target" : "meetings.tab.models",
      "title" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Transkription",
        "en" : "Transcription",
        "es" : "Transcripción",
        "fr" : "Transcription",
        "key" : "Transcription",
        "source" : "resource",
        "table" : "Localizable"
      },
      "visibility" : "always"
    },
    {
      "context" : [
        "window.settings",
        "page.meetings",
        "meetings.tab.models"
      ],
      "declaredIn" : "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Das Modell, das nach einem Meeting das vollständige Transkript erstellt.",
        "en" : "The model that writes the full transcript after a meeting.",
        "es" : "El modelo que genera la transcripción completa después de una reunión.",
        "fr" : "Le modèle qui rédige la transcription complète après une réunion.",
        "key" : "The model that writes the full transcript after a meeting.",
        "source" : "resource",
        "table" : "Localizable"
      },
      "destination" : {
        "page" : "meetings",
        "tab" : "models"
      },
      "dictionaryTab" : null,
      "fallbacks" : [

      ],
      "id" : "meetingTranscriptEngine",
      "kind" : "setting",
      "parent" : "meetings.tab.models",
      "searchable" : true,
      "structure" : "item",
      "target" : "meetingTranscriptEngine",
      "title" : {
        "catalog" : "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de" : "Transkriptionsmodell",
        "en" : "Transcription model",
        "es" : "Modelo de transcripción",
        "fr" : "Modèle de transcription",
        "key" : "Transcription model",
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
        "page.meetings",
        "meetings.tab.models",
        "meetingTranscriptEngine"
      ],
      "declaredIn" : "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description" : null,
      "destination" : {
        "page" : "meetings",
        "tab" : "models"
      },
      "dictionaryTab" : null,
      "fallbacks" : [

      ],
      "id" : "meetingTranscriptEngine.cohereLarge",
      "kind" : "choice",
      "parent" : "meetingTranscriptEngine",
      "searchable" : true,
      "structure" : "item",
      "target" : "meetingTranscriptEngine",
      "title" : {
        "note" : "a shared product name, the same in every language",
        "source" : "verbatim",
        "text" : "Cohere Large"
      },
      "visibility" : "always"
    }
  ],
  "schema" : "settings-map-export",
  "version" : 2
}
