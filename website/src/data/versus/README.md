# Comparison page data

One file per app: `src/data/versus/<slug>.js`. Copy the shape of `wisprflow.js`. The page is `src/pages/compare/<slug>.astro`, a copy of `wisprflow.astro` with its own `meta`. Then run `node scripts/compare-cards.mjs <slug>` to make the picture that shows when somebody shares the link.

- Our side of every round is in `ours.js`. Do not repeat or change it in an app's file.
- Name the source and the check date of every rival fact in the comment at the top of the file, and in `sources`.
- 6 to 9 rounds, at least one with `win: 'theirs'`, at most 45 words of `text` a side. The build stops when one of these is broken.
- A round needs `id`, `win` (`ours`, `theirs`, `even`), `row`, `head`, `text`, `visual` and `why`. The `price` round needs only `id`, `win`, `row` and `why`; its rival side is `cost`.
- Every `visual` needs `alt`, except `said`, `count` and `devices`.

## Round pictures (`visual`)

| id | The rival's side can show |
|---|---|
| `polish` | `where`, `did: []` and: `tone` (three tone buttons), or `picks: []` with `picksTitle` (names of AI choices), or neither. `title` names the window (default: a message to Maya). `stays: 'text'` when the words come out as they were said (add `added: true` when the app does add something, such as punctuation). `plain: true` when no source says that the app follows "2, actually 3". |
| `files` | It works: `formats: ['SRT', …]`, `formatsTitle`, `speakers: false` (times in place of names) or `speakers: 'none'` (text only), `note`, `file` and `lines: [2 lines]` for another file name and words. It does not: `drop`, `note`. |
| `privacy` | `film: true` on the round when the app always needs the internet (`filmRival` at the top of the file renames it in the film). On this Mac: `app`. Both ways: `app`, `cloud: 'short name'`, and `choices: [on the Mac, in the cloud]` to rename the two buttons. `wifiOn: true` when no source says it works offline. `noPill: true` (also for `polish`) when the tool shows no recording pill. |
| `meetings` | Notes and a question: `ask`, `reply`, `foot`, `badge`. A bot in the call: `bot`, `joined`. No recorder: `app`, `none`, `foot`. |
| `languages` | `said: [[lang, name, spoken, written]]` with examples from the maker, or `count` and `unit`. |
| `apps` | A name read from the screen: `name`, `mail`, `say`, `hello`. Text that stays in its own app: `app`, `stays`, `note` (`action: false` hides the Copy button). Notes that go to other tools: `app`, `lines`, `note`, `sendsTitle`, `sends`. |
| `editing` | `before`, `after`, `command`, and `app` when it works in one app only. |
| `devices` | `devices: [[name, 'lap' \| 'phone' \| 'pad' \| 'watch' \| 'visor']]`. |
| `models` | `count`, `unit`, `models: []`, `note`. |
| `say` | A command it runs: `say`, `app`, `items: []`, `add`, `when`, `note`. |
| `rescue` | Its history: `app`, `items: [[text, when]]`, `note`. |
| `dictionary` | It learns and shows a notice: `toast`. It learns, but we know of no notice: `caption` (our own words). You type the words in: `app`, `list: []`, `note`. |
| `setup` | Already on the Mac: `key`, `text`. A list: `app`, `steps: [3 items]`. A command line: `terminal: []`. |
| `long` | It stops: `stop` (seconds as two digits), `stopped`, `lost`. |

Optional sections: `test` (our cleanup test: `keys`, `heading`, `copy`, `method`), `scores` (an outside test), `moving` (import steps).

## Pages about Android

Set `platform: 'android'` in the app's file. The page then takes our side from `ours-android.js` (rounds: `polish`, `privacy`, `price`, `editing`, `devices`, `dictionary`, `rescue`, `setup`), shows phones in place of Mac windows, and offers the Google Play button. The rival's `visual` works as in the table above.
