// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

// The AI prompts and Anki pieces for German, French and Spanish, and
// that Japanese's are unchanged (cached answers are keyed by the exact
// prompt).

const std = @import("std");
const testz = @import("testz");
const yomi = @import("gw_yomi");
const ai = yomi.ai;
const chat = yomi.chat;
const quiz = yomi.quiz;
const define = yomi.define;
const anki = yomi.anki;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

pub fn promptsKeepJapaneseWordForWordTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(ai.rulesFor(.ja, .manga).ptr == ai.app_rules.ptr);
    try testz.expectTrue(ai.rulesFor(.ja, .novel).ptr == ai.novel_rules.ptr);
    try testz.expectTrue(chat.rulesFor(.ja, .novel).ptr == chat.novel_rules.ptr);
    try testz.expectTrue(quiz.rulesFor(.ja, .manga).ptr == quiz.app_rules.ptr);
    try testz.expectTrue(define.rulesFor(.ja).ptr == define.app_rules.ptr);
    try testz.expectTrue(ai.defaultStyle(.ja).ptr == ai.default_style.ptr);
}

pub fn promptsNameTheBooksLanguageTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectTrue(contains(ai.rulesFor(.de, .novel), "read a German novel"));
    try testz.expectFalse(contains(ai.rulesFor(.de, .novel), "romanization"));
    try testz.expectTrue(contains(ai.defaultStyle(.fr), "CEFR B1) French learner"));
    try testz.expectTrue(contains(chat.rulesFor(.es, .novel), "dictionary form in Spanish"));
    try testz.expectTrue(contains(chat.rulesFor(.de, .novel), "separable_verb"));
    try testz.expectTrue(contains(quiz.rulesFor(.fr, .novel), "misunderstanding of the French"));
    try testz.expectTrue(contains(define.rulesFor(.de), "der Hund"));

    const p = try ai.buildPrompt(alloc, ai.defaultStyle(.de), .{ .dialog = "Er fängt an.", .medium = .novel, .language = .de });
    defer p.deinit(alloc);
    try testz.expectTrue(contains(p.instructions, "German novel"));
    try testz.expectTrue(contains(p.user, "Current sentence: Er fängt an."));

    const c = try chat.buildPrompt(alloc, .{ .dialog = "x", .medium = .novel, .language = .es, .translation = "y", .question = "z", .level = .b1 });
    defer c.deinit(alloc);
    try testz.expectTrue(contains(c.instructions, "The reader is at about CEFR B1."));
}

pub fn chatParsesTheNewCategoriesTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(chat.Category.parse("separable verb") == .separable_verb);
    try testz.expectTrue(chat.Category.parse("Word-Order") == .word_order);
    try testz.expectTrue(chat.Category.parse("case") == .case);
}

pub fn defineReadsTheGrammarFieldTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try define.parse(alloc, "{\"reading\":\"\",\"meaning\":\"dog\",\"form\":\"Hund\",\"grammar\":\"der Hund, -e\"}");
    defer d.deinit();
    try testz.expectEqualStr(d.grammar, "der Hund, -e");
    try testz.expectEqualStr(d.form, "Hund");
}

pub fn ankiFillsTheGrammarFieldOnAWordCardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var note = try anki.Note.create(alloc, .{ .term = "Haus", .sentence = "Das Haus.", .grammar = "Haus n (plural Häuser)" });
    defer note.deinit(alloc);
    const v = try anki.fieldValue(alloc, &note, .grammar);
    defer alloc.free(v);
    try testz.expectEqualStr(v, "Haus n (plural Häuser)");
    try testz.expectTrue(anki.Source.parse("grammar") == .grammar);
    try testz.expectTrue(anki.defaultFields(.de)[1].source == .grammar);
    try testz.expectTrue(anki.defaultFields(.ja)[2].source == .furigana);
}

pub fn ankiLooksAudioUpOnWiktionaryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var note = try anki.Note.create(alloc, .{ .term = "Haus", .sentence = "Das Haus.", .audio_template = anki.wiktionary_audio });
    defer note.deinit(alloc);
    try testz.expectTrue(note.audio_lookup);
    try testz.expectTrue(std.mem.endsWith(u8, note.audio_url, "&titles=Haus"));
    try testz.expectTrue(std.mem.startsWith(u8, note.audio_url, "https://en.wiktionary.org/w/api.php?"));
}

pub fn ankiPicksTheWordsOwnRecordingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Trimmed from the real answer for "homme".
    const body =
        \\{"batchcomplete":true,"query":{"pages":[{"pageid":1,"ns":0,"title":"homme","images":[
        \\ {"ns":6,"title":"File:Bonhomme.jpg"},
        \\ {"ns":6,"title":"File:De-Mann.ogg"},
        \\ {"ns":6,"title":"File:LL-Q150 (fra)-WikiLucas00-homme.wav"},
        \\ {"ns":6,"title":"File:Fr-Paris--hommes.ogg"},
        \\ {"ns":6,"title":"File:Fr-homme.ogg"}]}]}}
    ;
    const fr = (try anki.pickWiktionaryAudio(alloc, .fr, "homme", body)).?;
    defer alloc.free(fr);
    try testz.expectEqualStr(fr, "https://upload.wikimedia.org/wikipedia/commons/8/81/Fr-homme.ogg");
    // German has a file on that page, but not for this word: still taken.
    const de = (try anki.pickWiktionaryAudio(alloc, .de, "homme", body)).?;
    defer alloc.free(de);
    try testz.expectTrue(std.mem.endsWith(u8, de, "/De-Mann.ogg"));
    try testz.expectTrue((try anki.pickWiktionaryAudio(alloc, .es, "homme", body)) == null);
    try testz.expectTrue((try anki.pickWiktionaryAudio(alloc, .fr, "homme", "not json")) == null);
}

pub fn ankiBuildsTheCommonsUrlFromTheNamesMd5Test(_: std.Io, alloc: std.mem.Allocator) !void {
    const url = try anki.commonsFileUrl(alloc, "De-Haus.ogg");
    defer alloc.free(url);
    try testz.expectEqualStr(url, "https://upload.wikimedia.org/wikipedia/commons/7/7e/De-Haus.ogg");
    const ll = try anki.commonsFileUrl(alloc, "LL-Q150 (fra)-WikiLucas00-homme.wav");
    defer alloc.free(ll);
    try testz.expectEqualStr(ll, "https://upload.wikimedia.org/wikipedia/commons/3/3a/LL-Q150_%28fra%29-WikiLucas00-homme.wav");
}
