// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Reading an EPUB: what's in the package, in what order, and the bytes
//! of any file in it.
//!
//! **Structure only, no rendering.** An EPUB is a zip of XHTML, CSS and
//! images plus an OPF package that lists them (the manifest) and gives
//! the reading order (the spine). This module reads `container.xml` to
//! find the package, parses it and the table of contents, and serves any
//! file by its path inside the zip. Drawing the chapters is the app's
//! job: wns-reader hands the XHTML to a WebView, which already does the
//! vertical writing and ruby a Japanese novel needs.
//!
//! **Paths are zip paths.** Every path this module hands out (spine,
//! TOC, cover, manifest) is resolved against the file that named it and
//! normalized (`OEBPS/Text/../Images/a.png` -> `OEBPS/Images/a.png`),
//! with percent-escapes decoded and any `#fragment` split off, so it can
//! go straight back to `read`.
//!
//! **The parsing is pure.** `parseContainer`, `parsePackage`, `parseNav`,
//! `parseNcx` and `textBlocks` take bytes and return values, so they're
//! tested without a zip; `Epub` is the thin part that holds the file.
//!
//! `textBlocks` gives a chapter's plain text, one string per paragraph,
//! with ruby readings dropped. It's what a reader with no HTML engine
//! (gw-read) would show and scan; `sentences.split` turns its blocks into
//! the units the AI and study flows work on.

const std = @import("std");
const xml = @import("xml.zig");

/// The spine's `page-progression-direction`. Japanese novels set `rtl`.
pub const Direction = enum { default, ltr, rtl };

pub const ManifestItem = struct {
    id: []const u8,
    path: []const u8,
    media_type: []const u8,
    properties: []const u8 = "",
};

pub const SpineItem = struct {
    path: []const u8,
    /// `linear="no"`: outside the main reading order (a pop-up note, a
    /// cover page some books mark so). Still listed, so a link into it
    /// resolves; a reader may skip it when paging.
    linear: bool = true,
};

pub const TocEntry = struct {
    title: []const u8,
    path: []const u8,
    /// What came after `#` in the link, or empty.
    fragment: []const u8 = "",
    /// Nesting level, 0 for the top.
    depth: u8 = 0,
};

pub const Package = struct {
    title: []const u8 = "",
    author: []const u8 = "",
    language: []const u8 = "",
    direction: Direction = .default,
    manifest: []const ManifestItem = &.{},
    spine: []const SpineItem = &.{},
    /// The cover image's path, if the package names one.
    cover: ?[]const u8 = null,
    /// The EPUB 3 navigation document, if any.
    nav: ?[]const u8 = null,
    /// The EPUB 2 NCX, if any.
    ncx: ?[]const u8 = null,

    pub fn item(self: Package, path: []const u8) ?ManifestItem {
        for (self.manifest) |m| if (std.mem.eql(u8, m.path, path)) return m;
        return null;
    }

    pub fn spineIndex(self: Package, path: []const u8) ?usize {
        for (self.spine, 0..) |s, i| if (std.mem.eql(u8, s.path, path)) return i;
        return null;
    }
};

pub const container_path = "META-INF/container.xml";

/// The package path `container.xml` names (the first `rootfile`), or null.
/// Borrows from `src`; may hold entities, so pass it through `xml.decode`.
pub fn parseContainer(src: []const u8) ?[]const u8 {
    var t = xml.Tokenizer.init(src);
    while (t.next()) |tok| switch (tok) {
        .open => |tag| if (tag.is("rootfile")) {
            if (tag.attr("full-path")) |p| return p;
        },
        else => {},
    };
    return null;
}

/// The OPF at `opf_path` (needed to resolve its relative hrefs).
/// Everything is allocated in `arena`.
pub fn parsePackage(arena: std.mem.Allocator, opf_path: []const u8, src: []const u8) !Package {
    var pkg: Package = .{};
    var manifest: std.ArrayList(ManifestItem) = .empty;
    var spine_ids: std.ArrayList(struct { []const u8, bool }) = .empty;
    var cover_id: ?[]const u8 = null;
    var ncx_id: ?[]const u8 = null;

    // The Dublin Core field whose text is being collected, if any.
    const Field = enum { title, author, language };
    var field: ?Field = null;
    var text: std.ArrayList(u8) = .empty;

    var t = xml.Tokenizer.init(src);
    while (t.next()) |tok| switch (tok) {
        .open => |tag| {
            if (tag.is("title") and pkg.title.len == 0) {
                field = .title;
            } else if (tag.is("creator") and pkg.author.len == 0) {
                field = .author;
            } else if (tag.is("language") and pkg.language.len == 0) {
                field = .language;
            } else if (tag.is("meta")) {
                const name = tag.attr("name") orelse "";
                if (std.mem.eql(u8, name, "cover")) {
                    if (tag.attr("content")) |c| cover_id = try xml.decode(arena, c);
                }
            } else if (tag.is("item")) {
                const id = try xml.decode(arena, tag.attr("id") orelse "");
                const href = try xml.decode(arena, tag.attr("href") orelse continue);
                try manifest.append(arena, .{
                    .id = id,
                    .path = try resolve(arena, opf_path, href),
                    .media_type = try xml.decode(arena, tag.attr("media-type") orelse ""),
                    .properties = try xml.decode(arena, tag.attr("properties") orelse ""),
                });
            } else if (tag.is("spine")) {
                if (tag.attr("toc")) |id| ncx_id = try xml.decode(arena, id);
                if (tag.attr("page-progression-direction")) |d| {
                    pkg.direction = std.meta.stringToEnum(Direction, d) orelse .default;
                }
            } else if (tag.is("itemref")) {
                const idref = try xml.decode(arena, tag.attr("idref") orelse continue);
                const linear = !std.mem.eql(u8, tag.attr("linear") orelse "yes", "no");
                try spine_ids.append(arena, .{ idref, linear });
            }
        },
        .text => |raw| if (field != null) try text.appendSlice(arena, raw),
        .close => |name| if (field) |f| {
            const local = xml.localName(name);
            const ends = switch (f) {
                .title => std.mem.eql(u8, local, "title"),
                .author => std.mem.eql(u8, local, "creator"),
                .language => std.mem.eql(u8, local, "language"),
            };
            if (ends) {
                const value = try collapse(arena, try xml.decode(arena, text.items));
                switch (f) {
                    .title => pkg.title = value,
                    .author => pkg.author = value,
                    .language => pkg.language = value,
                }
                field = null;
                text.clearRetainingCapacity();
            }
        },
    };

    pkg.manifest = manifest.items;
    var spine: std.ArrayList(SpineItem) = .empty;
    for (spine_ids.items) |ref| {
        const m = byId(manifest.items, ref[0]) orelse continue;
        try spine.append(arena, .{ .path = m.path, .linear = ref[1] });
    }
    pkg.spine = spine.items;

    for (manifest.items) |m| {
        if (hasProperty(m.properties, "nav") and pkg.nav == null) pkg.nav = m.path;
        if (hasProperty(m.properties, "cover-image") and pkg.cover == null) pkg.cover = m.path;
    }
    if (pkg.cover == null) if (cover_id) |id| if (byId(manifest.items, id)) |m| {
        pkg.cover = m.path;
    };
    if (ncx_id) |id| if (byId(manifest.items, id)) |m| {
        pkg.ncx = m.path;
    };
    if (pkg.ncx == null) for (manifest.items) |m| {
        if (std.mem.eql(u8, m.media_type, "application/x-dtbncx+xml")) {
            pkg.ncx = m.path;
            break;
        }
    };
    return pkg;
}

fn byId(items: []const ManifestItem, id: []const u8) ?ManifestItem {
    for (items) |m| if (std.mem.eql(u8, m.id, id)) return m;
    return null;
}

/// Whether the space-separated `list` has `word`.
fn hasProperty(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\r\n");
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// The EPUB 3 nav document's table of contents: the `<nav>` typed `toc`
/// (or the first `<nav>` when none is typed), one entry per link, nested
/// lists giving the depth.
pub fn parseNav(arena: std.mem.Allocator, nav_path: []const u8, src: []const u8) ![]TocEntry {
    // A nav typed `toc` wins; failing that, the first one.
    const typed = try navEntries(arena, nav_path, src, true);
    if (typed.len > 0) return typed;
    return navEntries(arena, nav_path, src, false);
}

fn navEntries(arena: std.mem.Allocator, nav_path: []const u8, src: []const u8, typed_only: bool) ![]TocEntry {
    var entries: std.ArrayList(TocEntry) = .empty;
    var in_nav = false;
    var lists: u8 = 0;
    var link: ?[]const u8 = null;
    var skip: u8 = 0; // inside <rt>/<rp>
    var text: std.ArrayList(u8) = .empty;

    var t = xml.Tokenizer.init(src);
    while (t.next()) |tok| switch (tok) {
        .open => |tag| {
            if (!in_nav) {
                if (tag.is("nav") and !tag.self_closing) {
                    const kind = tag.attr("type") orelse "";
                    in_nav = !typed_only or hasProperty(kind, "toc");
                }
                continue;
            }
            if ((tag.is("ol") or tag.is("ul")) and !tag.self_closing) lists +|= 1;
            if (tag.is("rt") or tag.is("rp")) {
                if (!tag.self_closing) skip += 1;
            }
            if (tag.is("a") and !tag.self_closing) {
                link = tag.attr("href") orelse "";
                text.clearRetainingCapacity();
            }
        },
        .text => |raw| if (link != null and skip == 0) try text.appendSlice(arena, raw),
        .close => |name| {
            if (!in_nav) continue;
            const local = xml.localName(name);
            if (std.mem.eql(u8, local, "nav")) {
                if (entries.items.len > 0) break;
                in_nav = false;
                lists = 0;
            } else if (std.mem.eql(u8, local, "ol") or std.mem.eql(u8, local, "ul")) {
                lists -|= 1;
            } else if (std.mem.eql(u8, local, "rt") or std.mem.eql(u8, local, "rp")) {
                skip -|= 1;
            } else if (std.mem.eql(u8, local, "a")) {
                if (link) |href| {
                    try addEntry(arena, &entries, nav_path, href, text.items, lists -| 1);
                    link = null;
                }
            }
        },
    };
    return entries.items;
}

/// The EPUB 2 NCX's `navMap`: one entry per `navPoint`, nested points
/// giving the depth.
pub fn parseNcx(arena: std.mem.Allocator, ncx_path: []const u8, src: []const u8) ![]TocEntry {
    var entries: std.ArrayList(TocEntry) = .empty;
    var points: u8 = 0;
    var in_label = false;
    var in_text = false;
    var title: std.ArrayList(u8) = .empty;

    var t = xml.Tokenizer.init(src);
    while (t.next()) |tok| switch (tok) {
        .open => |tag| {
            if (tag.is("navPoint") and !tag.self_closing) {
                points +|= 1;
                title.clearRetainingCapacity();
            } else if (tag.is("navLabel")) {
                in_label = !tag.self_closing;
            } else if (tag.is("text") and in_label) {
                in_text = !tag.self_closing;
            } else if (tag.is("content") and points > 0) {
                const src_attr = tag.attr("src") orelse continue;
                try addEntry(arena, &entries, ncx_path, src_attr, title.items, points - 1);
            }
        },
        .text => |raw| if (in_text) try title.appendSlice(arena, raw),
        .close => |name| {
            const local = xml.localName(name);
            if (std.ascii.eqlIgnoreCase(local, "navPoint")) points -|= 1;
            if (std.ascii.eqlIgnoreCase(local, "navLabel")) in_label = false;
            if (std.ascii.eqlIgnoreCase(local, "text")) in_text = false;
        },
    };
    return entries.items;
}

fn addEntry(arena: std.mem.Allocator, entries: *std.ArrayList(TocEntry), base: []const u8, raw_href: []const u8, raw_title: []const u8, depth: u8) !void {
    const href = try xml.decode(arena, raw_href);
    // Links out of the book (a publisher's site) aren't chapters.
    if (std.mem.indexOf(u8, href, "://") != null) return;
    const hash = std.mem.indexOfScalar(u8, href, '#');
    try entries.append(arena, .{
        .title = try collapse(arena, try xml.decode(arena, raw_title)),
        .path = try resolve(arena, base, href),
        .fragment = if (hash) |h| href[h + 1 ..] else "",
        .depth = depth,
    });
}

/// `href` as a zip path: resolved against the directory of `base` (the
/// file it appeared in), `.` and `..` folded away, percent-escapes
/// decoded, and any `?query` or `#fragment` dropped. Owned.
pub fn resolve(alloc: std.mem.Allocator, base: []const u8, href: []const u8) ![]u8 {
    const cut = std.mem.indexOfAny(u8, href, "#?") orelse href.len;
    const decoded = try percentDecode(alloc, href[0..cut]);
    defer alloc.free(decoded);

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    if (!std.mem.startsWith(u8, decoded, "/")) {
        const dir_end = std.mem.lastIndexOfScalar(u8, base, '/') orelse 0;
        var it = std.mem.tokenizeScalar(u8, base[0..dir_end], '/');
        while (it.next()) |p| try parts.append(alloc, p);
    }
    var it = std.mem.tokenizeScalar(u8, decoded, '/');
    while (it.next()) |p| {
        if (std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(alloc, p);
    }
    return std.mem.join(alloc, "/", parts.items);
}

fn percentDecode(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |byte| {
                try out.append(alloc, byte);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(alloc, s[i]);
    }
    return out.toOwnedSlice(alloc);
}

/// Runs of whitespace (ASCII and U+3000) as one ASCII space, trimmed.
/// Owned by `alloc`.
fn collapse(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var space = false;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + n, s.len);
        const ch = s[i..end];
        const is_space = (ch.len == 1 and std.ascii.isWhitespace(ch[0])) or std.mem.eql(u8, ch, "\u{3000}");
        if (is_space) {
            space = out.items.len > 0;
        } else {
            if (space) try out.append(alloc, ' ');
            space = false;
            try out.appendSlice(alloc, ch);
        }
        i = end;
    }
    return out.toOwnedSlice(alloc);
}

/// Elements that start and end a paragraph of text for `textBlocks`.
const block_tags = [_][]const u8{
    "p",      "div",        "h1",     "h2",      "h3",     "h4",  "h5",  "h6",
    "li",     "blockquote", "dt",     "dd",      "td",     "th",  "pre", "figcaption",
    "section", "article",   "header", "footer",  "aside",  "nav", "body", "tr",
};

fn isBlock(name: []const u8) bool {
    const local = xml.localName(name);
    for (block_tags) |b| if (std.ascii.eqlIgnoreCase(local, b)) return true;
    return false;
}

/// A chapter's text, one entry per paragraph (block element) with text
/// in it, in document order. Ruby readings (`<rt>`, `<rp>`), `<head>`,
/// scripts and styles are left out; `<br>` becomes a newline within its
/// paragraph; whitespace from the markup's indentation is collapsed the
/// way a browser would show it. Everything is allocated in `arena`.
pub fn textBlocks(arena: std.mem.Allocator, src: []const u8) ![]const []const u8 {
    var blocks: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var skip: u16 = 0;

    var t = xml.Tokenizer.init(src);
    while (t.next()) |tok| switch (tok) {
        .open => |tag| {
            if (isSkipped(tag.name)) {
                if (!tag.self_closing) skip += 1;
            } else if (tag.is("br")) {
                if (skip == 0) try current.append(arena, '\n');
            } else if (isBlock(tag.name)) {
                try flush(arena, &blocks, &current);
            }
        },
        .close => |name| {
            if (isSkipped(name)) {
                skip -|= 1;
            } else if (isBlock(name)) {
                try flush(arena, &blocks, &current);
            }
        },
        .text => |raw| if (skip == 0) {
            const decoded = try xml.decode(arena, raw);
            try current.appendSlice(arena, decoded);
        },
    };
    try flush(arena, &blocks, &current);
    return blocks.items;
}

fn isSkipped(name: []const u8) bool {
    const local = xml.localName(name);
    const skipped = [_][]const u8{ "rt", "rp", "head", "script", "style" };
    for (skipped) |s| if (std.ascii.eqlIgnoreCase(local, s)) return true;
    return false;
}

/// Ends the paragraph in `current`: its lines collapsed (keeping `<br>`
/// breaks) and kept if anything is left.
fn flush(arena: std.mem.Allocator, blocks: *std.ArrayList([]const u8), current: *std.ArrayList(u8)) !void {
    defer current.clearRetainingCapacity();
    var lines: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, current.items, '\n');
    var first = true;
    // Markup newlines and `<br>` newlines look alike by now, so a line
    // break survives only where a line had text on both sides of it in
    // the source; good enough for plain-text display.
    while (it.next()) |line| {
        const c = try collapse(arena, line);
        if (c.len == 0) continue;
        if (!first) try lines.append(arena, '\n');
        try lines.appendSlice(arena, c);
        first = false;
    }
    if (lines.items.len > 0) try blocks.append(arena, lines.items);
}

/// A file inside the book bigger than this is refused rather than
/// inflated: a 64 MiB chapter or picture is already absurd, and the limit
/// keeps a zip bomb from eating the device.
pub const max_entry_bytes: u64 = 64 * 1024 * 1024;

pub const OpenError = error{
    NotAnEpub,
    NoPackage,
    EmptySpine,
    EntryTooLarge,
} || std.mem.Allocator.Error || std.Io.File.OpenError;

/// An open book. Heap-allocated because the zip reader holds a pointer
/// into its own buffer (as `archive.Archive` does). Not thread-safe: the
/// zip reader is one seekable stream, so callers serialize `read`.
pub const Epub = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// Holds the package, the TOC and every entry name.
    arena: std.heap.ArenaAllocator,
    file: std.Io.File,
    reader: std.Io.File.Reader,
    read_buf: []u8,
    entries: std.StringHashMapUnmanaged(std.zip.Iterator.Entry) = .empty,
    package: Package,
    toc: []const TocEntry,

    const read_buf_len = 64 * 1024;

    pub fn open(alloc: std.mem.Allocator, io: std.Io, path: []const u8) OpenError!*Epub {
        const self = try alloc.create(Epub);
        errdefer alloc.destroy(self);
        const read_buf = try alloc.alloc(u8, read_buf_len);
        errdefer alloc.free(read_buf);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
        errdefer file.close(io);

        self.* = .{
            .alloc = alloc,
            .io = io,
            .arena = .init(alloc),
            .file = file,
            .reader = file.reader(io, read_buf),
            .read_buf = read_buf,
            .package = .{},
            .toc = &.{},
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        var it = std.zip.Iterator.init(&self.reader) catch return error.NotAnEpub;
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        while (it.next() catch return error.NotAnEpub) |entry| {
            const name = entry.getFilename(&self.reader, &name_buf, .{ .allow_backslashes = true }) catch continue;
            if (name.len == 0 or name[name.len - 1] == '/') continue;
            try self.entries.put(a, try a.dupe(u8, name), entry);
        }

        const container = self.read(alloc, container_path) catch return error.NotAnEpub;
        defer alloc.free(container);
        const raw_opf = parseContainer(container) orelse return error.NoPackage;
        const opf_path = try resolve(a, "", try xml.decode(a, raw_opf));
        const opf = self.read(alloc, opf_path) catch return error.NoPackage;
        defer alloc.free(opf);
        self.package = parsePackage(a, opf_path, opf) catch return error.NoPackage;
        if (self.package.spine.len == 0) return error.EmptySpine;
        self.toc = self.readToc() catch &.{};
        return self;
    }

    pub fn deinit(self: *Epub) void {
        const alloc = self.alloc;
        self.file.close(self.io);
        alloc.free(self.read_buf);
        self.arena.deinit();
        alloc.destroy(self);
    }

    /// The nav document's TOC, else the NCX's, else nothing. A listed
    /// file that's missing or unreadable falls through to the next.
    fn readToc(self: *Epub) ![]const TocEntry {
        const a = self.arena.allocator();
        if (self.package.nav) |p| nav: {
            const src = self.read(self.alloc, p) catch break :nav;
            defer self.alloc.free(src);
            const toc = try parseNav(a, p, src);
            if (toc.len > 0) return toc;
        }
        if (self.package.ncx) |p| {
            const src = self.read(self.alloc, p) catch return &.{};
            defer self.alloc.free(src);
            return parseNcx(a, p, src);
        }
        return &.{};
    }

    pub fn has(self: *const Epub, path: []const u8) bool {
        return self.entries.contains(path);
    }

    /// The bytes of the file at zip path `path`, freshly allocated.
    pub fn read(self: *Epub, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        const entry = self.entries.get(path) orelse return error.FileNotFound;
        if (entry.uncompressed_size > max_entry_bytes) return error.EntryTooLarge;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try entry.extractTo(&self.reader, &out.writer);
        return out.toOwnedSlice();
    }

    /// The manifest's media type for `path`, or one guessed from its
    /// extension for a file the manifest leaves out.
    pub fn mediaType(self: *const Epub, path: []const u8) []const u8 {
        if (self.package.item(path)) |m| if (m.media_type.len > 0) return m.media_type;
        return guessMediaType(path);
    }
};

pub fn guessMediaType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const types = [_]struct { []const u8, []const u8 }{
        .{ ".xhtml", "application/xhtml+xml" }, .{ ".html", "text/html" },
        .{ ".htm", "text/html" },               .{ ".css", "text/css" },
        .{ ".jpg", "image/jpeg" },              .{ ".jpeg", "image/jpeg" },
        .{ ".png", "image/png" },               .{ ".gif", "image/gif" },
        .{ ".svg", "image/svg+xml" },           .{ ".webp", "image/webp" },
        .{ ".otf", "font/otf" },                .{ ".ttf", "font/ttf" },
        .{ ".woff", "font/woff" },              .{ ".woff2", "font/woff2" },
        .{ ".js", "text/javascript" },          .{ ".ncx", "application/x-dtbncx+xml" },
        .{ ".opf", "application/oebps-package+xml" },
    };
    for (types) |t| if (std.ascii.eqlIgnoreCase(ext, t[0])) return t[1];
    return "application/octet-stream";
}
