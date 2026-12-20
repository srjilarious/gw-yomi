// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

// `dict.search` and what it stands on: the folded spellings, the prefix
// and typo matching over them, and the schema 7 migration that adds them
// to an index built before.

const std = @import("std");
const testz = @import("testz");
const yomi = @import("gw_yomi");
const dict = yomi.dict;
const fold = yomi.fold;
const fuzzy = yomi.fuzzy;

// ─── fold ────────────────────────────────────────────────────────────────

pub fn foldTakesOutCaseUmlautsAccentsAndKatakanaTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const cases = [_][2][]const u8{
        .{ "Kläffen", "klaeffen" },
        .{ "Straße", "strasse" },
        .{ "Café", "cafe" },
        .{ "niño", "nino" },
        .{ "Œuvre", "oeuvre" },
        .{ "ネコ", "ねこ" },
        .{ "Haus\u{AD}tür", "haustuer" },
    };
    for (cases) |c| {
        const got = try fold.fold(alloc, c[0]);
        defer alloc.free(got);
        try testz.expectEqualStr(got, c[1]);
    }
}

// ─── fuzzy ───────────────────────────────────────────────────────────────

const words = [_][]const u8{ "hund", "klaeffen", "klaeffend", "klaeffer", "klaffen", "kleffen", "laufen", "ねこ", "ねご" };

pub fn fuzzyFindsSpellingsWithinTheEditLimitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const index = try fuzzy.Index.fromSorted(alloc, &words);
    defer index.deinit(alloc);

    // klaeffen with an f dropped, klaffen with the e changed; klaeffer
    // is two away.
    const dropped = try fuzzy.typoMatches(alloc, index, "klaefen", 1, 100);
    defer alloc.free(dropped);
    try testz.expectEqual(dropped.len, 2);
    try testz.expectEqualStr(index.get(dropped[0].spelling), "klaeffen");
    try testz.expectEqualStr(index.get(dropped[1].spelling), "klaffen");
    try testz.expectEqual(dropped[0].distance, 1);

    // Two neighbours swapped is one edit.
    const swapped = try fuzzy.typoMatches(alloc, index, "kalffen", 1, 100);
    defer alloc.free(swapped);
    try testz.expectEqual(swapped.len, 1);
    try testz.expectEqualStr(index.get(swapped[0].spelling), "klaffen");

    // A kana counts one edit, not three bytes' worth.
    const kana = try fuzzy.typoMatches(alloc, index, "ねこ", 1, 100);
    defer alloc.free(kana);
    try testz.expectEqual(kana.len, 2);
}

pub fn fuzzyFindsCompletionsShortestFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const index = try fuzzy.Index.fromSorted(alloc, &words);
    defer index.deinit(alloc);
    const got = try fuzzy.prefixMatches(alloc, index, "klaeff", 10);
    defer alloc.free(got);
    try testz.expectEqual(got.len, 3);
    try testz.expectEqualStr(index.get(got[0]), "klaeffen");
    try testz.expectEqualStr(index.get(got[1]), "klaeffer");
    try testz.expectEqualStr(index.get(got[2]), "klaeffend");
}

// ─── dict.search ─────────────────────────────────────────────────────────

const de_bank =
    \\[["kläffen","","v weak","v",0,["to yap"],0,""],
    \\ ["Kläffer","","n masc","n",0,["yapper"],0,""],
    \\ ["klaffen","","v weak","v",0,["to gape"],0,""],
    \\ ["Haus","","n neut strong","n",0,["house"],0,""],
    \\ ["Häuser","","non-lemma","n",0,[["Haus",["nominative plural"]]],0,""],
    \\ ["Hausaufgabe","","n fem","n",0,["homework"],0,""]]
;

pub fn searchFindsTheFoldedSpellingAndItsCompletionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    // Typed without the umlaut, the German way: kläffen exactly, then
    // what it starts.
    const m = (try dict.search(alloc, &d, null, .rank, .de, "klaeff", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "kläffen");
    try testz.expectEqualStr(m.hits[1].entry.term, "Kläffer");
    try testz.expectTrue(m.hits[0].reason == null);
}

pub fn searchFindsATypoAfterTheExactMatchTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    // "klaffen" is a word of its own; kläffen (klaeffen) is one edit on.
    const m = (try dict.search(alloc, &d, null, .rank, .de, "klaffen", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "klaffen");
    try testz.expectTrue(m.hits[0].exact);
    try testz.expectEqualStr(m.hits[1].entry.term, "kläffen");
    try testz.expectEqualStr(m.hits[1].reason.?, "1 edit");

    // Typos off: only the word itself.
    const plain = (try dict.search(alloc, &d, null, .rank, .de, "klaffen", .{ .typos = false })).?;
    defer plain.deinit(alloc);
    try testz.expectEqual(plain.hits.len, 1);
}

pub fn searchShowsAFormRowAsItsLemmaTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.search(alloc, &d, null, .rank, .de, "haeuser", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "Haus");
    try testz.expectEqualStr(m.hits[0].reason.?, "Häuser: nominative plural");
}

pub fn searchFindsJapaneseByKatakanaReadingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const ja_bank =
        \\[["猫","ねこ","","n",0,["cat"],1,""]]
    ;
    var d = try dict.openMemory(alloc, &.{ja_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.search(alloc, &d, null, .rank, .ja, "ネコ", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "猫");
}

pub fn searchFindsNothingForNothingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    try testz.expectTrue((try dict.search(alloc, &d, null, .rank, .de, "  ", .{})) == null);
    try testz.expectTrue((try dict.search(alloc, &d, null, .rank, .de, "xyzzy", .{})) == null);
}

// ─── index states and migration ──────────────────────────────────────────

/// A finished schema 6 index (no `search` table) with two rows.
fn writeSchema6Index(io: std.Io, dir_path: []const u8, schema: []const u8) !void {
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dir_path, dict.db_file_name }, 0);
    var db = try yomi.sqlite.Db.open(path, yomi.sqlite.OPEN_READWRITE | yomi.sqlite.OPEN_CREATE);
    defer db.close();
    try db.exec(
        \\CREATE TABLE entries (id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL,
        \\  rules TEXT NOT NULL, glossary TEXT NOT NULL, sequence INTEGER NOT NULL, score INTEGER NOT NULL,
        \\  sense_tags TEXT NOT NULL, tags TEXT NOT NULL, headline TEXT NOT NULL DEFAULT '',
        \\  redirects TEXT NOT NULL DEFAULT '');
        \\CREATE TABLE tags (name TEXT PRIMARY KEY, category TEXT NOT NULL, ord INTEGER NOT NULL, notes TEXT NOT NULL);
        \\CREATE TABLE term_meta (id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL, frequency INTEGER NOT NULL, display TEXT NOT NULL);
        \\CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        \\INSERT INTO entries (term, reading, rules, glossary, sequence, score, sense_tags, tags)
        \\  VALUES ('kläffen', 'kläffen', 'v', 'to yap', 0, 0, '', ''),
        \\         ('猫', 'ねこ', '', 'cat', 1, 0, '', '');
        \\INSERT INTO meta VALUES ('title', 'Old'), ('complete', '1');
    );
    var stmt = try db.prepare("INSERT INTO meta VALUES ('schema', ?)");
    defer stmt.finalize();
    try stmt.bindText(1, schema);
    _ = try stmt.step();
}

pub fn migrationAddsSearchToASchema6IndexTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/search_migrate_test";
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try writeSchema6Index(io, dir_path, "6");
    try testz.expectTrue(try dict.indexState(alloc, dir_path) == .upgradable);

    var migration = switch (try dict.openOrBeginBuild(alloc, io, dir_path)) {
        .upgrading => |m| m,
        .ready => |r| {
            var d = r;
            d.deinit();
            return error.NotMigrating;
        },
        .building => |b| {
            var builder = b;
            builder.deinit();
            return error.NotMigrating;
        },
    };
    try testz.expectEqual(migration.total, 2);
    try migration.step();
    try testz.expectTrue(migration.isDone());
    try testz.expectEqual(migration.done, 2);
    var d = try migration.finish();
    defer d.deinit();
    try testz.expectTrue(try dict.indexState(alloc, dir_path) == .ready);

    const m = (try dict.search(alloc, &d, null, .rank, .de, "klaeffen", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "kläffen");
}

pub fn migrationAbandonedLeavesTheIndexAsItWasTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/search_abandon_test";
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try writeSchema6Index(io, dir_path, "6");
    var migration = try dict.Migration.begin(alloc, dir_path);
    try migration.step();
    migration.deinit();
    try testz.expectTrue(try dict.indexState(alloc, dir_path) == .upgradable);
}

pub fn outdatedIndexWithNoBanksIsLeftAloneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/search_outdated_test";
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    // Too old to migrate, and nothing to rebuild it from.
    try writeSchema6Index(io, dir_path, "3");
    try testz.expectTrue(try dict.indexState(alloc, dir_path) == .outdated);
    if (dict.openOrBeginBuild(alloc, io, dir_path)) |_| {
        return error.ExpectedIndexOutdated;
    } else |err| try testz.expectTrue(err == error.IndexOutdated);
    // Still there, still as it was.
    try testz.expectTrue(try dict.indexState(alloc, dir_path) == .outdated);
}

pub fn indexStateOfAMissingIndexTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectTrue(try dict.indexState(alloc, "zig-cache/tmp/no_such_dictionary") == .missing);
}

pub fn searchListsTheDeinflectedWordAfterTheExactSpellingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    // Not a spelling in the dictionary, but a tap on it would find
    // kläffen: so does the search, first, with the rules as the reason.
    const m = (try dict.search(alloc, &d, null, .rank, .de, "kläffende", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "kläffen");
    try testz.expectEqualStr(m.hits[0].reason.?, "present participle, declined");

    // Off: only near spellings.
    const near = (try dict.search(alloc, &d, null, .rank, .de, "kläffende", .{ .deinflect = false })).?;
    defer near.deinit(alloc);
    try testz.expectTrue(near.hits[0].reason != null and !std.mem.eql(u8, near.hits[0].reason.?, "present participle, declined"));
}

pub fn searchPutsTheSpellingAsTypedFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const es_bank =
        \\[["año","","n masc","n",0,["year"],0,""],
        \\ ["ano","","n masc","n",0,["anus"],0,""]]
    ;
    var d = try dict.openMemory(alloc, &.{es_bank}, &.{}, null);
    defer d.deinit();
    // Both fold to "ano"; the one typed comes first, either way round.
    const year = (try dict.search(alloc, &d, null, .rank, .es, "año", .{})).?;
    defer year.deinit(alloc);
    try testz.expectEqualStr(year.hits[0].entry.term, "año");
    try testz.expectEqualStr(year.hits[1].entry.term, "ano");
    const other = (try dict.search(alloc, &d, null, .rank, .es, "Ano", .{})).?;
    defer other.deinit(alloc);
    try testz.expectEqualStr(other.hits[0].entry.term, "ano");
}

const de_stem_bank =
    \\[["beeidigen","","v weak","v",0,["to swear to"],0,""],
    \\ ["beeidigt","","non-lemma","v",0,[["beeidigen",["past participle"]]],0,""],
    \\ ["beenden","","v weak","v",0,["to end"],0,""],
    \\ ["Haus","","n neut","n",0,["house"],0,""],
    \\ ["Hauses","","non-lemma","n",0,[["Haus",["genitive singular"]]],0,""],
    \\ ["Hausarzt","","n masc","n",0,["family doctor"],0,""]]
;

pub fn searchGuessesFromTheStemOfAnUnknownSpellingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_stem_bank}, &.{}, null);
    defer d.deinit();
    // No beeiden: beeidigen shares its stem, and comes before beenden,
    // a typo away.
    const m = (try dict.search(alloc, &d, null, .rank, .de, "beeiden", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "beeidigen");
    try testz.expectEqualStr(m.hits[0].reason.?, "same stem beeid-");
    try testz.expectEqualStr(m.hits[1].entry.term, "beenden");

    // A spelling the dictionary has gets no guesses: not Hausarzt.
    const known = (try dict.search(alloc, &d, null, .rank, .de, "Hauses", .{})).?;
    defer known.deinit(alloc);
    for (known.hits) |h| try testz.expectNotEqualStr(h.entry.term, "Hausarzt");
}
