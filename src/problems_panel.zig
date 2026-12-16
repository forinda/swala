// SPDX-License-Identifier: MIT

//! The problems panel (#46): every error, warning and info decoration
//! of the open files, from any source (language servers, agents), in a
//! list below the text (Ctrl+Shift+M): file, line and column, tone,
//! message, source. Enter or a click opens the file there. `problems`
//! (the command) lists the same as JSON.
// ponytail: rows are gathered every frame the panel shows, at most
// `max_rows`; a column is counted in code points up to `max_column`
// bytes into its line (further: the byte count).

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const lucide = zui.icons.lucide;
const Document = @import("Document.zig");
const Files = @import("files.zig").Files;
const decoration = @import("decorations.zig");
const position = @import("lsp/position.zig");
const Rope = @import("rope.zig").Rope;
const icons = @import("icons.zig");

/// At most this many rows.
pub const max_rows = 10_000;
const max_column = 1 << 20;

pub const ProblemsPanel = struct {
    open: bool = false,
    selected: usize = 0,
    /// Give the list the keys in its next build (it just opened).
    focus_list: bool = false,
    /// Give the text the keys back (it just closed): the view's to do.
    give_back: bool = false,
    /// The list's id, last built: Escape there closes the panel.
    list_id: zui.Id = .none,

    /// The panel's height in `f`: 0 when closed.
    pub fn height(p: *const ProblemsPanel, f: *const zui.Ui.Frame) f32 {
        if (!p.open) return 0;
        return @round(@min(f.height * 0.3, 240 * f.scale));
    }

    pub fn toggle(p: *ProblemsPanel) void {
        p.open = !p.open;
        p.focus_list = p.open;
        p.give_back = !p.open;
    }

    pub const Choice = struct { path: []const u8, start: usize, end: usize };

    /// Draws the panel over `rect`, listing `rows`; the row chosen
    /// (Enter or a press), if any.
    pub fn build(p: *ProblemsPanel, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, rows: []const Problem) !?Choice {
        const s = f.scale;
        const c = f.theme.colors;
        try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
        try @import("divider.zig").horizontal(f, rect.x, rect.y, rect.w);
        try f.beginNode(.{ .role = .group, .label = "Problems", .bounds = rect });
        defer f.endNode();
        const pad = @round(8 * s);
        const ch = w.controlHeight(f);
        var counts = [_]usize{ 0, 0, 0 };
        for (rows) |r| counts[rank(r.severity)] += 1;
        const title = try std.fmt.allocPrint(f.arena, "Problems: {d} {s}, {d} {s}, {d} {s}", .{
            counts[0], if (counts[0] == 1) "error" else "errors",
            counts[1], if (counts[1] == 1) "warning" else "warnings",
            counts[2], "info",
        });
        try w.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - 2 * pad), .h = ch }, title, .{ .color = c.text_muted, .size = f.theme.text.small });
        const list_rect: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y + ch, .w = rect.w, .h = @max(0, rect.h - ch) };
        p.selected = if (rows.len == 0) 0 else @min(p.selected, rows.len - 1);
        var sel = p.selected;
        // Named by its counts: a screen reader hears how many (the list
        // builds only the rows in view).
        var l = try w.beginList(f, @src(), list_rect, rows.len, &sel, .{ .label = title });
        p.list_id = l.id;
        if (p.focus_list) {
            f.focus(l.id);
            p.focus_list = false;
        }
        while (try l.next()) |r| {
            const row = rows[r.index];
            const inner: zui.DrawList.Rect = .{ .x = r.rect.x + pad, .y = r.rect.y, .w = @max(0, r.rect.w - 2 * pad), .h = r.rect.h };
            // The tone as a mark (3:1 on the row, selected or not); the
            // word in the row's text color (4.5:1 on any row).
            const isz = @round(16 * s);
            try w.icon(f, .{ .x = inner.x, .y = inner.y + @round((inner.h - isz) / 2), .w = isz, .h = isz }, switch (row.severity) {
                .@"error" => lucide.circle_x,
                .warning => lucide.triangle_alert,
                else => lucide.info,
            }, .{ .color = switch (row.severity) {
                .@"error" => c.invalid,
                .warning => c.warningColor(),
                else => c.accent,
            } });
            var after = isz + pad / 2;
            // Its file's icon (#103), muted, presentational.
            if (inner.w > 2 * after + isz) {
                try w.icon(f, .{ .x = inner.x + after, .y = inner.y + @round((inner.h - isz) / 2), .w = isz, .h = isz }, icons.file(std.fs.path.basename(row.path), false, false), .{ .color = c.text_muted });
                after += isz + pad / 2;
            }
            try w.label(f, .{ .x = inner.x + after, .y = inner.y, .w = @max(0, inner.w - after), .h = inner.h }, try row.text(f.arena), .{});
        }
        const res = try l.end();
        if (rows.len == 0) try w.label(f, .{ .x = list_rect.x + pad, .y = list_rect.y, .w = @max(0, list_rect.w - 2 * pad), .h = ch }, "No problems in the open files.", .{ .color = c.text_muted });
        p.selected = sel;
        const k = res.pressed orelse res.activated orelse return null;
        if (k >= rows.len) return null;
        return .{ .path = rows[k].path, .start = rows[k].start, .end = rows[k].end };
    }
};

/// A row's tone, as zui's info bar names them (no `question`s here).
pub const Severity = zui.widgets.Severity;

/// Errors first.
fn rank(s: Severity) usize {
    return switch (s) {
        .@"error" => 0,
        .warning => 1,
        else => 2,
    };
}

fn word(s: Severity) []const u8 {
    return switch (s) {
        .@"error" => "Error",
        .warning => "Warning",
        else => "Info",
    };
}

/// One row: a decoration with a tone the panel lists.
pub const Problem = struct {
    path: []const u8,
    /// Its file's text: the line and column are worked out from it only
    /// for the rows shown (`place`), not for every row every frame.
    text_of: *const Rope,
    severity: Severity,
    message: []const u8,
    source: []const u8,
    start: usize,
    end: usize,

    /// Its line from 1 and column in code points from 1.
    // ponytail: walks the line to `start` (up to `max_column` code
    // points, bytes past it), and lines from the file's start while
    // they're being counted: per row shown, not per row.
    pub fn place(r: Problem) struct { line: usize, column: usize } {
        const t = r.text_of;
        const p = position.of(t, r.start, .utf8);
        const line_start = r.start - p.character;
        var cols: usize = 0;
        if (p.character <= max_column) {
            var k = line_start;
            while (k < r.start) : (k += 1) cols += @intFromBool(t.byteAt(k) & 0xC0 != 0x80);
        } else cols = p.character;
        return .{ .line = @as(usize, p.line) + 1, .column = cols + 1 };
    }

    /// "src/a.zig:3:7  Error  expected ';' (lsp:zig)"
    pub fn text(r: Problem, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const at = r.place();
        return std.fmt.allocPrint(arena, "{s}:{d}:{d}  {s}  {s} ({s})", .{ r.path, at.line, at.column, word(r.severity), firstLine(r.message), r.source });
    }
};

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    return text[0..end];
}

/// The problems of `docs`, file by file in their order, each file's by
/// place, at most `max_rows`.
pub fn collect(arena: std.mem.Allocator, docs: []const *const Document) error{OutOfMemory}![]Problem {
    var out: std.ArrayList(Problem) = .empty;
    for (docs) |d| {
        const first = out.items.len;
        const text = &d.editor.buffer.text;
        for (d.editor.decorations.sets.items) |set| for (set.items) |it| {
            if (out.items.len >= max_rows) break;
            const sev: Severity = switch (it.tone) {
                .@"error" => .@"error",
                .warning => .warning,
                .info => .info,
                else => continue,
            };
            try out.append(arena, .{
                .path = d.path,
                .text_of = text,
                .severity = sev,
                .message = it.message,
                .source = set.source,
                .start = it.start,
                .end = it.end,
            });
        };
        std.mem.sort(Problem, out.items[first..], {}, struct {
            fn less(_: void, a: Problem, b: Problem) bool {
                return a.start < b.start or (a.start == b.start and rank(a.severity) < rank(b.severity));
            }
        }.less);
    }
    return out.items;
}

/// The documents to list: the open files, else the one shown.
pub fn docsOf(arena: std.mem.Allocator, files: ?*Files, shown: ?*Document) error{OutOfMemory}![]const *const Document {
    var out: std.ArrayList(*const Document) = .empty;
    if (files) |fs| {
        for (fs.list.items) |o| try out.append(arena, &o.doc);
    } else if (shown) |d| try out.append(arena, d);
    return out.items;
}

/// `rows` as JSON: `[{"path","line","column","severity","message","source"}]`.
pub fn json(arena: std.mem.Allocator, rows: []const Problem) error{OutOfMemory}![]const u8 {
    const Out = struct { path: []const u8, line: usize, column: usize, severity: []const u8, message: []const u8, source: []const u8 };
    const list = try arena.alloc(Out, rows.len);
    for (rows, list) |r, *o| o.* = .{ .path = r.path, .line = r.place().line, .column = r.place().column, .severity = @tagName(r.severity), .message = r.message, .source = r.source };
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(list, .{})});
}

const testing = std.testing;

test "problems: a row's file icon after its tone's, in the muted text color; the row read by its text (#103)" {
    var font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    ui.faces = &faces;
    var text = try Rope.init(testing.allocator, "x;\n");
    defer text.deinit();
    const rows = [_]Problem{.{ .path = "src/a.zig", .text_of = &text, .severity = .@"error", .message = "m", .source = "s", .start = 0, .end = 1 }};
    var p: ProblemsPanel = .{ .open = true };
    var f = try ui.begin(600, 200, 1);
    _ = try p.build(&f, .{ .x = 0, .y = 0, .w = 600, .h = 200 }, &rows);
    try f.end();
    const row = for (f.semantics.nodes.items) |n| {
        if (n.role == .label and std.mem.startsWith(u8, n.label, "src/a.zig:1:1")) break n;
    } else return error.TestNoRow;
    var icon = false;
    for (f.list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, f.theme.colors.text_muted)) {
        const t = cmd.path.transform;
        if (t.e >= row.bounds.x - 24 and t.e < row.bounds.x and t.f >= row.bounds.y and t.f < row.bounds.y + row.bounds.h) icon = true;
    };
    try testing.expect(icon);
}

test "problems: errors, warnings and infos of every source, by place; columns in code points; hints and highlights left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Document = undefined;
    d.editor = try @import("Editor.zig").init(testing.allocator, "ab\nxé y\n");
    defer d.editor.deinit();
    d.path = "a.zig";
    const b = &d.editor.buffer;
    try d.editor.decorations.set(b, "lsp:zig", &.{
        .{ .from = 7, .to = 8, .tone = .warning, .message = "w\nmore" }, // kept on one line
        .{ .from = 0, .to = 1, .tone = .hint, .message = "h" },
    });
    try d.editor.decorations.set(b, "agent", &.{
        .{ .from = 1, .to = 2, .tone = .@"error", .message = "e" },
        .{ .from = 3, .to = 4, .tone = .highlight },
    });
    const rows = try collect(arena.allocator(), &.{&d});
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(.@"error", rows[0].severity);
    try testing.expectEqual([2]usize{ 1, 2 }, [2]usize{ rows[0].place().line, rows[0].place().column });
    try testing.expectEqual([2]usize{ 2, 4 }, [2]usize{ rows[1].place().line, rows[1].place().column }); // "xé " is 3 code points
    try testing.expectEqualStrings("a.zig:2:4  Warning  w more (lsp:zig)", try rows[1].text(arena.allocator()));
    try testing.expectEqualStrings(
        \\[{"path":"a.zig","line":1,"column":2,"severity":"error","message":"e","source":"agent"},{"path":"a.zig","line":2,"column":4,"severity":"warning","message":"w more","source":"lsp:zig"}]
    , try json(arena.allocator(), rows));
}
