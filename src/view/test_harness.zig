// SPDX-License-Identifier: MIT

//! What the view's tests share (#124, out of view.zig): `Harness` (swala
//! on a headless window over a text), fixtures for project search, the
//! save dialog's portal and language servers, and lookups of what a
//! frame drew and described.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../Editor.zig");
const config = @import("../config.zig");
const Servers = @import("../lsp/Servers.zig");
const menu_bar = @import("../menu_bar.zig");
const highlight = @import("../syntax/highlight.zig");
const view_mod = @import("../view.zig");
const Buffer = Editor.Buffer;
const View = view_mod.View;

pub fn testView(ui: *zui.Ui, font: *const zui.Font, faces: *[1]zui.text.Face) !View {
    faces.* = .{.{ .font = font, .id = try ui.glyphs.addFont(font.*) }};
    // Only drawLine is used: no editor, no lines.
    return .{ .faces = faces, .editor = undefined, .lines = undefined, .keymap = undefined, .widest = 0, .vim = undefined };
}

/// x of every glyph drawLine emits.
pub fn glyphXs(f: *const zui.Ui.Frame, out: []f32) []f32 {
    var n: usize = 0;
    for (f.list.commands.items) |c| {
        out[n] = c.glyph.x;
        n += 1;
    }
    return out[0..n];
}

/// A command as JSON (`{"name": {arguments}}`) through the registry.
pub fn runJsonForTest(v: *View, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    _ = try @import("../commands.zig").run(v, arena.allocator(), Buffer.local, value.object.keys()[0], value.object.values()[0]);
}

/// Whether anything but the background shows in the text area's top
/// 20 rows (the first line's glyphs), right of the gutter.
pub fn inkInTopRows(b: zui.Bitmap, bg: u32) bool {
    var y: i32 = 0;
    while (y < 20) : (y += 1) {
        var x: i32 = 100;
        while (x < 250) : (x += 1) if (b.get(x, y) != bg) return true;
    }
    return false;
}

/// swala on a headless window over `text`, for the editing tests.
pub const Harness = struct {
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    sans: zui.Font,
    ui_faces: [2]zui.text.Face,
    editor: Editor,
    view: View,
    w: zui.headless.Window,
    /// The last click's time (`click`, `clickAt`).
    click_ms: u32,

    pub fn init(h: *Harness, text: []const u8) !void {
        const gpa = std.testing.allocator;
        h.click_ms = 0;
        h.font = try zui.Font.parse(zui.fonts.mono);
        h.ui = zui.Ui.init(gpa);
        h.faces = .{.{ .font = &h.font, .id = try h.ui.glyphs.addFont(h.font) }};
        // The interface in the bundled Inter, then the mono for what it
        // lacks, as the app draws it (#366); the text in the mono.
        h.sans = try zui.Font.parse(zui.fonts.sans);
        h.ui_faces = .{ .{ .font = &h.sans, .id = try h.ui.glyphs.addFont(h.sans) }, h.faces[0] };
        h.ui.faces = &h.ui_faces;
        // The find bar shows at once, not sliding in over frames.
        h.ui.reduced_motion = true;
        h.ui.confirm_close = true; // as main sets it (#60)
        h.editor = try Editor.init(gpa, text);
        h.view = try View.init(gpa, &h.faces, &h.editor);
        // The text's tests place clicks by the text alone in a small
        // window; the bars' own tests show them.
        h.view.activity_bar_shown = false;
        h.view.scm_on_open = false;
        h.view.suggestion.by_file = true; // #615: the same tests on Windows
        h.view.status_bar_shown = false;
        h.view.audio_options.backend = .manual;
        // Blame (#575) reads the repository a test's folder is in (the
        // checkout's, for temporary ones): its own tests turn it on.
        h.view.options.inline_blame = false;
        h.w = try .open(gpa, 300, 120, 1);
        try h.frame();
    }

    pub fn deinit(h: *Harness) void {
        h.w.close();
        h.view.deinit();
        h.editor.deinit();
        h.ui.deinit();
    }

    pub fn frame(h: *Harness) !void {
        try h.ui.run(std.testing.io, &h.w, &h.view, View.build);
    }

    /// A close asked for (Alt+F4), with time left after it: at the end
    /// of a headless window's time a close is final, not asked.
    pub fn askClose(h: *Harness) void {
        h.w.advance(1000);
        h.w.inject(.close);
    }

    pub fn key(h: *Harness, k: zui.Key, mods: zui.Mods) void {
        h.w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } });
        h.w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = false } });
    }

    pub fn contents(h: *Harness) ![]u8 {
        return h.view.editor.text(std.testing.allocator); // the editor shown
    }

    pub fn range(h: *Harness, i: usize) struct { usize, usize } {
        const s = h.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        return s.range(&h.view.editor.buffer, i);
    }

    /// Pixel position of column `col` on line `line` (middle of the line).
    pub fn at(h: *Harness, line: usize, col: usize) zui.Event.Point {
        const g = h.view.geometry;
        return .{
            .x = g.text_x + @as(f32, @floatFromInt(col)) * g.column_w,
            .y = @floatCast(g.y(line) + 0.5 * g.line_h),
        };
    }

    /// Clicks the middle of last frame's node `role` named `label`.
    pub fn clickNode(h: *Harness, role: zui.semantics.Role, label: []const u8) void {
        const b = nodeOf(&h.ui, role, label).?.bounds;
        h.click(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 });
    }

    /// Moves the pointer over the middle of last frame's node `role`
    /// named `label`.
    pub fn hoverNode(h: *Harness, role: zui.semantics.Role, label: []const u8) void {
        const b = nodeOf(&h.ui, role, label).?.bounds;
        h.w.inject(.{ .pointer_motion = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 } });
    }

    /// A right click at `p` (#487: context menus).
    pub fn rightClick(h: *Harness, p: zui.Event.Point) void {
        h.w.inject(.{ .pointer_motion = p });
        h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = p.x, .y = p.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = p.x, .y = p.y } });
    }

    /// A click, a second after the last one (never a double click).
    pub fn click(h: *Harness, p: zui.Event.Point) void {
        h.click_ms +%= 1000;
        h.clickAt(p, h.click_ms);
    }

    /// A click at time `ms` (the compositor's clock): within the
    /// double-click time of the one before, a double click (#441).
    pub fn clickAt(h: *Harness, p: zui.Event.Point, ms: u32) void {
        h.click_ms = ms;
        h.w.inject(.{ .pointer_motion = p });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .time = ms } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .time = ms } });
    }

    /// A frame built with no events, for looking at what it draws.
    pub fn built(h: *Harness) !zui.Ui.Frame {
        var f = try h.ui.begin(300, 120, 1);
        try h.view.build(&f);
        try f.end();
        return f;
    }

    /// x of visual column `col` (fractional) of the text.
    pub fn colX(h: *Harness, col: f32) f32 {
        return h.view.geometry.text_x + col * h.view.geometry.column_w;
    }

    /// A point on line `line` at visual column `col` (fractional).
    pub fn atX(h: *Harness, line: usize, col: f32) zui.Event.Point {
        var p = h.at(line, 0);
        p.x = h.colX(col);
        return p;
    }

    /// The first caret's offset.
    pub fn caret(h: *Harness) usize {
        const sel = h.view.editor.selectionsOf(Buffer.local) catch unreachable;
        return sel.caret(&h.view.editor.buffer, 0);
    }

    /// Whether the first caret is drawn: the pixel in the middle of its
    /// place has the caret's color (drawn over the text).
    pub fn caretShown(h: *Harness) bool {
        const g = h.view.geometry;
        const b = &h.view.editor.buffer;
        const sel = h.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        const head = sel.caret(b, 0);
        const line = b.text.lineOf(head).?;
        const col = head - b.text.lineStartAt(head);
        const x: i32 = @intFromFloat(@round(g.text_x + @as(f32, @floatFromInt(col)) * g.column_w));
        const y: i32 = @intFromFloat(g.y(line) + 0.5 * g.line_h);
        return h.w.bitmap().get(x, y) == zui.Bitmap.pack(zui.Theme.dark.colors.caret);
    }

    pub fn shows(h: *Harness, c: zui.Color) bool {
        const want = zui.Bitmap.pack(c);
        const b = h.w.bitmap();
        var y: i32 = 0;
        while (y < b.height) : (y += 1) {
            var x: i32 = 0;
            while (x < b.width) : (x += 1) if (b.get(x, y) == want) return true;
        }
        return false;
    }
};

/// The rects of color `c` in `f`.
pub fn rectsOf(f: *const zui.Ui.Frame, c: zui.Color, out: []zui.DrawList.Rect) []zui.DrawList.Rect {
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, c) and n < out.len) {
        out[n] = cmd.rect.bounds;
        n += 1;
    };
    return out[0..n];
}

/// x of the first glyph `glyph` drawn in `f`.
pub fn glyphAt(f: *const zui.Ui.Frame, glyph: u16) ?f32 {
    // Below the menu bar: its titles' letters aren't the text's.
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.id == glyph and cmd.glyph.y > menu_bar.height(f)) return cmd.glyph.x;
    return null;
}

/// "ab ", Hebrew alef, bet, gimel, " cd": shown as "ab גבא cd", the
/// Hebrew right to left. Bytes: a 0, b 1, space 2, alef 3, bet 5,
/// gimel 7, space 9, c 10, d 11. The mono font has no Hebrew: each
/// letter is its missing glyph, one column wide, so columns stay exact.
pub const rtl_line = "ab \u{5d0}\u{5d1}\u{5d2} cd";

/// Holds the first parse it sees until let go.
pub const HoldParse = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),
    pub fn call(ctx: *anyopaque, _: usize) bool {
        const h: *HoldParse = @ptrCast(@alignCast(ctx));
        if (h.calls.fetchAdd(1, .monotonic) == 0) {
            h.started.set(std.testing.io);
            h.release.waitUncancelable(std.testing.io);
        }
        return false;
    }
};

pub fn nodeNamed(ui: *const zui.Ui, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (std.mem.eql(u8, n.label, label)) return n;
    return null;
}

/// The text's node.
pub fn docNode(ui: *const zui.Ui) zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == .document) return n;
    unreachable;
}

pub fn nodeOf(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
    return null;
}

/// The problems panel's list (named by its counts).
pub fn problemsList(ui: *const zui.Ui) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == .list and std.mem.startsWith(u8, n.label, "Problems: ")) return n;
    return null;
}

/// What the find bar's count says (its status node's name).
pub fn findCount(ui: *const zui.Ui) []const u8 {
    for (ui.semantics) |n| if (n.role == .status) return n.label;
    return "(no count)";
}

pub fn expectContents(h: *Harness, want: []const u8) !void {
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

/// Project search in a temporary tree: the harness's panel searches it,
/// on threads, waking nothing (frames poll).
pub const ProjectFixture = struct {
    tmp: std.testing.TmpDir,
    h: *Harness,
    root_buf: [128]u8 = undefined,
    opened: std.ArrayList(u8) = .empty,
    config: @import("../config.zig").Config = undefined,
    set: highlight.Set = undefined,
    files: ?@import("../files.zig").Files = null,

    pub fn init(p: *ProjectFixture, h: *Harness) !void {
        p.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .h = h };
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo cat\n" });
        try p.tmp.dir.createDirPath(std.testing.io, "src");
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b.zig", .data = "const cat = 1;\n" });
        h.view.project.root = try std.fmt.bufPrint(&p.root_buf, ".zig-cache/tmp/{s}", .{p.tmp.sub_path});
        h.view.project.background = .{ .io = std.testing.io, .wake = .{ .ctx = p, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call } };
        h.view.open_file = .{
            .ctx = p,
            .call = struct {
                fn call(ctx: *anyopaque, path: []const u8) bool {
                    const q: *ProjectFixture = @ptrCast(@alignCast(ctx));
                    q.opened.appendSlice(std.testing.allocator, path) catch {};
                    return true; // as if opened: the view selects the match in its editor
                }
            }.call,
        };
    }

    pub fn deinit(p: *ProjectFixture) void {
        // The search ends before its tree goes: on Windows a folder being
        // deleted can't be opened (DELETE_PENDING), and std prints a trace
        // for that in debug builds (#62's quiet check caught it).
        p.h.view.project.stop(p.h.view.editor.gpa);
        p.opened.deinit(std.testing.allocator);
        if (p.files) |*fs| {
            fs.deinit();
            p.set.deinit();
            p.config.deinit();
        }
        p.tmp.cleanup();
    }

    /// Replacing needs the files open as documents: the view gets them.
    pub fn withFiles(p: *ProjectFixture, h: *Harness) !void {
        p.config = try .parse(std.testing.allocator, "{}", "config.json");
        p.set = .init(std.testing.allocator, &@import("../theme.zig").Theme.dark);
        p.files = .{ .gpa = std.testing.allocator, .io = std.testing.io, .dir = std.Io.Dir.cwd(), .wake = h.view.project.background.?.wake, .config = &p.config, .set = &p.set };
        h.view.files = &p.files.?;
    }

    pub fn read(p: *ProjectFixture, path: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
    }

    /// Frames until the search is done and stays done a frame on: a
    /// frame first (typing can land in the field a frame late), then
    /// while a search runs or a query waits for one to start. Windows'
    /// CI once drew a search still running after the old settle.
    pub fn settle(h: *Harness) !void {
        var n: usize = 0;
        var still: usize = 0;
        while (still < 2) : (n += 1) {
            if (n > 2000) return error.TestTimeout;
            try h.frame();
            if (busy(&h.view.project)) {
                still = 0;
                try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            } else still += 1;
        }
    }

    fn busy(p: *const @import("../project_panel.zig").ProjectPanel) bool {
        if (p.search != null) return !p.progress.done;
        return p.query.items.len > 0 and !p.invalid and p.note.len == 0 and p.background != null;
    }
};

/// The first node with `role` whose name has `part` in it.
pub fn nodeWith(ui: *const zui.Ui, role: zui.semantics.Role, part: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and std.mem.indexOf(u8, n.label, part) != null) return n;
    return null;
}

/// A fake session bus with the FileChooser portal on it, for `ui`:
/// the portal's answers given by the test, as zui's own tests do.
pub const FakePortal = struct {
    bus: zui.dbus.Connection,
    /// zui's AddMatch for Requests' answers came (before the first).
    matched: bool = false,
    /// The last dialog asked for a folder (its `directory` option).
    asked_folder: bool = false,
    /// The name the last save dialog suggested (its `current_name`).
    asked_name: []const u8 = "",
    name_buf: [256]u8 = undefined,
    const gpa = std.testing.allocator;

    pub fn init(ui: *zui.Ui) !FakePortal {
        const linux = std.os.linux;
        var sp: [2]linux.fd_t = undefined;
        if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp) != 0) return error.Unexpected;
        ui.desktop = try zui.portal.Desktop.start(gpa, .{ .gpa = gpa, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
        var p: FakePortal = .{ .bus = .{ .gpa = gpa, .fd = sp[1], .unix_fds = false, .guid = @splat('0') } };
        errdefer p.bus.deinit();
        // The Settings portal's AddMatch and ReadAll: no settings here.
        for (0..2) |_| {
            var m = try p.wait();
            defer m.deinit(gpa);
            try p.bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
        }
        return p;
    }

    pub fn deinit(p: *FakePortal) void {
        p.bus.deinit();
    }

    fn wait(p: *FakePortal) !zui.dbus.Connection.Received {
        while (true) {
            if (try p.bus.next()) |m| return m;
            try p.bus.receive();
        }
    }

    /// Answers the save dialog swala asked for: `response` 0 with `uri`
    /// chosen, 1 cancelled, 2 failed.
    pub fn answerSave(p: *FakePortal, response: u32, uri: []const u8) !void {
        return p.answer("SaveFile", response, &.{uri});
    }

    /// Answers the open dialog swala asked for: `response` 0 with `uris`
    /// chosen, 1 cancelled, 2 failed.
    pub fn answerOpen(p: *FakePortal, response: u32, uris: []const []const u8) !void {
        return p.answer("OpenFile", response, uris);
    }

    /// A FileChooser call's (`ssa{sv}`) `directory` and `current_name`.
    fn readOptions(p: *FakePortal, m: zui.dbus.wire.Message) !void {
        p.asked_folder = false;
        p.asked_name = "";
        var r = m.reader();
        _ = try r.string(); // parent window
        _ = try r.string(); // title
        var options = try r.array();
        while (options.peek() != null) {
            var entry = try options.structure();
            const key = try entry.string();
            var value = try entry.variant();
            if (std.mem.eql(u8, key, "directory")) p.asked_folder = try value.boolean();
            if (std.mem.eql(u8, key, "current_name")) {
                const name = try value.string();
                const n = @min(name.len, p.name_buf.len);
                @memcpy(p.name_buf[0..n], name[0..n]);
                p.asked_name = p.name_buf[0..n];
            }
        }
    }

    fn answer(p: *FakePortal, member: []const u8, response: u32, uris: []const []const u8) !void {
        const wire = zui.dbus.wire;
        if (!p.matched) {
            var add = try p.wait(); // AddMatch for Requests' Response
            add.deinit(gpa);
            p.matched = true;
        }
        var call = try p.wait();
        defer call.deinit(gpa);
        try std.testing.expectEqualStrings(member, call.message.header.fields.member.?);
        try p.readOptions(call.message);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        var w: wire.Writer = .init(gpa, &body);
        try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/t");
        try p.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
        body.clearRetainingCapacity();
        w = .init(gpa, &body);
        try w.uint32(response);
        const dict = try w.beginArray('{');
        if (response == 0) {
            try w.structure();
            try w.string("uris");
            try w.variant("as");
            const list = try w.beginArray('s');
            for (uris) |uri| try w.string(uri);
            try w.endArray(list);
        }
        try w.endArray(dict);
        try p.bus.signal("/org/freedesktop/portal/desktop/request/1_1/t", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
    }
};

/// The view, and the portal answering the first save dialog it asks for.
pub const SaveApp = struct {
    view: *View,
    portal: *FakePortal,
    response: u32,
    uri: []const u8,
    answered: bool = false,

    pub fn build(app: *SaveApp, f: *zui.Ui.Frame) !void {
        try app.view.build(f);
        if (app.answered or app.view.save_as == null) return;
        app.answered = true;
        try app.portal.answerSave(app.response, app.uri);
    }
};

/// The box of the points (ends and controls) of each path drawn in `c`
/// right of `min_x` (the text, not the gutter's icons).
pub fn pathsIn(f: *const zui.Ui.Frame, c: zui.Color, min_x: f32, out: []zui.DrawList.Rect) []zui.DrawList.Rect {
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, c) and n < out.len) {
        var lo: zui.path.Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
        var hi: zui.path.Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
        for (cmd.path.segments) |seg| {
            const pts: [2]?zui.path.Point = switch (seg) {
                .move, .line => |p| .{ p, null },
                .quad => |q| .{ q.c, q.to },
                .cubic => |q| .{ q.c1, q.to },
                .close => .{ null, null },
            };
            for (pts) |maybe| if (maybe) |p| {
                lo = .{ .x = @min(lo.x, p.x), .y = @min(lo.y, p.y) };
                hi = .{ .x = @max(hi.x, p.x), .y = @max(hi.y, p.y) };
            };
        }
        if (hi.x < min_x) continue;
        out[n] = .{ .x = lo.x, .y = lo.y, .w = hi.x - lo.x, .h = hi.y - lo.y };
        n += 1;
    };
    return out[0..n];
}

/// Expects `r` (a path's points' box) to span x0..x1.
pub fn expectSpan(r: zui.DrawList.Rect, x0: f32, x1: f32) !void {
    try std.testing.expectApproxEqAbs(x0, r.x, 0.01);
    try std.testing.expectApproxEqAbs(x1, r.x + r.w, 0.01);
}

/// Builds a frame with `events`, as if they came in it, and keeps it for
/// looking at what it draws.
pub fn builtWith(h: *Harness, events: []const zui.Event) !zui.Ui.Frame {
    var f = try h.ui.begin(300, 120, 1);
    f.events = events;
    const targets = try f.arena.alloc(zui.Id, events.len);
    @memset(targets, .none); // none a widget's: the text's
    f.targets = targets;
    try h.view.build(&f);
    try f.end();
    return f;
}

pub fn decorate(h: *Harness, items: []const Editor.decoration.Input) !void {
    try h.editor.run(7, .{ .decorate = .{ .source = "test", .items = items } });
}

/// The view over a file in a temporary folder with its language server
/// (a fake), built as main builds it: servers polled, the view, servers
/// flushed (#46).
pub const LspRig = struct {
    tmp: std.testing.TmpDir,
    config: config.Config,
    set: highlight.Set,
    files: @import("../files.zig").Files,
    fake: @import("../lsp/test_server.zig").Fake,
    servers: Servers,
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    sans: zui.Font,
    ui_faces: [2]zui.text.Face,
    view: View,
    w: zui.headless.Window,
    arena: std.heap.ArenaAllocator,

    const caps = "{\"capabilities\":{\"textDocumentSync\":2,\"definitionProvider\":true,\"hoverProvider\":true,\"completionProvider\":{\"triggerCharacters\":[\".\"]}}}";

    pub fn init(r: *LspRig, text: []const u8) !void {
        return r.initWith(text, caps);
    }

    /// `init`, the server answering `initialize` with `server_caps`.
    pub fn initWith(r: *LspRig, text: []const u8, server_caps: []const u8) !void {
        const gpa = std.testing.allocator;
        r.tmp = std.testing.tmpDir(.{});
        // A Zig server as the zig plugin gives one (#612: none built in).
        r.config = try config.Config.parse(gpa, "{\"language_servers\":{\"zig\":{\"command\":[\"zls\"]}}}", "config.json");
        r.set = .init(gpa, &@import("../theme.zig").Theme.dark);
        r.files = .{ .gpa = gpa, .io = std.testing.io, .dir = r.tmp.dir, .wake = .{ .ctx = r, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call }, .config = &r.config, .set = &r.set };
        r.fake = .init(gpa);
        r.arena = .init(gpa);
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &root_buf)];
        r.servers = try .init(gpa, &r.config, &r.files, r.fake.launch(), root);
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = text });
        const o = try r.files.open("a.zig");
        r.font = try zui.Font.parse(zui.fonts.mono);
        r.ui = zui.Ui.init(gpa);
        r.faces = .{.{ .font = &r.font, .id = try r.ui.glyphs.addFont(r.font) }};
        // The interface in the bundled Inter, then the mono for what it
        // lacks, as the app draws it (#366); the text in the mono.
        r.sans = try zui.Font.parse(zui.fonts.sans);
        r.ui_faces = .{ .{ .font = &r.sans, .id = try r.ui.glyphs.addFont(r.sans) }, r.faces[0] };
        r.ui.faces = &r.ui_faces;
        r.ui.reduced_motion = true;
        r.view = try View.init(gpa, &r.faces, &o.doc.editor);
        try r.view.show(&o.doc.editor, &o.doc, null);
        r.view.files = &r.files;
        r.view.servers = &r.servers;
        r.w = try .open(gpa, 400, 300, 1);
        try r.frame();
        const init_ = try r.last("initialize");
        try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ init_.object.get("id").?.integer, server_caps }));
        try r.frame();
        try r.frame();
        _ = try r.last("textDocument/didOpen");
    }

    pub fn deinit(r: *LspRig) void {
        r.w.close();
        r.view.deinit();
        r.ui.deinit();
        r.servers.deinit();
        r.fake.deinit();
        r.files.deinit();
        r.set.deinit();
        r.config.deinit();
        r.arena.deinit();
        r.tmp.cleanup();
    }

    fn build(r: *LspRig, f: *zui.Ui.Frame) !void {
        try r.servers.poll(f);
        try r.view.build(f);
        try r.servers.flush(f);
    }

    /// Runs the loop until it waits (the fake's bytes moved before),
    /// then a frame's time on, so what was built last is shown.
    pub fn frame(r: *LspRig) !void {
        r.fake.flush();
        try r.ui.run(std.testing.io, &r.w, r, build);
        r.w.advance(20);
        try r.ui.run(std.testing.io, &r.w, r, build);
        _ = try r.fake.received();
    }

    pub fn last(r: *LspRig, method: []const u8) !std.json.Value {
        var i = r.fake.seen.items.len;
        while (i > 0) {
            i -= 1;
            const m = r.fake.seen.items[i];
            if (m.object.get("method")) |n| if (std.mem.eql(u8, n.string, method)) return m;
        }
        return error.NotSent;
    }

    pub fn count(r: *LspRig, method: []const u8) usize {
        var n: usize = 0;
        for (r.fake.seen.items) |m| if (m.object.get("method")) |x| {
            if (std.mem.eql(u8, x.string, method)) n += 1;
        };
        return n;
    }

    /// Answers the last request `method` with `result` (JSON).
    pub fn answer(r: *LspRig, method: []const u8, result: []const u8) !void {
        const id = (try r.last(method)).object.get("id").?.integer;
        try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result }));
        try r.frame();
        try r.frame();
    }

    pub fn at(r: *LspRig, line: usize, col: f32) zui.Event.Point {
        const g = r.view.geometry;
        return .{ .x = g.text_x + col * g.column_w, .y = @floatCast(g.y(line) + 0.5 * g.line_h) };
    }

    /// A click in the middle of the node `role` `label`.
    pub fn clickNode(r: *LspRig, role: zui.semantics.Role, label: []const u8) !void {
        const b = (nodeOf(&r.ui, role, label) orelse return error.TestNoNode).bounds;
        const p: zui.Event.Point = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
        r.w.inject(.{ .pointer_motion = p });
        r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
        r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
    }

    pub fn key(r: *LspRig, k: zui.Key, mods: zui.Mods) void {
        r.w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } });
        r.w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = false } });
    }

    pub fn range(r: *LspRig) [2]usize {
        const s = r.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        const a, const b = s.range(&r.view.editor.buffer, 0);
        return .{ a, b };
    }
};
