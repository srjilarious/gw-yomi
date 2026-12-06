// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Asking the AI what a stretch of text means, for an Anki card whose
//! word the dictionary doesn't have.
//!
//! The card editor lets the reader widen a card's word past what the
//! dictionary's longest match found (`売れた` to `名の売れた`). The app
//! first looks the selection up in the dictionary; when nothing matches
//! it whole, it can ask here: the selection and the sentence it's in go
//! out, and a reading and a short meaning, as it is used there, come
//! back to fill the card's fields.
//!
//! Like `quiz`, this is an ordinary `ai.Prompt` with a JSON reply, sent
//! and cached the same way as a translation.

const std = @import("std");
const ai = @import("ai.zig");
const learn = @import("learn.zig");

/// The response contract.
pub const app_rules =
    "You help someone reading Japanese make a flashcard. You are given one expression they " ++
    "selected and the sentence it comes from. Give the expression's reading in hiragana (katakana " ++
    "words stay in katakana) and a short English meaning of the expression as it is used in this " ++
    "sentence: a dictionary-style gloss, a few words to one line, several senses separated by " ++
    "semicolons only if the sentence really leaves it open. If the expression is a set phrase or " ++
    "idiom, give its idiomatic meaning. Also give `form`: the expression's dictionary form if it is " ++
    "conjugated, else the expression as given.\n\n" ++
    "Reply with only this JSON object -- no prose, no markdown, no code fences:\n" ++
    "{\"reading\":\"...\",\"meaning\":\"...\",\"form\":\"...\"}";

/// The response contract for `language`: `app_rules` for Japanese; for
/// the others no reading, and instead the grammar a card wants beside
/// the word (`grammar`): a noun's article and plural, a verb's principal
/// parts. Static.
pub fn rulesFor(language: ai.Language) []const u8 {
    return switch (language) {
        .ja => app_rules,
        inline else => |l| comptime spacedRules(l),
    };
}

fn spacedRules(comptime l: ai.Language) []const u8 {
    const example = switch (l) {
        .de => "\"der Hund, -e\" for a noun, \"gehen, ging, ist gegangen\" for a verb",
        .fr => "\"le chien, -s\" or \"la mer\" for a noun, \"prendre, pris\" for a verb",
        .es => "\"el perro, -s\" or \"la mano\" for a noun, \"poder (o→ue)\" for a verb",
        .ja => unreachable,
    };
    return "You help someone reading " ++ l.name() ++ " make a flashcard. You are given one expression they " ++
        "selected and the sentence it comes from. Give a short English meaning of the expression as it is used in this " ++
        "sentence: a dictionary-style gloss, a few words to one line, several senses separated by " ++
        "semicolons only if the sentence really leaves it open. If the expression is a set phrase or " ++
        "idiom, give its idiomatic meaning. Also give `form`: the expression's dictionary form if it is " ++
        "inflected, else the expression as given; and `grammar`: its gender and plural or principal parts " ++
        "(e.g. " ++ example ++ "), or an empty string for anything else. Leave `reading` empty.\n\n" ++
        "Reply with only this JSON object -- no prose, no markdown, no code fences:\n" ++
        "{\"reading\":\"\",\"meaning\":\"...\",\"form\":\"...\",\"grammar\":\"...\"}";
}

pub const PromptInput = struct {
    /// The selected expression, as written in the sentence.
    text: []const u8,
    /// The bubble or sentence it's in.
    sentence: []const u8,
    medium: ai.Medium = .manga,
    language: ai.Language = .ja,
    level: learn.Level = .none,
};

/// The two messages for the question; send them like any other `ai.Prompt`.
pub fn buildPrompt(alloc: std.mem.Allocator, in: PromptInput) !ai.Prompt {
    const rules = rulesFor(in.language);
    const instructions = if (in.level != .none)
        try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ rules, in.level.sentence() })
    else
        try alloc.dupe(u8, rules);
    errdefer alloc.free(instructions);

    const source = switch (in.medium) {
        .manga => "Speech bubble (from OCR, may contain recognition errors)",
        .novel => "Sentence",
    };
    const user = try std.fmt.allocPrint(alloc, "{s}: {s}\nExpression: {s}\n", .{ source, in.sentence, in.text });
    return .{ .instructions = instructions, .user = user };
}

/// A parsed answer. Everything lives in `arena`; `deinit` frees it all.
pub const Definition = struct {
    arena: std.heap.ArenaAllocator,
    reading: []const u8,
    meaning: []const u8,
    /// The dictionary form, or empty when the model gave none.
    form: []const u8,
    /// German, French, Spanish: gender and plural or principal parts, or
    /// empty.
    grammar: []const u8 = "",

    pub fn deinit(self: *Definition) void {
        self.arena.deinit();
    }
};

/// The definition in an answer's text: the JSON object between its first
/// `{` and last `}` (a code fence or a stray sentence around it is
/// tolerated). `error.NoDefinition` when there's no readable object or it
/// has no meaning, so the app can say so rather than fill a card with
/// nothing.
pub fn parse(alloc: std.mem.Allocator, text: []const u8) !Definition {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const Wire = struct {
        reading: []const u8 = "",
        meaning: []const u8 = "",
        form: []const u8 = "",
        grammar: []const u8 = "",
    };
    const open = std.mem.indexOfScalar(u8, text, '{') orelse return error.NoDefinition;
    const close = std.mem.lastIndexOfScalar(u8, text, '}') orelse return error.NoDefinition;
    if (close < open) return error.NoDefinition;
    const wire = std.json.parseFromSliceLeaky(Wire, a, text[open .. close + 1], .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoDefinition,
    };
    const meaning = std.mem.trim(u8, wire.meaning, " \t\r\n");
    if (meaning.len == 0) return error.NoDefinition;
    return .{
        .arena = arena,
        .reading = std.mem.trim(u8, wire.reading, " \t\r\n"),
        .meaning = meaning,
        .form = std.mem.trim(u8, wire.form, " \t\r\n"),
        .grammar = std.mem.trim(u8, wire.grammar, " \t\r\n"),
    };
}
