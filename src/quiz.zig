// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The study-mode question about a bubble: guess first, then see.
//!
//! Instead of a translation, the AI is asked for a multiple-choice
//! question -- the right reading of the bubble and three wrong ones, each
//! wrong one built from **one specific misunderstanding** and tagged with
//! it (`Choice.tag`, in learn.zig's `vocab:` / `grammar:` item shapes).
//! That tag is the point: picking a wrong answer says *what* was
//! misread, and the learner model counts it against that item. The
//! correct pick credits every item the bubble tested (`Quiz.points`).
//!
//! Same transport as the translation lookup (ai.zig): this only builds
//! the `ai.Prompt` and reads the answer text back, and the app sends it
//! with whatever it already sends `ai` requests with. The answer is
//! cacheable the same way too, keyed by the prompt.

const std = @import("std");
const ai = @import("ai.zig");
const learn = @import("learn.zig");

/// The response contract. JSON only, so the answer can be parsed rather
/// than shown, and every field the app needs spelled out.
pub const app_rules =
    "You write a quick comprehension check for someone reading a Japanese manga, so they can " ++
    "guess what a speech bubble means before seeing the answer. You are given the OCR text of " ++
    "one bubble, sometimes with the bubbles before and after it for context.\n\n" ++
    "Write exactly 4 short English readings of the current bubble: one correct, natural " ++
    "translation and three wrong ones. Each wrong one must look plausible to a learner and come " ++
    "from exactly ONE specific misunderstanding of the Japanese: a misread or confused word, a " ++
    "misparsed conjugation or grammar pattern, the wrong subject or object, the wrong tense, " ++
    "negation or politeness. Keep all four about the same length and style so the right one " ++
    "doesn't stand out. Where words are listed as unfamiliar to the reader, prefer " ++
    "misunderstandings involving them.\n\n" ++
    "For each choice give `tag`: the misunderstanding it comes from, written as " ++
    "`vocab:<the word's dictionary form in Japanese>` or `grammar:<short-english-kebab-name>` " ++
    "(e.g. `grammar:te-shimau`, `grammar:causative-passive`), and an empty string for the " ++
    "correct choice. Give `why`: one short sentence saying why it is right or what it gets " ++
    "wrong. Also list in `points` every word and grammar point the bubble tests, in the same " ++
    "two formats.\n\n" ++
    "The text comes from OCR and may contain recognition errors; read it as what it most likely " ++
    "says. Reply with only this JSON object -- no prose, no markdown, no code fences:\n" ++
    "{\"choices\":[{\"text\":\"...\",\"correct\":true,\"tag\":\"\",\"why\":\"...\"}," ++
    "{\"text\":\"...\",\"correct\":false,\"tag\":\"grammar:...\",\"why\":\"...\"}],\"points\":[\"vocab:...\",\"grammar:...\"]}";

/// `app_rules` for a sentence of a novel: exact text, so no OCR caveat.
pub const novel_rules =
    "You write a quick comprehension check for someone reading a Japanese novel, so they can " ++
    "guess what a sentence means before seeing the answer. You are given one sentence, " ++
    "sometimes with the sentences before and after it for context.\n\n" ++
    "Write exactly 4 short English readings of the current sentence: one correct, natural " ++
    "translation and three wrong ones. Each wrong one must look plausible to a learner and come " ++
    "from exactly ONE specific misunderstanding of the Japanese: a misread or confused word, a " ++
    "misparsed conjugation or grammar pattern, the wrong subject or object, the wrong tense, " ++
    "negation or politeness. Keep all four about the same length and style so the right one " ++
    "doesn't stand out. Where words are listed as unfamiliar to the reader, prefer " ++
    "misunderstandings involving them.\n\n" ++
    "For each choice give `tag`: the misunderstanding it comes from, written as " ++
    "`vocab:<the word's dictionary form in Japanese>` or `grammar:<short-english-kebab-name>` " ++
    "(e.g. `grammar:te-shimau`, `grammar:causative-passive`), and an empty string for the " ++
    "correct choice. Give `why`: one short sentence saying why it is right or what it gets " ++
    "wrong. Also list in `points` every word and grammar point the sentence tests, in the same " ++
    "two formats.\n\n" ++
    "Reply with only this JSON object -- no prose, no markdown, no code fences:\n" ++
    "{\"choices\":[{\"text\":\"...\",\"correct\":true,\"tag\":\"\",\"why\":\"...\"}," ++
    "{\"text\":\"...\",\"correct\":false,\"tag\":\"grammar:...\",\"why\":\"...\"}],\"points\":[\"vocab:...\",\"grammar:...\"]}";

/// The response contract for `language` and `medium`: `app_rules` and
/// `novel_rules` for Japanese, word for word, and the same naming the
/// language for the others. Static.
pub fn rulesFor(language: ai.Language, medium: ai.Medium) []const u8 {
    return switch (language) {
        .ja => switch (medium) {
            .manga => app_rules,
            .novel => novel_rules,
        },
        inline else => |l| switch (medium) {
            .manga => comptime spacedRules(l, .manga),
            .novel => comptime spacedRules(l, .novel),
        },
    };
}

fn spacedRules(comptime l: ai.Language, comptime medium: ai.Medium) []const u8 {
    const name = l.name();
    const examples = switch (l) {
        .de => "`grammar:dative-case`, `grammar:separable-verb`",
        .fr => "`grammar:subjonctif`, `grammar:passe-compose`",
        .es => "`grammar:subjuntivo`, `grammar:ser-vs-estar`",
        .ja => unreachable,
    };
    const intro = switch (medium) {
        .manga => "You write a quick comprehension check for someone reading a " ++ name ++ " comic, so they can " ++
            "guess what a speech bubble means before seeing the answer. You are given the OCR text of " ++
            "one bubble, sometimes with the bubbles before and after it for context.\n\n",
        .novel => "You write a quick comprehension check for someone reading a " ++ name ++ " novel, so they can " ++
            "guess what a sentence means before seeing the answer. You are given one sentence, " ++
            "sometimes with the sentences before and after it for context.\n\n",
    };
    const unit = if (medium == .manga) "bubble" else "sentence";
    const ocr = if (medium == .manga)
        "The text comes from OCR and may contain recognition errors; read it as what it most likely " ++
            "says. "
    else
        "";
    return intro ++
        "Write exactly 4 short English readings of the current " ++ unit ++ ": one correct, natural " ++
        "translation and three wrong ones. Each wrong one must look plausible to a learner and come " ++
        "from exactly ONE specific misunderstanding of the " ++ name ++ ": a misread or confused word, a " ++
        "misparsed conjugation or grammar pattern, the wrong case, subject or object, the wrong tense, " ++
        "negation or mood. Keep all four about the same length and style so the right one " ++
        "doesn't stand out. Where words are listed as unfamiliar to the reader, prefer " ++
        "misunderstandings involving them.\n\n" ++
        "For each choice give `tag`: the misunderstanding it comes from, written as " ++
        "`vocab:<the word's dictionary form in " ++ name ++ ">` or `grammar:<short-english-kebab-name>` " ++
        "(e.g. " ++ examples ++ "), and an empty string for the " ++
        "correct choice. Give `why`: one short sentence saying why it is right or what it gets " ++
        "wrong. Also list in `points` every word and grammar point the " ++ unit ++ " tests, in the same " ++
        "two formats.\n\n" ++
        ocr ++ "Reply with only this JSON object -- no prose, no markdown, no code fences:\n" ++
        "{\"choices\":[{\"text\":\"...\",\"correct\":true,\"tag\":\"\",\"why\":\"...\"}," ++
        "{\"text\":\"...\",\"correct\":false,\"tag\":\"grammar:...\",\"why\":\"...\"}],\"points\":[\"vocab:...\",\"grammar:...\"]}";
}

pub const PromptInput = struct {
    dialog: []const u8,
    medium: ai.Medium = .manga,
    language: ai.Language = .ja,
    previous: ?[]const u8 = null,
    next: ?[]const u8 = null,
    level: learn.Level = .none,
    /// Words in the bubble the learner model says are new or shaky, as
    /// they are written in the bubble.
    unfamiliar: []const []const u8 = &.{},
};

/// The two messages a quiz request carries; send them like any other
/// `ai.Prompt`.
pub fn buildPrompt(alloc: std.mem.Allocator, in: PromptInput) !ai.Prompt {
    const rules = rulesFor(in.language, in.medium);
    const instructions = if (in.level != .none)
        try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ rules, in.level.sentence() })
    else
        try alloc.dupe(u8, rules);
    errdefer alloc.free(instructions);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    const unit = in.medium.unit();
    if (in.previous) |p| try w.print("Previous {s}: {s}\n", .{ unit, p });
    try w.print("Current {s}: {s}\n", .{ unit, in.dialog });
    if (in.next) |n| try w.print("Next {s}: {s}\n", .{ unit, n });
    if (in.unfamiliar.len > 0) {
        try w.writeAll("Unfamiliar to the reader:");
        for (in.unfamiliar, 0..) |u, i| try w.print("{s} {s}", .{ if (i == 0) "" else ",", u });
        try w.writeAll("\n");
    }
    return .{ .instructions = instructions, .user = try out.toOwnedSlice() };
}

pub const Choice = struct {
    text: []const u8,
    correct: bool,
    /// The misunderstanding a wrong choice stands for; empty on the right one.
    tag: []const u8 = "",
    why: []const u8 = "",
};

/// A parsed question. Everything lives in `arena`; `deinit` frees it all.
pub const Quiz = struct {
    arena: std.heap.ArenaAllocator,
    choices: []Choice,
    points: []const []const u8,

    pub fn deinit(self: *Quiz) void {
        self.arena.deinit();
    }

    /// Index of the right answer. `parse` guarantees exactly one.
    pub fn correctIndex(self: *const Quiz) usize {
        for (self.choices, 0..) |c, i| if (c.correct) return i;
        unreachable;
    }

    /// Reorders the choices with `seed`, so the right answer isn't
    /// wherever the model habitually puts it (first, usually).
    pub fn shuffle(self: *Quiz, seed: u64) void {
        var prng: std.Random.DefaultPrng = .init(seed);
        prng.random().shuffle(Choice, self.choices);
    }
};

pub const max_choices = 6;

pub const ParseError = error{ NoJson, BadQuiz } || std.mem.Allocator.Error;

/// The quiz in an answer's text. Tolerates what models do despite being
/// told not to -- a code fence or a sentence around the object -- by
/// reading from the first `{` to the last `}`. Rejects anything without
/// 2..`max_choices` choices and exactly one correct.
pub fn parse(alloc: std.mem.Allocator, text: []const u8) ParseError!Quiz {
    const open = std.mem.indexOfScalar(u8, text, '{') orelse return error.NoJson;
    const close = std.mem.lastIndexOfScalar(u8, text, '}') orelse return error.NoJson;
    if (close < open) return error.NoJson;

    var arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const Wire = struct {
        choices: []Choice,
        points: []const []const u8 = &.{},
    };
    const wire = std.json.parseFromSliceLeaky(Wire, a, text[open .. close + 1], .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadQuiz,
    };
    if (wire.choices.len < 2 or wire.choices.len > max_choices) return error.BadQuiz;
    var right: usize = 0;
    for (wire.choices) |c| {
        if (c.correct) right += 1;
        if (std.mem.trim(u8, c.text, " \t\r\n").len == 0) return error.BadQuiz;
    }
    if (right != 1) return error.BadQuiz;

    return .{ .arena = arena, .choices = wire.choices, .points = wire.points };
}

/// The `quiz` event for picking `choice`: correct or not, the picked
/// choice's tag when it was wrong, and what the bubble tested. Borrows
/// from `q`; fill in `id`, `ts`, `device` and where it happened.
pub fn answerEvent(q: *const Quiz, choice: usize, tag_buf: *[1][]const u8) learn.Event {
    const c = q.choices[choice];
    const tags: []const []const u8 = if (!c.correct and c.tag.len > 0) blk: {
        tag_buf[0] = c.tag;
        break :blk tag_buf[0..1];
    } else &.{};
    return .{
        .id = "",
        .ts = 0,
        .device = "",
        .kind = .quiz,
        .correct = c.correct,
        .tags = tags,
        .items = q.points,
    };
}
