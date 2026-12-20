// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The matching half of `dict.search`: every distinct folded spelling in
//! a dictionary (`fold.zig`), sorted, held in memory, and the two ways of
//! searching it.
//!
//! - **Prefix:** the spellings that start with the query, a binary search
//!   for the range and then its shortest members, since the shortest
//!   completions are the likeliest words ("klaeff" is klaeffen before
//!   klaeffereien).
//! - **Typos:** the spellings within a few edits of the query, where an
//!   edit is a letter inserted, dropped, changed, or two neighbours
//!   swapped (optimal string alignment distance). The sorted list is
//!   walked as if it were a trie: each spelling reuses the distance rows
//!   of the prefix it shares with the one before, and once every cell of
//!   a row is past the limit, no spelling starting that way can match,
//!   so the walk jumps past all of them at once. That keeps a typo search
//!   over a million spellings to a few milliseconds.
//!
//! Distances count codepoints, so a kana typo costs one edit like a
//! Latin one.

const std = @import("std");
const lang = @import("lang.zig");

/// The sorted, distinct folded spellings of one dictionary, in one
/// buffer.
pub const Index = struct {
    bytes: []u8,
    /// Where each spelling starts in `bytes`; spelling `i` runs to
    /// `starts[i + 1]` (one extra entry at the end).
    starts: []u32,

    pub fn deinit(self: Index, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.starts);
    }

    pub fn count(self: Index) usize {
        return self.starts.len - 1;
    }

    pub fn get(self: Index, i: usize) []const u8 {
        return self.bytes[self.starts[i]..self.starts[i + 1]];
    }

    /// Builds an index from `sorted`, which must be sorted bytewise and
    /// distinct. Copies them.
    pub fn fromSorted(alloc: std.mem.Allocator, sorted: []const []const u8) !Index {
        var b: Builder = .{};
        errdefer b.deinit(alloc);
        for (sorted) |s| try b.append(alloc, s);
        return b.finish(alloc);
    }

    /// The first spelling `>= key`, or `count()` when there is none.
    pub fn lowerBound(self: Index, key: []const u8) usize {
        var lo: usize = 0;
        var hi: usize = self.count();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.get(mid), key) == .lt) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The first spelling at or after `from` that doesn't start with
    /// `prefix`.
    fn pastPrefix(self: Index, from: usize, prefix: []const u8) usize {
        var lo = from;
        var hi: usize = self.count();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.startsWith(u8, self.get(mid), prefix)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

/// Collects spellings for an `Index`, which must arrive sorted and
/// distinct -- as `SELECT DISTINCT ... ORDER BY` gives them.
pub const Builder = struct {
    bytes: std.ArrayList(u8) = .empty,
    starts: std.ArrayList(u32) = .empty,

    pub fn append(self: *Builder, alloc: std.mem.Allocator, s: []const u8) !void {
        try self.starts.append(alloc, @intCast(self.bytes.items.len));
        try self.bytes.appendSlice(alloc, s);
    }

    pub fn finish(self: *Builder, alloc: std.mem.Allocator) !Index {
        try self.starts.append(alloc, @intCast(self.bytes.items.len));
        const bytes = try self.bytes.toOwnedSlice(alloc);
        errdefer alloc.free(bytes);
        return .{ .bytes = bytes, .starts = try self.starts.toOwnedSlice(alloc) };
    }

    pub fn deinit(self: *Builder, alloc: std.mem.Allocator) void {
        self.bytes.deinit(alloc);
        self.starts.deinit(alloc);
    }
};

/// One spelling found, by its index in the `Index`.
pub const Found = struct {
    spelling: usize,
    /// Edits from the query: 0 for the query itself and for a completion
    /// of it.
    distance: u8,
};

/// Up to `limit` spellings that start with `query` and are longer than
/// it, shortest first, then in sorted order. Owned by `alloc`.
pub fn prefixMatches(alloc: std.mem.Allocator, index: Index, query: []const u8, limit: usize) ![]usize {
    if (query.len == 0) return alloc.alloc(usize, 0);
    const first = index.lowerBound(query);
    const end = index.pastPrefix(first, query);
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(alloc);
    for (first..end) |i| {
        if (index.get(i).len == query.len) continue;
        try out.append(alloc, i);
    }
    const Ctx = struct {
        index: Index,
        fn less(ctx: @This(), a: usize, b: usize) bool {
            const la = ctx.index.get(a).len;
            const lb = ctx.index.get(b).len;
            if (la != lb) return la < lb;
            return a < b;
        }
    };
    std.mem.sort(usize, out.items, Ctx{ .index = index }, Ctx.less);
    if (out.items.len > limit) out.shrinkRetainingCapacity(limit);
    return out.toOwnedSlice(alloc);
}

/// The most edits a query of `n` codepoints is allowed: none for a short
/// one, where a single edit reaches half the dictionary, one up to seven,
/// two past that.
pub fn maxDistanceFor(n: usize) u8 {
    if (n < 4) return 0;
    if (n < 8) return 1;
    return 2;
}

/// Longest query `typoMatches` will take, in codepoints.
pub const max_query_codepoints = 48;

/// Every spelling within `max_distance` edits of `query`, unordered,
/// stopping after `limit`. Owned by `alloc`.
pub fn typoMatches(alloc: std.mem.Allocator, index: Index, query: []const u8, max_distance: u8, limit: usize) ![]Found {
    var q_buf: [max_query_codepoints]u21 = undefined;
    const q = decodeInto(&q_buf, query) orelse return alloc.alloc(Found, 0);
    const m = q.len;
    if (m == 0) return alloc.alloc(Found, 0);
    const k: usize = max_distance;

    // rows[d] is the distance row after the first `d` codepoints of the
    // current spelling; chars[d - 1] is that codepoint, and byte_ends[d]
    // where it ends in the spelling.
    const max_depth = m + k;
    const rows = try alloc.alloc(u8, (max_depth + 1) * (m + 1));
    defer alloc.free(rows);
    var chars: [max_query_codepoints + 2]u21 = undefined;
    var byte_ends: [max_query_codepoints + 3]usize = undefined;
    for (0..m + 1) |j| rows[j] = @intCast(j);
    byte_ends[0] = 0;

    var out: std.ArrayList(Found) = .empty;
    errdefer out.deinit(alloc);

    var prev: []const u8 = "";
    var prev_depth: usize = 0;
    var i: usize = 0;
    const n = index.count();
    while (i < n and out.items.len < limit) {
        const s = index.get(i);
        // How many rows of the previous spelling still hold: the
        // codepoints it shares with this one.
        var depth: usize = 0;
        while (depth < prev_depth) : (depth += 1) {
            const end = byte_ends[depth + 1];
            if (end > s.len or !std.mem.eql(u8, prev[byte_ends[depth]..end], s[byte_ends[depth]..end])) break;
        }

        // Extend row by row until the spelling ends or nothing can match.
        var pos = byte_ends[depth];
        var dead = false;
        while (pos < s.len) {
            if (depth == max_depth) {
                dead = true;
                break;
            }
            const d = lang.decodeAt(s, pos);
            pos += d.len;
            depth += 1;
            chars[depth - 1] = d.cp;
            byte_ends[depth] = pos;
            const row_min = fillRow(rows, m, depth, q, chars[0..depth]);
            if (row_min > k) {
                dead = true;
                break;
            }
        }
        prev = s;
        prev_depth = depth;

        if (dead) {
            // Nothing starting with s[0..pos] can come back under the
            // limit: skip all of it.
            i = index.pastPrefix(i + 1, s[0..pos]);
            continue;
        }
        const dist = rows[depth * (m + 1) + m];
        if (dist <= k) try out.append(alloc, .{ .spelling = i, .distance = @intCast(dist) });
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Fills `rows[depth]` from the rows before it, against `q` and the
/// spelling's first `depth` codepoints `s`, and returns its smallest
/// cell. Optimal string alignment: a swap of neighbours is one edit.
fn fillRow(rows: []u8, m: usize, depth: usize, q: []const u21, s: []const u21) u8 {
    const w = m + 1;
    const cur = rows[depth * w ..][0..w];
    const up = rows[(depth - 1) * w ..][0..w];
    const c = s[depth - 1];
    cur[0] = @intCast(@min(depth, 255));
    var row_min: u8 = cur[0];
    for (1..m + 1) |j| {
        const cost: u8 = if (q[j - 1] == c) 0 else 1;
        var best = @min(@min(up[j] + 1, cur[j - 1] + 1), up[j - 1] + cost);
        if (depth >= 2 and j >= 2 and q[j - 1] == s[depth - 2] and q[j - 2] == c) {
            const up2 = rows[(depth - 2) * w ..][0..w];
            best = @min(best, up2[j - 2] + 1);
        }
        cur[j] = best;
        row_min = @min(row_min, best);
    }
    return row_min;
}

fn decodeInto(buf: []u21, text: []const u8) ?[]u21 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (n == buf.len) return null;
        const d = lang.decodeAt(text, i);
        buf[n] = d.cp;
        n += 1;
        i += d.len;
    }
    return buf[0..n];
}
