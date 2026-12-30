// SPDX-License-Identifier: MIT

//! The status bar (#139) along the window's bottom, in the order every
//! editor has: the workspace's state on the left (the problems; later the
//! branch), the file's on the right: the caret's line and column (or how
//! many carets), the tab size, the line ending, the language, its
//! language server's program (#151). What has a
//! command is a flat button running it (the problems toggle their
//! panel); the rest are labels. The bar is a group, not a live region:
//! a caret moving isn't announced on every key.
// ponytail: the server's item says where its program is and how it
// runs; it opens no log of its own yet (servers' stderr is swala's).
// ponytail: Ln:Col, tab size, line ending and language open no picker
// yet (go to line and those pickers are stories of their own); no count
// of selected characters.

const std = @import("std");
const zui = @import("zui");
const keymap = @import("../keymap.zig");
const View = @import("../view.zig").View;
const problems_panel = @import("../problems_panel.zig");

/// The bar's height.
pub fn height(f: *const zui.Ui.Frame) f32 {
    return if (f.faces.len == 0) 0 else @round(24 * f.scale);
}

/// The problems' counts in words: "2 errors, 1 warning", "No problems".
fn problemsText(arena: std.mem.Allocator, rows: []const problems_panel.Problem) ![]const u8 {
    var errors: usize = 0;
    var warnings: usize = 0;
    for (rows) |r| switch (r.severity) {
        .@"error" => errors += 1,
        .warning => warnings += 1,
        else => {},
    };
    if (errors == 0 and warnings == 0) return "No problems";
    return std.fmt.allocPrint(arena, "{d} {s}, {d} {s}", .{ errors, if (errors == 1) "error" else "errors", warnings, if (warnings == 1) "warning" else "warnings" });
}

/// The file's items, left to right.
fn fileItems(v: *View, f: *zui.Ui.Frame) ![]const []const u8 {
    if (v.pageShown() or @import("tabs.zig").emptyShown(v)) return &.{};
    const a = f.arena;
    // An image (#499): its size, bytes, zoom and format.
    if (try @import("image_view.zig").statusItems(v, a)) |items| return items;
    var items: std.ArrayList([]const u8) = .empty;
    // Vim's mode first, or the ex line or search being typed (#144).
    if (v.options.vim_mode) {
        var buf: [300]u8 = undefined;
        try items.append(a, try a.dupe(u8, v.vim.status(&buf)));
    }
    const sels = try v.editor.selectionsOf(@import("../Buffer.zig").local);
    if (sels.list.items.len > 1) {
        try items.append(a, try std.fmt.allocPrint(a, "{d} selections", .{sels.list.items.len}));
    } else if (sels.list.items.len == 1) {
        const at = sels.caret(&v.editor.buffer, 0);
        const line = v.editor.buffer.text.lineOf(at) orelse 0;
        const col = try v.caretColumn(a, at);
        try items.append(a, try std.fmt.allocPrint(a, "Ln {d}, Col {d}", .{ line + 1, col + 1 }));
    }
    try items.append(a, try std.fmt.allocPrint(a, "Tab Size: {d}", .{v.options.tab_width}));
    if (v.document) |d| try items.append(a, if (d.eol == .crlf) "CRLF" else "LF");
    const open = if (v.files) |fs| for (fs.list.items) |o| {
        if (v.document == &o.doc) break o;
    } else null else null;
    try items.append(a, if (open) |o| o.languageName() orelse "Plain Text" else "Plain Text");
    return items.items;
}

/// The bar across `rect`; the action of the item clicked, if any.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !?keymap.Action {
    if (rect.h == 0) return null;
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    try @import("../divider.zig").horizontal(f, rect.x, rect.y, rect.w);
    try f.beginNode(.{ .role = .group, .label = "Status Bar", .bounds = rect });
    defer f.endNode();
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};
    const size = f.theme.text_sizes.caption * s;
    const pad = @round(8 * s);
    const muted: zui.widgets.LabelOptions = .{ .size = f.theme.text_sizes.caption, .color = c.text_muted };
    var chosen: ?keymap.Action = null;

    // Left: the problems, a button opening their panel.
    const rows = try problems_panel.collect(f.arena, try problems_panel.docsOf(f.arena, v.files, v.document));
    const ptext = try problemsText(f.arena, rows);
    const pw = @ceil(zui.text.width(f.faces, ptext, size)) + 2 * pad;
    if (try zui.widgets.button(f, @src(), .{ .x = rect.x + pad / 2, .y = rect.y + 2 * s, .w = pw, .h = rect.h - 4 * s }, ptext, .{
        .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
    })) chosen = .toggle_problems;
    v.status_id = f.semantics.nodes.items[f.semantics.nodes.items.len - 1].id;
    // Tab moving the focus (#148), as VS Code shows it; a click ends it.
    var left = rect.x + pw + pad;
    // The branch (#444), "(worktree)" after it in a linked worktree;
    // pressed, the worktrees to switch to when there are others, else
    // the branches.
    if (try @import("worktrees.zig").statusText(v, f)) |b| {
        const bw = @ceil(zui.text.width(f.faces, b.text, size)) + 2 * pad;
        if (left + bw < rect.x + rect.w / 2) {
            if (try zui.widgets.button(f, @src(), .{ .x = left, .y = rect.y + 2 * s, .w = bw, .h = rect.h - 4 * s }, b.text, .{
                .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
            })) chosen = if (b.linked) .switch_worktree else .switch_branch;
            f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = b.description;
            left += bw + pad;
        }
    }
    // The language server's button on the right is placed first, so what
    // goes left of it is kept clear of it.
    const server: ?@import("../lsp/Servers.zig").Shown = if (v.pageShown()) null else if (v.servers) |sv| if (v.document) |d| try sv.shownFor(f.arena, d) else null else null;
    const server_w: f32 = if (server) |sh| @ceil(zui.text.width(f.faces, sh.name, size)) + 2 * pad + (if (sh.ts) |t| @ceil(zui.text.width(f.faces, t, size)) + 3 * pad else 0) else 0;
    const right_edge = rect.x + rect.w - pad - server_w - 2 * pad;
    // A fetch or push under way (#451), a server's download running by
    // itself (#599): what it says; pressed, cancelled. Too narrow for its
    // words: an icon button saying them.
    if (v.fetcher.busy()) {
        const text = v.fetcher.progress(try f.arena.alloc(u8, 160));
        const why = try std.fmt.allocPrint(f.arena, "Press to cancel the {s}", .{v.fetcher.doing()});
        if (try cancelButton(f, @src(), rect, &left, right_edge, pad, size, text, why)) v.fetcher.cancel();
        // Its progress comes from the server: drawn again as it moves.
        f.redrawIn(100);
    }
    if (@import("download_bar.zig").progress(v, f, try f.arena.alloc(u8, 160))) |text| {
        if (try cancelButton(f, @src(), rect, &left, right_edge, pad, size, text, "Press to cancel the download")) @import("download_bar.zig").cancel(v, f);
        f.redrawIn(250);
    }
    // The last test run's result (#573): pressed, its failures (else it)
    // run again.
    if (@import("test_runs.zig").summary(v, try f.arena.alloc(u8, 64))) |label| {
        const tw = @ceil(zui.text.width(f.faces, label, size)) + 2 * pad;
        if (left + tw < right_edge) {
            const failed = std.mem.indexOf(u8, label, "failed") != null;
            if (try zui.widgets.button(f, @src(), .{ .x = left, .y = rect.y + 2 * s, .w = tw, .h = rect.h - 4 * s }, label, .{
                .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
            })) chosen = if (failed) .rerun_failed_tests else .rerun_last_test;
            f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = if (failed) "Press to run the failed tests again" else "Press to run the tests again";
            left += tw + pad;
        }
    }
    // The caret's line's commit (#575): pressed, a menu of it.
    if (try @import("blaming.zig").statusText(v, f)) |label| {
        const blaming = @import("blaming.zig");
        const tw = @ceil(zui.text.width(f.faces, label, size)) + 2 * pad;
        if (left + tw < right_edge) {
            const r: zui.DrawList.Rect = .{ .x = left, .y = rect.y + 2 * s, .w = tw, .h = rect.h - 4 * s };
            if (try zui.widgets.button(f, @src(), r, label, .{
                .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
            })) if (v.blame) |st| {
                st.menu_open = true;
            };
            f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = "Last changed this line: press for the commit";
            if (try blaming.describe(v, f.arena)) |tip| try zui.widgets.tooltip(f, @src(), r, tip, .{});
            try blaming.menu(v, f, r);
            left += tw + pad;
        }
    }
    if (v.tab_moves_focus) {
        const label = "Tab Moves Focus";
        const tw = @ceil(zui.text.width(f.faces, label, size)) + 2 * pad;
        if (try zui.widgets.button(f, @src(), .{ .x = left, .y = rect.y + 2 * s, .w = tw, .h = rect.h - 4 * s }, label, .{
            .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
        })) chosen = .toggle_tab_moves_focus;
        left += tw + pad;
    }

    // Right: the file's, from the right edge: its language server's
    // program last (#151), a button saying where it is and how it runs.
    const items = try fileItems(v, f);
    var x = rect.x + rect.w - pad;
    if (server) |sh| {
        const w = @ceil(zui.text.width(f.faces, sh.name, size)) + 2 * pad;
        x -= w - pad;
        if (try zui.widgets.button(f, @src(), .{ .x = x, .y = rect.y + 2 * s, .w = w, .h = rect.h - 4 * s }, sh.name, .{
            .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
        })) v.say(.info, "{s}", .{sh.details});
        f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = sh.details;
        x -= 2 * pad;
        // #537: the TypeScript it runs, "TS 5.9.3"; pressed, the versions.
        // Only where it fits right of the left side's buttons (the
        // command stays in the palette); read in words, not "T S".
        if (sh.ts) |t| if (x - (@ceil(zui.text.width(f.faces, t, size)) + pad) >= left) {
            const tw = @ceil(zui.text.width(f.faces, t, size)) + 2 * pad;
            x -= tw - pad;
            if (try zui.widgets.button(f, @src(), .{ .x = x, .y = rect.y + 2 * s, .w = tw, .h = rect.h - 4 * s }, t, .{
                .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
            })) chosen = .select_typescript_version;
            const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
            node.label = try std.fmt.allocPrint(f.arena, "TypeScript {s}", .{t[3..]});
            const source = if (std.mem.indexOf(u8, sh.ts_details, ": ")) |i| sh.ts_details[i + 2 ..] else sh.ts_details;
            node.description = try std.fmt.allocPrint(f.arena, "{s}. Press to choose the folder's TypeScript version", .{source});
            x -= 2 * pad;
        };
    }
    // A language server's long task (#262, `$/progress`): "zls: Indexing
    // 40%", muted, left of its button.
    if (v.servers) |sv| {
        const text = sv.progressText(try f.arena.alloc(u8, 256));
        const w = @ceil(zui.text.width(f.faces, text, size));
        // Show Values (below) goes left of it: room kept for that first.
        const eye: f32 = if (v.concealable()) rect.h - 4 * s + 2 * pad else 0;
        if (text.len > 0 and progressFits(x, w, 2 * pad + eye, left)) {
            x -= w;
            try zui.widgets.label(f, .{ .x = x, .y = rect.y, .w = w, .h = rect.h }, text, muted);
            x -= 2 * pad;
        }
    }
    // A file with concealed values (#220): an eye showing them, a
    // toggle button "Show Values", pressed while they show.
    if (v.concealable()) {
        const w = rect.h - 4 * s;
        x -= w;
        const shown_now = v.editor.values_shown;
        if (try zui.widgets.iconButton(f, @src(), .{ .x = x, .y = rect.y + 2 * s, .w = w, .h = w }, if (shown_now) zui.icons.lucide.eye_off else zui.icons.lucide.eye, "Show Values", .{
            .variant = .flat,
            .style = .{ .text_size = f.theme.text_sizes.caption },
        })) chosen = .toggle_conceal;
        const n = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        n.role = .toggle_button;
        n.state.pressed = shown_now;
        try zui.widgets.tooltip(f, @src(), .{ .x = x, .y = rect.y + 2 * s, .w = w, .h = w }, if (shown_now) "Hide Values" else "Show Values", .{});
        x -= 2 * pad;
    }
    // A zoom that isn't 100% (#398): the text's and the terminal's own,
    // each a button putting it back.
    for ([_]bool{ true, false }) |terminal| {
        const pct = if (terminal) v.terminal_zoom else v.zoom;
        if (pct == 100) continue;
        const label = try std.fmt.allocPrint(f.arena, "{s} {d}%", .{ if (terminal) "Terminal" else "Zoom", pct });
        const w = @ceil(zui.text.width(f.faces, label, size)) + 2 * pad;
        if (x - w < left) break;
        x -= w;
        if (try zui.widgets.button(f, @src(), .{ .x = x, .y = rect.y + 2 * s, .w = w, .h = rect.h - 4 * s }, label, .{
            .variant = .flat,
            .key = @intFromBool(terminal),
            .style = .{ .text_size = f.theme.text_sizes.caption },
        })) {
            if (terminal) v.terminal_zoom = 100 else chosen = .zoom_reset;
        }
        f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = if (terminal) "Puts the terminal's zoom back to 100%" else "Puts the text's zoom back to 100%";
        x -= pad;
    }
    var k = items.len;
    while (k > 0) {
        k -= 1;
        const w = @ceil(zui.text.width(f.faces, items[k], size));
        x -= w;
        if (x < left) break; // no room
        try zui.widgets.label(f, .{ .x = x, .y = rect.y, .w = w, .h = rect.h }, items[k], muted);
        x -= 2 * pad;
    }
    return chosen;
}

/// Whether a progress label `w` wide fits right of `x` with `after` (its
/// spacing and what is placed left of it) still clear of `left`.
fn progressFits(x: f32, w: f32, after: f32, left: f32) bool {
    return x - w - after > left;
}

test "progress (#298 review): left out when Show Values would no longer fit beside it" {
    // 100 px between the left controls and the label's right edge.
    try std.testing.expect(progressFits(200, 80, 16, 100));
    try std.testing.expect(!progressFits(200, 80, 16 + 28, 100));
}

/// A work's progress as a button at `left` (an icon button when there's
/// no room for its words), `left` moved past it; true when pressed.
fn cancelButton(f: *zui.Ui.Frame, comptime src: std.builtin.SourceLocation, rect: zui.DrawList.Rect, left: *f32, right_edge: f32, pad: f32, size: f32, text: []const u8, why: []const u8) !bool {
    const c = f.theme.colors;
    const s = f.scale;
    const room = @max(0, @min(rect.w / 3, right_edge - left.* - pad));
    const tw = @min(@ceil(zui.text.width(f.faces, text, size)) + 2 * pad, room);
    const ih = rect.h - 4 * s;
    const wide = tw >= 4 * ih;
    const pressed = if (wide)
        try zui.widgets.button(f, src, .{ .x = left.*, .y = rect.y + 2 * s, .w = tw, .h = ih }, text, .{
            .style = .{ .colors = .{ .control = c.surface }, .text_size = f.theme.text_sizes.caption },
        })
    else
        try zui.widgets.iconButton(f, src, .{ .x = left.*, .y = rect.y + 2 * s, .w = ih, .h = ih }, zui.icons.lucide.x, text, .{
            .variant = .flat,
            .style = .{ .text_size = f.theme.text_sizes.caption },
        });
    // Named without its percentage, which moves while it has the keys
    // (a screen reader would read the name again each time); the words
    // shown begin with it. Narrow, a tooltip says them.
    const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
    node.label = stableOf(text);
    node.description = why;
    if (!wide) try zui.widgets.tooltip(f, src, .{ .x = left.*, .y = rect.y + 2 * s, .w = ih, .h = ih }, text, .{ .key = 1 });
    left.* += (if (wide) tw else ih) + pad;
    return pressed;
}

/// A progress text without its trailing percentage ("Downloading ra 41%"
/// is "Downloading ra").
fn stableOf(text: []const u8) []const u8 {
    const sp = std.mem.lastIndexOfScalar(u8, text, ' ') orelse return text;
    return if (std.mem.endsWith(u8, text, "%")) text[0..sp] else text;
}

test "stableOf: the percentage taken off, other text kept" {
    try std.testing.expectEqualStrings("Downloading ra", stableOf("Downloading ra 41%"));
    try std.testing.expectEqualStrings("Downloading ra", stableOf("Downloading ra"));
    try std.testing.expectEqualStrings("Fetching origin…", stableOf("Fetching origin…"));
}
