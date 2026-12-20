// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

// German, French and Spanish: language codes and detection, the lookup
// variants and word boundaries, the Wiktionary dictionaries' rows, and
// deinflection through them. The term bank rows are trimmed copies of
// real wty (wiktionary-to-yomitan) rows.

const std = @import("std");
const testz = @import("testz");
const yomi = @import("gw_yomi");
const lang = yomi.lang;
const latin = yomi.latin;
const dict = yomi.dict;
const sentences = yomi.sentences;
const learn = yomi.learn;

// ─── lang ────────────────────────────────────────────────────────────────

pub fn langParsesIsoCodesAndTagsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(lang.Language.parse("de") == .de);
    try testz.expectTrue(lang.Language.parse("de-AT") == .de);
    try testz.expectTrue(lang.Language.parse("GER") == .de);
    try testz.expectTrue(lang.Language.parse("fra") == .fr);
    try testz.expectTrue(lang.Language.parse("fr_CA") == .fr);
    try testz.expectTrue(lang.Language.parse("es-419") == .es);
    try testz.expectTrue(lang.Language.parse("jpn") == .ja);
    try testz.expectTrue(lang.Language.parse(" ja ") == .ja);
    try testz.expectTrue(lang.Language.parse("en") == null);
    try testz.expectTrue(lang.Language.parse("und") == null);
    try testz.expectTrue(lang.Language.parse("") == null);
}

pub fn langDetectsTheFourLanguagesAndNotEnglishTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(lang.detect("Der Mann ging nach Hause, und die Kinder spielten im Garten. Er hat es nicht gesehen, aber sie war auch dort.") == .de);
    try testz.expectTrue(lang.detect("Il était une fois une petite fille qui vivait dans les bois avec sa mère. Elle ne savait pas que le loup était là.") == .fr);
    try testz.expectTrue(lang.detect("El hombre caminaba por la calle con su perro. Pero cuando llegó a la casa, ya no había nadie y todo estaba oscuro.") == .es);
    try testz.expectTrue(lang.detect("吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。") == .ja);
    try testz.expectTrue(lang.detect("The man walked home and the children played in the garden while it was still light.") == null);
    try testz.expectTrue(lang.detect("Hallo") == null);
}

pub fn langWordStartSnapsBackToTheWordTest(_: std.Io, _: std.mem.Allocator) !void {
    const text = "Er fängt an.";
    // "fängt" starts at byte 3; a tap on its "n" (byte 6) snaps back.
    try testz.expectEqual(lang.wordStart(.de, text, 6), 3);
    try testz.expectEqual(lang.wordStart(.de, text, 3), 3);
    // A space stays where it is.
    try testz.expectEqual(lang.wordStart(.de, text, 2), 2);
    // An apostrophe ends the word before it.
    const fr = "l’homme";
    try testz.expectEqual(lang.wordStart(.fr, fr, 5), 4);
    try testz.expectEqual(lang.wordStart(.fr, fr, 0), 0);
    // Japanese never moves.
    try testz.expectEqual(lang.wordStart(.ja, "食べる", 3), 3);
}

pub fn langFoldsLatinCaseTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(lang.foldCase('Ä'), 'ä');
    try testz.expectEqual(lang.foldCase('É'), 'é');
    try testz.expectEqual(lang.foldCase(0x152), 0x153); // Œ
    try testz.expectEqual(lang.foldCase(0x1E9E), 'ß');
    try testz.expectEqual(lang.upperCase('ñ'), 'Ñ');
    try testz.expectEqual(lang.upperCase('ß'), 'ß');
}

// ─── latin ───────────────────────────────────────────────────────────────

fn hasVariant(vs: []const latin.Variant, text: []const u8, steps: u8) bool {
    for (vs) |v| if (std.mem.eql(u8, v.text, text) and v.steps == steps) return true;
    return false;
}

pub fn latinVariantsCleanUpAndFoldCaseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // A soft hyphen inside the word is dropped at no cost.
    const vs = try latin.variants(arena.allocator(), .de, "Haus\u{AD}tür");
    try testz.expectEqualStr(vs[0].text, "Haustür");
    try testz.expectEqual(vs[0].steps, 0);
    try testz.expectTrue(hasVariant(vs, "haustür", 1));
    const caps = try latin.variants(arena.allocator(), .de, "HAUS");
    try testz.expectTrue(hasVariant(caps, "Haus", 1));
    try testz.expectTrue(hasVariant(caps, "haus", 1));
}

pub fn latinVariantsUnelideFrenchTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const vs = try latin.variants(arena.allocator(), .fr, "L’homme");
    try testz.expectEqualStr(vs[0].text, "L'homme");
    try testz.expectTrue(hasVariant(vs, "homme", 1));
    try testz.expectTrue(hasVariant(vs, "l'homme", 1));
    const qu = try latin.variants(arena.allocator(), .fr, "qu'il");
    try testz.expectTrue(hasVariant(qu, "il", 1));
    // Not an elision: nothing stripped.
    try testz.expectTrue(latin.unelided("aujourd'hui") == null);
}

pub fn latinVariantsStripSpanishAccentsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const vs = try latin.variants(arena.allocator(), .es, "pídeselo");
    try testz.expectTrue(hasVariant(vs, "pideselo", 1));
    // ñ is a letter of its own and keeps its tilde.
    const n = try latin.variants(arena.allocator(), .es, "año");
    for (n) |v| try testz.expectTrue(std.mem.indexOf(u8, v.text, "ñ") != null);
}

pub fn latinWordEndsJoinsPhrasesAndStopsAtPunctuationTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const ends = try latin.wordEnds(a, .fr, "il y a longtemps, dit-il", 6);
    try testz.expectEqual(ends.len, 4);
    try testz.expectEqual(ends[0], 2); // "il"
    try testz.expectEqual(ends[2], 6); // "il y a"
    try testz.expectEqual(ends[3], 16); // stops at the comma
    const elided = try latin.wordEnds(a, .fr, "l’homme est", 6);
    try testz.expectEqual(elided[0], "l’".len);
    try testz.expectEqual(elided[1], "l’homme".len);
    const hyphen = try latin.wordEnds(a, .fr, "dit-elle.", 6);
    try testz.expectEqual(hyphen.len, 2);
    try testz.expectEqual(hyphen[1], "dit-elle".len);
}

// ─── dict: Wiktionary rows ──────────────────────────────────────────────

const de_bank =
    \\[["Haus","","n neut strong","n",0,[{"type":"structured-content","content":[
    \\  {"tag":"div","content":[{"tag":"div","data":{"content":"preamble"},"content":[
    \\    {"tag":"details","data":{"content":"details-entry-Grammar"},"content":[
    \\      {"tag":"summary","data":{"content":"summary-entry"},"content":"Grammar"},
    \\      {"tag":"div","data":{"content":"Grammar-content"},"content":"Haus n (strong, genitive Hauses, plural Häuser)"}]},
    \\    {"tag":"details","data":{"content":"details-entry-Etymology"},"content":[
    \\      {"tag":"summary","data":{"content":"summary-entry"},"content":"Etymology"},
    \\      {"tag":"div","data":{"content":"Etymology-content"},"content":"From Middle High German hūs."}]}]}]},
    \\  {"tag":"ol","data":{"content":"glosses"},"content":[
    \\    {"tag":"li","content":[{"tag":"div","content":["house, building",
    \\      {"tag":"details","data":{"content":"details-entry-examples"},"content":[
    \\        {"tag":"summary","data":{"content":"summary-entry"},"content":"1 example"},
    \\        {"tag":"div","data":{"content":"extra-info"},"content":"In dem Haus haben wir gewohnt."}]}]}]},
    \\    {"tag":"li","content":[{"tag":"div","content":[
    \\      {"tag":"div","data":{"content":"tags"},"content":[{"tag":"span","title":"figurative","data":{"content":"tag","category":"usage"},"content":"fig"}]},
    \\      "household"]}]}]},
    \\  {"tag":"div","data":{"content":"backlink"},"content":"Wiktionary"}]}],0,""],
    \\ ["Haus","","name neut prop-n","",0,[{"type":"structured-content","content":[{"tag":"ol","data":{"content":"glosses"},"content":[{"tag":"li","content":"a municipality of Styria"}]}]}],0,""],
    \\ ["Häuser","","non-lemma","n",0,[["Haus",["nominative plural"]]],0,""],
    \\ ["fangen","","v strong","v",0,["to catch"],0,""],
    \\ ["fängt","","non-lemma","v",0,[["fangen",["third-person singular present"]]],0,""],
    \\ ["anfangen","","v strong","v",0,["to begin"],0,""],
    \\ ["machen","","v weak","v",0,["to make"],0,""],
    \\ ["aufmachen","","v weak","v",0,["to open"],0,""],
    \\ ["schön","","adj","adj",0,["beautiful"],0,""],
    \\ ["schönen","","non-lemma","adj",0,[["schön",["weak dative singular"]]],0,""],
    \\ ["bekannt","","adj","adj",0,["known"],0,""],
    \\ ["kläffen","","v weak","v",0,["to yap"],0,""],
    \\ ["lächeln","","v weak","v",0,["to smile"],0,""],
    \\ ["beeiden","","v weak","v",0,["to swear to"],0,""],
    \\ ["verkaufen","","v weak","v",0,["to sell"],0,""],
    \\ ["arbeiten","","v weak","v",0,["to work"],0,""],
    \\ ["studieren","","v weak","v",0,["to study"],0,""],
    \\ ["gefangen","","non-lemma","v",0,[["fangen",["past participle"]]],0,""],
    \\ ["Hund","","n masc strong","n",0,["dog"],0,""],
    \\ ["Hunde","","non-lemma","n",0,[["Hund",["nominative plural"]]],0,""],
    \\ ["Ende","","n neut strong","n",0,["end"],0,""]]
;

pub fn dictReadsAWiktionaryEntryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Haus", .{})).?;
    defer m.deinit(alloc);
    const e = m.hits[0].entry;
    try testz.expectEqualStr(e.headline, "Haus n (strong, genitive Hauses, plural Häuser)");
    // One sense per `li`, examples and etymology left out, badges kept.
    try testz.expectEqual(e.glossary.len, 2);
    try testz.expectEqualStr(e.glossary[0], "house, building");
    try testz.expectEqualStr(e.glossary[1], "household");
    try testz.expectEqual(e.sense_tags[1].len, 1);
    try testz.expectEqualStr(e.sense_tags[1][0].label, "fig");
    try testz.expectEqualStr(e.sense_tags[1][0].category, "usage");
}

pub fn dictFollowsAFormRowToItsLemmaTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Häuser", .{})).?;
    defer m.deinit(alloc);
    // The form row itself isn't an answer, and the noun's part of speech
    // keeps the place name out.
    try testz.expectEqual(m.hits.len, 1);
    try testz.expectEqualStr(m.hits[0].entry.term, "Haus");
    try testz.expectEqualStr(m.hits[0].entry.rules, "n");
    try testz.expectEqualStr(m.hits[0].reason.?, "nominative plural");
    try testz.expectEqual(m.hits[0].source_len, "Häuser".len);
}

pub fn dictDeinflectsGermanParticiplesAndPrefixesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const cases = [_]struct { text: []const u8, term: []const u8, reason: []const u8 }{
        .{ .text = "gemacht", .term = "machen", .reason = "past participle" },
        .{ .text = "aufgemacht", .term = "aufmachen", .reason = "past participle" },
        .{ .text = "anzufangen", .term = "anfangen", .reason = "zu-infinitive" },
        .{ .text = "unschön", .term = "schön", .reason = "negative" },
    };
    for (cases) |c| {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, c.text, .{})) orelse return error.NotFound;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, c.term);
        try testz.expectEqualStr(m.hits[0].reason.?, c.reason);
    }
}

pub fn dictDeinflectsGermanDeclinedAdjectivesAndParticiplesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const cases = [_]struct { text: []const u8, term: []const u8, reason: []const u8 }{
        // A participle used as an adjective: the ending, then the participle.
        .{ .text = "kläffende Hunde", .term = "kläffen", .reason = "present participle, declined" },
        .{ .text = "lächelnden", .term = "lächeln", .reason = "present participle, declined" },
        .{ .text = "beeideter", .term = "beeiden", .reason = "past participle, declined" },
        .{ .text = "verkaufte", .term = "verkaufen", .reason = "past participle, declined" },
        .{ .text = "gearbeitete", .term = "arbeiten", .reason = "past participle, declined" },
        .{ .text = "studierten", .term = "studieren", .reason = "past participle, declined" },
        .{ .text = "aufgemachte", .term = "aufmachen", .reason = "past participle, declined" },
        // A strong participle's own form row, reached through the ending.
        .{ .text = "gefangene", .term = "fangen", .reason = "past participle, declined" },
        // Plain adjectives: the ending, a comparative or superlative under
        // it, and un- under that.
        .{ .text = "bekanntes", .term = "bekannt", .reason = "declined" },
        .{ .text = "schöneren", .term = "schön", .reason = "comparative, declined" },
        .{ .text = "schönste", .term = "schön", .reason = "superlative, declined" },
        .{ .text = "unbekannte", .term = "bekannt", .reason = "negative, declined" },
        // Wiktionary's own form row wins over the rule: one step either
        // way, and the row is the dictionary's word for it.
        .{ .text = "schönen", .term = "schön", .reason = "weak dative singular" },
    };
    for (cases) |c| {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, c.text, .{})) orelse {
            std.debug.print("not found: {s}\n", .{c.text});
            return error.NotFound;
        };
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, c.term);
        try testz.expectEqualStr(m.hits[0].reason.?, c.reason);
    }
}

pub fn dictDoesNotDeclineANounTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    // "Hunde" is Hund through its form row only: the declension rule's
    // adjective-or-verb doesn't accept the noun's row.
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Hunde", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqual(m.hits.len, 1);
    try testz.expectEqualStr(m.hits[0].reason.?, "nominative plural");
}

pub fn dictFindsAGermanSeparatedPrefixTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const text = "fängt morgen an, sagt er.";
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, text, .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "anfangen");
    try testz.expectEqualStr(m.hits[0].reason.?, "third-person singular present, separated prefix");
    try testz.expectEqual(m.hits[0].source_len, "fängt morgen an".len);
    try testz.expectEqualStr(m.hits[1].entry.term, "fangen");

    // Off, as `learn.scan` asks: only the verb as written.
    const plain = (try dict.lookupIn(alloc, &d, null, .rank, .de, text, .{ .separable = false })).?;
    defer plain.deinit(alloc);
    try testz.expectEqualStr(plain.hits[0].entry.term, "fangen");
}

pub fn dictLooksUpALowerCasedSentenceStartTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Schön war es", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqualStr(m.hits[0].entry.term, "schön");
    try testz.expectEqual(m.hits[0].variant_steps, 1);
}

const de_compound_bank =
    \\[["Haus","","n","n",0,["house"],0,""],
    \\ ["Tür","","n","n",0,["door"],0,""],
    \\ ["Haustür","","n","n",0,["front door"],0,""],
    \\ ["Schlüssel","","n","n",0,["key"],0,""],
    \\ ["Schlüsseln","","non-lemma","n",0,[["Schlüssel",["dative plural"]]],0,""],
    \\ ["Arbeit","","n","n",0,["work"],0,""],
    \\ ["Amt","","n","n",0,["office"],0,""],
    \\ ["Samt","","n","n",0,["velvet"],0,""],
    \\ ["Schule","","n","n",0,["school"],0,""],
    \\ ["Buch","","n","n",0,["book"],0,""],
    \\ ["Schulbuch","","n","n",0,["school book"],0,""],
    \\ ["Himmel","","n","n",0,["sky"],0,""],
    \\ ["blau","","adj","adj",0,["blue"],0,""]]
;

pub fn dictSplitsAGermanCompoundHeadFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_compound_bank}, &.{}, null);
    defer d.deinit();
    const text = "Haustürschlüsseln lagen da.";
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, text, .{})).?;
    defer m.deinit(alloc);
    // The fewest parts, the shortest head: Haustür + Schlüssel, the head
    // first, deinflected, each hit covering its own part.
    try testz.expectEqual(m.hits.len, 2);
    try testz.expectEqualStr(m.hits[0].entry.term, "Schlüssel");
    try testz.expectEqualStr(m.hits[0].reason.?, "dative plural, in compound Haustür\u{00B7}schlüsseln");
    try testz.expectEqual(m.hits[0].source_start, "Haustür".len);
    try testz.expectEqual(m.hits[0].source_len, "Haustürschlüsseln".len);
    try testz.expectEqualStr(m.hits[1].entry.term, "Haustür");
    try testz.expectEqual(m.hits[1].source_start, 0);
    try testz.expectEqual(m.hits[1].source_len, "Haustür".len);

    // Off, as `learn.scan` asks: nothing.
    try testz.expectTrue((try dict.lookupIn(alloc, &d, null, .rank, .de, text, .{ .compounds = false })) == null);
}

pub fn dictSplitsAGermanCompoundAtItsLinkingElementTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_compound_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Arbeitsamt", .{})).?;
    defer m.deinit(alloc);
    // Arbeit-s-amt, not Arbeit + Samt.
    try testz.expectEqualStr(m.hits[0].entry.term, "Amt");
    try testz.expectEqualStr(m.hits[1].entry.term, "Arbeit");
    try testz.expectEqualStr(m.hits[1].reason.?, "linking -s-, in compound Arbeits\u{00B7}amt");

    // A dropped ending put back: Schul-amt is Schule.
    const school = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Schulamt", .{})).?;
    defer school.deinit(alloc);
    try testz.expectEqualStr(school.hits[1].entry.term, "Schule");
    try testz.expectEqualStr(school.hits[1].reason.?, "compound stem, in compound Schul\u{00B7}amt");
}

pub fn dictSplitsALowerCaseGermanCompoundOnlyAtANonNounHeadTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_compound_bank}, &.{}, null);
    defer d.deinit();
    // Lower case, so not a noun: the adjective heads it.
    const sky = (try dict.lookupIn(alloc, &d, null, .rank, .de, "himmelblau", .{})).?;
    defer sky.deinit(alloc);
    try testz.expectEqualStr(sky.hits[0].entry.term, "blau");
    try testz.expectEqualStr(sky.hits[1].entry.term, "Himmel");

    // Lower case with only a noun to head it: no split.
    try testz.expectTrue((try dict.lookupIn(alloc, &d, null, .rank, .de, "arbeitsamt", .{})) == null);
}

pub fn dictLooksUpAWholeGermanCompoundFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_compound_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Schulbuch", .{})).?;
    defer m.deinit(alloc);
    // In the dictionary as it is: not split.
    try testz.expectEqual(m.hits.len, 1);
    try testz.expectEqualStr(m.hits[0].entry.term, "Schulbuch");
}

// Rows as the Wiktionary de-en dictionary has them: beeidigen but no
// beeiden, and the stray short words a loose split used to land on.
const de_stem_bank =
    \\[["beeidigen","","v weak","v",0,["to swear to"],0,""],
    \\ ["beeidigt","","non-lemma","v",0,[["beeidigen",["past participle"]]],0,""],
    \\ ["amtshandeln","","v","v",0,["to act officially"],0,""],
    \\ ["t","","non-lemma","v",0,[["amtshandeln",["second-person plural subjunctive II"]]],0,""],
    \\ ["Be","","n neut","n",0,["beryllium"],0,""],
    \\ ["Id","","n neut","n",0,["id"],0,""],
    \\ ["Idee","","n fem","n",0,["idea"],0,""],
    \\ ["Teekanne","","n fem","n",0,["teapot"],0,""],
    \\ ["Teekannen","","non-lemma","n",0,[["Teekanne",["plural"]]],0,""],
    \\ ["Deckel","","n masc","n",0,["lid"],0,""],
    \\ ["deckeln","","v weak","v",0,["to cap"],0,""],
    \\ ["deckel","","non-lemma","v",0,[["deckeln",["first-person singular present"]]],0,""]]
;

pub fn dictRefusesAnImplausibleCompoundSplitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_stem_bank}, &.{}, null);
    defer d.deinit();
    // Not bee·ide·ter (Be, Idee, and "ter" as a declined form of
    // amtshandeln): with no split, a guess from the stem.
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "beeideter Zeuge", .{})).?;
    defer m.deinit(alloc);
    try testz.expectEqual(m.hits.len, 1);
    try testz.expectEqualStr(m.hits[0].entry.term, "beeidigen");
    try testz.expectEqualStr(m.hits[0].reason.?, "same stem beeid-");
    try testz.expectEqual(m.hits[0].source_start, 0);
    try testz.expectEqual(m.hits[0].source_len, "beeideter".len);

    // Off, as `learn.scan` asks: nothing.
    try testz.expectTrue((try dict.lookupIn(alloc, &d, null, .rank, .de, "beeideter", .{ .stems = false })) == null);
}

pub fn dictPrefersANounHeadInACapitalizedCompoundTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_stem_bank}, &.{}, null);
    defer d.deinit();
    const m = (try dict.lookupIn(alloc, &d, null, .rank, .de, "Teekannendeckel", .{})).?;
    defer m.deinit(alloc);
    // Deckel, not deckeln's "deckel": inside a capitalized compound the
    // part is lower case only because it's inside.
    try testz.expectEqualStr(m.hits[0].entry.term, "Deckel");
    try testz.expectEqualStr(m.hits[1].entry.term, "deckeln");
    try testz.expectEqualStr(m.hits[2].entry.term, "Teekanne");
}

pub fn germanStemTakesTheEndingOffTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try testz.expectEqualStr((try dict.germanStem(a, "beeideter")).?, "beeid");
    try testz.expectEqualStr((try dict.germanStem(a, "Beeidet")).?, "beeid");
    try testz.expectEqualStr((try dict.germanStem(a, "beeiden")).?, "beeid");
    // Too short a stem to guess from, or not a word.
    try testz.expectTrue((try dict.germanStem(a, "guten")) == null);
    try testz.expectTrue((try dict.germanStem(a, "B2B-Markt")) == null);
}

const fr_bank =
    \\[["homme","","n masc","n",0,["man"],0,""],
    \\ ["l'","","artic","",0,["the"],0,""],
    \\ ["il y a","","v","v",0,["there is"],0,""],
    \\ ["il","","pron","",0,["he"],0,""],
    \\ ["maison","","n fem","n",0,["house"],0,""],
    \\ ["hôpital","","n masc","n",0,["hospital"],0,""]]
;

pub fn dictPrefersTheElidedWordAndLongestPhraseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{fr_bank}, &.{}, null);
    defer d.deinit();
    {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .fr, "l’homme est là", .{})).?;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, "homme");
        try testz.expectEqual(m.hits[0].source_len, "l’homme".len);
    }
    {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .fr, "il y a longtemps", .{})).?;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, "il y a");
    }
    {
        // Rules where the dictionary has no form row.
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .fr, "hôpitaux", .{})).?;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, "hôpital");
        try testz.expectEqualStr(m.hits[0].reason.?, "plural");
    }
}

const es_bank =
    \\[["pedir","","v","v",0,["to ask for"],0,""],
    \\ ["pide","","non-lemma","v",0,[["pedir",["second-person singular imperative"]]],0,""],
    \\ ["comer","","v","v",0,["to eat"],0,""],
    \\ ["comérselo","","non-lemma","v",0,[["comer combined with se and lo",["infinitive"]]],0,""],
    \\ ["lápiz","","n masc","n",0,["pencil"],0,""]]
;

const es_more_bank =
    \\[["rápido","","adj","adj",0,["fast"],0,""],
    \\ ["fácil","","adj","adj",0,["easy"],0,""],
    \\ ["poco","","adj","adj",0,["little"],0,""],
    \\ ["largo","","adj","adj",0,["long"],0,""],
    \\ ["perro","","n masc","n",0,["dog"],0,""],
    \\ ["casa","","n fem","n",0,["house"],0,""],
    \\ ["café","","n masc","n",0,["coffee"],0,""],
    \\ ["papel","","n masc","n",0,["paper"],0,""],
    \\ ["amigo","","n masc","n",0,["friend"],0,""],
    \\ ["ahora","","adv","adv",0,["now"],0,""]]
;

pub fn dictDeinflectsSpanishDiminutivesSuperlativesAndAdverbsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{es_more_bank}, &.{}, null);
    defer d.deinit();
    const cases = [_]struct { text: []const u8, term: []const u8, reason: []const u8 }{
        .{ .text = "perrito", .term = "perro", .reason = "diminutive" },
        .{ .text = "perritos", .term = "perro", .reason = "diminutive, plural" },
        .{ .text = "casita", .term = "casa", .reason = "diminutive" },
        .{ .text = "papelito", .term = "papel", .reason = "diminutive" },
        .{ .text = "amiguito", .term = "amigo", .reason = "diminutive" },
        .{ .text = "poquito", .term = "poco", .reason = "diminutive" },
        .{ .text = "ahorita", .term = "ahora", .reason = "diminutive" },
        // The stress mark the rule can't put back: matched without it.
        .{ .text = "cafecito", .term = "café", .reason = "diminutive" },
        .{ .text = "rapidísimo", .term = "rápido", .reason = "-ísimo" },
        .{ .text = "rapidísimas", .term = "rápido", .reason = "-ísimo, feminine, plural" },
        .{ .text = "facilísimo", .term = "fácil", .reason = "-ísimo" },
        .{ .text = "larguísimo", .term = "largo", .reason = "-ísimo" },
        .{ .text = "rápidamente", .term = "rápido", .reason = "feminine, -mente" },
        .{ .text = "fácilmente", .term = "fácil", .reason = "-mente" },
    };
    for (cases) |c| {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .es, c.text, .{})) orelse {
            std.debug.print("not found: {s}\n", .{c.text});
            return error.NotFound;
        };
        defer m.deinit(alloc);
        testz.expectEqualStr(m.hits[0].entry.term, c.term) catch |err| {
            std.debug.print("{s}\n", .{c.text});
            return err;
        };
        testz.expectEqualStr(m.hits[0].reason.?, c.reason) catch |err| {
            std.debug.print("{s}\n", .{c.text});
            return err;
        };
    }
}

const fr_more_bank =
    \\[["lent","","adj","adj",0,["slow"],0,""],
    \\ ["vrai","","adj","adj",0,["true"],0,""],
    \\ ["courant","","adj","adj",0,["current, fluent"],0,""],
    \\ ["évident","","adj","adj",0,["obvious"],0,""],
    \\ ["manger","","v","v",0,["to eat"],0,""]]
;

pub fn dictDeinflectsFrenchAdverbsAndAgreedParticiplesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{fr_more_bank}, &.{}, null);
    defer d.deinit();
    const cases = [_]struct { text: []const u8, term: []const u8, reason: []const u8 }{
        .{ .text = "lentement", .term = "lent", .reason = "feminine, -ment" },
        .{ .text = "vraiment", .term = "vrai", .reason = "-ment" },
        .{ .text = "couramment", .term = "courant", .reason = "-ment" },
        .{ .text = "évidemment", .term = "évident", .reason = "-ment" },
        .{ .text = "mangées", .term = "manger", .reason = "past participle, feminine, plural" },
    };
    for (cases) |c| {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .fr, c.text, .{})) orelse {
            std.debug.print("not found: {s}\n", .{c.text});
            return error.NotFound;
        };
        defer m.deinit(alloc);
        testz.expectEqualStr(m.hits[0].entry.term, c.term) catch |err| {
            std.debug.print("{s}\n", .{c.text});
            return err;
        };
        testz.expectEqualStr(m.hits[0].reason.?, c.reason) catch |err| {
            std.debug.print("{s}\n", .{c.text});
            return err;
        };
    }
}

pub fn dictStripsSpanishAttachedPronounsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{es_bank}, &.{}, null);
    defer d.deinit();
    {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .es, "pídeselo", .{})).?;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, "pedir");
        try testz.expectEqualStr(m.hits[0].reason.?, "second-person singular imperative, attached pronoun");
    }
    {
        // A phrase-shaped lemma ("comer combined with ...") is cut to the verb.
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .es, "comérselo", .{})).?;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, "comer");
    }
    {
        const m = (try dict.lookupIn(alloc, &d, null, .rank, .es, "lápices", .{})).?;
        defer m.deinit(alloc);
        try testz.expectEqualStr(m.hits[0].entry.term, "lápiz");
    }
}

pub fn dictMigratesASchema5IndexInPlaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/dict_migrate_test";
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    // A finished index as schema 5 built it, with one row.
    {
        var db = try yomi.sqlite.Db.open(dir_path ++ "/" ++ dict.db_file_name, yomi.sqlite.OPEN_READWRITE | yomi.sqlite.OPEN_CREATE);
        defer db.close();
        try db.exec(
            \\CREATE TABLE entries (id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL,
            \\  rules TEXT NOT NULL, glossary TEXT NOT NULL, sequence INTEGER NOT NULL, score INTEGER NOT NULL,
            \\  sense_tags TEXT NOT NULL, tags TEXT NOT NULL);
            \\CREATE TABLE tags (name TEXT PRIMARY KEY, category TEXT NOT NULL, ord INTEGER NOT NULL, notes TEXT NOT NULL);
            \\CREATE TABLE term_meta (id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL, frequency INTEGER NOT NULL, display TEXT NOT NULL);
            \\CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            \\INSERT INTO entries (term, reading, rules, glossary, sequence, score, sense_tags, tags)
            \\  VALUES ('猫', 'ねこ', '', 'cat', 1, 0, '', '');
            \\INSERT INTO meta VALUES ('title', 'Old'), ('schema', '5'), ('complete', '1');
        );
    }
    switch (try dict.openOrBeginBuild(alloc, io, dir_path)) {
        .upgrading => |migration| {
            var mig = migration;
            var d = try mig.finish();
            defer d.deinit();
            const m = (try dict.lookup(alloc, &d, null, .rank, "猫")).?;
            defer m.deinit(alloc);
            try testz.expectEqualStr(m.hits[0].entry.glossary[0], "cat");
            try testz.expectEqualStr(m.hits[0].entry.headline, "");
        },
        .ready => |r| {
            var d = r;
            d.deinit();
            return error.NotMigrated;
        },
        .building => |b| {
            var builder = b;
            builder.deinit();
            return error.NotMigrated;
        },
    }
}

// ─── sentences ───────────────────────────────────────────────────────────

fn sentenceTexts(alloc: std.mem.Allocator, language: lang.Language, para: []const u8) ![][]const u8 {
    const found = try sentences.splitIn(alloc, language, &.{para});
    defer alloc.free(found);
    const out = try alloc.alloc([]const u8, found.len);
    for (found, 0..) |s, i| out[i] = sentences.text(&.{para}, s);
    return out;
}

pub fn sentencesSplitGermanAroundAbbreviationsAndOrdinalsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const got = try sentenceTexts(alloc, .de, "Am 3. Mai kam Dr. Müller, z. B. mit dem Zug. „Wirklich?“ fragte sie. Ja!");
    defer alloc.free(got);
    try testz.expectEqual(got.len, 3);
    try testz.expectEqualStr(got[0], "Am 3. Mai kam Dr. Müller, z. B. mit dem Zug.");
    try testz.expectEqualStr(got[1], "„Wirklich?“ fragte sie.");
    try testz.expectEqualStr(got[2], "Ja!");
}

pub fn sentencesKeepAFrenchQuestionInItsSentenceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const got = try sentenceTexts(alloc, .fr, "« Quoi ? » dit-il. M. Dupont est arrivé… Puis il partit.");
    defer alloc.free(got);
    try testz.expectEqual(got.len, 3);
    try testz.expectEqualStr(got[0], "« Quoi ? » dit-il.");
    try testz.expectEqualStr(got[1], "M. Dupont est arrivé…");
    try testz.expectEqualStr(got[2], "Puis il partit.");
}

pub fn sentencesSplitSpanishBeforeAnInvertedMarkTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const got = try sentenceTexts(alloc, .es, "Llegó la Sra. García. ¿Vienes? —preguntó. ¡Claro!");
    defer alloc.free(got);
    try testz.expectEqual(got.len, 3);
    try testz.expectEqualStr(got[0], "Llegó la Sra. García.");
    try testz.expectEqualStr(got[1], "¿Vienes? —preguntó.");
    try testz.expectEqualStr(got[2], "¡Claro!");
}

// ─── learn ───────────────────────────────────────────────────────────────

pub fn learnParsesCefrLevelsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(learn.Level.parse("B1") == .b1);
    try testz.expectTrue(learn.Level.parse("c2") == .c2);
    try testz.expectEqualStr(learn.Level.b2.sentence(), "The reader is at about CEFR B2.");
    try testz.expectEqualStr(learn.Level.n3.sentence(), "The reader is at about JLPT N3.");
    try testz.expectEqualStr(learn.Level.none.sentence(), "");
}

pub fn learnScanInSplitsGermanIntoWordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{de_bank}, &.{}, null);
    defer d.deinit();
    const text = "Er fängt im schönen Haus an.";
    const tokens = try learn.scanIn(alloc, &d, null, .rank, .de, text);
    defer learn.freeTokens(alloc, tokens);
    // "Er" and "im" aren't in this little dictionary; "an" isn't
    // swallowed by "fängt".
    try testz.expectEqual(tokens.len, 3);
    try testz.expectEqualStr(tokens[0].key, "vocab:fangen");
    try testz.expectEqualStr(text[tokens[0].start..][0..tokens[0].len], "fängt");
    try testz.expectEqualStr(tokens[1].key, "vocab:schön");
    try testz.expectEqualStr(tokens[2].key, "vocab:Haus");
}
