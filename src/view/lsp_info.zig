// SPDX-License-Identifier: MIT

//! What language servers say while you type and read (#262): signature
//! help in a popup above the caret, the document's symbols in the
//! palette (`@`, Ctrl+Shift+O) and in the side bar's Outline, the
//! workspace's symbols in the palette as you type (`#`, Ctrl+T), inlay
//! hints for the lines shown, formatting through the server
//! (`format_document`, `format_selection`), and files changed outside
//! swala told to the servers when the window gets the focus back.
//! https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_signatureHelp

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");
const Buffer = Editor.Buffer;
const Servers = @import("../lsp/Servers.zig");

const w = zui.widgets;

// --- signature help

/// After `text` was typed: a character the server says asks for
/// signature help asks; while it shows, typing asks again (in `popup`).
pub fn typed(v: *View, text: []const u8) error{OutOfMemory}!void {
    if (text.len != 1) return;
    const sv = v.servers orelse return;
    const doc = v.document orelse return;
    if (std.mem.indexOfScalar(u8, sv.signatureTriggersOf(doc), text[0]) == null) return;
    const caret = caretOf(v) catch return error.OutOfMemory;
    if (try sv.askSignature(doc, caret, text[0], sv.signature.doc != null, false)) noteAsked(v, caret);
}

/// `trigger_signature_help` (Ctrl+Shift+Space): asked at the caret.
pub fn triggerSignature(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const caret = try caretOf(v);
    if (try sv.askSignature(doc, caret, null, sv.signature.doc != null, true)) noteAsked(v, caret) else v.sayServers(sv);
}

fn noteAsked(v: *View, caret: usize) void {
    v.sig_asked_ops = v.editor.buffer.log.items.len;
    v.sig_asked_caret = caret;
}

/// The signature popup above the caret (`caret`, on screen), the
/// active parameter bold; it doesn't take the keys. While it shows, the
/// text changing or the caret moving asks again (none in reply hides
/// it); the caret before where it was asked hides it.
pub fn popup(v: *View, f: *zui.Ui.Frame, caret: zui.DrawList.Rect) !void {
    const sv = v.servers orelse return;
    const doc = v.document orelse return;
    const g = &sv.signature;
    if (g.doc != doc or g.label_len == 0) return;
    const at = caretOf(v) catch return;
    if (at < g.at -| 1) return g.close();
    if (g.asked == null and (v.editor.buffer.log.items.len != v.sig_asked_ops or at != v.sig_asked_caret)) {
        if (try sv.askSignature(doc, at, null, true, false)) noteAsked(v, at);
    }
    const label = g.label();
    const sc = f.scale;
    const run = try f.textRun(v.faces, label, v.textSize() * sc, .ltr);
    const pad = @round(f.theme.spacing.sm * sc);
    const width = @min(@ceil(run.width) + 2 * pad + @round(8 * sc), f.width * 0.8);
    // Escape or a press outside closes it: zui's popup takes those.
    var open = true;
    if (try w.beginPopup(f, @src(), &open, caret, width, caret.h + 2 * pad, .{ .side = .above, .role = .tooltip, .label = "Signature" })) |inner| {
        var spans: [1]w.RichSpan = undefined;
        const bold: []const w.RichSpan = if (g.bold) |b| blk: {
            spans[0] = .{ .start = @intCast(b[0]), .end = @intCast(b[1]), .style = .{ .bold = true } };
            break :blk &spans;
        } else &.{};
        _ = try w.richLabel(f, @src(), inner, label, bold, .{ .size = v.textSize() });
        try w.endPopup(f);
    }
    if (!open) g.close();
}

fn caretOf(v: *View) Editor.Error!usize {
    return (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
}

// --- symbols

/// `go_to_symbol` (Ctrl+Shift+O): the document's symbols in the palette.
pub fn goToSymbol(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    if (!try sv.askSymbols(doc, false, "")) return v.sayServers(sv);
    v.openPalette(.symbols) catch return error.OutOfMemory;
}

/// `go_to_workspace_symbol` (Ctrl+T): the workspace's symbols in the
/// palette, the server asked as you type.
pub fn goToWorkspaceSymbol(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const caps = sv.capsOf(doc) orelse return v.say(.info, "This file's language server is starting; try again in a moment.", .{});
    if (!caps.workspace_symbol) return v.say(.info, "This file's language server doesn't search the workspace's symbols.", .{});
    v.ws_query_hash = null;
    v.openPalette(.workspace_symbols) catch return error.OutOfMemory;
}

/// A symbol's row: indented by its depth, its kind in words.
fn rowOf(f: *zui.Ui.Frame, y: Servers.Symbol, workspace: bool) !w.PaletteItem {
    const indent = if (workspace) "" else try indentOf(f.arena, y.depth);
    return .{
        .label = try std.mem.concat(f.arena, u8, &.{ indent, y.name }),
        .detail = if (workspace)
            try std.fmt.allocPrint(f.arena, "{s}{s}{s}", .{ y.detail, if (y.detail.len > 0) " · " else "", std.fs.path.basename(y.path) })
        else if (y.detail.len > 0)
            try std.fmt.allocPrint(f.arena, "{s} · {s}", .{ kindWord(y.kind), y.detail })
        else
            kindWord(y.kind),
    };
}

fn indentOf(a: std.mem.Allocator, depth: u8) ![]const u8 {
    const out = try a.alloc(u8, @as(usize, depth) * 2);
    @memset(out, ' ');
    return out;
}

/// LSP's SymbolKind in words.
pub fn kindWord(k: u8) []const u8 {
    const words = [_][]const u8{ "", "file", "module", "namespace", "package", "class", "method", "property", "field", "constructor", "enum", "interface", "function", "variable", "constant", "string", "number", "boolean", "array", "object", "key", "null", "enum member", "struct", "event", "operator", "type parameter" };
    return if (k < words.len) words[k] else "";
}

/// The palette in a symbols mode (`v.palette_mode` `.symbols` or
/// `.workspace_symbols`); a symbol chosen is shown, its name selected.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !bool {
    const workspace = v.palette_mode == .workspace_symbols;
    const sv = v.servers orelse {
        v.palette_open = false;
        return false;
    };
    // The workspace's: asked again as the query changes, the older
    // question cancelled.
    if (workspace) if (v.document) |doc| {
        const h = std.hash.Wyhash.hash(0, v.palette_query.items);
        if (v.ws_query_hash != h) {
            v.ws_query_hash = h;
            _ = try sv.askSymbols(doc, true, v.palette_query.items);
            sv.notice = null; // no server here is said by the empty list
        }
    };
    const y = &sv.symbols;
    const list = if (y.workspace == workspace and (workspace or y.doc == v.document)) y.list else &.{};
    const items = try f.arena.alloc(w.PaletteItem, list.len);
    for (list, items) |s, *it| it.* = try rowOf(f, s, workspace);
    const placeholder = if (workspace) "Go to a symbol in the workspace" else "Go to a symbol in the file";
    // The server ranks the workspace's for the query: the palette keeps
    // its order (its filter on top is the same query).
    const chosen = try w.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .placeholder = placeholder, .return_focus = v.palette_return }) orelse return false;
    if (chosen >= list.len) return false;
    return goTo(v, list[chosen]);
}

fn goTo(v: *View, y: Servers.Symbol) !bool {
    const here = if (v.document) |d| std.mem.eql(u8, d.target, y.path) else false;
    if (!here and !v.servers.?.regularFile(y.path)) {
        v.say(.warning, "{s} isn't a file; not opened.", .{std.fs.path.basename(y.path)});
        return false;
    }
    if (!here and !try v.openFile(y.path)) return false;
    const doc = v.document orelse return false;
    const at = Servers.offsetsOf(y.place, doc);
    try v.runLocal(.{ .select = .{ .tail = at[0], .head = at[1] } });
    return true;
}

/// View › Outline (`toggle_outline`): the shown file's symbols in the
/// side bar, in the explorer's place, or hidden.
pub fn toggleOutline(v: *View) Editor.Error!void {
    if (v.outline_shown) {
        v.outline_shown = false;
        return;
    }
    v.explorer.shown = false;
    v.scm.shown = false;
    v.outline_shown = true;
    v.outline_for = null;
}

/// The Outline in `rect`: asked again when the file shown or its text
/// changes (one question at a time); a symbol chosen is shown.
pub fn buildOutline(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !bool {
    const c = f.theme.colors;
    try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
    const pad = @round(12 * f.scale);
    const sv = v.servers orelse return empty(f, rect, pad, "No language server is set for this file.");
    const doc = v.document orelse return empty(f, rect, pad, "No file is shown.");
    const ops = v.editor.buffer.log.items.len;
    const y = &sv.symbols;
    // The palette's symbols took the list's place: asked again once
    // the palette is done with them (not while: that would cancel its).
    const palette = v.palette_open and (v.palette_mode == .symbols or v.palette_mode == .workspace_symbols);
    const replaced = y.asked == null and (y.workspace or y.doc != doc);
    const stale = v.outline_for == null or v.outline_for.?[0] != doc or v.outline_for.?[1] != ops or replaced;
    if (stale and y.asked == null and !palette) if (sv.capsOf(doc)) |caps| if (caps.document_symbol) {
        if (try sv.askSymbols(doc, false, "")) v.outline_for = .{ doc, ops };
    };
    const caps = sv.capsOf(doc) orelse return empty(f, rect, pad, "The language server is starting.");
    if (!caps.document_symbol) return empty(f, rect, pad, "This file's language server doesn't list symbols.");
    if (y.workspace or y.doc != doc) return empty(f, rect, pad, "");
    if (y.list.len == 0) return empty(f, rect, pad, "No symbols in this file.");
    var sel = @min(v.outline_selected, y.list.len - 1);
    var l = try w.beginList(f, @src(), rect, y.list.len, &sel, .{ .label = "Outline" });
    while (try l.next()) |r| {
        const s = y.list[r.index];
        const indent = @as(f32, @floatFromInt(s.depth)) * @round(12 * f.scale);
        const x = r.rect.x + pad + indent;
        try w.label(f, .{ .x = x, .y = r.rect.y, .w = @max(0, r.rect.x + r.rect.w - x - pad), .h = r.rect.h }, try std.fmt.allocPrint(f.arena, "{s}  {s}", .{ s.name, kindWord(s.kind) }), .{});
    }
    const res = try l.end();
    v.outline_selected = sel;
    const k = res.pressed orelse res.activated orelse return false;
    if (k >= y.list.len) return false;
    return goTo(v, y.list[k]);
}

fn empty(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, pad: f32, text: []const u8) !bool {
    if (text.len > 0 and rect.w > 2 * pad) try w.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = rect.w - 2 * pad, .h = w.controlHeight(f) }, text, .{ .color = f.theme.colors.text_muted });
    return false;
}

// --- inlay hints

/// The lines shown, `from`..`to` in the text: their inlay hints asked
/// for (once per range and text), unless turned off.
pub fn inlayHints(v: *View, from: usize, to: usize) !void {
    const sv = v.servers orelse return;
    const doc = v.document orelse return;
    if (!v.options.inlay_hints) {
        if (sv.inlay_for != null) sv.dropInlayHints();
        return;
    }
    try sv.askInlayHints(doc, from, to);
}

// --- formatting

/// `format_document` (Ctrl+Shift+I): the server's formatting applied
/// in one step once it answers.
pub fn formatDocument(v: *View) Editor.Error!void {
    return format(v, false);
}

/// `format_selection` (Ctrl+K Ctrl+F): the first selection's lines,
/// formatted; with none, the whole file.
pub fn formatSelection(v: *View) Editor.Error!void {
    return format(v, true);
}

fn format(v: *View, selection: bool) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const sel = try v.editor.selectionsOf(Buffer.local);
    const r = sel.range(&v.editor.buffer, 0);
    const range: ?[2]usize = if (selection and r[0] != r[1]) .{ r[0], r[1] } else null;
    const tab: u32 = @intCast(@min(v.options.tab_width, 64));
    if (!try sv.askFormat(doc, range, tab, !indentsWithTabs(&v.editor.buffer))) v.sayServers(sv);
}

/// Whether the first indented line in the text's first 64 KiB starts
/// with a tab: the file's own indentation, told to the server.
fn indentsWithTabs(b: *const Buffer) bool {
    var buf: [64 << 10]u8 = undefined;
    const text = b.text.copy(0, buf[0..@min(buf.len, b.len())]);
    var at_start = true;
    for (text) |ch| {
        if (at_start and (ch == '\t' or ch == ' ')) return ch == '\t';
        at_start = ch == '\n';
    }
    return false;
}

// --- files changed outside

/// The window has the focus back: the project's files walked again, and
/// those come or gone since the last walk told to the servers.
// ponytail: created and deleted only, from the file list; a closed file
// changed by another program isn't told (its stamp isn't kept). Walked
// on the frame, as quick open does.
pub fn focusBack(v: *View) !void {
    const sv = v.servers orelse return;
    if (sv.servers.items.len == 0 or !v.hasProject()) return;
    const gpa = v.editor.gpa;
    var old_arena = v.files_arena;
    v.files_arena = null;
    defer if (old_arena) |*a| a.deinit();
    const old = v.project_files;
    try v.listProjectFiles();
    if (old_arena == null) return; // the first walk: nothing to compare
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var created: std.ArrayList([]const u8) = .empty;
    var deleted: std.ArrayList([]const u8) = .empty;
    const now = v.project_files;
    // Both sorted: one pass.
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len or j < now.len) {
        const order: std.math.Order = if (i == old.len) .gt else if (j == now.len) .lt else std.mem.order(u8, old[i], now[j]);
        switch (order) {
            .eq => {
                i += 1;
                j += 1;
            },
            .lt => {
                try deleted.append(a, try absolute(a, v, old[i]));
                i += 1;
            },
            .gt => {
                try created.append(a, try absolute(a, v, now[j]));
                j += 1;
            },
        }
    }
    try sv.filesChanged(created.items, &.{}, deleted.items);
}

fn absolute(a: std.mem.Allocator, v: *View, rel: []const u8) ![]const u8 {
    const sv = v.servers.?;
    return std.fs.path.join(a, &.{ sv.root, rel });
}
