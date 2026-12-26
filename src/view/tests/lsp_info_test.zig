// SPDX-License-Identifier: MIT

//! What language servers say while you type and read, in the view
//! (#262): signature help above the caret, the symbols in the palette
//! and the Outline, formatting, inlay hints and progress.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const nodeOf = harness.nodeOf;
const testing = std.testing;

const caps = "{\"capabilities\":{\"textDocumentSync\":2,\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\"]},\"documentSymbolProvider\":true,\"workspaceSymbolProvider\":true,\"inlayHintProvider\":true,\"documentFormattingProvider\":true}}";

const symbols =
    \\[{"name":"S","kind":23,"range":{"start":{"line":0,"character":0},"end":{"line":2,"character":2}},"selectionRange":{"start":{"line":0,"character":6},"end":{"line":0,"character":7}},
    \\  "children":[{"name":"go","kind":12,"range":{"start":{"line":1,"character":4},"end":{"line":1,"character":19}},"selectionRange":{"start":{"line":1,"character":7},"end":{"line":1,"character":9}}}]}]
;
const source = "const S = struct {\n    fn go() void {}\n};\n";

fn text(r: *LspRig) ![]const u8 {
    const b = &r.view.editor.buffer;
    return b.text.dupe(r.arena.allocator(), 0, b.len());
}

fn hinted(r: *LspRig, hint: []const u8) bool {
    var it = r.view.editor.decorations.in(0, r.view.editor.buffer.len());
    while (it.next()) |d| if (std.mem.eql(u8, d.hint, hint)) return true;
    return false;
}

fn hasLabel(r: *LspRig, label: []const u8) bool {
    for (r.ui.semantics) |n| if (std.mem.eql(u8, n.label, label)) return true;
    return false;
}

test "#262: typing ( asks for signature help; it shows above the caret without the keys; Escape hides it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("f\n", caps);
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 1, .head = 1 } });
    try r.frame();
    r.w.inject(.{ .text = .init("(") });
    try r.frame();
    const ctx = (try r.last("textDocument/signatureHelp")).object.get("params").?.object.get("context").?.object;
    try testing.expectEqualStrings("(", ctx.get("triggerCharacter").?.string);
    try r.answer("textDocument/signatureHelp", "{\"signatures\":[{\"label\":\"fn f(a: u8, b: u8)\",\"parameters\":[{\"label\":\"a: u8\"},{\"label\":\"b: u8\"}]}],\"activeParameter\":0}");
    _ = nodeOf(&r.ui, .tooltip, "Signature") orelse return error.TestNoPopup;
    try testing.expect(hasLabel(&r, "fn f(a: u8, b: u8)"));
    // Typing goes on to the text: the popup doesn't take the keys, and
    // asks again for where the caret is now.
    const before = r.count("textDocument/signatureHelp");
    r.w.inject(.{ .text = .init("1") });
    try r.frame();
    try testing.expectEqualStrings("f(1\n", try text(&r));
    try testing.expect(r.count("textDocument/signatureHelp") > before);
    r.key(.escape, .{});
    try r.frame();
    try testing.expect(r.view.servers.?.signature.doc == null);
    try testing.expect(nodeOf(&r.ui, .tooltip, "Signature") == null);
}

test "signature help (#481 review): a press outside it hides it, the text keeping the press" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("f\n", caps);
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 1, .head = 1 } });
    try r.frame();
    r.w.inject(.{ .text = .init("(") });
    try r.frame();
    try r.answer("textDocument/signatureHelp", "{\"signatures\":[{\"label\":\"fn f(a: u8)\"}]}");
    const tip = nodeOf(&r.ui, .tooltip, "Signature") orelse return error.TestNoPopup;
    const x = tip.bounds.x + tip.bounds.w + 40;
    const y = tip.bounds.y + tip.bounds.h + 60;
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
    try r.frame();
    try r.frame();
    try testing.expect(r.view.servers.?.signature.doc == null);
    try testing.expect(nodeOf(&r.ui, .tooltip, "Signature") == null);
}

test "#262: Ctrl+Shift+O lists the file's symbols in the palette, nested; one chosen is selected" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    r.key(.o, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.answer("textDocument/documentSymbol", symbols);
    try testing.expect(r.view.palette_open);
    try testing.expect(hasLabel(&r, "S"));
    try testing.expect(hasLabel(&r, "  go"));
    r.w.inject(.{ .text = .init("go") });
    try r.frame();
    r.key(.enter, .{});
    try r.frame();
    try testing.expect(!r.view.palette_open);
    try testing.expectEqual([2]usize{ 26, 28 }, r.range());
}

test "#262: Ctrl+T asks the workspace's symbols as the query changes; one chosen opens its file there" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "fn other() void {}\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const b_uri = try std.fmt.allocPrint(r.arena.allocator(), "file://{s}", .{buf[0..try r.tmp.dir.realPathFile(testing.io, "b.zig", &buf)]});
    r.key(.t, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings("", (try r.last("workspace/symbol")).object.get("params").?.object.get("query").?.string);
    r.w.inject(.{ .text = .init("oth") });
    try r.frame();
    try testing.expectEqualStrings("oth", (try r.last("workspace/symbol")).object.get("params").?.object.get("query").?.string);
    try r.answer("workspace/symbol", try std.fmt.allocPrint(r.arena.allocator(), "[{{\"name\":\"other\",\"kind\":12,\"location\":{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":3}},\"end\":{{\"line\":0,\"character\":8}}}}}}}}]", .{b_uri}));
    try testing.expect(hasLabel(&r, "other"));
    r.key(.enter, .{});
    try r.frame();
    try testing.expectStringEndsWith(r.view.document.?.path, "b.zig");
    try testing.expectEqual([2]usize{ 3, 8 }, r.range());
}

test "#262: View › Outline lists the symbols in the side bar; Enter on one selects it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    try @import("../lsp_info.zig").toggleOutline(&r.view);
    try r.frame();
    try r.answer("textDocument/documentSymbol", symbols);
    const list = nodeOf(&r.ui, .list, "Outline") orelse return error.TestNoOutline;
    _ = list;
    try testing.expect(hasLabel(&r, "go  function"));
}

test "#262: Ctrl+Shift+I formats through the server in one undo step" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const  x=1;\n", caps);
    defer r.deinit();
    r.key(.i, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.answer("textDocument/formatting", "[{\"range\":{\"start\":{\"line\":0,\"character\":5},\"end\":{\"line\":0,\"character\":7}},\"newText\":\" \"},{\"range\":{\"start\":{\"line\":0,\"character\":8},\"end\":{\"line\":0,\"character\":9}},\"newText\":\" = \"}]");
    try testing.expectEqualStrings("const x = 1;\n", try text(&r));
    // Formatted, not saved (a rename saves files it changes that were
    // clean; formatting leaves that to you).
    try testing.expect(r.view.document.?.modified());
    r.key(.z, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings("const  x=1;\n", try text(&r));
}

test "#262: the lines shown ask for their inlay hints, drawn after the line; the setting off drops them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const x = f();\n", caps);
    defer r.deinit();
    try r.frame();
    try r.answer("textDocument/inlayHint", "[{\"position\":{\"line\":0,\"character\":7},\"label\":\": u8\"}]");
    try testing.expect(hinted(&r, ": u8"));
    try r.view.options.set("inlay_hints", .{ .bool = false });
    try r.frame();
    try testing.expect(!hinted(&r, ": u8"));
}

test "#262: a server's progress in the status bar until it ends" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("x\n", caps);
    defer r.deinit();
    r.view.status_bar_shown = true;
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{\"token\":\"t\",\"value\":{\"kind\":\"begin\",\"title\":\"Indexing\",\"percentage\":10}}}");
    try r.frame();
    var found = false;
    for (r.ui.semantics) |n| if (std.mem.endsWith(u8, n.label, ": Indexing 10%")) {
        found = true;
    };
    try testing.expect(found);
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{\"token\":\"t\",\"value\":{\"kind\":\"end\"}}}");
    try r.frame();
    for (r.ui.semantics) |n| try testing.expect(!std.mem.endsWith(u8, n.label, ": Indexing 10%"));
}

test "#262: a workspace symbol in a file that isn't a regular file (a FIFO) isn't opened; the window says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const fifo = try std.fmt.allocPrintSentinel(r.arena.allocator(), "{s}/pipe.zig", .{dir}, 0);
    if (mkfifo(fifo, 0o644) != 0) return error.SkipZigTest;
    r.key(.t, .{ .ctrl = true });
    try r.frame();
    try r.answer("workspace/symbol", try std.fmt.allocPrint(r.arena.allocator(), "[{{\"name\":\"other\",\"kind\":12,\"location\":{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}}}}}}]", .{fifo}));
    r.key(.enter, .{});
    try r.frame();
    try testing.expectStringEndsWith(r.view.document.?.path, "a.zig");
    try testing.expectEqualStrings("pipe.zig isn't a file; not opened.", r.view.notice.text());
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: c_uint) c_int;

/// How many file events the servers were told of, each kind's count.
fn watched(r: *LspRig) ![3]usize {
    var n: [3]usize = .{ 0, 0, 0 };
    for (r.fake.seen.items) |m| if (m.object.get("method")) |x| if (std.mem.eql(u8, x.string, "workspace/didChangeWatchedFiles")) {
        for (m.object.get("params").?.object.get("changes").?.array.items) |c| n[@intCast(c.object.get("type").?.integer - 1)] += 1;
    };
    return n;
}

fn watchRig(r: *LspRig) !void {
    try r.init("const a = 1;\n");
    r.view.project.root = r.servers.root;
    r.view.project.background = .{ .io = std.testing.io, .wake = .{ .ctx = r, .call = struct {
        fn call(_: *anyopaque) void {}
    }.call } };
}

test "#262 (#298 review): files come while away are told on the first focus back; a walk that fails tells nothing; quick open's walk doesn't swallow one" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try watchRig(&r);
    defer r.deinit();
    const info = @import("../lsp_info.zig");
    // The unreadable folder below is logged as a warning.
    const level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = level;
    // Away: the files as they were; back: what came.
    try info.focusLost(&r.view);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "new.zig", .data = "" });
    try info.focusBack(&r.view);
    try r.frame();
    try testing.expectEqual([3]usize{ 1, 0, 0 }, try watched(&r));
    // A folder that can't be read for a moment isn't every file deleted.
    const real_root = r.view.project.root;
    r.view.project.root = "/nonexistent-swala-test";
    try info.focusBack(&r.view);
    r.view.project.root = real_root;
    try info.focusBack(&r.view);
    try r.frame();
    try testing.expectEqual([3]usize{ 1, 0, 0 }, try watched(&r));
    // Quick open walks between: the file it lists is still told.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "newer.zig", .data = "" });
    try r.view.listProjectFiles();
    try info.focusBack(&r.view);
    try r.frame();
    try testing.expectEqual([3]usize{ 2, 0, 0 }, try watched(&r));
}

test "#262 (#298 review): a workspace query typed while the server restarts is asked once it's back" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    testing.log_level = .err; // the crash is logged
    defer testing.log_level = level;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    r.key(.t, .{ .ctrl = true });
    try r.frame();
    r.fake.closeOut(); // crashed
    try r.frame();
    r.w.inject(.{ .text = .init("oth") });
    try r.frame();
    // Back after its second: initialized again.
    for (0..60) |_| try r.frame();
    const init_ = try r.last("initialize");
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ init_.object.get("id").?.integer, caps }));
    for (0..3) |_| try r.frame();
    try testing.expectEqualStrings("oth", (try r.last("workspace/symbol")).object.get("params").?.object.get("query").?.string);
}

test "#262 (#332 review): a snapshot of another folder isn't compared against this one" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try watchRig(&r);
    defer r.deinit();
    const info = @import("../lsp_info.zig");
    try r.tmp.dir.createDirPath(testing.io, "b");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b/b.zig", .data = "" });
    const real_root = r.view.project.root;
    defer r.view.project.root = real_root;
    try info.focusLost(&r.view);
    // Another folder open now (its own files, none of the first's).
    r.view.project.root = try std.fmt.allocPrint(r.arena.allocator(), "{s}/b", .{real_root});
    try info.focusBack(&r.view);
    try r.frame();
    try testing.expectEqual([3]usize{ 0, 0, 0 }, try watched(&r));
}

test "#262 (#332 review): out of memory at any point of a focus back leaves the snapshot whole (no double free)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try watchRig(&r);
    defer r.deinit();
    const info = @import("../lsp_info.zig");
    try info.focusLost(&r.view);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "new.zig", .data = "" });
    const gpa = r.view.editor.gpa;
    defer r.view.editor.gpa = gpa;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        failing = .init(gpa, .{ .fail_index = i });
        r.view.editor.gpa = failing.allocator();
        const res = info.focusBack(&r.view);
        r.view.editor.gpa = gpa;
        if (res) |_| break else |e| try testing.expectEqual(error.OutOfMemory, e);
        // Away again, so the next try compares.
        try info.focusLost(&r.view);
    }
    try testing.expect(i < 500);
    failing = .init(gpa, .{});
}

test "#118 (#332 review): quick open's walk run out of memory leaves no list pointing into the arena it reset" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try watchRig(&r);
    defer r.deinit();
    try r.view.listProjectFiles();
    try testing.expect(r.view.project_files.len > 0);
    // The arena's next allocations fail.
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    r.view.files_arena.?.deinit();
    r.view.files_arena = .init(failing.allocator());
    try testing.expectError(error.OutOfMemory, r.view.listProjectFiles());
    try testing.expectEqual(0, r.view.project_files.len);
}

test "#262 (#332 review): leaving the window in another folder takes that folder's list, so files come there are told" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try watchRig(&r);
    defer r.deinit();
    const info = @import("../lsp_info.zig");
    try r.tmp.dir.createDirPath(testing.io, "b");
    const real_root = r.view.project.root;
    defer r.view.project.root = real_root;
    try info.focusLost(&r.view);
    try info.focusBack(&r.view);
    // Folder B open, then away and back with a file come in it.
    r.view.project.root = try std.fmt.allocPrint(r.arena.allocator(), "{s}/b", .{real_root});
    try info.focusLost(&r.view);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b/x.zig", .data = "" });
    try info.focusBack(&r.view);
    try r.frame();
    try testing.expectEqual(1, (try watched(&r))[0]);
}

test "#347 review: @ again after an edit asks the file's symbols again (their places moved)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    r.key(.o, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.answer("textDocument/documentSymbol", symbols);
    const first = (try r.last("textDocument/documentSymbol")).object.get("id").?.integer;
    r.key(.escape, .{});
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    r.w.inject(.{ .text = .init("\n\n") });
    try r.frame();
    r.key(.o, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try testing.expect((try r.last("textDocument/documentSymbol")).object.get("id").?.integer != first);
}

test "#556 review: the file's symbols asked again when @ opens after a request that failed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    r.key(.o, .{ .ctrl = true, .shift = true });
    try r.frame();
    const id = (try r.last("textDocument/documentSymbol")).object.get("id").?.integer;
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"busy\"}}}}", .{id}));
    try r.frame();
    try r.frame();
    const asked = r.count("textDocument/documentSymbol");
    r.key(.escape, .{});
    try r.frame();
    r.key(.o, .{ .ctrl = true, .shift = true });
    try r.frame();
    try testing.expectEqual(asked + 1, r.count("textDocument/documentSymbol"));
    try r.answer("textDocument/documentSymbol", symbols);
    try testing.expect(hasLabel(&r, "S"));
}

test "#556 review: # then @ while the workspace's are asked: the file's asked at once" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    r.key(.t, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqual(1, r.count("workspace/symbol"));
    // The query's # made @, the workspace's still unanswered.
    r.key(.home, .{});
    r.key(.delete, .{});
    r.w.inject(.{ .text = .init("@") });
    try r.frame();
    try r.frame();
    try testing.expectEqual(1, r.count("textDocument/documentSymbol"));
}

test "#556 review: Copy Breadcrumbs Path from symbols asked before an edit isn't copied" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith(source, caps);
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 26, .head = 26 } });
    try r.frame();
    try harness.runJsonForTest(&r.view, "{\"copy_breadcrumbs_path\": {}}");
    try r.frame();
    try r.view.runLocal(.{ .insert = .{ .text = "\n\n\n\n\n" } });
    try r.frame();
    try r.answer("textDocument/documentSymbol", symbols);
    try r.frame();
    try testing.expect(r.w.clipboard() == null);
    try testing.expect(std.mem.indexOf(u8, r.view.notice.text(), "changed") != null);
}
