// SPDX-License-Identifier: MIT

//! What language servers say while you type and read (#262): signature
//! help in a popup above the caret, the document's symbols in the
//! palette (`@`, Ctrl+Shift+O) and in the side bar's Outline, the
//! workspace's symbols in the palette as you type (`#`, Ctrl+T), inlay
//! hints for the lines shown, and files changed outside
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
    if (at < g.at -| 1) return sv.dismissSignature();
    if (g.asked == null and (v.editor.buffer.log.items.len != v.sig_asked_ops or at != v.sig_asked_caret)) {
        if (try sv.askSignature(doc, at, null, true, false)) noteAsked(v, at);
    }
    const label = g.label();
    const sc = f.scale;
    const run = try f.textRun(v.faces, label, v.textSize() * sc, .ltr);
    const pad = @round(f.theme.spacing.sm * sc);
    const width = @min(@ceil(run.width) + 2 * pad + @round(8 * sc), f.width * 0.8);
    const h = caret.h + 2 * pad;
    // In the window's popup layer, never a popup of its own (#479 run):
    // zui's would grab the pointer and keys, and completion's grabbing
    // popup opening beside it while you type is refused by the
    // compositor ("parent not top most surface"), ending swala. Escape
    // hides it (input.zig); the caret leaving the call does too.
    const gap = @round(f.theme.spacing.xs * sc);
    const x = @max(0, @min(caret.x, f.width - width));
    const y = if (caret.y - gap - h >= 0) caret.y - gap - h else caret.y + caret.h + gap;
    const r: zui.DrawList.Rect = .{ .x = x, .y = y, .w = width, .h = h };
    // A press outside it hides it, as a popup's would, without grabbing.
    for (f.events) |e| if (e == .pointer_button) {
        const pb = e.pointer_button;
        if (pb.pressed and !(pb.x >= r.x and pb.x < r.x + r.w and pb.y >= r.y and pb.y < r.y + r.h)) return sv.dismissSignature();
    };
    try f.pushLayer(.popup);
    defer f.popLayer() catch {};
    const radius = f.theme.radii.md * sc;
    const col = f.theme.colors;
    try f.draw(.{ .shadow = .{ .bounds = r, .color = .hexa(0x00000040), .blur = 12 * sc, .radius = .all(radius) } });
    try f.draw(.{ .rect = .{ .bounds = r, .color = col.surface, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = r, .color = if (f.theme.level == .aaa) col.border else col.control_hover, .width = @max(1, @round(sc)), .radius = .all(radius) } });
    const id = f.id(@src(), 0);
    _ = try f.interact(id, r, .{ .block = true });
    try f.beginNode(.{ .id = id, .role = .tooltip, .label = "Signature", .bounds = r });
    defer f.endNode();
    var spans: [1]w.RichSpan = undefined;
    const bold: []const w.RichSpan = if (g.bold) |b| blk: {
        spans[0] = .{ .start = @intCast(b[0]), .end = @intCast(b[1]), .style = .{ .bold = true } };
        break :blk &spans;
    } else &.{};
    const faces = f.faces;
    f.faces = v.faces;
    defer f.faces = faces;
    _ = try w.richLabel(f, @src(), .{ .x = r.x + pad, .y = r.y + pad, .w = r.w - 2 * pad, .h = r.h - 2 * pad }, label, bold, .{ .size = v.textSize() });
}

fn caretOf(v: *View) Editor.Error!usize {
    return (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
}

// --- symbols

/// `go_to_symbol` (Ctrl+Shift+O): the document's symbols in the palette.
pub fn goToSymbol(v: *View) Editor.Error!void {
    v.openPalette(.symbols) catch return error.OutOfMemory;
}

/// `go_to_workspace_symbol` (Ctrl+T): the workspace's symbols in the
/// palette, the server asked as you type.
pub fn goToWorkspaceSymbol(v: *View) Editor.Error!void {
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
    const opts = @import("palette_prefix.zig").options(v, v.palette_mode);
    const q = v.palette_query.items[@min(1, v.palette_query.items.len)..];
    // Why there's no list (#347): said as its one row, the box open.
    const why: ?[]const u8 = blk: {
        const sv = v.servers orelse break :blk "No language server is set for this file.";
        const doc = v.document orelse break :blk "No file is shown.";
        const caps = sv.capsOf(doc) orelse break :blk "This file's language server is starting.";
        if (workspace and !caps.workspace_symbol) break :blk "This file's language server doesn't search the workspace's symbols.";
        if (!workspace and !caps.document_symbol) break :blk "This file's language server doesn't list symbols.";
        break :blk null;
    };
    if (why) |t| {
        const row = [_]w.PaletteItem{.{ .label = t }};
        var o = opts;
        o.match_from = v.palette_query.items.len; // shown whatever's typed
        // Chosen: said, not silence.
        if (try w.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &row, o) != null) v.say(.info, "{s}", .{t});
        return false;
    }
    const sv = v.servers.?;
    const doc = v.document.?;
    if (workspace) {
        // The workspace's: asked again as the query changes, the older
        // question cancelled.
        const h = std.hash.Wyhash.hash(0, q);
        // Kept only once the server took the query: one asked while it
        // (re)starts is asked again until it does.
        if (v.ws_query_hash != h) {
            if (try sv.askSymbols(doc, true, q)) v.ws_query_hash = h;
            sv.notice = null; // no server here is said by the empty list
        }
    } else if (asksFile(v, sv, doc)) {
        // The file's: asked once its list isn't this file's as it is.
        _ = try sv.askSymbols(doc, false, "");
        sv.notice = null;
    }
    const y = &sv.symbols;
    const list = if (y.workspace == workspace and (workspace or y.doc == v.document)) y.list else &.{};
    const items = try f.arena.alloc(w.PaletteItem, list.len);
    for (list, items) |s, *it| it.* = try rowOf(f, s, workspace);
    // The server ranks the workspace's for the query: the palette keeps
    // its order (its filter on top is the same query).
    const chosen = try w.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, opts) orelse return false;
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
    @import("places.zig").clearFor(v, .outline);
    v.outline_shown = true;
    v.outline_for = null;
}

/// The Outline in `rect`: asked again when the file shown or its text
/// changes (one question at a time); a symbol chosen is shown.
pub fn buildOutline(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !bool {
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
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

// --- files changed outside

/// The window was left: the project's files as they are, when there's no
/// list yet, for the focus back to compare against.
pub fn focusLost(v: *View) !void {
    // One of this folder's kept; another folder's taken anew.
    if (v.watch_arena != null and std.mem.eql(u8, v.watch_root, v.project.root)) return;
    const sv = v.servers orelse return;
    if (sv.servers.items.len == 0 or v.project.root.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    errdefer arena.deinit();
    const files = try v.walkProject(arena.allocator()) orelse {
        arena.deinit();
        return;
    };
    v.watch_root = try arena.allocator().dupe(u8, v.project.root);
    if (v.watch_arena) |*old| old.deinit();
    v.watch_arena = arena;
    v.watch_files = files;
}

/// The window has the focus back: the project's files walked again, and
/// those come or gone since the last walk told to the servers. The files
/// compared against are their own (`View.watch_files`, taken when the
/// window was first left), not quick open's list; a walk that fails
/// tells nothing and keeps them.
// ponytail: created and deleted only, from the file list; a closed file
// changed by another program isn't told (its stamp isn't kept). Walked
// on the frame, as quick open does.
pub fn focusBack(v: *View) !void {
    const sv = v.servers orelse return;
    if (sv.servers.items.len == 0 or v.project.root.len == 0) return;
    const gpa = v.editor.gpa;
    var next: std.heap.ArenaAllocator = .init(gpa);
    var kept = false; // `next` is the view's once stored
    errdefer if (!kept) next.deinit();
    const now = try v.walkProject(next.allocator()) orelse {
        next.deinit();
        return;
    };
    const root = try next.allocator().dupe(u8, v.project.root);
    const old_arena = v.watch_arena;
    const old = v.watch_files;
    const same = std.mem.eql(u8, v.watch_root, root);
    v.watch_arena = next;
    v.watch_files = now;
    v.watch_root = root;
    kept = true;
    var had = old_arena orelse return; // the first walk: nothing to compare
    defer had.deinit();
    if (!same) return; // another folder's: nothing to compare either
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var created: std.ArrayList([]const u8) = .empty;
    var deleted: std.ArrayList([]const u8) = .empty;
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

/// Whether the file's symbols are asked for now: its list isn't this
/// file's as it is (or the last answer failed and the list just opened),
/// and no question for them waits; one for the workspace's is replaced
/// (#556 review).
fn asksFile(v: *View, sv: *Servers, doc: *const @import("../Document.zig")) bool {
    const fresh = v.symbols_fresh;
    v.symbols_fresh = false;
    if (sv.symbols.asked) |a| if (a.at == 0) return false;
    const y = &sv.symbols;
    return y.workspace or y.doc != doc or y.ops != doc.editor.buffer.log.items.len or (y.failed and fresh);
}
