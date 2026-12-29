// SPDX-License-Identifier: MIT

//! The problems panel (#46): every error, warning and info decoration
//! of the open files, from any source (language servers, agents), in a
//! list below the text (Ctrl+Shift+M): file, line and column, tone,
//! message, source. Enter or a click opens the file there. `problems`
//! (the command) lists the same as JSON. Its second list (#261): the
//! places a language server's find references named, by file and line,
//! switched to with tabs at its title row's start. Its third
//! (#361): Output, what swala and the programs it runs said
//! (`output.zig`'s channels), one channel at a time.
// ponytail: rows are gathered every frame the panel shows, at most
// `max_rows`; a column is counted in code points up to `max_column`
// bytes into its line (further: the byte count). Output's channel is
// copied and split into lines each frame it shows (at most
// `output.max_bytes`); the wheel and the scrollbar move it, not keys.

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
const Reference = @import("lsp/Servers.zig").Reference;
const output = @import("output.zig");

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
    /// Which list it shows (#261).
    tab: Tab = .problems,
    ref_selected: usize = 0,
    /// Output's channel shown (#361), by its place among them.
    out_channel: usize = 0,
    /// A channel asked for by name (`showOutput`), found next build.
    want_buf: [output.max_name]u8 = undefined,
    want_len: usize = 0,
    /// Output's view at its end last frame: kept there as lines come.
    out_follow: bool = true,
    /// The Debug Console's tab listed (#327: a session started this
    /// run), set by the view each frame; its view kept at its end.
    has_console: bool = false,
    console_follow: bool = true,
    /// Output's and the Debug Console's filters (#491), their fields in
    /// the view's allocator (`build`'s `gpa`; freed by the view).
    out_filter: LineFilter = .{},
    console_filter: LineFilter = .{},

    pub const Tab = enum { problems, references, output, debug_console };

    /// Opens on Output (#361), on the channel `name` when given.
    pub fn showOutput(p: *ProblemsPanel, name: ?[]const u8) void {
        p.open = true;
        p.tab = .output;
        p.focus_list = true;
        p.out_follow = true;
        if (name) |n| {
            p.want_len = @min(n.len, p.want_buf.len);
            @memcpy(p.want_buf[0..p.want_len], n[0..p.want_len]);
        }
    }

    /// Opens on the Debug Console (#327).
    pub fn showConsole(p: *ProblemsPanel) void {
        p.open = true;
        p.has_console = true;
        p.tab = .debug_console;
        p.focus_list = true;
        p.console_follow = true;
    }

    /// Opens on the references found (`find_references` answered).
    pub fn showReferences(p: *ProblemsPanel) void {
        p.open = true;
        p.tab = .references;
        p.ref_selected = 0;
        p.focus_list = true;
    }

    /// A channel asked for by name (`showOutput`), chosen.
    fn pickWanted(p: *ProblemsPanel, names: []const []const u8) void {
        if (p.want_len == 0) return;
        const want = p.want_buf[0..p.want_len];
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, want)) {
            p.out_channel = i;
        };
        p.want_len = 0;
    }

    /// "Copied 3 lines of swala" ("Nothing to copy" for none).
    pub fn copiedText(gpa: std.mem.Allocator, text: []const u8, what: []const u8) ![]const u8 {
        if (text.len == 0) return "Nothing to copy";
        var lines = std.mem.count(u8, text, "\n");
        if (text[text.len - 1] != '\n') lines += 1;
        return std.fmt.allocPrint(gpa, "Copied {d} line{s} of {s}", .{ lines, if (lines == 1) "" else "s", what });
    }

    /// What a copy of `text` from `what` did, in words: copied (and how
    /// much), only into swala, or not at all (#606 review: zui's `copy`
    /// says where it went).
    pub fn copyWords(gpa: std.mem.Allocator, went: zui.Ui.Clipboard.Copied, text: []const u8, what: []const u8) ![]const u8 {
        if (text.len == 0) return "Nothing to copy";
        return switch (went) {
            .published => copiedText(gpa, text, what),
            .local => std.fmt.allocPrint(gpa, "{s}, for swala only: the desktop's clipboard didn't take it", .{try copiedText(gpa, text, what)}),
            .failed => std.fmt.allocPrint(gpa, "Couldn't copy {s}: there's no clipboard", .{what}),
        };
    }

    /// Output's actions in the dock's strip (#369), right-aligned in
    /// `rect`: the channel, Copy All, Clear. Returns what a button did,
    /// in words, for a toast (in `f.arena`).
    pub fn outputActions(p: *ProblemsPanel, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, out: ?*output.Output) !?[]const u8 {
        const s = f.scale;
        const names = if (out) |o| try o.names(f.arena) else &.{};
        p.pickWanted(names);
        if (names.len == 0) return null;
        if (p.out_channel >= names.len) p.out_channel = 0;
        const gap = @round(4 * s);
        const row_y = rect.y + @round(2 * s);
        const bh = rect.h - @round(4 * s);
        const bw = @round(@min(96 * s, rect.w / 4));
        const dw = @round(@max(0, @min(280 * s, rect.w - 2 * (bw + gap))));
        var x = rect.x + rect.w - dw - 2 * (bw + gap);
        const before = p.out_channel;
        if (dw > 0) _ = try w.dropdown(f, @src(), .{ .x = x, .y = row_y, .w = dw, .h = bh }, @ptrCast(names), &p.out_channel, .{ .label = "Output channel" });
        if (p.out_channel != before) p.out_follow = true;
        x += dw + gap;
        const name = names[p.out_channel];
        const got = (try out.?.read(f.arena, name)) orelse return null;
        // Both built every frame, the one pressed said after (#606 review).
        var said: ?[]const u8 = null;
        if (bw > 0) {
            if (try w.button(f, @src(), .{ .x = x, .y = row_y, .w = bw, .h = bh }, "Copy All", .{ .variant = .flat })) {
                said = try copyWords(f.arena, try f.copy(got.text), got.text, name);
            }
            x += bw + gap;
            if (try w.button(f, @src(), .{ .x = x, .y = row_y, .w = bw, .h = bh }, "Clear", .{ .variant = .flat })) {
                out.?.clear(name);
                said = try std.fmt.allocPrint(f.arena, "Cleared {s}", .{name});
            }
        }
        return said;
    }

    /// A row chosen: a problem's place, or a reference (`ref`, its
    /// index; `start`, `end` unknown until its file is open).
    pub const Choice = struct { path: []const u8, start: usize = 0, end: usize = 0, ref: ?usize = null };

    /// Draws the list over `rect` (the dock's body, #369): `rows`, `refs`
    /// (paths shown relative to `root`) or Output's channel; the row
    /// chosen (Enter or a press), if any.
    pub fn build(p: *ProblemsPanel, f: *zui.Ui.Frame, gpa: std.mem.Allocator, rect: zui.DrawList.Rect, rows: []const Problem, refs: []const Reference, root: []const u8, out: ?*output.Output) !?Choice {
        if (refs.len == 0 and p.tab == .references) p.tab = .problems;
        if (!p.has_console and p.tab == .debug_console) p.tab = .problems;
        if (p.tab == .references) return buildReferences(p, f, rect, refs, root);
        if (p.tab == .output) {
            try buildOutput(p, f, gpa, rect, out);
            return null;
        }
        const s = f.scale;
        const c = f.theme.colors;
        const pad = @round(8 * s);
        const ch = w.controlHeight(f);
        var counts = [_]usize{ 0, 0, 0 };
        for (rows) |r| counts[rank(r.severity)] += 1;
        const title = try std.fmt.allocPrint(f.arena, "Problems: {d} {s}, {d} {s}, {d} {s}", .{
            counts[0], if (counts[0] == 1) "error" else "errors",
            counts[1], if (counts[1] == 1) "warning" else "warnings",
            counts[2], "info",
        });
        const list_rect = rect;
        p.selected = if (rows.len == 0) 0 else @min(p.selected, rows.len - 1);
        var sel = p.selected;
        // Named by its counts: a screen reader hears how many (the list
        // builds only the rows in view).
        var l = try w.beginList(f, @src(), list_rect, rows.len, &sel, .{ .label = title });
        p.list_id = l.id;
        // Only while it's the tab shown: a switch this frame is the
        // other list's, next frame.
        if (p.focus_list and p.tab == .problems) {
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

/// The references list: "src/a.zig:3:7  the line", by file and line.
fn buildReferences(p: *ProblemsPanel, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, refs: []const Reference, root: []const u8) !?ProblemsPanel.Choice {
    const s = f.scale;
    const c = f.theme.colors;
    const pad = @round(8 * s);
    var files: usize = 0;
    for (refs, 0..) |r, i| files += @intFromBool(i == 0 or !std.mem.eql(u8, r.path, refs[i - 1].path));
    const title = try std.fmt.allocPrint(f.arena, "References: {d} in {d} {s}", .{ refs.len, files, if (files == 1) "file" else "files" });
    const list_rect = rect;
    p.ref_selected = @min(p.ref_selected, refs.len - 1);
    var sel = p.ref_selected;
    var l = try w.beginList(f, @src(), list_rect, refs.len, &sel, .{ .label = title });
    p.list_id = l.id;
    if (p.focus_list and p.tab == .references) {
        f.focus(l.id);
        p.focus_list = false;
    }
    while (try l.next()) |r| {
        const ref = refs[r.index];
        const inner: zui.DrawList.Rect = .{ .x = r.rect.x + pad, .y = r.rect.y, .w = @max(0, r.rect.w - 2 * pad), .h = r.rect.h };
        const isz = @round(16 * s);
        try w.icon(f, .{ .x = inner.x, .y = inner.y + @round((inner.h - isz) / 2), .w = isz, .h = isz }, icons.file(std.fs.path.basename(ref.path), false, false), .{ .color = c.text_muted });
        const after = isz + pad / 2;
        try w.label(f, .{ .x = inner.x + after, .y = inner.y, .w = @max(0, inner.w - after), .h = inner.h }, try referenceText(f.arena, ref, root), .{});
    }
    const res = try l.end();
    p.ref_selected = sel;
    const k = res.pressed orelse res.activated orelse return null;
    if (k >= refs.len) return null;
    return .{ .path = refs[k].path, .ref = k };
}

/// Output (#361): the channel's text as a read-only document, kept at
/// its end while it was there; its picker in the dock's strip
/// (`outputActions`).
fn buildOutput(p: *ProblemsPanel, f: *zui.Ui.Frame, gpa: std.mem.Allocator, rect: zui.DrawList.Rect, out: ?*output.Output) !void {
    const s = f.scale;
    const c = f.theme.colors;
    const pad = @round(8 * s);
    const ch = w.controlHeight(f);
    const names = if (out) |o| try o.names(f.arena) else &.{};
    p.pickWanted(names);
    if (names.len == 0) {
        try w.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - 2 * pad), .h = ch }, "Output: nothing said yet", .{ .color = c.text_muted });
        return;
    }
    if (p.out_channel >= names.len) p.out_channel = 0;
    const name = names[p.out_channel];
    const got = (try out.?.read(f.arena, name)) orelse return;
    var body = rect;
    const shown = try p.out_filter.build(f, &body, gpa, 1, got.text);
    const label = try std.fmt.allocPrint(f.arena, "Output: {s}, {s}", .{ name, shown.count });
    var focus = p.focus_list and p.tab == .output;
    p.list_id = try drawLines(f, body, shown.text, label, &p.out_follow, &focus);
    // Only while Output is the tab: a switch away this frame keeps the
    // request for the list it goes to (#379 review).
    if (p.tab == .output) p.focus_list = focus;
}

/// `text`'s lines, a last one without a newline counted.
pub fn lineCount(text: []const u8) usize {
    var count: usize = std.mem.count(u8, text, "\n");
    if (text.len > 0 and text[text.len - 1] != '\n') count += 1;
    return count;
}

/// `text`'s lines in `body`, a read-only document named `label`, only
/// those in view drawn, kept at the end while `follow` (updated); given
/// the keys when `focus` (then cleared). Its id. Output's and the Debug
/// Console's (#327).
pub fn drawLines(f: *zui.Ui.Frame, body: zui.DrawList.Rect, text: []const u8, label: []const u8, follow: *bool, focus: *bool) !zui.Id {
    const s = f.scale;
    const pad = @round(8 * s);
    const count = lineCount(text);
    const lines = try f.arena.alloc([]const u8, count);
    var it = std.mem.splitScalar(u8, text, '\n');
    for (lines) |*l| l.* = it.next() orelse "";
    const lh = @round(20 * s);
    const sid = f.id(@src(), 0);
    const sc = try f.state(zui.Scroll, sid);
    const bounds: zui.Scroll.Bounds = .{ .hit = body, .view = body, .content_w = body.w, .content_h = @as(f32, @floatFromInt(count)) * lh + pad, .step = 3 * lh, .bar = @round(8 * s) };
    if (follow.*) sc.y = @max(0, bounds.content_h - body.h);
    try sc.update(f, sid, bounds);
    _ = try f.interact(sid, body, .{ .focus = true, .click = true });
    if (focus.*) {
        f.focus(sid);
        focus.* = false;
    }
    try f.describe(.{ .id = sid, .role = .document, .label = label, .value = text, .bounds = body, .multiline = true, .read_only = true });
    try sc.begin(f, body);
    const first: usize = @intFromFloat(@max(0, @floor(sc.y / lh)));
    var i = first;
    while (i < count) : (i += 1) {
        const y = body.y + @as(f32, @floatFromInt(i)) * lh - @as(f32, @floatCast(sc.y));
        if (y > body.y + body.h) break;
        try w.label(f, .{ .x = body.x + pad, .y = y, .w = @max(0, body.w - 2 * pad), .h = lh }, lines[i], .{ .size = f.theme.text_sizes.caption });
    }
    try sc.end(f);
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
    follow.* = sc.y + body.h >= bounds.content_h - 1;
    return sid;
}

/// "src/a.zig:3:7  const x = foo;": its path under `root` (else
/// whole), line and column from 1 (the column in the server's units).
pub fn referenceText(arena: std.mem.Allocator, r: Reference, root: []const u8) error{OutOfMemory}![]const u8 {
    const under = root.len > 0 and r.path.len > root.len + 1 and std.mem.startsWith(u8, r.path, root) and r.path[root.len] == '/';
    const path = if (under) r.path[root.len + 1 ..] else r.path;
    const line = @as(u64, r.range.start.line) + 1;
    const col = @as(u64, r.range.start.character) + 1;
    if (r.line_text.len == 0) return std.fmt.allocPrint(arena, "{s}:{d}:{d}", .{ path, line, col });
    return std.fmt.allocPrint(arena, "{s}:{d}:{d}  {s}", .{ path, line, col, r.line_text });
}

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
    _ = try p.build(&f, std.testing.allocator, .{ .x = 0, .y = 0, .w = 600, .h = 200 }, &rows, &.{}, "", null);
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

test "copyWords (#606 review): published says what was copied; local and failed say so" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Copied 2 lines of swala", try ProblemsPanel.copyWords(a, .published, "a\nb\n", "swala"));
    try std.testing.expectEqualStrings("Copied 2 lines of swala, for swala only: the desktop's clipboard didn't take it", try ProblemsPanel.copyWords(a, .local, "a\nb\n", "swala"));
    try std.testing.expectEqualStrings("Couldn't copy swala: there's no clipboard", try ProblemsPanel.copyWords(a, .failed, "a\nb\n", "swala"));
    try std.testing.expectEqualStrings("Nothing to copy", try ProblemsPanel.copyWords(a, .failed, "", "swala"));
}

test "filterLines (#491): the lines that match, joined; their count; a bad pattern says so" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "one 1\ntwo 22\nthree\nOne 4";
    const got = try filterLines(a, text, .{ .pattern = "one" });
    try std.testing.expectEqualStrings("one 1\nOne 4\n", got.text);
    try std.testing.expectEqual(2, got.shown);
    try std.testing.expectEqual(4, got.total);
    const re = try filterLines(a, text, .{ .pattern = "\\d+$", .regex = true });
    try std.testing.expectEqual(3, re.shown);
    const bad = try filterLines(a, text, .{ .pattern = "(", .regex = true });
    try std.testing.expectEqualStrings("Invalid pattern: unclosed group", try std.fmt.allocPrint(a, "Invalid pattern: {s}", .{bad.why.?}));
    try std.testing.expectEqualStrings(text, bad.text);
}

/// What `filterLines` keeps; `why` the pattern's fault when it's
/// invalid (every line kept then).
pub const Filtered = struct { text: []const u8, shown: usize, total: usize, why: ?[]const u8 = null };

/// `text`'s lines matching `q` (#491).
pub fn filterLines(arena: std.mem.Allocator, text: []const u8, q: @import("find.zig").Query) !Filtered {
    const find = @import("find.zig");
    const Regex = @import("regex/Regex.zig");
    const total = lineCount(text);
    var diag: Regex.Diagnostic = .{};
    var re = find.compile(arena, q, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = text, .shown = total, .total = total, .why = if (diag.message.len > 0) diag.message else "not a pattern" },
    };
    defer re.deinit(arena);
    var m = try Regex.Matcher.init(arena, &re, .{ .captures = false });
    defer m.deinit();
    var out: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        if (n == total) break;
        var hay: Regex.input.Bytes = .{ .bytes = line };
        if (try m.find(&hay, 0) == null) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
        shown += 1;
    }
    return .{ .text = out.items, .shown = shown, .total = total };
}

/// A filter over a panel's lines (#491): Output's and the Debug
/// Console's. Its field, Match Case and Use Regular Expression (Alt+C,
/// Alt+R in the field, as the find bar's), and the count.
pub const LineFilter = struct {
    text: std.ArrayList(u8) = .empty,
    case: bool = false,
    regex: bool = false,
    /// The field's id, last built: Escape there empties it first.
    field_id: zui.Id = .none,
    /// The last result, kept until the text, query or options change.
    kept: std.ArrayList(u8) = .empty,
    kept_key: u64 = 0,
    kept_shown: usize = 0,
    kept_why: ?[]const u8 = null,
    /// What the count's status node says: changed with the query or
    /// options only, so new lines don't have it said again and again.
    said: [96]u8 = undefined,
    said_len: usize = 0,
    said_key: u64 = 0,
    said_serial: u64 = 0,

    pub fn deinit(lf: *LineFilter, gpa: std.mem.Allocator) void {
        lf.text.deinit(gpa);
        lf.kept.deinit(gpa);
    }

    /// The filter's row across the top of `rect` (`key` tells the two
    /// apart) and the lines below it: `text` filtered, its label's tail
    /// ("3 of 4 lines"). The row's height taken off `rect`.
    pub fn build(lf: *LineFilter, f: *zui.Ui.Frame, rect: *zui.DrawList.Rect, gpa: std.mem.Allocator, key: u64, text: []const u8) !struct { text: []const u8, count: []const u8 } {
        const s = f.scale;
        const pad = @round(8 * s);
        const ch = w.controlHeight(f);
        const gap = @round(4 * s);
        const row: zui.DrawList.Rect = .{ .x = rect.x + pad, .y = rect.y + gap, .w = @max(0, rect.w - 2 * pad), .h = ch };
        const cw = @round(@min(110 * s, row.w / 6));
        const rw = @round(@min(190 * s, row.w / 4));
        const nw = @round(@min(220 * s, row.w / 4));
        const fw = @max(0, row.w - cw - rw - nw - 3 * gap);
        const KeyHook = @typeInfo(@FieldType(w.TextInputOptions, "on_key")).optional.child;
        const Keys = struct {
            fn onKey(ctx: *anyopaque, _: usize, k: zui.Event.Key) KeyHook.Error!void {
                const l: *LineFilter = @ptrCast(@alignCast(ctx));
                if (!k.pressed or !k.mods.alt or k.mods.ctrl or k.mods.shift) return;
                switch (k.sym) {
                    .c => l.case = !l.case,
                    .r => l.regex = !l.regex,
                    else => {},
                }
            }
        };
        const res = try w.textInput(f, @src(), .{ .x = row.x, .y = row.y, .w = fw, .h = ch }, gpa, &lf.text, .{ .key = key, .label = "Filter lines", .placeholder = "Filter lines", .max_len = 1000, .on_key = .{ .ctx = lf, .call = Keys.onKey } });
        lf.field_id = res.id;
        var x = row.x + fw + gap;
        _ = try w.toggleButton(f, @src(), .{ .x = x, .y = row.y, .w = cw, .h = ch }, "Match Case", &lf.case, .{ .key = key });
        x += cw + gap;
        _ = try w.toggleButton(f, @src(), .{ .x = x, .y = row.y, .w = rw, .h = ch }, "Use Regular Expression", &lf.regex, .{ .key = key });
        x += rw + gap;
        rect.y += ch + 2 * gap;
        rect.h = @max(0, rect.h - ch - 2 * gap);
        const total = lineCount(text);
        const lines = if (total == 1) "line" else "lines";
        if (lf.text.items.len == 0) {
            lf.said_len = 0;
            lf.said_key = 0;
            return .{ .text = text, .count = try std.fmt.allocPrint(f.arena, "{d} {s}", .{ total, lines }) };
        }
        // Filtered again only when the text, query or options changed.
        var h: std.hash.Wyhash = .init(0);
        h.update(lf.text.items);
        h.update(&.{ @intFromBool(lf.case), @intFromBool(lf.regex) });
        const asked = h.final();
        h.update(text);
        const now = h.final();
        if (now != lf.kept_key) {
            const got = try filterLines(f.arena, text, .{ .pattern = lf.text.items, .regex = lf.regex, .case_sensitive = lf.case });
            lf.kept.clearRetainingCapacity();
            if (got.why == null) try lf.kept.appendSlice(gpa, got.text);
            lf.kept_key = now;
            lf.kept_shown = got.shown;
            lf.kept_why = got.why;
        }
        const count = if (lf.kept_why) |why| try std.fmt.allocPrint(f.arena, "Invalid pattern: {s}", .{why}) else try std.fmt.allocPrint(f.arena, "{d} of {d} {s}", .{ lf.kept_shown, total, lines });
        if (asked != lf.said_key) {
            lf.said_key = asked;
            lf.said_serial +%= 1;
            lf.said_len = @min(count.len, lf.said.len);
            @memcpy(lf.said[0..lf.said_len], count[0..lf.said_len]);
        }
        const crect: zui.DrawList.Rect = .{ .x = x, .y = row.y, .w = nw, .h = ch };
        try f.describe(.{ .id = f.id(@src(), key << 32 | (lf.said_serial & 0xffff_ffff)), .role = .status, .label = lf.said[0..lf.said_len], .bounds = crect });
        try w.labelDraw(f, crect, count, .{ .color = if (lf.kept_why != null) f.theme.colors.invalid else f.theme.colors.text_muted });
        return .{ .text = if (lf.kept_why != null) text else lf.kept.items, .count = count };
    }

    /// Escape in its field with text there: emptied, the Escape taken.
    pub fn escape(lf: *LineFilter, id: zui.Id) bool {
        if (id == .none or id != lf.field_id or lf.text.items.len == 0) return false;
        lf.text.clearRetainingCapacity();
        return true;
    }
};
