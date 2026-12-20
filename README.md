# gw-yomi

The reading core shared by glyphwire's `gw-read` and the wns-reader
Android app: everything a manga or novel reader needs that doesn't
depend on how it draws.

It reads Japanese, German, French and Spanish. Japanese is what every
API does when it isn't told a language, so callers written before the
others came keep working unchanged.

| Module | What |
|---|---|
| `archive` | Opening a book (`.cbz`/`.zip` in process, `.cbr`/`.cb7` via an external extractor, or a folder of images) and finding its mokuro sidecar |
| `epub` | Reading an EPUB: the OPF package (metadata, manifest, spine, cover), the table of contents from the nav document or NCX, any file by its zip path, and a chapter's plain text by paragraph |
| `xml` | The small XML tokenizer `epub` reads with |
| `sentences` | Splitting a chapter's paragraphs into sentences, the ebook stand-in for a speech bubble: Japanese's bracket-aware rules, and for the others full stops that skip abbreviations, initials and German ordinals (`splitIn`) |
| `pages` | Which archive entries are pages, in natural order |
| `mokuro` | Parsing mokuro OCR, reading order, hit testing, joining a bubble's lines, vertical layout |
| `lang` | The four languages: ISO codes and tags, word characters and boundaries, and detecting which one a text is in |
| `kana` | Yomitan's text normalizations and variants |
| `latin` | The German/French/Spanish counterpart: case folding, apostrophes and soft hyphens, French elision, Spanish accents, and where a phrase of whole words can end |
| `dict` | Yomitan dictionaries indexed into SQLite, with Yomitan-style deinflection, ranking, frequency and grouping. `lookupIn` takes a language: German, French and Spanish scan whole words, follow the Wiktionary dictionaries' form rows (Häuser → Haus) and a small rule table (`latin_rules`), German finds a separated prefix at the end of the clause (fängt ... an → anfangen), and a German compound the dictionary lacks is split into its parts, the head first (Haustürschlüssel → Schlüssel, Haustür), and a German word with neither gets the words sharing its stem as guesses (beeideter → beeidigen) |
| `sqlite` | The thin wrapper over SQLite `dict` uses |
| `crop` | An Anki card's image: crop box maths and decode, crop, downscale, JPEG |
| `anki` | An Anki note: fields rendered as HTML (furigana alignment, cloze split, senses, a Wiktionary entry's grammar line), the audio URL or a Wiktionary/Lingua Libre audio lookup, and the AnkiConnect `addNote` request |
| `ai` | Asking an AI about a manga bubble or a novel's sentence (`Medium`): the prompt, each provider's request body and headers (`requestHeaders`), and reading the answer back |
| `ai_cache` | Answers cached in SQLite, keyed by provider, model and the exact prompt |
| `learn` | The learner model: an append-only, one-file-per-device event log (lookups, marks, quiz answers, cards, chat explanations), the model folded from it, a JLPT- or CEFR-style frequency baseline, and a bubble scan into dictionary forms |
| `quiz` | Study mode's guess-first question: the multiple-choice prompt, parsing and shuffling the answer, and the `learn` event for a pick |
| `define` | An AI definition (reading, meaning, dictionary form) for a card's selection the dictionary doesn't have, in the context of its sentence |
| `chat` | Follow-up questions about a translation: the stateless multi-turn prompt, the reply with its categorized vocab/grammar points, the `explain` events they log, and the cached transcript |

There is no networking in gw-yomi: `ai` and `anki` build requests and read
replies, and the app sends them (gw-read with `std.http`, wns-reader with
OkHttp and AnkiDroid's API).

These modules came out of glyphwire's `read/` directory, along with their
tests. The cell-width helpers that only gw-read's terminal UI uses
(`mokuro.wrap`, `displayWidth`, `columnToByte`, `spanCells`) and the two
network jobs (`ai.Job`, `anki.Job`) stayed there.

Changes from gw-read's copies:

- `SQLITE_TRANSIENT` is bound through a C shim (`src/sqlite_shim.c`):
  Zig refuses the misaligned function pointer on aarch64.
- The Anthropic default model is `claude-opus-5-5`, and refusal fallbacks
  are sent for every model that takes them (Opus 5, Opus 5.5, Sonnet 5.5,
  Fable 5.x).
- `ai.requestHeaders` decides each provider's headers in one place.

## Other languages

German, French and Spanish are read with the Wiktionary dictionaries
from [wiktionary-to-yomitan](https://yomidevs.github.io/wiktionary-to-yomitan/download/)
(`wty-de-en.zip` and so on), which list nearly every inflected form as
a row pointing at its lemma. `dict` follows those rows, keeps the
dictionary's grammar line for the headword (`Entry.headline`), and reads
its sense lists and badges. The index schema is 6; a schema 5 index (a
Japanese one) is migrated in place rather than rebuilt.

The AI prompts (`ai`, `quiz`, `chat`, `define`) take the book's language
and name it, with that language's grammar categories and a CEFR level;
Japanese's prompts are unchanged word for word, so cached answers still
match.

There's no frequency list for these languages yet, so between equally
good matches the order is the dictionary's: a sentence-initial "Casas"
can show the surname before the plural of "casa".

## Using it

```zig
// build.zig.zon
.gw_yomi = .{ .path = "../gw-yomi" },

// build.zig
const yomi = b.dependency("gw_yomi", .{ .target = target, .optimize = optimize });
mod.addImport("gw_yomi", yomi.module("gw_yomi"));
```

SQLite (the amalgamation) and stb_image are compiled into the module, so
the final artifact needs a libc. For Android, pass an Android `target`
and set the NDK libc file on your own compile step; gw-yomi adds the API
level defines NDK r30's headers require. See wns-reader's
`native/build.zig` for a working setup.

## Tests

```sh
zig build test
```

Uses [testz](https://github.com/srjilarious/testz), fetched lazily, so
packages that depend on gw-yomi never fetch it.

## License

GPL-3.0-or-later. See `LICENSE`.
