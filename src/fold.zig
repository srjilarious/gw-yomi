// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The folded spelling `dict.search` matches on: what a word looks like
//! with the differences a reader typing it can't be bothered with, or
//! can't type, taken out. Every headword and reading is stored folded in
//! the index's `search` table, and a query is folded the same way.
//!
//! - **Case:** lower case throughout ("Haus" is "haus").
//! - **German letters:** ä ö ü become ae oe ue and ß becomes ss, the way
//!   German is written without them, so "klaeffen" is kläffen exactly.
//! - **Accents:** stripped from the other Latin letters (é è ê ë are e,
//!   ñ is n, ç is c), and æ œ become ae oe.
//! - **Kana:** katakana become hiragana, so ネコ and ねこ are one
//!   spelling.
//! - **Invisible marks:** soft hyphens and zero-width characters dropped.

const std = @import("std");
const lang = @import("lang.zig");

/// `text` folded. Owned by `alloc`.
pub fn fold(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendFolded(alloc, &out, text);
    return out.toOwnedSlice(alloc);
}

/// `text` folded, appended to `out`.
pub fn appendFolded(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const d = lang.decodeAt(text, i);
        i += d.len;
        if (lang.isIgnorable(d.cp)) continue;
        const cp = lang.foldCase(d.cp);
        if (expansion(cp)) |s| {
            try out.appendSlice(alloc, s);
            continue;
        }
        try appendCodepoint(alloc, out, single(cp));
    }
}

/// The letters a lower-case letter folds to when it becomes two.
fn expansion(cp: u21) ?[]const u8 {
    return switch (cp) {
        0xE4 => "ae", // ä
        0xF6 => "oe", // ö
        0xFC => "ue", // ü
        0xDF => "ss", // ß
        0xE6 => "ae", // æ
        0x153 => "oe", // œ
        else => null,
    };
}

/// What a lower-case codepoint folds to when it stays one.
fn single(cp: u21) u21 {
    return switch (cp) {
        0xE0...0xE3, 0xE5, 0x101, 0x103, 0x105 => 'a',
        0xE7, 0x107, 0x109, 0x10B, 0x10D => 'c',
        0x10F, 0x111 => 'd',
        0xE8...0xEB, 0x113, 0x115, 0x117, 0x119, 0x11B => 'e',
        0x11D, 0x11F, 0x121, 0x123 => 'g',
        0xEC...0xEF, 0x129, 0x12B, 0x12D, 0x12F, 0x131 => 'i',
        0x142 => 'l',
        0xF1, 0x144, 0x146, 0x148 => 'n',
        0xF2...0xF5, 0xF8, 0x14D, 0x14F, 0x151 => 'o',
        0x155, 0x157, 0x159 => 'r',
        0x15B, 0x15D, 0x15F, 0x161 => 's',
        0x163, 0x165 => 't',
        0xF9...0xFB, 0x169, 0x16B, 0x16D, 0x16F, 0x171, 0x173 => 'u',
        0xFD, 0xFF => 'y',
        0x17A, 0x17C, 0x17E => 'z',
        // Katakana ァ..ヶ to hiragana ぁ..ゖ.
        0x30A1...0x30F6 => cp - 0x60,
        else => cp,
    };
}

fn appendCodepoint(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch {
        try out.appendSlice(alloc, "\u{FFFD}");
        return;
    };
    try out.appendSlice(alloc, buf[0..n]);
}
