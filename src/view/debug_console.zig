// SPDX-License-Identifier: MIT

//! The Debug Console (#327, E44 #260): a tab of the bottom panel beside
//! Problems, References and Output, listed once a session has started
//! this run. Its transcript (the debuggee's output and each evaluation,
//! in the order they came: `Session.console`) as a read-only document
//! drawn line by line, Clear in the title row, and a field below that
//! evaluates what's typed in the frame shown (DAP's `evaluate`, context
//! `repl`: https://microsoft.github.io/debug-adapter-protocol/specification#Requests_Evaluate).
//! Enter evaluates, Up and Down walk what was typed before, Escape closes
//! the panel (the text has the keys).
// ponytail: one line of input, no Shift+Enter for several; results flat
// text (dig in by adding a watch); the output's categories not colored
// (its ANSI left out as Output's).

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const View = @import("../view.zig").View;
const debugging = @import("debugging.zig");
const Session = @import("../debug/Session.zig");
const problems_panel = @import("../problems_panel.zig");

/// The console in `rect`, the panel's tabs at its top.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, has_refs: bool) !void {
    const d = try debugging.of(v);
    const p = &v.problems;
    const s = f.scale;
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    try f.beginNode(.{ .role = .group, .label = "Debug Console", .bounds = rect });
    defer f.endNode();
    const pad = @round(8 * s);
    const ch = w.controlHeight(f);
    const tw = try p.tabs(f, rect, ch, has_refs);
    const text: []const u8 = if (try d.console.read(f.arena, Session.console_channel)) |got| got.text else "";
    // Copy All and Clear after the tabs, as Output's; empty, what goes
    // here.
    const row_y = rect.y + @round(2 * s);
    const bh = ch - @round(4 * s);
    const room = @max(0, rect.w - tw - 2 * pad);
    if (text.len == 0) {
        try w.label(f, .{ .x = rect.x + tw + pad, .y = rect.y, .w = room, .h = ch }, "The program's output and what you evaluate show here", .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
    } else {
        const bw = @round(@min(96 * s, room / 2));
        var x = rect.x + tw + pad;
        if (bw > 0) {
            if (try w.button(f, @src(), .{ .x = x, .y = row_y, .w = bw, .h = bh }, "Copy All", .{})) _ = try f.copy(text);
            x += bw + pad / 2;
            if (try w.button(f, @src(), .{ .x = x, .y = row_y, .w = bw, .h = bh }, "Clear", .{})) d.console.clear(Session.console_channel);
        }
    }
    // The field along the bottom, the transcript above it.
    const field: zui.DrawList.Rect = .{ .x = rect.x + pad, .y = rect.y + rect.h - ch - pad / 2, .w = @max(0, rect.w - 2 * pad), .h = ch };
    const body: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y + ch, .w = rect.w, .h = @max(0, field.y - rect.y - ch - pad / 2) };
    const count = problems_panel.lineCount(text);
    const label = try std.fmt.allocPrint(f.arena, "Debug Console, {d} {s}", .{ count, if (count == 1) "line" else "lines" });
    var no_focus = false;
    const doc_id = try problems_panel.drawLines(f, body, text, label, &p.console_follow, &no_focus);
    // The last answer heard (WCAG 4.1.3): a status node of its own per
    // evaluation, so each is said once as it comes.
    const evs = d.session.evaluations.items;
    if (evs.len > 0) {
        const e = evs[evs.len - 1];
        const said: ?[]const u8 = if (e.result) |x| x else if (e.why) |x| try std.fmt.allocPrint(f.arena, "Error: {s}", .{x}) else null;
        if (said) |x| try f.describe(.{ .id = f.id(@src(), e.token), .role = .status, .label = try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ e.expression, x }), .bounds = body });
    }
    const KeyHook = @typeInfo(@FieldType(w.TextInputOptions, "on_key")).optional.child;
    const Hist = struct {
        v: *View,
        d: *debugging.Debugging,
        fn onKey(ctx: *anyopaque, _: usize, k: zui.Event.Key) KeyHook.Error!void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            if (!k.pressed or k.mods.ctrl or k.mods.alt or k.mods.shift) return;
            switch (k.sym) {
                .up => _ = try debugging.walkHistory(h.v, h.d, true),
                .down => _ = try debugging.walkHistory(h.v, h.d, false),
                else => {},
            }
        }
    };
    var hist: Hist = .{ .v = v, .d = d };
    const placeholder = if (d.session.state == .idle) "Start debugging to evaluate expressions" else "Evaluate an expression";
    const res = try w.textInput(f, @src(), field, v.editor.gpa, &d.field, .{ .label = "Debug console expression", .placeholder = placeholder, .max_len = Session.max_expression, .on_key = .{ .ctx = &hist, .call = Hist.onKey } });
    // The keys here when opened, or asked (`debug_evaluate` with none).
    if ((p.focus_list and p.tab == .debug_console) or d.focus_field) {
        f.focus(res.id);
        p.focus_list = false;
        d.focus_field = false;
    }
    // Escape closes the panel from the transcript as from the field
    // (`list_id`, as Output's).
    p.list_id = if (f.input) |in| (if (in.focused == doc_id) doc_id else res.id) else res.id;
    if (res.submitted) {
        if (try debugging.evaluateInConsole(v, d.field.items)) {
            d.field.clearRetainingCapacity();
            p.console_follow = true;
        }
    }
}
