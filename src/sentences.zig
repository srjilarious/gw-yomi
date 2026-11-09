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

const std = @import("std");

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
    var out: std.ArrayList(Sentence) = .empty;
    errdefer out.deinit(alloc);
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(alloc);

    for (blocks, 0..) |para, b| {
        cps.clearRetainingCapacity();
        var view = std.unicode.Utf8View.init(para) catch std.unicode.Utf8View.initUnchecked(para);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try cps.append(alloc, cp);
        try splitBlock(alloc, &out, @intCast(b), cps.items);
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
