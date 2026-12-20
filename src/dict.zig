// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! A Yomitan-format dictionary (e.g. Jitendex, https://jitendex.org) for
//! word lookup out of the mokuro OCR dialog -- "yomitan-style lookup",
//! the item `docs/roadmap.md` has carried since the OCR overlay landed.
//!
//! A Yomitan dictionary ships as a zip of JSON: `index.json` (title,
//! format, revision) and one or more `term_bank_N.json` files, each an
//! array of rows `[term, reading, definitionTags, rules, score, glossary,
//! sequence, termTags]`. `glossary` entries are either plain strings or
//! Yomitan's "structured content" objects (a tree of tagged nodes used
//! for formatting); this module flattens either shape to plain text
//! rather than rendering it, which loses styling but keeps every
//! dictionary readable in the box-drawing panels `ui.zig` already draws.
//!
//! `loadFromDir` reads an already-*unzipped* dictionary directory, not
//! the zip itself -- `read.conf.lua`'s `dictionary` key names the
//! directory a Jitendex download was extracted to once, by hand.
//! Decompressing a several-hundred-MB dictionary on every book opened
//! would be real time to pay more than once.
//!
//! **Term data lives in a SQLite file next to the term banks, not in
//! memory.** The first time a dictionary directory is opened, every
//! `term_bank_*.json` is parsed once and its rows inserted into
//! `<dictionary>/index.sqlite3`, indexed by `term` and `reading`; every load after that
//! just opens the existing file and queries it. This replaced an
//! in-memory `StringHashMap` of every entry (see git history for that
//! version): the JSON parse itself was slow enough on a real Jitendex
//! download to be noticeable every single time gw-read opened a book,
//! since nothing about the parse was ever kept between runs -- an
//! on-disk index means that cost is paid once, not once per session.
//! SQLite is the public-domain amalgamation, fetched by `build.zig.zon`
//! and wrapped minimally in `sqlite.zig`; a heavier embedded database was
//! briefly considered and set aside as far more machinery than "look up
//! a term by exact string" needs -- see `docs/decisions.md`.
//!
//! Lookup does not tokenize the page's text up front. Japanese has no
//! spaces, so -- the same trick Yomitan itself uses -- a click just picks
//! a starting byte offset, and `lookup` tries every prefix from there (up
//! to `max_scan_codepoints`), in every spelling `kana.zig` normalizes it
//! to, deinflected through a small rule table. Every candidate is one
//! indexed `SELECT ... WHERE term = ? OR reading = ?`, cached per call.
//! Like Yomitan, it collects every hit at every length and ranks them
//! afterward (longest source first) rather than stopping at the longest
//! length that matched anything -- see `lookup` and `rankBefore`.
//!
//! **Parsing keeps the JSON tree off the entries it extracts.**
//! `std.json.Value` is a generic tree -- a hashmap per object, an
//! `ArrayList` per array, a tagged union per scalar -- and for a
//! multi-hundred-MB term bank that tree can outweigh the source JSON
//! several times over. `insertTermBank` parses each file into its own
//! short-lived scratch arena and frees it before the next file, so peak
//! memory while building the index is bounded by one term bank file's
//! tree, not by every file's tree held at once (an earlier version that
//! kept the whole tree alive in a long-lived arena reliably ran a real
//! machine out of memory before the book it was opened for ever got to
//! render a page).
//!
//! **Building the index is one file at a time, not one call.** A real
//! Jitendex download is tens of thousands of rows across dozens of term
//! banks -- long enough that `ui.zig` doesn't want to block the reader
//! on it. `Builder` (via `openOrBeginBuild`) exposes the same work
//! `loadFromDir` does as `step`-once-per-file plus `finish`, so the run
//! loop can call `step` once a tick and show a "file N of M" panel in
//! the meantime; `loadFromDir` itself just drives a `Builder` to
//! completion in a loop for callers that don't care about progress.
//!
//! Everything here except `loadFromDir`/`Builder` and the `sqlite` calls
//! they make is pure -- JSON and text in, plain Zig values out -- so
//! the gw-yomi tests can pin the parse and the lookup against an
//! in-memory (`:memory:`) database without a dictionary directory on
//! disk.
//!
//! **Deinflection is Yomitan's condition model.** `lookup` follows every
//! chain from each candidate substring (0 = a direct dictionary-form hit,
//! 1 = one rule, 2 = two rules chained, ...); when one entry is reachable
//! several ways the shortest chain is the one kept, and between entries
//! fewer rules ranks higher -- the "simplest explanation wins" preference.
//! Every rule names the grammatical conditions it takes in and gives out
//! (`Condition`, `DeinflectRule`), and those are checked at *every* step:
//! a rule only applies to a form whose conditions match its
//! `conditions_in`, and a dictionary row only ends a chain when its own
//! class matches the form's. A form partway through unwinding -- 食べて,
//! stripped off 食べている -- is in an intermediate condition (`te`) that
//! no row carries, so the chain has to keep going. The search is a
//! breadth-first walk over (form, conditions) pairs with no depth cap;
//! see `Search.collect`.
//!
//! The rule table covers plain negative/past/te-form/negative-past for
//! godan and ichidan verbs and i-adjectives; causative; passive/potential;
//! polite non-past/past/negative (-masu/-mashita/-masen); progressive
//! (-teiru/-teru/-deiru/-deru, chaining down onto the existing te-form
//! rules); volitional and polite volitional (-mashou); desiderative
//! (-tai); conditional (-tara) and provisional (-eba); imperative; and the
//! three irregular classes the index tags but no regular rule can reach --
//! **vs** (する and the kanji+する headwords), **vk** (来る, in both
//! spellings) and **vz** (ずる verbs) -- plus 行く, whose te-form and past
//! are irregular. Beyond those: the copula and na-adjectives, adjective
//! derivations, te-form compounds, the classical, colloquial and Kansai
//! negatives, godan potential, and the slang -え sound changes
//! (言わねえ, すげえ) -- see the blocks in `deinflect_rules`.
//!
//! Why the irregular classes matter out of proportion to their share of
//! the dictionary: every rule that produces only `v1`/`v5`/`adj-i` leaves
//! those rows unreachable *at any depth*, so before they were added a
//! click on した landed on 下 "below" and しない on 市内 "in the city" --
//! confident wrong answers rather than misses. する and 来る are also
//! about the most frequent verbs in the language.
//!
//! **Still not done:** keigo, which needs a *prefix* stripped (お〜になる)
//! and so is out of reach of a suffix-only engine, and the Yomitan forms
//! this table has no rows for yet (short causative -さす, -なさい, the
//! -ゃ contractions, -まい, -たり, ...). Their conditions are already
//! declared in `Condition`. The phased plan this came out of is in
//! tech-notes: `plans/glyphwire/2026-09-26-gw-read-yomitan-parity.md`.
//!
//! **Frequency data, when there is any, is what makes the ranking
//! usable.** Without it `rankBefore` puts fewer deinflection rules ahead of
//! more, so a depth-0 homograph noun outranks a depth-1 verb whenever both
//! exist: した showed 下 "below" first with する fourth, and しよう buried
//! する thirteenth under 私用/使用/仕様/至要. Reachable, and useless.
//!
//! So `term_meta_bank_*.json` -- Yomitan's frequency banks -- are indexed
//! into a `term_meta` table and `lookup` ranks on frequency *above*
//! deinflection depth. The data comes from a **separate dictionary
//! directory** (gw-read's `frequency_dictionary`), because the two really are
//! separate downloads: a term dictionary like Jitendex ships no frequency
//! data at all, and the lists that do (JPDB, Innocent Corpus, BCCWJ) ship
//! no definitions. Mechanically a frequency list is just another dictionary
//! directory whose banks happen to be meta banks, so `Builder` indexes
//! either kind -- it dispatches per file name -- and `ui.zig` holds two
//! `Dict`s. With no frequency dictionary configured nothing has a
//! frequency, the axis is inert, and the order is what it always was.
//!
//! A frequency number carries no direction of its own: a ranked list counts
//! up from 1 and a corpus tally counts occurrences, and the file format does
//! not say which it is. `FrequencyOrder` is the reader's answer, the
//! same per-dictionary setting Yomitan makes it, because guessing wrong
//! silently inverts every result.
//!
//! **Hits are also grouped into entries** (`Match.groups`), so that ranking
//! has somewhere to show itself: the panel lists one row per *word* with the
//! focused one expanded, rather than one row per dictionary row behind
//! `]`/`[`. The grouping key is the term bank's `sequence` -- Yomitan's
//! "merge" output mode -- which is the only field that says "these are one
//! word"; see `Group` for why term+reading is the wrong key and for the
//! measurement that says merging by sequence loses nothing.
//!
//! **Tags come from two places**, and a real dictionary needs both. A term
//! bank row's own `definitionTags`/`termTags` name entries in
//! `tag_bank_*.json` (category, notes, sort order) and land on the
//! headword (`Entry.tags`). Jitendex uses those for only eight form labels
//! (★, old kanji form, rarely used form, ...) and leaves `termTags` empty
//! on every row; its part of speech, `uk`, archaic, field and dialect
//! tags are `data.class = "tag"` spans *inside* the structured glossary,
//! mostly on a sense group rather than one sense. `parseGlossary` picks
//! those up as it goes and gives each to the first sense after it
//! (`Entry.sense_tags`), which is where the lookup panel draws them.
//!
//! Still on the list: pitch accent (`term_meta_bank`'s other row type, which
//! is read past rather than read) and several term dictionaries at once --
//! see `tech-notes/plans/glyphwire/2026-09-26-gw-read-yomitan-parity.md`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const kana = @import("kana.zig");
const lang = @import("lang.zig");
const latin = @import("latin.zig");
const latin_rules = @import("latin_rules.zig");
const fold_mod = @import("fold.zig");
const fuzzy = @import("fuzzy.zig");
pub const Language = lang.Language;

/// One tag on a headword or a sense, as a badge: `label` is what to show,
/// `category` what kind of tag it is. A headword tag's category is its
/// `tag_bank` category (`popular`, `archaism`, ...), empty when the bank
/// doesn't list it; a structured-content sense tag's is the span's
/// `data.content` (`part-of-speech-info`, `misc-info`, `field-info`,
/// `dialect-info`, ...). `notes` is the bank's long description, and is
/// only ever set on a headword tag.
/// Which way a frequency dictionary's numbers run. The number in a
/// `term_meta_bank` row carries no direction of its own, so this is the
/// reader's setting (gw-read's `frequency_order`), per frequency list.
pub const FrequencyOrder = enum {
    /// Lower is more common (JPDB, Innocent Corpus, BCCWJ rank files).
    rank,
    /// Higher is more common (a raw corpus occurrence count).
    count,

    /// Whether `a` names a more common word than `b` under this order.
    pub fn moreCommon(self: FrequencyOrder, a: i64, b: i64) bool {
        return switch (self) {
            .rank => a < b,
            .count => a > b,
        };
    }

    /// The spellings gw-read's config accepts: "rank" and "count".
    pub fn parse(text: []const u8) ?FrequencyOrder {
        return std.meta.stringToEnum(FrequencyOrder, text);
    }
};

pub const Tag = struct {
    label: []const u8,
    category: []const u8 = "",
    notes: []const u8 = "",

    pub fn deinit(self: Tag, alloc: std.mem.Allocator) void {
        alloc.free(self.label);
        alloc.free(self.category);
        alloc.free(self.notes);
    }

    fn dupe(self: Tag, alloc: std.mem.Allocator) !Tag {
        const label = try alloc.dupe(u8, self.label);
        errdefer alloc.free(label);
        const category = try alloc.dupe(u8, self.category);
        errdefer alloc.free(category);
        return .{ .label = label, .category = category, .notes = try alloc.dupe(u8, self.notes) };
    }
};

fn freeTags(alloc: std.mem.Allocator, tags: []const Tag) void {
    for (tags) |t| t.deinit(alloc);
    alloc.free(tags);
}

/// One dictionary row, always fully owned by whatever allocator produced
/// it (`lookup`'s caller-supplied `alloc`, or a test's) -- unlike the
/// in-memory version this replaced, nothing here points into a
/// long-lived arena, since there is no long-lived in-memory copy of the
/// dictionary any more. `rules` is Yomitan's space-separated deinflection
/// tags (`v1`, `v5`, `vk`, `vs`, `adj-i`, ...) -- empty for anything that
/// doesn't conjugate. `glossary` is one flattened string per sense.
pub const Entry = struct {
    /// The row's id in `entries` -- identifies one entry across the
    /// several routes a lookup can reach it by.
    id: i64 = 0,
    term: []const u8 = "",
    reading: []const u8 = "",
    rules: []const u8 = "",
    glossary: []const []const u8 = &.{},
    /// Parallel to `glossary`: the tags drawn at the start of each sense.
    /// A sense group's tags go on its first sense only, the same place
    /// Yomitan draws them, so most senses have none.
    sense_tags: []const []const Tag = &.{},
    /// The row's `definitionTags` and `termTags`, resolved against the
    /// `tags` table and in its sort order -- see the module doc comment.
    tags: []const Tag = &.{},
    sequence: i64 = 0,
    /// The dictionary's own ranking score for the row (field 4 of a term
    /// bank row); higher ranks first between otherwise equal hits.
    score: i64 = 0,
    /// The grammar line a Wiktionary dictionary gives the headword
    /// ("Haus n (strong, genitive Hauses, plural Häuser)"), else empty.
    headline: []const u8 = "",
    /// What this row is an inflected form of, when it is one (see
    /// `parseRedirect`). `lookup` follows these to the lemma rather than
    /// showing the row, so an `Entry` a lookup returns has none.
    redirects: []const Redirect = &.{},

    pub fn deinit(self: Entry, alloc: std.mem.Allocator) void {
        alloc.free(self.term);
        alloc.free(self.reading);
        alloc.free(self.rules);
        alloc.free(self.headline);
        for (self.redirects) |rd| {
            alloc.free(rd.lemma);
            alloc.free(rd.reason);
            alloc.free(rd.extra);
        }
        alloc.free(self.redirects);
        for (self.glossary) |g| alloc.free(g);
        alloc.free(self.glossary);
        for (self.sense_tags) |st| freeTags(alloc, st);
        alloc.free(self.sense_tags);
        freeTags(alloc, self.tags);
    }
};

/// Frees every entry in `entries` and the slice itself -- the whole
/// result of one `queryTerm`, not a sub-slice of one (freeing part of a
/// slice that wasn't its own allocation is undefined behavior).
pub fn freeEntries(alloc: std.mem.Allocator, entries: []const Entry) void {
    for (entries) |e| e.deinit(alloc);
    alloc.free(entries);
}

/// An open dictionary: a SQLite connection onto `<dir>/index.sqlite3`
/// (built on first open -- see `loadFromDir`) plus the one prepared
/// statement `lookup` reuses for every candidate substring.
pub const Dict = struct {
    /// Owns `fold_index`.
    alloc: std.mem.Allocator,
    db: sqlite.Db,
    lookup_stmt: sqlite.Stmt,
    /// One `entries` row by id, for `search`.
    entry_stmt: sqlite.Stmt,
    /// The entry ids filed under one folded spelling, for `search`.
    fold_stmt: sqlite.Stmt,
    /// Every distinct folded spelling, loaded on the first `search` and
    /// kept: see `fuzzy.zig`.
    fold_index: ?fuzzy.Index = null,
    /// Queries `term_meta` -- the frequency table. Always prepared, since
    /// the table always exists as of schema 4; it simply finds nothing in a
    /// dictionary that shipped no `term_meta_bank_*.json`.
    freq_stmt: sqlite.Stmt,
    /// Looks one headword tag name up in `tags` (`tag_sql`).
    tag_stmt: sqlite.Stmt,
    /// Backs `title` only -- everything else this module hands out is
    /// owned by whichever allocator the caller passed in.
    title_arena: std.heap.ArenaAllocator,
    /// `index.json`'s title, when the dictionary had one. Empty otherwise.
    title: []const u8 = "",

    pub fn deinit(self: *Dict) void {
        if (self.fold_index) |fi| fi.deinit(self.alloc);
        self.entry_stmt.finalize();
        self.fold_stmt.finalize();
        self.lookup_stmt.finalize();
        self.freq_stmt.finalize();
        self.tag_stmt.finalize();
        self.db.close();
        self.title_arena.deinit();
    }
};

/// One headword's frequency, as a frequency dictionary gave it.
///
/// `value` is the raw number and carries no direction of its own: whether
/// smaller means "more common" is the frequency list's convention, not a
/// property of the number, which is why `lookup` takes a
/// `FrequencyOrder` rather than normalising here. `display` is the
/// list's own rendering of it when it supplied one (Yomitan's
/// `displayValue`) and empty otherwise.
pub const Frequency = struct {
    value: i64,
    display: []const u8 = "",
};

/// The frequency `freq` records for the headword `term`/`reading`, or null
/// when it has none.
///
/// Preference order among the rows that match, which is what makes a
/// frequency list usable against a dictionary that spells things
/// differently:
///
/// 1. A row filed under `term` beats one filed under `reading` -- Jitendex
///    files 面白い under the kanji, and a frequency list that has both
///    should be read as agreeing with the headword, not the reading.
/// 2. A row naming a *reading* beats one that names none, but only when it
///    names **this** reading; a row for another reading of the same kanji
///    (今日/きょう vs 今日/こんにち) is not about this headword at all and
///    is skipped.
/// 3. Between rows that are otherwise equal, the more common one wins under
///    `order`. Lists do sometimes carry several numbers for one word.
///
/// **Known cost of the reading fallback.** A rare kanji spelling that the
/// frequency list has never heard of picks up its *reading's* number, so
/// 為る -- the archaic spelling of する -- ranks as commonly as する and the
/// two appear back to back. Not a wrong answer (it is the same word twice),
/// and the fallback is what lets a kana-keyed list meet a kanji-keyed
/// dictionary at all, which matters more. Yomitan avoids it from the other
/// direction: it looks frequencies up by term only, and reaches the kana
/// spelling by *grouping* headwords that share a reading into one entry
/// first. Grouping would subsume this and is the remaining Yomitan gap; see
/// the module doc comment.
pub fn frequencyFor(
    freq: *Dict,
    order: FrequencyOrder,
    term: []const u8,
    reading: []const u8,
) ?Frequency {
    freq.freq_stmt.reset();
    freq.freq_stmt.bindText(1, term) catch return null;
    freq.freq_stmt.bindText(2, reading) catch return null;

    var best: ?Frequency = null;
    var best_rank: u8 = 0;
    while (freq.freq_stmt.step() catch false) {
        const row_term = freq.freq_stmt.columnText(0);
        const row_reading = freq.freq_stmt.columnText(1);

        // A row for some *other* reading of this term says nothing here.
        if (row_reading.len != 0 and !std.mem.eql(u8, row_reading, reading)) continue;

        const on_term = std.mem.eql(u8, row_term, term);
        const has_reading = row_reading.len != 0;
        // 3 = filed under the term and naming this reading, 0 = filed under
        // the reading with no reading of its own.
        const rank: u8 = (if (on_term) @as(u8, 2) else 0) + (if (has_reading) @as(u8, 1) else 0);

        const value = freq.freq_stmt.columnInt64(2);
        const display = freq.freq_stmt.columnText(3);
        const better = if (best) |b|
            rank > best_rank or (rank == best_rank and order.moreCommon(value, b.value))
        else
            true;
        if (!better) continue;
        best_rank = rank;
        // `columnText` points into SQLite's own row buffer, which the next
        // `step` invalidates -- so the winner's display text has to be
        // copied out. It is bounded by the column and never long (a
        // `displayValue` like "12㋕"), so a fixed buffer beats threading an
        // allocator through every caller of this.
        best = .{ .value = value, .display = displayCopy(display) };
    }
    return best;
}

/// Scratch for the one `display` string `frequencyFor` returns. Overwritten
/// by the next call, which is safe because `lookup` consumes each result
/// before asking for the next one.
var display_buf: [64]u8 = undefined;

fn displayCopy(text: []const u8) []const u8 {
    const n = @min(text.len, display_buf.len);
    @memcpy(display_buf[0..n], text[0..n]);
    return display_buf[0..n];
}

/// True when `dict` actually carries frequency data -- `ui.zig` uses it to
/// warn that a configured `frequency_dictionary` indexed to nothing, the
/// same way `isEmpty` reports a term dictionary that did.
pub fn hasFrequency(dict: *Dict) bool {
    var stmt = dict.db.prepare("SELECT 1 FROM term_meta LIMIT 1") catch return false;
    defer stmt.finalize();
    return stmt.step() catch false;
}

/// A grammatical condition a form can be in -- Yomitan's
/// `LanguageTransformer` conditions for Japanese, the full set, under ASCII
/// names (`-ます` is `masu`, `-て` is `te`, and so on). Each value is one
/// bit; Yomitan's umbrella classes (`v`, `v1`, `v5`, `v5s`) are not members
/// but unions of these, built in `cond` the way Yomitan builds them from
/// its `subConditions`.
///
/// Two kinds, and the difference is what makes the search work:
///
/// - **Dictionary forms** (`v1*`, `v5*`, `vk`, `vs`, `vz`, `adj_i`): a
///   dictionary row's `rules` tags map onto these (`conditionsForRules`),
///   so a form carrying one can be accepted as a final match.
/// - **Intermediate forms** (`masu`, `te`, `ta`, ...): what a form is
///   *partway* through unwinding -- 食べている stripped to 食べて is "a
///   -て form". No row carries one, so a form in only these conditions is
///   never itself an answer and the search has to keep going. This is what
///   the old `rules_out = &.{}` convention stood in for.
///
/// Some are unused by `deinflect_rules` today (`v5ss`/`v5sp`, `nasai`,
/// `ya`): the short causative, -なさい and the -ゃ contractions are Yomitan
/// forms this table has no rows for yet. They are declared anyway so that
/// adding those rows is a table edit, not a type change.
pub const Condition = enum {
    /// Ichidan verb, dictionary form.
    v1d,
    /// Ichidan verb, progressive or perfect form (the いる of 〜ている).
    v1p,
    /// Godan verb, dictionary form.
    v5d,
    /// Godan short causative ending in さす (cannot take the passive).
    v5ss,
    /// Godan short causative not ending in さす (can take the passive).
    v5sp,
    vk,
    vs,
    vz,
    adj_i,
    /// Polite -ます.
    masu,
    /// Polite negative -ません.
    masen,
    /// -て, the base of the progressive, the te-form compounds and more.
    te,
    /// -ば, the provisional.
    ba,
    /// -く, an i-adjective's adverbial form.
    ku,
    /// -た, the past.
    ta,
    /// -ん, the colloquial negative.
    n,
    /// -なさい, the polite imperative.
    nasai,
    /// -ゃ, the conditional contraction (〜なきゃ).
    ya,

    // The spaced languages' dictionary forms, from the Wiktionary
    // dictionaries' `rules` column (`conditionsForRulesIn`): verb, noun,
    // adjective, adverb. Shared by German, French and Spanish, whose
    // rules never meet each other's.
    pos_v,
    pos_n,
    pos_adj,
    pos_adv,
};

/// A set of `Condition`s -- what a form *could* be. A rule applies to a
/// form when the two sets share a condition (`conditionsMatch`).
pub const Conditions = std.EnumSet(Condition);

/// The named condition sets `deinflect_rules` is written in. `none` is the
/// empty set, which means a different thing on each side of a rule -- see
/// `DeinflectRule`.
pub const cond = struct {
    pub const none: Conditions = .empty;

    pub const v1d: Conditions = .initOne(.v1d);
    pub const v1p: Conditions = .initOne(.v1p);
    pub const v5d: Conditions = .initOne(.v5d);
    pub const v5ss: Conditions = .initOne(.v5ss);
    pub const v5sp: Conditions = .initOne(.v5sp);
    pub const vk: Conditions = .initOne(.vk);
    pub const vs: Conditions = .initOne(.vs);
    pub const vz: Conditions = .initOne(.vz);
    pub const adj_i: Conditions = .initOne(.adj_i);
    pub const masu: Conditions = .initOne(.masu);
    pub const masen: Conditions = .initOne(.masen);
    pub const te: Conditions = .initOne(.te);
    pub const ba: Conditions = .initOne(.ba);
    pub const ku: Conditions = .initOne(.ku);
    pub const ta: Conditions = .initOne(.ta);
    pub const n: Conditions = .initOne(.n);
    pub const nasai: Conditions = .initOne(.nasai);
    pub const ya: Conditions = .initOne(.ya);
    pub const pos_v: Conditions = .initOne(.pos_v);
    pub const pos_n: Conditions = .initOne(.pos_n);
    pub const pos_adj: Conditions = .initOne(.pos_adj);
    pub const pos_adv: Conditions = .initOne(.pos_adv);

    // Yomitan's umbrella classes: each is the union of its subconditions.
    pub const v1: Conditions = .initMany(&.{ .v1d, .v1p });
    pub const v5s: Conditions = .initMany(&.{ .v5ss, .v5sp });
    pub const v5: Conditions = .initMany(&.{ .v5d, .v5ss, .v5sp });
    pub const v: Conditions = v1.unionWith(v5).unionWith(vk).unionWith(vs).unionWith(vz);
};

/// Yomitan's `conditionsMatch`: may a rule whose `conditions_in` is `next`
/// apply to a form currently in `current`? Yes when the two share a
/// condition -- or when `current` is empty, which is the text as written
/// (nothing is known about it yet) or the output of a rule that
/// deliberately says nothing (the copula rows).
///
/// The empty case cuts both ways, and that is intended: a rule with an
/// *empty* `conditions_in` only ever matches an empty `current`, so it
/// applies to the text as written and nowhere deeper in a chain. That is
/// how the imperative, volitional and similar rows say "this ending is
/// always the outermost one".
pub fn conditionsMatch(current: Conditions, next: Conditions) bool {
    if (current.count() == 0) return true;
    return current.intersectWith(next).count() != 0;
}

/// The conditions a dictionary row's space-separated `rules` tags put it
/// in. Only Yomitan's dictionary-form classes count. Any other tag, and an
/// empty `rules` column (every noun and na-adjective), maps to nothing, so
/// such a row is a final match only for a form whose conditions are empty:
/// the text as written, or a copula row's output.
pub fn conditionsForRulesIn(language: Language, rules: []const u8) Conditions {
    if (language == .ja) return conditionsForRules(rules);
    var out: Conditions = .empty;
    var it = std.mem.tokenizeScalar(u8, rules, ' ');
    while (it.next()) |tag| {
        if (std.mem.eql(u8, tag, "v")) {
            out.insert(.pos_v);
        } else if (std.mem.eql(u8, tag, "n") or std.mem.eql(u8, tag, "ns") or std.mem.eql(u8, tag, "np")) {
            out.insert(.pos_n);
        } else if (std.mem.eql(u8, tag, "adj")) {
            out.insert(.pos_adj);
        } else if (std.mem.eql(u8, tag, "adv")) {
            out.insert(.pos_adv);
        }
    }
    return out;
}

/// The Japanese `conditionsForRulesIn`, which is all a dictionary's
/// `rules` column meant before there were other languages.
pub fn conditionsForRules(rules: []const u8) Conditions {
    var out: Conditions = .empty;
    var it = std.mem.tokenizeScalar(u8, rules, ' ');
    while (it.next()) |tag| {
        if (std.mem.eql(u8, tag, "v1")) {
            out = out.unionWith(cond.v1);
        } else if (std.mem.eql(u8, tag, "v5")) {
            out = out.unionWith(cond.v5);
        } else if (std.mem.eql(u8, tag, "vk")) {
            out.insert(.vk);
        } else if (std.mem.eql(u8, tag, "vs")) {
            out.insert(.vs);
        } else if (std.mem.eql(u8, tag, "vz")) {
            out.insert(.vz);
        } else if (std.mem.eql(u8, tag, "adj-i")) {
            out.insert(.adj_i);
        }
    }
    return out;
}

/// One deinflection step: strip `kana_in` off the end of a form and append
/// `kana_out` to get a candidate one layer less conjugated -- Yomitan's
/// suffix rule, conditions and all.
///
/// The conditions are checked **at every step**, not just the last one,
/// which is the point of having them. A rule applies only when the form's
/// current conditions match its `conditions_in` (`conditionsMatch`), and
/// the form it produces is then in `conditions_out`. A dictionary row is
/// accepted as the answer when its own class (`conditionsForRules`) matches
/// that set the same way. So 食べさせなかった unwinds as:
///
///   食べさせなかった    as written: anything
///   -> 食べさせない     past, -た -> adj-i
///   -> 食べさせる       negative, adj-i -> v1
///   -> 食べる           causative, v1 -> v1; 食べる's row is v1: accepted
///
/// and a rule that cannot apply to what a form is -- the past rule to a -て
/// form, say -- is never tried at all.
///
/// - `conditions_in` is what the *inflected* form must be: the negative
///   ない attaches to something that conjugates as an i-adjective, so its
///   `conditions_in` is `adj_i`. **Empty means "only the text as
///   written"** -- see `conditionsMatch`.
/// - `conditions_out` is what the *stripped* form is: a dictionary class
///   (`v1`, `v5`, `adj_i`, ...) when the rule lands on a headword, an
///   intermediate condition (`te`, `ta`, `masu`, ...) when it lands
///   partway, which no row carries, so the search must apply another rule.
///   **Empty means "unknown"**, and accepts any row, including the empty
///   `rules` of a noun or na-adjective. The copula rows need that (綺麗だった
///   -> 綺麗 has no class to check), and it is the most permissive setting
///   in the table.
pub const DeinflectRule = struct {
    /// The suffix to strip and what replaces it. The names are from when
    /// every rule was a Japanese one; a German or French rule's are just
    /// letters.
    kana_in: []const u8,
    kana_out: []const u8,
    /// A prefix to strip as well, and what replaces it: German's ge-...-t
    /// participle strips both ends at once (gemacht -> machen), and its
    /// zu-infinitive only a prefix (anzufangen -> anfangen). Empty for
    /// every Japanese rule.
    prefix_in: []const u8 = "",
    prefix_out: []const u8 = "",
    conditions_in: Conditions,
    conditions_out: Conditions,
    /// Shown next to a deinflected match so it doesn't read as a typo of
    /// the dictionary form. Joined with other reasons along the same
    /// chain into `Hit.reason` -- see that field's doc comment for the
    /// join order.
    reason: []const u8,
};

/// Deliberately partial -- see the module doc comment. One triple
/// (negative, past, te-form) per godan sound group, three for ichidan,
/// three for i-adjectives; then the form families, each in its own block.
///
/// The conditions on each row follow Yomitan's `japanese-transforms.js` for
/// the same form wherever this table has one: ない is `adj_i` in because
/// the negative conjugates as an adjective, -て/-た/-ます/-ません/-ば are
/// intermediate conditions that the te-form, past, polite, polite negative
/// and provisional rows consume, and the outermost-only endings
/// (imperative, volitional, conditional, -そう, -ず/-ぬ) have an empty
/// `conditions_in`. Where this table chains instead of matching a whole
/// ending (-たら onto the past, 〜ちゃう onto the te-form) the row's
/// `conditions_out` is the intermediate condition the next row takes in.
///
/// The comments below call a row **terminal** when its `conditions_out` is
/// a dictionary class, so its output can be the answer, and
/// **non-terminal** when it is an intermediate condition, so another rule
/// must follow.
pub const deinflect_rules = [_]DeinflectRule{
    .{ .kana_in = "わない", .kana_out = "う", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "った", .kana_out = "う", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "って", .kana_out = "う", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "かない", .kana_out = "く", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "いた", .kana_out = "く", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "いて", .kana_out = "く", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "がない", .kana_out = "ぐ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "いだ", .kana_out = "ぐ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "いで", .kana_out = "ぐ", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "さない", .kana_out = "す", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "した", .kana_out = "す", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "して", .kana_out = "す", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "たない", .kana_out = "つ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "った", .kana_out = "つ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "って", .kana_out = "つ", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "なない", .kana_out = "ぬ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "んだ", .kana_out = "ぬ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "んで", .kana_out = "ぬ", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "ばない", .kana_out = "ぶ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "んだ", .kana_out = "ぶ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "んで", .kana_out = "ぶ", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    .{ .kana_in = "まない", .kana_out = "む", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "んだ", .kana_out = "む", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "んで", .kana_out = "む", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    // Godan verbs ending in -る (e.g. 分かる) -- distinct from ichidan
    // only by which dictionary entry it turns out to match, which is
    // exactly what `conditions_out` disambiguates at lookup time.
    .{ .kana_in = "らない", .kana_out = "る", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "negative" },
    .{ .kana_in = "った", .kana_out = "る", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "って", .kana_out = "る", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    // Ichidan (v1): -る drops cleanly, so one variant covers every verb.
    .{ .kana_in = "ない", .kana_out = "る", .conditions_in = cond.adj_i, .conditions_out = cond.v1, .reason = "negative" },
    .{ .kana_in = "た", .kana_out = "る", .conditions_in = cond.ta, .conditions_out = cond.v1, .reason = "past" },
    .{ .kana_in = "て", .kana_out = "る", .conditions_in = cond.te, .conditions_out = cond.v1, .reason = "te-form" },

    // i-adjectives.
    .{ .kana_in = "くない", .kana_out = "い", .conditions_in = cond.adj_i, .conditions_out = cond.adj_i, .reason = "negative" },
    .{ .kana_in = "かった", .kana_out = "い", .conditions_in = cond.ta, .conditions_out = cond.adj_i, .reason = "past" },
    .{ .kana_in = "くて", .kana_out = "い", .conditions_in = cond.te, .conditions_out = cond.adj_i, .reason = "te-form" },

    // Negative-past: collapses to the plain negative ("ない") one layer
    // in, and whichever plain negative rule above matches next finishes
    // the chain (godan/ichidan/adjective all end in exactly "ない"
    // regardless of what precedes it, so one row here covers every
    // conjugation class).
    //
    // **This row never actually decides anything, and the reason is worth
    // understanding.** "ない" is itself an i-adjective, so "なかった" is
    // just its adjective past -- and the "かった" -> "い" row directly
    // above produces exactly the same string, in the same `adj_i`
    // condition, for every input this one does (X なかった -> X な + い ->
    // X ない). Being earlier in the table it reaches that form first, and
    // `Search.collect`'s visited set then drops this row's identical
    // result, so a negative-past chain reports "negative, past" rather
    // than "negative, negative past". That decomposition is the more
    // honest one, which is why this is documented rather than fixed by
    // reordering. The row is kept because it states the intent.
    .{ .kana_in = "なかった", .kana_out = "ない", .conditions_in = cond.ta, .conditions_out = cond.adj_i, .reason = "negative past" },

    // Causative. Terminal, not non-terminal: stripping it always lands
    // directly on the plain dictionary form (食べさせる -> 食べる), the
    // same "conjunctive form directly corresponds to a headword" status
    // the polite/volitional rows below have -- it only *looks* like it
    // should chain further because a causative verb is so often also
    // negated or past-tensed on the surface (食べさせなかった), but that
    // outer layer is peeled by the *plain* negative/past/te-form rules
    // above first, landing on the bare causative form ("食べさせる") as
    // their own intermediate step, which this rule then finishes in the
    // next round of the search. Its `conditions_in` is `v1` because a
    // causative verb conjugates as ichidan, which is what lets the outer
    // negative (adj-i -> v1) hand 食べさせる to it at all. (An earlier
    // version of this table, before conditions, marked these
    // non-terminal on the reasoning "causative is never a headword" --
    // true, but irrelevant: what is checked is the STEM *after* stripping
    // the causative suffix, which is always the real headword. That
    // version could never actually resolve a causative chain; caught by
    // hand-tracing `食べさせない`/`食べさせた` against it.)
    .{ .kana_in = "させる", .kana_out = "る", .conditions_in = cond.v1, .conditions_out = cond.v1, .reason = "causative" },
    .{ .kana_in = "わせる", .kana_out = "う", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "かせる", .kana_out = "く", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "がせる", .kana_out = "ぐ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "たせる", .kana_out = "つ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "なせる", .kana_out = "ぬ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "ばせる", .kana_out = "ぶ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "ませる", .kana_out = "む", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },
    .{ .kana_in = "らせる", .kana_out = "る", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },

    // Passive/potential. Terminal, same reasoning as causative above.
    // "られる" is genuinely ambiguous between ichidan and godan-る (both
    // conjugate their passive/potential the same way), so that one row
    // accepts either tag rather than picking one.
    .{ .kana_in = "られる", .kana_out = "る", .conditions_in = cond.v1, .conditions_out = cond.v1.unionWith(cond.v5), .reason = "passive/potential" },
    .{ .kana_in = "われる", .kana_out = "う", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "かれる", .kana_out = "く", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "がれる", .kana_out = "ぐ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "される", .kana_out = "す", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "たれる", .kana_out = "つ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "なれる", .kana_out = "ぬ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "ばれる", .kana_out = "ぶ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },
    .{ .kana_in = "まれる", .kana_out = "む", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "passive/potential" },

    // Polite non-past ("-masu"). Terminal -- a plain conjunctive/i-stem
    // form directly corresponds to a real dictionary headword, the same
    // as the plain negative/past/te-form rows above.
    .{ .kana_in = "ます", .kana_out = "る", .conditions_in = cond.masu, .conditions_out = cond.v1, .reason = "polite" },
    .{ .kana_in = "います", .kana_out = "う", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "きます", .kana_out = "く", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "ぎます", .kana_out = "ぐ", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "します", .kana_out = "す", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "ちます", .kana_out = "つ", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "にます", .kana_out = "ぬ", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "びます", .kana_out = "ぶ", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "みます", .kana_out = "む", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },
    .{ .kana_in = "ります", .kana_out = "る", .conditions_in = cond.masu, .conditions_out = cond.v5, .reason = "polite" },

    // Polite past ("-mashita"). Same i-stem endings as -masu above, also
    // terminal.
    .{ .kana_in = "ました", .kana_out = "る", .conditions_in = cond.ta, .conditions_out = cond.v1, .reason = "polite past" },
    .{ .kana_in = "いました", .kana_out = "う", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "きました", .kana_out = "く", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "ぎました", .kana_out = "ぐ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "しました", .kana_out = "す", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "ちました", .kana_out = "つ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "にました", .kana_out = "ぬ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "びました", .kana_out = "ぶ", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "みました", .kana_out = "む", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },
    .{ .kana_in = "りました", .kana_out = "る", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "polite past" },

    // Polite negative ("-masen"). Same i-stem endings again, terminal.
    // "-masendeshita" (polite negative past) is not covered -- see the
    // module doc comment.
    .{ .kana_in = "ません", .kana_out = "る", .conditions_in = cond.masen, .conditions_out = cond.v1, .reason = "polite negative" },
    .{ .kana_in = "いません", .kana_out = "う", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "きません", .kana_out = "く", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "ぎません", .kana_out = "ぐ", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "しません", .kana_out = "す", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "ちません", .kana_out = "つ", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "にません", .kana_out = "ぬ", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "びません", .kana_out = "ぶ", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "みません", .kana_out = "む", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },
    .{ .kana_in = "りません", .kana_out = "る", .conditions_in = cond.masen, .conditions_out = cond.v5, .reason = "polite negative" },

    // Polite negative past ("-masendeshita"), non-terminal onto the polite
    // negative just above: 食べませんでした -> 食べません -> 食べる.
    //
    // **Must stay ahead of the copula rows.** "でした" -> "" reduces
    // 食べませんでした to 食べません too, at the same depth, and on a tie
    // `Search.offer` keeps whichever route was offered first -- which is
    // whichever rule comes first in this table. Below the copula block, the
    // chain reads "polite negative, polite copula past" instead of "polite
    // negative, polite negative past".
    .{ .kana_in = "ませんでした", .kana_out = "ません", .conditions_in = cond.ta, .conditions_out = cond.masen, .reason = "polite negative past" },

    // Progressive ("-teiru"/"-teru" and the "-deiru"/"-deru" variant after
    // a te-form that ends in で, e.g. 死んでいる). These strip back down
    // to the plain te-form, not to a headword directly -- the existing
    // te-form rules above take it the rest of the way (e.g. 食べている ->
    // 食べて -> 食べる, two chained steps), so this is non-terminal.
    .{ .kana_in = "ている", .kana_out = "て", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "progressive" },
    .{ .kana_in = "てる", .kana_out = "て", .conditions_in = cond.v1p, .conditions_out = cond.te, .reason = "progressive" },
    .{ .kana_in = "でいる", .kana_out = "で", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "progressive" },
    .{ .kana_in = "でる", .kana_out = "で", .conditions_in = cond.v1p, .conditions_out = cond.te, .reason = "progressive" },

    // Volitional ("-you"/"let's"). Terminal, like the plain
    // negative/past rows -- a real conjugated form of the headword
    // itself, not a further derivation.
    .{ .kana_in = "よう", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "volitional" },
    .{ .kana_in = "おう", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "こう", .kana_out = "く", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "ごう", .kana_out = "ぐ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "そう", .kana_out = "す", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "とう", .kana_out = "つ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "のう", .kana_out = "ぬ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "ぼう", .kana_out = "ぶ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "もう", .kana_out = "む", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },
    .{ .kana_in = "ろう", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "volitional" },

    // Desiderative ("-tai", "wants to"). Terminal, from the i-stem like
    // the polite rows above. "-tai" is itself an i-adjective, so its own
    // negative/past come for free through the i-adjective rows above:
    // 食べたくない -> 食べたい -> 食べる, two steps. The irregular verbs'
    // desiderative rows (したい, 来たい, ...) live in their own blocks at
    // the end of this table, not here.
    .{ .kana_in = "たい", .kana_out = "る", .conditions_in = cond.adj_i, .conditions_out = cond.v1, .reason = "desiderative" },
    .{ .kana_in = "いたい", .kana_out = "う", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "きたい", .kana_out = "く", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "ぎたい", .kana_out = "ぐ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "したい", .kana_out = "す", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "ちたい", .kana_out = "つ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "にたい", .kana_out = "ぬ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "びたい", .kana_out = "ぶ", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "みたい", .kana_out = "む", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },
    .{ .kana_in = "りたい", .kana_out = "る", .conditions_in = cond.adj_i, .conditions_out = cond.v5, .reason = "desiderative" },

    // Conditional ("-tara"). Two rows, not ten: "-tara" *is* the past
    // form plus ら, so it collapses onto the past and the past rules
    // above finish the job -- non-terminal for the same reason the
    // progressive rows are. 食べたら -> 食べた -> 食べる, 読んだら ->
    // 読んだ -> 読む, 高かったら -> 高かった -> 高い, したら -> した ->
    // する. Modelling it this way isn't a shortcut, it's the morphology.
    .{ .kana_in = "たら", .kana_out = "た", .conditions_in = cond.none, .conditions_out = cond.ta, .reason = "conditional" },
    .{ .kana_in = "だら", .kana_out = "だ", .conditions_in = cond.none, .conditions_out = cond.ta, .reason = "conditional" },

    // Provisional ("-eba"). Terminal. "れば" is ambiguous between
    // ichidan (食べれば) and godan -る (分かれば) exactly as "られる" is,
    // so it accepts either tag.
    //
    // There is deliberately no "なければ" row: "ければ" already strips
    // 食べなければ to 食べない, which the negative rows then reduce to
    // 食べる, and the chain reads "negative, provisional" -- which is
    // what 食べなければ is.
    .{ .kana_in = "えば", .kana_out = "う", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "けば", .kana_out = "く", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "げば", .kana_out = "ぐ", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "せば", .kana_out = "す", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "てば", .kana_out = "つ", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "ねば", .kana_out = "ぬ", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "べば", .kana_out = "ぶ", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "めば", .kana_out = "む", .conditions_in = cond.ba, .conditions_out = cond.v5, .reason = "provisional" },
    .{ .kana_in = "れば", .kana_out = "る", .conditions_in = cond.ba, .conditions_out = cond.v1.unionWith(cond.v5), .reason = "provisional" },
    .{ .kana_in = "ければ", .kana_out = "い", .conditions_in = cond.ba, .conditions_out = cond.adj_i, .reason = "provisional" },

    // Imperative. The only single-kana `kana_in` rules in the table, and
    // so the most aggressive: every word ending in え/け/せ/て/... now
    // generates a godan candidate. いえ (家) produces 言う "imperative"
    // alongside the real 家 entry, which hits at depth 0 and outranks it;
    // Yomitan offers the same candidate for the same reason. Accepted
    // deliberately -- the alternative, multi-kana rows only, leaves
    // 話せ, 待て and 頑張れ unresolvable, and that is most of what shouted
    // dialogue is made of.
    //
    // "て" -> "つ" sits beside the existing te-form "て" -> "る": both
    // fire on the same text and each finds only its own class.
    .{ .kana_in = "ろ", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "imperative" },
    .{ .kana_in = "よ", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "imperative" },
    .{ .kana_in = "え", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "け", .kana_out = "く", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "げ", .kana_out = "ぐ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "せ", .kana_out = "す", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "て", .kana_out = "つ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "ね", .kana_out = "ぬ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "べ", .kana_out = "ぶ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "め", .kana_out = "む", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },
    .{ .kana_in = "れ", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "imperative" },

    // Polite volitional ("-mashou"). One non-terminal row onto the polite
    // non-past, which the -masu rules above then take to the headword:
    // 食べましょう -> 食べます -> 食べる.
    .{ .kana_in = "ましょう", .kana_out = "ます", .conditions_in = cond.none, .conditions_out = cond.masu, .reason = "polite volitional" },

    // -- Irregular verbs -------------------------------------------------
    //
    // Three classes the index tags but the rules above can never reach,
    // because every rule above produces only v1/v5/adj-i: vs (する, 987
    // rows in a Jitendex build, 932 of them kanji+する headwords), vk
    // (来る, 184 rows) and vz (ずる, 124 rows). Each class gets its own
    // block holding *all* of its forms -- including the ones whose
    // regular counterparts live in the form-family blocks above -- so
    // that "how is する handled" is one place in the file rather than a
    // dozen.

    // する (vs). The stem is irregular, so these strip whole surface
    // endings back to する rather than swapping a final kana. Suffix
    // matching means the kanji+する headwords come along for free:
    // 察した -> 察する, 愛して -> 愛する.
    //
    // Not listed, because they already chain through the rows above:
    // している / してる (progressive -> して), しなかった (negative past
    // -> しない), したら (conditional -> した).
    .{ .kana_in = "した", .kana_out = "する", .conditions_in = cond.ta, .conditions_out = cond.vs, .reason = "past" },
    .{ .kana_in = "して", .kana_out = "する", .conditions_in = cond.te, .conditions_out = cond.vs, .reason = "te-form" },
    .{ .kana_in = "しない", .kana_out = "する", .conditions_in = cond.adj_i, .conditions_out = cond.vs, .reason = "negative" },
    .{ .kana_in = "します", .kana_out = "する", .conditions_in = cond.masu, .conditions_out = cond.vs, .reason = "polite" },
    .{ .kana_in = "しました", .kana_out = "する", .conditions_in = cond.ta, .conditions_out = cond.vs, .reason = "polite past" },
    .{ .kana_in = "しません", .kana_out = "する", .conditions_in = cond.masen, .conditions_out = cond.vs, .reason = "polite negative" },
    .{ .kana_in = "しよう", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "volitional" },
    .{ .kana_in = "したい", .kana_out = "する", .conditions_in = cond.adj_i, .conditions_out = cond.vs, .reason = "desiderative" },
    .{ .kana_in = "すれば", .kana_out = "する", .conditions_in = cond.ba, .conditions_out = cond.vs, .reason = "provisional" },
    .{ .kana_in = "しろ", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "imperative" },
    .{ .kana_in = "せよ", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "imperative" },
    .{ .kana_in = "される", .kana_out = "する", .conditions_in = cond.v1, .conditions_out = cond.vs, .reason = "passive/potential" },
    .{ .kana_in = "させる", .kana_out = "する", .conditions_in = cond.v1, .conditions_out = cond.vs, .reason = "causative" },

    // 来る (vk), written with the kanji. The irregularity is in the stem
    // vowel, which the kanji spelling hides -- 来 stays put and only the
    // kana after it change -- so these look like ordinary suffix swaps.
    // Compounds come along by suffix match: 帰って来ない -> 帰って来る.
    .{ .kana_in = "来た", .kana_out = "来る", .conditions_in = cond.ta, .conditions_out = cond.vk, .reason = "past" },
    .{ .kana_in = "来て", .kana_out = "来る", .conditions_in = cond.te, .conditions_out = cond.vk, .reason = "te-form" },
    .{ .kana_in = "来ない", .kana_out = "来る", .conditions_in = cond.adj_i, .conditions_out = cond.vk, .reason = "negative" },
    .{ .kana_in = "来ます", .kana_out = "来る", .conditions_in = cond.masu, .conditions_out = cond.vk, .reason = "polite" },
    .{ .kana_in = "来ました", .kana_out = "来る", .conditions_in = cond.ta, .conditions_out = cond.vk, .reason = "polite past" },
    .{ .kana_in = "来ません", .kana_out = "来る", .conditions_in = cond.masen, .conditions_out = cond.vk, .reason = "polite negative" },
    .{ .kana_in = "来よう", .kana_out = "来る", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "volitional" },
    .{ .kana_in = "来たい", .kana_out = "来る", .conditions_in = cond.adj_i, .conditions_out = cond.vk, .reason = "desiderative" },
    .{ .kana_in = "来れば", .kana_out = "来る", .conditions_in = cond.ba, .conditions_out = cond.vk, .reason = "provisional" },
    .{ .kana_in = "来い", .kana_out = "来る", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "imperative" },
    .{ .kana_in = "来られる", .kana_out = "来る", .conditions_in = cond.v1, .conditions_out = cond.vk, .reason = "passive/potential" },
    .{ .kana_in = "来させる", .kana_out = "来る", .conditions_in = cond.v1, .conditions_out = cond.vk, .reason = "causative" },

    // 来る (vk), written in kana, where the stem vowel really does change
    // (き-/こ-/く-) and each form needs its own row.
    .{ .kana_in = "きた", .kana_out = "くる", .conditions_in = cond.ta, .conditions_out = cond.vk, .reason = "past" },
    .{ .kana_in = "きて", .kana_out = "くる", .conditions_in = cond.te, .conditions_out = cond.vk, .reason = "te-form" },
    .{ .kana_in = "こない", .kana_out = "くる", .conditions_in = cond.adj_i, .conditions_out = cond.vk, .reason = "negative" },
    .{ .kana_in = "きます", .kana_out = "くる", .conditions_in = cond.masu, .conditions_out = cond.vk, .reason = "polite" },
    .{ .kana_in = "きました", .kana_out = "くる", .conditions_in = cond.ta, .conditions_out = cond.vk, .reason = "polite past" },
    .{ .kana_in = "きません", .kana_out = "くる", .conditions_in = cond.masen, .conditions_out = cond.vk, .reason = "polite negative" },
    .{ .kana_in = "こよう", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "volitional" },
    .{ .kana_in = "きたい", .kana_out = "くる", .conditions_in = cond.adj_i, .conditions_out = cond.vk, .reason = "desiderative" },
    .{ .kana_in = "くれば", .kana_out = "くる", .conditions_in = cond.ba, .conditions_out = cond.vk, .reason = "provisional" },
    .{ .kana_in = "こい", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "imperative" },
    .{ .kana_in = "こられる", .kana_out = "くる", .conditions_in = cond.v1, .conditions_out = cond.vk, .reason = "passive/potential" },
    .{ .kana_in = "こさせる", .kana_out = "くる", .conditions_in = cond.v1, .conditions_out = cond.vk, .reason = "causative" },

    // ずる verbs (vz): 信ずる, 論ずる, 策を講ずる. Largely redundant --
    // most have a modern ichidan twin (信じる, tagged v1) that the rows
    // above already reach -- but 124 rows is 124 rows, and the ずる form
    // is what shows up in older or stiffer writing. No imperative row:
    // じろ belongs to the v1 twin, and the vz imperative (ぜよ) is rare
    // enough to leave to phase 3.
    .{ .kana_in = "じた", .kana_out = "ずる", .conditions_in = cond.ta, .conditions_out = cond.vz, .reason = "past" },
    .{ .kana_in = "じて", .kana_out = "ずる", .conditions_in = cond.te, .conditions_out = cond.vz, .reason = "te-form" },
    .{ .kana_in = "じない", .kana_out = "ずる", .conditions_in = cond.adj_i, .conditions_out = cond.vz, .reason = "negative" },
    .{ .kana_in = "じます", .kana_out = "ずる", .conditions_in = cond.masu, .conditions_out = cond.vz, .reason = "polite" },
    .{ .kana_in = "じました", .kana_out = "ずる", .conditions_in = cond.ta, .conditions_out = cond.vz, .reason = "polite past" },
    .{ .kana_in = "じません", .kana_out = "ずる", .conditions_in = cond.masen, .conditions_out = cond.vz, .reason = "polite negative" },
    .{ .kana_in = "じよう", .kana_out = "ずる", .conditions_in = cond.none, .conditions_out = cond.vz, .reason = "volitional" },
    .{ .kana_in = "じたい", .kana_out = "ずる", .conditions_in = cond.adj_i, .conditions_out = cond.vz, .reason = "desiderative" },
    .{ .kana_in = "じれば", .kana_out = "ずる", .conditions_in = cond.ba, .conditions_out = cond.vz, .reason = "provisional" },
    .{ .kana_in = "じられる", .kana_out = "ずる", .conditions_in = cond.v1, .conditions_out = cond.vz, .reason = "passive/potential" },
    .{ .kana_in = "じさせる", .kana_out = "ずる", .conditions_in = cond.v1, .conditions_out = cond.vz, .reason = "causative" },

    // 行く (v5), whose te-form and past are irregular: 行って/行った, not
    // the 書いて/書いた its -く ending would predict.
    //
    // **This does not make 行く the top hit for 行った, and that is
    // accepted.** 行った still also reaches 行う(おこなう) through the
    // generic "った" -> "う", at the same depth, with the same score and
    // the same term length -- so `rankBefore` falls through to byte order
    // and 行う, whose う sorts before く, is shown first. The reader
    // presses `]` once. A rule-specificity tiebreaker (prefer the chain
    // that consumed more `kana_in` bytes) was considered and rejected: it
    // is a ranking axis Yomitan does not have, invented to cover for the
    // frequency data that is the real answer.
    //
    // That frequency data now exists (see the module doc comment), and it
    // settles this the honest way: 行く is a far commoner word than 行う, so
    // with a `frequency_dictionary` configured it leads. Without one, 行う
    // still does -- which is the argument for configuring one, not for a
    // tiebreaker.
    .{ .kana_in = "行った", .kana_out = "行く", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "行って", .kana_out = "行く", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },
    .{ .kana_in = "いった", .kana_out = "いく", .conditions_in = cond.ta, .conditions_out = cond.v5, .reason = "past" },
    .{ .kana_in = "いって", .kana_out = "いく", .conditions_in = cond.te, .conditions_out = cond.v5, .reason = "te-form" },

    // -- The copula and na-adjectives ------------------------------------
    //
    // The only rows in the table with an empty `conditions_out`, because
    // their target has no class tag to check: a na-adjective or a noun
    // carries an *empty* `rules` column, so 綺麗だった -> 綺麗 can only be
    // validated by "some row exists". See `DeinflectRule.conditions_out`.
    // Their `conditions_in` still says what the copula form is (だった is a
    // past, じゃない an adjective), so 綺麗だったら and 静かじゃなかった
    // reach them through the conditional and the adjective past.
    //
    // No bare "だ" or "では"/"じゃ" row. Those would strip a kana off a
    // large share of all text with nothing at the other end to check,
    // which is a different risk from the imperative rows' -- those at
    // least still demand a v5 row.
    .{ .kana_in = "だった", .kana_out = "", .conditions_in = cond.ta, .conditions_out = cond.none, .reason = "copula past" },
    .{ .kana_in = "です", .kana_out = "", .conditions_in = cond.none, .conditions_out = cond.none, .reason = "polite copula" },
    .{ .kana_in = "でした", .kana_out = "", .conditions_in = cond.ta, .conditions_out = cond.none, .reason = "polite copula past" },
    .{ .kana_in = "じゃない", .kana_out = "", .conditions_in = cond.adj_i, .conditions_out = cond.none, .reason = "negative copula" },
    .{ .kana_in = "ではない", .kana_out = "", .conditions_in = cond.adj_i, .conditions_out = cond.none, .reason = "negative copula" },
    .{ .kana_in = "じゃありません", .kana_out = "", .conditions_in = cond.masen, .conditions_out = cond.none, .reason = "polite negative copula" },
    .{ .kana_in = "ではありません", .kana_out = "", .conditions_in = cond.masen, .conditions_out = cond.none, .reason = "polite negative copula" },
    // 綺麗な人 / 静かに -- the attributive and adverbial forms a
    // na-adjective takes. These two are the most permissive rules in the
    // table: any text ending in な or に gets its last kana stripped and
    // whatever is left accepted if it exists at all. Kept because 〜な and
    // 〜に are everywhere in dialogue, and because a hit still has to be a
    // real headword; ここに -> ここ is the shape that makes it worth it.
    // Their empty `conditions_in` at least keeps them outermost: before
    // conditions they also stripped な/に off forms *other rules had
    // produced*, which is where a good share of the nonsense chains came
    // from.
    .{ .kana_in = "な", .kana_out = "", .conditions_in = cond.none, .conditions_out = cond.none, .reason = "attributive" },
    .{ .kana_in = "に", .kana_out = "", .conditions_in = cond.none, .conditions_out = cond.none, .reason = "adverbial" },
    // じゃなかった / ではなかった need no rows: the negative-past row
    // already reduces them to じゃない / ではない.

    // -- i-adjective derivations -----------------------------------------
    //
    // 高さ, 早く, 高かろう, 高そう, 高すぎる. These resolved before only
    // when the dictionary happened to lexicalize the derived form (早く and
    // 高さ are their own Jitendex entries, 大きすぎる too) -- as rules they
    // work for any adjective. The `adj-i` filter is what keeps "く" -> "い"
    // honest: 行く also matches it, but 行い is a noun, so the guess is
    // rejected rather than shown as an adjective.
    .{ .kana_in = "さ", .kana_out = "い", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "nominalizer" },
    .{ .kana_in = "く", .kana_out = "い", .conditions_in = cond.ku, .conditions_out = cond.adj_i, .reason = "adverbial" },
    .{ .kana_in = "かろう", .kana_out = "い", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "presumptive" },
    .{ .kana_in = "そう", .kana_out = "い", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "appearance" },
    .{ .kana_in = "すぎる", .kana_out = "い", .conditions_in = cond.v1, .conditions_out = cond.adj_i, .reason = "excessive" },

    // Verbal "-sou" ("looks like it will"), from the i-stem. "そう" -> "す"
    // already exists above as the godan volitional (話そう); both fire and
    // each finds only its own class.
    .{ .kana_in = "そう", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "appearance" },
    .{ .kana_in = "いそう", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "きそう", .kana_out = "く", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "ぎそう", .kana_out = "ぐ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "しそう", .kana_out = "す", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "ちそう", .kana_out = "つ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "にそう", .kana_out = "ぬ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "びそう", .kana_out = "ぶ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "みそう", .kana_out = "む", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "りそう", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "appearance" },
    .{ .kana_in = "しそう", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "appearance" },

    // Verbal "-sugiru" ("does too much"), from the same i-stem.
    .{ .kana_in = "すぎる", .kana_out = "る", .conditions_in = cond.v1, .conditions_out = cond.v1, .reason = "excessive" },
    .{ .kana_in = "いすぎる", .kana_out = "う", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "きすぎる", .kana_out = "く", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "ぎすぎる", .kana_out = "ぐ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "しすぎる", .kana_out = "す", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "ちすぎる", .kana_out = "つ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "にすぎる", .kana_out = "ぬ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "びすぎる", .kana_out = "ぶ", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "みすぎる", .kana_out = "む", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "りすぎる", .kana_out = "る", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "excessive" },
    .{ .kana_in = "しすぎる", .kana_out = "する", .conditions_in = cond.v1, .conditions_out = cond.vs, .reason = "excessive" },

    // -- te-form compounds ------------------------------------------------
    //
    // An auxiliary verb attached to a te-form. All non-terminal: they strip
    // back to て (or で, after a te-form that voiced it) and the existing
    // te-form rows finish the job, exactly like the progressive rows.
    // 食べちゃう -> 食べて -> 食べる; 飲んじゃう -> 飲んで -> 飲む.
    //
    // "である" is here as the voiced partner of 〜てある (読んである ->
    // 読んで), not as the formal copula. The copula sense collides with it
    // and simply dead-ends: 学生である -> 学生で, which no te-form rule
    // accepts and no row spells.
    .{ .kana_in = "ちゃう", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "completive" },
    .{ .kana_in = "じゃう", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "completive" },
    .{ .kana_in = "ちまう", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "completive" },
    .{ .kana_in = "じまう", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "completive" },
    .{ .kana_in = "てしまう", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "completive" },
    .{ .kana_in = "でしまう", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "completive" },
    .{ .kana_in = "ておく", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "preparatory" },
    .{ .kana_in = "でおく", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "preparatory" },
    .{ .kana_in = "とく", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "preparatory" },
    .{ .kana_in = "どく", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "preparatory" },
    .{ .kana_in = "ていく", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "continuative" },
    .{ .kana_in = "でいく", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "continuative" },
    .{ .kana_in = "てくる", .kana_out = "て", .conditions_in = cond.vk, .conditions_out = cond.te, .reason = "continuative" },
    .{ .kana_in = "でくる", .kana_out = "で", .conditions_in = cond.vk, .conditions_out = cond.te, .reason = "continuative" },
    .{ .kana_in = "てある", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "resultative" },
    .{ .kana_in = "である", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "resultative" },
    .{ .kana_in = "てみる", .kana_out = "て", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "attemptive" },
    .{ .kana_in = "でみる", .kana_out = "で", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "attemptive" },
    .{ .kana_in = "てくれる", .kana_out = "て", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "benefactive" },
    .{ .kana_in = "でくれる", .kana_out = "で", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "benefactive" },
    .{ .kana_in = "てもらう", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "benefactive" },
    .{ .kana_in = "でもらう", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "benefactive" },
    .{ .kana_in = "てあげる", .kana_out = "て", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "benefactive" },
    .{ .kana_in = "であげる", .kana_out = "で", .conditions_in = cond.v1, .conditions_out = cond.te, .reason = "benefactive" },

    // -- Classical, colloquial and dialect negatives ----------------------
    //
    // Every one of these attaches to the same stem ない does, so they were
    // once four rows -- strip the ending, put ない back, let the negative
    // rows finish (知らぬ -> 知らない -> 知る). That only worked while a
    // row could be "non-terminal". Under conditions the honest description
    // of 知らない is `adj_i`, and the bare adjective ない/無い is `adj_i`
    // too, so a lone ん or ず resolved to ない "colloquial negative" ahead
    // of everything else, and 汚い turned up under きたん. So these are
    // Yomitan's own rows, which go straight to the verb and never pass
    // through ない: one per conjugation class, as for every other form.
    //
    // 行かずに still comes along via the "に" row above: に strips to
    // 行かず with no conditions, which any rule may then take.

    // -ず, classical negative. Outermost only, like Yomitan's.
    .{ .kana_in = "ず", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "classical negative" },
    .{ .kana_in = "かず", .kana_out = "く", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "がず", .kana_out = "ぐ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "さず", .kana_out = "す", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "たず", .kana_out = "つ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "なず", .kana_out = "ぬ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "ばず", .kana_out = "ぶ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "まず", .kana_out = "む", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "らず", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "わず", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "はず", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "ぜず", .kana_out = "ずる", .conditions_in = cond.none, .conditions_out = cond.vz, .reason = "classical negative" },
    .{ .kana_in = "せず", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "classical negative" },
    .{ .kana_in = "為ず", .kana_out = "為る", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "classical negative" },
    .{ .kana_in = "こず", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "classical negative" },
    .{ .kana_in = "来ず", .kana_out = "来る", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "classical negative" },
    .{ .kana_in = "來ず", .kana_out = "來る", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "classical negative" },

    // -ぬ, classical negative.
    .{ .kana_in = "ぬ", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "classical negative" },
    .{ .kana_in = "かぬ", .kana_out = "く", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "がぬ", .kana_out = "ぐ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "さぬ", .kana_out = "す", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "たぬ", .kana_out = "つ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "なぬ", .kana_out = "ぬ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "ばぬ", .kana_out = "ぶ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "まぬ", .kana_out = "む", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "らぬ", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "わぬ", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "はぬ", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "classical negative" },
    .{ .kana_in = "ぜぬ", .kana_out = "ずる", .conditions_in = cond.none, .conditions_out = cond.vz, .reason = "classical negative" },
    .{ .kana_in = "せぬ", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "classical negative" },
    .{ .kana_in = "為ぬ", .kana_out = "為る", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "classical negative" },
    .{ .kana_in = "こぬ", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "classical negative" },
    .{ .kana_in = "来ぬ", .kana_out = "来る", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "classical negative" },
    .{ .kana_in = "來ぬ", .kana_out = "來る", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "classical negative" },

    // -ん, colloquial negative (分からん). Yomitan gives these a `-ん`
    // condition in, which nothing in this table produces, so in practice
    // they apply to the text as written -- the same as the rows above.
    .{ .kana_in = "ん", .kana_out = "る", .conditions_in = cond.n, .conditions_out = cond.v1, .reason = "colloquial negative" },
    .{ .kana_in = "かん", .kana_out = "く", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "がん", .kana_out = "ぐ", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "さん", .kana_out = "す", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "たん", .kana_out = "つ", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "なん", .kana_out = "ぬ", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "ばん", .kana_out = "ぶ", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "まん", .kana_out = "む", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "らん", .kana_out = "る", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "わん", .kana_out = "う", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "はん", .kana_out = "う", .conditions_in = cond.n, .conditions_out = cond.v5, .reason = "colloquial negative" },
    .{ .kana_in = "ぜん", .kana_out = "ずる", .conditions_in = cond.n, .conditions_out = cond.vz, .reason = "colloquial negative" },
    .{ .kana_in = "せん", .kana_out = "する", .conditions_in = cond.n, .conditions_out = cond.vs, .reason = "colloquial negative" },
    .{ .kana_in = "為ん", .kana_out = "為る", .conditions_in = cond.n, .conditions_out = cond.vs, .reason = "colloquial negative" },
    .{ .kana_in = "こん", .kana_out = "くる", .conditions_in = cond.n, .conditions_out = cond.vk, .reason = "colloquial negative" },
    .{ .kana_in = "来ん", .kana_out = "来る", .conditions_in = cond.n, .conditions_out = cond.vk, .reason = "colloquial negative" },
    .{ .kana_in = "來ん", .kana_out = "來る", .conditions_in = cond.n, .conditions_out = cond.vk, .reason = "colloquial negative" },

    // -へん/-ひん, Kansai negative. **Not Yomitan's rows**, deliberately:
    // Yomitan strips へん to ない as `adj-i`, which is the exact shape that
    // made ない the top hit above (へんな showed ない ahead of 変). So
    // these follow the -ず/-ぬ/-ん pattern instead and land on the verb.
    // The irregular stems are spelled out the way they are actually
    // written, long-vowel mark included, since nothing normalizes ー.
    .{ .kana_in = "へん", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "Kansai negative" },
    .{ .kana_in = "ひん", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v1, .reason = "Kansai negative" },
    .{ .kana_in = "かへん", .kana_out = "く", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "がへん", .kana_out = "ぐ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "さへん", .kana_out = "す", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "たへん", .kana_out = "つ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "なへん", .kana_out = "ぬ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "ばへん", .kana_out = "ぶ", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "まへん", .kana_out = "む", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "らへん", .kana_out = "る", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "わへん", .kana_out = "う", .conditions_in = cond.none, .conditions_out = cond.v5, .reason = "Kansai negative" },
    .{ .kana_in = "せえへん", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "Kansai negative" },
    .{ .kana_in = "せーへん", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "Kansai negative" },
    .{ .kana_in = "しいひん", .kana_out = "する", .conditions_in = cond.none, .conditions_out = cond.vs, .reason = "Kansai negative" },
    .{ .kana_in = "けえへん", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "Kansai negative" },
    .{ .kana_in = "けーへん", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "Kansai negative" },
    .{ .kana_in = "こおへん", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "Kansai negative" },
    .{ .kana_in = "こーへん", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "Kansai negative" },
    .{ .kana_in = "きいひん", .kana_out = "くる", .conditions_in = cond.none, .conditions_out = cond.vk, .reason = "Kansai negative" },
    // Its past is Yomitan's row as is: へんかった -> なかった keeps the -た
    // condition, so the adjective past and the negative rows finish it
    // (分からへんかった -> 分からなかった -> 分からない -> 分かる).
    .{ .kana_in = "へんかった", .kana_out = "なかった", .conditions_in = cond.ta, .conditions_out = cond.ta, .reason = "Kansai negative" },
    .{ .kana_in = "ひんかった", .kana_out = "なかった", .conditions_in = cond.ta, .conditions_out = cond.ta, .reason = "Kansai negative" },

    // -え, slang sound changes of i-adjectives: やばい -> やべえ, すごい ->
    // すげえ, and the negative 言わない -> 言わねえ, which is most of how
    // shouted manga dialogue negates. Yomitan's 42 rows, verbatim, minus
    // its one exact duplicate (れえ -> らい). Several endings map to more
    // than one adjective (ええ -> いい/わい/よい); the adj-i filter keeps
    // only the ones that are real.
    //
    // ねえ -> ない is the same shape as the Kansai row above that had to
    // go -- a bare ねえ will offer ない -- but here it is kept, because
    // ない after a verb stem is the form's whole job and Yomitan gives the
    // same answer.
    .{ .kana_in = "ねえ", .kana_out = "ない", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "めえ", .kana_out = "むい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "みい", .kana_out = "むい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ちぇえ", .kana_out = "つい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ちい", .kana_out = "つい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "せえ", .kana_out = "すい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ええ", .kana_out = "いい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ええ", .kana_out = "わい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ええ", .kana_out = "よい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "いぇえ", .kana_out = "よい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "うぇえ", .kana_out = "わい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "けえ", .kana_out = "かい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "げえ", .kana_out = "がい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "げえ", .kana_out = "ごい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "せえ", .kana_out = "さい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "めえ", .kana_out = "まい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ぜえ", .kana_out = "ずい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "っぜえ", .kana_out = "ずい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "れえ", .kana_out = "らい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ちぇえ", .kana_out = "ちゃい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "でえ", .kana_out = "どい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "れえ", .kana_out = "れい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "べえ", .kana_out = "ばい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "てえ", .kana_out = "たい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ねぇ", .kana_out = "ない", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "めぇ", .kana_out = "むい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "みぃ", .kana_out = "むい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ちぃ", .kana_out = "つい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "せぇ", .kana_out = "すい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "けぇ", .kana_out = "かい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "げぇ", .kana_out = "がい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "げぇ", .kana_out = "ごい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "せぇ", .kana_out = "さい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "めぇ", .kana_out = "まい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "ぜぇ", .kana_out = "ずい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "っぜぇ", .kana_out = "ずい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "れぇ", .kana_out = "らい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "でぇ", .kana_out = "どい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "れぇ", .kana_out = "れい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "べぇ", .kana_out = "ばい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },
    .{ .kana_in = "てぇ", .kana_out = "たい", .conditions_in = cond.none, .conditions_out = cond.adj_i, .reason = "slang" },

    // Kansai progressive (見とる, 何しとるんや). Strips to the te-form like
    // the standard 〜ている does. Only the kana spelling collides (取る is
    // 取 + る, so it does not end in とる).
    .{ .kana_in = "とる", .kana_out = "て", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "Kansai progressive" },
    .{ .kana_in = "どる", .kana_out = "で", .conditions_in = cond.v5, .conditions_out = cond.te, .reason = "Kansai progressive" },

    // -- The gaps the earlier phases left behind --------------------------

    // The godan す-row causative the table's own doc comment has been
    // admitting was missing since causative landed: 話させる -> 話す.
    .{ .kana_in = "させる", .kana_out = "す", .conditions_in = cond.v1, .conditions_out = cond.v5, .reason = "causative" },

    // Godan potential ("can do"), which is a distinct form from the
    // passive/potential -areru above: 書ける, 飲める, 泳げる. Jitendex
    // lexicalizes some of these as their own v1 entries (読める, 話せる)
    // and not others (書ける), so before this a click on 書けない found
    // nothing at all.
    //
    // These overlap with real ichidan verbs by construction -- 入れる is
    // its own v1 headword *and* looks like the potential of 入る -- so
    // both are offered, the depth-0 headword first. Same trade as the
    // imperative rows.
    .{ .kana_in = "える", .kana_out = "う", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "ける", .kana_out = "く", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "げる", .kana_out = "ぐ", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "せる", .kana_out = "す", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "てる", .kana_out = "つ", .conditions_in = cond.v1p, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "ねる", .kana_out = "ぬ", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "べる", .kana_out = "ぶ", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "める", .kana_out = "む", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
    .{ .kana_in = "れる", .kana_out = "る", .conditions_in = cond.v1, .conditions_out = cond.v5d, .reason = "potential" },
};

/// The deinflection rules for `language`: `deinflect_rules` for Japanese,
/// `latin_rules`' tables for the others.
pub fn rulesFor(language: Language) []const DeinflectRule {
    return switch (language) {
        .ja => &deinflect_rules,
        .de => &latin_rules.german,
        .fr => &latin_rules.french,
        .es => &latin_rules.spanish,
    };
}

/// A runaway guard, **not** a grammar limit: the most rules `Search.collect`
/// will chain before it stops expanding a form.
///
/// There used to be a real cap here (`max_deinflect_depth`, 5), because the
/// old search checked only the last rule's class and so had nothing else to
/// stop it. With conditions checked at every step, a chain ends when no
/// rule's `conditions_in` matches, and the visited set means each (text,
/// conditions) pair is expanded once -- so the search is finite on its own,
/// and the deepest real form the table can unwind (食べさせられたくなかった,
/// five rules) is nowhere near this. What it still guards against is a
/// future row whose `kana_out` is longer than its `kana_in` and whose output
/// feeds back into itself, which would grow the text without ever repeating
/// a visited form.
pub const max_chain_rules: usize = 12;

/// One entry a lookup found, with how it was found. `dict.lookup` ranks
/// hits on these fields the way Yomitan's `_sortTermDictionaryEntries`
/// does -- see `rankBefore`.
pub const Hit = struct {
    entry: Entry,
    /// How many bytes of the looked-up text this hit covers, counted
    /// from the start of the text. Different hits in one `Match` can
    /// cover different lengths (食べ物, then 食べる off its first two
    /// characters, then 食 alone).
    source_len: usize,
    /// Where the hit starts, in bytes of the looked-up text: 0 except
    /// for a part of a German compound (`compoundParts`), which covers
    /// `text[source_start..source_len]`.
    source_start: usize = 0,
    /// Every rule reason applied along the chain that reached `entry`,
    /// innermost (closest to the dictionary form) first, joined with
    /// ", " -- e.g. "causative, negative". Null for a direct hit. Owned by
    /// the allocator `lookup` was given.
    reason: ?[]const u8 = null,
    /// How many deinflection rules were applied (0 = direct hit).
    depth: u8 = 0,
    /// How many text normalization steps (`kana.variants`) the looked-up
    /// text needed before it matched (0 = matched as written).
    variant_steps: u8 = 0,
    /// True when the entry's own `term` (not just its `reading`) is the
    /// string that matched -- a kana-written headword ranks above a
    /// kanji one that merely reads the same.
    exact: bool = false,
    /// The frequency dictionary's raw number for this headword, or null
    /// when none was loaded or it had nothing for this word. Interpret it
    /// with the `frequency_order` the lookup was given -- the number alone
    /// does not say which direction is "common".
    frequency: ?i64 = null,
    /// The frequency list's own rendering of `frequency` when it supplied
    /// one, else empty. Owned by the allocator `lookup` was given.
    frequency_display: []const u8 = "",

    pub fn deinit(self: Hit, alloc: std.mem.Allocator) void {
        self.entry.deinit(alloc);
        if (self.reason) |r| alloc.free(r);
        alloc.free(self.frequency_display);
    }
};

/// One dictionary entry, as a reader thinks of it: every spelling of the
/// same word collapsed into a single result. Yomitan's "merge" output mode.
///
/// The key is the term bank's `sequence` -- the JMdict entry id -- which is
/// the only thing in the data that actually says "these are one word". In a
/// real Jitendex build 61629 sequences span more than one headword spelling,
/// and **not one sequence's rows disagree about their glossary**, so merging
/// them loses nothing: a sequence is one JMdict entry and the extra rows are
/// its alternate spellings, carrying identical senses.
///
/// Grouping on term+reading instead would be wrong in both directions: it
/// leaves する and 為る (different terms, one sequence, identical senses) as
/// two entries, and it fuses ああ with ああ -- two *different* sequences,
/// "like that; so" and "ah!; oh!" -- into one.
///
/// A row with no sequence (`0`) is never merged with anything, since there
/// is nothing to say it belongs with another row.
pub const Group = struct {
    /// Index into `Match.hits` of the best-ranked hit here. It titles the
    /// entry and supplies its reading, reason, frequency, senses and span:
    /// `hits` is already in rank order when groups are built, so this is
    /// the most frequent / shallowest / longest-source route to the word.
    primary: u32,
    /// The group's *other* spellings, in rank order -- indices into
    /// `Match.hits`. Empty for the common case of a word with one spelling.
    others: []const u32,
};

/// A successful lookup: every hit, best first. Never empty -- `lookup`
/// returns null instead. Owned by the allocator `lookup` was given; free
/// with `deinit`.
pub const Match = struct {
    hits: []Hit,
    /// `hits` collapsed to one entry per word, best first -- see `Group`.
    /// Never empty either, and every hit belongs to exactly one group.
    groups: []Group,

    /// Bytes covered by the best hit -- the longest match, since that is
    /// the first thing hits are ranked on.
    pub fn len(self: Match) usize {
        return self.hits[0].source_len;
    }

    pub fn deinit(self: Match, alloc: std.mem.Allocator) void {
        for (self.hits) |h| h.deinit(alloc);
        alloc.free(self.hits);
        for (self.groups) |g| alloc.free(g.others);
        alloc.free(self.groups);
    }
};

/// Collapses `hits` (already in rank order) into one `Group` per sequence.
/// The first hit seen for a sequence is its `primary`, so group order
/// follows hit order and the best hit overall heads the first group.
fn groupHits(alloc: std.mem.Allocator, hits: []const Hit) ![]Group {
    var groups: std.ArrayList(Group) = .empty;
    errdefer {
        for (groups.items) |g| alloc.free(g.others);
        groups.deinit(alloc);
    }
    // sequence -> index into `groups`. Only for sequences > 0: a row with
    // no sequence gets a group to itself and never joins this map.
    var by_sequence: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    defer by_sequence.deinit(alloc);

    // `others` is grown per group and only sealed at the end, since a later
    // hit can still join a group opened much earlier.
    var others: std.ArrayList(std.ArrayList(u32)) = .empty;
    defer {
        for (others.items) |*o| o.deinit(alloc);
        others.deinit(alloc);
    }

    for (hits, 0..) |h, i| {
        const idx: u32 = @intCast(i);
        if (h.entry.sequence != 0) {
            if (by_sequence.get(h.entry.sequence)) |gi| {
                try others.items[gi].append(alloc, idx);
                continue;
            }
            try by_sequence.put(alloc, h.entry.sequence, groups.items.len);
        }
        try groups.append(alloc, .{ .primary = idx, .others = &.{} });
        try others.append(alloc, .empty);
    }

    for (groups.items, 0..) |*g, gi| g.others = try others.items[gi].toOwnedSlice(alloc);
    return groups.toOwnedSlice(alloc);
}

/// How many codepoints of `text` a lookup considers -- Yomitan's default
/// scan length. Covers every realistic single-word span (this table's
/// longest suffix plus a multi-kanji stem).
pub const max_scan_codepoints: usize = 16;

/// Ceiling on how many hits one `Match` keeps -- Yomitan's default
/// `maxResults`. A short kana prefix like お can match a dozen entries
/// by reading, and they all rank below anything longer anyway.
pub const max_results: usize = 32;

/// Looks up everything `text` could start with, the way Yomitan does:
/// every prefix of up to `max_scan_codepoints` codepoints, each tried in
/// every `kana.variants` spelling, each of those deinflected through
/// every chain of rules its conditions allow -- and every
/// resulting form queried against both the `term` and the `reading`
/// column. All of it is collected, not just the longest length that hit
/// something, then ranked (`rankBefore`) and capped at `max_results`.
///
/// Querying `reading` is what makes kana-written words work at all: a
/// dictionary like Jitendex files おもしろい under its kanji headword
/// 面白い, so a term-only search misses it at every length and falls all
/// the way back to the interjection お.
///
/// An entry reachable more than one way (at several lengths, or through
/// several spellings or chains) is kept once, from its best route --
/// longest source, then fewest normalization steps, then fewest rules.
///
/// A dragged selection goes through here too: its full text is simply
/// the longest prefix, so an exact match on the selection ranks first
/// and shorter prefixes follow only as fallbacks.
pub fn lookup(
    alloc: std.mem.Allocator,
    dict: *Dict,
    freq: ?*Dict,
    order: FrequencyOrder,
    text: []const u8,
) !?Match {
    return lookupIn(alloc, dict, freq, order, .ja, text, .{});
}

/// How many words a lookup in a spaced language considers: enough for
/// the longest phrase entries readers meet ("il y a", "sin embargo",
/// "nach und nach").
pub const max_scan_words: usize = 6;

pub const LookupOptions = struct {
    /// German: also look for the verb's separated prefix at the end of
    /// the clause ("fängt ... an" is anfangen). `learn.scan` turns it
    /// off, since a match that reaches across the clause would skip the
    /// words in between.
    separable: bool = true,
    /// German: when the first word isn't in the dictionary as a whole,
    /// split it into the words it's compounded from and look those up,
    /// the head (last) part first ("Haustürschlüssel" is Schlüssel, then
    /// Tür, then Haus). `learn.scan` turns it off: it's slow for every
    /// word on a page, and a part isn't the word the reader is learning.
    compounds: bool = true,
    /// German: when nothing at all is found for the first word, offer the
    /// dictionary's words that share its stem (`germanStem`) as guesses:
    /// "beeideter" is beeid-, and the dictionary has beeidigen. Off in
    /// `learn.scan` and in `search`, which has a tier of its own for it.
    stems: bool = true,
};

/// `lookup` in `language`. Japanese is exactly `lookup`. A spaced
/// language scans whole words instead of codepoints -- `text` should
/// start at the beginning of a word (`lang.wordStart`) -- tries
/// `latin.variants` instead of `kana.variants`, and deinflects through
/// `rulesFor(language)` and the dictionary's own form rows
/// (`parseRedirect`).
pub fn lookupIn(
    alloc: std.mem.Allocator,
    dict: *Dict,
    freq: ?*Dict,
    order: FrequencyOrder,
    language: Language,
    text: []const u8,
    options: LookupOptions,
) !?Match {
    // Every query result, variant string and chain lives here until the
    // winners are copied out into `alloc` at the end.
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var walk: Search = .{ .scratch = arena.allocator(), .dict = dict, .language = language };

    if (language.spaced()) {
        const ends = try latin.wordEnds(walk.scratch, language, text, max_scan_words);
        var li = ends.len;
        while (li > 0) {
            li -= 1;
            walk.source_len = ends[li];
            for (try latin.variants(walk.scratch, language, text[0..ends[li]])) |v| {
                walk.variant_steps = v.steps;
                try walk.collect(v.text);
            }
        }
        if (language == .de and options.separable and ends.len > 0) try walk.separatedPrefix(text, ends[0]);
        if (language == .de and options.compounds and ends.len > 0 and !walk.foundSpan(ends[0])) {
            try walk.compoundParts(text[0..ends[0]]);
        }
        if (language == .de and options.stems and ends.len > 0 and walk.best.count() == 0) {
            try walk.sameStem(text[0..ends[0]]);
        }
    } else {
        var bounds: [max_scan_codepoints + 1]usize = undefined;
        var n_bounds: usize = 0;
        var i: usize = 0;
        while (n_bounds <= max_scan_codepoints and i <= text.len) {
            bounds[n_bounds] = i;
            n_bounds += 1;
            if (i >= text.len) break;
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            i += @min(len, text.len - i);
        }

        var li = n_bounds;
        while (li > 1) {
            li -= 1;
            walk.source_len = bounds[li];
            for (try kana.variants(walk.scratch, text[0..bounds[li]])) |v| {
                walk.variant_steps = v.steps;
                try walk.collect(v.text);
            }
        }
    }

    const found = walk.best.values();
    if (found.len == 0) return null;

    // Frequency is read here, once per surviving candidate, rather than
    // during `collect`: the search reaches the same row by several routes
    // and only the winning route is kept, so annotating at the end is one
    // query per *entry* (a few dozen) instead of one per route.
    if (freq) |f| {
        for (found) |*c| {
            if (frequencyFor(f, order, c.entry.term, c.entry.reading)) |got| {
                c.frequency = got.value;
                c.frequency_display = try walk.scratch.dupe(u8, got.display);
            }
        }
    }

    std.mem.sort(Candidate, found, order, rankBefore);

    const n = @min(found.len, max_results);
    var hits: std.ArrayList(Hit) = .empty;
    errdefer {
        for (hits.items) |h| h.deinit(alloc);
        hits.deinit(alloc);
    }
    for (found[0..n]) |c| {
        const entry = try dupeEntry(alloc, c.entry);
        errdefer entry.deinit(alloc);
        const reason = if (c.chain.len == 0) null else try joinChainReasons(alloc, c.chain);
        try hits.append(alloc, .{
            .entry = entry,
            .source_len = c.source_len,
            .source_start = c.source_start,
            .reason = reason,
            .depth = @intCast(c.chain.len),
            .variant_steps = c.variant_steps,
            .exact = c.exact,
            .frequency = c.frequency,
            .frequency_display = try alloc.dupe(u8, c.frequency_display),
        });
    }
    const owned = try hits.toOwnedSlice(alloc);
    errdefer {
        for (owned) |h| h.deinit(alloc);
        alloc.free(owned);
    }
    return .{ .hits = owned, .groups = try groupHits(alloc, owned) };
}

// ─── search ──────────────────────────────────────────────────────────

pub const SearchOptions = struct {
    /// The most hits returned.
    limit: usize = max_results,
    /// Also offer the words the query is the start of.
    prefix: bool = true,
    /// Also offer the words a few edits from the query
    /// (`fuzzy.maxDistanceFor`).
    typos: bool = true,
    /// Also look the query up as text, deinflected (`lookupIn`), and
    /// offer the words that cover all of it.
    deinflect: bool = true,
    /// German: the words that share the query's stem (`germanStem`),
    /// when the dictionary doesn't have the query's own spelling:
    /// "beeiden" is beeid-, which finds beeidigen.
    stems: bool = true,
};

/// How a `search` hit's spelling relates to the query, best first.
const SearchTier = enum(u8) { exact, deinflected, prefix, stem, one_edit, two_edits };

/// The dictionary searched for what the reader typed, rather than looked
/// up from text: `query` folded (`fold.zig`) and matched against every
/// headword and reading the same way, so case, umlauts typed as ae/oe/ue,
/// accents and katakana don't matter. Hits come in tiers:
///
/// 1. the query's own spelling;
/// 2. what a lookup of the query as text finds covering all of it,
///    deinflected through `language`'s rules (`deinflect`), with the
///    rules as the reason -- so a search is never worse than tapping the
///    word;
/// 3. the words it's the start of, shortest first (`prefix`);
/// 4. in German, when the dictionary doesn't have the spelling, the
///    words that start with its stem (`stems`), with "same stem beeid-"
///    as the reason;
/// 5. the words one edit from it, then two (`typos`).
///
/// Within a tier, an entry spelled exactly as typed (case aside) comes
/// first -- "año" puts año before ano, "ano" the other way round -- then
/// the more frequent.
///
/// A form row (Häuser) is shown as its lemma, with the form and its
/// grammar as the reason ("Häuser: nominative plural"); a typo hit's
/// reason says how far it is ("1 edit"). Every hit's `source_len` is the
/// whole query. Null when nothing matched.
///
/// The first call loads every folded spelling into memory (`fuzzy.Index`)
/// and keeps it until the `Dict` is closed.
pub fn search(
    alloc: std.mem.Allocator,
    dict: *Dict,
    freq: ?*Dict,
    order: FrequencyOrder,
    language: Language,
    query: []const u8,
    options: SearchOptions,
) !?Match {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const typed = std.mem.trim(u8, try latin.cleanUp(a, query), " ");
    const q = try fold_mod.fold(a, typed);
    if (q.len == 0 or options.limit == 0) return null;
    const index = try loadFoldIndex(dict);

    // The spellings to fetch, best tier first.
    const Pick = struct { spelling: usize, tier: SearchTier };
    var picks: std.ArrayList(Pick) = .empty;
    const first = index.lowerBound(q);
    if (first < index.count() and std.mem.eql(u8, index.get(first), q)) {
        try picks.append(a, .{ .spelling = first, .tier = .exact });
    }
    if (options.prefix) {
        for (try fuzzy.prefixMatches(a, index, q, options.limit * 2)) |i| try picks.append(a, .{ .spelling = i, .tier = .prefix });
    }
    // Only for a spelling the dictionary doesn't have: "Hauses" is there,
    // and every haus- word isn't what it means.
    var stem_reason: ?[]const u8 = null;
    const has_exact = picks.items.len > 0 and picks.items[0].tier == .exact;
    if (options.stems and language == .de and !has_exact) {
        if (try germanStem(a, typed)) |stem| {
            stem_reason = try std.fmt.allocPrint(a, "same stem {s}-", .{stem});
            for (try fuzzy.prefixMatches(a, index, try fold_mod.fold(a, stem), options.limit * 2)) |i| {
                try picks.append(a, .{ .spelling = i, .tier = .stem });
            }
        }
    }
    if (options.typos) {
        const max = fuzzy.maxDistanceFor(std.unicode.utf8CountCodepoints(q) catch q.len);
        if (max > 0) {
            const found = try fuzzy.typoMatches(a, index, q, max, 4096);
            for ([_]u8{ 1, 2 }) |want| {
                for (found) |f| {
                    if (f.distance != want) continue;
                    try picks.append(a, .{ .spelling = f.spelling, .tier = if (want == 1) .one_edit else .two_edits });
                }
            }
        }
    }

    // Their entries, a form row's lemma in its place; the best tier wins
    // for an entry reached twice.
    const Found = struct { entry: Entry, tier: SearchTier, reason: ?[]const u8, as_typed: bool = false, frequency: ?i64 = null, frequency_display: []const u8 = "" };
    var found: std.AutoArrayHashMapUnmanaged(i64, Found) = .empty;
    var tier_done: ?SearchTier = null;
    // After the exact spelling, before everything else.
    var deinflected = !options.deinflect;
    for (picks.items) |pick| {
        if (!deinflected and pick.tier != .exact) {
            deinflected = true;
            try addDeinflected(a, dict, language, typed, &found);
        }
        // Stop at a tier boundary once there are enough.
        if (tier_done) |t| if (t != pick.tier and found.count() >= options.limit) break;
        tier_done = pick.tier;
        for (try foldEntryIds(a, dict, index.get(pick.spelling))) |id| {
            const row = (try queryEntry(a, dict, id)) orelse continue;
            if (row.redirects.len == 0) {
                if (row.glossary.len == 0) continue;
                const gop = try found.getOrPut(a, row.id);
                if (!gop.found_existing) gop.value_ptr.* = .{ .entry = row, .tier = pick.tier, .reason = try tierReason(a, pick.tier, null) };
                continue;
            }
            for (row.redirects) |rd| {
                const lemmas = (try queryTerm(a, dict, rd.lemma)) orelse continue;
                const why = if (rd.reason.len > 0)
                    try std.fmt.allocPrint(a, "{s}: {s}", .{ row.term, rd.reason })
                else
                    try std.fmt.allocPrint(a, "{s}: inflected form", .{row.term});
                for (lemmas) |lemma| {
                    if (lemma.redirects.len > 0 or lemma.glossary.len == 0) continue;
                    if (!std.mem.eql(u8, lemma.term, rd.lemma)) continue;
                    const gop = try found.getOrPut(a, lemma.id);
                    if (!gop.found_existing) gop.value_ptr.* = .{ .entry = lemma, .tier = pick.tier, .reason = try tierReason(a, pick.tier, why) };
                }
            }
        }
    }
    if (!deinflected) try addDeinflected(a, dict, language, typed, &found);
    if (found.count() == 0) return null;

    const all = found.values();
    for (all) |*c| c.as_typed = eqlIgnoringCase(c.entry.term, typed) or eqlIgnoringCase(c.entry.reading, typed);
    // A stem guess says so, whichever of its forms it was reached by.
    for (all) |*c| if (c.tier == .stem) {
        c.reason = stem_reason;
    };
    if (freq) |f| {
        for (all) |*c| {
            if (frequencyFor(f, order, c.entry.term, c.entry.reading)) |got| {
                c.frequency = got.value;
                c.frequency_display = try a.dupe(u8, got.display);
            }
        }
    }
    const Ctx = struct {
        order: FrequencyOrder,
        fn less(ctx: @This(), x: Found, y: Found) bool {
            if (x.tier != y.tier) return @intFromEnum(x.tier) < @intFromEnum(y.tier);
            if (x.as_typed != y.as_typed) return x.as_typed;
            if (x.frequency) |xf| {
                if (y.frequency) |yf| {
                    if (xf != yf) return ctx.order.moreCommon(xf, yf);
                } else return true;
            } else if (y.frequency != null) return false;
            if (x.entry.term.len != y.entry.term.len) return x.entry.term.len < y.entry.term.len;
            switch (std.ascii.orderIgnoreCase(x.entry.term, y.entry.term)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            if (x.entry.score != y.entry.score) return x.entry.score > y.entry.score;
            return x.entry.id < y.entry.id;
        }
    };
    std.mem.sort(Found, all, Ctx{ .order = order }, Ctx.less);

    const n = @min(all.len, options.limit);
    var hits: std.ArrayList(Hit) = .empty;
    errdefer {
        for (hits.items) |h| h.deinit(alloc);
        hits.deinit(alloc);
    }
    for (all[0..n]) |c| {
        const entry = try dupeEntry(alloc, c.entry);
        errdefer entry.deinit(alloc);
        const reason = if (c.reason) |r| try alloc.dupe(u8, r) else null;
        errdefer if (reason) |r| alloc.free(r);
        try hits.append(alloc, .{
            .entry = entry,
            .source_len = query.len,
            .reason = reason,
            .exact = c.tier == .exact,
            .frequency = c.frequency,
            .frequency_display = try alloc.dupe(u8, c.frequency_display),
        });
    }
    const owned = try hits.toOwnedSlice(alloc);
    errdefer {
        for (owned) |h| h.deinit(alloc);
        alloc.free(owned);
    }
    return .{ .hits = owned, .groups = try groupHits(alloc, owned) };
}

/// `search`'s second tier: `typed` looked up as text in `language`, the
/// way a tap on it would be, and every hit that covers all of it added
/// to `found` (unless an earlier tier has it) with its deinflection as
/// the reason. A compound's parts don't cover the whole word, so they're
/// left out.
fn addDeinflected(a: std.mem.Allocator, dict: *Dict, language: Language, typed: []const u8, found: anytype) !void {
    const m = (try lookupIn(a, dict, null, .rank, language, typed, .{ .separable = false, .compounds = false, .stems = false })) orelse return;
    for (m.hits) |hit| {
        if (hit.source_start != 0 or hit.source_len != typed.len) continue;
        if (hit.entry.glossary.len == 0) continue;
        const gop = try found.getOrPut(a, hit.entry.id);
        if (!gop.found_existing) gop.value_ptr.* = .{ .entry = hit.entry, .tier = .deinflected, .reason = hit.reason };
    }
}

/// Whether `a` and `b` are the same letters, upper and lower case alike
/// (`lang.foldCase`), accents and all.
fn eqlIgnoringCase(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const x = lang.decodeAt(a, i);
        const y = lang.decodeAt(b, j);
        if (lang.foldCase(x.cp) != lang.foldCase(y.cp)) return false;
        i += x.len;
        j += y.len;
    }
    return i == a.len and j == b.len;
}

/// A search hit's reason: how far its spelling is from the query, and
/// the form row it was reached through, if any.
fn tierReason(a: std.mem.Allocator, tier: SearchTier, form: ?[]const u8) !?[]const u8 {
    const edits: ?[]const u8 = switch (tier) {
        .exact, .deinflected, .prefix, .stem => null,
        .one_edit => "1 edit",
        .two_edits => "2 edits",
    };
    if (edits) |e| {
        if (form) |f| return try std.fmt.allocPrint(a, "{s}, {s}", .{ f, e });
        return e;
    }
    return form;
}

/// `dict.fold_index`, loaded on first use.
fn loadFoldIndex(dict: *Dict) !fuzzy.Index {
    if (dict.fold_index) |fi| return fi;
    var b: fuzzy.Builder = .{};
    errdefer b.deinit(dict.alloc);
    var stmt = try dict.db.prepare("SELECT DISTINCT fold FROM search ORDER BY fold");
    defer stmt.finalize();
    while (try stmt.step()) try b.append(dict.alloc, stmt.columnText(0));
    dict.fold_index = try b.finish(dict.alloc);
    return dict.fold_index.?;
}

/// The ids of the entries filed under the folded spelling `folded`.
fn foldEntryIds(a: std.mem.Allocator, dict: *Dict, folded: []const u8) ![]const i64 {
    dict.fold_stmt.reset();
    try dict.fold_stmt.bindText(1, folded);
    var out: std.ArrayList(i64) = .empty;
    while (try dict.fold_stmt.step()) try out.append(a, dict.fold_stmt.columnInt64(0));
    return out.items;
}

/// One way of reaching a dictionary row, before ranking. Everything in it
/// lives in `Search.scratch`.
const Candidate = struct {
    entry: Entry,
    source_len: usize,
    source_start: usize = 0,
    variant_steps: u8,
    exact: bool,
    /// The frequency dictionary's number for this headword, or null when
    /// there is no frequency dictionary or it has nothing for this word.
    /// Filled in by `lookup` after the search, not by `collect`.
    frequency: ?i64 = null,
    frequency_display: []const u8 = "",
    /// Rule reasons in application order, outermost first -- see
    /// `joinChainReasons`.
    chain: []const []const u8,

    /// Whether `self` is a better route to the *same* entry than
    /// `other`: the dedup rule in `Search.offer`.
    fn betterRouteThan(self: Candidate, other: Candidate) bool {
        if (self.source_len != other.source_len) return self.source_len > other.source_len;
        if (self.variant_steps != other.variant_steps) return self.variant_steps < other.variant_steps;
        return self.chain.len < other.chain.len;
    }
};

/// Yomitan's result order, minus the one part that still needs data this
/// reader doesn't have (several dictionaries at once): longest source text,
/// **most frequent**, fewest normalization steps, fewest deinflection rules,
/// an exact term match over a reading-only one, higher dictionary score,
/// longer headword, headword text, more senses -- and the row id last, so
/// the order is total and repeatable.
///
/// **Frequency outranks deinflection depth deliberately**, and that is the
/// whole point of loading it. Without it, "fewest rules wins" means any
/// depth-0 homograph noun beats the verb a reader is actually looking at:
/// した showed 下 "below" first with する fourth, and しよう buried する
/// thirteenth under 私用/使用/仕様/至要. Frequency is the thing that knows
/// する is one of the most common words in the language and 至要 is not.
/// The cost, accepted: a common but heavily conjugated reading can now
/// outrank a rarer word that matched as written.
///
/// A candidate with no frequency at all sorts *after* every candidate that
/// has one -- silence from a frequency list is weak evidence of rarity, and
/// treating it as "unknown, so neutral" would let it jump ahead of a word
/// the list explicitly ranked. With no frequency dictionary loaded nothing
/// has a frequency, the whole axis is inert, and the order is exactly what
/// it was before.
fn rankBefore(order: FrequencyOrder, a: Candidate, b: Candidate) bool {
    if (a.source_len != b.source_len) return a.source_len > b.source_len;
    if (a.frequency) |af| {
        if (b.frequency) |bf| {
            if (af != bf) return order.moreCommon(af, bf);
        } else return true;
    } else if (b.frequency != null) return false;
    if (a.variant_steps != b.variant_steps) return a.variant_steps < b.variant_steps;
    if (a.chain.len != b.chain.len) return a.chain.len < b.chain.len;
    if (a.exact != b.exact) return a.exact;
    if (a.entry.score != b.entry.score) return a.entry.score > b.entry.score;
    if (a.entry.term.len != b.entry.term.len) return a.entry.term.len > b.entry.term.len;
    switch (std.mem.order(u8, a.entry.term, b.entry.term)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.entry.glossary.len != b.entry.glossary.len) return a.entry.glossary.len > b.entry.glossary.len;
    return a.entry.id < b.entry.id;
}

/// The state of one `lookup` call: the scratch arena, a per-call query
/// cache (the same form comes up again and again across lengths,
/// variants and chains), and the best route found so far to each entry.
const Search = struct {
    scratch: std.mem.Allocator,
    dict: *Dict,
    language: Language = .ja,
    /// The prefix length and variant currently being searched; a
    /// compound part also starts at `source_start`.
    source_len: usize = 0,
    source_start: usize = 0,
    variant_steps: u8 = 0,
    queried: std.StringHashMapUnmanaged([]const Entry) = .empty,
    /// Keyed by the row's `id`. Insertion-ordered, which doesn't matter
    /// -- `lookup` sorts the values afterward.
    best: std.AutoArrayHashMapUnmanaged(i64, Candidate) = .empty,

    fn query(self: *Search, form: []const u8) ![]const Entry {
        if (self.queried.get(form)) |rows| return rows;
        const rows: []const Entry = (try queryTerm(self.scratch, self.dict, form)) orelse &.{};
        try self.queried.put(self.scratch, try self.scratch.dupe(u8, form), rows);
        return rows;
    }

    /// The rows for a form the search reached: `query`, and for Spanish,
    /// when a rule made the form and nothing is spelled that way, the
    /// rows spelled that way but for accents (`queryFolded`). A rule
    /// can't know where the stress mark goes back on: rapidísimo comes
    /// off as "rapido", which is rápido, and cafecito as "cafe".
    fn queryForm(self: *Search, form: Form) ![]const Entry {
        const rows = try self.query(form.text);
        if (rows.len > 0 or form.chain.len == 0 or self.language != .es) return rows;
        return self.queryFolded(form.text);
    }

    /// The rows whose term is `form` but for accents and case (`fold.zig`),
    /// through the index's `search` table. Cached beside `query`'s.
    fn queryFolded(self: *Search, form: []const u8) ![]const Entry {
        const key = try std.mem.concat(self.scratch, u8, &.{ "\x00", form });
        if (self.queried.get(key)) |rows| return rows;
        const folded = try fold_mod.fold(self.scratch, form);
        var rows: std.ArrayList(Entry) = .empty;
        for (try foldEntryIds(self.scratch, self.dict, folded)) |id| {
            const row = (try queryEntry(self.scratch, self.dict, id)) orelse continue;
            if (!std.mem.eql(u8, try fold_mod.fold(self.scratch, row.term), folded)) continue;
            try rows.append(self.scratch, row);
        }
        try self.queried.put(self.scratch, key, rows.items);
        return rows.items;
    }

    /// Deinflects `text` breadth-first, Yomitan's `transform` loop: every
    /// form reached is queried, every row whose class matches the form's
    /// conditions is offered, and every rule whose `conditions_in` matches
    /// is applied to make the next form. Starts from `text` in no
    /// conditions -- nothing is known about the text as written, so every
    /// row and every rule matches it.
    ///
    /// **No depth cap.** A form is identified by its text *and* its
    /// conditions, and each one is expanded once (`visited`): reaching the
    /// same form in the same conditions again, by another chain, can only
    /// be the same depth or deeper -- breadth-first order sees to that --
    /// and leads to exactly the same rows and rules, so it adds nothing.
    /// That alone makes the search finite; `max_chain_rules` is only a
    /// guard against a future rule that grows the text forever.
    ///
    /// Breadth-first also keeps `offer`'s tie rule meaning what it did
    /// under the old depth-first search: between two routes to one entry
    /// at the same depth, the one whose rules come first in
    /// `deinflect_rules` is offered first and kept.
    fn collect(self: *Search, text: []const u8) !void {
        try self.collectWith(text, &.{});
    }

    /// `collect`, with `chain` as the reasons already applied to reach
    /// `text` (a compound part's linking element).
    fn collectWith(self: *Search, text: []const u8, chain: []const []const u8) !void {
        var queue: std.ArrayList(Form) = .empty;
        var visited: std.HashMapUnmanaged(FormKey, void, FormKey.Context, std.hash_map.default_max_load_percentage) = .empty;
        try queue.append(self.scratch, .{ .text = text, .conditions = cond.none, .chain = chain });
        try visited.put(self.scratch, .{ .text = text, .conditions = cond.none }, {});

        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            // A copy, not a pointer: appending below can move the items.
            const form = queue.items[qi];

            for (try self.queryForm(form)) |row| {
                const row_conditions = conditionsForRulesIn(self.language, row.rules);
                if (!conditionsMatch(form.conditions, row_conditions)) continue;
                // A form row (Häuser -> Haus) is a step towards the lemma,
                // not an answer: follow it, in the row's part of speech,
                // so Häuser reaches the noun Haus and not the name.
                if (row.redirects.len > 0) {
                    if (form.chain.len < max_chain_rules) for (row.redirects) |rd| {
                        const gop = try visited.getOrPut(self.scratch, .{ .text = rd.lemma, .conditions = row_conditions });
                        if (gop.found_existing) continue;
                        const next_chain = try self.scratch.alloc([]const u8, form.chain.len + 1);
                        @memcpy(next_chain[0..form.chain.len], form.chain);
                        next_chain[form.chain.len] = if (rd.reason.len > 0) rd.reason else "inflected form";
                        try queue.append(self.scratch, .{ .text = rd.lemma, .conditions = row_conditions, .chain = next_chain });
                    };
                    if (row.glossary.len == 0) continue;
                }
                try self.offer(.{
                    .entry = row,
                    .source_len = self.source_len,
                    .source_start = self.source_start,
                    .variant_steps = self.variant_steps,
                    .exact = std.mem.eql(u8, row.term, form.text),
                    .chain = form.chain,
                });
            }
            if (form.chain.len == max_chain_rules) continue;

            for (rulesFor(self.language)) |rule| {
                if (!conditionsMatch(form.conditions, rule.conditions_in)) continue;
                if (!std.mem.endsWith(u8, form.text, rule.kana_in)) continue;
                if (!std.mem.startsWith(u8, form.text, rule.prefix_in)) continue;
                // A rule stripping both ends must leave something between
                // them. (A suffix rule may take the whole form: した is
                // する's past with nothing before it.)
                if (rule.prefix_in.len > 0 and rule.prefix_in.len + rule.kana_in.len >= form.text.len) continue;
                const stem = form.text[rule.prefix_in.len .. form.text.len - rule.kana_in.len];
                const next = try std.mem.concat(self.scratch, u8, &.{ rule.prefix_out, stem, rule.kana_out });
                // The copula rows have an empty `kana_out`, so a form that
                // is nothing but the ending ("だった" on its own)
                // deinflects to nothing. Querying "" finds no rows and no
                // rule can match it, so this only skips work -- but it
                // makes that explicit rather than leaving it to fall out.
                if (next.len == 0) continue;
                const gop = try visited.getOrPut(self.scratch, .{ .text = next, .conditions = rule.conditions_out });
                if (gop.found_existing) continue;
                const next_chain = try self.scratch.alloc([]const u8, form.chain.len + 1);
                @memcpy(next_chain[0..form.chain.len], form.chain);
                next_chain[form.chain.len] = rule.reason;
                try queue.append(self.scratch, .{ .text = next, .conditions = rule.conditions_out, .chain = next_chain });
            }
        }
    }

    fn offer(self: *Search, c: Candidate) !void {
        const gop = try self.best.getOrPut(self.scratch, c.entry.id);
        if (!gop.found_existing or c.betterRouteThan(gop.value_ptr.*)) gop.value_ptr.* = c;
    }

    /// Whether anything found so far covers exactly the first `len` bytes.
    fn foundSpan(self: *Search, len: usize) bool {
        for (self.best.values()) |c| {
            if (c.source_start == 0 and c.source_len == len) return true;
        }
        return false;
    }

    /// German compounds: `word` (the first word of the text, not in the
    /// dictionary as a whole) split into parts that each are, and every
    /// part's entries offered with the part's span and the reason
    /// "in compound Haus·tür·schlüssel".
    ///
    /// **The split.** Every part but the last is a modifier, looked up
    /// as written, without a linking element (-s-, -es-, -n-, -en-, -er-,
    /// -e-, -ens-, -nen-: Arbeitsamt, Bundestag, Kinderbuch) or with an
    /// ending the compound dropped (Schul-buch is Schule, Schreib-tisch
    /// schreiben). The last part, the head, is looked up like any word,
    /// deinflected, since that's where the compound's own ending is
    /// (Haustürschlüsseln). Of the splits where every part is found, the
    /// one with the fewest parts wins, then the one with the shortest
    /// head, then (within the modifiers, the same way) the shortest last
    /// modifier: Haustür·schlüssel over Haus·türschlüssel, and Arbeits·amt
    /// over Arbeit·samt.
    ///
    /// **The head's part of speech.** The head decides what the compound
    /// is, and German capitalizes every noun, so a word written in lower
    /// case isn't a noun compound: its head must be a verb, adjective or
    /// adverb (himmel·blau, not kläff·ende as Kläffen + Ende). A word
    /// written capitalized may be either, since it can start a sentence.
    ///
    /// **The order.** A part's hits cover up to its own end
    /// (`source_len`), so the longest-source rule ranks the head first,
    /// then the modifiers from right to left: the head decides what the
    /// compound means.
    fn compoundParts(self: *Search, word: []const u8) !void {
        // Codepoint boundaries; letters (and soft hyphens) only.
        var bounds: std.ArrayList(usize) = .empty;
        var i: usize = 0;
        while (i < word.len) {
            const d = lang.decodeAt(word, i);
            if (!lang.isLatinLetter(d.cp) and !lang.isIgnorable(d.cp)) return;
            try bounds.append(self.scratch, i);
            i += d.len;
        }
        try bounds.append(self.scratch, word.len);
        const n = bounds.items.len - 1;
        if (n < 2 * compound_min_part or n > compound_max_codepoints) return;
        const noun_head_allowed = !startsLowerCase(word);

        // Modifier parts: `parts[j]` is the fewest modifiers covering the
        // first `j` codepoints, null when nothing does, and `from[j]`
        // where the last of them starts.
        const parts = try self.scratch.alloc(?u8, n + 1);
        const from = try self.scratch.alloc(usize, n + 1);
        const found = try self.scratch.alloc(?[]const Candidate, n + 1);
        @memset(parts, null);
        @memset(found, null);
        parts[0] = 0;
        var j: usize = compound_min_part;
        while (j + compound_min_part <= n) : (j += 1) {
            var start: usize = 0;
            while (start + compound_min_part <= j) : (start += 1) {
                const before = parts[start] orelse continue;
                // Ascending `start` with `<=`: a tie goes to the shorter
                // last modifier.
                if (parts[j]) |p| if (before + 1 > p) continue;
                const got = try self.partCandidates(word, bounds.items[start], bounds.items[j], .modifier);
                if (got.len == 0) continue;
                parts[j] = before + 1;
                from[j] = start;
                found[j] = got;
            }
        }

        // The head: the shortest one, among the splits with the fewest
        // parts, that is a word.
        var best_parts: usize = std.math.maxInt(usize);
        var head_start: usize = 0;
        var head: []const Candidate = &.{};
        var t: usize = n - compound_min_part;
        while (t >= compound_min_part) : (t -= 1) {
            const modifiers = parts[t] orelse continue;
            if (modifiers + 1 >= best_parts) continue;
            const all = try self.partCandidates(word, bounds.items[t], word.len, .head);
            const got = if (noun_head_allowed) all else try self.notNouns(all);
            if (got.len == 0) continue;
            best_parts = modifiers + 1;
            head_start = t;
            head = got;
        }
        if (head.len == 0) return;

        // The parts' starts, left to right, for the label.
        var starts: std.ArrayList(usize) = .empty;
        var at = head_start;
        while (at > 0) : (at = from[at]) try starts.append(self.scratch, at);
        std.mem.reverse(usize, starts.items);
        var label: std.ArrayList(u8) = .empty;
        try label.appendSlice(self.scratch, "in compound ");
        var prev: usize = 0;
        for (starts.items) |s| {
            try label.appendSlice(self.scratch, word[bounds.items[prev]..bounds.items[s]]);
            try label.appendSlice(self.scratch, "\u{00B7}");
            prev = s;
        }
        try label.appendSlice(self.scratch, word[bounds.items[prev]..]);

        try self.offerPart(head, label.items);
        at = head_start;
        while (at > 0) : (at = from[at]) try self.offerPart(found[at].?, label.items);
    }

    /// The `candidates` that are a verb, adjective or adverb: what can
    /// head a compound written in lower case. A noun, a name and an
    /// untagged row can't. Owned by the scratch.
    fn notNouns(self: *Search, candidates: []const Candidate) ![]const Candidate {
        const allowed = cond.pos_v.unionWith(cond.pos_adj).unionWith(cond.pos_adv);
        var out: std.ArrayList(Candidate) = .empty;
        for (candidates) |c| {
            const conditions = conditionsForRulesIn(self.language, c.entry.rules);
            if (conditions.intersectWith(allowed).count() == 0) continue;
            try out.append(self.scratch, c);
        }
        return out.items;
    }

    /// `candidates` offered with `label` as their outermost reason.
    fn offerPart(self: *Search, candidates: []const Candidate, label: []const u8) !void {
        for (candidates) |c| {
            var part = c;
            const chain = try self.scratch.alloc([]const u8, c.chain.len + 1);
            chain[0] = label;
            @memcpy(chain[1..], c.chain);
            part.chain = chain;
            try self.offer(part);
        }
    }

    const PartKind = enum { modifier, head };

    /// What `word[start..end]` is found as, as one part of a compound,
    /// searched apart from the lookup's own results. A head is looked up
    /// like a word; a modifier also with its linking element off or its
    /// dropped ending back on (`compound_links`). Owned by the scratch.
    fn partCandidates(self: *Search, word: []const u8, start: usize, end: usize, kind: PartKind) ![]const Candidate {
        var sub: Search = .{
            .scratch = self.scratch,
            .dict = self.dict,
            .language = self.language,
            .source_start = start,
            .source_len = end,
            // One query cache for every part tried: the same forms come
            // up again for overlapping parts.
            .queried = self.queried,
        };
        defer self.queried = sub.queried;
        const part = word[start..end];
        // A capitalized compound's later parts are lower case only because
        // they're inside it: there, the capitalized spelling (Deckel) is
        // the one as written, and the lower-case one (deckel, of deckeln)
        // the step away.
        const capitalized_inside = start > 0 and !startsLowerCase(word);
        for (try latin.variants(self.scratch, self.language, part)) |v| {
            sub.variant_steps = v.steps;
            if (capitalized_inside) sub.variant_steps = if (startsLowerCase(v.text)) 1 else 0;
            try sub.collect(v.text);
            if (kind == .head) continue;
            for (compound_links) |link| {
                if (link.strip.len > 0) {
                    if (!std.mem.endsWith(u8, v.text, link.strip)) continue;
                    // What's left must be a part on its own: "Id" isn't
                    // "Ide" with a linking -e-.
                    const left = v.text[0 .. v.text.len - link.strip.len];
                    if ((std.unicode.utf8CountCodepoints(left) catch left.len) < compound_min_part) continue;
                }
                const stem = v.text[0 .. v.text.len - link.strip.len];
                const form = try std.mem.concat(self.scratch, u8, &.{ stem, link.add });
                const chain = try self.scratch.alloc([]const u8, 1);
                chain[0] = link.reason;
                try sub.collectWith(form, chain);
            }
        }

        // Only plausible routes: a short part is a word as written, and a
        // longer one takes few steps to reach. Anything more is how
        // "beeideter" came out as bee·ide·ter, "ter" a subjunctive of
        // amtshandeln declined.
        const length = std.unicode.utf8CountCodepoints(part) catch part.len;
        const most = maxPartSteps(kind, length);
        var plausible: std.ArrayList(Candidate) = .empty;
        for (sub.best.values()) |c| {
            if (c.chain.len <= most) try plausible.append(self.scratch, c);
        }
        return plausible.items;
    }

    /// How many steps (deinflection rules, form rows, a linking element)
    /// a compound's part of `length` codepoints may take to reach a
    /// dictionary word. A part of `compound_min_part` takes none: three
    /// letters deinflected or stripped are too often some other word's
    /// stray form. A modifier is a bare stem, so one step (its linking
    /// element, or a plural form like Kinder-) at most; the head carries
    /// the compound's own ending, so two once it's long enough to (a
    /// participle declined, as in "laut·kläffende").
    fn maxPartSteps(kind: PartKind, length: usize) usize {
        if (length <= compound_min_part) return 0;
        return switch (kind) {
            .modifier => 1,
            .head => if (length <= compound_min_part + 1) 1 else 2,
        };
    }

    /// The last resort for a German word nothing was found for: the
    /// dictionary's words that start with its stem (`germanStem`), up to
    /// `max_stem_guesses`, shortest first, each offered as covering the
    /// whole word with "same stem beeid-" as the reason. A form row's
    /// lemma stands in for it.
    fn sameStem(self: *Search, word: []const u8) !void {
        const stem = (try germanStem(self.scratch, word)) orelse return;
        const reason = try std.fmt.allocPrint(self.scratch, "same stem {s}-", .{stem});
        const chain = try self.scratch.alloc([]const u8, 1);
        chain[0] = reason;
        for (try stemEntries(self.scratch, self.dict, stem, max_stem_guesses)) |entry| {
            try self.offer(.{
                .entry = entry,
                .source_len = word.len,
                // Below anything found another way.
                .variant_steps = std.math.maxInt(u8),
                .exact = false,
                .chain = chain,
            });
        }
    }

    /// German's separated prefix: when the clause the first word of
    /// `text` (ending at `word_end`) starts ends with a separable prefix
    /// ("Er fängt morgen an"), every verb the word was found as is tried
    /// with the prefix in front (fangen -> anfangen). A hit covers the
    /// text through the prefix, so it outranks the bare verb by the
    /// longest-source rule, the way Yomitan's own rule for it does.
    fn separatedPrefix(self: *Search, text: []const u8, word_end: usize) !void {
        const particle = clauseLastWord(text, word_end) orelse return;
        var lower_buf: [32]u8 = undefined;
        if (particle.end - particle.start > lower_buf.len) return;
        const word = std.ascii.lowerString(&lower_buf, text[particle.start..particle.end]);
        const prefix = for (latin_rules.german_separable_prefixes) |p| {
            if (std.mem.eql(u8, p, word)) break p;
        } else return;

        // A snapshot: offering below adds to `best`.
        const found = try self.scratch.dupe(Candidate, self.best.values());
        for (found) |c| {
            if (c.source_len != word_end) continue;
            if (!conditionsForRulesIn(.de, c.entry.rules).contains(.pos_v)) continue;
            const compound = try std.mem.concat(self.scratch, u8, &.{ prefix, c.entry.term });
            for (try self.query(compound)) |row| {
                if (row.redirects.len > 0 and row.glossary.len == 0) continue;
                if (!conditionsForRulesIn(.de, row.rules).contains(.pos_v)) continue;
                const chain = try self.scratch.alloc([]const u8, c.chain.len + 1);
                chain[0] = "separated prefix";
                @memcpy(chain[1..], c.chain);
                try self.offer(.{
                    .entry = row,
                    .source_len = particle.end,
                    .variant_steps = c.variant_steps,
                    .exact = false,
                    .chain = chain,
                });
            }
        }
    }
};

/// How many guesses `Search.sameStem` offers.
const max_stem_guesses: usize = 6;

/// The shortest stem `germanStem` returns, in codepoints: shorter ones
/// start too many unrelated words.
const min_stem_codepoints: usize = 4;

/// German inflectional endings, longest first, that `germanStem` takes
/// off: adjective endings on a participle (-eter, -ender), the verb's own
/// (-et, -en, -st), and the adjective's and noun's (-er, -es, -e).
const german_stem_endings = [_][]const u8{
    "enden", "ender", "endes", "endem", "ende", "eten", "eter", "etes", "etem", "ete", "end",
    "est",   "ten",   "ter",   "tes",   "tem",  "et",   "te",   "en",   "er",   "es",  "em",
    "st",    "e",     "t",     "n",     "s",
};

/// `word` in lower case with its inflectional ending off
/// (`german_stem_endings`): "beeideter", "beeidet" and "beeiden" are all
/// "beeid". Null when what's left is shorter than `min_stem_codepoints`,
/// or `word` has anything but letters. Owned by `a`.
pub fn germanStem(a: std.mem.Allocator, word: []const u8) !?[]const u8 {
    var lower: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < word.len) {
        const d = lang.decodeAt(word, i);
        i += d.len;
        if (lang.isIgnorable(d.cp)) continue;
        if (!lang.isLatinLetter(d.cp)) return null;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(lang.foldCase(d.cp), &buf) catch return null;
        try lower.appendSlice(a, buf[0..n]);
    }
    const ending = for (german_stem_endings) |e| {
        if (std.mem.endsWith(u8, lower.items, e)) break e;
    } else "";
    const stem = lower.items[0 .. lower.items.len - ending.len];
    if ((std.unicode.utf8CountCodepoints(stem) catch 0) < min_stem_codepoints) return null;
    return stem;
}

/// Up to `limit` lemmas whose spelling starts with `stem` (folded), the
/// shortest spellings first; a form row (beeidigt) gives its lemma
/// (beeidigen). Entries owned by `a`.
fn stemEntries(a: std.mem.Allocator, dict: *Dict, stem: []const u8, limit: usize) ![]const Entry {
    const index = try loadFoldIndex(dict);
    const folded = try fold_mod.fold(a, stem);
    var seen: std.AutoArrayHashMapUnmanaged(i64, Entry) = .empty;
    // Spellings, not entries: one lemma has many forms under its stem.
    for (try fuzzy.prefixMatches(a, index, folded, limit * 16)) |spelling| {
        if (seen.count() >= limit) break;
        for (try foldEntryIds(a, dict, index.get(spelling))) |id| {
            const row = (try queryEntry(a, dict, id)) orelse continue;
            if (row.redirects.len == 0) {
                if (row.glossary.len > 0) try seen.put(a, row.id, row);
                continue;
            }
            for (row.redirects) |rd| {
                const lemmas = (try queryTerm(a, dict, rd.lemma)) orelse continue;
                for (lemmas) |lemma| {
                    if (lemma.redirects.len > 0 or lemma.glossary.len == 0) continue;
                    if (!std.mem.eql(u8, lemma.term, rd.lemma)) continue;
                    try seen.put(a, lemma.id, lemma);
                }
            }
        }
    }
    const out = seen.values();
    return out[0..@min(out.len, limit)];
}

/// Whether `word`'s first letter is lower case.
fn startsLowerCase(word: []const u8) bool {
    if (word.len == 0) return false;
    const cp = lang.decodeAt(word, 0).cp;
    return lang.upperCase(cp) != cp;
}

/// The shortest part of a German compound `Search.compoundParts` splits
/// off, in codepoints: "Amt", "Tür" and "Eis" are words, but most
/// two-letter strings are some pronoun or abbreviation.
const compound_min_part: usize = 3;

/// The longest word `Search.compoundParts` tries to split, in codepoints.
const compound_max_codepoints: usize = 40;

/// A modifier's linking element taken off (`strip`) or the ending the
/// compound dropped put back (`add`), with the reason shown for it.
const CompoundLink = struct { strip: []const u8 = "", add: []const u8 = "", reason: []const u8 };

const compound_links = [_]CompoundLink{
    .{ .strip = "ens", .reason = "linking -ens-" },
    .{ .strip = "nen", .reason = "linking -nen-" },
    .{ .strip = "es", .reason = "linking -es-" },
    .{ .strip = "en", .reason = "linking -en-" },
    .{ .strip = "er", .reason = "linking -er-" },
    .{ .strip = "s", .reason = "linking -s-" },
    .{ .strip = "n", .reason = "linking -n-" },
    .{ .strip = "e", .reason = "linking -e-" },
    .{ .add = "e", .reason = "compound stem" },
    .{ .add = "en", .reason = "compound stem" },
    .{ .add = "n", .reason = "compound stem" },
};

/// The last word before the end of the clause that starts at `from`, as
/// a byte range of `text`, or null when the clause has no word after the
/// one at its start. The clause ends at sentence punctuation, a comma,
/// a colon or semicolon, a dash, or the end of `text`.
const Span = struct { start: usize, end: usize };

fn clauseLastWord(text: []const u8, from: usize) ?Span {
    var i = from;
    var last: ?Span = null;
    while (i < text.len) {
        const d = lang.decodeAt(text, i);
        switch (d.cp) {
            '.', '!', '?', ',', ';', ':', 0x2013, 0x2014, 0x2026 => break,
            else => {},
        }
        if (lang.isLatinLetter(d.cp)) {
            const start = i;
            while (i < text.len) {
                const w = lang.decodeAt(text, i);
                if (!lang.isLatinLetter(w.cp) and !lang.isIgnorable(w.cp)) break;
                i += w.len;
            }
            last = .{ .start = start, .end = i };
            continue;
        }
        i += d.len;
    }
    return last;
}

/// One form in `Search.collect`'s queue: the text, what it could
/// grammatically be, and the rule reasons that produced it, outermost
/// first.
const Form = struct {
    text: []const u8,
    conditions: Conditions,
    chain: []const []const u8,
};

/// What makes two `Form`s the same for `Search.collect`'s visited set --
/// the chain that got there does not.
const FormKey = struct {
    text: []const u8,
    conditions: Conditions,

    const Context = struct {
        pub fn hash(_: Context, k: FormKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.text);
            h.update(std.mem.asBytes(&k.conditions.bits.mask));
            return h.final();
        }

        pub fn eql(_: Context, a: FormKey, b: FormKey) bool {
            return a.conditions.eql(b.conditions) and std.mem.eql(u8, a.text, b.text);
        }
    };
};

/// Joins `chain`'s reasons into one display string, innermost reason
/// first (the reverse of `chain`'s own outermost-first accumulation
/// order): "食べさせない" strips the outer negative first, landing on the
/// causative form "食べさせる", which the causative rule then reduces to
/// "食べる" -- `chain = .{"negative", "causative"}`, shown as
/// "causative, negative". Never called with an empty `chain`.
fn joinChainReasons(alloc: std.mem.Allocator, chain: []const []const u8) ![]const u8 {
    var reversed: [max_chain_rules][]const u8 = undefined;
    for (chain, 0..) |r, idx| reversed[chain.len - 1 - idx] = r;
    return std.mem.join(alloc, ", ", reversed[0..chain.len]);
}

fn dupeEntry(alloc: std.mem.Allocator, e: Entry) !Entry {
    const term = try alloc.dupe(u8, e.term);
    errdefer alloc.free(term);
    const reading = try alloc.dupe(u8, e.reading);
    errdefer alloc.free(reading);
    const rules = try alloc.dupe(u8, e.rules);
    errdefer alloc.free(rules);
    var glossary: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (glossary.items) |g| alloc.free(g);
        glossary.deinit(alloc);
    }
    for (e.glossary) |g| try glossary.append(alloc, try alloc.dupe(u8, g));
    var sense_tags: std.ArrayList([]const Tag) = .empty;
    errdefer {
        for (sense_tags.items) |st| freeTags(alloc, st);
        sense_tags.deinit(alloc);
    }
    for (e.sense_tags) |st| try sense_tags.append(alloc, try dupeTags(alloc, st));
    const tags = try dupeTags(alloc, e.tags);
    errdefer freeTags(alloc, tags);
    const owned_glossary = try glossary.toOwnedSlice(alloc);
    errdefer {
        for (owned_glossary) |g| alloc.free(g);
        alloc.free(owned_glossary);
    }
    const headline = try alloc.dupe(u8, e.headline);
    errdefer alloc.free(headline);
    // Redirects are followed by `lookup`, never handed out: a copy needs
    // none, and an empty slice is what `deinit` expects to free.
    const redirects = try alloc.alloc(Redirect, 0);
    errdefer alloc.free(redirects);
    return .{
        .headline = headline,
        .redirects = redirects,
        .id = e.id,
        .term = term,
        .reading = reading,
        .rules = rules,
        .glossary = owned_glossary,
        .sense_tags = try sense_tags.toOwnedSlice(alloc),
        .tags = tags,
        .sequence = e.sequence,
        .score = e.score,
    };
}

fn dupeTags(alloc: std.mem.Allocator, tags: []const Tag) ![]const Tag {
    var out: std.ArrayList(Tag) = .empty;
    errdefer {
        for (out.items) |t| t.deinit(alloc);
        out.deinit(alloc);
    }
    for (tags) |t| try out.append(alloc, try t.dupe(alloc));
    return out.toOwnedSlice(alloc);
}

/// Every entry whose `term` or `reading` is exactly `term`, or null when
/// there are none. Reuses (and always resets) `dict.lookup_stmt`.
fn queryTerm(alloc: std.mem.Allocator, dict: *Dict, term: []const u8) !?[]Entry {
    dict.lookup_stmt.reset();
    try dict.lookup_stmt.bindText(1, term);

    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| e.deinit(alloc);
        out.deinit(alloc);
    }
    while (try dict.lookup_stmt.step()) {
        try out.append(alloc, try readEntryRow(alloc, dict, dict.lookup_stmt));
    }
    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    return try out.toOwnedSlice(alloc);
}

/// The `entries` row `stmt` is on, its columns in `lookup_sql`'s order.
fn readEntryRow(alloc: std.mem.Allocator, dict: *Dict, stmt: sqlite.Stmt) !Entry {
    const glossary = try splitGlossary(alloc, stmt.columnText(4));
    return .{
        .id = stmt.columnInt64(0),
        .term = try alloc.dupe(u8, stmt.columnText(1)),
        .reading = try alloc.dupe(u8, stmt.columnText(2)),
        .rules = try alloc.dupe(u8, stmt.columnText(3)),
        .glossary = glossary,
        .sense_tags = try decodeSenseTags(alloc, stmt.columnText(7), glossary.len),
        .tags = try resolveTags(alloc, dict, stmt.columnText(8)),
        .sequence = stmt.columnInt64(5),
        .score = stmt.columnInt64(6),
        .headline = try alloc.dupe(u8, stmt.columnText(9)),
        .redirects = try decodeRedirects(alloc, stmt.columnText(10)),
    };
}

/// The entry with row id `id`, or null. Reuses `dict.entry_stmt`.
fn queryEntry(alloc: std.mem.Allocator, dict: *Dict, id: i64) !?Entry {
    dict.entry_stmt.reset();
    try dict.entry_stmt.bindInt64(1, id);
    if (!try dict.entry_stmt.step()) return null;
    return try readEntryRow(alloc, dict, dict.entry_stmt);
}

/// The `redirects` column: one item per redirect, joined by
/// `glossary_sep`, each item's lemma, reason and extra joined by
/// `redirect_field_sep`.
const redirect_field_sep: u8 = 0x1E;

fn encodeRedirects(a: std.mem.Allocator, redirects: []const Redirect) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (redirects, 0..) |rd, i| {
        if (i > 0) try out.append(a, glossary_sep);
        try out.appendSlice(a, rd.lemma);
        try out.append(a, redirect_field_sep);
        try out.appendSlice(a, rd.reason);
        try out.append(a, redirect_field_sep);
        try out.appendSlice(a, rd.extra);
    }
    return out.toOwnedSlice(a);
}

fn decodeRedirects(alloc: std.mem.Allocator, blob: []const u8) ![]const Redirect {
    var out: std.ArrayList(Redirect) = .empty;
    errdefer {
        for (out.items) |rd| {
            alloc.free(rd.lemma);
            alloc.free(rd.reason);
            alloc.free(rd.extra);
        }
        out.deinit(alloc);
    }
    if (blob.len == 0) return out.toOwnedSlice(alloc);
    var items = std.mem.splitScalar(u8, blob, glossary_sep);
    while (items.next()) |item| {
        var fields = std.mem.splitScalar(u8, item, redirect_field_sep);
        const lemma = fields.next() orelse continue;
        const reason = fields.next() orelse "";
        const extra = fields.next() orelse "";
        const l = try alloc.dupe(u8, lemma);
        errdefer alloc.free(l);
        const why = try alloc.dupe(u8, reason);
        errdefer alloc.free(why);
        const x = try alloc.dupe(u8, extra);
        errdefer alloc.free(x);
        try out.append(alloc, .{ .lemma = l, .reason = why, .extra = x });
    }
    return out.toOwnedSlice(alloc);
}

/// The delimiter joining a row's flattened glossary strings into the
/// `entries.glossary` column -- ASCII unit separator, which no flattened
/// English/Japanese definition text will ever contain.
const glossary_sep: u8 = 0x1F;

fn joinGlossary(a: std.mem.Allocator, items: []const []const u8) std.mem.Allocator.Error![]const u8 {
    var buf: [1]u8 = .{glossary_sep};
    return std.mem.join(a, buf[0..], items);
}

fn splitGlossary(a: std.mem.Allocator, blob: []const u8) std.mem.Allocator.Error![]const []const u8 {
    if (blob.len == 0) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, blob, glossary_sep);
    while (it.next()) |part| try out.append(a, try a.dupe(u8, part));
    return out.toOwnedSlice(a);
}

// `entries.sense_tags` is one record per sense, in glossary order, each a
// list of tags, each a label and a category -- three nested ASCII
// separators, for the same reason `glossary_sep` is one. A row with no
// sense tags at all stores "" rather than a run of empty records.
const sense_sep: u8 = 0x1E;
const tag_sep: u8 = 0x1F;
const field_sep: u8 = 0x1D;

fn encodeSenseTags(a: std.mem.Allocator, sense_tags: []const []const Tag) std.mem.Allocator.Error![]const u8 {
    var any = false;
    for (sense_tags) |st| any = any or st.len > 0;
    if (!any) return "";
    var buf: std.ArrayList(u8) = .empty;
    for (sense_tags, 0..) |st, si| {
        if (si > 0) try buf.append(a, sense_sep);
        for (st, 0..) |t, ti| {
            if (ti > 0) try buf.append(a, tag_sep);
            try buf.appendSlice(a, t.label);
            try buf.append(a, field_sep);
            try buf.appendSlice(a, t.category);
        }
    }
    return buf.toOwnedSlice(a);
}

/// `encodeSenseTags` undone, always exactly `senses` records long -- the
/// glossary's length -- so `Entry.sense_tags` can be indexed alongside
/// `Entry.glossary` without a bounds check.
fn decodeSenseTags(alloc: std.mem.Allocator, blob: []const u8, senses: usize) ![]const []const Tag {
    const out = try alloc.alloc([]const Tag, senses);
    for (out) |*st| st.* = &.{};
    errdefer {
        for (out) |st| freeTags(alloc, st);
        alloc.free(out);
    }
    if (blob.len == 0) return out;
    var records = std.mem.splitScalar(u8, blob, sense_sep);
    var si: usize = 0;
    while (records.next()) |record| : (si += 1) {
        if (si >= senses) break;
        if (record.len == 0) continue;
        var tags: std.ArrayList(Tag) = .empty;
        errdefer {
            for (tags.items) |t| t.deinit(alloc);
            tags.deinit(alloc);
        }
        var it = std.mem.splitScalar(u8, record, tag_sep);
        while (it.next()) |field| {
            const cut = std.mem.indexOfScalar(u8, field, field_sep) orelse field.len;
            const tag = try (Tag{
                .label = field[0..cut],
                .category = if (cut < field.len) field[cut + 1 ..] else "",
            }).dupe(alloc);
            errdefer tag.deinit(alloc);
            try tags.append(alloc, tag);
        }
        out[si] = try tags.toOwnedSlice(alloc);
    }
    return out;
}

/// The headword tag names stored for a row (space-separated, as the term
/// bank gives them), each looked up in `tags`, sorted by the bank's
/// `order` and then name the way Yomitan sorts them. A name the bank
/// doesn't list still shows, as a bare label.
fn resolveTags(alloc: std.mem.Allocator, dict: *Dict, names: []const u8) ![]const Tag {
    const Resolved = struct { tag: Tag, order: i64 };
    var found: std.ArrayList(Resolved) = .empty;
    defer found.deinit(alloc);
    errdefer for (found.items) |r| r.tag.deinit(alloc);

    var it = std.mem.tokenizeScalar(u8, names, ' ');
    while (it.next()) |name| {
        dict.tag_stmt.reset();
        try dict.tag_stmt.bindText(1, name);
        var tag: Tag = .{ .label = name };
        var order: i64 = 0;
        if (try dict.tag_stmt.step()) {
            tag.category = dict.tag_stmt.columnText(0);
            tag.notes = dict.tag_stmt.columnText(1);
            order = dict.tag_stmt.columnInt64(2);
        }
        const owned = try tag.dupe(alloc);
        errdefer owned.deinit(alloc);
        try found.append(alloc, .{ .tag = owned, .order = order });
    }
    dict.tag_stmt.reset();

    std.mem.sort(Resolved, found.items, {}, struct {
        fn before(_: void, a: Resolved, b: Resolved) bool {
            if (a.order != b.order) return a.order < b.order;
            return std.mem.lessThan(u8, a.tag.label, b.tag.label);
        }
    }.before);
    const out = try alloc.alloc(Tag, found.items.len);
    for (found.items, out) |r, *t| t.* = r.tag;
    return out;
}

/// A term bank row's `definitionTags` and `termTags` as one space-separated
/// list, duplicates dropped -- both are drawn on the headword. Tag names
/// never contain a plain space: Jitendex writes "old kanji form" with
/// no-break spaces precisely so a space-split keeps it whole.
fn joinRowTags(a: std.mem.Allocator, definition_tags: []const u8, term_tags: []const u8) std.mem.Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ definition_tags, term_tags }) |list| {
        var it = std.mem.tokenizeScalar(u8, list, ' ');
        while (it.next()) |name| {
            var seen = false;
            var have = std.mem.tokenizeScalar(u8, buf.items, ' ');
            while (have.next()) |h| seen = seen or std.mem.eql(u8, h, name);
            if (seen) continue;
            if (buf.items.len > 0) try buf.append(a, ' ');
            try buf.appendSlice(a, name);
        }
    }
    return buf.toOwnedSlice(a);
}

/// Parses one `term_bank_N.json`'s rows and inserts each into `entries`
/// via `insert_stmt` (`insert_sql`, already prepared by the caller). Returns how many rows were actually inserted -- `Builder`
/// uses it to run a "N terms indexed" counter while building. Same
/// drop-don't-fail error policy as the parse this replaced: a row that
/// doesn't fit the shape, or that SQLite itself rejects, is dropped,
/// never a reason to fail the whole file.
///
/// `scratch_backing` backs a fresh arena that holds the `std.json.Value`
/// parse tree and nothing else; it's destroyed before this returns. See
/// the module doc comment for why that split exists.
fn insertTermBank(
    insert_stmt: sqlite.Stmt,
    fold_stmt: sqlite.Stmt,
    db: *sqlite.Db,
    scratch_backing: std.mem.Allocator,
    json: []const u8,
) std.mem.Allocator.Error!usize {
    var scratch: std.heap.ArenaAllocator = .init(scratch_backing);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, sa, json, .{}) catch return 0;
    const rows = switch (parsed.value) {
        .array => |arr| arr,
        else => return 0,
    };
    var inserted: usize = 0;
    for (rows.items) |row_val| {
        const row = switch (row_val) {
            .array => |r| r,
            else => continue,
        };
        // `[term, reading, definitionTags, rules, score, glossary, sequence, termTags]`.
        if (row.items.len < 8) continue;
        const term = jsonString(row.items[0]) orelse continue;
        const glossary = try parseGlossary(sa, row.items[5]);
        // An empty reading means "reads as written" -- stored as the term
        // itself, the same as Yomitan's importer, so the `reading` index
        // covers kana-only headwords too.
        const reading = jsonString(row.items[1]) orelse "";

        const stored_reading = if (reading.len == 0) term else reading;
        insertRow(insert_stmt, .{
            .term = term,
            .reading = stored_reading,
            .rules = jsonString(row.items[3]) orelse "",
            .glossary = try joinGlossary(sa, glossary.senses),
            .sequence = jsonInt(row.items[6]) orelse 0,
            .score = jsonInt(row.items[4]) orelse 0,
            .sense_tags = try encodeSenseTags(sa, glossary.tags),
            .tags = try joinRowTags(sa, jsonString(row.items[2]) orelse "", jsonString(row.items[7]) orelse ""),
            .headline = glossary.headline,
            .redirects = try encodeRedirects(sa, glossary.redirects),
        }) catch {
            insert_stmt.reset();
            continue;
        };
        insert_stmt.reset();
        inserted += 1;
        // A row without its folds is only missing from `search`: kept.
        insertFolds(fold_stmt, sa, db.lastInsertRowid(), term, stored_reading) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }
    return inserted;
}

/// One `entries` row, already flattened into its column values.
const Row = struct {
    term: []const u8,
    reading: []const u8,
    rules: []const u8,
    glossary: []const u8,
    sequence: i64,
    score: i64,
    sense_tags: []const u8,
    tags: []const u8,
    headline: []const u8 = "",
    redirects: []const u8 = "",
};

fn insertRow(stmt: sqlite.Stmt, row: Row) sqlite.Error!void {
    try stmt.bindText(1, row.term);
    try stmt.bindText(2, row.reading);
    try stmt.bindText(3, row.rules);
    try stmt.bindText(4, row.glossary);
    try stmt.bindInt64(5, row.sequence);
    try stmt.bindInt64(6, row.score);
    try stmt.bindText(7, row.sense_tags);
    try stmt.bindText(8, row.tags);
    try stmt.bindText(9, row.headline);
    try stmt.bindText(10, row.redirects);
    _ = try stmt.step();
}

/// Parses one `tag_bank_N.json` -- rows of `[name, category, order, notes,
/// score]` -- into `tags`, returning how many landed. Same drop-don't-fail
/// policy as `insertTermBank`; a later bank's row for a name replaces an
/// earlier one's.
fn insertTagBank(
    insert_stmt: sqlite.Stmt,
    scratch_backing: std.mem.Allocator,
    json: []const u8,
) std.mem.Allocator.Error!usize {
    var scratch: std.heap.ArenaAllocator = .init(scratch_backing);
    defer scratch.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, scratch.allocator(), json, .{}) catch return 0;
    const rows = switch (parsed.value) {
        .array => |arr| arr,
        else => return 0,
    };
    var inserted: usize = 0;
    for (rows.items) |row_val| {
        const row = switch (row_val) {
            .array => |r| r,
            else => continue,
        };
        if (row.items.len < 4) continue;
        const name = jsonString(row.items[0]) orelse continue;
        const ok = blk: {
            insert_stmt.bindText(1, name) catch break :blk false;
            insert_stmt.bindText(2, jsonString(row.items[1]) orelse "") catch break :blk false;
            insert_stmt.bindInt64(3, jsonInt(row.items[2]) orelse 0) catch break :blk false;
            insert_stmt.bindText(4, jsonString(row.items[3]) orelse "") catch break :blk false;
            _ = insert_stmt.step() catch break :blk false;
            break :blk true;
        };
        insert_stmt.reset();
        if (ok) inserted += 1;
    }
    return inserted;
}

/// Parses one `term_meta_bank_N.json` and inserts its **frequency** rows,
/// returning how many landed. Same drop-don't-fail policy and same
/// per-file scratch arena as `insertTermBank`.
///
/// A meta row is `[term, type, data]` where `type` is "freq", "pitch" or
/// "ipa"; only "freq" is kept, since pitch accent is display-only and this
/// module has nowhere to show it yet.
///
/// `data` has five shapes in the wild, all of which appear in the
/// frequency lists Yomitan users install, and `parseFrequency` folds them
/// into one `(reading, value, display)` triple:
///
/// ```
/// 12                                              -- a bare number
/// "12"                                            -- the same, as text
/// { "value": 12, "displayValue": "12㋕" }          -- a display override
/// { "reading": "にほん", "frequency": 12 }         -- reading-specific
/// { "reading": "にほん",
///   "frequency": { "value": 12, "displayValue": "12" } }
/// ```
///
/// A reading-specific row only applies to that reading; a row without one
/// applies to any reading of the term, and is stored with an empty
/// `reading` to say so. That is the distinction `frequencyFor` then uses.
fn insertTermMetaBank(
    insert_stmt: sqlite.Stmt,
    scratch_backing: std.mem.Allocator,
    json: []const u8,
) std.mem.Allocator.Error!usize {
    var scratch: std.heap.ArenaAllocator = .init(scratch_backing);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, sa, json, .{}) catch return 0;
    const rows = switch (parsed.value) {
        .array => |arr| arr,
        else => return 0,
    };
    var inserted: usize = 0;
    for (rows.items) |row_val| {
        const row = switch (row_val) {
            .array => |r| r,
            else => continue,
        };
        if (row.items.len < 3) continue;
        const term = jsonString(row.items[0]) orelse continue;
        const kind = jsonString(row.items[1]) orelse continue;
        if (!std.mem.eql(u8, kind, "freq")) continue;
        const freq = parseFrequency(row.items[2]) orelse continue;

        insertMetaRow(insert_stmt, term, freq.reading, freq.value, freq.display) catch {
            insert_stmt.reset();
            continue;
        };
        insert_stmt.reset();
        inserted += 1;
    }
    return inserted;
}

/// One frequency row as it came out of a `term_meta_bank` file, before it
/// is bound to the insert. `reading` is empty when the row applies to any
/// reading; `display` is empty when the number speaks for itself.
const ParsedFrequency = struct {
    reading: []const u8 = "",
    value: i64,
    display: []const u8 = "",
};

/// Folds every `data` shape listed on `insertTermMetaBank` into one
/// triple, or null when there is no usable number in there at all.
///
/// The string form is parsed rather than stored as text: a frequency has
/// to be ordered against other frequencies, and a list that writes its
/// numbers as strings is otherwise indistinguishable from one that writes
/// them as numbers. Text that isn't a number keeps its display value and
/// is dropped from ranking, which is the honest outcome -- "㋕" is a
/// label, not a rank.
fn parseFrequency(v: std.json.Value) ?ParsedFrequency {
    switch (v) {
        .integer => |n| return .{ .value = n },
        .float => |f| return .{ .value = @intFromFloat(f) },
        .string => |t| return .{
            .value = std.fmt.parseInt(i64, t, 10) catch return null,
            .display = t,
        },
        .object => |obj| {
            // Reading-specific: recurse on the inner `frequency`, which is
            // itself any of the non-object shapes or the value/displayValue
            // object.
            if (obj.get("frequency")) |inner| {
                var got = parseFrequency(inner) orelse return null;
                got.reading = jsonString(obj.get("reading") orelse .null) orelse "";
                return got;
            }
            const value = obj.get("value") orelse return null;
            var got = parseFrequency(value) orelse return null;
            if (jsonString(obj.get("displayValue") orelse .null)) |d| got.display = d;
            got.reading = jsonString(obj.get("reading") orelse .null) orelse got.reading;
            return got;
        },
        else => return null,
    }
}

fn insertMetaRow(
    stmt: sqlite.Stmt,
    term: []const u8,
    reading: []const u8,
    frequency: i64,
    display: []const u8,
) sqlite.Error!void {
    try stmt.bindText(1, term);
    try stmt.bindText(2, reading);
    try stmt.bindInt64(3, frequency);
    try stmt.bindText(4, display);
    _ = try stmt.step();
}

/// Reads `index.json`'s `title` into `out`, replacing whatever was there.
/// Leaves `out` untouched if the JSON doesn't parse or has no title.
fn readTitleInto(
    scratch_backing: std.mem.Allocator,
    out: *std.ArrayList(u8),
    out_alloc: std.mem.Allocator,
    json: []const u8,
) std.mem.Allocator.Error!void {
    var scratch: std.heap.ArenaAllocator = .init(scratch_backing);
    defer scratch.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, scratch.allocator(), json, .{}) catch return;
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return,
    };
    const t = jsonString(obj.get("title") orelse return) orelse return;
    out.clearRetainingCapacity();
    try out.appendSlice(out_alloc, t);
}

fn jsonString(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonInt(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(@round(f)),
        else => null,
    };
}

/// Flattens one entry's glossary to plain text, one string per sense. A
/// v3 term bank's glossary items are plain strings, one sense each.
/// Jitendex and other structured-content dictionaries nest tagged
/// objects instead -- `{"tag": "...", "content": [...]}` -- and mark each
/// sense's glosses as a list with `data.content = "glossary"`; each such
/// list becomes one string, its items joined with "; ". Everything
/// around the lists (part-of-speech badges, notes, example sentences,
/// the forms table, the JMdict credit) is left out: the lookup panel and
/// an Anki card's Meaning both want what the word means, and the rest
/// flattened into one line read as noise ("exp kana everybody ... 正 しょう
/// 直 じき ... JMdict | Tatoeba").
///
/// A structured entry with no glossary lists falls back to every text
/// leaf in document order, minus the same badges, ruby readings and
/// credit (`flattenText`).
///
/// The badges left out of the text are not thrown away: each tag span
/// met on the way is held until the next glossary list and becomes that
/// sense's tags. Jitendex puts a sense group's part of speech before its
/// `ol` of senses and a sense's own `uk`/field/dialect before that
/// sense's list, so document order hands each tag to the right sense.
fn parseGlossary(a: std.mem.Allocator, v: std.json.Value) std.mem.Allocator.Error!Glossary {
    const arr = switch (v) {
        .array => |arr| arr,
        else => return .{},
    };
    var g: GlossaryBuilder = .{};
    for (arr.items) |item| {
        if (parseRedirect(item)) |r| {
            try g.redirects.append(a, r);
            continue;
        }
        const before = g.senses.items.len;
        try g.collect(a, item);
        g.pending.clearRetainingCapacity();
        if (g.senses.items.len > before) continue;

        var buf: std.ArrayList(u8) = .empty;
        try flattenText(a, item, &buf);
        if (buf.items.len == 0) {
            buf.deinit(a);
            continue;
        }
        try g.senses.append(a, try buf.toOwnedSlice(a));
        try g.tags.append(a, &.{});
    }
    return .{
        .senses = try g.senses.toOwnedSlice(a),
        .tags = try g.tags.toOwnedSlice(a),
        .redirects = try g.redirects.toOwnedSlice(a),
        .headline = g.headline,
    };
}

/// A glossary item of Yomitan's deinflection shape, `[lemma, [rule,
/// ...]]`: this row is an inflected form of `lemma`, reached by the rules
/// named. The Wiktionary dictionaries (wty, kaikki-to-yomitan) file
/// every inflected form this way -- Häuser is `["Haus", ["nominative
/// plural"]]` -- which is most of their rows. Null for any other item.
///
/// Spanish forms with pronouns attached name their lemma as a phrase
/// ("comer combined with indirect object le and direct object lo"); the
/// lemma is the part before " combined with", and the rest joins the
/// reason so it isn't lost.
fn parseRedirect(item: std.json.Value) ?Redirect {
    const pair = switch (item) {
        .array => |arr| arr,
        else => return null,
    };
    if (pair.items.len != 2) return null;
    const lemma_full = switch (pair.items[0]) {
        .string => |str| str,
        else => return null,
    };
    const rules = switch (pair.items[1]) {
        .array => |arr| arr,
        else => return null,
    };
    const cut = std.mem.indexOf(u8, lemma_full, " combined with ");
    const lemma = std.mem.trim(u8, if (cut) |c| lemma_full[0..c] else lemma_full, " ");
    if (lemma.len == 0) return null;
    // The rule names, joined -- one string is all a reason has to be.
    // Almost every row names exactly one; a chain is kept in order.
    var reason: []const u8 = "";
    for (rules.items) |r| {
        if (r != .string or r.string.len == 0) continue;
        reason = if (reason.len == 0) r.string else reason;
        break;
    }
    return .{ .lemma = lemma, .reason = reason, .extra = if (cut) |c| lemma_full[c + 1 ..] else "" };
}

/// One `[lemma, [rules]]` glossary item: see `parseRedirect`.
pub const Redirect = struct {
    lemma: []const u8,
    reason: []const u8,
    /// What a phrase-shaped lemma said after the lemma itself ("combined
    /// with indirect object me and direct object lo"), else empty.
    extra: []const u8 = "",
};

/// `parseGlossary`'s result: one string per sense, and that sense's tags.
const Glossary = struct {
    senses: []const []const u8 = &.{},
    tags: []const []const Tag = &.{},
    redirects: []const Redirect = &.{},
    /// The Wiktionary dictionaries' grammar line for the headword
    /// ("Haus n (strong, genitive Hauses, plural Häuser)"), else empty.
    headline: []const u8 = "",
};

/// The walk behind `parseGlossary`. Everything lives in the caller's
/// per-file scratch arena, so nothing here is freed individually.
const GlossaryBuilder = struct {
    senses: std.ArrayList([]const u8) = .empty,
    tags: std.ArrayList([]const Tag) = .empty,
    /// Tag spans seen since the last glossary list.
    pending: std.ArrayList(Tag) = .empty,
    redirects: std.ArrayList(Redirect) = .empty,
    headline: []const u8 = "",

    /// Appends one string per `data.content = "glossary"` list under `v`,
    /// each item flattened and joined with "; ", and gathers tag spans
    /// into `pending` for the next one.
    fn collect(self: *GlossaryBuilder, a: std.mem.Allocator, v: std.json.Value) std.mem.Allocator.Error!void {
        switch (v) {
            .array => |arr| for (arr.items) |item| try self.collect(a, item),
            .object => |obj| {
                const role = dataContent(obj);
                // The forms table labels its rows with tag spans too, but
                // those describe spellings, not senses.
                if (std.mem.eql(u8, role, "forms")) return;
                // The Wiktionary dictionaries: a preamble (grammar line,
                // etymology) and then an `ol` of senses.
                if (std.mem.eql(u8, role, "preamble")) return self.collectPreamble(a, v);
                if (std.mem.eql(u8, role, "glosses")) return self.collectGlosses(a, obj);
                if (std.mem.eql(u8, role, "backlink")) return;
                if (tagSpan(obj)) |tag| {
                    var label: std.ArrayList(u8) = .empty;
                    if (obj.get("content")) |c| try flattenTagLabel(a, c, &label);
                    if (label.items.len > 0) try self.pending.append(a, .{ .label = label.items, .category = tag });
                    return;
                }
                const content = obj.get("content") orelse return;
                if (!std.mem.eql(u8, role, "glossary")) return self.collect(a, content);

                var buf: std.ArrayList(u8) = .empty;
                const items: []const std.json.Value = switch (content) {
                    .array => |arr| arr.items,
                    else => &.{content},
                };
                for (items) |item| {
                    var gloss: std.ArrayList(u8) = .empty;
                    defer gloss.deinit(a);
                    try flattenText(a, item, &gloss);
                    if (gloss.items.len == 0) continue;
                    if (buf.items.len > 0) try buf.appendSlice(a, "; ");
                    try buf.appendSlice(a, gloss.items);
                }
                if (buf.items.len == 0) {
                    buf.deinit(a);
                    return;
                }
                try self.senses.append(a, try buf.toOwnedSlice(a));
                try self.tags.append(a, try a.dupe(Tag, self.pending.items));
                self.pending.clearRetainingCapacity();
            },
            else => {},
        }
    }

    /// A Wiktionary dictionary's preamble: keeps the grammar line as the
    /// entry's `headline`; the etymology is left out like the examples.
    fn collectPreamble(self: *GlossaryBuilder, a: std.mem.Allocator, v: std.json.Value) std.mem.Allocator.Error!void {
        switch (v) {
            .array => |arr| for (arr.items) |item| try self.collectPreamble(a, item),
            .object => |obj| {
                if (std.mem.eql(u8, dataContent(obj), "Grammar-content")) {
                    var buf: std.ArrayList(u8) = .empty;
                    if (obj.get("content")) |c| try flattenText(a, c, &buf);
                    if (self.headline.len == 0) self.headline = buf.items;
                    return;
                }
                if (obj.get("content")) |c| try self.collectPreamble(a, c);
            },
            else => {},
        }
    }

    /// A Wiktionary dictionary's `ol` of senses: one sense per `li`, its
    /// badges as the sense's tags and its examples, synonyms and the like
    /// left out. A sense's own `ol` of sub-senses follows it, one sense
    /// each.
    fn collectGlosses(self: *GlossaryBuilder, a: std.mem.Allocator, list: std.json.ObjectMap) std.mem.Allocator.Error!void {
        const content = list.get("content") orelse return;
        const items: []const std.json.Value = switch (content) {
            .array => |arr| arr.items,
            else => &.{content},
        };
        for (items) |item| {
            var text: std.ArrayList(u8) = .empty;
            var tags: std.ArrayList(Tag) = .empty;
            var nested: std.ArrayList(std.json.ObjectMap) = .empty;
            try senseText(a, item, &text, &tags, &nested);
            if (text.items.len > 0) {
                try self.senses.append(a, text.items);
                try tags.insertSlice(a, 0, self.pending.items);
                try self.tags.append(a, tags.items);
                self.pending.clearRetainingCapacity();
            }
            for (nested.items) |sub| try self.collectGlosses(a, sub);
        }
    }
};

/// One Wiktionary-dictionary sense's text into `out`, its badges into
/// `tags` and any nested sense lists into `nested`, for `collectGlosses`.
fn senseText(
    a: std.mem.Allocator,
    v: std.json.Value,
    out: *std.ArrayList(u8),
    tags: *std.ArrayList(Tag),
    nested: *std.ArrayList(std.json.ObjectMap),
) std.mem.Allocator.Error!void {
    switch (v) {
        .string => |str| {
            const t = std.mem.trim(u8, str, " \t\r\n");
            if (t.len == 0) return;
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, t);
        },
        .array => |arr| for (arr.items) |item| try senseText(a, item, out, tags, nested),
        .object => |obj| {
            if (std.mem.eql(u8, dataContent(obj), "glosses")) return nested.append(a, obj);
            if (std.mem.eql(u8, dataContent(obj), "tags")) {
                if (obj.get("content")) |c| try collectWtyTags(a, c, tags);
                return;
            }
            if (isSenseExtra(obj)) return;
            if (obj.get("content")) |c| try senseText(a, c, out, tags, nested);
        },
        else => {},
    }
}

fn collectWtyTags(a: std.mem.Allocator, v: std.json.Value, tags: *std.ArrayList(Tag)) std.mem.Allocator.Error!void {
    switch (v) {
        .array => |arr| for (arr.items) |item| try collectWtyTags(a, item, tags),
        .object => |obj| {
            if (wtyTag(obj)) |category| {
                var label: std.ArrayList(u8) = .empty;
                if (obj.get("content")) |c| try flattenTagLabel(a, c, &label);
                if (label.items.len > 0) try tags.append(a, .{ .label = label.items, .category = category });
                return;
            }
            if (obj.get("content")) |c| try collectWtyTags(a, c, tags);
        },
        else => {},
    }
}

/// What a Wiktionary-dictionary sense leaves out of its text: the badges
/// (collected as the sense's tags instead), the examples, synonyms and
/// related words, each its own `data.content`.
fn isSenseExtra(obj: std.json.ObjectMap) bool {
    if (obj.get("tag")) |t| if (t == .string and std.mem.eql(u8, t.string, "details")) return true;
    const role = dataContent(obj);
    const extras = [_][]const u8{ "tags", "extra-info", "synonyms", "antonyms", "related-words", "backlink", "summary-entry" };
    for (extras) |e| if (std.mem.eql(u8, role, e)) return true;
    return std.mem.startsWith(u8, role, "details-entry");
}

/// A Wiktionary-dictionary badge: a span whose `data.content` is "tag",
/// its category in `data.category` ("partOfSpeech", ...).
fn wtyTag(obj: std.json.ObjectMap) ?[]const u8 {
    if (!std.mem.eql(u8, dataContent(obj), "tag")) return null;
    const data = obj.get("data") orelse return "";
    if (data != .object) return "";
    const c = data.object.get("category") orelse return "";
    return if (c == .string) c.string else "";
}

/// The span's `data.content` when `obj` is a structured-content tag badge
/// (`data.class = "tag"`), else null.
fn tagSpan(obj: std.json.ObjectMap) ?[]const u8 {
    const data = obj.get("data") orelse return null;
    if (data != .object) return null;
    const cls = data.object.get("class") orelse return null;
    if (cls != .string or !std.mem.eql(u8, cls.string, "tag")) return null;
    return dataContent(obj);
}

/// A badge's text: its string leaves run together, ruby readings left out.
fn flattenTagLabel(a: std.mem.Allocator, v: std.json.Value, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    switch (v) {
        .string => |s| try out.appendSlice(a, s),
        .array => |arr| for (arr.items) |item| try flattenTagLabel(a, item, out),
        .object => |obj| {
            if (obj.get("tag")) |t| if (t == .string and std.mem.eql(u8, t.string, "rt")) return;
            if (obj.get("content")) |c| try flattenTagLabel(a, c, out);
        },
        else => {},
    }
}

/// `data.content` of a structured-content node, or "".
fn dataContent(obj: std.json.ObjectMap) []const u8 {
    const data = obj.get("data") orelse return "";
    if (data != .object) return "";
    const c = data.object.get("content") orelse return "";
    return if (c == .string) c.string else "";
}

/// Every text leaf under `v`, space-separated, in document order --
/// except ruby readings (`rt`, which would put 正 しょう side by side),
/// tag badges (`data.class = "tag"`), and the forms table and credit
/// line, none of which are part of what the entry says.
fn flattenText(a: std.mem.Allocator, v: std.json.Value, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    switch (v) {
        .string => |s| {
            if (s.len == 0) return;
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, s);
        },
        .array => |arr| for (arr.items) |item| try flattenText(a, item, out),
        .object => |obj| {
            if (obj.get("tag")) |t| if (t == .string and std.mem.eql(u8, t.string, "rt")) return;
            if (obj.get("data")) |data| if (data == .object) {
                if (data.object.get("class")) |cls| if (cls == .string and std.mem.eql(u8, cls.string, "tag")) return;
            };
            const role = dataContent(obj);
            if (std.mem.eql(u8, role, "forms") or std.mem.eql(u8, role, "attribution")) return;
            if (obj.get("content")) |c| try flattenText(a, c, out);
        },
        else => {},
    }
}

/// True for a file name that is a term bank -- `term_bank_1.json` and
/// friends, but not `term_meta_bank_*` (frequency/pitch data),
/// `tag_bank_*` or `kanji_bank_*` (which this module doesn't read).
fn isTermBankName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "term_bank_") and std.ascii.endsWithIgnoreCase(name, ".json");
}

/// `tag_bank_*.json` -- what the tag names in term bank rows mean.
fn isTagBankName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "tag_bank_") and std.ascii.endsWithIgnoreCase(name, ".json");
}

/// `term_meta_bank_*.json` -- frequency (and pitch accent, which this
/// module skips) rather than definitions. Checked *before*
/// `isTermBankName` would matter, since the two prefixes don't overlap.
fn isTermMetaBankName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "term_meta_bank_") and std.ascii.endsWithIgnoreCase(name, ".json");
}

/// Ceiling on one term bank file's raw JSON size. Jitendex's largest
/// files run to tens of MB; 256 MiB is the "obviously wrong" line for a
/// single file the same way `archive.max_page_bytes` draws one for a
/// page image, not a realistic size.
pub const max_term_bank_bytes: usize = 256 * 1024 * 1024;
/// `index.json` is a few hundred bytes in practice.
pub const max_index_bytes: usize = 1024 * 1024;

/// The SQLite file `loadFromDir` builds and queries, sitting alongside
/// the term banks it was built from.
pub const db_file_name = "index.sqlite3";

const schema_sql =
    \\DROP TABLE IF EXISTS entries;
    \\DROP TABLE IF EXISTS term_meta;
    \\DROP TABLE IF EXISTS meta;
    \\DROP TABLE IF EXISTS tags;
    \\DROP TABLE IF EXISTS search;
    \\CREATE TABLE entries (
    \\  id INTEGER PRIMARY KEY,
    \\  term TEXT NOT NULL,
    \\  reading TEXT NOT NULL,
    \\  rules TEXT NOT NULL,
    \\  glossary TEXT NOT NULL,
    \\  sequence INTEGER NOT NULL,
    \\  score INTEGER NOT NULL,
    \\  sense_tags TEXT NOT NULL,
    \\  tags TEXT NOT NULL,
    \\  headline TEXT NOT NULL DEFAULT '',
    \\  redirects TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE TABLE tags (
    \\  name TEXT PRIMARY KEY,
    \\  category TEXT NOT NULL,
    \\  ord INTEGER NOT NULL,
    \\  notes TEXT NOT NULL
    \\);
    \\CREATE TABLE term_meta (
    \\  id INTEGER PRIMARY KEY,
    \\  term TEXT NOT NULL,
    \\  reading TEXT NOT NULL,
    \\  frequency INTEGER NOT NULL,
    \\  display TEXT NOT NULL
    \\);
    \\CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
    \\
++ search_table_sql;

/// `search`: every row's term and reading folded (`fold.zig`), one row
/// each (one in all when they fold alike), for `dict.search`.
const search_table_sql =
    \\CREATE TABLE search (fold TEXT NOT NULL, entry_id INTEGER NOT NULL);
;

/// Bumped whenever `schema_sql` or what gets stored in it changes, so an
/// index built by an older gw-read is rebuilt rather than queried with
/// columns it doesn't have. 2 added `score`, the `reading` index, and
/// empty readings stored as the term. 3 stores structured glossaries as
/// one string per sense list, without badges, examples or credits. 4 adds
/// `term_meta`, the frequency table built from `term_meta_bank_*.json`.
/// 5 adds `sense_tags` (the structured glossary's badges), `tags` (a row's
/// `definitionTags` + `termTags`) and the `tags` table from
/// `tag_bank_*.json`. 6 adds `headline` and `redirects` for the
/// Wiktionary dictionaries (see `parseRedirect`); a schema 5 index is
/// migrated in place, since nothing in it needs either. 7 adds `search`,
/// the folded spellings `dict.search` matches on; a schema 5 or 6 index
/// is migrated in place (`Migration`), since they're made from what's in
/// `entries` already.
pub const schema_version = "7";

/// The oldest schema `Migration` can bring up to date. Anything older is
/// `IndexState.outdated`: only a reinstall fixes it.
const oldest_migratable_schema = 5;

const insert_sql = "INSERT INTO entries (term, reading, rules, glossary, sequence, score, sense_tags, tags, headline, redirects) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)";

const insert_tag_sql = "INSERT OR REPLACE INTO tags (name, category, ord, notes) VALUES (?, ?, ?, ?)";

const tag_sql = "SELECT category, notes, ord FROM tags WHERE name = ?1";

const insert_meta_sql = "INSERT INTO term_meta (term, reading, frequency, display) VALUES (?, ?, ?, ?)";

/// Every frequency row for a headword, matched on either its `term` or its
/// `reading` -- a frequency list files a kana-written word under the kana,
/// while Jitendex files it under the kanji. `frequencyFor` picks between
/// the rows this returns; see it for the preference order.
const freq_sql = "SELECT term, reading, frequency, display FROM term_meta WHERE term = ?1 OR term = ?2";

/// Matches on the headword *or* its reading -- see `lookup` for why the
/// reading half is essential.
const lookup_sql = "SELECT id, term, reading, rules, glossary, sequence, score, sense_tags, tags, headline, redirects FROM entries WHERE term = ?1 OR reading = ?1";

const index_sql =
    \\CREATE INDEX IF NOT EXISTS idx_entries_term ON entries(term);
    \\CREATE INDEX IF NOT EXISTS idx_entries_reading ON entries(reading);
    \\CREATE INDEX IF NOT EXISTS idx_term_meta_term ON term_meta(term);
    \\CREATE INDEX IF NOT EXISTS idx_search_fold ON search(fold);
;

const insert_fold_sql = "INSERT INTO search (fold, entry_id) VALUES (?, ?)";

const entry_sql = "SELECT id, term, reading, rules, glossary, sequence, score, sense_tags, tags, headline, redirects FROM entries WHERE id = ?1";

const fold_entries_sql = "SELECT entry_id FROM search WHERE fold = ?1";

/// Writes the `meta` rows, `complete` last -- see `isBuilt`.
fn writeMeta(db: *sqlite.Db, title: []const u8) !void {
    var meta_stmt = try db.prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)");
    defer meta_stmt.finalize();
    const rows = [_][2][]const u8{
        .{ "title", title },
        .{ "schema", schema_version },
        .{ "complete", "1" },
    };
    for (rows) |row| {
        try meta_stmt.bindText(1, row[0]);
        try meta_stmt.bindText(2, row[1]);
        _ = try meta_stmt.step();
        meta_stmt.reset();
    }
}

/// What `index.sqlite3` holds, read without changing it.
pub const IndexState = enum {
    /// No index file.
    missing,
    /// A build that never finished: rebuilt from the bank files, if
    /// they're still there.
    incomplete,
    /// Finished, at `schema_version`.
    ready,
    /// Finished at an older schema that `Migration` brings up to date in
    /// place, from what's already in it.
    upgradable,
    /// Finished at a schema too old to migrate, or newer than this
    /// version knows: only reinstalling it from its zip fixes it. Opening
    /// leaves it alone (`error.IndexOutdated`), so a dictionary whose
    /// bank files are gone isn't wiped.
    outdated,
};

/// The schema a finished index at `db` was built at, or null when it
/// never finished (no `complete` row) or has no `meta` table at all.
fn builtSchema(db: *sqlite.Db) ?u32 {
    {
        var complete = db.prepare("SELECT value FROM meta WHERE key = 'complete'") catch return null;
        defer complete.finalize();
        if (!(complete.step() catch false)) return null;
    }
    var schema = db.prepare("SELECT value FROM meta WHERE key = 'schema'") catch return null;
    defer schema.finalize();
    if (!(schema.step() catch false)) return null;
    // An unreadable version counts as newer than anything: left alone.
    return std.fmt.parseInt(u32, schema.columnText(0), 10) catch std.math.maxInt(u32);
}

fn stateOf(db: *sqlite.Db) IndexState {
    const built = builtSchema(db) orelse return .incomplete;
    const current = comptime std.fmt.parseInt(u32, schema_version, 10) catch unreachable;
    if (built == current) return .ready;
    if (built >= oldest_migratable_schema and built < current) return .upgradable;
    return .outdated;
}

/// The state of the index in the dictionary directory `path`, without
/// opening it for writing or changing anything.
pub fn indexState(alloc: std.mem.Allocator, path: []const u8) !IndexState {
    const db_path = try std.mem.concatWithSentinel(alloc, u8, &.{ path, "/", db_file_name }, 0);
    defer alloc.free(db_path);
    var db = sqlite.Db.open(db_path, sqlite.OPEN_READONLY) catch return .missing;
    defer db.close();
    return stateOf(&db);
}

/// Brings an `IndexState.upgradable` index up to `schema_version` in
/// place, a slice of rows per `step` so a caller can show progress: what
/// a reinstall would give it, without the bank files a reinstall needs.
/// Everything happens in one transaction, committed by `finish`, so a
/// migration that's interrupted leaves the index as it was.
///
/// - 5 to 6: the `headline` and `redirects` columns, empty -- what a
///   rebuild gave every dictionary a schema 5 index was built from.
/// - 6 to 7: `search`, every row's term and reading folded.
pub const Migration = struct {
    alloc: std.mem.Allocator,
    db: sqlite.Db,
    select_stmt: sqlite.Stmt,
    insert_stmt: sqlite.Stmt,
    /// The last `entries.id` done.
    last_id: i64 = 0,
    /// Rows done and in all, for progress.
    done: usize = 0,
    total: usize = 0,
    finished_rows: bool = false,

    /// Rows per `step`: a few hundred milliseconds on a phone.
    pub const rows_per_step = 20_000;

    /// Opens the index in `path` and starts migrating it. The index must
    /// be `upgradable` (`error.NotUpgradable` otherwise).
    pub fn begin(alloc: std.mem.Allocator, path: []const u8) !Migration {
        const db_path = try std.mem.concatWithSentinel(alloc, u8, &.{ path, "/", db_file_name }, 0);
        defer alloc.free(db_path);
        var db = try sqlite.Db.open(db_path, sqlite.OPEN_READWRITE);
        errdefer db.close();
        return beginOn(alloc, db);
    }

    fn beginOn(alloc: std.mem.Allocator, db_in: sqlite.Db) !Migration {
        var db = db_in;
        if (stateOf(&db) != .upgradable) return error.NotUpgradable;
        const built = builtSchema(&db).?;
        try db.exec("BEGIN");
        errdefer db.exec("ROLLBACK") catch {};
        if (built < 6) {
            try db.exec(
                \\ALTER TABLE entries ADD COLUMN headline TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE entries ADD COLUMN redirects TEXT NOT NULL DEFAULT '';
            );
        }
        try db.exec("DROP TABLE IF EXISTS search;\n" ++ search_table_sql);

        var total: usize = 0;
        {
            var count = try db.prepare("SELECT COUNT(*) FROM entries");
            defer count.finalize();
            if (try count.step()) total = @intCast(count.columnInt64(0));
        }
        const select_stmt = try db.prepare("SELECT id, term, reading FROM entries WHERE id > ?1 ORDER BY id LIMIT ?2");
        errdefer select_stmt.finalize();
        const insert_stmt = try db.prepare(insert_fold_sql);
        return .{ .alloc = alloc, .db = db, .select_stmt = select_stmt, .insert_stmt = insert_stmt, .total = total };
    }

    pub fn isDone(self: *const Migration) bool {
        return self.finished_rows;
    }

    /// Folds the next `rows_per_step` rows.
    pub fn step(self: *Migration) !void {
        if (self.finished_rows) return;
        var scratch: std.heap.ArenaAllocator = .init(self.alloc);
        defer scratch.deinit();
        self.select_stmt.reset();
        try self.select_stmt.bindInt64(1, self.last_id);
        try self.select_stmt.bindInt64(2, rows_per_step);
        var n: usize = 0;
        while (try self.select_stmt.step()) {
            const id = self.select_stmt.columnInt64(0);
            try insertFolds(self.insert_stmt, scratch.allocator(), id, self.select_stmt.columnText(1), self.select_stmt.columnText(2));
            self.last_id = id;
            n += 1;
        }
        self.done += n;
        if (n < rows_per_step) self.finished_rows = true;
    }

    /// Indexes, marks the index current, commits, and returns it open.
    /// Consumes `self`; do not call `deinit` afterward.
    pub fn finish(self: *Migration) !Dict {
        while (!self.finished_rows) try self.step();
        self.select_stmt.finalize();
        self.insert_stmt.finalize();
        self.db.exec(index_sql ++ "UPDATE meta SET value = '" ++ schema_version ++ "' WHERE key = 'schema';\nCOMMIT;") catch |err| {
            self.db.exec("ROLLBACK") catch {};
            self.db.close();
            return err;
        };
        // Closes the connection itself if it fails.
        return openExisting(self.alloc, self.db);
    }

    /// Abandons the migration: the index is left as it was.
    pub fn deinit(self: *Migration) void {
        self.select_stmt.finalize();
        self.insert_stmt.finalize();
        self.db.exec("ROLLBACK") catch {};
        self.db.close();
    }
};

/// Adds `search` rows for one `entries` row: its term folded, and its
/// reading folded when that's different.
fn insertFolds(stmt: sqlite.Stmt, scratch: std.mem.Allocator, id: i64, term: []const u8, reading: []const u8) !void {
    const term_fold = try fold_mod.fold(scratch, term);
    try insertFold(stmt, term_fold, id);
    if (reading.len == 0) return;
    const reading_fold = try fold_mod.fold(scratch, reading);
    if (!std.mem.eql(u8, reading_fold, term_fold)) try insertFold(stmt, reading_fold, id);
}

fn insertFold(stmt: sqlite.Stmt, folded: []const u8, id: i64) !void {
    if (folded.len == 0) return;
    defer stmt.reset();
    try stmt.bindText(1, folded);
    try stmt.bindInt64(2, id);
    _ = try stmt.step();
}

/// An in-progress build, one `term_bank_*.json` file at a time --
/// `ui.zig` drives this one `step` per run-loop tick instead of calling
/// `loadFromDir` and blocking the reader for however long a real
/// Jitendex-sized dictionary takes to index, so it can show a "building
/// dictionary, file N of M" panel the reader stays responsive behind.
/// `loadFromDir` itself just drives one to completion in a loop, for
/// callers (tests, anything not interactive) that don't need that.
pub const Builder = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    db: sqlite.Db,
    insert_stmt: sqlite.Stmt,
    insert_fold_stmt: sqlite.Stmt,
    insert_meta_stmt: sqlite.Stmt,
    insert_tag_stmt: sqlite.Stmt,
    /// Every `term_bank_*.json`, `term_meta_bank_*.json` and
    /// `tag_bank_*.json` name found
    /// in the directory, resolved up front (during `beginBuild`) so
    /// `total_files` is known from the very first `step`. `step` dispatches
    /// on the name, which is what lets one `Builder` index a term
    /// dictionary, a frequency list, or a directory holding both -- see
    /// `Dict`'s doc comment for why a frequency list is just another
    /// dictionary directory here.
    files: std.ArrayList([]u8) = .empty,
    file_idx: usize = 0,
    terms_indexed: usize = 0,
    freqs_indexed: usize = 0,
    title_buf: std.ArrayList(u8) = .empty,

    pub fn totalFiles(self: *const Builder) usize {
        return self.files.items.len;
    }

    /// True once every file has been `step`'d -- the caller should call
    /// `finish` next rather than `step` again.
    pub fn isDone(self: *const Builder) bool {
        return self.file_idx >= self.files.items.len;
    }

    /// Parses and inserts exactly one bank file -- one unit of visible
    /// progress -- choosing the parser by file name. Undefined to call once
    /// `isDone`.
    pub fn step(self: *Builder) !void {
        const name = self.files.items[self.file_idx];
        self.file_idx += 1;
        const bytes = self.dir.readFileAlloc(self.io, name, self.alloc, .limited(max_term_bank_bytes)) catch return;
        defer self.alloc.free(bytes);
        // `self.alloc`, not a per-dictionary arena: the scratch arena
        // backing this file's parse tree has nothing to do with anything
        // kept afterward -- every row is inserted straight into `db`.
        if (isTermMetaBankName(name)) {
            self.freqs_indexed += try insertTermMetaBank(self.insert_meta_stmt, self.alloc, bytes);
        } else if (isTagBankName(name)) {
            _ = try insertTagBank(self.insert_tag_stmt, self.alloc, bytes);
        } else {
            self.terms_indexed += try insertTermBank(self.insert_stmt, self.insert_fold_stmt, &self.db, self.alloc, bytes);
        }
    }

    /// Commits, builds the index, writes `meta`, and returns the now-open
    /// `Dict` -- call once `isDone`. Consumes `self`; do not call
    /// `deinit` afterward.
    pub fn finish(self: *Builder) !Dict {
        self.insert_stmt.finalize();
        self.insert_fold_stmt.finalize();
        self.insert_meta_stmt.finalize();
        self.insert_tag_stmt.finalize();
        try self.db.exec("COMMIT");
        try self.db.exec(index_sql);
        try writeMeta(&self.db, self.title_buf.items);

        self.dir.close(self.io);
        for (self.files.items) |f| self.alloc.free(f);
        self.files.deinit(self.alloc);
        self.title_buf.deinit(self.alloc);

        return openExisting(self.alloc, self.db);
    }

    /// Releases everything without finishing -- e.g. the reader quit, or
    /// a `step` failed, partway through a build. Do not call after
    /// `finish`.
    pub fn deinit(self: *Builder) void {
        self.insert_stmt.finalize();
        self.insert_fold_stmt.finalize();
        self.insert_meta_stmt.finalize();
        self.insert_tag_stmt.finalize();
        self.db.exec("ROLLBACK") catch {};
        self.db.close();
        self.dir.close(self.io);
        for (self.files.items) |f| self.alloc.free(f);
        self.files.deinit(self.alloc);
        self.title_buf.deinit(self.alloc);
    }
};

/// Opens `<path>/index.sqlite3` (creating it if missing), drops and
/// recreates `entries`/`meta`, and resolves the directory's
/// `term_bank_*.json` names up front -- everything a `Builder` needs
/// before its first `step`. See `isBuilt` for why a fresh rebuild always
/// starts by dropping the tables: it's what makes retrying an
/// interrupted build safe.
fn beginBuild(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Builder {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    errdefer dir.close(io);

    const db_path = try std.mem.concatWithSentinel(alloc, u8, &.{ path, "/", db_file_name }, 0);
    defer alloc.free(db_path);
    var db = try sqlite.Db.open(db_path, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE);
    errdefer db.close();

    try db.exec(schema_sql);
    try db.exec("BEGIN");
    const insert_stmt = try db.prepare(insert_sql);
    errdefer insert_stmt.finalize();
    const insert_fold_stmt = try db.prepare(insert_fold_sql);
    errdefer insert_fold_stmt.finalize();
    const insert_meta_stmt = try db.prepare(insert_meta_sql);
    errdefer insert_meta_stmt.finalize();
    const insert_tag_stmt = try db.prepare(insert_tag_sql);
    errdefer insert_tag_stmt.finalize();

    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |f| alloc.free(f);
        files.deinit(alloc);
    }
    var title_buf: std.ArrayList(u8) = .empty;
    errdefer title_buf.deinit(alloc);

    var it = dir.iterate();
    while (it.next(io) catch null) |raw| {
        if (raw.kind != .file) continue;

        if (std.ascii.eqlIgnoreCase(raw.name, "index.json")) {
            if (dir.readFileAlloc(io, raw.name, alloc, .limited(max_index_bytes))) |bytes| {
                defer alloc.free(bytes);
                try readTitleInto(alloc, &title_buf, alloc, bytes);
            } else |_| {}
            continue;
        }
        if (!isTermBankName(raw.name) and !isTermMetaBankName(raw.name) and !isTagBankName(raw.name)) continue;
        try files.append(alloc, try alloc.dupe(u8, raw.name));
    }

    return .{
        .alloc = alloc,
        .io = io,
        .dir = dir,
        .db = db,
        .insert_stmt = insert_stmt,
        .insert_fold_stmt = insert_fold_stmt,
        .insert_meta_stmt = insert_meta_stmt,
        .insert_tag_stmt = insert_tag_stmt,
        .files = files,
        .title_buf = title_buf,
    };
}

fn readTitle(alloc: std.mem.Allocator, db: *sqlite.Db) ![]const u8 {
    var stmt = db.prepare("SELECT value FROM meta WHERE key = 'title'") catch return "";
    defer stmt.finalize();
    if (!(stmt.step() catch return "")) return "";
    return alloc.dupe(u8, stmt.columnText(0));
}

/// True if the dictionary has no entries at all -- an empty or
/// unparseable set of term banks. `ui.zig`'s `loadDict` treats that the
/// same as a missing dictionary.
pub fn isEmpty(dict: *Dict) bool {
    var stmt = dict.db.prepare("SELECT 1 FROM entries LIMIT 1") catch return true;
    defer stmt.finalize();
    const has_row = stmt.step() catch return true;
    return !has_row;
}

fn openExisting(alloc: std.mem.Allocator, db: sqlite.Db) !Dict {
    var d = db;
    errdefer d.close();
    const lookup_stmt = try d.prepare(lookup_sql);
    errdefer lookup_stmt.finalize();
    const freq_stmt = try d.prepare(freq_sql);
    errdefer freq_stmt.finalize();
    const tag_stmt = try d.prepare(tag_sql);
    errdefer tag_stmt.finalize();
    const entry_stmt = try d.prepare(entry_sql);
    errdefer entry_stmt.finalize();
    const fold_stmt = try d.prepare(fold_entries_sql);
    errdefer fold_stmt.finalize();

    var title_arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer title_arena.deinit();
    const title = readTitle(title_arena.allocator(), &d) catch "";

    return .{
        .alloc = alloc,
        .db = d,
        .lookup_stmt = lookup_stmt,
        .entry_stmt = entry_stmt,
        .fold_stmt = fold_stmt,
        .freq_stmt = freq_stmt,
        .tag_stmt = tag_stmt,
        .title_arena = title_arena,
        .title = title,
    };
}

/// What opening a dictionary directory found: a finished index, now
/// open; one at an older schema, ready to be migrated (`Migration`); or
/// none, and a `Builder` ready to start on the bank files.
pub const Load = union(enum) {
    ready: Dict,
    upgrading: Migration,
    building: Builder,
};

/// Opens `<path>/index.sqlite3` (an already *unzipped* Yomitan
/// dictionary directory, not the zip itself -- see the module doc
/// comment) and checks what it holds (`IndexState`):
///
/// - `ready`: opened.
/// - `upgradable`: a `Migration` begun on it.
/// - `missing` or `incomplete`: a `Builder` begun on the bank files.
/// - `outdated`: rebuilt from the bank files when the directory has
///   any, and otherwise `error.IndexOutdated`, untouched -- an installed
///   dictionary whose JSON was deleted (wns-reader, gw-read's zips) has
///   nothing to rebuild from, and dropping its tables would only lose it.
pub fn openOrBeginBuild(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Load {
    const db_path = try std.mem.concatWithSentinel(alloc, u8, &.{ path, "/", db_file_name }, 0);
    defer alloc.free(db_path);
    var db = try sqlite.Db.open(db_path, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE);

    switch (stateOf(&db)) {
        .ready => return .{ .ready = try openExisting(alloc, db) },
        .upgradable => {
            errdefer db.close();
            return .{ .upgrading = try Migration.beginOn(alloc, db) };
        },
        .outdated => if (!try hasBankFiles(io, path)) {
            db.close();
            return error.IndexOutdated;
        },
        .missing, .incomplete => {},
    }
    // This connection isn't needed any more -- `beginBuild` reopens its
    // own, alongside the directory handle a `Builder` also needs.
    db.close();
    return .{ .building = try beginBuild(alloc, io, path) };
}

/// Whether the directory `path` holds any bank file to build from.
fn hasBankFiles(io: std.Io, path: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |raw| {
        if (raw.kind != .file) continue;
        if (isTermBankName(raw.name) or isTermMetaBankName(raw.name) or isTagBankName(raw.name)) return true;
    }
    return false;
}

/// Opens the dictionary directory at `path`, building `index.sqlite3`
/// first if it isn't there yet -- blocking until that finishes. Callers
/// that want to show progress while a build runs (`ui.zig`) use
/// `openOrBeginBuild` and `Builder.step` directly instead; this is the
/// synchronous all-at-once version for everything else (tests, in
/// particular).
pub fn loadFromDir(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Dict {
    switch (try openOrBeginBuild(alloc, io, path)) {
        .ready => |d| return d,
        .upgrading => |m| {
            var migration = m;
            return migration.finish();
        },
        .building => |built| {
            var b = built;
            errdefer b.deinit();
            while (!b.isDone()) try b.step();
            return b.finish();
        },
    }
}

/// Opens an in-memory dictionary built from `term_bank_jsons` (and
/// `index_json`, for the title) -- the gw-yomi tests's way of
/// exercising `insertTermBank` / `lookup` / the whole build-then-query
/// path without touching disk. Not used by `gw-read` itself.
pub fn openMemory(
    alloc: std.mem.Allocator,
    term_bank_jsons: []const []const u8,
    term_meta_bank_jsons: []const []const u8,
    index_json: ?[]const u8,
) !Dict {
    return openMemoryWithTags(alloc, term_bank_jsons, term_meta_bank_jsons, &.{}, index_json);
}

/// `openMemory` with `tag_bank_*.json` contents as well, for the tests
/// that need headword tags resolved.
pub fn openMemoryWithTags(
    alloc: std.mem.Allocator,
    term_bank_jsons: []const []const u8,
    term_meta_bank_jsons: []const []const u8,
    tag_bank_jsons: []const []const u8,
    index_json: ?[]const u8,
) !Dict {
    var db = try sqlite.Db.open(":memory:", sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE);
    fillMemory(alloc, &db, term_bank_jsons, term_meta_bank_jsons, tag_bank_jsons, index_json) catch |err| {
        db.close();
        return err;
    };
    // Closes `db` itself if it fails.
    return openExisting(alloc, db);
}

fn fillMemory(
    alloc: std.mem.Allocator,
    db: *sqlite.Db,
    term_bank_jsons: []const []const u8,
    term_meta_bank_jsons: []const []const u8,
    tag_bank_jsons: []const []const u8,
    index_json: ?[]const u8,
) !void {
    try db.exec(schema_sql);
    try db.exec("BEGIN");
    const insert_stmt = try db.prepare(insert_sql);
    const insert_fold_stmt = try db.prepare(insert_fold_sql);
    for (term_bank_jsons) |j| _ = try insertTermBank(insert_stmt, insert_fold_stmt, db, alloc, j);
    insert_stmt.finalize();
    insert_fold_stmt.finalize();
    const insert_meta_stmt = try db.prepare(insert_meta_sql);
    for (term_meta_bank_jsons) |j| _ = try insertTermMetaBank(insert_meta_stmt, alloc, j);
    insert_meta_stmt.finalize();
    const insert_tag_stmt = try db.prepare(insert_tag_sql);
    for (tag_bank_jsons) |j| _ = try insertTagBank(insert_tag_stmt, alloc, j);
    insert_tag_stmt.finalize();
    try db.exec("COMMIT");
    try db.exec(index_sql);

    var title_buf: std.ArrayList(u8) = .empty;
    defer title_buf.deinit(alloc);
    if (index_json) |j| try readTitleInto(alloc, &title_buf, alloc, j);

    try writeMeta(db, title_buf.items);
}
