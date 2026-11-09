// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const yomi = @import("gw_yomi");
const xml = yomi.xml;
const epub = yomi.epub;
const sentences = yomi.sentences;

// ─── xml ────────────────────────────────────────────────────────────────

pub fn xmlTokenizerYieldsTagsTextAndSkipsCommentsTest(_: std.Io, _: std.mem.Allocator) !void {
    var t = xml.Tokenizer.init("\xEF\xBB\xBF<?xml version=\"1.0\"?><!-- c --><a x=\"1>2\" y='z'>hi<b/></a>");
    const a = t.next().?.open;
    try testz.expectEqualStr(a.name, "a");
    try testz.expectEqualStr(a.attr("x").?, "1>2");
    try testz.expectEqualStr(a.attr("y").?, "z");
    try testz.expectTrue(a.attr("w") == null);
    try testz.expectEqualStr(t.next().?.text, "hi");
    const b = t.next().?.open;
    try testz.expectEqualStr(b.name, "b");
    try testz.expectTrue(b.self_closing);
    try testz.expectEqualStr(t.next().?.close, "a");
    try testz.expectTrue(t.next() == null);
}

pub fn xmlAttrMatchesOnLocalNameTest(_: std.Io, _: std.mem.Allocator) !void {
    var t = xml.Tokenizer.init("<nav epub:type=\"toc\" hidden>");
    const nav = t.next().?.open;
    try testz.expectEqualStr(nav.attr("type").?, "toc");
    try testz.expectTrue(nav.is("NAV"));
}

pub fn xmlDecodeResolvesEntitiesAndKeepsUnknownOnesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const out = try xml.decode(alloc, "a &amp; b &lt;&#x732B;&#29483;&hellip; &bogus; &");
    defer alloc.free(out);
    try testz.expectEqualStr(out, "a & b <猫猫… &bogus; &");
}

// ─── epub: container, package, toc ──────────────────────────────────────

const opf =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
    \\  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    \\    <dc:title>  吾輩は
    \\      猫である </dc:title>
    \\    <dc:creator>夏目 漱石</dc:creator>
    \\    <dc:language>ja</dc:language>
    \\    <meta name="cover" content="cov"/>
    \\  </metadata>
    \\  <manifest>
    \\    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    \\    <item id="c1" href="Text/ch%2001.xhtml" media-type="application/xhtml+xml"/>
    \\    <item id="c2" href="Text/ch02.xhtml" media-type="application/xhtml+xml"/>
    \\    <item id="cov" href="Images/cover.jpg" media-type="image/jpeg"/>
    \\    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    \\  </manifest>
    \\  <spine toc="ncx" page-progression-direction="rtl">
    \\    <itemref idref="c1"/>
    \\    <itemref idref="missing"/>
    \\    <itemref idref="c2" linear="no"/>
    \\  </spine>
    \\</package>
;

pub fn epubParsesContainerRootfileTest(_: std.Io, _: std.mem.Allocator) !void {
    const container =
        \\<container><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
    ;
    try testz.expectEqualStr(epub.parseContainer(container).?, "OEBPS/content.opf");
    try testz.expectTrue(epub.parseContainer("<container/>") == null);
}

pub fn epubParsesPackageMetadataSpineAndCoverTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const pkg = try epub.parsePackage(arena.allocator(), "OEBPS/content.opf", opf);
    try testz.expectEqualStr(pkg.title, "吾輩は 猫である");
    try testz.expectEqualStr(pkg.author, "夏目 漱石");
    try testz.expectEqualStr(pkg.language, "ja");
    try testz.expectTrue(pkg.direction == .rtl);
    // The unknown idref is dropped; the escape in the href is decoded.
    try testz.expectEqual(pkg.spine.len, 2);
    try testz.expectEqualStr(pkg.spine[0].path, "OEBPS/Text/ch 01.xhtml");
    try testz.expectTrue(pkg.spine[0].linear);
    try testz.expectFalse(pkg.spine[1].linear);
    try testz.expectEqualStr(pkg.cover.?, "OEBPS/Images/cover.jpg");
    try testz.expectEqualStr(pkg.nav.?, "OEBPS/nav.xhtml");
    try testz.expectEqualStr(pkg.ncx.?, "OEBPS/toc.ncx");
    try testz.expectEqual(pkg.spineIndex("OEBPS/Text/ch02.xhtml").?, 1);
}

pub fn epubParsesNavTocWithDepthAndRubyStrippedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const nav =
        \\<html><body>
        \\<nav epub:type="landmarks"><ol><li><a href="Text/ch02.xhtml">Start</a></li></ol></nav>
        \\<nav epub:type="toc"><ol>
        \\  <li><a href="Text/ch01.xhtml#top"><ruby>第<rt>だい</rt></ruby>一章</a>
        \\    <ol><li><a href="Text/ch01.xhtml#s2">その二</a></li></ol></li>
        \\  <li><a href="https://example.com">site</a></li>
        \\  <li><a href="../Other/ch02.xhtml">第二章</a></li>
        \\</ol></nav></body></html>
    ;
    const toc = try epub.parseNav(arena.allocator(), "OEBPS/nav.xhtml", nav);
    try testz.expectEqual(toc.len, 3);
    try testz.expectEqualStr(toc[0].title, "第一章");
    try testz.expectEqualStr(toc[0].path, "OEBPS/Text/ch01.xhtml");
    try testz.expectEqualStr(toc[0].fragment, "top");
    try testz.expectEqual(toc[0].depth, 0);
    try testz.expectEqual(toc[1].depth, 1);
    try testz.expectEqualStr(toc[2].path, "Other/ch02.xhtml");
}

pub fn epubParsesNcxNavPointsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const ncx =
        \\<ncx><navMap>
        \\<navPoint id="a"><navLabel><text>一</text></navLabel><content src="Text/ch01.xhtml"/>
        \\  <navPoint id="b"><navLabel><text>一の一</text></navLabel><content src="Text/ch01.xhtml#x"/></navPoint>
        \\</navPoint>
        \\<navPoint id="c"><navLabel><text>二</text></navLabel><content src="Text/ch02.xhtml"/></navPoint>
        \\</navMap></ncx>
    ;
    const toc = try epub.parseNcx(arena.allocator(), "OEBPS/toc.ncx", ncx);
    try testz.expectEqual(toc.len, 3);
    try testz.expectEqualStr(toc[1].title, "一の一");
    try testz.expectEqual(toc[1].depth, 1);
    try testz.expectEqualStr(toc[1].fragment, "x");
    try testz.expectEqual(toc[2].depth, 0);
}

pub fn epubResolveFoldsDotsAndDropsFragmentsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const cases = [_][3][]const u8{
        .{ "OEBPS/Text/a.xhtml", "../Images/b.png", "OEBPS/Images/b.png" },
        .{ "OEBPS/Text/a.xhtml", "./c.xhtml#frag", "OEBPS/Text/c.xhtml" },
        .{ "OEBPS/Text/a.xhtml", "/root.css", "root.css" },
        .{ "", "OEBPS/content.opf", "OEBPS/content.opf" },
        .{ "a.xhtml", "b%E7%8C%AB.xhtml?x=1", "b猫.xhtml" },
    };
    for (cases) |c| {
        const got = try epub.resolve(alloc, c[0], c[1]);
        defer alloc.free(got);
        try testz.expectEqualStr(got, c[2]);
    }
}

pub fn epubTextBlocksDropsRubyAndHeadTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const page =
        \\<html><head><title>無視</title><style>p{}</style></head>
        \\<body>
        \\  <h1>第一章</h1>
        \\  <p>　<ruby>吾輩<rp>(</rp><rt>わがはい</rt><rp>)</rp></ruby>は猫である。名前はまだ無い。</p>
        \\  <p>一行目<br/>二行目 &amp; 続き</p>
        \\  <p>   </p>
        \\</body></html>
    ;
    const blocks = try epub.textBlocks(arena.allocator(), page);
    try testz.expectEqual(blocks.len, 3);
    try testz.expectEqualStr(blocks[0], "第一章");
    try testz.expectEqualStr(blocks[1], "吾輩は猫である。名前はまだ無い。");
    try testz.expectEqualStr(blocks[2], "一行目\n二行目 & 続き");
}

pub fn epubGuessesMediaTypesTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(epub.guessMediaType("a/B.XHTML"), "application/xhtml+xml");
    try testz.expectEqualStr(epub.guessMediaType("x.woff2"), "font/woff2");
    try testz.expectEqualStr(epub.guessMediaType("x"), "application/octet-stream");
}

// ─── epub: opening a real zip ───────────────────────────────────────────

/// A stored (uncompressed) zip of `files`, enough for `Epub.open`.
fn storedZip(alloc: std.mem.Allocator, files: []const [2][]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var central: std.Io.Writer.Allocating = .init(alloc);
    defer central.deinit();
    const w = &out.writer;
    const cw = &central.writer;
    for (files) |f| {
        const name = f[0];
        const data = f[1];
        const crc = std.hash.Crc32.hash(data);
        const offset: u32 = @intCast(out.written().len);
        try w.writeInt(u32, 0x04034b50, .little);
        try w.writeInt(u16, 20, .little);
        try w.writeInt(u16, 0, .little); // flags
        try w.writeInt(u16, 0, .little); // stored
        try w.writeInt(u16, 0, .little); // time
        try w.writeInt(u16, 0x21, .little); // date
        try w.writeInt(u32, crc, .little);
        try w.writeInt(u32, @intCast(data.len), .little);
        try w.writeInt(u32, @intCast(data.len), .little);
        try w.writeInt(u16, @intCast(name.len), .little);
        try w.writeInt(u16, 0, .little);
        try w.writeAll(name);
        try w.writeAll(data);

        try cw.writeInt(u32, 0x02014b50, .little);
        try cw.writeInt(u16, 20, .little);
        try cw.writeInt(u16, 20, .little);
        try cw.writeInt(u16, 0, .little);
        try cw.writeInt(u16, 0, .little);
        try cw.writeInt(u16, 0, .little);
        try cw.writeInt(u16, 0x21, .little);
        try cw.writeInt(u32, crc, .little);
        try cw.writeInt(u32, @intCast(data.len), .little);
        try cw.writeInt(u32, @intCast(data.len), .little);
        try cw.writeInt(u16, @intCast(name.len), .little);
        try cw.writeInt(u16, 0, .little); // extra
        try cw.writeInt(u16, 0, .little); // comment
        try cw.writeInt(u16, 0, .little); // disk
        try cw.writeInt(u16, 0, .little); // internal attrs
        try cw.writeInt(u32, 0, .little); // external attrs
        try cw.writeInt(u32, offset, .little);
        try cw.writeAll(name);
    }
    const cd_offset: u32 = @intCast(out.written().len);
    try w.writeAll(central.written());
    try w.writeInt(u32, 0x06054b50, .little);
    try w.writeInt(u16, 0, .little);
    try w.writeInt(u16, 0, .little);
    try w.writeInt(u16, @intCast(files.len), .little);
    try w.writeInt(u16, @intCast(files.len), .little);
    try w.writeInt(u32, @intCast(central.written().len), .little);
    try w.writeInt(u32, cd_offset, .little);
    try w.writeInt(u16, 0, .little);
    return out.toOwnedSlice();
}

pub fn epubOpensAZipAndReadsChaptersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/epub_open_test";
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};

    const zip = try storedZip(alloc, &.{
        .{ "mimetype", "application/epub+zip" },
        .{ "META-INF/container.xml", "<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>" },
        .{ "OEBPS/content.opf", opf },
        .{ "OEBPS/Text/ch 01.xhtml", "<html><body><p>猫だ。</p></body></html>" },
        .{ "OEBPS/Text/ch02.xhtml", "<html><body><p>犬だ。</p></body></html>" },
        .{ "OEBPS/toc.ncx", "<ncx><navMap><navPoint><navLabel><text>一</text></navLabel><content src=\"Text/ch%2001.xhtml\"/></navPoint></navMap></ncx>" },
    });
    defer alloc.free(zip);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir_path ++ "/book.epub", .data = zip });

    const book = try epub.Epub.open(alloc, io, dir_path ++ "/book.epub");
    defer book.deinit();
    try testz.expectEqualStr(book.package.title, "吾輩は 猫である");
    try testz.expectEqual(book.package.spine.len, 2);
    // No nav file in the zip, so the TOC falls back to the NCX.
    try testz.expectEqual(book.toc.len, 1);
    try testz.expectEqualStr(book.toc[0].path, "OEBPS/Text/ch 01.xhtml");

    const ch = try book.read(alloc, book.package.spine[0].path);
    defer alloc.free(ch);
    try testz.expectEqualStr(ch, "<html><body><p>猫だ。</p></body></html>");
    try testz.expectEqualStr(book.mediaType("OEBPS/Images/cover.jpg"), "image/jpeg");
    try testz.expectEqualStr(book.mediaType("OEBPS/style.css"), "text/css");
    try testz.expectError(book.read(alloc, "nope"), error.FileNotFound);
}

pub fn epubOpenRejectsAZipWithoutContainerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir_path = "zig-cache/tmp/epub_reject_test";
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    const zip = try storedZip(alloc, &.{.{ "a.txt", "x" }});
    defer alloc.free(zip);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir_path ++ "/x.epub", .data = zip });
    try testz.expectError(epub.Epub.open(alloc, io, dir_path ++ "/x.epub"), error.NotAnEpub);
}

// ─── sentences ──────────────────────────────────────────────────────────

fn expectSentences(alloc: std.mem.Allocator, blocks: []const []const u8, want: []const []const u8) !void {
    const got = try sentences.split(alloc, blocks);
    defer alloc.free(got);
    try testz.expectEqual(got.len, want.len);
    for (got, want) |s, w| try testz.expectEqualStr(sentences.text(blocks, s), w);
}

pub fn sentencesSplitAtTerminatorsAndTrimIndentTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectSentences(alloc, &.{"　吾輩は猫である。名前はまだ無い！？本当か"}, &.{ "吾輩は猫である。", "名前はまだ無い！？", "本当か" });
}

pub fn sentencesKeepQuotesWholeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectSentences(alloc, &.{"「行こう。早く！」と彼は言った。「うん」「じゃあね」"}, &.{
        "「行こう。早く！」と彼は言った。",
        "「うん」",
        "「じゃあね」",
    });
    // A terminator then closers: the closers belong to the sentence.
    try expectSentences(alloc, &.{"「行くよ！」　次だ。"}, &.{ "「行くよ！」", "次だ。" });
}

pub fn sentencesNeverCrossParagraphsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const blocks = [_][]const u8{ "第一章", "猫だ。犬", "   " };
    const got = try sentences.split(alloc, &blocks);
    defer alloc.free(got);
    try testz.expectEqual(got.len, 3);
    try testz.expectEqual(got[2].block, 1);
    try testz.expectEqual(got[2].start, 3);
    try testz.expectEqual(got[2].end, 4);
}

pub fn sentencesSplitLongQuotesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(alloc);
    try long.appendSlice(alloc, "「");
    for (0..sentences.long_quote) |_| try long.appendSlice(alloc, "あ");
    try long.appendSlice(alloc, "。いい」");
    try expectSentences(alloc, &.{long.items}, &.{ long.items[0 .. long.items.len - "いい」".len], "いい」" });
}

pub fn sentencesAtFindsTheSentenceUnderAnOffsetTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const blocks = [_][]const u8{ "一。", "猫だ。　犬だ。" };
    const got = try sentences.split(alloc, &blocks);
    defer alloc.free(got);
    try testz.expectEqual(sentences.at(got, 1, 0).?, 1);
    // The space between the two belongs to neither; the next one is taken.
    try testz.expectEqual(sentences.at(got, 1, 3).?, 2);
    try testz.expectEqual(sentences.at(got, 1, 6).?, 2);
    try testz.expectTrue(sentences.at(got, 1, 7) == null);
    try testz.expectTrue(sentences.at(got, 5, 0) == null);
}

// ─── prompts for a novel ────────────────────────────────────────────────

pub fn novelPromptsAskAboutASentenceInAChapterTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const ai = yomi.ai;
    var p = try ai.buildPrompt(alloc, "", .{ .dialog = "猫だ。", .previous = "一。", .medium = .novel, .title = "Neko", .page = 3 });
    defer p.deinit(alloc);
    try testz.expectEqualStr(p.instructions, ai.novel_rules);
    try testz.expectTrue(std.mem.indexOf(u8, p.user, "Book: Neko, chapter 3\n") != null);
    try testz.expectTrue(std.mem.indexOf(u8, p.user, "Previous sentence: 一。\nCurrent sentence: 猫だ。\n") != null);

    var q = try yomi.quiz.buildPrompt(alloc, .{ .dialog = "猫だ。", .medium = .novel });
    defer q.deinit(alloc);
    try testz.expectEqualStr(q.instructions, yomi.quiz.novel_rules);
    try testz.expectTrue(std.mem.indexOf(u8, q.user, "Current sentence: 猫だ。") != null);

    var c = try yomi.chat.buildPrompt(alloc, .{ .dialog = "猫だ。", .translation = "A cat.", .question = "why?", .medium = .novel });
    defer c.deinit(alloc);
    try testz.expectEqualStr(c.instructions, yomi.chat.novel_rules);
    try testz.expectTrue(std.mem.indexOf(u8, c.user, "Current sentence: 猫だ。") != null);
}

pub fn mangaPromptsKeepTheirBubbleWordingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const ai = yomi.ai;
    var p = try ai.buildPrompt(alloc, "", .{ .dialog = "猫だ", .title = "Vol1", .page = 2 });
    defer p.deinit(alloc);
    try testz.expectEqualStr(p.instructions, ai.app_rules);
    try testz.expectTrue(std.mem.indexOf(u8, p.user, "Book: Vol1, page 2\nCurrent bubble: 猫だ\n") != null);
    try testz.expectEqual(ai.Medium.parse("novel"), .novel);
    try testz.expectEqual(ai.Medium.parse("anything"), .manga);
}
