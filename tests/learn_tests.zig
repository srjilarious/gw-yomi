// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const learn = @import("gw_yomi").learn;
const quiz = @import("gw_yomi").quiz;
const dict = @import("gw_yomi").dict;

// ─── learn: item keys ───────────────────────────────────────────────────

pub fn learnGrammarKeyNormalizesReasonsAndTagsAlikeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const a = try learn.grammarKey(alloc, "polite past");
    defer alloc.free(a);
    const b = try learn.grammarKey(alloc, "Polite_Past");
    defer alloc.free(b);
    try testz.expectEqualStr(a, "grammar:polite-past");
    try testz.expectEqualStr(b, "grammar:polite-past");
    const c = try learn.grammarKey(alloc, "-te form ");
    defer alloc.free(c);
    try testz.expectEqualStr(c, "grammar:te-form");
}

pub fn learnReasonKeysSplitsADeinflectionChainTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const keys = try learn.reasonKeys(alloc, "causative, negative");
    defer learn.freeKeys(alloc, keys);
    try testz.expectEqual(keys.len, 2);
    try testz.expectEqualStr(keys[0], "grammar:causative");
    try testz.expectEqualStr(keys[1], "grammar:negative");
    const none = try learn.reasonKeys(alloc, null);
    defer learn.freeKeys(alloc, none);
    try testz.expectEqual(none.len, 0);
}

pub fn learnLevelParsesEitherCaseTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(learn.Level.parse("N3").?, .n3);
    try testz.expectEqual(learn.Level.parse("none").?, .none);
    try testz.expectTrue(learn.Level.parse("n6") == null);
    try testz.expectTrue(learn.Level.n1.knownRank().? > learn.Level.n5.knownRank().?);
}

// ─── learn: event lines ─────────────────────────────────────────────────

pub fn learnEventRoundTripsAndLeavesOutNullsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const line = try learn.encodeLine(alloc, .{
        .id = "abc",
        .ts = 1700000000000,
        .device = "laptop",
        .kind = .lookup,
        .item = "vocab:食べる",
        .grammar = &.{"grammar:past"},
        .page = 12,
    });
    defer alloc.free(line);
    try testz.expectTrue(std.mem.endsWith(u8, line, "\n"));
    try testz.expectTrue(std.mem.indexOf(u8, line, "\"known\"") == null);

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const ev = try learn.parseLine(arena.allocator(), std.mem.trimEnd(u8, line, "\n"));
    try testz.expectEqual(ev.kind, .lookup);
    try testz.expectEqualStr(ev.item.?, "vocab:食べる");
    try testz.expectEqualStr(ev.grammar.?[0], "grammar:past");
    try testz.expectEqual(ev.page.?, 12);
}

pub fn learnParseLineIgnoresFieldsFromANewerAppTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const ev = try learn.parseLine(arena.allocator(),
        \\{"id":"x","ts":5,"device":"tab","kind":"mark","item":"vocab:猫","known":true,"confidence":0.8}
    );
    try testz.expectEqual(ev.known.?, true);
}

pub fn learnFileNameSanitizesTheDeviceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const name = try learn.fileName(alloc, "my laptop/2");
    defer alloc.free(name);
    try testz.expectEqualStr(name, "events-my_laptop_2.jsonl");
}

pub fn learnLogAppendsAndLoadDirMergesDevicesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/learn_log_test";
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};

    var laptop = try learn.Log.init(alloc, io, dir_path, "laptop");
    defer laptop.deinit();
    var tablet = try learn.Log.init(alloc, io, dir_path, "tablet");
    defer tablet.deinit();

    try laptop.append(.{ .id = "b", .ts = 20, .device = "", .kind = .lookup, .item = "vocab:猫" });
    try tablet.append(.{ .id = "a", .ts = 10, .device = "", .kind = .mark, .item = "vocab:猫", .known = false });
    try laptop.append(.{ .id = "c", .ts = 30, .device = "", .kind = .card, .item = "vocab:猫" });
    // The same event synced into a second file is folded once.
    try tablet.append(.{ .id = "c", .ts = 30, .device = "", .kind = .card, .item = "vocab:猫" });

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const events = try learn.loadDir(arena.allocator(), io, dir_path);
    try testz.expectEqual(events.len, 3);
    try testz.expectEqualStr(events[0].id, "a");
    try testz.expectEqualStr(events[0].device, "tablet");
    try testz.expectEqualStr(events[1].id, "b");
    try testz.expectEqualStr(events[2].id, "c");
}

pub fn learnLoadDirOfAMissingDirectoryIsEmptyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const events = try learn.loadDir(arena.allocator(), io, "zig-cache/tmp/learn_no_such_dir");
    try testz.expectEqual(events.len, 0);
}

pub fn learnNewIdsDifferTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var log = try learn.Log.init(alloc, io, "zig-cache/tmp/unused", "d");
    defer log.deinit();
    var a: [33]u8 = undefined;
    var b: [33]u8 = undefined;
    const ia = log.newId(&a, 1);
    const ib = log.newId(&b, 1);
    try testz.expectEqual(ia.len, 32);
    try testz.expectFalse(std.mem.eql(u8, ia, ib));
}

// ─── learn: model ───────────────────────────────────────────────────────

fn event(ts: i64, kind: learn.Kind, item: ?[]const u8) learn.Event {
    return .{ .id = "", .ts = ts, .device = "", .kind = kind, .item = item };
}

pub fn learnLevelBaselineKnowsCommonWordsOnlyForARankListTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = learn.Model.init(alloc, .n4);
    defer m.deinit();
    try testz.expectEqual(m.status("vocab:猫", 900, .rank), .known);
    try testz.expectEqual(m.status("vocab:猫", 9000, .rank), .unknown);
    try testz.expectEqual(m.status("vocab:猫", null, .rank), .unknown);
    // A raw count can't be compared with a rank cutoff.
    try testz.expectEqual(m.status("vocab:猫", 900, .count), .unknown);
}

pub fn learnALookupDemotesABaselineWordTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = learn.Model.init(alloc, .n4);
    defer m.deinit();
    try m.apply(event(1, .lookup, "vocab:猫"));
    try testz.expectEqual(m.status("vocab:猫", 900, .rank), .learning);
}

pub fn learnTheNewerOfMarkAndLookupWinsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = learn.Model.init(alloc, .none);
    defer m.deinit();
    try m.apply(event(1, .lookup, "vocab:猫"));
    var mark = event(2, .mark, "vocab:猫");
    mark.known = true;
    try m.apply(mark);
    try testz.expectEqual(m.status("vocab:猫", null, .rank), .known);
    try m.apply(event(3, .lookup, "vocab:猫"));
    try testz.expectEqual(m.status("vocab:猫", null, .rank), .learning);

    var unknown = event(4, .mark, "vocab:犬");
    unknown.known = false;
    try m.apply(unknown);
    try testz.expectEqual(m.status("vocab:犬", 10, .rank), .learning);
}

pub fn learnQuizCreditsPointsOrBlamesTheTagTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = learn.Model.init(alloc, .none);
    defer m.deinit();
    var right = event(1, .quiz, null);
    right.correct = true;
    right.items = &.{ "vocab:食べる", "grammar:te-shimau" };
    try m.apply(right);
    var wrong = event(2, .quiz, null);
    wrong.correct = false;
    wrong.tags = &.{"grammar:te-shimau"};
    wrong.items = &.{ "vocab:食べる", "grammar:te-shimau" };
    try m.apply(wrong);

    try testz.expectEqual(m.get("vocab:食べる").?.correct, 1);
    try testz.expectEqual(m.get("vocab:食べる").?.wrong, 0);
    const g = m.get("grammar:te-shimau").?;
    try testz.expectEqual(g.correct, 1);
    try testz.expectEqual(g.wrong, 1);
}

pub fn learnWeakestRanksByTroubleAndSkipsKnownTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = learn.Model.init(alloc, .none);
    defer m.deinit();
    try m.apply(event(1, .lookup, "vocab:猫"));
    try m.apply(event(2, .lookup, "vocab:犬"));
    try m.apply(event(3, .lookup, "vocab:犬"));
    try m.apply(event(4, .lookup, "vocab:鳥"));
    var mark = event(5, .mark, "vocab:鳥");
    mark.known = true;
    try m.apply(mark);

    const weak = try m.weakest(alloc, 10);
    defer alloc.free(weak);
    try testz.expectEqual(weak.len, 2);
    try testz.expectEqualStr(weak[0].key, "vocab:犬");
    try testz.expectEqualStr(weak[1].key, "vocab:猫");
}

// ─── learn: scan ────────────────────────────────────────────────────────

const scan_terms_json =
    \\[
    \\  ["猫","ねこ","","n",0,["cat"],1,""],
    \\  ["が","が","","prt",0,["subject marker"],2,""],
    \\  ["食べる","たべる","","v1",0,["to eat"],3,""]
    \\]
;

const scan_freq_json =
    \\[["猫","freq",2400],["が","freq",3],["食べる","freq",500]]
;

pub fn learnScanSplitsABubbleIntoDictionaryFormsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = try dict.openMemory(alloc, &.{scan_terms_json}, &.{scan_freq_json}, null);
    defer d.deinit();
    const text = "「猫が食べた！」";
    const tokens = try learn.scan(alloc, &d, &d, .rank, text);
    defer learn.freeTokens(alloc, tokens);

    try testz.expectEqual(tokens.len, 3);
    try testz.expectEqualStr(text[tokens[0].start..][0..tokens[0].len], "猫");
    try testz.expectEqualStr(tokens[0].key, "vocab:猫");
    try testz.expectEqual(tokens[0].frequency.?, 2400);
    try testz.expectEqualStr(tokens[1].key, "vocab:が");
    try testz.expectEqualStr(text[tokens[2].start..][0..tokens[2].len], "食べた");
    try testz.expectEqualStr(tokens[2].key, "vocab:食べる");
    try testz.expectEqual(tokens[2].grammar.len, 1);
    try testz.expectEqualStr(tokens[2].grammar[0], "grammar:past");
}

// ─── quiz ───────────────────────────────────────────────────────────────

const quiz_answer =
    \\Here you go:
    \\```json
    \\{"choices":[
    \\  {"text":"I ate it all.","correct":true,"tag":"","why":"てしまう: completed, with regret."},
    \\  {"text":"I'm eating it.","correct":false,"tag":"grammar:te-shimau","why":"Read as ている."},
    \\  {"text":"I didn't eat it.","correct":false,"tag":"grammar:negative","why":"Nothing negates it."},
    \\  {"text":"I'll buy it.","correct":false,"tag":"vocab:食べる","why":"食べる is eat."}
    \\],"points":["vocab:食べる","grammar:te-shimau"]}
    \\```
;

pub fn quizParsesAnAnswerWrappedInAFenceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var q = try quiz.parse(alloc, quiz_answer);
    defer q.deinit();
    try testz.expectEqual(q.choices.len, 4);
    try testz.expectEqual(q.correctIndex(), 0);
    try testz.expectEqualStr(q.choices[1].tag, "grammar:te-shimau");
    try testz.expectEqual(q.points.len, 2);
}

pub fn quizRejectsAnythingButExactlyOneCorrectTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectError(quiz.parse(alloc,
        \\{"choices":[{"text":"a","correct":true},{"text":"b","correct":true}]}
    ), error.BadQuiz);
    try testz.expectError(quiz.parse(alloc,
        \\{"choices":[{"text":"a","correct":false},{"text":"b","correct":false}]}
    ), error.BadQuiz);
    try testz.expectError(quiz.parse(alloc, "no json here"), error.NoJson);
}

pub fn quizShuffleKeepsExactlyOneCorrectTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var q = try quiz.parse(alloc, quiz_answer);
    defer q.deinit();
    q.shuffle(12345);
    const i = q.correctIndex();
    try testz.expectEqualStr(q.choices[i].text, "I ate it all.");
}

pub fn quizAnswerEventBlamesOnlyAWrongPicksTagTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var q = try quiz.parse(alloc, quiz_answer);
    defer q.deinit();
    var buf: [1][]const u8 = undefined;
    const wrong = quiz.answerEvent(&q, 1, &buf);
    try testz.expectEqual(wrong.correct.?, false);
    try testz.expectEqualStr(wrong.tags.?[0], "grammar:te-shimau");
    const right = quiz.answerEvent(&q, 0, &buf);
    try testz.expectEqual(right.correct.?, true);
    try testz.expectEqual(right.tags.?.len, 0);
    try testz.expectEqual(right.items.?.len, 2);
}

pub fn quizPromptListsUnfamiliarWordsAndTheLevelTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const p = try quiz.buildPrompt(alloc, .{
        .dialog = "食べちゃった",
        .level = .n4,
        .unfamiliar = &.{ "食べ", "ちゃった" },
    });
    defer p.deinit(alloc);
    try testz.expectEqualStr(p.user,
        \\Current bubble: 食べちゃった
        \\Unfamiliar to the reader: 食べ, ちゃった
        \\
    );
    try testz.expectTrue(std.mem.endsWith(u8, p.instructions, "JLPT N4."));
}

// ─── chat ───────────────────────────────────────────────────────────────

const chat = @import("gw_yomi").chat;
const ai_cache = @import("gw_yomi").ai_cache;

pub fn learnExplainCountsAsHelpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = learn.Model.init(alloc, .n5);
    defer m.deinit();
    var ev = event(1, .explain, "grammar:te-shimau");
    ev.category = "conjugation";
    try m.apply(ev);
    const g = m.get("grammar:te-shimau").?;
    try testz.expectEqual(g.explains, 1);
    try testz.expectEqual(g.trouble(), 1);
    // Common enough to be baseline-known, but the explanation wins.
    try m.apply(event(2, .explain, "vocab:猫"));
    try testz.expectEqual(m.status("vocab:猫", 10, .rank), .learning);
}

pub fn learnExplainEventRoundTripsCategoryAndNoteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ev = chat.explainEvent(.{ .item = "grammar:te-shimau", .category = "conjugation", .note = "Done, with regret." });
    ev.id = "x";
    ev.device = "laptop";
    const line = try learn.encodeLine(alloc, ev);
    defer alloc.free(line);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const back = try learn.parseLine(arena.allocator(), std.mem.trimEnd(u8, line, "\n"));
    try testz.expectEqual(back.kind, .explain);
    try testz.expectEqualStr(back.category.?, "conjugation");
    try testz.expectEqualStr(back.note.?, "Done, with regret.");
}

pub fn chatParsesAFencedReplyAndNormalizesPointsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try chat.parse(alloc,
        \\```json
        \\{"answer":"ちゃった is a casual てしまった.","points":[
        \\  {"item":"grammar:Te Shimau","category":"Conjugation","note":"Finished, often with regret."},
        \\  {"item":"vocab: 食べる ","category":"vocabulary","note":"to eat"},
        \\  {"item":"食べる","category":"vocabulary","note":"no prefix, dropped"},
        \\  {"item":"grammar:x","category":"made-up","note":""}
        \\]}
        \\```
    );
    defer r.deinit();
    try testz.expectEqualStr(r.answer, "ちゃった is a casual てしまった.");
    try testz.expectEqual(r.points.len, 3);
    try testz.expectEqualStr(r.points[0].item, "grammar:te-shimau");
    try testz.expectEqualStr(r.points[0].category, "conjugation");
    try testz.expectEqualStr(r.points[1].item, "vocab:食べる");
    try testz.expectEqualStr(r.points[2].category, "other");
}

pub fn chatShowsAPlainTextReplyWithoutPointsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try chat.parse(alloc, "  It means {roughly} 'I ate it all'.\n");
    defer r.deinit();
    try testz.expectEqualStr(r.answer, "It means {roughly} 'I ate it all'.");
    try testz.expectEqual(r.points.len, 0);
}

pub fn chatCategoryParsesLooseSpellingsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(chat.Category.parse("Sentence-Ending"), .sentence_ending);
    try testz.expectEqual(chat.Category.parse("keigo"), .keigo);
    try testz.expectEqual(chat.Category.parse("idiom"), .other);
}

pub fn chatPromptCarriesTheTranslationAndHistoryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const p = try chat.buildPrompt(alloc, .{
        .dialog = "食べちゃった",
        .translation = "I ate it all.",
        .history = &.{.{ .question = "Why ちゃ?", .answer = "Casual てしま." }},
        .question = "Is it rude?",
        .level = .n4,
    });
    defer p.deinit(alloc);
    try testz.expectEqualStr(p.user,
        \\Current bubble: 食べちゃった
        \\
        \\Translation shown to the reader:
        \\I ate it all.
        \\
        \\Reader asked: Why ちゃ?
        \\You answered: Casual てしま.
        \\
        \\Reader asks: Is it rude?
        \\
    );
    try testz.expectTrue(std.mem.endsWith(u8, p.instructions, "about JLPT N4."));
}

pub fn chatTranscriptRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const turns = [_]chat.Turn{.{
        .question = "Why?",
        .answer = "Because.",
        .points = &.{.{ .item = "grammar:kara", .category = "particle", .note = "reason" }},
    }};
    const text = try chat.encodeTranscript(alloc, &turns);
    defer alloc.free(text);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const t = try chat.parseTranscript(arena.allocator(), text);
    try testz.expectEqual(t.turns.len, 1);
    try testz.expectEqualStr(t.turns[0].points[0].note, "reason");
}

pub fn chatKeyDiffersFromTheTranslationKeyTest(_: std.Io, _: std.mem.Allocator) !void {
    var i_buf = "i".*;
    var u_buf = "u".*;
    const p: @import("gw_yomi").ai.Prompt = .{ .instructions = &i_buf, .user = &u_buf };
    const k = ai_cache.key(.anthropic, "m", p);
    const c = ai_cache.chatKey(.anthropic, "m", p);
    try testz.expectTrue(!std.mem.eql(u8, &k, &c));
    try testz.expectEqualStr(&c, &ai_cache.chatKey(.anthropic, "m", p));
}

// ─── define: an AI definition for a card's selection ────────────────────

pub fn defineBuildsAPromptWithTheSentenceAndSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const define = @import("gw_yomi").define;
    var p = try define.buildPrompt(alloc, .{ .text = "名の売れた", .sentence = "名の売れた医者だ", .medium = .novel, .level = .n3 });
    defer p.deinit(alloc);
    try testz.expectTrue(std.mem.startsWith(u8, p.instructions, define.app_rules));
    try testz.expectTrue(std.mem.indexOf(u8, p.instructions, "JLPT N3") != null);
    try testz.expectEqualStr(p.user, "Sentence: 名の売れた医者だ\nExpression: 名の売れた\n");
}

pub fn defineParsesTheJsonAnswerAndRefusesAnEmptyOneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const define = @import("gw_yomi").define;
    var d = try define.parse(alloc, "```json\n{\"reading\":\"なのうれた\",\"meaning\":\" well-known; famous \",\"form\":\"名の売れる\"}\n```");
    defer d.deinit();
    try testz.expectEqualStr(d.reading, "なのうれた");
    try testz.expectEqualStr(d.meaning, "well-known; famous");
    try testz.expectEqualStr(d.form, "名の売れる");
    try testz.expectError(define.parse(alloc, "{\"reading\":\"な\",\"meaning\":\"\"}"), error.NoDefinition);
    try testz.expectError(define.parse(alloc, "no idea"), error.NoDefinition);
}
