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
  "ancestors": [
    {
      "context": [
        "window.settings"
      ],
      "declaredIn": "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description": null,
      "destination": {
        "page": "appSettings",
        "tab": "appearance"
      },
      "dictionaryTab": null,
      "fallbacks": [],
      "id": "page.appSettings",
      "kind": null,
      "parent": "window.settings",
      "searchable": false,
      "structure": "page",
      "target": null,
      "title": {
        "catalog": "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de": "App-Einstellungen",
        "en": "App Settings",
        "es": "Ajustes de la app",
        "fr": "Réglages de l’app",
        "key": "App Settings",
        "source": "resource",
        "table": "Localizable"
      },
      "visibility": "always"
    },
    {
      "context": [
        "window.settings",
        "page.appSettings"
      ],
      "declaredIn": "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description": null,
      "destination": {
        "page": "appSettings",
        "tab": "appearance"
      },
      "dictionaryTab": null,
      "fallbacks": [],
      "id": "appSettings.tab.appearance",
      "kind": "feature",
      "parent": "page.appSettings",
      "searchable": true,
      "structure": "tab",
      "target": "appSettings.tab.appearance",
      "title": {
        "catalog": "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de": "Erscheinungsbild",
        "en": "Appearance",
        "es": "Aspecto",
        "fr": "Apparence",
        "key": "Appearance",
        "source": "resource",
        "table": "Localizable"
      },
      "visibility": "always"
    },
    {
      "context": [
        "window.settings",
        "page.appSettings",
        "appSettings.tab.appearance"
      ],
      "declaredIn": "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description": null,
      "destination": {
        "page": "appSettings",
        "tab": "appearance"
      },
      "dictionaryTab": null,
      "fallbacks": [],
      "id": "section.appearance",
      "kind": null,
      "parent": "appSettings.tab.appearance",
      "searchable": false,
      "structure": "section",
      "target": null,
      "title": {
        "catalog": "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de": "ERSCHEINUNGSBILD",
        "en": "APPEARANCE",
        "es": "ASPECTO",
        "fr": "APPARENCE",
        "key": "APPEARANCE",
        "source": "resource",
        "table": "Localizable"
      },
      "visibility": "always"
    }
  ],
  "entries": [
    {
      "context": [
        "window.settings",
        "page.appSettings",
        "appSettings.tab.appearance",
        "section.appearance"
      ],
      "declaredIn": "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift",
      "description": {
        "catalog": "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de": "Updates herunterladen und im Hintergrund installieren, wenn die App inaktiv ist.",
        "en": "Download and apply updates quietly while the app is idle.",
        "es": "Descargar e instalar actualizaciones en segundo plano mientras la app está inactiva.",
        "fr": "Télécharger les mises à jour et les installer discrètement lorsque l’app est inactive.",
        "key": "Download and apply updates quietly while the app is idle.",
        "source": "resource",
        "table": "Localizable"
      },
      "destination": {
        "page": "appSettings",
        "tab": "appearance"
      },
      "dictionaryTab": null,
      "fallbacks": [],
      "id": "installUpdatesAutomatically",
      "kind": "setting",
      "parent": "section.appearance",
      "searchable": true,
      "structure": "item",
      "target": "installUpdatesAutomatically",
      "title": {
        "catalog": "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        "de": "Updates automatisch installieren",
        "en": "Install updates automatically",
        "es": "Instalar actualizaciones automáticamente",
        "fr": "Installer automatiquement les mises à jour",
        "key": "Install updates automatically",
        "source": "resource",
        "table": "Localizable"
      },
      "visibility": "always"
    }
  ],
  "schema": "settings-map-export",
  "version": 2
}
