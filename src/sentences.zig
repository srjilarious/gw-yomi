// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Splitting prose into sentences: in an ebook, the unit the AI
//! translation, the study quiz and the follow-up chat work on, the way a
//! speech bubble is in a manga.
//!
//! **Input is paragraphs, output is spans.** `split` takes a chapter's
//! paragraphs (`epub.textBlocks`, or whatever the app's renderer
//! extracted) and returns each sentence as a paragraph index plus a
//! codepoint range in it, so the app can map a tap back to its sentence
//! and highlight it where it's drawn. A sentence never crosses a
//! paragraph.
//!
//! **The rules, for Japanese prose:**
//! - a sentence ends after `。！？!?．` (and any run of them), plus any
//!   closing brackets or quotes right after, so `「行くよ！」` stays whole;
//! - inside brackets (`「」『』（）` ...) it doesn't, so a quoted line of
//!   several sentences stays one unit like the bubble it would be in a
//!   manga, unless it runs past `long_quote` codepoints;
//! - a closing bracket that ends the quote a sentence is in also ends the
//!   sentence when nothing attaches to it: end of paragraph, whitespace,
//!   or another opening bracket. `「行こう」と言った。` is one sentence;
//!   `「行こう」「うん」` is two;
//! - leading and trailing whitespace (including U+3000, the indent of
//!   most Japanese paragraphs) is left out of the span.
//!
//! **The rules, for German, French and Spanish** (`splitIn`): quotes
//! aren't tracked at all -- German opens with „ and closes with “, which
//! is the English opener, and ’ is as often an apostrophe as a quote --
//! so a sentence ends after `.!?…` (and any run of them, plus closing
//! quotes and brackets), but only when what comes next starts a
//! sentence: an upper-case letter or a digit, possibly behind spaces,
//! opening quotes, a dash or Spanish's ¿¡, or the end of the paragraph.
//! That keeps « Quoi ? » dit-il and "z. B. das" whole. A full stop after
//! a known abbreviation ("Dr.", "Mme.", "Sra.") or a single letter (an
//! initial) never ends one, and in German neither does one after a
//! number, which is how ordinals are written ("am 3. Mai").

const std = @import("std");
const lang = @import("lang.zig");

pub const Sentence = struct {
    /// Index of the paragraph it's in.
    block: u32,
    /// Codepoint offsets into that paragraph, `end` exclusive.
    start: u32,
    end: u32,
};

/// Inside brackets, a terminator ends the sentence anyway once it is
/// this many codepoints long, so a page-long quote isn't one unit.
pub const long_quote: u32 = 120;

fn isTerminator(cp: u21) bool {
    return switch (cp) {
        '。', '！', '？', '!', '?', '．', '‼', '⁇', '⁈', '⁉' => true,
        else => false,
    };
}

fn isOpener(cp: u21) bool {
    return switch (cp) {
        '「', '『', '（', '(', '【', '〈', '《', '〔', '［', '“', '‘', '｛' => true,
        else => false,
    };
}

fn isCloser(cp: u21) bool {
    return switch (cp) {
        '」', '』', '）', ')', '】', '〉', '》', '〕', '］', '”', '’', '｝' => true,
        else => false,
    };
}

fn isSpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x3000, 0xA0 => true,
        else => false,
    };
}

/// Every sentence of `blocks`, in order. Owned by `alloc`.
pub fn split(alloc: std.mem.Allocator, blocks: []const []const u8) ![]Sentence {
    return splitIn(alloc, .ja, blocks);
}

/// `split` for `language`. See the module doc comment for each one's rules.
pub fn splitIn(alloc: std.mem.Allocator, language: lang.Language, blocks: []const []const u8) ![]Sentence {
    var out: std.ArrayList(Sentence) = .empty;
    errdefer out.deinit(alloc);
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(alloc);

    for (blocks, 0..) |para, b| {
        cps.clearRetainingCapacity();
        var view = std.unicode.Utf8View.init(para) catch std.unicode.Utf8View.initUnchecked(para);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try cps.append(alloc, cp);
        if (language.spaced()) {
            try splitSpacedBlock(alloc, &out, language, @intCast(b), cps.items);
        } else {
            try splitBlock(alloc, &out, @intCast(b), cps.items);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn splitBlock(alloc: std.mem.Allocator, out: *std.ArrayList(Sentence), block: u32, cps: []const u21) !void {
    var start: usize = 0;
    var depth: u32 = 0;
    var i: usize = 0;
    while (i < cps.len) {
        const cp = cps[i];
        if (isOpener(cp)) {
            depth += 1;
            i += 1;
            continue;
        }
        if (isCloser(cp)) {
            depth -|= 1;
            i += 1;
            if (depth == 0 and closesSentence(cps, i)) {
                try emit(alloc, out, block, cps, start, i);
                start = i;
            }
            continue;
        }
        if (isTerminator(cp) and (depth == 0 or i - start >= long_quote)) {
            var end = i + 1;
            while (end < cps.len and isTerminator(cps[end])) end += 1;
            // Closers that follow end the quotes they close.
            while (end < cps.len and isCloser(cps[end])) : (end += 1) depth -|= 1;
            try emit(alloc, out, block, cps, start, end);
            start = end;
            i = end;
            continue;
        }
        i += 1;
    }
    try emit(alloc, out, block, cps, start, cps.len);
}

fn isSpacedTerminator(cp: u21) bool {
    return switch (cp) {
        '.', '!', '?', 0x2026, 0x203C, 0x2047, 0x2048, 0x2049 => true,
        else => false,
    };
}

/// What may follow a terminator inside its sentence: closing quotes and
/// brackets, and the spaces French puts before them.
fn isSpacedCloser(cp: u21) bool {
    return switch (cp) {
        ')', ']', '}', '"', '\'', 0xBB, 0xAB, 0x201C, 0x201D, 0x2018, 0x2019, 0x203A, 0x2039 => true,
        else => false,
    };
}

/// What may come between a sentence's end and the next one's first
/// letter: spaces, opening quotes and brackets, dashes, ¿ and ¡.
fn isSpacedLeadIn(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0xA0, 0x202F, 0x2009 => true,
        '(', '[', '"', '\'', 0xAB, 0xBB, 0x201E, 0x201A, 0x201C, 0x2018, 0x2039, 0x203A => true,
        '-', 0x2013, 0x2014, 0x2015 => true,
        0xBF, 0xA1 => true,
        else => false,
    };
}

/// Abbreviations whose full stop doesn't end a sentence, lower case and
/// without the stop. Single upper-case letters (initials) are caught
/// separately. Words that end sentences as often as they abbreviate
/// ("etc.", "usw.") aren't here: a capital after them still splits.
fn abbreviations(language: lang.Language) []const []const u8 {
    return switch (language) {
        .de => &.{ "dr", "prof", "hr", "fr", "frl", "st", "nr", "bzw", "vgl", "ca", "evtl", "ggf", "inkl", "z", "jh", "jhd", "str", "abs", "bd", "hg", "hrsg", "s", "u", "o", "d", "v" },
        .fr => &.{ "m", "mm", "mme", "mmes", "mlle", "mlles", "me", "mgr", "pr", "dr", "cf", "env", "p", "vol", "chap", "st", "ste" },
        .es => &.{ "sr", "sra", "sres", "sras", "srta", "srtas", "ud", "uds", "vd", "vds", "dña", "dr", "dra", "lic", "ing", "pág", "núm", "aprox", "av", "avda", "cía", "sto", "sta" },
        .ja => &.{},
    };
}

fn splitSpacedBlock(alloc: std.mem.Allocator, out: *std.ArrayList(Sentence), language: lang.Language, block: u32, cps: []const u21) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < cps.len) {
        if (!isSpacedTerminator(cps[i])) {
            i += 1;
            continue;
        }
        const stop = i;
        var end = i + 1;
        while (end < cps.len and isSpacedTerminator(cps[end])) end += 1;
        while (end < cps.len and (isSpacedCloser(cps[end]) or (cps[end] == 0x202F or cps[end] == 0xA0) and end + 1 < cps.len and isSpacedCloser(cps[end + 1]))) end += 1;
        i = end;
        if (cps[stop] == '.' and end == stop + 1 and !endsSentenceAfterStop(language, cps, start, stop)) continue;
        if (!startsSentence(cps, end)) continue;
        try emit(alloc, out, block, cps, start, end);
        start = end;
    }
    try emit(alloc, out, block, cps, start, cps.len);
}

/// Whether what follows `from` starts a new sentence: the end of the
/// paragraph, or an upper-case letter or digit behind any lead-in.
fn startsSentence(cps: []const u21, from: usize) bool {
    var j = from;
    while (j < cps.len and isSpacedLeadIn(cps[j])) j += 1;
    if (j >= cps.len) return true;
    if (j == from) return false; // "3.5", "etc.)." : nothing between
    const cp = cps[j];
    if (cp >= '0' and cp <= '9') return true;
    return lang.isLatinLetter(cp) and lang.foldCase(cp) != cp;
}

/// Whether the full stop at `stop` can end a sentence, judging by the
/// word before it: not after an abbreviation, an initial, or (German) a
/// number.
fn endsSentenceAfterStop(language: lang.Language, cps: []const u21, start: usize, stop: usize) bool {
    var w = stop;
    while (w > start and (lang.isLatinLetter(cps[w - 1]) or (cps[w - 1] >= '0' and cps[w - 1] <= '9'))) w -= 1;
    const word = cps[w..stop];
    if (word.len == 0) return true;
    if (word.len == 1 and lang.isLatinLetter(word[0]) and lang.foldCase(word[0]) != word[0]) return false; // "J. R."
    var digits = true;
    for (word) |cp| digits = digits and cp >= '0' and cp <= '9';
    if (digits) return language != .de;
    if (word.len > 8) return true;
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (word) |cp| {
        const len = std.unicode.utf8Encode(lang.foldCase(cp), buf[n..]) catch return true;
        n += len;
    }
    for (abbreviations(language)) |a| if (std.mem.eql(u8, a, buf[0..n])) return false;
    return true;
}

/// After a closer at `i` brought the depth to zero: does the sentence end
/// there? Only when nothing attaches to it.
fn closesSentence(cps: []const u21, i: usize) bool {
    if (i >= cps.len) return true;
    return isSpace(cps[i]) or isOpener(cps[i]);
}

/// Appends `cps[start..end]` trimmed of whitespace, unless nothing is left.
fn emit(alloc: std.mem.Allocator, out: *std.ArrayList(Sentence), block: u32, cps: []const u21, start: usize, end: usize) !void {
    var s = start;
    var e = end;
    while (s < e and isSpace(cps[s])) s += 1;
    while (e > s and isSpace(cps[e - 1])) e -= 1;
    if (s == e) return;
    try out.append(alloc, .{ .block = block, .start = @intCast(s), .end = @intCast(e) });
}

/// The sentence holding codepoint `offset` of paragraph `block`, or the
/// nearest one after it in that paragraph (a tap on the whitespace
/// between two), or null when the paragraph has none from there on.
pub fn at(sentences: []const Sentence, block: u32, offset: u32) ?usize {
    for (sentences, 0..) |s, i| {
        if (s.block < block) continue;
        if (s.block > block) return null;
        if (offset < s.end) return i;
    }
    return null;
}

/// The text of `s`, sliced from its paragraph.
pub fn text(blocks: []const []const u8, s: Sentence) []const u8 {
    const para = blocks[s.block];
    return para[byteOffset(para, s.start)..byteOffset(para, s.end)];
}

/// The byte offset of codepoint `cp` in `s`, clamped to its length.
pub fn byteOffset(s: []const u8, cp: u32) usize {
    var i: usize = 0;
    var n: u32 = 0;
    while (i < s.len and n < cp) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return @min(i, s.len);
}
