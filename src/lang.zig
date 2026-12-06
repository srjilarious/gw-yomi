// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The languages gw-yomi reads, and the few facts about each that the
//! rest of the core branches on: what a word is made of, whether words
//! are separated by spaces, which level system a learner is placed in,
//! and how to guess a text's language from the text itself.
//!
//! **Japanese is the default everywhere.** Every API that grew a
//! language parameter keeps Japanese as what it does without one, so
//! gw-read and older callers behave exactly as before.
//!
//! **Detection is for choosing among these four, not for identifying
//! any language.** Kana or kanji means Japanese. Otherwise the text's
//! most common short words are counted against a small stopword list per
//! language, plus a few letters only one of them uses (ß, ñ, ç); the
//! winner needs a clear lead. That is plenty to tell German, French and
//! Spanish prose apart, and it answers null (not a guess) for English,
//! which none of the lists match.

const std = @import("std");

pub const Language = enum {
    ja,
    de,
    fr,
    es,

    pub const all = [_]Language{ .ja, .de, .fr, .es };

    /// The language's English name, as the AI prompts call it.
    pub fn name(self: Language) []const u8 {
        return switch (self) {
            .ja => "Japanese",
            .de => "German",
            .fr => "French",
            .es => "Spanish",
        };
    }

    /// The ISO 639-1 code: "ja", "de", "fr", "es".
    pub fn code(self: Language) []const u8 {
        return @tagName(self);
    }

    /// A language tag as an EPUB's `dc:language`, a Yomitan
    /// `index.json` or a setting gives it: ISO 639-1 ("de"), 639-2/3
    /// ("ger", "deu", "fre", "fra", "spa", "jpn") or a BCP 47 tag with a
    /// region or script ("de-AT", "es_419", "ja-Jpan"), any case. Null
    /// for anything else, English included.
    pub fn parse(text: []const u8) ?Language {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const end = std.mem.indexOfAny(u8, trimmed, "-_") orelse trimmed.len;
        const primary = trimmed[0..end];
        if (primary.len < 2 or primary.len > 3) return null;
        var buf: [3]u8 = undefined;
        const lower = std.ascii.lowerString(&buf, primary);
        const codes = [_]struct { []const u8, Language }{
            .{ "ja", .ja }, .{ "jpn", .ja },
            .{ "de", .de }, .{ "deu", .de }, .{ "ger", .de },
            .{ "fr", .fr }, .{ "fra", .fr }, .{ "fre", .fr },
            .{ "es", .es }, .{ "spa", .es },
        };
        for (codes) |c| if (std.mem.eql(u8, lower, c[0])) return c[1];
        return null;
    }

    /// Whether words are separated by spaces, so a lookup starts at the
    /// beginning of the tapped word and scans whole words rather than
    /// codepoints.
    pub fn spaced(self: Language) bool {
        return self != .ja;
    }

    /// Whether `cp` can be part of a word. For Japanese, kana, kanji and
    /// the long-vowel mark (`learn.isJapaneseWordChar`); for the others,
    /// Latin letters with their accents, and the invisible marks
    /// (`isIgnorable`) that ebooks put inside words.
    pub fn isWordChar(self: Language, cp: u21) bool {
        return switch (self) {
            .ja => isJapaneseWordChar(cp),
            .de, .fr, .es => isLatinLetter(cp) or isIgnorable(cp),
        };
    }
};

/// Kana, kanji and the long-vowel mark: the characters a Japanese word
/// can start with. Everything else (punctuation, brackets, Latin, digits)
/// is skipped by `learn.scan` without a lookup.
pub fn isJapaneseWordChar(cp: u21) bool {
    return (cp >= 0x3041 and cp <= 0x309F) // hiragana
    or (cp >= 0x30A0 and cp <= 0x30FF and cp != 0x30FB) // katakana, not ・
    or (cp >= 0x3400 and cp <= 0x4DBF) // CJK extension A
    or (cp >= 0x4E00 and cp <= 0x9FFF) // CJK unified
    or (cp >= 0xF900 and cp <= 0xFAFF) // compatibility ideographs
    or (cp >= 0xFF66 and cp <= 0xFF9F) // half-width katakana
    or cp == 0x3005; // 々
}

/// A letter of the Latin alphabet, with or without accents: ASCII,
/// Latin-1, Latin Extended-A and -B, the combining accents a decomposed
/// é is written with, and ẞ.
pub fn isLatinLetter(cp: u21) bool {
    return switch (cp) {
        'a'...'z', 'A'...'Z' => true,
        0xAA, 0xB5, 0xBA => true,
        0xC0...0xD6, 0xD8...0xF6, 0xF8...0x24F => true,
        0x300...0x36F => true,
        0x1E00...0x1EFF => true,
        else => false,
    };
}

/// Characters an ebook puts inside a word that aren't part of it: the
/// soft hyphen (U+00AD, all over German EPUBs for line breaking), zero
/// width spaces and joiners, and the word joiner. A lookup strips them.
pub fn isIgnorable(cp: u21) bool {
    return switch (cp) {
        0xAD, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF => true,
        else => false,
    };
}

/// An apostrophe as French and German text writes it: ASCII ' or the
/// typographic ’ (and the modifier letter ʼ some books use).
pub fn isApostrophe(cp: u21) bool {
    return cp == '\'' or cp == 0x2019 or cp == 0x02BC;
}

/// The byte offset where the word holding byte `at` of `text` starts,
/// for a language with spaces; `at` itself for Japanese, whose lookups
/// start wherever the tap was. A tap on a space or punctuation stays
/// put. An apostrophe ends the word before it, so a tap on "homme" in
/// "l'homme" looks up "homme", and a tap on the "l" looks up "l'homme".
pub fn wordStart(language: Language, text: []const u8, at: usize) usize {
    if (!language.spaced()) return at;
    const pos = @min(at, text.len);
    if (pos >= text.len) return pos;
    const here = decodeAt(text, pos);
    if (!language.isWordChar(here.cp)) return pos;
    var start = pos;
    while (start > 0) {
        const prev = previousStart(text, start);
        const cp = decodeAt(text, prev).cp;
        if (!language.isWordChar(cp)) break;
        start = prev;
    }
    return start;
}

/// The codepoint at byte `i` and its length. An invalid byte counts as
/// one byte of U+FFFD.
pub const Decoded = struct { cp: u21, len: usize };

pub fn decodeAt(text: []const u8, i: usize) Decoded {
    const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + n > text.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(text[i .. i + n]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// The byte offset of the codepoint before byte `i` (which must be > 0).
pub fn previousStart(text: []const u8, i: usize) usize {
    var j = i - 1;
    while (j > 0 and (text[j] & 0xC0) == 0x80) j -= 1;
    return j;
}

// ─── detection ───────────────────────────────────────────────────────

/// How much of a text `detect` reads. A chapter's first few paragraphs
/// decide it as well as the whole book would.
pub const detect_sample_bytes: usize = 16 * 1024;

/// Short, very common words that belong to one of the three languages
/// and not the other two. Words they share ("la", "de", "que", "en",
/// "se", "un", "es") are left out, since they say nothing about which
/// one a text is in.
const stopwords = struct {
    const de = [_][]const u8{
        "der", "die", "und",   "das",  "ist",  "nicht", "ich", "sie",  "zu",  "den",  "mit", "sich",
        "auf", "dem", "ein",   "eine", "auch", "als",   "wie", "war",  "aber", "noch", "nach", "bei",
        "wir", "ihr", "er",    "hat",  "wird", "wenn",  "nur", "oder", "so",  "vor",  "ihm", "mir",
    };
    const fr = [_][]const u8{
        "le",   "les", "et",   "est", "des",  "une",   "qui",  "pas", "dans", "il",  "elle", "pour",
        "sur",  "du",  "au",   "ne",  "ce",   "avec",  "mais", "je",  "vous", "nous", "ils", "était",
        "cette", "son", "sont", "plus", "aux", "leur", "comme", "tout", "bien", "fait", "être", "ai",
    };
    const es = [_][]const u8{
        "el",  "los", "las", "y",    "del", "una",  "por",  "con", "para", "al",   "lo",   "pero",
        "su",  "como", "más", "muy", "ya",  "le",   "fue",  "era", "sus",  "este", "esta", "todo",
        "yo",  "él",  "ella", "pues", "eso", "bien", "hay", "sin", "sobre", "también", "cuando", "nos",
    };
};

/// The language `text` is written in, among `Language`'s four, or null
/// when it doesn't clearly look like any of them (English, too little
/// text, a mix). Reads at most `detect_sample_bytes`.
pub fn detect(text: []const u8) ?Language {
    const sample = text[0..@min(text.len, detect_sample_bytes)];
    var scores = std.EnumArray(Language, u32).initFill(0);
    var japanese: u32 = 0;
    var latin: u32 = 0;

    var word_buf: [16]u8 = undefined;
    var word_len: usize = 0;
    var word_ok = true;
    var i: usize = 0;
    while (i <= sample.len) {
        const at_end = i == sample.len;
        const d: Decoded = if (at_end) .{ .cp = ' ', .len = 1 } else decodeAt(sample, i);
        i += d.len;
        const cp = d.cp;
        if (isJapaneseWordChar(cp) and !(cp >= 0x4E00 and cp <= 0x9FFF)) japanese += 1;
        switch (cp) {
            0xDF, 0xE4, 0xF6, 0xFC, 0xC4, 0xD6, 0xDC => scores.getPtr(.de).* += 1,
            0xF1, 0xD1, 0xBF, 0xA1 => scores.getPtr(.es).* += 2,
            0xE7, 0xC7, 0x153, 0xE8, 0xEA, 0xE0, 0xEE, 0xF4, 0xFB => scores.getPtr(.fr).* += 1,
            else => {},
        }
        if (isLatinLetter(cp)) {
            latin += 1;
            const lower = foldCase(cp);
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(lower, &enc) catch 0;
            if (word_len + n <= word_buf.len) {
                @memcpy(word_buf[word_len..][0..n], enc[0..n]);
                word_len += n;
            } else word_ok = false;
            continue;
        }
        if (isIgnorable(cp)) continue;
        if (word_len > 0 and word_ok) scoreWord(&scores, word_buf[0..word_len]);
        word_len = 0;
        word_ok = true;
        if (at_end) break;
    }

    // Kana is unmistakable; kanji alone could be Chinese, which isn't
    // one of the four, but a reader of these books means Japanese.
    if (japanese >= 8 and japanese * 4 >= latin) return .ja;

    var best: ?Language = null;
    var best_score: u32 = 0;
    var second: u32 = 0;
    for ([_]Language{ .de, .fr, .es }) |l| {
        const s = scores.get(l);
        if (s > best_score) {
            second = best_score;
            best_score = s;
            best = l;
        } else if (s > second) second = s;
    }
    if (best_score < 6) return null;
    // A clear lead: at least half again the runner-up.
    if (best_score * 2 < second * 3) return null;
    return best;
}

fn scoreWord(scores: *std.EnumArray(Language, u32), word: []const u8) void {
    inline for (.{ .{ .de, stopwords.de }, .{ .fr, stopwords.fr }, .{ .es, stopwords.es } }) |entry| {
        for (entry[1]) |w| {
            if (std.mem.eql(u8, w, word)) {
                scores.getPtr(entry[0]).* += 1;
                break;
            }
        }
    }
}

// ─── case ────────────────────────────────────────────────────────────

/// `cp` in lower case, for the Latin letters `isLatinLetter` accepts
/// (ASCII, Latin-1, Latin Extended-A, ẞ); anything else unchanged.
pub fn foldCase(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 32,
        0x100...0x137, 0x14A...0x177 => if (cp % 2 == 0) cp + 1 else cp,
        0x139...0x148, 0x179...0x17E => if (cp % 2 == 1) cp + 1 else cp,
        0x178 => 0xFF,
        0x1E9E => 0xDF,
        else => cp,
    };
}

/// `cp` in upper case, the inverse of `foldCase`. ß stays ß: German
/// capitalizes it as SS, which isn't one codepoint.
pub fn upperCase(cp: u21) u21 {
    return switch (cp) {
        'a'...'z' => cp - 32,
        0xE0...0xF6, 0xF8...0xFE => cp - 32,
        0xFF => 0x178,
        0x100...0x137, 0x14A...0x177 => if (cp % 2 == 1) cp - 1 else cp,
        0x139...0x148, 0x179...0x17E => if (cp % 2 == 0) cp - 1 else cp,
        else => cp,
    };
}
