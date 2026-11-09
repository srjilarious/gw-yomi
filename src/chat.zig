// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Follow-up questions about a bubble's AI translation: a short chat
//! whose every reply also names the words and grammar it explained.
//!
//! **Stateless turns.** Each question is one ordinary `ai.Prompt`: the
//! bubble (and its neighbours), the translation the reader is asking
//! about, every earlier question and answer, then the new question. No
//! provider-side session, so it goes out the same way a translation does
//! -- `ai.buildBody`, `claude -p`, OkHttp -- and works with all four
//! providers. A chat is a handful of turns, so resending them is cheap.
//!
//! **Every reply is categorized.** The model answers in JSON: the answer
//! text and `points`, each a learn.zig item (`vocab:` / `grammar:`), a
//! `Category` and a one-line note. The app logs each point as an
//! `explain` event (`explainEvent`), which the learner model counts like
//! a lookup, and the note stays in the log for studying later. A reply
//! that isn't JSON still shows: it becomes the answer with no points.
//!
//! **Transcript.** `Transcript` is what the app caches per bubble (the
//! AI cache, under `ai_cache.chatKey`) so reopening the bubble shows the
//! conversation again.

const std = @import("std");
const ai = @import("ai.zig");
const learn = @import("learn.zig");

/// The kinds of point a reply can name. Fixed so a study view can group
/// by them; anything else the model invents lands on `other`.
pub const Category = enum {
    particle,
    conjugation,
    auxiliary,
    sentence_ending,
    expression,
    keigo,
    vocabulary,
    kanji,
    other,

    /// The snake_case name, or a kebab/space spelling of it, any case.
    /// Anything unrecognised is `other`.
    pub fn parse(text: []const u8) Category {
        var buf: [32]u8 = undefined;
        if (text.len > buf.len) return .other;
        for (text, 0..) |c, i| buf[i] = if (c == '-' or c == ' ') '_' else std.ascii.toLower(c);
        return std.meta.stringToEnum(Category, buf[0..text.len]) orelse .other;
    }
};

/// The response contract.
pub const app_rules =
    "You are helping someone reading a Japanese manga understand one speech bubble. You are " ++
    "given the OCR text of the bubble (sometimes with the bubbles around it), the translation " ++
    "and notes they were already shown, and any earlier questions in this conversation. Answer " ++
    "their new question clearly and briefly, in plain text: no markdown tables, headings, bold or " ++
    "bullet symbols, and no romanization unless asked. The text comes from OCR and may contain " ++
    "recognition errors.\n\n" ++
    "Also list in `points` every Japanese word or grammar point your answer explains, so the " ++
    "reader can study it later. Give each one:\n" ++
    "- `item`: `vocab:<the word's dictionary form in Japanese>` or " ++
    "`grammar:<short-english-kebab-name>` (e.g. `grammar:te-shimau`, `grammar:causative-passive`)\n" ++
    "- `category`: one of particle, conjugation, auxiliary, sentence_ending, expression, keigo, " ++
    "vocabulary, kanji, other\n" ++
    "- `note`: one short sentence saying what it means or does here.\n" ++
    "Leave `points` empty if the answer explains nothing Japanese.\n\n" ++
    "Reply with only this JSON object -- no prose around it, no code fences:\n" ++
    "{\"answer\":\"...\",\"points\":[{\"item\":\"grammar:...\",\"category\":\"conjugation\",\"note\":\"...\"}]}";

/// `app_rules` for a sentence of a novel: exact text, so no OCR caveat.
pub const novel_rules =
    "You are helping someone reading a Japanese novel understand one sentence. You are " ++
    "given the sentence (sometimes with the sentences around it), the translation and notes " ++
    "they were already shown, and any earlier questions in this conversation. Answer " ++
    "their new question clearly and briefly, in plain text: no markdown tables, headings, bold or " ++
    "bullet symbols, and no romanization unless asked.\n\n" ++
    "Also list in `points` every Japanese word or grammar point your answer explains, so the " ++
    "reader can study it later. Give each one:\n" ++
    "- `item`: `vocab:<the word's dictionary form in Japanese>` or " ++
    "`grammar:<short-english-kebab-name>` (e.g. `grammar:te-shimau`, `grammar:causative-passive`)\n" ++
    "- `category`: one of particle, conjugation, auxiliary, sentence_ending, expression, keigo, " ++
    "vocabulary, kanji, other\n" ++
    "- `note`: one short sentence saying what it means or does here.\n" ++
    "Leave `points` empty if the answer explains nothing Japanese.\n\n" ++
    "Reply with only this JSON object -- no prose around it, no code fences:\n" ++
    "{\"answer\":\"...\",\"points\":[{\"item\":\"grammar:...\",\"category\":\"conjugation\",\"note\":\"...\"}]}";

/// One word or grammar point a reply explained.
pub const Point = struct {
    /// A learn.zig item key.
    item: []const u8,
    /// A `Category` name.
    category: []const u8 = "other",
    note: []const u8 = "",
};

/// One question and its reply.
pub const Turn = struct {
    question: []const u8,
    answer: []const u8,
    points: []const Point = &.{},
};

pub const PromptInput = struct {
    dialog: []const u8,
    medium: ai.Medium = .manga,
    previous: ?[]const u8 = null,
    next: ?[]const u8 = null,
    /// The translation the reader is asking about, as it was shown.
    translation: []const u8,
    /// The conversation so far, oldest first.
    history: []const Turn = &.{},
    question: []const u8,
    level: learn.Level = .none,
};

/// The two messages for the next question; send them like any other
/// `ai.Prompt`.
pub fn buildPrompt(alloc: std.mem.Allocator, in: PromptInput) !ai.Prompt {
    const rules = switch (in.medium) {
        .manga => app_rules,
        .novel => novel_rules,
    };
    const instructions = if (in.level != .none)
        try std.fmt.allocPrint(alloc, "{s}\n\nThe reader is at about JLPT {s}.", .{ rules, in.level.label() })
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
    try w.print("\nTranslation shown to the reader:\n{s}\n", .{in.translation});
    for (in.history) |t| {
        try w.print("\nReader asked: {s}\nYou answered: {s}\n", .{ t.question, t.answer });
    }
    try w.print("\nReader asks: {s}\n", .{in.question});
    return .{ .instructions = instructions, .user = try out.toOwnedSlice() };
}

/// A parsed reply. Everything lives in `arena`; `deinit` frees it all.
pub const Reply = struct {
    arena: std.heap.ArenaAllocator,
    answer: []const u8,
    /// Only points with a usable item, normalized (see `parse`).
    points: []const Point,

    pub fn deinit(self: *Reply) void {
        self.arena.deinit();
    }
};

/// The reply in an answer's text. Reads from the first `{` to the last
/// `}`, tolerating a code fence or a sentence around the object. A reply
/// with no readable JSON (or no `answer` in it) is shown as it came, with
/// no points: the reader still gets the explanation, only the logging is
/// lost. Points whose item isn't `vocab:` / `grammar:` are dropped;
/// grammar names go through `learn.grammarKey` so they meet the quiz's and
/// the deinflector's keys, and categories are normalized to `Category`.
pub fn parse(alloc: std.mem.Allocator, text: []const u8) !Reply {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const Wire = struct {
        answer: ?[]const u8 = null,
        points: []const Point = &.{},
    };
    const wire: ?Wire = blk: {
        const open = std.mem.indexOfScalar(u8, text, '{') orelse break :blk null;
        const close = std.mem.lastIndexOfScalar(u8, text, '}') orelse break :blk null;
        if (close < open) break :blk null;
        break :blk std.json.parseFromSliceLeaky(Wire, a, text[open .. close + 1], .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    };
    const w = wire orelse Wire{};
    const answer = w.answer orelse std.mem.trim(u8, text, " \t\r\n");

    var points: std.ArrayList(Point) = .empty;
    for (w.points) |p| {
        const item = (try normalizeItem(a, p.item)) orelse continue;
        try points.append(a, .{
            .item = item,
            .category = @tagName(Category.parse(p.category)),
            .note = std.mem.trim(u8, p.note, " \t\r\n"),
        });
    }
    return .{ .arena = arena, .answer = try a.dupe(u8, answer), .points = points.items };
}

/// `vocab:<term>` trimmed, or `grammar:<name>` through `learn.grammarKey`;
/// null for anything else or an empty name.
fn normalizeItem(a: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const item = std.mem.trim(u8, raw, " \t\r\n`");
    if (std.mem.startsWith(u8, item, "vocab:")) {
        const term = std.mem.trim(u8, item["vocab:".len..], " ");
        if (term.len == 0) return null;
        return try learn.vocabKey(a, term);
    }
    if (std.mem.startsWith(u8, item, "grammar:")) {
        const key = try learn.grammarKey(a, item["grammar:".len..]);
        if (key.len == "grammar:".len) return null;
        return key;
    }
    return null;
}

/// The `explain` event for one point of a reply. Borrows from `p`; fill
/// in `id`, `ts`, `device` and where it happened.
pub fn explainEvent(p: Point) learn.Event {
    return .{
        .id = "",
        .ts = 0,
        .device = "",
        .kind = .explain,
        .item = p.item,
        .category = p.category,
        .note = p.note,
    };
}

/// A bubble's conversation, as the app caches it.
pub const Transcript = struct {
    turns: []const Turn = &.{},
};

/// `turns` as one JSON object, for the cache. Owned.
pub fn encodeTranscript(alloc: std.mem.Allocator, turns: []const Turn) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(Transcript{ .turns = turns }, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// A cached transcript back, everything allocated in `arena`.
pub fn parseTranscript(arena: std.mem.Allocator, text: []const u8) !Transcript {
    return std.json.parseFromSliceLeaky(Transcript, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}
