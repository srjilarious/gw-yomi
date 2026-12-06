// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The spellings a German, French or Spanish lookup tries: what
//! `kana.variants` is for Japanese. The text as written comes first, then
//! each change a reader's eye makes without noticing, one step each, so
//! `dict.lookup` ranks a match that needed fewer of them higher.
//!
//! - **Cleaned up, at no cost:** the soft hyphens and zero-width marks an
//!   ebook hides inside words are dropped, a typographic apostrophe (’)
//!   becomes the ASCII one dictionaries file elisions under, and runs of
//!   whitespace (a phrase across a line break) become one space.
//! - **Case:** lower case ("Die" at the start of a sentence is "die"),
//!   then capitalized ("HAUS" in a heading is "Haus"). German nouns are
//!   capitalized in the dictionary, so the text as written stays first.
//! - **French elision:** "l'homme" is also tried as "homme", and "qu'il"
//!   as "il", so a tap anywhere on an elided word finds the word.
//! - **Spanish accents:** a pronoun attached to a verb moves its stress
//!   mark ("pide" + "selo" is "pídeselo"), so once the deinflection rules
//!   strip the pronouns the stem needs its accent back off. The fully
//!   unaccented spelling is offered as a last resort for that.

const std = @import("std");
const lang = @import("lang.zig");
const kana = @import("kana.zig");

pub const Language = lang.Language;
pub const Variant = kana.Variant;

/// Every spelling of `text` worth looking up in `language` (one of the
/// spaced ones), the cleaned-up text first with `steps` 0. A spelling
/// reachable more than one way keeps its fewest steps. Strings are
/// allocated from `alloc` -- meant for a scratch arena.
pub fn variants(alloc: std.mem.Allocator, language: Language, text: []const u8) ![]Variant {
    var out: std.ArrayList(Variant) = .empty;
    const clean = try cleanUp(alloc, text);
    try out.append(alloc, .{ .text = clean, .steps = 0 });

    try addVariant(alloc, &out, .{ .text = try mapLetters(alloc, clean, .lower), .steps = 1 });
    try addVariant(alloc, &out, .{ .text = try mapLetters(alloc, clean, .capitalized), .steps = 1 });

    switch (language) {
        .fr => {
            const n = out.items.len;
            for (0..n) |i| {
                const v = out.items[i];
                if (unelided(v.text)) |rest| try addVariant(alloc, &out, .{ .text = rest, .steps = v.steps + 1 });
            }
        },
        .es => {
            const n = out.items.len;
            for (0..n) |i| {
                const v = out.items[i];
                const plain = try stripAcute(alloc, v.text);
                if (!std.mem.eql(u8, plain, v.text)) try addVariant(alloc, &out, .{ .text = plain, .steps = v.steps + 1 });
            }
        },
        .ja, .de => {},
    }
    return out.toOwnedSlice(alloc);
}

fn addVariant(alloc: std.mem.Allocator, out: *std.ArrayList(Variant), v: Variant) !void {
    if (v.text.len == 0) return;
    for (out.items) |*existing| {
        if (std.mem.eql(u8, existing.text, v.text)) {
            existing.steps = @min(existing.steps, v.steps);
            return;
        }
    }
    try out.append(alloc, v);
}

/// `text` without soft hyphens and zero-width marks, with typographic
/// apostrophes made ASCII and whitespace runs made one space.
pub fn cleanUp(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var space = false;
    while (i < text.len) {
        const d = lang.decodeAt(text, i);
        i += d.len;
        if (lang.isIgnorable(d.cp)) continue;
        if (isSpace(d.cp)) {
            space = true;
            continue;
        }
        if (space and out.items.len > 0) try out.append(alloc, ' ');
        space = false;
        if (lang.isApostrophe(d.cp)) {
            try out.append(alloc, '\'');
            continue;
        }
        try appendCodepoint(alloc, &out, d.cp);
    }
    return out.toOwnedSlice(alloc);
}

pub fn isSpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0xA0, 0x202F, 0x2009, 0x3000 => true,
        else => false,
    };
}

const Case = enum { lower, capitalized };

/// `text` in lower case, or with its first letter upper case and the
/// rest lower.
fn mapLetters(alloc: std.mem.Allocator, text: []const u8, case: Case) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var first = true;
    while (i < text.len) {
        const d = lang.decodeAt(text, i);
        i += d.len;
        var cp = lang.foldCase(d.cp);
        if (case == .capitalized and first and lang.isLatinLetter(d.cp)) cp = lang.upperCase(cp);
        if (lang.isLatinLetter(d.cp)) first = false;
        try appendCodepoint(alloc, &out, cp);
    }
    return out.toOwnedSlice(alloc);
}

/// The French elided articles and pronouns, as they're written before
/// the apostrophe, lower case.
const elisions = [_][]const u8{
    "l", "d", "j", "m", "n", "s", "t", "c", "qu", "jusqu", "lorsqu", "puisqu", "quoiqu",
};

/// What follows an elided word at the start of `text` ("homme" in
/// "l'homme", "il" in "qu'il"), or null when it doesn't start with one.
/// `text` has been through `cleanUp`, so the apostrophe is ASCII.
pub fn unelided(text: []const u8) ?[]const u8 {
    const apos = std.mem.indexOfScalar(u8, text, '\'') orelse return null;
    if (apos + 1 >= text.len) return null;
    const head = text[0..apos];
    for (elisions) |e| {
        if (std.ascii.eqlIgnoreCase(head, e)) return text[apos + 1 ..];
    }
    return null;
}

/// `text` with the acute accents on its vowels taken off (á é í ó ú,
/// either case); ñ and ü keep theirs, since they're different letters.
fn stripAcute(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const d = lang.decodeAt(text, i);
        i += d.len;
        const cp: u21 = switch (d.cp) {
            0xE1 => 'a',
            0xE9 => 'e',
            0xED => 'i',
            0xF3 => 'o',
            0xFA => 'u',
            0xC1 => 'A',
            0xC9 => 'E',
            0xCD => 'I',
            0xD3 => 'O',
            0xDA => 'U',
            else => d.cp,
        };
        try appendCodepoint(alloc, &out, cp);
    }
    return out.toOwnedSlice(alloc);
}

fn appendCodepoint(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch {
        try out.appendSlice(alloc, "\u{FFFD}");
        return;
    };
    try out.appendSlice(alloc, buf[0..n]);
}

/// Byte offsets in `text` where a lookup of `language` (a spaced one)
/// could end: after each of its first `max_words` words. `text` starts
/// at a word. Words may be joined by spaces, hyphens ("dit-elle") and
/// apostrophes ("aujourd'hui"); anything else -- punctuation, a digit, a
/// quote -- ends the phrase. An apostrophe straight after a word is
/// included in that end, so French's "l'" is one of the offsets for
/// "l'homme". Owned by `alloc`, shortest first.
pub fn wordEnds(alloc: std.mem.Allocator, language: Language, text: []const u8, max_words: usize) ![]usize {
    var ends: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < text.len and ends.items.len < max_words) {
        // One word.
        const start = i;
        while (i < text.len) {
            const d = lang.decodeAt(text, i);
            if (!language.isWordChar(d.cp)) break;
            i += d.len;
        }
        if (i == start) break;
        if (i < text.len) {
            const d = lang.decodeAt(text, i);
            if (lang.isApostrophe(d.cp)) {
                i += d.len;
                try ends.append(alloc, i);
                continue;
            }
        }
        try ends.append(alloc, i);
        // What joins it to the next word.
        var joined = false;
        while (i < text.len) {
            const d = lang.decodeAt(text, i);
            if (isSpace(d.cp) or d.cp == '-' or d.cp == 0x2010 or d.cp == 0x2011) {
                i += d.len;
                joined = true;
                continue;
            }
            break;
        }
        if (!joined) break;
    }
    return ends.toOwnedSlice(alloc);
}
