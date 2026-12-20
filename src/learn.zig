// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! What the reader knows: a learner model built from an append-only log
//! of reading events, shared by gw-read and wns-reader so a lookup on the
//! tablet counts on the laptop too.
//!
//! **The log is the truth, the model is a cache.** Every lookup, every
//! "I know this" / "I don't", every quiz answer and every Anki card made
//! is one `Event`, one JSON line. `Model` is what folding those lines in
//! order gives, and it is never stored: change how a status is worked
//! out and the next start simply folds the same log the new way.
//!
//! **One file per device.** A device only ever appends to its own
//! `events-<device>.jsonl` and reads everybody's (`loadDir`). Two writers
//! never share a file, so pointing `dir` at a Syncthing folder already
//! syncs two readers without a conflict to resolve -- merging is the
//! union of the lines, deduplicated by `Event.id`. A sync server later
//! moves the same lines over HTTP instead of a shared folder.
//!
//! **Items.** What the model tracks is keyed by a string (`vocabKey`,
//! `grammarKey`): `vocab:<dictionary form>` and `grammar:<name>`. A
//! dictionary form rather than the text as written, so 食べた and
//! 食べない count against the same word; the deinflection reasons that
//! got there ("past", "negative") become grammar items of their own, so
//! the conjugation tracking comes free with the dictionary. The AI quiz
//! (quiz.zig) asks for its tags in the same two shapes.
//!
//! **Known, before there is any history.** A new reader has no events,
//! and highlighting every word as unknown would be useless. `Level` is a
//! JLPT-style baseline: every word at least as common as the level's
//! frequency rank counts as known until the log says otherwise. A rough
//! proxy (JLPT publishes no official list), but one every reader with a
//! ranked frequency dictionary already has.
//!
//! No UI and no network here: the apps decide when to `append` and how
//! to draw a `Status`.

const std = @import("std");
const dict = @import("dict.zig");
const lang = @import("lang.zig");

// ─── items ───────────────────────────────────────────────────────────

/// `vocab:<term>` for a dictionary headword. The reading is left out on
/// purpose: the AI quiz names words by their dictionary form alone, and
/// its tags have to land on the same items a lookup records.
pub fn vocabKey(alloc: std.mem.Allocator, term: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "vocab:{s}", .{term});
}

/// `grammar:<name>` with `name` lowercased and every run of anything but
/// letters, digits and non-ASCII squeezed to one `-`, so a deinflection
/// reason ("polite past") and an AI tag ("Polite_Past") meet on one key.
pub fn grammarKey(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "grammar:");
    var dash = false;
    for (name) |c| {
        const keep = std.ascii.isAlphanumeric(c) or c >= 0x80;
        if (!keep) {
            dash = out.items.len > "grammar:".len;
            continue;
        }
        if (dash) try out.append(alloc, '-');
        dash = false;
        try out.append(alloc, std.ascii.toLower(c));
    }
    return out.toOwnedSlice(alloc);
}

/// The grammar keys in a `dict.Hit.reason` ("causative, negative"), one
/// per reason, innermost first. Owned, as is each key.
pub fn reasonKeys(alloc: std.mem.Allocator, reason: ?[]const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |k| alloc.free(k);
        out.deinit(alloc);
    }
    const r = reason orelse return out.toOwnedSlice(alloc);
    var parts = std.mem.splitSequence(u8, r, ", ");
    while (parts.next()) |p| {
        const trimmed = std.mem.trim(u8, p, " ");
        if (trimmed.len == 0) continue;
        try out.append(alloc, try grammarKey(alloc, trimmed));
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeKeys(alloc: std.mem.Allocator, keys: []const []u8) void {
    for (keys) |k| alloc.free(k);
    alloc.free(keys);
}

// ─── level ───────────────────────────────────────────────────────────

/// The baseline a reader starts from: every word at least as common as
/// `knownRank` is known until the log says otherwise.
pub const Level = enum {
    none,
    n5,
    n4,
    n3,
    n2,
    n1,
    /// CEFR, for German, French and Spanish.
    a1,
    a2,
    b1,
    b2,
    c1,
    c2,

    /// The frequency rank (lower = more common) up to which a word counts
    /// as known. Cumulative vocabulary sizes commonly given for each
    /// level, rounded: approximate on purpose, since there is no official
    /// list and frequency only tracks it loosely anyway.
    pub fn knownRank(self: Level) ?i64 {
        return switch (self) {
            .none => null,
            .n5 => 800,
            .n4 => 1500,
            .n3 => 3750,
            .n2 => 6000,
            .n1 => 10000,
            // Rough vocabulary sizes per CEFR level; the same caveat.
            .a1 => 600,
            .a2 => 1200,
            .b1 => 2500,
            .b2 => 5000,
            .c1 => 9000,
            .c2 => 15000,
        };
    }

    /// The level system's name, as the AI prompts give it: "JLPT" or
    /// "CEFR". Empty for `none`.
    pub fn system(self: Level) []const u8 {
        return switch (self) {
            .none => "",
            .n5, .n4, .n3, .n2, .n1 => "JLPT",
            .a1, .a2, .b1, .b2, .c1, .c2 => "CEFR",
        };
    }

    /// "none", "n5" ... "n1", "a1" ... "c2", either case.
    pub fn parse(text: []const u8) ?Level {
        var buf: [4]u8 = undefined;
        if (text.len > buf.len) return null;
        return std.meta.stringToEnum(Level, std.ascii.lowerString(&buf, text));
    }

    pub fn label(self: Level) []const u8 {
        return switch (self) {
            .none => "none",
            .n5 => "N5",
            .n4 => "N4",
            .n3 => "N3",
            .n2 => "N2",
            .n1 => "N1",
            .a1 => "A1",
            .a2 => "A2",
            .b1 => "B1",
            .b2 => "B2",
            .c1 => "C1",
            .c2 => "C2",
        };
    }

    /// "The reader is at about JLPT N3." (or CEFR B1), the line the AI
    /// prompts add after their rules. Empty for `none`. Static.
    pub fn sentence(self: Level) []const u8 {
        return switch (self) {
            .none => "",
            inline else => |l| comptime "The reader is at about " ++ l.system() ++ " " ++ l.label() ++ ".",
        };
    }
};

// ─── events ──────────────────────────────────────────────────────────

pub const Kind = enum {
    /// A dictionary lookup: the reader didn't know `item` (or wasn't sure).
    lookup,
    /// The reader said outright whether they know `item` (`known`).
    mark,
    /// An answer to the AI's multiple-choice question about a bubble.
    quiz,
    /// An Anki card was made for `item`.
    card,
    /// The AI explained `item` in a follow-up chat about a bubble
    /// (chat.zig). Counts as needing help, like a lookup.
    explain,
};

/// One line of the log. Optional fields are left out of the JSON when
/// null, and unknown fields are ignored on the way back in, so a newer
/// app (or the sync server) can add fields without breaking an older one.
pub const Event = struct {
    /// Unique across every device: see `Log.newId`.
    id: []const u8,
    /// Wall-clock milliseconds since the epoch. Orders the merged log.
    ts: i64,
    device: []const u8,
    kind: Kind,
    /// `lookup`, `mark`, `card`: the vocab item.
    item: ?[]const u8 = null,
    /// `lookup`: the grammar items the deinflection went through.
    grammar: ?[]const []const u8 = null,
    /// `mark`: whether the reader says they know `item`.
    known: ?bool = null,
    /// `quiz`: whether the picked choice was the right one.
    correct: ?bool = null,
    /// `quiz`: the misunderstanding behind a wrong pick (`Choice.tag`).
    tags: ?[]const []const u8 = null,
    /// `quiz`: what the bubble tested (`Quiz.points`).
    items: ?[]const []const u8 = null,
    /// `explain`: the AI's `chat.Category` for `item`, and its one-line
    /// note on what it means in this bubble, kept for studying later.
    category: ?[]const u8 = null,
    note: ?[]const u8 = null,
    /// Where it happened: the book's title (never a path), the 1-based
    /// page, the block index, and the bubble's text.
    book: ?[]const u8 = null,
    page: ?u32 = null,
    block: ?u32 = null,
    text: ?[]const u8 = null,
};

/// `ev` as one log line, newline included. Owned.
pub fn encodeLine(alloc: std.mem.Allocator, ev: Event) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(ev, .{ .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

/// One log line back into an `Event`, everything allocated in `arena`.
pub fn parseLine(arena: std.mem.Allocator, line: []const u8) !Event {
    return std.json.parseFromSliceLeaky(Event, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

/// `events-<device>.jsonl`, with anything in `device` that isn't safe in
/// a file name replaced by `_`. Owned.
pub fn fileName(alloc: std.mem.Allocator, device: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(alloc, "events-{s}.jsonl", .{device});
    for (name["events-".len .. name.len - ".jsonl".len]) |*c| {
        const ok = std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_' or c.* == '.';
        if (!ok) c.* = '_';
    }
    return name;
}

/// This device's end of the log: appends events to its own file in `dir`.
pub const Log = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: []u8,
    device: []u8,
    /// `dir`/`fileName(device)`.
    path: []u8,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, device: []const u8) !Log {
        const d = try alloc.dupe(u8, dir);
        errdefer alloc.free(d);
        const dev = try alloc.dupe(u8, if (device.len > 0) device else "device");
        errdefer alloc.free(dev);
        const name = try fileName(alloc, dev);
        defer alloc.free(name);
        const path = try std.fs.path.join(alloc, &.{ d, name });
        return .{ .alloc = alloc, .io = io, .dir = d, .device = dev, .path = path };
    }

    pub fn deinit(self: *Log) void {
        self.alloc.free(self.dir);
        self.alloc.free(self.device);
        self.alloc.free(self.path);
        self.* = undefined;
    }

    /// A fresh event id: the timestamp and 64 random bits, in hex. Unique
    /// enough across a handful of devices without coordinating them.
    pub fn newId(self: *const Log, buf: *[33]u8, ts: i64) []const u8 {
        var rnd: [8]u8 = undefined;
        self.io.random(&rnd);
        const t: u64 = @bitCast(ts);
        return std.fmt.bufPrint(buf, "{x:0>16}{x:0>16}", .{ t, std.mem.readInt(u64, &rnd, .little) }) catch unreachable;
    }

    /// Wall-clock milliseconds, for `Event.ts`.
    pub fn now(self: *const Log) i64 {
        return std.Io.Clock.real.now(self.io).toMilliseconds();
    }

    /// Appends `ev` to this device's file, creating the directory and the
    /// file the first time. `ev.device` is overwritten with this log's.
    pub fn append(self: *Log, ev: Event) !void {
        var e = ev;
        e.device = self.device;
        const line = try encodeLine(self.alloc, e);
        defer self.alloc.free(line);

        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, self.dir) catch {};
        var file = try cwd.createFile(self.io, self.path, .{ .truncate = false });
        defer file.close(self.io);
        const end = try file.length(self.io);
        try file.writePositionalAll(self.io, line, end);
    }
};

/// Every event in every `events-*.jsonl` in `dir`, oldest first, each id
/// once. Everything is allocated in `arena`. A line that doesn't parse
/// (a half-written last line, a kind from a newer app) is skipped, not an
/// error; a missing directory is an empty log.
pub fn loadDir(arena: std.mem.Allocator, io: std.Io, dir: []const u8) ![]Event {
    var events: std.ArrayList(Event) = .empty;
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return events.items;
    defer handle.close(io);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var it = handle.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "events-") or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const bytes = handle.readFileAlloc(io, entry.name, arena, .limited(256 * 1024 * 1024)) catch continue;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const ev = parseLine(arena, line) catch continue;
            const gop = try seen.getOrPut(arena, ev.id);
            if (gop.found_existing) continue;
            try events.append(arena, ev);
        }
    }
    sortEvents(events.items);
    return events.items;
}

/// Oldest first; ties broken by id so every device folds the same order.
pub fn sortEvents(events: []Event) void {
    std.mem.sort(Event, events, {}, struct {
        fn lessThan(_: void, a: Event, b: Event) bool {
            if (a.ts != b.ts) return a.ts < b.ts;
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.lessThan);
}

// ─── model ───────────────────────────────────────────────────────────

/// How a word shows to the reader. `learning` is "has needed help": looked
/// up, got wrong in a quiz, carded, or marked unknown.
pub const Status = enum { unknown, learning, known };

/// One item's history, folded from the log.
pub const ItemState = struct {
    lookups: u32 = 0,
    /// Times the AI explained it in a follow-up chat.
    explains: u32 = 0,
    /// Quiz answers: bubbles that tested this item and were answered
    /// right, and wrong picks that blamed this item.
    correct: u32 = 0,
    wrong: u32 = 0,
    cards: u32 = 0,
    /// The latest explicit mark and when it was made.
    mark: ?bool = null,
    mark_ts: i64 = 0,
    /// When it last needed help (a lookup, an explanation or a wrong pick).
    help_ts: i64 = 0,
    last_ts: i64 = 0,

    /// How much trouble this item is giving, for `Model.weakest`: help
    /// needed counts for, right answers against.
    pub fn trouble(self: ItemState) i64 {
        return @as(i64, self.lookups) + @as(i64, self.explains) + 2 * @as(i64, self.wrong) - @as(i64, self.correct);
    }
};

pub const Model = struct {
    alloc: std.mem.Allocator,
    level: Level,
    /// Keys owned.
    items: std.StringHashMapUnmanaged(ItemState) = .empty,
    events: usize = 0,

    pub fn init(alloc: std.mem.Allocator, level: Level) Model {
        return .{ .alloc = alloc, .level = level };
    }

    pub fn deinit(self: *Model) void {
        var it = self.items.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.items.deinit(self.alloc);
        self.* = undefined;
    }

    fn entry(self: *Model, key: []const u8) !*ItemState {
        const gop = try self.items.getOrPut(self.alloc, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.alloc.dupe(u8, key) catch |err| {
                self.items.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = .{};
        }
        return gop.value_ptr;
    }

    /// Folds one event in. Events must arrive oldest first (`loadDir`
    /// sorts them; a live app appends in order anyway).
    pub fn apply(self: *Model, ev: Event) !void {
        self.events += 1;
        switch (ev.kind) {
            .lookup => {
                if (ev.item) |k| {
                    const s = try self.entry(k);
                    s.lookups += 1;
                    s.help_ts = ev.ts;
                    s.last_ts = ev.ts;
                }
                for (ev.grammar orelse &.{}) |k| {
                    const s = try self.entry(k);
                    s.lookups += 1;
                    s.help_ts = ev.ts;
                    s.last_ts = ev.ts;
                }
            },
            .mark => {
                const k = ev.item orelse return;
                const s = try self.entry(k);
                s.mark = ev.known orelse return;
                s.mark_ts = ev.ts;
                s.last_ts = ev.ts;
            },
            .card => {
                const k = ev.item orelse return;
                const s = try self.entry(k);
                s.cards += 1;
                s.last_ts = ev.ts;
            },
            .explain => {
                const k = ev.item orelse return;
                const s = try self.entry(k);
                s.explains += 1;
                s.help_ts = ev.ts;
                s.last_ts = ev.ts;
            },
            .quiz => {
                if (ev.correct orelse false) {
                    for (ev.items orelse &.{}) |k| {
                        const s = try self.entry(k);
                        s.correct += 1;
                        s.last_ts = ev.ts;
                    }
                } else {
                    for (ev.tags orelse &.{}) |k| {
                        const s = try self.entry(k);
                        s.wrong += 1;
                        s.help_ts = ev.ts;
                        s.last_ts = ev.ts;
                    }
                }
            },
        }
    }

    pub fn get(self: *const Model, key: []const u8) ?ItemState {
        return self.items.get(key);
    }

    /// How `key` shows. `frequency` is the word's raw number from the
    /// frequency dictionary, read with `order`; the level baseline only
    /// applies to a `rank` list, since a raw count says nothing about
    /// where a word sits among the others.
    ///
    /// The newer of "marked" and "needed help" wins: marking a word known
    /// clears earlier lookups, and looking it up again afterwards says the
    /// mark was optimistic.
    pub fn status(self: *const Model, key: []const u8, frequency: ?i64, order: dict.FrequencyOrder) Status {
        if (self.items.get(key)) |s| {
            if (s.mark) |m| if (s.mark_ts >= s.help_ts) return if (m) .known else .learning;
            if (s.lookups > 0 or s.explains > 0 or s.wrong > 0 or s.cards > 0 or s.mark != null) return .learning;
        }
        if (self.baselineKnown(frequency, order)) return .known;
        return .unknown;
    }

    fn baselineKnown(self: *const Model, frequency: ?i64, order: dict.FrequencyOrder) bool {
        const cutoff = self.level.knownRank() orelse return false;
        if (order != .rank) return false;
        const f = frequency orelse return false;
        return f <= cutoff;
    }

    pub const Weak = struct { key: []const u8, state: ItemState };

    /// The `n` items giving the most trouble, worst first; only items
    /// with any trouble at all. Keys borrow from the model. Owned slice.
    pub fn weakest(self: *const Model, alloc: std.mem.Allocator, n: usize) ![]Weak {
        var all: std.ArrayList(Weak) = .empty;
        defer all.deinit(alloc);
        var it = self.items.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.trouble() <= 0) continue;
            if (e.value_ptr.mark) |m| if (m and e.value_ptr.mark_ts >= e.value_ptr.help_ts) continue;
            try all.append(alloc, .{ .key = e.key_ptr.*, .state = e.value_ptr.* });
        }
        std.mem.sort(Weak, all.items, {}, struct {
            fn lessThan(_: void, a: Weak, b: Weak) bool {
                const ta = a.state.trouble();
                const tb = b.state.trouble();
                if (ta != tb) return ta > tb;
                if (a.state.last_ts != b.state.last_ts) return a.state.last_ts > b.state.last_ts;
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lessThan);
        const keep = @min(n, all.items.len);
        return alloc.dupe(Weak, all.items[0..keep]);
    }
};

// ─── scanning a bubble ───────────────────────────────────────────────

/// One word found in a bubble's text.
pub const Token = struct {
    /// Byte span in the scanned text.
    start: usize,
    len: usize,
    /// `vocabKey` of the dictionary form. Owned.
    key: []u8,
    /// The frequency dictionary's raw number, when it had one.
    frequency: ?i64,
    /// `reasonKeys` of the deinflection that reached it. Owned.
    grammar: [][]u8,

    pub fn deinit(self: Token, alloc: std.mem.Allocator) void {
        alloc.free(self.key);
        freeKeys(alloc, self.grammar);
    }
};

pub fn freeTokens(alloc: std.mem.Allocator, tokens: []const Token) void {
    for (tokens) |t| t.deinit(alloc);
    alloc.free(tokens);
}

/// Splits `text` into the words a reader would look up, greedily: at each
/// position the best `dict.lookup` hit is taken and the scan jumps past
/// it; a position nothing matches is skipped one character at a time.
/// Punctuation and Latin are skipped without a lookup. Good enough to say
/// which words in a bubble are new; not a morphological analyser (a
/// particle can glue onto the word before it when the dictionary has the
/// longer phrase).
pub fn scan(
    alloc: std.mem.Allocator,
    d: *dict.Dict,
    freq: ?*dict.Dict,
    order: dict.FrequencyOrder,
    text: []const u8,
) ![]Token {
    return scanIn(alloc, d, freq, order, .ja, text);
}

/// `scan` in `language`. A spaced language's text is looked up a word at
/// a time (`dict.lookupIn`, without German's reach for a separated
/// prefix, which would swallow the words in between, or its compound
/// parts and same-stem guesses, which aren't the word as written), so a phrase entry
/// ("il y a") is one token and anything else is one word.
pub fn scanIn(
    alloc: std.mem.Allocator,
    d: *dict.Dict,
    freq: ?*dict.Dict,
    order: dict.FrequencyOrder,
    language: lang.Language,
    text: []const u8,
) ![]Token {
    if (language.spaced()) return scanWords(alloc, d, freq, order, language, text);
    var out: std.ArrayList(Token) = .empty;
    errdefer {
        for (out.items) |t| t.deinit(alloc);
        out.deinit(alloc);
    }
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + n, text.len);
        const cp = std.unicode.utf8Decode(text[i..end]) catch 0xFFFD;
        if (!isJapaneseWordChar(cp)) {
            i = end;
            continue;
        }
        const m = (try dict.lookup(alloc, d, freq, order, text[i..])) orelse {
            i = end;
            continue;
        };
        defer m.deinit(alloc);
        const hit = m.hits[m.groups[0].primary];
        const len = @max(hit.source_len, end - i);
        const key = try vocabKey(alloc, hit.entry.term);
        errdefer alloc.free(key);
        const grammar = try reasonKeys(alloc, hit.reason);
        errdefer freeKeys(alloc, grammar);
        try out.append(alloc, .{ .start = i, .len = len, .key = key, .frequency = hit.frequency, .grammar = grammar });
        i += len;
    }
    return out.toOwnedSlice(alloc);
}

fn scanWords(
    alloc: std.mem.Allocator,
    d: *dict.Dict,
    freq: ?*dict.Dict,
    order: dict.FrequencyOrder,
    language: lang.Language,
    text: []const u8,
) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer {
        for (out.items) |t| t.deinit(alloc);
        out.deinit(alloc);
    }
    var i: usize = 0;
    while (i < text.len) {
        const here = lang.decodeAt(text, i);
        if (!lang.isLatinLetter(here.cp)) {
            i += here.len;
            continue;
        }
        // The word's own extent, for when nothing matches it.
        var word_end = i;
        while (word_end < text.len) {
            const c = lang.decodeAt(text, word_end);
            if (!language.isWordChar(c.cp)) break;
            word_end += c.len;
        }
        const m = (try dict.lookupIn(alloc, d, freq, order, language, text[i..], .{ .separable = false, .compounds = false, .stems = false })) orelse {
            i = word_end;
            continue;
        };
        defer m.deinit(alloc);
        const hit = m.hits[m.groups[0].primary];
        const len = @max(hit.source_len, 1);
        const key = try vocabKey(alloc, hit.entry.term);
        errdefer alloc.free(key);
        const grammar = try reasonKeys(alloc, hit.reason);
        errdefer freeKeys(alloc, grammar);
        try out.append(alloc, .{ .start = i, .len = len, .key = key, .frequency = hit.frequency, .grammar = grammar });
        i += len;
    }
    return out.toOwnedSlice(alloc);
}

/// Kana, kanji and the long-vowel mark: the characters a word can start
/// with. Everything else (punctuation, brackets, Latin, digits) is
/// skipped by `scan`.
pub fn isJapaneseWordChar(cp: u21) bool {
    return lang.isJapaneseWordChar(cp);
}
