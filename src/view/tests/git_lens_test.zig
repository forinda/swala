// SPDX-License-Identifier: MIT

//! Git lenses (#576): above each symbol its latest change and its
//! authors, from the file's blame and the server's document symbols;
//! pressed, the commit's changes or the authors' shares; `git_code_lens`,
//! per language too.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const lenses = @import("../../lenses.zig");
const config = @import("../../config.zig");

const caps = "{\"capabilities\":{\"textDocumentSync\":2,\"documentSymbolProvider\":true}}";
const source = "const S = struct {\n    fn go() void {}\n};\n";
const symbols =
    \\[{"name":"S","kind":23,"range":{"start":{"line":0,"character":0},"end":{"line":2,"character":2}},"selectionRange":{"start":{"line":0,"character":6},"end":{"line":0,"character":7}},
    \\  "children":[{"name":"go","kind":12,"range":{"start":{"line":1,"character":4},"end":{"line":1,"character":19}},"selectionRange":{"start":{"line":1,"character":7},"end":{"line":1,"character":9}}}]}]
;

fn git(root: []const u8, args: []const []const u8, author: []const u8, date: []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    var name_buf: [64]u8 = undefined;
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", try std.fmt.bufPrint(&name_buf, "user.name={s}", .{author}), "-c", "user.email=a@example.org", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", root);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_AUTHOR_DATE", date);
    try env.put("GIT_COMMITTER_DATE", date);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = root }, .environ_map = &env }) catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e;
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
}

fn nop(_: *anyopaque) void {}

/// a.zig by Ada, its line 2 by Bob a day later; the clock two days on;
/// git lenses on; the blame read.
fn setUp(r: *LspRig) !void {
    try r.initWith(source, caps);
    errdefer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "const S = struct {\n    fn go() u8 {}\n};\n" });
    try git(root, &.{ "init", "-q" }, "Ada", "@100000 +0000");
    try git(root, &.{ "add", "a.zig" }, "Ada", "@100000 +0000");
    try git(root, &.{ "commit", "-q", "-m", "first" }, "Ada", "@100000 +0000");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = source });
    try git(root, &.{ "commit", "-q", "-am", "second" }, "Bob", "@186400 +0000");
    r.config.options.git_code_lens = true;
    r.view.project.background = .{ .io = testing.io, .wake = .{ .ctx = r, .call = nop } };
    try r.frame();
    const s = r.view.blame orelse return error.TestNoBlame;
    s.clock = false;
    s.now_s = 186400 + 86400;
    @import("../blaming.zig").stale(&r.view);
    var n: usize = 0;
    try r.frame();
    while (s.job != null) : (n += 1) {
        if (n > 20000) return error.TestTimeout;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
        try r.frame();
    }
    try r.frame();
}

/// The titles of line `line`'s (0-based) lenses, joined by " | ".
fn titles(r: *LspRig, line: usize) ![]const u8 {
    const a = r.arena.allocator();
    var refs: std.ArrayList(lenses.Ref) = .empty;
    try r.view.editor.lenses.onLine(r.view.editor.buffer.text.lineStart(line).?, &refs, a);
    var out: std.ArrayList(u8) = .empty;
    for (refs.items, 0..) |ref, i| {
        if (i > 0) try out.appendSlice(a, " | ");
        try out.appendSlice(a, r.view.editor.lenses.get(ref).title);
    }
    return out.items;
}

fn refOn(r: *LspRig, line: usize, index: usize) !lenses.Ref {
    var refs: std.ArrayList(lenses.Ref) = .empty;
    try r.view.editor.lenses.onLine(r.view.editor.buffer.text.lineStart(line).?, &refs, r.arena.allocator());
    return refs.items[index];
}

test "git lens (#576): above each symbol its latest change and how many wrote it; pressed, the commit's changes or the authors' shares" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try setUp(&r);
    defer r.deinit();
    try r.answer("textDocument/documentSymbol", symbols);
    try r.frame();
    try testing.expectEqualStrings("Bob, 1 day ago | 2 authors", try titles(&r, 0));
    try testing.expectEqualStrings("Bob, 1 day ago", try titles(&r, 1));
    // The authors, by their share of S's three lines.
    try testing.expect(try @import("../code_lens.zig").runRef(&r.view, try refOn(&r, 0, 1)) == null);
    try testing.expectEqualStrings("Written by Ada (67%), Bob (33%).", r.view.notice.text());
    // And the file's history listed (#578).
    try testing.expect(r.view.palette_open and r.view.palette_mode == .file_history);
    r.view.palette_open = false;
    try testing.expect(try @import("../code_lens.zig").runRef(&r.view, try refOn(&r, 1, 0)) == null);
    try testing.expect(r.view.review.shown and r.view.review.stash.?.commit);
}

test "git lens (#576): a symbol edited since is not committed yet; set again only when the blame, the symbols or the text change" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try setUp(&r);
    defer r.deinit();
    try r.answer("textDocument/documentSymbol", symbols);
    try r.frame();
    const gen = r.view.editor.lenses.sets_gen;
    try r.frame();
    try r.frame();
    try testing.expectEqual(gen, r.view.editor.lenses.sets_gen);
    try r.view.runLocal(.{ .select = .{ .tail = 33, .head = 33 } });
    try r.view.runLocal(.{ .insert = .{ .text = "x" } });
    // Asked again once the typing rests.
    r.view.blame.?.edited_ms = r.view.blame.?.last_ms - @import("../blaming.zig").typing_ms - 1;
    try r.frame();
    try r.answer("textDocument/documentSymbol", symbols);
    try r.frame();
    try testing.expectEqualStrings("You, not committed yet | 2 authors", try titles(&r, 0));
    try testing.expectEqualStrings("You, not committed yet", try titles(&r, 1));
}

test "git lens (#576): git_code_lens off for the file's language, none" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try setUp(&r);
    defer r.deinit();
    try r.answer("textDocument/documentSymbol", symbols);
    try r.frame();
    try testing.expect((try titles(&r, 0)).len > 0);
    const langs = [_]config.Language{.{ .name = "zig", .git_code_lens = false }};
    r.config.languages = &langs;
    try r.frame();
    try testing.expectEqualStrings("", try titles(&r, 0));
}

test "git lens (#576 review): a symbol's range past the text (to line 4294967295) is cut to the text; nothing overflows or loops long" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try setUp(&r);
    defer r.deinit();
    try r.answer("textDocument/documentSymbol",
        \\[{"name":"S","kind":23,"range":{"start":{"line":0,"character":0},"end":{"line":4294967295,"character":0}},"selectionRange":{"start":{"line":0,"character":6},"end":{"line":0,"character":7}}},
        \\ {"name":"T","kind":23,"range":{"start":{"line":4294967290,"character":0},"end":{"line":4294967295,"character":0}},"selectionRange":{"start":{"line":0,"character":6},"end":{"line":0,"character":7}}}]
    );
    try r.frame();
    try testing.expectEqualStrings("Bob, 1 day ago | 2 authors", try titles(&r, 0));
    const shares = try @import("../git_lens.zig").authorsOf(&r.view, r.arena.allocator(), 0, std.math.maxInt(u32));
    try testing.expectEqual(2, shares.len);
}
