// SPDX-License-Identifier: MIT

//! Project search and replace, and showing another editor in the view. (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../../Editor.zig");
const harness = @import("../test_harness.zig");
const Buffer = Editor.Buffer;
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const expectContents = harness.expectContents;
const findCount = harness.findCount;
const nodeOf = harness.nodeOf;

test "Ctrl+Shift+F searches the project; Enter opens the selected match" {
    var h: Harness = undefined;
    try h.init("0123456789");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expect(h.view.project.open);
    try ProjectFixture.settle(&h);
    try std.testing.expectEqual(2, h.view.project.results.items.len);
    try std.testing.expectEqualStrings("a.txt", h.view.project.results.items[0].path); // sorted by path
    try expectContents(&h, "0123456789"); // nothing typed into the text
    h.key(.down, .{}); // a.txt's match to src/b.zig's
    h.key(.enter, .{});
    try h.frame();
    // Under the searched folder, as the working folder sees it.
    var want: [160]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/src/b.zig", .{h.view.project.root}), p.opened.items);
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0)); // "cat" in "const cat"
    // Escape: the panel closes, the keys are the text's.
    h.key(.f, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.project.open);
    // Hidden, not stopped (#369): its results there when shown again.
    try std.testing.expect(h.view.project.search != null);
    try std.testing.expect(!h.view.project.open);
    try std.testing.expectEqualStrings("678", h.view.project.query.items); // reopened on the selected match: it's the query
}

test "project search: its options are toggle buttons named in words, pressed when on; one match in one file says so" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("const cat") }); // in src/b.zig only
    try h.frame();
    try ProjectFixture.settle(&h);
    _ = nodeOf(&h.ui, .tab_panel, "Search") orelse return error.TestUnnamedPanel;
    _ = nodeOf(&h.ui, .label, "1 match in 1 file") orelse return error.TestPlural;
    for ([_][]const u8{ "Match Case", "Match Whole Word", "Use Regular Expression" }) |name| {
        const n = nodeOf(&h.ui, .toggle_button, name) orelse return error.TestNoToggle;
        try std.testing.expect(!n.state.pressed);
    }
    const n = nodeOf(&h.ui, .toggle_button, "Match Case").?;
    h.click(.{ .x = n.bounds.x + n.bounds.w / 2, .y = n.bounds.y + n.bounds.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.project.case_sensitive);
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Match Case").?.state.pressed);
}

test "project search: a file's row starts with its file's icon, in the muted text color; its name is the row's (#103)" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("const cat") }); // in src/b.zig only
    try h.frame();
    try ProjectFixture.settle(&h);
    // A window tall enough for the results.
    var f = try h.ui.begin(800, 600, 1);
    try h.view.build(&f);
    try f.end();
    const row = for (f.semantics.nodes.items) |n| {
        if (n.role == .label and std.mem.eql(u8, n.label, "src/b.zig  (1)")) break n;
    } else return error.TestNoFileRow;
    // Its icon: a path in the muted text color, placed left of the
    // name in the row (an icon's grid placed by its transform).
    var icon = false;
    for (f.list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, f.theme.colors.text_muted)) {
        const t = cmd.path.transform;
        if (t.e >= row.bounds.x - 24 and t.e < row.bounds.x and t.f >= row.bounds.y and t.f < row.bounds.y + row.bounds.h) icon = true;
    };
    try std.testing.expect(icon);
}

test "a folder in the files field (src/) searches the files under it" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\", \"files\": \"src/\"}", .{});
    _ = try @import("../../commands.zig").run(&h.view, a, Buffer.local, "search_project", args);
    try ProjectFixture.settle(&h);
    const json = (try @import("../../commands.zig").run(&h.view, a, Buffer.local, "project_results", null)).?;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const ms = r.object.get("matches").?.array.items;
    try std.testing.expectEqual(1, ms.len);
    try std.testing.expectEqualStrings("src/b.zig", ms[0].object.get("path").?.string);
}

test "search_project and project_results: the same search for agents, as JSON" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"c.t\", \"regex\": true, \"files\": \"*.zig\"}", .{});
    _ = try @import("../../commands.zig").run(&h.view, a, Buffer.local, "search_project", args);
    try ProjectFixture.settle(&h);
    const json = (try @import("../../commands.zig").run(&h.view, a, Buffer.local, "project_results", null)).?;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try std.testing.expect(r.object.get("done").?.bool);
    const ms = r.object.get("matches").?.array.items;
    try std.testing.expectEqual(1, ms.len);
    try std.testing.expectEqualStrings("src/b.zig", ms[0].object.get("path").?.string);
    try std.testing.expectEqual(1, ms[0].object.get("line").?.integer); // from 1
    try std.testing.expectEqual(7, ms[0].object.get("column").?.integer);
    try std.testing.expectEqualStrings("const cat = 1;", ms[0].object.get("text").?.string);
}

test "show puts another editor in the view: its text, its selections" {
    var h: Harness = undefined;
    try h.init("first file\nline two");
    defer h.deinit();
    h.key(.end, .{ .ctrl = true });
    try h.frame();
    var other = try Editor.init(std.testing.allocator, "second");
    defer other.deinit();
    try h.view.show(&other, null, null);
    try h.frame();
    try expectContents(&h, "second");
    try std.testing.expectEqual(1, h.view.lines.count());
    try std.testing.expectEqual(.{ 0, 0 }, h.range(0)); // its own caret, not the first file's
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xsecond");
}

test "an open find bar searches the editor show puts in the view" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count (a narrow bar leaves it out)
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 1", findCount(&h.ui));
    var other = try Editor.init(std.testing.allocator, "cat cat cat");
    defer other.deinit();
    try h.view.show(&other, null, null);
    try h.frame();
    try std.testing.expectEqualStrings("1 of 3", findCount(&h.ui));
}

test "a paste still being read when another editor is shown goes nowhere" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    var other = try Editor.init(std.testing.allocator, "other");
    defer other.deinit();
    try h.view.show(&other, null, null);
    h.w.releasePaste();
    try h.frame();
    try expectContents(&h, "other");
}

test "Ctrl+Alt+Enter in the panel replaces every match it lists; each row previews its change first" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try ProjectFixture.settle(&h);
    try h.view.project.with.appendSlice(std.testing.allocator, "lion");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const row = (try h.view.project.rowText(arena.allocator(), 1)).?; // a.txt's match
    try std.testing.expectEqualStrings("2: two catlion", row.text);
    try std.testing.expectEqualStrings("cat", row.text[row.old.start..row.old.end]);
    try std.testing.expectEqualStrings("lion", row.text[row.new.start..row.new.end]);
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    const a = try p.read("a.txt");
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("one\ntwo lion\n", a);
    const b = try p.read("src/b.zig");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("const lion = 1;\n", b);
    try std.testing.expectEqualStrings("Replaced 2 matches in 2 files", h.view.project.note);
}

test "replace_project: the same for agents, after the search is done" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("../../commands.zig").run;
    const parse = struct {
        fn f(al: std.mem.Allocator, json: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, json, .{});
        }
    }.f;
    // Nothing searched yet.
    try std.testing.expectError(error.BadArguments, run(&h.view, a, Buffer.local, "replace_project", try parse(a, "{\"with\": \"x\"}")));
    try p.withFiles(&h);
    _ = try run(&h.view, a, Buffer.local, "search_project", try parse(a, "{\"query\": \"cat\"}"));
    try ProjectFixture.settle(&h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed cat\n" }); // since the search
    const json = (try run(&h.view, a, Buffer.local, "replace_project", try parse(a, "{\"with\": \"dog\"}"))).?;
    try std.testing.expectEqualStrings("{\"files\":1,\"replaced\":1,\"refused\":[\"a.txt\"],\"unsaved\":[],\"unlisted\":0}", json);
    const b = try p.read("src/b.zig");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("const dog = 1;\n", b);
}

test "frames keep coming while a search over a big tree runs; results stream in" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.tmp.dir.createDirPath(std.testing.io, "big");
    for (0..2000) |i| {
        var name: [32]u8 = undefined;
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "big/f{d}.txt", .{i}), .data = "a cat here\n" });
    }
    var hold: std.atomic.Value(bool) = .init(true);
    h.view.project.hold = &hold;
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    // The workers wait: every frame still returns, the search not done.
    for (0..5) |_| try h.frame();
    try std.testing.expect(!h.view.project.progress.done);
    hold.store(false, .monotonic);
    try ProjectFixture.settle(&h);
    var n: usize = 0;
    for (h.view.project.results.items) |fm| n += fm.matches.len;
    try std.testing.expectEqual(2002, n); // big/ and the fixture's two
}

test "replace_project edits as the agent that ran it: its undo, not yours" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("../../commands.zig").run;
    const agent: Buffer.Author = 7;
    _ = try run(&h.view, a, agent, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\"}", .{}));
    try ProjectFixture.settle(&h);
    _ = try run(&h.view, a, agent, "replace_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"with\": \"dog\"}", .{}));
    var path: [160]u8 = undefined;
    const b = p.files.?.find(try std.fmt.bufPrint(&path, "{s}/src/b.zig", .{h.view.project.root})).?;
    const e = &b.doc.editor;
    try e.run(Buffer.local, .{ .undo = .{} }); // yours: nothing of yours to undo
    try std.testing.expectEqualStrings("const dog = 1;\n", try e.text(a));
    try e.run(agent, .{ .undo = .{} });
    try std.testing.expectEqualStrings("const cat = 1;\n", try e.text(a));
}

test "replace_project says how many matches past the cap weren't replaced" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.view.project.max_matches = 1;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("../../commands.zig").run;
    _ = try run(&h.view, a, Buffer.local, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\"}", .{}));
    try ProjectFixture.settle(&h);
    const json = (try run(&h.view, a, Buffer.local, "replace_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"with\": \"dog\"}", .{}))).?;
    try std.testing.expectEqualStrings("{\"files\":1,\"replaced\":1,\"refused\":[],\"unsaved\":[],\"unlisted\":1}", json);
    try std.testing.expectEqualStrings("Replaced 1 match in 1 file; 1 past the limit not replaced", h.view.project.note);
}

test "search_project with arguments it doesn't take changes nothing" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("../../commands.zig").run;
    try std.testing.expectError(error.BadArguments, run(&h.view, a, Buffer.local, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"q\", \"regex\": true, \"colour\": 1}", .{})));
    try std.testing.expect(!h.view.project.regex);
    try std.testing.expectEqual(0, h.view.project.query.items.len);
}

test "Ctrl+Shift+F again: a one-line selection is the query, else the old query is selected" {
    var h: Harness = undefined;
    try h.init("0123456789");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("dog") });
    try h.frame();
    try std.testing.expectEqualStrings("dog", h.view.project.query.items); // typed over, not after
    h.key(.escape, .{});
    try h.frame();
    h.key(.right, .{ .shift = true });
    h.key(.right, .{ .shift = true });
    h.key(.f, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("01", h.view.project.query.items);
}
