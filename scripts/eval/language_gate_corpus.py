#!/usr/bin/env python3
"""Language-gate benchmark corpus (#2614): real engine output for sentences whose
words COLLIDE with the English cleanup rules.

The cleanup chain (filler removal, inverse text normalization) runs English rules
on every dictation whose language it does not know, which on the default engine
under Automatic is every dictation (#2614). This corpus proves the damage on REAL
engine output rather than on hand-typed text: each sentence is spoken by an Azure
neural voice in its own language, transcribed by the shipped engines, and the
transcripts are what the benchmark test feeds to the app's own chain. Parakeet runs
via `parakeet_runner`; Whisper runs on the shipped transcribe.cpp backend through
`WhisperFileTranscriptionRunner` (a named-manifest test run by `scripts/xcode-test.sh`) with
the approved GGUF and no language hint, so each row carries the native detection. The
Whisper rows in `transcripts.jsonl` are HISTORICAL WhisperKit large-v3-turbo output
(September 2026, the gitignored `scripts/multilingual-eval/runner`; WhisperKit was retired in
#3735); `--whisper-fixture` writes current transcribe.cpp rows to their own file. The Parakeet
model is explicit (#3546): `transcripts.jsonl` holds the historical v3 rows (September 2026
audio, kept byte-for-byte except the privacy-redacted `en_us_english_01` rows noted below), and `transcripts-ultra.jsonl` holds Parakeet Ultra rows only.

Every case carries its oracle, written BEFORE any run and independent of the
chain: `must_keep` names the words that are lexical in the sentence's language
and must survive cleanup verbatim; `must_convert` names the written form an
English control must reach; `must_drop` names the English fillers a control must
lose. A case is STAGED only when the engine actually emitted the oracle word, so
a misrecognition is reported as unreachable rather than as a pass or a fail.

Authoring note, honest limit: sentences are LLM-authored and not native-reviewed.
They exist to put a specific colliding word in front of a real recogniser; they
are not a native-idiom corpus (same limit as `stress_lang_packs.py`).

Reuse, stated: every stage reuses what is already in the run directory (a WAV
over 1,000 bytes, an engine output file that exists). Change a sentence, a voice,
or an engine and you must delete the affected outputs yourself; the fixture
stage refuses to write when either engine lacks a row for any case, so a
killed or partial engine run cannot become a fixture, but a STALE complete run
can. The `_meta` header records the repo revision and the run name.

Privacy redaction, stated: on 2026-11-04 the `en_us_english_01` sentence and its
fixture rows were changed from the founder's real phone number to 212-555-0147
(rows marked `privacy_redacted`). A cached WAV or engine output for that case in an
old run directory still speaks the real number: delete that case's cached files
before regenerating, or the fixture stage will silently reuse them.

Usage (three stages, each resumable):
  ~/.claude/bin/get-key launch azure-speech-key AZURE_SPEECH_KEY -- \\
  ~/.claude/bin/get-key launch azure-speech-region AZURE_SPEECH_REGION -- \\
    python3 scripts/eval/language_gate_corpus.py --run <run-dir> --synth
  python3 scripts/eval/language_gate_corpus.py --run <run-dir> --transcribe \\
    --parakeet-model ultra --parakeet-model-dir <installed parakeet-ultra dir> \\
    --whisper-gguf <installed whisper-large-v3-turbo-Q8_0.gguf>
  python3 scripts/eval/language_gate_corpus.py --run <run-dir> \\
    --whisper-fixture Tests/EnviousWisprTests/Resources/LanguageGate/transcripts-whisper.jsonl
  python3 scripts/eval/language_gate_corpus.py --run <run-dir> --parakeet-model ultra \\
    --parakeet-fixture Tests/EnviousWisprTests/Resources/LanguageGate/transcripts-ultra.jsonl
  python3 scripts/eval/language_gate_corpus.py --run <run-dir> --parakeet-model v3 --fixture \\
    Tests/EnviousWisprTests/Resources/LanguageGate/transcripts.jsonl   (historical shape)
"""

from __future__ import annotations

import argparse
import collections
import hashlib
import html
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PARAKEET_RUNNER = ROOT / "scripts/eval/parakeet_runner/.build/release/ParakeetRunner"
WHISPER_RUNNER_TEST = "EnviousWisprTests/WhisperFileTranscriptionRunner"
WHISPER_RUNNER_SOURCE = ROOT / "Tests/EnviousWisprTests/Pipeline/WhisperFileTranscriptionRunner.swift"
WHISPER_MANIFEST = ROOT / "Sources/EnviousWispr/Resources/whisper-delivery-manifest.json"

# Two voices per locale so no bucket is one voice's articulation.
VOICES = {
    "nl-NL": ["nl-NL-FennaNeural", "nl-NL-MaartenNeural"],
    "de-DE": ["de-DE-KatjaNeural", "de-DE-ConradNeural"],
    "da-DK": ["da-DK-ChristelNeural", "da-DK-JeppeNeural"],
    "nb-NO": ["nb-NO-PernilleNeural", "nb-NO-FinnNeural"],
    "sv-SE": ["sv-SE-SofieNeural", "sv-SE-MattiasNeural"],
    "pt-PT": ["pt-PT-RaquelNeural", "pt-PT-DuarteNeural"],
    "pt-BR": ["pt-BR-FranciscaNeural", "pt-BR-AntonioNeural"],
    "pl-PL": ["pl-PL-AgnieszkaNeural", "pl-PL-MarekNeural"],
    "cs-CZ": ["cs-CZ-VlastaNeural", "cs-CZ-AntoninNeural"],
    "sk-SK": ["sk-SK-ViktoriaNeural", "sk-SK-LukasNeural"],
    "lt-LT": ["lt-LT-OnaNeural", "lt-LT-LeonasNeural"],
    "lv-LV": ["lv-LV-EveritaNeural", "lv-LV-NilsNeural"],
    "hr-HR": ["hr-HR-GabrijelaNeural", "hr-HR-SreckoNeural"],
    "sl-SI": ["sl-SI-PetraNeural", "sl-SI-RokNeural"],
    "fr-FR": ["fr-FR-DeniseNeural", "fr-FR-HenriNeural"],
    "it-IT": ["it-IT-ElsaNeural", "it-IT-DiegoNeural"],
    "es-ES": ["es-ES-ElviraNeural", "es-ES-AlvaroNeural"],
    "hu-HU": ["hu-HU-NoemiNeural", "hu-HU-TamasNeural"],
    "fi-FI": ["fi-FI-SelmaNeural", "fi-FI-HarriNeural"],
    "ro-RO": ["ro-RO-AlinaNeural", "ro-RO-EmilNeural"],
    "et-EE": ["et-EE-AnuNeural", "et-EE-KertNeural"],
    "mt-MT": ["mt-MT-GraceNeural", "mt-MT-JosephNeural"],
    "el-GR": ["el-GR-AthinaNeural", "el-GR-NestorasNeural"],
    "bg-BG": ["bg-BG-KalinaNeural", "bg-BG-BorislavNeural"],
    "ru-RU": ["ru-RU-SvetlanaNeural", "ru-RU-DmitryNeural"],
    "uk-UA": ["uk-UA-PolinaNeural", "uk-UA-OstapNeural"],
    "en-US": ["en-US-AvaNeural", "en-US-AndrewNeural"],
    # #4450: the international sealed exams' two non-European languages.
    "hi-IN": ["hi-IN-SwaraNeural", "hi-IN-MadhurNeural"],
    "zh-CN": ["zh-CN-XiaoxiaoNeural", "zh-CN-YunxiNeural"],
}

# #4450: the sealed exams' languages and their voice locales. A scenario row names its
# language; the locale (and so the voice pair) follows from it.
SEALED_LOCALES = {"de": "de-DE", "fr": "fr-FR", "ru": "ru-RU", "es": "es-ES", "nl": "nl-NL",
                  "pt": "pt-BR", "pl": "pl-PL", "it": "it-IT", "hi": "hi-IN", "zh": "zh-CN",
                  "en": "en-US"}
# Set by `--cases-file`: a sealed-scenario batch replaces the built-in language-gate cases.
CASES_FILE: Path | None = None

# Buckets:
#   filler_collision  a word the filler regex strips (er, um, ah, mm, hmm, uh) that is
#                     lexical in this language
#   itn_collision     a word the English ITN rewrites (ten, am, at, dot, august, ...)
#                     that is lexical in this language
#   numbers_native    numbers, money, dates spoken in the language — observe only:
#                     records the engine's own rendering and any English-rule touch
#   foreign_clean     an ordinary sentence with no colliding word — must be unchanged
#   english_control   English with numbers/dates/fillers — must convert / must drop
#   english_short     short English where a detector may abstain — today's behaviour
#   mixed             two languages in one dictation
#
# Row shape: (id, locale, bucket, text, must_keep, must_convert, must_drop)
# must_keep / must_convert / must_drop are lists; empty means "no oracle" (observe).
C: list[tuple[str, str, str, str, list[str], list[str], list[str]]] = []


def add(locale: str, bucket: str, text: str, keep=(), convert=(), drop=()):
    slug = locale.lower().replace("-", "_")
    n = sum(1 for c in C if c[1] == locale) + 1
    C.append((f"{slug}_{bucket.split('_')[0]}_{n:02d}", locale, bucket, text,
              list(keep), list(convert), list(drop)))


# ---- Dutch: "ten" (at least / firstly), "er" (there) ------------------------------
add("nl-NL", "itn_collision", "Dit is ten minste duidelijk.", keep=["ten"])
add("nl-NL", "itn_collision", "We hebben ten minste drie opties besproken.", keep=["ten"])
add("nl-NL", "itn_collision", "Ten eerste moeten we de planning bekijken, ten tweede het budget.", keep=["Ten", "ten"])
add("nl-NL", "itn_collision", "Ten opzichte van vorig jaar is de omzet gestegen.", keep=["Ten"])
add("nl-NL", "filler_collision", "Er is nog koffie in de keuken als je wilt.", keep=["Er"])
add("nl-NL", "filler_collision", "Ik denk dat er morgen een vergadering is om tien uur.", keep=["er"])
add("nl-NL", "filler_collision", "Er zijn er nog twee over, dus we hebben er genoeg.", keep=["Er", "er"])
add("nl-NL", "filler_collision", "Kun je er even naar kijken en er later op terugkomen?", keep=["er"])
add("nl-NL", "numbers_native", "Het pakket kost drieëntwintig euro vijftig en komt op vijf maart aan.")
add("nl-NL", "foreign_clean", "Kun je me het verslag sturen voor het einde van de dag?")

# ---- German: "er" (he), "um" (at / around), "am" (on the), "August" ---------------
add("de-DE", "filler_collision", "Er kommt um drei Uhr nach Hause.", keep=["Er", "um"])
add("de-DE", "filler_collision", "Ich glaube, er hat um die zwanzig Bewerbungen geschickt.", keep=["er", "um"])
add("de-DE", "itn_collision", "Wir treffen uns um acht am Bahnhof.", keep=["um", "am"])
add("de-DE", "itn_collision", "Er war am Montag um neun im Büro.", keep=["Er", "am", "um"])
add("de-DE", "filler_collision", "Um ehrlich zu sein, er hat recht.", keep=["Um", "er"])
add("de-DE", "itn_collision", "Am fünften August fahren wir in den Urlaub.", keep=["Am", "August"])
add("de-DE", "filler_collision", "Kannst du ihn um eine Rückmeldung bitten? Er antwortet meistens schnell.", keep=["um", "Er"])
add("de-DE", "itn_collision", "Der Termin ist um halb zehn am Dienstag.", keep=["um", "am"])
add("de-DE", "numbers_native", "Die Rechnung beträgt zweihundertfünfzig Euro und ist am fünfzehnten fällig.")
add("de-DE", "foreign_clean", "Bitte schick mir die Unterlagen bis Ende der Woche.")

# ---- Danish: "er" (is), "at" (to / that) ------------------------------------------
add("da-DK", "filler_collision", "Det er godt at se dig igen.", keep=["er", "at"])
add("da-DK", "filler_collision", "Han er ikke hjemme, men hun er på kontoret.", keep=["er"])
add("da-DK", "filler_collision", "Vi skal huske at sende rapporten, den er vigtig.", keep=["at", "er"])
add("da-DK", "filler_collision", "Mødet er klokken ti, og det er i det store lokale.", keep=["er"])
add("da-DK", "filler_collision", "Er du klar til at tage af sted?", keep=["Er", "at"])
add("da-DK", "filler_collision", "Det er svært at sige, om det er en god idé.", keep=["er", "at"])
add("da-DK", "numbers_native", "Prisen er to hundrede og femogtyve kroner.")
add("da-DK", "foreign_clean", "Kan du sende mig referatet inden i morgen?")

# ---- Norwegian: "er" (is) ---------------------------------------------------------
add("nb-NO", "filler_collision", "Det er bra at du kom.", keep=["er"])
add("nb-NO", "filler_collision", "Han er på jobb, og hun er hjemme.", keep=["er"])
add("nb-NO", "filler_collision", "Møtet er klokken ti i morgen.", keep=["er"])
add("nb-NO", "filler_collision", "Er det noe jeg kan hjelpe med?", keep=["Er"])
add("nb-NO", "filler_collision", "Det er viktig at vi sender rapporten i dag.", keep=["er"])
add("nb-NO", "foreign_clean", "Kan du sende meg notatene fra møtet?")

# ---- Swedish: "er" (your, formal) -------------------------------------------------
add("sv-SE", "filler_collision", "Jag skickar rapporten till er imorgon.", keep=["er"])
add("sv-SE", "filler_collision", "Tack för att ni kom, det här är er kopia.", keep=["er"])
add("sv-SE", "numbers_native", "Mötet börjar klockan halv tio och kostar tvåhundra kronor.")
add("sv-SE", "foreign_clean", "Kan du skicka mig anteckningarna från mötet?")

# ---- Portuguese: "um" (a / one) — both European and Brazilian voices --------------
add("pt-PT", "filler_collision", "Quero um café e um pão, por favor.", keep=["um"])
add("pt-PT", "filler_collision", "Ele tem um irmão e uma irmã.", keep=["um"])
add("pt-PT", "filler_collision", "Foi um dia muito longo, mas um bom dia.", keep=["um"])
add("pt-PT", "numbers_native", "A reunião é às três e meia e custa vinte e cinco euros.")
add("pt-PT", "foreign_clean", "Podes enviar-me o documento até amanhã?")
add("pt-BR", "filler_collision", "Preciso de um minuto para pensar.", keep=["um"])
add("pt-BR", "filler_collision", "Tenho um amigo que mora em São Paulo.", keep=["um"])
add("pt-BR", "filler_collision", "Há um problema com o relatório de ontem.", keep=["um"])
add("pt-BR", "foreign_clean", "Você pode me mandar o documento até amanhã?")

# ---- Polish: "ten" (this) ---------------------------------------------------------
add("pl-PL", "itn_collision", "Ten dom jest bardzo stary.", keep=["Ten"])
add("pl-PL", "itn_collision", "Czy widziałeś ten film w zeszłym tygodniu?", keep=["ten"])
add("pl-PL", "itn_collision", "Ten projekt musimy skończyć do piątku.", keep=["Ten"])
add("pl-PL", "itn_collision", "Nie ten, tylko tamten stół.", keep=["ten"])
add("pl-PL", "itn_collision", "Ten człowiek pomógł mi wczoraj.", keep=["Ten"])
add("pl-PL", "itn_collision", "Podoba mi się ten pomysł, ale ten drugi też jest dobry.", keep=["ten"])
add("pl-PL", "numbers_native", "Spotkanie jest o dziesiątej trzydzieści, a bilet kosztuje sto pięćdziesiąt złotych.")
add("pl-PL", "foreign_clean", "Możesz mi wysłać notatki ze spotkania?")

# ---- Czech / Slovak: "ten" (that) -------------------------------------------------
add("cs-CZ", "itn_collision", "Ten muž stojí u dveří.", keep=["Ten"])
add("cs-CZ", "itn_collision", "Chci ten modrý svetr, ne ten červený.", keep=["ten"])
add("cs-CZ", "itn_collision", "Ten dokument musíme poslat dnes.", keep=["Ten"])
add("cs-CZ", "itn_collision", "Viděl jsi ten nový film?", keep=["ten"])
add("cs-CZ", "itn_collision", "Ten návrh se mi líbí.", keep=["Ten"])
add("cs-CZ", "numbers_native", "Schůzka je v deset třicet a stojí to dvě stě korun.")
add("cs-CZ", "foreign_clean", "Můžeš mi poslat poznámky ze schůzky?")
add("sk-SK", "itn_collision", "Ten muž stojí pri dverách.", keep=["Ten"])
add("sk-SK", "itn_collision", "Chcem ten modrý sveter.", keep=["ten"])
add("sk-SK", "itn_collision", "Ten dokument musíme poslať dnes.", keep=["Ten"])
add("sk-SK", "foreign_clean", "Môžeš mi poslať poznámky zo stretnutia?")

# ---- Lithuanian: "ten" (there); Latvian: "dot" (to give) --------------------------
add("lt-LT", "itn_collision", "Jis gyvena ten, prie upės.", keep=["ten"])
add("lt-LT", "itn_collision", "Ten yra daug žmonių šiandien.", keep=["Ten"])
add("lt-LT", "itn_collision", "Palik knygą ten, ant stalo.", keep=["ten"])
add("lt-LT", "foreign_clean", "Ar gali atsiųsti man susitikimo užrašus?")
add("lv-LV", "itn_collision", "Es gribu dot viņam šo grāmatu.", keep=["dot"])
add("lv-LV", "itn_collision", "Vai vari man dot padomu?", keep=["dot"])
add("lv-LV", "itn_collision", "Mums vajag dot atbildi līdz rītdienai.", keep=["dot"])
add("lv-LV", "foreign_clean", "Vai vari atsūtīt man sanāksmes piezīmes?")

# ---- Croatian / Slovenian: "um" (mind) --------------------------------------------
add("hr-HR", "filler_collision", "Njegov um je bistar i brz.", keep=["um"])
add("hr-HR", "filler_collision", "Zdrav um u zdravom tijelu.", keep=["um"])
add("hr-HR", "foreign_clean", "Možeš li mi poslati bilješke sa sastanka?")
add("sl-SI", "filler_collision", "Njegov um je zelo bister.", keep=["um"])
add("sl-SI", "filler_collision", "Zdrav um v zdravem telesu.", keep=["um"])
add("sl-SI", "foreign_clean", "Mi lahko pošlješ zapiske s sestanka?")

# ---- French / Italian / Spanish: no filler collision; numbers + clean --------------
add("fr-FR", "itn_collision", "Il a six ans et il habite à cent mètres d'ici.", keep=["six", "cent"])
add("fr-FR", "itn_collision", "C'est un point de vue intéressant, en second lieu.", keep=["point", "second"])
add("fr-FR", "numbers_native", "La réunion est à quatorze heures trente et le billet coûte vingt-cinq euros.")
add("fr-FR", "foreign_clean", "Peux-tu m'envoyer le compte rendu avant la fin de la journée ?")
add("it-IT", "numbers_native", "La riunione è alle dieci e mezza e costa venticinque euro.")
add("it-IT", "foreign_clean", "Puoi mandarmi gli appunti della riunione?")
add("it-IT", "foreign_clean", "Ci vediamo domani mattina in ufficio.")
add("es-ES", "numbers_native", "La reunión es a las diez y media y cuesta veinticinco euros.")
add("es-ES", "foreign_clean", "¿Puedes enviarme las notas de la reunión?")
add("es-ES", "foreign_clean", "Nos vemos mañana por la mañana en la oficina.")

# ---- Hungarian / Finnish / Romanian / Estonian / Maltese: controls ----------------
add("hu-HU", "numbers_native", "A találkozó fél tízkor kezdődik és kétezer forintba kerül.")
add("hu-HU", "foreign_clean", "El tudod küldeni a jegyzeteket a megbeszélésről?")
add("fi-FI", "numbers_native", "Kokous alkaa puoli kymmeneltä ja maksaa kaksikymmentäviisi euroa.")
add("fi-FI", "foreign_clean", "Voitko lähettää minulle kokouksen muistiinpanot?")
add("ro-RO", "numbers_native", "Ședința este la zece și jumătate și costă douăzeci și cinci de lei.")
add("ro-RO", "foreign_clean", "Poți să-mi trimiți notițele de la ședință?")
add("et-EE", "foreign_clean", "Kas saad mulle koosoleku märkmed saata?")
add("mt-MT", "foreign_clean", "Tista' tibgħatli n-noti tal-laqgħa?")

# ---- Non-Latin scripts: controls (English regexes cannot match Cyrillic/Greek) ----
add("el-GR", "foreign_clean", "Μπορείς να μου στείλεις τις σημειώσεις της συνάντησης;")
add("el-GR", "numbers_native", "Η συνάντηση είναι στις δέκα και μισή και κοστίζει είκοσι πέντε ευρώ.")
add("bg-BG", "foreign_clean", "Можеш ли да ми изпратиш бележките от срещата?")
add("ru-RU", "foreign_clean", "Можешь прислать мне заметки со встречи?")
add("ru-RU", "numbers_native", "Встреча в половине одиннадцатого, билет стоит двести рублей.")
add("uk-UA", "foreign_clean", "Можеш надіслати мені нотатки зі зустрічі?")

# ---- English controls: the rules MUST keep firing ---------------------------------
add("en-US", "english_control", "Call me at two one two five five five zero one four seven.", convert=["212-555-0147"])
add("en-US", "english_control", "It cost eighty million dollars last year.", convert=["$80 million"])
add("en-US", "english_control", "The meeting is on March twelfth two thousand seven at three thirty PM.", convert=["March 12, 2007"])
add("en-US", "english_control", "Send it to john dot smith at example dot com.")  # both engines already emit dots; observe
add("en-US", "english_control", "Twenty one percent of users upgraded.", convert=["21%"])
add("en-US", "english_control", "Um, I think we should, uh, wait until seventy eight thousand units ship.", convert=["78,000"], drop=["um", "uh"])
add("en-US", "english_control", "Er, let me check the calendar for the fourteenth.", convert=["14th"], drop=["er"])
add("en-US", "english_control", "Our revenue grew from two million to three point five million.", convert=["3.5 million"])
add("en-US", "english_control", "The invoice number is four seven one two.")  # a bare 4-digit read is not an ITN rule; observe
add("en-US", "english_control", "The gap is about five millimeters wide.")
add("en-US", "english_control", "We need forty two chairs and one hundred and twenty plates.", convert=["42", "120"])
add("en-US", "english_short", "Yes.")
add("en-US", "english_short", "On my way.")
add("en-US", "english_short", "Um, yeah, okay.", drop=["um"])
add("en-US", "english_short", "Twenty twenty six.", convert=["2026"])

# ---- Mixed-language dictations ----------------------------------------------------
add("en-US", "mixed", "I sent the Krankenversicherung form to the Finanzamt on the fifth of May.", convert=["May 5"])
add("de-DE", "mixed", "Wir müssen das Deployment um drei am Nachmittag mergen.", keep=["um", "am"])
add("nl-NL", "mixed", "Er is een bug in de login flow, ten minste in de staging build.", keep=["Er", "ten"])

# ---- Wave 2 (2026-09-03): more sentences for the collisions wave 1 proved on real engine output ----
add("de-DE", "itn_collision", "Wir sehen uns um neun am Eingang.", keep=["um", "am"])
add("de-DE", "filler_collision", "Er hat gesagt, dass er um zehn am Flughafen ist.", keep=["Er", "er", "um", "am"])
add("de-DE", "itn_collision", "Ruf mich bitte um sieben am Abend an.", keep=["um", "am"])
add("de-DE", "filler_collision", "Er fragt, ob er um Hilfe bitten darf.", keep=["Er", "er", "um"])
add("de-DE", "filler_collision", "Am Wochenende ist er um die zwanzig Kilometer gelaufen.", keep=["Am", "er", "um"])
add("de-DE", "itn_collision", "Wir treffen uns um vier am Marktplatz, er kommt später.", keep=["um", "am", "er"])
add("de-DE", "filler_collision", "Er arbeitet um diese Zeit meistens am Laptop.", keep=["Er", "um", "am"])
add("de-DE", "itn_collision", "Kannst du um sechs am Bahnhof sein? Er wartet dort.", keep=["um", "am", "Er"])
add("nl-NL", "itn_collision", "Ten slotte wil ik iedereen bedanken.", keep=["Ten"])
add("nl-NL", "filler_collision", "Er is ten minste één optie die werkt.", keep=["Er", "ten"])
add("nl-NL", "filler_collision", "Ik heb er ten minste drie gezien.", keep=["er", "ten"])
add("nl-NL", "filler_collision", "Er staat een pakket voor de deur.", keep=["Er"])
add("nl-NL", "filler_collision", "Hoe laat is er morgen een afspraak?", keep=["er"])
add("nl-NL", "filler_collision", "Er wordt gezegd dat er regen komt.", keep=["Er", "er"])
add("nl-NL", "itn_collision", "Ten eerste is het te duur, ten tweede is het te laat.", keep=["Ten", "ten"])
add("nl-NL", "filler_collision", "Wat is er aan de hand?", keep=["er"])
add("da-DK", "filler_collision", "Hvad er der sket?", keep=["er"])
add("da-DK", "filler_collision", "Det er en god dag at gå en tur.", keep=["er", "at"])
add("da-DK", "filler_collision", "Hun er læge, og han er lærer.", keep=["er"])
add("da-DK", "filler_collision", "Jeg tror, det er tid til at gå hjem.", keep=["er", "at"])
add("da-DK", "filler_collision", "Er der noget, jeg kan hjælpe med?", keep=["Er"])
add("da-DK", "filler_collision", "Det er ikke nemt at forklare.", keep=["er", "at"])
add("sv-SE", "filler_collision", "Vi hörde av er i går, tack för brevet.", keep=["er"])
add("sv-SE", "filler_collision", "Har ni glömt er kod igen?", keep=["er"])
add("sv-SE", "filler_collision", "Vi behöver er hjälp med projektet.", keep=["er"])
add("sv-SE", "filler_collision", "Det är er tur att välja.", keep=["er"])
add("pt-PT", "filler_collision", "Vou tomar um banho e depois um café.", keep=["um"])
add("pt-PT", "filler_collision", "Ele comprou um carro novo.", keep=["um"])
add("pt-PT", "filler_collision", "Há um erro no relatório.", keep=["um"])
add("pt-PT", "filler_collision", "Isso é um bom sinal.", keep=["um"])
add("pt-PT", "filler_collision", "Preciso de um médico.", keep=["um"])
add("pt-BR", "filler_collision", "Foi um prazer conhecer você.", keep=["um"])
add("pt-BR", "filler_collision", "Quero um copo de água.", keep=["um"])
add("pt-BR", "filler_collision", "Tem um cachorro no jardim.", keep=["um"])
add("pl-PL", "itn_collision", "Czy ten pociąg jedzie do Krakowa?", keep=["ten"])
add("pl-PL", "itn_collision", "Ten sklep jest zamknięty w niedzielę.", keep=["Ten"])
add("pl-PL", "itn_collision", "Lubię ten kolor.", keep=["ten"])
add("pl-PL", "itn_collision", "Ten raport trzeba wysłać dzisiaj.", keep=["Ten"])
add("pl-PL", "itn_collision", "Kto napisał ten list?", keep=["ten"])
add("cs-CZ", "itn_collision", "Ten vlak jede do Prahy.", keep=["Ten"])
add("cs-CZ", "itn_collision", "Znáš ten obchod na rohu?", keep=["ten"])
add("cs-CZ", "itn_collision", "Ten problém musíme vyřešit dnes.", keep=["Ten"])
add("cs-CZ", "itn_collision", "Kdo napsal ten dopis?", keep=["ten"])
add("sk-SK", "itn_collision", "Ten vlak ide do Bratislavy.", keep=["Ten"])
add("sk-SK", "itn_collision", "Poznáš ten obchod na rohu?", keep=["ten"])
add("sk-SK", "itn_collision", "Kto napísal ten list?", keep=["ten"])
add("lt-LT", "itn_collision", "Ar tu buvai ten vakar?", keep=["ten"])
add("lt-LT", "itn_collision", "Ten labai gražu vasarą.", keep=["Ten"])
add("lt-LT", "itn_collision", "Mes nuėjome ten pėsčiomis.", keep=["ten"])
add("nb-NO", "filler_collision", "Hva er det som skjer?", keep=["er"])
add("nb-NO", "filler_collision", "Det er ikke lett å forklare.", keep=["er"])
add("nb-NO", "filler_collision", "Hun er lege, og han er lærer.", keep=["er"])
add("sl-SI", "filler_collision", "Ima bister um.", keep=["um"])
add("sl-SI", "filler_collision", "Um in telo sta povezana.", keep=["Um"])
add("hr-HR", "filler_collision", "Ima bistar um.", keep=["um"])
add("hr-HR", "filler_collision", "Um i tijelo su povezani.", keep=["Um"])


def cases() -> list[dict]:
    if CASES_FILE is not None:
        return sealed_cases(CASES_FILE)
    rows = []
    for i, (cid, locale, bucket, text, keep, convert, drop) in enumerate(C):
        voices = VOICES[locale]
        rows.append({
            "id": cid, "locale": locale, "lang": locale.split("-")[0], "bucket": bucket,
            "text": text, "voice": voices[i % len(voices)],
            "must_keep": keep, "must_convert": convert, "must_drop": drop,
        })
    ids = [r["id"] for r in rows]
    assert len(ids) == len(set(ids)), "duplicate case ids"
    return rows


def sealed_cases(path: Path) -> list[dict]:
    """#4450: a generated scenario file (`gen_sealed_scenarios.py --lang`) as synthesis cases.
    Voices alternate by row order within the language, so each shape hears both voices."""
    rows, seen = [], collections.Counter()
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        r = json.loads(line)
        lang = r.get("lang") or "en"
        locale = SEALED_LOCALES[lang]
        voices = VOICES[locale]
        rows.append({"id": r["id"], "locale": locale, "lang": lang, "bucket": r.get("shape"),
                     "text": r["voice_text"],
                     # A row may name its voice (English: the original audio's, unrecorded).
                     "voice": r.get("voice") or voices[seen[lang] % len(voices)],
                     "must_keep": (), "must_convert": (), "must_drop": (),
                     # Carried to the recognition export unchanged (#4450 chunk 3).
                     "traps": r.get("traps", []), "trap_verified": r.get("trap_verified")})
        seen[lang] += 1
    ids = [r["id"] for r in rows]
    assert len(ids) == len(set(ids)), "duplicate case ids"
    return rows


def _audio_binding(r: dict) -> str:
    """What a WAV was made from: reuse is allowed only when text, voice, locale and output
    format all match (#4450; the size-only reuse could keep audio for edited text)."""
    return hashlib.sha256(json.dumps(
        [r["text"], r["voice"], r["locale"], "riff-16khz-16bit-mono-pcm"],
        ensure_ascii=False).encode("utf-8")).hexdigest()


# ---- Stage 1: Azure TTS ------------------------------------------------------------

def ssml(text: str, voice: str, xml_lang: str) -> str:
    return (f'<speak version="1.0" xml:lang="{xml_lang}">'
            f'<voice name="{voice}">{html.escape(text)}</voice></speak>')


def synth(run: Path) -> None:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import judge_spend
    key = os.environ.get("AZURE_SPEECH_KEY", "").strip()
    region = os.environ.get("AZURE_SPEECH_REGION", "eastus2").strip() or "eastus2"
    if not key:
        sys.exit("AZURE_SPEECH_KEY not set — run via `get-key launch`")
    wav_dir = run / "wav"
    wav_dir.mkdir(parents=True, exist_ok=True)
    url = f"https://{region}.tts.speech.microsoft.com/cognitiveservices/v1"
    rows = cases()
    chars = sum(len(r["text"]) for r in rows)
    print(f"{len(rows)} cases, {chars:,} chars (~${chars / 1e6 * judge_spend.AZURE_TTS_PER_M_CHARS:.2f} on Azure credits)", file=sys.stderr)
    done = skipped = 0
    ledger = os.environ.get("EW_JUDGE_USAGE_LOG")
    for r in rows:
        out = wav_dir / f"{r['id']}.wav"
        binding = out.with_suffix(".binding")
        if CASES_FILE is not None:
            if out.exists() and binding.exists() and binding.read_text().strip() == _audio_binding(r):
                skipped += 1
                continue
        elif out.exists() and out.stat().st_size > 1000:
            skipped += 1
            continue
        # #4450: spend check before the request (cap, when set, covers TTS too).
        judge_spend.precheck_spend("azure-tts", reserve_usd=len(r["text"]) / 1e6 * judge_spend.AZURE_TTS_PER_M_CHARS)
        body = ssml(r["text"], r["voice"], r["locale"]).encode("utf-8")
        req = urllib.request.Request(url, data=body, headers={
            "Ocp-Apim-Subscription-Key": key,
            "Content-Type": "application/ssml+xml",
            "X-Microsoft-OutputFormat": "riff-16khz-16bit-mono-pcm",
            "User-Agent": "EnviousWispr-language-gate-benchmark",
        })
        for attempt in range(5):
            try:
                with urllib.request.urlopen(req, timeout=60) as resp:
                    out.write_bytes(resp.read())
                break
            except urllib.error.HTTPError as e:
                if e.code in (429, 500, 502, 503, 504) and attempt < 4:
                    time.sleep(2 ** attempt)
                    continue
                sys.exit(f"TTS failed for {r['id']}: HTTP {e.code} {e.read()[:200]!r}")
        if ledger:
            # One ledger row per completed paid request, written before anything can fail.
            with open(ledger, "a", encoding="utf-8") as f:
                f.write(json.dumps({"deployment": "azure-tts", "chars": len(r["text"]),
                                    "id": r["id"]}) + "\n")
        if CASES_FILE is not None:
            if out.stat().st_size <= 1000:
                sys.exit(f"TTS returned no audio for {r['id']}")
            binding.write_text(_audio_binding(r) + "\n")
        done += 1
        time.sleep(0.15)  # Azure asks for a gentle ramp rather than a spike
    print(f"synth: {done} new, {skipped} already present", file=sys.stderr)

    (run / "cases.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))


# ---- Stage 2: the engines ----------------------------------------------------------

def parakeet_out(run: Path, model: str) -> Path:
    """One output file per Parakeet model, so an Ultra run never reuses v3 rows."""
    return run / f"parakeet-{model}.jsonl"


def _require_wavs(run: Path) -> None:
    missing = [r["id"] for r in cases() if not (run / "wav" / f"{r['id']}.wav").exists()]
    if missing:
        sys.exit(f"{len(missing)} WAVs missing (run --synth first): {missing[:5]}")


def transcribe(run: Path, parakeet_model: str, parakeet_model_dir: Path) -> None:
    rows = cases()
    wav_dir = run / "wav"
    _require_wavs(run)
    if not PARAKEET_RUNNER.exists():
        sys.exit(f"missing runner binary: {PARAKEET_RUNNER}\n"
                 "Build it with `swift build -c release` in its package.")

    if not parakeet_model_dir.is_dir():
        sys.exit(f"Parakeet {parakeet_model} model folder missing: {parakeet_model_dir}")

    pk_manifest = run / "parakeet-manifest.jsonl"
    pk_manifest.write_text("".join(
        json.dumps({"id": r["id"], "wav": str(wav_dir / f"{r['id']}.wav")}) + "\n" for r in rows))
    pk_out = parakeet_out(run, parakeet_model)
    if pk_out.exists():
        _verified_parakeet(run, parakeet_model)
    else:
        before = _parakeet_context(run, parakeet_model)
        print(f"Parakeet {parakeet_model} …", file=sys.stderr)
        subprocess.run([str(PARAKEET_RUNNER), "--model", parakeet_model,
                        "--model-dir", str(parakeet_model_dir), str(pk_manifest), str(pk_out)],
                       check=True)
        if before != _parakeet_context(run, parakeet_model):
            raise ValueError("Parakeet inputs changed during transcription")
        pk_out.with_suffix(".provenance.json").write_text(json.dumps(before, sort_keys=True) + "\n")
        _verified_parakeet(run, parakeet_model)
    print("transcribe: done (parakeet)", file=sys.stderr)


def whisper_out(run: Path) -> Path:
    return run / "whisper-transcribecpp.jsonl"


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def _whisper_manifest() -> tuple[dict, str]:
    """The shipped Whisper model's identity and the GGUF SHA-256 its delivery manifest pins."""
    m = json.loads(WHISPER_MANIFEST.read_text())
    ggufs = [f for f in m["files"] if f["path"].endswith(".gguf")]
    if len(ggufs) != 1:
        raise ValueError(f"{WHISPER_MANIFEST.name}: expected one GGUF, found {len(ggufs)}")
    ident = {k: m["identity"][k] for k in ("name", "revision", "variant", "runtimeABI")}
    return ident, ggufs[0]["sha256"]


def _whisper_context(run: Path) -> dict:
    """What a Whisper output was produced from: manifest identity and pinned GGUF, the runner
    test's source and every WAV. Recorded at transcription time and compared on every reuse."""
    ident, gguf_sha = _whisper_manifest()
    return {
        "engine": "whisper-transcribecpp",
        "manifest_identity": ident,
        "model_sha256": gguf_sha,
        "runner_source_sha256": _sha256(WHISPER_RUNNER_SOURCE),
        "audio_sha256": {r["id"]: _sha256(run / "wav" / f"{r['id']}.wav") for r in cases()},
    }


def transcribe_whisper(run: Path, gguf: Path) -> None:
    """Whisper on transcribe.cpp: one test process over every WAV, refusing a GGUF that is not
    the one the shipped delivery manifest pins."""
    rows = cases()
    _require_wavs(run)
    out = whisper_out(run)
    if out.exists():
        _verified_whisper(run)
        print("transcribe: whisper output present and verified", file=sys.stderr)
        return
    if not gguf.is_file():
        sys.exit(f"Whisper GGUF missing: {gguf}")
    before = _whisper_context(run)
    if _sha256(gguf) != before["model_sha256"]:
        sys.exit(f"{gguf} is not the GGUF {WHISPER_MANIFEST.name} pins")
    manifest = run / "whisper-manifest.jsonl"
    manifest.write_text("".join(
        json.dumps({"id": r["id"], "wav": str((run / "wav" / f"{r['id']}.wav").resolve())}) + "\n"
        for r in rows))
    env = {**os.environ,
           "TEST_RUNNER_EW_WHISPER_FILE_MANIFEST": str(manifest.resolve()),
           "TEST_RUNNER_EW_WHISPER_FILE_OUT": str(out.resolve()),
           "TEST_RUNNER_EW_WHISPER_FILE_GGUF": str(gguf.resolve()),
           "TEST_RUNNER_EW_WHISPER_FILE_EXPECTED_MODEL_SHA256": before["model_sha256"]}
    log = run / "whisper-transcribe.log"
    print(f"Whisper (transcribe.cpp) … log: {log}", file=sys.stderr)
    with log.open("w") as f:
        rc = subprocess.run([str(ROOT / "scripts/xcode-test.sh"), "--filter", WHISPER_RUNNER_TEST],
                            env=env, stdout=f, stderr=subprocess.STDOUT).returncode
    if rc != 0 or not out.exists():
        sys.exit(f"Whisper runner failed (exit {rc}, output {'present' if out.exists() else 'missing'}); see {log}")
    if before != _whisper_context(run):
        raise ValueError("Whisper inputs changed during transcription")
    out.with_suffix(".provenance.json").write_text(json.dumps(before, sort_keys=True) + "\n")
    _verified_whisper(run)
    print("transcribe: done (whisper)", file=sys.stderr)


def _verified_whisper(run: Path) -> dict[str, dict]:
    path = whisper_out(run)
    receipt = path.with_suffix(".provenance.json")
    if not receipt.is_file():
        raise ValueError(f"{path.name}: missing provenance; delete it and rerun transcription")
    context = _whisper_context(run)
    if json.loads(receipt.read_text()) != context:
        raise ValueError(f"{path.name}: audio, model or runner changed; delete it and rerun transcription")
    rows = _jsonl(path, {r["id"] for r in cases()})
    for cid, row in rows.items():
        if "error" in row or not isinstance(row.get("text"), str) \
                or row.get("model_sha256") != context["model_sha256"]:
            raise ValueError(f"{path.name}: {cid} is not a successful text row from the pinned model")
    return rows


# ---- #4450: recognition export for the international sealed exams -----------------

def _audio_source(run: Path, c: dict, audio_sha: str, original: dict[str, dict] | None) -> dict:
    """What the case's WAV is proven to be made from, or exit. Synthesized audio: its `.binding`
    must equal the binding of the CURRENT case text, voice and locale (an edited case keeps its id
    and old WAV until re-synthesized). Original recordings (English sealed audio, no binding): the
    case text must equal the sealed source row and the WAV must hash to the recorded source sha."""
    wav = run / "wav" / f"{c['id']}.wav"
    binding = wav.with_suffix(".binding")
    if binding.exists():
        if binding.read_text().strip() != _audio_binding(c):
            sys.exit(f"{c['id']}: audio was synthesized from other text or voice; re-run --synth")
        return {"kind": "synthesized", "binding": _audio_binding(c)}
    if original is None:
        sys.exit(f"{c['id']}: no synthesis binding and no --original-audio-source")
    src = original.get(c["id"])
    if src is None or src.get("voice_text") != c["text"]:
        sys.exit(f"{c['id']}: case text differs from the original-audio source row")
    shas = json.loads((run / "source-audio-sha256.json").read_text())
    if shas.get(c["id"]) != audio_sha:
        sys.exit(f"{c['id']}: audio does not match the recorded original-audio sha256")
    return {"kind": "original", "source_sha256": shas[c["id"]]}


def sealed_export(run: Path, dest: Path, population: str, engine: str,
                  parakeet_model: str | None, original_source: Path | None = None) -> None:
    """One row per intended case, in the cases-file order, for the replay and authoring stages.
    `asr_input` is the recogniser's text untouched; an empty one is a recognition failure (its own
    denominator), never dropped. Whisper's detected language is kept as reported, null or not;
    Parakeet has none (null). Audio, voice and dependency identities come from the same
    provenance the transcription step verified."""
    if CASES_FILE is None:
        sys.exit("--sealed-export needs --cases-file")
    if engine == "parakeet":
        rows = _verified_parakeet(run, parakeet_model)
        context = _parakeet_context(run, parakeet_model)
        backend, engine_name = "parakeet", f"parakeet-{parakeet_model}"
    else:
        rows = _verified_whisper(run)
        context = _whisper_context(run)
        backend, engine_name = "whisper", "whisper-transcribecpp"
    identity = {k: v for k, v in context.items() if k != "audio_sha256"}
    src = {json.loads(l)["id"]: json.loads(l) for l in CASES_FILE.read_text(encoding="utf-8").splitlines() if l.strip()}
    original = None
    if original_source is not None:
        original = {json.loads(l)["id"]: json.loads(l)
                    for l in original_source.read_text(encoding="utf-8").splitlines() if l.strip()}
    out = []
    for c in cases():
        r = rows[c["id"]]
        source = _audio_source(run, c, context["audio_sha256"][c["id"]], original)
        text = r["text"]
        lang_reported = r.get("detected_lang") if engine == "whisper" else None
        out.append({
            "id": c["id"], "population": population, "lang": c["lang"], "shape": c["bucket"],
            "traps": c.get("traps", []), "voice_text": c["text"], "asr_input": text,
            "backend": backend, "engine": engine_name, "engine_language": lang_reported,
            "engine_language_differs": (lang_reported is not None and lang_reported != c["lang"]),
            "recognition_failure": not text.strip(),
            "audio": str((run / "wav" / f"{c['id']}.wav").resolve()),
            "audio_sha256": context["audio_sha256"][c["id"]],
            "voice": c["voice"], "audio_source": source, "dependencies": identity,
            **({"expected_output": src[c["id"]]["expected_output"]} if "expected_output" in src[c["id"]] else {}),
        })
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in out), encoding="utf-8")
    fails = sum(r["recognition_failure"] for r in out)
    differs = sum(r["engine_language_differs"] for r in out)
    print(f"sealed export: {len(out)} rows, recognition failures {fails}, "
          f"engine language differs {differs} -> {dest}", file=sys.stderr)


def replay_manifest(export: Path, dest: Path, fidelity: int = 0) -> None:
    """The FileImportReplayRunner manifest for one recognition export: id, the untouched
    `asr_input` as `text`, backend and the reported engine language (null stays null; the runner
    makes every language and preparation decision itself). Recognition failures are not replayed
    and are listed with their reason in `<dest>.dispositions.json`. With `fidelity`, also writes
    `<dest stem>.fidelity.jsonl`: that many replayable rows, stratified by shape (each shape's share
    of the replayable rows, largest remainders first), drawn with a fixed per-language seed."""
    import random
    rows = [json.loads(l) for l in export.read_text(encoding="utf-8").splitlines() if l.strip()]
    if not rows or len({r["id"] for r in rows}) != len(rows):
        sys.exit(f"{export}: empty or duplicate ids")
    keep = [r for r in rows if not r["recognition_failure"]]
    excluded = [{"id": r["id"], "reason": "recognition_failure"} for r in rows if r["recognition_failure"]]

    def line(r: dict) -> str:
        return json.dumps({"id": r["id"], "text": r["asr_input"], "backend": r["backend"],
                           "engine_language": r["engine_language"]}, ensure_ascii=False) + "\n"

    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text("".join(map(line, keep)), encoding="utf-8")
    disp = {"export": str(export), "export_sha256": hashlib.sha256(export.read_bytes()).hexdigest(),
            "intended": len(rows), "replayed": len(keep), "excluded": excluded}
    if fidelity:
        if fidelity > len(keep):
            sys.exit(f"{export}: {fidelity} fidelity clips asked, {len(keep)} replayable")
        by_shape = collections.defaultdict(list)
        for r in keep:
            by_shape[r["shape"]].append(r)
        quota = {s: fidelity * len(v) / len(keep) for s, v in by_shape.items()}
        take = {s: int(q) for s, q in quota.items()}
        for s in sorted(quota, key=lambda s: (-(quota[s] - take[s]), s))[:fidelity - sum(take.values())]:
            take[s] += 1
        rng = random.Random(f"4450-fidelity-{rows[0]['lang']}")
        picked = []
        for s in sorted(by_shape):
            pool = sorted(by_shape[s], key=lambda r: r["id"])
            picked += rng.sample(pool, take[s])
        picked.sort(key=lambda r: r["id"])
        fid = dest.with_name(dest.stem + ".fidelity.jsonl")
        fid.write_text("".join(map(line, picked)), encoding="utf-8")
        disp["fidelity"] = {"file": fid.name, "rows": len(picked), "by_shape": take,
                            "seed": f"4450-fidelity-{rows[0]['lang']}"}
    dest.with_name(dest.name + ".dispositions.json").write_text(
        json.dumps(disp, ensure_ascii=False, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print(f"replay manifest: {len(keep)}/{len(rows)} rows, excluded {len(excluded)}"
          + (f", fidelity {fidelity}" if fidelity else "") + f" -> {dest}", file=sys.stderr)


# ---- Stage 3: the fixture the Swift benchmark reads --------------------------------

def _jsonl(path: Path, expected_ids: set[str]) -> dict[str, dict]:
    """Engine output keyed by case id. Fails closed: a duplicate, unknown, or
    missing id is an error, never a silent last-row-wins or a silent omission."""
    out = {}
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        d = json.loads(line)
        cid = d.get("id")
        if cid not in expected_ids:
            raise ValueError(f"{path.name}: unexpected id {cid!r}")
        if cid in out:
            raise ValueError(f"{path.name}: duplicate id {cid!r}")
        out[cid] = d
    missing = sorted(expected_ids - out.keys())
    if missing:
        raise ValueError(f"{path.name}: {len(missing)} case(s) have no row, e.g. {missing[:5]}; "
                         "delete the file and rerun --transcribe")
    return out


def fixture(run: Path, dest: Path, parakeet_model: str) -> None:
    """The historical two-engine shape: rebuilds it from a run directory that already holds
    `whisperkit.jsonl` (#3735: nothing produces that file any more)."""
    rows = cases()
    expected = {r["id"] for r in rows}
    pk = _verified_parakeet(run, parakeet_model)
    wk = _jsonl(run / "whisperkit.jsonl", expected)
    rev = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"],
                         capture_output=True, text=True).stdout.strip()
    lines = []
    for r in rows:
        base = {k: r[k] for k in ("id", "locale", "lang", "bucket", "text", "voice",
                                  "must_keep", "must_convert", "must_drop")}
        p = pk[r["id"]]
        if "text" not in p:
            raise ValueError(f"parakeet.jsonl: {r['id']} has no 'text'")
        lines.append({**base, "engine": "parakeet", "raw": p["text"], "engine_language": None})
        w = wk[r["id"]]
        if "transcript" not in w:
            raise ValueError(f"whisperkit.jsonl: {r['id']} has no 'transcript'")
        lines.append({**base, "engine": "whisperkit", "raw": w["transcript"],
                      "engine_language": w.get("detected_lang"),
                      "engine_language_prob": w.get("detected_prob")})
    assert len(lines) == 2 * len(rows), (len(lines), len(rows))
    dest.parent.mkdir(parents=True, exist_ok=True)
    header = {"_meta": {"generated_at_repo_rev": rev, "run": run.name, "rows": len(lines),
                        "tts": "Azure Neural TTS, riff-16khz-16bit-mono-pcm",
                        "parakeet": f"FluidAudio Parakeet {parakeet_model} via scripts/eval/parakeet_runner",
                        "whisperkit": "openai_whisper-large-v3-v20240930_turbo autodetect via scripts/multilingual-eval/runner"}}
    dest.write_text(json.dumps(header, ensure_ascii=False) + "\n"
                    + "".join(json.dumps(l, ensure_ascii=False) + "\n" for l in lines))
    print(f"fixture: {len(lines)} transcript rows -> {dest}", file=sys.stderr)


def _model_identity(model: str) -> dict:
    """Manifest identity of the model the rows came from, read from the bundled manifest."""
    name = "parakeet-delivery-manifest.json" if model == "ultra" else "parakeet-v3-retired-manifest.json"
    ident = json.loads((ROOT / "Sources/EnviousWispr/Resources" / name).read_text())["identity"]
    return {k: ident[k] for k in ("name", "revision", "variant", "runtimeABI")}


def _parakeet_context(run: Path, model: str) -> dict:
    """What a Parakeet output was produced from: model identity, declared fork pin, runner
    binary and every WAV. Recorded next to the output at transcription time and compared on
    every reuse, so a changed WAV, model or runner can never be attributed to old rows."""
    pin = re.search(r'revision: "([0-9a-f]{40})"',
                    (ROOT / "scripts/eval/parakeet_runner/Package.swift").read_text())
    if not pin:
        raise ValueError("cannot read the runner's FluidAudio pin")
    return {
        "model": model,
        "manifest_identity": _model_identity(model),
        "declared_fork": pin.group(1),
        "runner_sha256": hashlib.sha256(PARAKEET_RUNNER.read_bytes()).hexdigest(),
        "audio_sha256": {r["id"]: hashlib.sha256((run / "wav" / f"{r['id']}.wav").read_bytes()).hexdigest()
                         for r in cases()},
    }


def _verified_parakeet(run: Path, model: str) -> dict[str, dict]:
    path = parakeet_out(run, model)
    receipt = path.with_suffix(".provenance.json")
    if not receipt.is_file():
        raise ValueError(f"{path.name}: missing provenance; rerun transcription")
    if json.loads(receipt.read_text()) != _parakeet_context(run, model):
        raise ValueError(f"{path.name}: audio, identity or runner changed; rerun transcription")
    rows = _jsonl(path, {r["id"] for r in cases()})
    for cid, row in rows.items():
        if row.get("model") != model or not isinstance(row.get("text"), str) or "error" in row:
            raise ValueError(f"{path.name}: {cid} is not a successful {model} text row")
    return rows


def parakeet_fixture(run: Path, dest: Path, model: str) -> None:
    """Parakeet-only companion fixture: same cases and oracles, rows from one model, each with
    the SHA-256 of the WAV it came from. Refuses a partial run or a row for another model."""
    rows = cases()
    expected = {r["id"] for r in rows}
    pk = _verified_parakeet(run, model)
    lines = []
    for r in rows:
        p = pk[r["id"]]
        wav = run / "wav" / f"{r['id']}.wav"
        base = {k: r[k] for k in ("id", "locale", "lang", "bucket", "text", "voice",
                                  "must_keep", "must_convert", "must_drop")}
        lines.append({**base, "engine": "parakeet", "parakeet_model": model, "raw": p["text"],
                      "engine_language": None,
                      "audio_sha256": hashlib.sha256(wav.read_bytes()).hexdigest()})
    rev = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"],
                         capture_output=True, text=True, check=True).stdout.strip()
    fork = re.search(r'revision: "([0-9a-f]{40})"', (ROOT / "scripts/eval/parakeet_runner/Package.swift").read_text())
    if not fork:
        raise ValueError("cannot read the runner's FluidAudio pin")
    header = {"_meta": {"generated_at_repo_rev": rev, "run": run.name, "rows": len(lines),
                        "tts": "Azure Neural TTS, riff-16khz-16bit-mono-pcm",
                        "parakeet_model": _model_identity(model), "fluidaudio_fork": fork.group(1)}}
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(json.dumps(header, ensure_ascii=False) + "\n"
                    + "".join(json.dumps(l, ensure_ascii=False) + "\n" for l in lines))
    print(f"parakeet fixture: {len(lines)} {model} rows -> {dest}", file=sys.stderr)


def whisper_fixture(run: Path, dest: Path) -> None:
    """Whisper-only fixture: same cases and oracles, rows from transcribe.cpp with the native
    detected language and the SHA-256 of each WAV. Refuses a partial or unverified run."""
    rows = cases()
    wh = _verified_whisper(run)
    context = _whisper_context(run)
    lines = []
    for r in rows:
        w = wh[r["id"]]
        base = {k: r[k] for k in ("id", "locale", "lang", "bucket", "text", "voice",
                                  "must_keep", "must_convert", "must_drop")}
        lines.append({**base, "engine": "whisper", "raw": w["text"],
                      "engine_language": w.get("detected_lang"),
                      "audio_sha256": context["audio_sha256"][r["id"]]})
    rev = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"],
                         capture_output=True, text=True, check=True).stdout.strip()
    header = {"_meta": {"generated_at_repo_rev": rev, "run": run.name, "rows": len(lines),
                        "tts": "Azure Neural TTS, riff-16khz-16bit-mono-pcm",
                        "whisper_model": context["manifest_identity"],
                        "whisper_model_sha256": context["model_sha256"],
                        "whisper_runner": f"transcribe.cpp via {WHISPER_RUNNER_TEST}, no language hint"}}
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(json.dumps(header, ensure_ascii=False) + "\n"
                    + "".join(json.dumps(l, ensure_ascii=False) + "\n" for l in lines))
    print(f"whisper fixture: {len(lines)} rows -> {dest}", file=sys.stderr)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", help="run directory, e.g. scripts/eval/runs/language-gate-2026-09-03")
    ap.add_argument("--synth", action="store_true")
    ap.add_argument("--transcribe", action="store_true")
    ap.add_argument("--fixture", metavar="DEST", help="write the Swift benchmark fixture here")
    ap.add_argument("--parakeet-fixture", metavar="DEST",
                    help="write a Parakeet-only companion fixture for --parakeet-model here")
    ap.add_argument("--parakeet-model", choices=("ultra", "v3"),
                    help="Parakeet model for --transcribe and the fixtures (required by them)")
    ap.add_argument("--parakeet-model-dir", type=Path,
                    help="installed Parakeet model folder for --transcribe")
    ap.add_argument("--whisper-gguf", type=Path,
                    help="the shipped Whisper GGUF for --transcribe (adds the transcribe.cpp arm)")
    ap.add_argument("--whisper-fixture", metavar="DEST",
                    help="write the Whisper (transcribe.cpp) fixture here")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--sealed-export", type=Path, metavar="DEST",
                    help="#4450: write the recognition export for --cases-file to DEST")
    ap.add_argument("--population", default="primary", help="#4450: label for --sealed-export rows")
    ap.add_argument("--export-engine", choices=("parakeet", "whisper"),
                    help="#4450: which recogniser's verified output --sealed-export reads")
    ap.add_argument("--original-audio-source", type=Path,
                    help="#4450: sealed corpus whose original recordings an unsynthesized run holds "
                         "(its run folder carries source-audio-sha256.json)")
    ap.add_argument("--replay-manifest", nargs=2, type=Path, metavar=("EXPORT", "DEST"),
                    help="#4450: write the replay-runner manifest for a --sealed-export file")
    ap.add_argument("--fidelity", type=int, default=0,
                    help="#4450: with --replay-manifest, also pick this many stratified fidelity clips")
    ap.add_argument("--cases-file", type=Path,
                    help="#4450: synthesize/transcribe a generated sealed-scenario file instead "
                         "of the built-in language-gate cases")
    a = ap.parse_args()
    if a.replay_manifest:
        replay_manifest(a.replay_manifest[0], a.replay_manifest[1], a.fidelity)
        return
    run = Path(a.run)
    global CASES_FILE
    CASES_FILE = a.cases_file
    if a.list:
        for r in cases():
            print(json.dumps(r, ensure_ascii=False))
        return
    wants_parakeet = a.fixture or a.parakeet_fixture or (a.transcribe and not a.whisper_gguf) \
        or a.parakeet_model or a.parakeet_model_dir
    if wants_parakeet and not a.parakeet_model:
        sys.exit("--parakeet-model is required for the Parakeet arm and the Parakeet fixtures")
    if a.synth:
        synth(run)
    if a.transcribe:
        if a.parakeet_model:
            if not a.parakeet_model_dir:
                sys.exit("--transcribe needs --parakeet-model-dir for the Parakeet arm")
            transcribe(run, a.parakeet_model, a.parakeet_model_dir)
        if a.whisper_gguf:
            transcribe_whisper(run, a.whisper_gguf)
    if a.fixture:
        fixture(run, Path(a.fixture), a.parakeet_model)
    if a.parakeet_fixture:
        parakeet_fixture(run, Path(a.parakeet_fixture), a.parakeet_model)
    if a.whisper_fixture:
        whisper_fixture(run, Path(a.whisper_fixture))
    if a.sealed_export:
        if not a.export_engine:
            sys.exit("--sealed-export needs --export-engine")
        sealed_export(run, a.sealed_export, a.population, a.export_engine, a.parakeet_model,
                      a.original_audio_source)


if __name__ == "__main__":
    main()
