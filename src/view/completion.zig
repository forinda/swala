// SPDX-License-Identifier: MIT

//! Completion at the caret (#226): a popup list under the caret, filled
//! by the file's language server (`textDocument/completion`, LSP 3.17
//! §3.15.17), else by the words of the open files. It opens on Ctrl+Space
//! (`trigger_completion`), on a character the server says asks for it,
//! or once `min_chars` of a word are typed; typing refilters it (zui's
//! fuzzy ranking); Up/Down/Page move, Enter or Tab accept, Escape, a
//! character that ends the word or the caret leaving it close it. The
//! text keeps the focus, as zui's combobox does.
//! The snippets offered in the file's language (#558) are rows too, after
//! the others, by their prefixes; a snippet row, or a server's snippet
//! item, goes in with its tab stops to fill in (`snippeting.zig`).
// ponytail: documentation is the item's as it came (no
// completionItem/resolve); the minimum is a constant, not a setting.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Document = @import("../Document.zig");
const Editor = @import("../Editor.zig");
const Buffer = Editor.Buffer;
const Servers = @import("../lsp/Servers.zig");
const lucide = zui.icons.lucide;

/// Characters of a word typed before it opens by itself.
pub const min_chars = 2;
/// Words gathered from the open files, at most.
pub const max_words = 5000;
/// Bytes of each open file read for words, at most.
pub const max_scan = 1 << 20;
/// Rows offered, at most.
pub const max_rows = 50;
/// Rows shown at once; the rest scroll.
const visible_rows = 10;
/// A word longer than this isn't completed.
const max_word = 256;

pub const State = struct {
    open: bool = false,
    doc: ?*Document = null,
    /// Where the word being completed starts.
    start: usize = 0,
    /// The row chosen, among `shown`.
    selected: usize = 0,
    /// The rows from the server's answer (else from `words`).
    server: bool = false,
    /// The candidates shown last frame, best first: what the keys act on.
    shown: std.ArrayList(u32) = .empty,
    /// The snippets' first index when `shown` was ranked: a server's
    /// answer since moves them (#568 review), the rows keep theirs.
    shown_base: usize = 0,
    words_arena: ?std.heap.ArenaAllocator = null,
    words: []const []const u8 = &.{},
    /// The query the rows were ranked for: a new one selects the first.
    query_hash: u64 = 0,
    /// A word that came up empty (or grew past `max_word`): typing on in
    /// it doesn't open it again, so a keystroke there asks nothing.
    spent: ?struct { doc: *Document, start: usize } = null,
    /// The snippets offered when it opened (#558), a row per prefix,
    /// after the others; copied, as the set may be read again.
    snips: []const Snip = &.{},
    snips_arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.shown.deinit(gpa);
        if (s.words_arena) |*a| a.deinit();
        if (s.snips_arena) |*a| a.deinit();
        s.* = .{};
    }
};

/// A snippet's row: one of its prefixes.
pub const Snip = struct { prefix: []const u8, name: []const u8, body: []const u8 };

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn caretOf(v: *View) usize {
    return (v.editor.selectionsOf(Buffer.local) catch return 0).caret(&v.editor.buffer, 0);
}

fn wordStart(b: *const Buffer, at: usize) usize {
    var i = at;
    while (i > 0 and at - i < max_word and wordChar(b.text.byteAt(i - 1))) i -= 1;
    return i;
}

/// Opens it at the caret (`trigger`: the character typed that asked).
pub fn open(v: *View, by: ?u8) error{OutOfMemory}!void {
    const s = &v.completion;
    const doc = v.document orelse return;
    const caret = caretOf(v);
    s.open = true;
    s.spent = null;
    s.doc = doc;
    s.start = if (by != null) caret else wordStart(&v.editor.buffer, caret);
    s.selected = 0;
    s.query_hash = 0;
    s.server = if (v.servers) |sv| try sv.askCompletion(doc, caret, by) else false;
    if (!s.server) try gatherWords(v);
    try gatherSnips(v);
}

fn gatherSnips(v: *View) error{OutOfMemory}!void {
    const s = &v.completion;
    const gpa = v.editor.gpa;
    if (s.snips_arena) |*a| a.deinit();
    s.snips_arena = .init(gpa);
    s.snips = &.{};
    const a = s.snips_arena.?.allocator();
    var list: std.ArrayList(*const @import("../snippets.zig").Snippet) = .empty;
    try @import("snippeting.zig").offered(v, a, &list);
    var out: std.ArrayList(Snip) = .empty;
    for (list.items) |sn| for (sn.prefixes) |p| if (out.items.len < max_words)
        try out.append(a, .{ .prefix = try a.dupe(u8, p), .name = try a.dupe(u8, sn.name), .body = try a.dupe(u8, sn.body) });
    s.snips = out.items;
}

/// Closes it.
pub fn close(v: *View) void {
    v.completion.open = false;
    v.completion.shown.clearRetainingCapacity();
}

/// The `trigger_completion` command (Ctrl+Space).
pub fn trigger(v: *View) Editor.Error!void {
    return open(v, null);
}

/// After `text` was typed at the caret: opens, asks again or closes.
pub fn typed(v: *View, text: []const u8) error{OutOfMemory}!void {
    const s = &v.completion;
    if (!v.options.completion or text.len == 0) return;
    const last = text[text.len - 1];
    if (v.servers) |sv| if (v.document) |doc| if (text.len == 1 and std.mem.indexOfScalar(u8, sv.triggersOf(doc), last) != null)
        return open(v, last);
    if (!wordChar(last)) return close(v);
    const caret = caretOf(v);
    if (s.open) {
        // An answer the server says is cut short: asked again once the
        // file's own server answered, add-ons not waited for.
        if (s.server) if (v.servers) |sv| if (sv.completion.incomplete and sv.completion.id == null) {
            _ = try sv.askCompletion(s.doc.?, caret, null);
        };
        return;
    }
    const start = wordStart(&v.editor.buffer, caret);
    if (s.spent) |w| if (w.doc == v.document and w.start == start) return;
    if (caret - start >= min_chars) try open(v, null);
}

fn spend(v: *View) void {
    const s = &v.completion;
    if (s.doc) |d| s.spent = .{ .doc = d, .start = s.start };
    close(v);
    // Gathered again when it next opens.
    if (s.words_arena) |*a| a.deinit();
    s.words_arena = null;
    s.words = &.{};
}

/// A key while it's open: whether it took it.
pub fn key(v: *View, k: zui.Event.Key) Editor.Error!bool {
    const s = &v.completion;
    if (!s.open or !k.pressed or @as(u8, @bitCast(k.mods)) != 0) return false;
    const n = s.shown.items.len;
    switch (k.sym) {
        .escape => close(v),
        .down => if (n > 0) {
            s.selected = (s.selected + 1) % n;
        } else return false,
        .up => if (n > 0) {
            s.selected = (s.selected + n - 1) % n;
        } else return false,
        .page_down => if (n > 0) {
            s.selected = @min(n - 1, s.selected + visible_rows);
        } else return false,
        .page_up => if (n > 0) {
            s.selected -|= visible_rows;
        } else return false,
        .enter, .tab => if (n > 0) try accept(v, s.selected) else return false,
        else => return false,
    }
    return true;
}

/// The words of the open files, the shown one first.
fn gatherWords(v: *View) error{OutOfMemory}!void {
    const s = &v.completion;
    if (s.words_arena) |*a| a.deinit();
    s.words_arena = .init(v.editor.gpa);
    const a = s.words_arena.?.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    var scratch: [max_word]u8 = undefined;
    const caret = caretOf(v);
    const own_start = wordStart(&v.editor.buffer, caret);
    var texts: std.ArrayList(*const Buffer) = .empty;
    try texts.append(a, &v.editor.buffer);
    if (v.files) |files| for (files.list.items) |o| if (&o.doc.editor.buffer != &v.editor.buffer) try texts.append(a, &o.doc.editor.buffer);
    for (texts.items) |b| {
        const end = @min(b.len(), max_scan);
        var i: usize = 0;
        while (i < end and out.items.len < max_words) {
            if (!wordChar(b.text.byteAt(i))) {
                i += 1;
                continue;
            }
            const from = i;
            while (i < end and wordChar(b.text.byteAt(i))) i += 1;
            // The word being typed isn't offered for itself.
            if (b == &v.editor.buffer and from == own_start) continue;
            const n = i - from;
            if (n < 3 or n > max_word or std.ascii.isDigit(b.text.byteAt(from))) continue;
            const w = b.text.copy(from, scratch[0..n]);
            if (!std.unicode.utf8ValidateSlice(w)) continue;
            const got = try seen.getOrPut(a, w);
            if (got.found_existing) continue;
            const kept = try a.dupe(u8, w);
            got.key_ptr.* = kept;
            try out.append(a, kept);
        }
    }
    s.words = out.items;
}

/// The candidates: the server's items or the words, then the snippets.
const Candidates = struct {
    items: []const Servers.Completion.Item = &.{},
    words: []const []const u8 = &.{},
    snips: []const Snip = &.{},
    query: []const u8,

    pub fn label(c: Candidates, k: usize) ?[]const u8 {
        if (k >= c.base()) return c.snips[k - c.base()].prefix;
        if (c.items.len > 0) return c.items[k].filter;
        const w = c.words[k];
        return if (std.mem.eql(u8, w, c.query)) null else w;
    }

    /// How many rows come before the snippets'.
    fn base(c: Candidates) usize {
        return if (c.items.len > 0) c.items.len else c.words.len;
    }

    fn count(c: Candidates) usize {
        return c.base() + c.snips.len;
    }
};

fn candidates(v: *View, query: []const u8) ?Candidates {
    const s = &v.completion;
    if (!s.server) return .{ .words = s.words, .snips = s.snips, .query = query };
    const sv = v.servers orelse return null;
    const c = &sv.completion;
    if (c.doc != s.doc) return null;
    return .{ .items = c.items, .snips = s.snips, .query = query };
}

/// The rows' kind icon (LSP's CompletionItemKind).
fn kindIcon(kind: u8) zui.icons.Icon {
    return switch (kind) {
        2, 3, 4 => lucide.square_function,
        5, 10 => lucide.tag,
        6, 12, 21 => lucide.variable,
        7, 8, 13, 22, 25 => lucide.box,
        9 => lucide.braces,
        14 => lucide.hash,
        15 => lucide.code,
        17 => lucide.file,
        19 => lucide.folder,
        else => lucide.text,
    };
}

/// The popup under `anchor` (the caret's rect) while open.
pub fn popup(v: *View, f: *zui.Ui.Frame, anchor: zui.DrawList.Rect) !void {
    const s = &v.completion;
    if (!s.open) return;
    const doc = v.document orelse return close(v);
    if (doc != s.doc) return close(v);
    const b = &v.editor.buffer;
    const caret = caretOf(v);
    if (caret < s.start) return close(v);
    if (caret - s.start > max_word) return spend(v);
    const query = b.text.copy(s.start, try f.arena.alloc(u8, caret - s.start));
    for (query) |c| if (!wordChar(c)) return close(v);
    const cands = candidates(v, query) orelse return close(v);
    const waiting = s.server and v.servers.?.completion.waiting();
    const id = f.id(@src(), 0);
    const ranked = try f.rank(id, query, cands.count(), cands);
    const n = @min(ranked.len, max_rows);
    s.shown.clearRetainingCapacity();
    try s.shown.ensureTotalCapacity(v.editor.gpa, n);
    for (ranked[0..n]) |k| s.shown.appendAssumeCapacity(@intCast(k));
    s.shown_base = cands.base();
    const hash = std.hash.Wyhash.hash(@intFromBool(s.server), query);
    if (hash != s.query_hash) s.selected = 0;
    s.query_hash = hash;
    if (n == 0) {
        if (!waiting) spend(v);
        return;
    }
    s.selected = @min(s.selected, n - 1);
    const sc = f.scale;
    const c = f.theme.colors;
    const row_h = zui.widgets.controlHeight(f);
    const pad = @round(f.theme.spacing.sm * sc);
    const w = @round(@min(f.width * 0.6, 420 * sc));
    const rows: f32 = @floatFromInt(@min(n, visible_rows));
    const pop = (try zui.widgets.beginPopup(f, @src(), &s.open, anchor, w, rows * row_h + 2 * pad, .{ .label = "Suggestions" })) orelse {
        s.shown.clearRetainingCapacity();
        return;
    };
    const inner = pop.rect;
    var sel = s.selected;
    var l = try zui.widgets.beginList(f, @src(), inner, n, &sel, .{ .label = "Suggestions", .row_h = row_h / sc, .focusable = false });
    const pad_x = @round(f.theme.spacing.sm * sc);
    const icon_w = @round(16 * sc);
    while (try l.next()) |row| {
        const k = s.shown.items[row.index];
        const name, const detail, const kind = if (k >= cands.base()) .{ cands.snips[k - cands.base()].prefix, cands.snips[k - cands.base()].name, @as(u8, 15) } else if (cands.items.len > 0) .{ cands.items[k].label, cands.items[k].detail, cands.items[k].kind } else .{ cands.words[k], "", @as(u8, 1) };
        f.semantics.nodes.items[row.node].label = name;
        // A snippet's row says so, and which (#558 review): prefixes repeat.
        if (k >= cands.base()) f.semantics.nodes.items[row.node].description = try std.fmt.allocPrint(f.arena, "Snippet: {s}", .{detail});
        const r = row.inner();
        try zui.widgets.icon(f, .{ .x = r.x + pad_x, .y = r.y, .w = icon_w, .h = r.h }, kindIcon(kind), .{ .size = 16, .color = c.text_muted });
        const text_x = r.x + 2 * pad_x + icon_w;
        const detail_w = if (detail.len > 0) @round(@min(r.w * 0.4, 160 * sc)) else 0;
        try zui.widgets.labelDraw(f, .{ .x = text_x, .y = r.y, .w = @max(0, r.x + r.w - text_x - detail_w - pad_x), .h = r.h }, name, .{ .highlight = try matched(f, query, name) });
        if (detail_w > 0) try zui.widgets.labelDraw(f, .{ .x = r.x + r.w - detail_w - pad_x, .y = r.y, .w = detail_w, .h = r.h }, detail, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
    }
    const res = try l.end();
    s.selected = sel;
    try pop.end();
    if (res.pressed) |k| if (k < n) try accept(v, k);
    // The chosen item's documentation beside the list.
    if (s.open and cands.items.len > 0 and s.selected < s.shown.items.len and s.shown.items[s.selected] < cands.items.len) {
        const item = cands.items[s.shown.items[s.selected]];
        if (item.doc.len > 0) try docPopup(f, item.doc, .{ .x = anchor.x, .y = anchor.y + anchor.h, .w = w, .h = rows * row_h + 2 * pad });
    }
}

fn docPopup(f: *zui.Ui.Frame, text: []const u8, beside: zui.DrawList.Rect) !void {
    const sc = f.scale;
    const pad = @round(f.theme.spacing.sm * sc);
    // Beside the list where there's room, else under it, as wide.
    const right = beside.x + beside.w + 360 * sc <= f.width;
    const w = if (right) @round(360 * sc) else beside.w;
    const shown = try @import("hover.zig").plainHover(f.arena, text);
    const content = try zui.widgets.richLabelContent(f, shown, &.{}, .{});
    const h: f32 = @floatCast(@round(@min(content.height(content.ctx, w - 2 * pad) + 2 * pad, f.height * 0.5)));
    var open_doc = true;
    if (try zui.widgets.beginPopup(f, @src(), &open_doc, beside, w, h, .{ .side = if (right) .right else .below, .role = .tooltip, .label = "Documentation" })) |pop| {
        const r = pop.rect;
        _ = try zui.widgets.richLabel(f, @src(), r, shown, &.{}, .{});
        try pop.end();
    }
}

/// The letters of `text` the query matched, in the accent.
fn matched(f: *zui.Ui.Frame, query: []const u8, text: []const u8) error{OutOfMemory}![]const zui.text.run.Colored {
    const at = try zui.text.fuzzy.positions(f.arena, query, text) orelse return &.{};
    const lit = try f.arena.alloc(zui.text.run.Colored, at.len);
    for (at, lit) |p, *h| h.* = .{ .start = @intCast(p), .end = @intCast(p + zui.text.utf8.decode(text[p..]).len), .color = f.theme.colors.accent };
    return lit;
}

/// The rows shown, as JSON: `{"open":…,"items":[{"label","kind","detail"}]}`.
pub fn json(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const s = &v.completion;
    const Row = struct { label: []const u8, kind: u8, detail: []const u8 };
    const rows = try arena.alloc(Row, s.shown.items.len);
    const items: []const Servers.Completion.Item = if (s.server) if (v.servers) |sv| sv.completion.items else &.{} else &.{};
    var n: usize = 0;
    const base = s.shown_base;
    for (s.shown.items) |k| {
        if (k >= base) {
            if (k - base >= s.snips.len) continue;
            rows[n] = .{ .label = s.snips[k - base].prefix, .kind = 15, .detail = s.snips[k - base].name };
        } else if (s.server) {
            if (k >= items.len) continue;
            rows[n] = .{ .label = items[k].label, .kind = items[k].kind, .detail = items[k].detail };
        } else {
            if (k >= s.words.len) continue;
            rows[n] = .{ .label = s.words[k], .kind = 1, .detail = "" };
        }
        n += 1;
    }
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .open = s.open, .items = rows[0..n] }, .{})});
}

/// Accepts row `row`: its text in place of the word, its extra edits
/// with it, one undo step; the caret after it (or at a snippet's `$0`).
pub fn accept(v: *View, row: usize) Editor.Error!void {
    const s = &v.completion;
    if (row >= s.shown.items.len) return;
    // Only into the document it was opened for, while it's shown: the
    // rows' offsets are that text's.
    if (s.doc == null or v.document != s.doc) return close(v);
    if (s.server) if (v.servers) |sv| if (sv.completion.doc != s.doc) return close(v);
    const k = s.shown.items[row];
    const b = &v.editor.buffer;
    const caret = caretOf(v);
    // Moved before the word in this frame (Home, then Enter; #568
    // review): nothing to replace.
    if (caret < s.start or caret > b.len()) return close(v);
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var main: Buffer.Edit = .{ .from = s.start, .to = caret, .text = "" };
    var body: ?[]const u8 = null;
    const base = s.shown_base;
    if (k >= base) {
        // A snippet (#558): in place of the word typed, its tab stops next.
        if (k - base >= s.snips.len) return close(v);
        const sn = s.snips[k - base];
        const owned = try a.dupe(u8, sn.body);
        close(v);
        try v.run(.{ .select = .{ .tail = caret, .head = caret } });
        return @import("snippeting.zig").expand(v, null, owned, caret - s.start);
    }
    if (s.server) {
        const sv = v.servers orelse return close(v);
        const items = sv.completion.items;
        if (k >= items.len) return close(v);
        const it = items[k];
        if (it.range) |r| main = .{ .from = @min(r.from, caret), .to = @max(@min(r.to, b.len()), caret), .text = "" };
        if (it.snippet) body = try a.dupe(u8, it.text) else main.text = it.text;
        for (it.extra) |x| if (x.to <= b.len() and x.from <= x.to and (x.to <= main.from or x.from >= main.to)) try edits.append(a, x);
    } else {
        if (k >= s.words.len) return close(v);
        main.text = s.words[k];
    }
    try edits.append(a, main);
    std.mem.sort(Buffer.Edit, edits.items, {}, struct {
        fn lt(_: void, x: Buffer.Edit, y: Buffer.Edit) bool {
            return x.from < y.from;
        }
    }.lt);
    // Overlapping extra edits: only the item's own goes in.
    for (edits.items[1..], 0..) |e, i| if (e.from < edits.items[i].to) {
        edits.clearRetainingCapacity();
        try edits.append(a, main);
        break;
    };
    // Where the caret goes: after the item's text, moved by the extra
    // edits before it.
    var shift: isize = 0;
    for (edits.items) |e| if (e.from < main.from) {
        shift += @as(isize, @intCast(e.text.len)) - @as(isize, @intCast(e.to - e.from));
    };
    close(v);
    if (body) |text| {
        // A server's snippet over the item's range, its tab stops to fill
        // in, the extra edits in the same undo step.
        var others: std.ArrayList(Buffer.Edit) = .empty;
        for (edits.items) |e| if (e.from != main.from or e.to != main.to) try others.append(a, e);
        try v.run(.{ .select = .{ .tail = main.to, .head = main.to } });
        return @import("snippeting.zig").expandWith(v, null, text, main.to - main.from, others.items);
    }
    const at: usize = @intCast(@as(isize, @intCast(main.from)) + shift + @as(isize, @intCast(main.text.len)));
    b.edit(Buffer.local, edits.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    try v.run(.{ .select = .{ .tail = at, .head = at } });
}

const testing = std.testing;
