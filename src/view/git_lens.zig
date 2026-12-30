// SPDX-License-Identifier: MIT
//! Git lenses (#576): above each of the shown file's symbols (functions,
//! methods, types: its language server's document symbols, the outline's)
//! the latest change among its lines, "Ada, 2 days ago", and when more
//! than one person wrote them, "3 authors"; from the file's blame
//! (`blaming.zig`), worked out again only when the blame, the symbols or
//! the text change. The first pressed opens that commit's changes, the
//! second lists the authors by their share of the lines. `git_code_lens`
//! (off unless set, per language too).
//! LSP document symbols: https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_documentSymbol

const std = @import("std");
const View = @import("../view.zig").View;
const blaming = @import("blaming.zig");
const blame = @import("../git/blame.zig");
const object = @import("../git/object.zig");
const lenses = @import("../lenses.zig");
const Servers = @import("../lsp/Servers.zig");

/// The lenses' source in `Editor.lenses`.
pub const source = "git";

/// LSP SymbolKinds given a lens: class, method, constructor, enum,
/// interface, function, struct.
const kinds = [_]u8{ 5, 6, 9, 10, 11, 12, 23 };

/// A lens's command: which one, and its symbol's lines (0-based, its
/// first and last, the text then).
const Action = struct { authors: bool = false, oid: []const u8 = "", from: u32 = 0, to: u32 = 0 };

/// Whether the shown file wants git lenses.
pub fn wanted(v: *View) bool {
    const fs = v.files orelse return false;
    const d = v.document orelse return false;
    for (fs.list.items) |o| if (&o.doc == d) return fs.config.gitCodeLens(if (o.language) |l| l.names[0] else null);
    return false;
}

/// Each frame, before the lens rows are laid out: the shown file's
/// symbols asked when they aren't its own as it is (not while the palette
/// lists symbols: that would cancel its question), and the lenses set
/// again when the symbols, the blame or the text moved.
pub fn refresh(v: *View) error{OutOfMemory}!void {
    if (!wanted(v) or !v.options.code_lens) return v.editor.lenses.clear(source);
    const s = v.blame orelse return;
    const sv = v.servers orelse return;
    const doc = v.document orelse return;
    const ops = v.editor.buffer.log.items.len;
    const y = &sv.symbols;
    const palette = v.palette_open and (v.palette_mode == .symbols or v.palette_mode == .workspace_symbols);
    const replaced = y.asked == null and (y.workspace or y.doc != doc);
    const stale = s.lens_asked == null or s.lens_asked.?[0] != @intFromPtr(doc) or s.lens_asked.?[1] != ops or replaced;
    // Not while typing: asked once the text rests.
    if (stale and y.asked == null and !palette and !blaming.typing(s, s.last_ms)) if (sv.capsOf(doc)) |caps| if (caps.document_symbol) {
        if (try sv.askSymbols(doc, false, "")) s.lens_asked = .{ @intFromPtr(doc), ops };
        sv.notice = null;
    };
    if (y.workspace or y.doc != doc) return;
    const key: [4]u64 = .{ @intFromPtr(doc), y.serial, ops, s.gen };
    if (std.mem.eql(u64, &key, &s.lens_key)) return;
    s.lens_key = key;
    try set(v, s, y.list);
}

/// The lenses for `symbols` from the blame as it is.
fn set(v: *View, s: *blaming.State, symbols: []const Servers.Symbol) error{OutOfMemory}!void {
    const b = &v.editor.buffer;
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var items: std.ArrayList(lenses.Input) = .empty;
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (symbols) |sym| {
        if (std.mem.indexOfScalar(u8, &kinds, sym.kind) == null) continue;
        const range = sym.range orelse sym.place.range;
        const from = range.start.line;
        // A server's range cut to the text (#576 review).
        const to = cut(s, from, range.end.line) orelse continue;
        var latest: ?*const blame.Commit = null;
        var uncommitted = false;
        names.clearRetainingCapacity();
        for (from..@as(usize, to) + 1) |line| {
            switch (try blaming.commitAt(v, line) orelse continue) {
                .uncommitted => {
                    uncommitted = true;
                    try names.put(a, "You", {});
                },
                .commit => |c| {
                    if (latest == null or c.time > latest.?.time) latest = c;
                    try names.put(a, c.author, {});
                },
            }
        }
        if (latest == null and !uncommitted) continue;
        const at = b.text.lineStart(from) orelse continue;
        const title = if (uncommitted)
            "You, not committed yet"
        else
            try std.fmt.allocPrint(a, "{s}, {s}", .{ latest.?.author, blaming.ago(a, s, latest.?) });
        const oid: []const u8 = if (!uncommitted) try a.dupe(u8, &object.hex(latest.?.oid)) else "";
        try items.append(a, .{ .line_start = at, .title = title, .command = try std.json.Stringify.valueAlloc(a, Action{ .oid = oid, .from = from, .to = to }, .{}) });
        if (names.count() > 1) try items.append(a, .{
            .line_start = at,
            .title = try std.fmt.allocPrint(a, "{d} authors", .{names.count()}),
            .command = try std.json.Stringify.valueAlloc(a, Action{ .authors = true, .from = from, .to = to }, .{}),
        });
    }
    v.editor.lenses.set(b, source, items.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// A git lens pressed: the commit's changes (Review Changes), or the
/// authors of the symbol's lines by their share. Why not, else null.
pub fn press(v: *View, lens: lenses.Lens) error{OutOfMemory}!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const act = std.json.parseFromSliceLeaky(Action, a, lens.command, .{}) catch return "That lens can't run.";
    if (!act.authors) {
        if (act.oid.len == 0) return "Those lines aren't committed yet.";
        const oid = object.parseHex(act.oid) orelse return "That lens can't run.";
        blaming.openCommit(v, oid);
        return null;
    }
    const shares = try authorsOf(v, a, act.from, act.to);
    if (shares.len == 0) return "No blame for those lines.";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Written by ");
    for (shares, 0..) |sh, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "{s} ({d}%)", .{ sh.name, sh.percent });
    }
    v.say(.info, "{s}.", .{out.items});
    // Who wrote what came to be: the file's history (#578).
    try @import("file_history.zig").show(v, null);
    return null;
}

/// `from`..`to`'s last line within the blamed text; null when `from`
/// is past it.
fn cut(s: *const blaming.State, from: u32, to: u32) ?u32 {
    const n = s.map.items.len;
    if (from >= n) return null;
    return @intCast(@min(@max(from, to), n - 1));
}

pub const Share = struct { name: []const u8, lines: u32, percent: u32 };

/// The authors of lines `from`..`to` (0-based, both in), most lines
/// first; "You" for lines not committed yet.
pub fn authorsOf(v: *View, a: std.mem.Allocator, from: u32, to: u32) error{OutOfMemory}![]Share {
    var counts: std.StringArrayHashMapUnmanaged(u32) = .empty;
    var total: u32 = 0;
    const s = v.blame orelse return &.{};
    const last = cut(s, from, to) orelse return &.{};
    for (from..@as(usize, last) + 1) |line| {
        const name = switch (try blaming.commitAt(v, line) orelse continue) {
            .uncommitted => "You",
            .commit => |c| c.author,
        };
        const g = try counts.getOrPut(a, name);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
        total += 1;
    }
    const out = try a.alloc(Share, counts.count());
    for (counts.keys(), counts.values(), out) |k, n, *sh| sh.* = .{ .name = k, .lines = n, .percent = @intCast(@divTrunc(@as(u64, n) * 100 + total / 2, @max(total, 1))) };
    std.mem.sort(Share, out, {}, struct {
        fn more(_: void, x: Share, y: Share) bool {
            return x.lines > y.lines;
        }
    }.more);
    return out;
}
