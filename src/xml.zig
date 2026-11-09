// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Just enough XML to read an EPUB: `container.xml`, the OPF package,
//! the nav document or NCX, and the text of a chapter's XHTML.
//!
//! **A tokenizer, not a parser.** It hands back open tags, close tags
//! and text runs in document order and never builds a tree or checks that
//! tags balance. Every EPUB file this is used on is read front to back
//! looking for a few elements, so a stream is all that's needed, and a
//! book whose markup is slightly broken still yields what can be found
//! in it.
//!
//! Comments, processing instructions and `<!DOCTYPE>` are skipped; a
//! CDATA section comes back as text. Names keep their prefix as written
//! (`dc:title`, `epub:type`); `localName` drops it for matching, since
//! books disagree on whether the OPF namespace is prefixed.
//!
//! Text and attribute values come back raw; `decode` resolves entities.

const std = @import("std");

pub const Tag = struct {
    name: []const u8,
    /// Everything between the name and the closing `>` / `/>`.
    attrs: []const u8,
    self_closing: bool,

    /// The raw value of attribute `name` (matched on its local name, so
    /// `attr("type")` finds `epub:type`), or null. Pass it to `decode`
    /// when it may contain entities.
    pub fn attr(self: Tag, name: []const u8) ?[]const u8 {
        var rest = self.attrs;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            if (rest.len == 0) return null;
            const name_end = std.mem.indexOfAny(u8, rest, "= \t\r\n") orelse return null;
            const key = rest[0..name_end];
            rest = std.mem.trimStart(u8, rest[name_end..], " \t\r\n");
            if (rest.len == 0 or rest[0] != '=') continue; // a bare attribute
            rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
            if (rest.len == 0) return null;
            const quote = rest[0];
            const value = if (quote == '"' or quote == '\'') blk: {
                const close = std.mem.indexOfScalarPos(u8, rest, 1, quote) orelse return null;
                const v = rest[1..close];
                rest = rest[close + 1 ..];
                break :blk v;
            } else blk: {
                const end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
                const v = rest[0..end];
                rest = rest[end..];
                break :blk v;
            };
            if (std.mem.eql(u8, localName(key), name)) return value;
        }
    }

    /// Whether this tag's local name is `name`, ignoring ASCII case
    /// (XHTML is lower case, but NCX and some OPFs aren't consistent).
    pub fn is(self: Tag, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(localName(self.name), name);
    }
};

pub const Token = union(enum) {
    open: Tag,
    /// The name of a `</name>`, prefix included.
    close: []const u8,
    /// A raw text run, entities unresolved.
    text: []const u8,
};

/// `dc:title` -> `title`.
pub fn localName(name: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

pub const Tokenizer = struct {
    src: []const u8,
    pos: usize = 0,

    pub fn init(src: []const u8) Tokenizer {
        // A UTF-8 byte order mark would otherwise come back as text.
        const start: usize = if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) 3 else 0;
        return .{ .src = src, .pos = start };
    }

    pub fn next(self: *Tokenizer) ?Token {
        while (self.pos < self.src.len) {
            const s = self.src;
            if (s[self.pos] != '<') {
                const end = std.mem.indexOfScalarPos(u8, s, self.pos, '<') orelse s.len;
                const text = s[self.pos..end];
                self.pos = end;
                return .{ .text = text };
            }
            const rest = s[self.pos..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                self.skipPast("-->");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                const body = self.pos + "<![CDATA[".len;
                const end = std.mem.indexOfPos(u8, s, body, "]]>") orelse s.len;
                self.pos = @min(end + 3, s.len);
                return .{ .text = s[body..end] };
            }
            if (std.mem.startsWith(u8, rest, "<?")) {
                self.skipPast("?>");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!")) {
                self.skipPast(">");
                continue;
            }
            const close = tagEnd(s, self.pos + 1) orelse {
                // An unterminated tag: the rest of the file is junk.
                self.pos = s.len;
                return null;
            };
            const inner = s[self.pos + 1 .. close];
            self.pos = close + 1;
            if (inner.len > 0 and inner[0] == '/') {
                return .{ .close = std.mem.trim(u8, inner[1..], " \t\r\n") };
            }
            const self_closing = inner.len > 0 and inner[inner.len - 1] == '/';
            const body = if (self_closing) inner[0 .. inner.len - 1] else inner;
            const name_end = std.mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
            if (name_end == 0) continue;
            return .{ .open = .{
                .name = body[0..name_end],
                .attrs = body[name_end..],
                .self_closing = self_closing,
            } };
        }
        return null;
    }

    fn skipPast(self: *Tokenizer, marker: []const u8) void {
        const end = std.mem.indexOfPos(u8, self.src, self.pos, marker) orelse {
            self.pos = self.src.len;
            return;
        };
        self.pos = end + marker.len;
    }
};

/// The `>` that ends the tag starting at `from`, skipping any inside a
/// quoted attribute value.
fn tagEnd(s: []const u8, from: usize) ?usize {
    var quote: ?u8 = null;
    var i = from;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote) |q| {
            if (ch == q) quote = null;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '>') {
            return i;
        }
    }
    return null;
}

/// `raw` with its entities resolved: the five XML ones, numeric
/// references, and the handful of HTML names that turn up in EPUBs
/// whose authors forgot XHTML doesn't define them. An unknown or
/// malformed entity is kept as written. Owned.
pub fn decode(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '&') {
            const end = std.mem.indexOfScalarPos(u8, raw, i, '&') orelse raw.len;
            try out.appendSlice(alloc, raw[i..end]);
            i = end;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, raw, i, ';');
        if (semi) |end| if (end - i <= 12) {
            if (entity(raw[i + 1 .. end])) |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch {
                    try out.append(alloc, '&');
                    i += 1;
                    continue;
                };
                try out.appendSlice(alloc, buf[0..n]);
                i = end + 1;
                continue;
            }
        };
        try out.append(alloc, '&');
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn entity(name: []const u8) ?u21 {
    if (name.len > 1 and name[0] == '#') {
        const value = if (name[1] == 'x' or name[1] == 'X')
            std.fmt.parseInt(u21, name[2..], 16)
        else
            std.fmt.parseInt(u21, name[1..], 10);
        return value catch null;
    }
    const names = [_]struct { []const u8, u21 }{
        .{ "amp", '&' },       .{ "lt", '<' },         .{ "gt", '>' },
        .{ "quot", '"' },      .{ "apos", '\'' },      .{ "nbsp", 0xA0 },
        .{ "ensp", 0x2002 },   .{ "emsp", 0x2003 },    .{ "thinsp", 0x2009 },
        .{ "hellip", 0x2026 }, .{ "mdash", 0x2014 },   .{ "ndash", 0x2013 },
        .{ "lsquo", 0x2018 },  .{ "rsquo", 0x2019 },   .{ "ldquo", 0x201C },
        .{ "rdquo", 0x201D },  .{ "middot", 0x00B7 },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
    return null;
}
