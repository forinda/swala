// SPDX-License-Identifier: MIT

//! The notebook view (#320, #322): an `.ipynb` shown as cells, a list
//! screen readers read; VS Code's keys; what's typed in a cell written
//! into the file's text (its bytes elsewhere kept) and undone by its
//! author; a damaged file said; outputs shown; the seam running cells
//! plugs into (#321).

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const nbv = @import("../notebook_view.zig");
const nbm = @import("../../notebook.zig");
const nbv_outputs = @import("../notebook_outputs.zig");
const Buffer = @import("../../Buffer.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;

const fixture = @embedFile("../../testdata/notebook/outputs.ipynb");

/// `name` with `text` in the fixture, shown.
fn setUp(h: *Harness, p: *harness.ProjectFixture, path_buf: []u8, name: []const u8, text: []const u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/{s}", .{ h.view.project.root, name })));
    try h.w.resize(800, 900, 1);
    try h.frame();
    try h.frame();
}

fn docText(h: *Harness) ![]u8 {
    return h.view.document.?.editor.text(std.testing.allocator);
}

fn page(h: *Harness) *nbv.Page {
    return nbv.pageOf(&h.view).?;
}

fn typeText(h: *Harness, t: []const u8) !void {
    h.w.inject(.{ .text = .init(t) });
    try h.frame();
}

test "notebook view (#320): an .ipynb shows as a list of cells read by screen readers; Markdown drawn; the text hidden" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    _ = nodeOf(&h.ui, .list, "Cells: 6") orelse return error.TestNoList;
    _ = nodeOf(&h.ui, .list_item, "Markdown cell 1") orelse return error.TestNoMarkdownCell;
    const code = nodeOf(&h.ui, .list_item, "Code cell 2") orelse return error.TestNoCodeCell;
    _ = code;
    _ = nodeOf(&h.ui, .list_item, "Raw cell 5") orelse return error.TestNoRawCell;
    // The first Markdown cell drawn, not edited: its heading.
    _ = nodeWith(&h.ui, .label, "Outputs") orelse return error.TestMarkdownNotDrawn;
    // The code cell's editor holds its source.
    const area = nodeOf(&h.ui, .text_input, "Code cell 2") orelse return error.TestNoEditor;
    try std.testing.expect(std.mem.startsWith(u8, area.value, "print('\\x1b[31mred"));
    // Typing with the list's keys types nothing into the JSON.
    const before = try docText(&h);
    defer std.testing.allocator.free(before);
    try typeText(&h, "q");
    const after = try docText(&h);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "notebook view (#320): B adds a code cell below and edits it; typing goes into the file's text as that cell's source; Ctrl+Z undoes it; Escape and D D delete it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{});
    try h.frame();
    try h.frame();
    const pg = page(&h);
    try std.testing.expectEqual(1, pg.selected);
    try std.testing.expect(pg.editing);
    _ = nodeOf(&h.ui, .list_item, "Code cell 2") orelse return error.TestNoNewCell;
    _ = nodeOf(&h.ui, .list, "Cells: 7") orelse return error.TestNotCounted;
    try typeText(&h, "x = 41");
    {
        const t = try docText(&h);
        defer std.testing.allocator.free(t);
        var d: nbm.Damage = .{};
        var nb = try nbm.Notebook.parse(std.testing.allocator, t, &d);
        defer nb.deinit();
        const src = try nb.cells.items[1].text(std.testing.allocator);
        defer std.testing.allocator.free(src);
        try std.testing.expectEqualStrings("x = 41", src);
        try std.testing.expectEqual(8, nb.cells.items[1].id.len);
        // The cells around it as they were.
        try std.testing.expectEqualStrings("md-1", nb.cells.items[0].id);
        try std.testing.expectEqualStrings("code-1", nb.cells.items[2].id);
    }
    try std.testing.expect(h.view.document.?.modified());
    // Ctrl+Z in the cell: its buffer's undo, the file's text follows.
    h.key(.z, .{ .ctrl = true });
    try h.frame();
    {
        const c = pg.nb.?.cells.items[1];
        try std.testing.expectEqual(0, c.buffer.len());
        const t = try docText(&h);
        defer std.testing.allocator.free(t);
        try std.testing.expect(std.mem.indexOf(u8, t, "x = 41") == null);
    }
    // Escape: the list has the keys; D D deletes the cell.
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!pg.editing);
    h.key(.d, .{});
    h.key(.d, .{});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list, "Cells: 6") orelse return error.TestNotDeleted;
    {
        const t = try docText(&h);
        defer std.testing.allocator.free(t);
        try std.testing.expectEqualStrings(fixture, t);
    }
    // Ctrl+Z on the list: the deletion undone.
    h.key(.z, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list, "Cells: 7") orelse return error.TestNotUndone;
}

test "notebook view (#320): Up and Down select, A adds above, M and Y retype, Alt+Down moves; saved, the file is a notebook nbformat reads" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const pg = page(&h);
    h.key(.down, .{});
    h.key(.down, .{});
    try h.frame();
    try std.testing.expectEqual(2, pg.selected);
    h.key(.up, .{});
    try h.frame();
    try std.testing.expectEqual(1, pg.selected);
    h.key(.m, .{}); // code-1 to Markdown
    try h.frame();
    try std.testing.expectEqual(nbm.Kind.markdown, pg.nb.?.cells.items[1].kind);
    _ = nodeOf(&h.ui, .list_item, "Markdown cell 2") orelse return error.TestNotRetyped;
    h.key(.y, .{}); // and back: its outputs gone
    try h.frame();
    try std.testing.expectEqual(nbm.Kind.code, pg.nb.?.cells.items[1].kind);
    try std.testing.expectEqual(0, pg.nb.?.cells.items[1].outputs.items.len);
    h.key(.down, .{ .alt = true });
    try h.frame();
    try std.testing.expectEqual(2, pg.selected);
    try std.testing.expectEqualStrings("code-1", pg.nb.?.cells.items[2].id);
    h.key(.escape, .{});
    h.key(.a, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, pg.selected);
    try std.testing.expectEqual(7, pg.nb.?.cells.items.len);
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.document.?.modified());
    const saved = try p.read("nb.ipynb");
    defer std.testing.allocator.free(saved);
    var d: nbm.Damage = .{};
    var nb = try nbm.Notebook.parse(std.testing.allocator, saved, &d);
    defer nb.deinit();
    try std.testing.expectEqual(7, nb.cells.items.len);
    // The notebook's own metadata, kept byte for byte.
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"custom\": {\n   \"keep\": [\n    \"me\",\n    1,\n    true\n   ]\n  }") != null);
}

test "notebook view (#320): Shift+Enter with no kernel says so and goes on, past the last a new cell; a runner (#321's seam) runs the cell and its output is written" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const pg = page(&h);
    h.key(.down, .{});
    h.key(.enter, .{ .shift = true });
    try h.frame();
    try std.testing.expect(h.view.notice.revealed);
    try std.testing.expectEqual(2, pg.selected);
    // Past the last cell: a new one.
    h.key(.end, .{});
    try h.frame();
    h.key(.enter, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(7, pg.nb.?.cells.items.len);
    try std.testing.expectEqual(6, pg.selected);
    // A kernel's client: queued, then outputs and a count.
    const Fake = struct {
        asked: usize = 0,
        fn run(ctx: *anyopaque, pp: *nbv.Page, i: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.asked += 1;
            const nb = &pp.nb.?;
            std.debug.assert(nb.cells.items[i].run == .queued);
            nb.clearOutputs(i);
            nb.appendStream(i, "stdout", "ran\n") catch unreachable;
            nb.setExecutionCount(i, 5);
            nb.cells.items[i].run = .idle;
        }
    };
    var fake: Fake = .{};
    h.view.notebook_runner = .{ .ctx = &fake, .run = Fake.run };
    defer h.view.notebook_runner = null;
    h.key(.home, .{});
    h.key(.down, .{});
    h.key(.enter, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, fake.asked);
    const t = try docText(&h);
    defer std.testing.allocator.free(t);
    var d: nbm.Damage = .{};
    var nb = try nbm.Notebook.parse(std.testing.allocator, t, &d);
    defer nb.deinit();
    try std.testing.expectEqual(5, nb.cells.items[1].execution_count.?);
    try std.testing.expectEqualStrings("ran\n", nb.cells.items[1].outputs.items[0].text);
    _ = nodeOf(&h.ui, .document, "Output 1 of cell 2: stdout") orelse return error.TestNoOutput;
}

test "notebook view (#320): commands for agents: cells read as JSON, a source set as the agent's edit (its undo the agent's), cells selected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commands = @import("../../commands.zig");
    const agent: Buffer.Author = 7;
    const json = (try commands.run(&h.view, a, agent, "notebook_cells", null)).?;
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const cells = v.object.get("cells").?.array.items;
    try std.testing.expectEqual(6, cells.len);
    try std.testing.expectEqualStrings("code", cells[1].object.get("kind").?.string);
    try std.testing.expectEqualStrings("stream", cells[1].object.get("outputs").?.array.items[0].object.get("kind").?.string);
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"index\": 2, \"text\": \"2 / 1\"}", .{});
    _ = try commands.run(&h.view, a, agent, "notebook_set_source", args);
    const pg = page(&h);
    const c = pg.nb.?.cells.items[2];
    // The agent's, not the person's: undone by the agent alone.
    try std.testing.expect(!try c.buffer.undo(Buffer.local));
    try std.testing.expect(try c.buffer.undo(agent));
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, agent, "notebook_select_cell", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"index\": 99}", .{})));
    _ = try commands.run(&h.view, a, agent, "notebook_select_cell", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"index\": 4}", .{}));
    try std.testing.expectEqual(4, pg.selected);
    // Show JSON: the text, then the cells again.
    _ = try commands.run(&h.view, a, Buffer.local, "notebook_toggle_json", null);
    try h.frame();
    try std.testing.expect(!nbv.shown(&h.view));
    _ = try commands.run(&h.view, a, Buffer.local, "notebook_toggle_json", null);
    try h.frame();
    _ = nodeOf(&h.ui, .list, "Cells: 6") orelse return error.TestNotBack;
}

test "notebook view (#320): a damaged notebook is said in words, its JSON a button away" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "bad.ipynb", "{\"nbformat\": 4, \"cells\": [{\"cell_type\": \"code\"}]}");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    _ = nodeOf(&h.ui, .region, "bad.ipynb: not read as a notebook") orelse return error.TestNotSaid;
    _ = nodeOf(&h.ui, .label, "Cell 1 has no source.") orelse return error.TestNoReason;
    h.clickNode(.button, "Show JSON");
    try h.frame();
    try h.frame();
    try std.testing.expect(!nbv.shown(&h.view));
}

test "notebook view (#320): a cell deleted and another added (its memory likely the old one's) edits its own text; an undone delete edits too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const pg = page(&h);
    // Each round: the selected code cell edited (its mirror made), then
    // deleted, then a new one added and typed into.
    for (0..4) |_| {
        h.key(.enter, .{});
        try h.frame();
        try typeText(&h, "old");
        h.key(.escape, .{});
        try h.frame();
        h.key(.d, .{});
        h.key(.d, .{});
        try h.frame();
        // The deleted cell's view gone with it: none is left to be
        // found by a cell made later.
        try std.testing.expect(pg.views.count() <= pg.nb.?.cells.items.len);
        h.key(.a, .{});
        try h.frame();
        try h.frame();
        try typeText(&h, "new");
        const src = try pg.nb.?.cells.items[pg.selected].text(std.testing.allocator);
        defer std.testing.allocator.free(src);
        try std.testing.expectEqualStrings("new", src);
        h.key(.escape, .{});
        try h.frame();
    }
    // A delete undone on the list: the cell back, and edited.
    h.key(.d, .{});
    h.key(.d, .{});
    try h.frame();
    h.key(.z, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try typeText(&h, "!");
    const src = try pg.nb.?.cells.items[pg.selected].text(std.testing.allocator);
    defer std.testing.allocator.free(src);
    try std.testing.expectEqualStrings("!new", src);
}

fn glyphIn(cmds: []const zui.DrawList.Command, c: zui.Color) bool {
    for (cmds) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, c)) return true;
    return false;
}

test "notebook outputs (#322): streams, tracebacks, results and HTML read as text without escapes; ANSI colors drawn, raised; PNG and SVG images shown" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const out = nodeOf(&h.ui, .document, "Output 1 of cell 2: stdout") orelse return error.TestNoStdout;
    try std.testing.expectEqualStrings("red and bold green plain\n", out.value);
    const err = nodeOf(&h.ui, .document, "Output 2 of cell 2: stderr") orelse return error.TestNoStderr;
    try std.testing.expectEqualStrings("oops\n", err.value);
    const tb = nodeOf(&h.ui, .document, "Output 1 of cell 3: error") orelse return error.TestNoTraceback;
    try std.testing.expect(std.mem.endsWith(u8, tb.value, "ZeroDivisionError: division by zero"));
    try std.testing.expect(std.mem.indexOfScalar(u8, tb.value, 0x1b) == null);
    _ = nodeOf(&h.ui, .image, "Output 1 of cell 4: display: <Figure size 4x3>") orelse return error.TestNoPng;
    _ = nodeOf(&h.ui, .image, "Output 2 of cell 4: display: <svg>") orelse return error.TestNoSvg;
    const html = nodeOf(&h.ui, .document, "Output 3 of cell 4: result") orelse return error.TestNoHtml;
    try std.testing.expectEqualStrings("Bold('bold')", html.value);
    const widget = nodeOf(&h.ui, .document, "Output 4 of cell 4: display") orelse return error.TestNoWidget;
    try std.testing.expectEqualStrings("Widget", widget.value);
    // Red as the terminal's red for this theme, raised to 4.5:1.
    var f = try h.ui.begin(800, 900, 1);
    try h.view.build(&f);
    defer f.end() catch {};
    const cmds = f.list.commands.items;
    const term = @import("../../terminal/colors.zig").forUi(&zui.Theme.dark);
    const red = @import("../../theme.zig").raised(term.ansi[1], zui.Theme.dark.colors.background, 4.5);
    try std.testing.expect(glyphIn(cmds, red));
    var images: usize = 0;
    for (cmds) |cmd| if (cmd == .image) {
        images += 1;
    };
    try std.testing.expect(images >= 1);
}

test "notebook outputs (#322): an image that isn't one, or too large, said in words; a long output cut at max_lines and said" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    // A PNG header claiming 100000 × 100000.
    var png: [33]u8 = undefined;
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    @memcpy(png[8..16], "\x00\x00\x00\x0dIHDR");
    std.mem.writeInt(u32, png[16..20], 100000, .big);
    std.mem.writeInt(u32, png[20..24], 100000, .big);
    @memset(png[24..], 0);
    var b64: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&b64, &png);
    try text.print(a, "{{\"nbformat\": 4, \"nbformat_minor\": 2, \"metadata\": {{}}, \"cells\": [{{\"cell_type\": \"code\", \"metadata\": {{}}, \"execution_count\": 1, \"source\": \"x\", \"outputs\": [" ++
        "{{\"output_type\": \"display_data\", \"metadata\": {{}}, \"data\": {{\"image/png\": \"AAAA\"}}}}," ++
        "{{\"output_type\": \"display_data\", \"metadata\": {{}}, \"data\": {{\"image/png\": \"{s}\"}}}}," ++
        "{{\"output_type\": \"display_data\", \"metadata\": {{}}, \"data\": {{\"image/jpeg\": \"/9j/AAAA\"}}}}," ++
        "{{\"output_type\": \"stream\", \"name\": \"stdout\", \"text\": \"", .{&b64});
    for (0..nbv_outputs.max_lines + 10) |i| try text.print(a, "{d}\\n", .{i});
    try text.appendSlice(a, "\"}]}]}");
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "img.ipynb", text.items);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const bad = nodeOf(&h.ui, .document, "Output 1 of cell 1: display") orelse return error.TestNoBad;
    try std.testing.expectEqualStrings("(an image that couldn't be read)", bad.value);
    const big = nodeOf(&h.ui, .document, "Output 2 of cell 1: display") orelse return error.TestNoBig;
    try std.testing.expectEqualStrings("(an image too large to show)", big.value);
    const jpeg = nodeOf(&h.ui, .document, "Output 3 of cell 1: display") orelse return error.TestNoJpeg;
    try std.testing.expectEqualStrings("(an image that couldn't be read)", jpeg.value);
    // The long stream: its node there; the page laid out to its height
    // with max_lines and one more saying the rest.
    const s = nodeOf(&h.ui, .document, "Output 4 of cell 1: stdout") orelse return error.TestNoStream;
    try std.testing.expect(std.mem.startsWith(u8, s.value, "0\n1\n2\n"));
    const row = s.bounds.h / @as(f32, nbv_outputs.max_lines + 1);
    try std.testing.expect(row > 5 and row < 40);
}

test "golden (#322): a notebook's cells and outputs, the code cell selected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.follow_system = false;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "nb.ipynb", fixture);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(640, 720, 1);
    h.key(.down, .{});
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/notebook_dark.png");
}
