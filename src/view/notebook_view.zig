// SPDX-License-Identifier: MIT

//! The notebook view (#320, E46): an `.ipynb` file shown as a column of
//! cells in its text's place, as Jupyter and VS Code show it. Code cells
//! are editors (zui's text area over the cell's `Buffer`, colored by the
//! notebook language's lexer), Markdown cells are drawn as Markdown
//! (`markdown_blocks.zig`) until edited. The keys are VS Code's: in a
//! cell, Escape leaves it; on the list of cells, Enter edits, Up and
//! Down (J, K) move, A and B add a cell above and below, D D deletes, M,
//! Y and R make it Markdown, code and raw, Alt+Up and Alt+Down move it,
//! Ctrl+Enter runs it and Shift+Enter runs it and goes to the next.
//! Every one is a named command (`names`). Screen readers get a list,
//! "Cells", each item labelled "Code cell 3", "Markdown cell 4".
//!
//! The file stays a `Document`: its text is the notebook's JSON, and the
//! notebook (`notebook.zig`) is read from it. What's typed in a cell is an
//! op on the cell's buffer (its own undo, by author) and is written into
//! the document's text at once, as the bytes of that cell's source alone
//! (`Notebook.sourceAt`), so saving, hot exit, the tab's modified mark and
//! Save Changes? are the document's as for any file. A cell added,
//! moved, deleted or retyped (and outputs, #321) writes the notebook
//! again, one op. The document's text changed any other way (its JSON
//! shown and edited, a reload from disk, an undo on the list) reads it
//! again. Running cells (#321) plugs in as `View.notebook_runner`.
//!
//! Large notebooks: heights are kept per cell, only the cells in view
//! are drawn (and lexed), a Markdown cell is parsed again only when its
//! text changes.
// ponytail: a cell's carets are the text area's (zui's), not the
// buffer's selections: no find, language server, vim or more than zui's
// 32 carets in a cell. zui would need a text area over an app's text
// model (rope and selections) for the editor's own view in each cell.
// ponytail: a code cell's lines wrap at its width as zui's text area
// wraps; its height follows a frame later.
// ponytail: only the cells in view are in the semantic tree (a screen
// reader's list holds those); moving with the keys brings each into it.
// ponytail: an undo on the list of cells (Ctrl+Z there) undoes the
// document's last change and reads the notebook again: the cells' own
// undo histories start over.

const std = @import("std");
const zui = @import("zui");
const nbm = @import("../notebook.zig");
const md = @import("../markdown.zig");
const md_blocks = @import("../markdown_blocks.zig");
const lexer = @import("../syntax/lexer.zig");
const languages = @import("../syntax/languages.zig");
const format = @import("../format.zig");
const Buffer = @import("../Buffer.zig");
const Document = @import("../Document.zig");
const View = @import("../view.zig").View;
const outputs = @import("notebook_outputs.zig");
const Rect = zui.DrawList.Rect;
const log = std.log.scoped(.notebook);

/// Runs cells (#321): a kernel's client. Set as `View.notebook_runner`;
/// asked to run cell `index` of `page`'s notebook, whose `run` state is
/// set to `queued` first. It adds outputs through `Notebook`'s
/// `clearOutputs`, `appendOutput`, `appendStream`, `setExecutionCount`,
/// sets `Cell.run` back to `idle` when done, and wakes the window
/// (`Ui.wake`): the page writes what changed into the file's text in the
/// next frame. `interrupt` stops what runs.
pub const Runner = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, page: *Page, index: usize) void,
    interrupt: ?*const fn (ctx: *anyopaque, page: *Page) void = null,
};

/// One open notebook's page: the notebook read from its document, and
/// what the view keeps of each cell.
pub const Page = struct {
    gpa: std.mem.Allocator,
    nb: ?nbm.Notebook = null,
    damage: nbm.Damage = .{},
    /// The document's `Buffer.changes` the notebook stands for.
    read_at: usize = std.math.maxInt(usize),
    /// `Notebook.generation` last written into the document.
    written: usize = 0,
    /// Its JSON shown as text instead (`notebook_toggle_json`).
    as_text: bool = false,
    selected: usize = 0,
    /// The selected cell's editor has the keys; else the list does.
    editing: bool = false,
    /// The first D of D D.
    d_pending: bool = false,
    /// The keys to give next frame.
    focus: enum { none, list, cell } = .list,
    /// Scroll the selected cell into view next frame.
    reveal: bool = false,
    /// By `Cell.serial`, never by address: a cell deleted and one made
    /// later can share it.
    views: std.AutoHashMapUnmanaged(u64, CellView) = .empty,
    /// Each cell's top from the column's top, and the whole height.
    tops: std.ArrayList(f32) = .empty,
    height: f32 = 0,
    /// A row of a code cell (last frame's).
    row_h: f32 = 0,
    list_id: zui.Id = .none,
    /// Where the cells show in the window (last built).
    area: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    out: outputs.Cache = .{},

    pub fn deinit(p: *Page) void {
        p.dropViews();
        p.views.deinit(p.gpa);
        p.tops.deinit(p.gpa);
        p.out.deinit(p.gpa);
        if (p.nb) |*nb| nb.deinit();
        p.* = undefined;
    }

    fn dropViews(p: *Page) void {
        var it = p.views.valueIterator();
        while (it.next()) |cv| cv.deinit(p.gpa);
        p.views.clearRetainingCapacity();
    }

    /// The notebook, read again from `doc` if its text changed since.
    pub fn sync(p: *Page, doc: *Document) error{OutOfMemory}!?*nbm.Notebook {
        const b = &doc.editor.buffer;
        if (p.read_at == b.changes) return if (p.nb) |*nb| nb else null;
        p.dropViews();
        p.out.clear(p.gpa);
        if (p.nb) |*nb| nb.deinit();
        p.nb = null;
        p.read_at = b.changes;
        // Out of memory reads it again next time, not as damaged.
        errdefer p.read_at = std.math.maxInt(@TypeOf(p.read_at));
        p.editing = false;
        const text = try b.text.dupe(p.gpa, 0, b.len());
        p.nb = nbm.Notebook.fromOwned(p.gpa, text, &p.damage) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return null,
        };
        p.written = p.nb.?.generation;
        if (p.nb.?.cells.items.len > 0) p.selected = @min(p.selected, p.nb.?.cells.items.len - 1) else p.selected = 0;
        return &p.nb.?;
    }

    /// What changed in the notebook written into `doc`'s text by
    /// `author`: each cell's source typed in as a patch of its bytes, the
    /// rest the whole file again as its smallest edit.
    pub fn flush(p: *Page, doc: *Document, author: Buffer.Author) error{OutOfMemory}!void {
        const nb = if (p.nb) |*nb| nb else return;
        const b = &doc.editor.buffer;
        if (p.read_at != b.changes) return; // changed under us: read again first
        defer p.read_at = b.changes;
        if (nb.generation == p.written) {
            // Typing: from the last cell up, so the places of those
            // before stay as `encoded` has them.
            var i = nb.cells.items.len;
            while (i > 0) {
                i -= 1;
                const c = nb.cells.items[i];
                if (!c.sourceChanged()) continue;
                const at = try nb.sourceAt(i) orelse break;
                const was = try p.gpa.dupe(u8, c.encoded);
                const was_at = c.encoded_at;
                var kept = false;
                defer if (!kept) p.gpa.free(was);
                try nb.encode(c);
                const e = format.smallestEdit(was, c.encoded) orelse continue;
                b.editWith(author, &.{.{ .from = at + e.from, .to = at + e.to, .text = e.text }}, .{ .merge = true }) catch |err| switch (err) {
                    error.OutOfMemory => {
                        // Not in the text: the cell's change left to write.
                        p.gpa.free(c.encoded);
                        c.encoded = was;
                        c.encoded_at = was_at;
                        kept = true;
                        return error.OutOfMemory;
                    },
                    error.InvalidEdit => break, // not where it should be: written whole below
                };
            } else return;
        }
        const now = try nb.toOwned(p.gpa);
        defer p.gpa.free(now);
        const old = try b.text.dupe(p.gpa, 0, b.len());
        defer p.gpa.free(old);
        if (format.smallestEdit(old, now)) |e| b.edit(author, &.{.{ .from = e.from, .to = e.to, .text = e.text }}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidEdit => unreachable, // within `old`
        };
        p.written = nb.generation;
    }
};

const CellView = struct {
    /// The text area's copy of the cell's source, `mirror_at` its
    /// buffer's changes.
    mirror: std.ArrayList(u8) = .empty,
    mirror_at: usize = std.math.maxInt(usize),
    /// Rows its text took when last drawn whole.
    rows: usize = 0,
    area: zui.Id = .none,
    /// A Markdown cell's blocks and height at `md_w`, for `md_at`.
    md_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    blocks: []const md.Block = &.{},
    md_at: usize = std.math.maxInt(usize),
    md_w: f32 = -1,
    md_h: f32 = 0,

    fn deinit(cv: *CellView, gpa: std.mem.Allocator) void {
        cv.mirror.deinit(gpa);
        cv.md_arena.deinit();
    }
};

/// The page of the open file shown, if it's a notebook (made the first
/// time); null otherwise.
pub fn pageOf(v: *View) ?*Page {
    const d = v.document orelse return null;
    if (!isNotebook(d.path)) return null;
    const i = @import("tabs.zig").shownIndex(v) orelse return null;
    const o = v.tabs.items[i];
    if (o.notebook) |p| return p;
    const p = v.editor.gpa.create(Page) catch return null;
    p.* = .{ .gpa = v.editor.gpa };
    o.notebook = p;
    return p;
}

/// Whether `path` names a notebook: `.ipynb`.
pub fn isNotebook(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".ipynb");
}

/// Whether the notebook view shows in the text's place: a notebook
/// shown, not as its JSON.
pub fn shown(v: *const View) bool {
    if (v.pageShown()) return false;
    const d = v.document orelse return false;
    if (!isNotebook(d.path)) return false;
    const i = @import("tabs.zig").shownIndex(v) orelse return false;
    const p = v.tabs.items[i].notebook orelse return true;
    return !p.as_text;
}

// ---- Commands ----

/// The commands, as the registry lists them (`commands.zig`).
pub const names = [_][]const u8{
    "notebook_toggle_json",       "notebook_cells",                     "notebook_select_cell",  "notebook_next_cell",
    "notebook_previous_cell",     "notebook_edit_cell",                 "notebook_stop_editing", "notebook_insert_cell_above",
    "notebook_insert_cell_below", "notebook_delete_cell",               "notebook_move_cell_up", "notebook_move_cell_down",
    "notebook_cell_to_code",      "notebook_cell_to_markdown",          "notebook_cell_to_raw",  "notebook_set_source",
    "notebook_run_cell",          "notebook_run_cell_and_select_below",
};

pub fn handles(name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub const RunError = error{ OutOfMemory, BadArguments, NotANotebook };

/// Runs notebook command `name` with `args` (untrusted) as `author`;
/// `notebook_cells` answers JSON in `arena`.
pub fn run(v: *View, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: std.json.Value) RunError!?[]const u8 {
    const o = args.object;
    const d = v.document orelse return error.NotANotebook;
    const p = pageOf(v) orelse return error.NotANotebook;
    if (std.mem.eql(u8, name, "notebook_toggle_json")) {
        if (o.count() != 0) return error.BadArguments;
        p.as_text = !p.as_text;
        p.focus = .list;
        if (p.as_text) v.focus_text = true;
        return null;
    }
    const nb = try p.sync(d) orelse return error.NotANotebook;
    if (std.mem.eql(u8, name, "notebook_cells")) {
        if (o.count() != 0) return error.BadArguments;
        return try cellsJson(p, nb, arena);
    }
    const Arg = enum { index, kind, text };
    var index: ?usize = null;
    var kind: nbm.Kind = .code;
    var text: ?[]const u8 = null;
    var it = o.iterator();
    while (it.next()) |kv| {
        const which = std.meta.stringToEnum(Arg, kv.key_ptr.*) orelse return error.BadArguments;
        const val = kv.value_ptr.*;
        switch (which) {
            .index => index = if (val == .integer and val.integer >= 0 and val.integer < nb.cells.items.len) @intCast(val.integer) else return error.BadArguments,
            .kind => kind = if (val == .string) std.meta.stringToEnum(nbm.Kind, val.string) orelse return error.BadArguments else return error.BadArguments,
            .text => text = if (val == .string) val.string else return error.BadArguments,
        }
    }
    const takes: []const Arg = if (std.mem.eql(u8, name, "notebook_select_cell")) &.{.index} else if (std.mem.startsWith(u8, name, "notebook_insert_cell")) &.{.kind} else if (std.mem.eql(u8, name, "notebook_set_source")) &.{ .index, .text } else &.{};
    var it2 = o.iterator();
    while (it2.next()) |kv| if (std.mem.indexOfScalar(Arg, takes, std.meta.stringToEnum(Arg, kv.key_ptr.*).?) == null) return error.BadArguments;
    if (std.mem.eql(u8, name, "notebook_select_cell")) {
        select(p, index orelse return error.BadArguments);
        return null;
    }
    if (std.mem.eql(u8, name, "notebook_set_source")) {
        const i = index orelse return error.BadArguments;
        const t = text orelse return error.BadArguments;
        try setSource(p, d, nb.cells.items[i], t, author);
        return null;
    }
    const act = std.meta.stringToEnum(Act, name["notebook_".len..]) orelse return error.BadArguments;
    try perform(v, p, d, nb, act, kind, author);
    return null;
}

/// What the list's keys and the commands do.
const Act = enum {
    next_cell,
    previous_cell,
    edit_cell,
    stop_editing,
    insert_cell_above,
    insert_cell_below,
    delete_cell,
    move_cell_up,
    move_cell_down,
    cell_to_code,
    cell_to_markdown,
    cell_to_raw,
    run_cell,
    run_cell_and_select_below,
};

fn select(p: *Page, i: usize) void {
    const n = if (p.nb) |nb| nb.cells.items.len else 0;
    if (n == 0) return;
    p.selected = @min(i, n - 1);
    p.reveal = true;
}

fn perform(v: *View, p: *Page, d: *Document, nb: *nbm.Notebook, act: Act, kind: nbm.Kind, author: Buffer.Author) error{OutOfMemory}!void {
    const n = nb.cells.items.len;
    const i = p.selected;
    switch (act) {
        .next_cell => select(p, i + 1),
        .previous_cell => select(p, i -| 1),
        .edit_cell => if (n > 0) {
            p.editing = true;
            p.focus = .cell;
            p.reveal = true;
        },
        .stop_editing => {
            p.editing = false;
            p.focus = .list;
        },
        .insert_cell_above, .insert_cell_below => {
            const at = if (act == .insert_cell_below and n > 0) i + 1 else if (n == 0) 0 else i;
            _ = try insert(v, nb, at, kind) orelse return;
            p.selected = at;
            p.editing = true;
            p.focus = .cell;
            p.reveal = true;
        },
        .delete_cell => if (n > 0) {
            if (p.views.fetchRemove(nb.cells.items[i].serial)) |kv| {
                var cv = kv.value;
                cv.deinit(p.gpa);
            }
            nb.removeCell(i);
            if (nb.cells.items.len > 0) p.selected = @min(i, nb.cells.items.len - 1);
            p.editing = false;
            p.focus = .list;
            p.reveal = true;
        },
        .move_cell_up, .move_cell_down => if (n > 1) {
            const to = if (act == .move_cell_up) i -| 1 else @min(i + 1, n - 1);
            nb.moveCell(i, to);
            p.selected = to;
            p.reveal = true;
        },
        .cell_to_code, .cell_to_markdown, .cell_to_raw => if (n > 0) {
            nb.setKind(i, switch (act) {
                .cell_to_code => .code,
                .cell_to_markdown => .markdown,
                else => .raw,
            });
        },
        .run_cell, .run_cell_and_select_below => if (n > 0) {
            const c = nb.cells.items[i];
            if (c.kind == .code) {
                if (v.notebook_runner) |r| {
                    c.run = .queued;
                    r.run(r.ctx, p, i);
                } else v.say(.info, "No kernel to run cells with yet: the notebook's outputs are shown as saved.", .{});
            }
            if (act == .run_cell_and_select_below) {
                // Past the last, a new code cell, as Jupyter does.
                if (i + 1 >= nb.cells.items.len) _ = try insert(v, nb, i + 1, .code) orelse return;
                p.selected = i + 1;
                p.editing = c.kind == .code and p.editing;
                p.focus = if (p.editing) .cell else .list;
                p.reveal = true;
            } else if (c.kind != .code) {
                // Running Markdown shows it drawn.
                p.editing = false;
                p.focus = .list;
            }
        },
    }
    try p.flush(d, author);
}

/// A new cell; null (said) at `max_cells`.
fn insert(v: *View, nb: *nbm.Notebook, at: usize, kind: nbm.Kind) error{OutOfMemory}!?*nbm.Cell {
    return nb.insertCell(at, kind) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Damaged => {
            v.say(.warning, "A notebook holds at most {d} cells.", .{nbm.max_cells});
            return null;
        },
    };
}

/// Cell `c`'s source made `text` by `author`, as its smallest edit.
fn setSource(p: *Page, d: *Document, c: *nbm.Cell, text: []const u8, author: Buffer.Author) error{OutOfMemory}!void {
    const was = try c.text(p.gpa);
    defer p.gpa.free(was);
    if (format.smallestEdit(was, text)) |e| c.buffer.edit(author, &.{.{ .from = e.from, .to = e.to, .text = e.text }}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEdit => unreachable, // within `was`
    };
    try p.flush(d, author);
}

/// The cells as JSON: kind, id, source, run state, count, outputs
/// (their kind and text), which is selected and edited.
fn cellsJson(p: *Page, nb: *nbm.Notebook, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const Out = struct { kind: []const u8, name: []const u8, text: []const u8, image: ?[]const u8 };
    const Item = struct { kind: []const u8, id: []const u8, source: []const u8, execution_count: ?i64, run: []const u8, outputs: []const Out };
    const items = try arena.alloc(Item, nb.cells.items.len);
    for (nb.cells.items, items) |c, *it| {
        const outs = try arena.alloc(Out, c.outputs.items.len);
        for (c.outputs.items, outs) |o, *x| x.* = .{
            .kind = @tagName(o.kind),
            .name = o.name,
            .text = if (o.kind == .@"error") try std.fmt.allocPrint(arena, "{s}: {s}", .{ o.ename, o.evalue }) else try outputs.plainText(arena, o.text),
            .image = if (o.image) |im| @tagName(im.mime) else null,
        };
        it.* = .{ .kind = c.type_name, .id = c.id, .source = try c.text(arena), .execution_count = c.execution_count, .run = @tagName(c.run), .outputs = outs };
    }
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{
        .language = nb.language,
        .selected = p.selected,
        .editing = p.editing,
        .cells = items,
    }, .{})});
}

// ---- Drawing ----

const Look = struct {
    pad: f32,
    gap: f32,
    gutter: f32,
    inner: f32,
    bar: f32,
    size: f32,

    fn of(f: *zui.Ui.Frame) Look {
        const s = f.scale;
        return .{
            .pad = @round(f.theme.spacing.lg * s),
            .gap = @round(f.theme.spacing.md * s),
            .gutter = @round(56 * s),
            .inner = @round(f.theme.spacing.sm * s),
            .bar = @round(3 * s),
            .size = f.theme.text_sizes.body,
        };
    }
};

/// Draws the notebook of the document shown into `rect`.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: Rect) !void {
    const d = v.document orelse return;
    const p = pageOf(v) orelse return;
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.background } });
    const nb = try p.sync(d) orelse return damaged(v, f, p, d, rect);
    const s = f.scale;
    const l = Look.of(f);
    const ch = zui.widgets.controlHeight(f);

    // The toolbar: add cells, the JSON.
    const bar: Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = ch + 2 * l.inner };
    try f.beginNode(.{ .role = .toolbar, .label = "Notebook", .bounds = bar });
    var x = rect.x + l.pad;
    const by = rect.y + l.inner;
    var asked: ?Act = null;
    var ask_kind: nbm.Kind = .code;
    for ([_]struct { []const u8, Act, nbm.Kind }{ .{ "+ Code", .insert_cell_below, .code }, .{ "+ Markdown", .insert_cell_below, .markdown }, .{ "Run", .run_cell, .code } }, 0..) |b, k| {
        const bw = @ceil(zui.text.width(f.faces, b[0], l.size * s)) + 2 * @round(f.theme.spacing.lg * s);
        if (try zui.widgets.button(f, @src(), .{ .x = x, .y = by, .w = bw, .h = ch }, b[0], .{ .key = k, .variant = .flat })) {
            asked = b[1];
            ask_kind = b[2];
        }
        x += bw + l.inner;
    }
    const jw = @ceil(zui.text.width(f.faces, "Show JSON", l.size * s)) + 2 * @round(f.theme.spacing.lg * s);
    const lang = try std.fmt.allocPrint(f.arena, "{s} · {s}", .{ nb.language, if (v.notebook_runner == null) "no kernel" else "kernel" });
    const lw = @ceil(zui.text.width(f.faces, lang, l.size * s));
    if (x + lw + jw + 2 * l.pad < rect.x + rect.w) try zui.widgets.label(f, .{ .x = rect.x + rect.w - l.pad - jw - l.inner - lw, .y = by, .w = lw, .h = ch }, lang, .{ .color = c.text_muted });
    const show_json = try zui.widgets.button(f, @src(), .{ .x = rect.x + rect.w - l.pad - jw, .y = by, .w = jw, .h = ch }, "Show JSON", .{ .variant = .flat });
    f.endNode();
    try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = bar.y + bar.h - @max(1, @round(s)), .w = rect.w, .h = @max(1, @round(s)) }, .color = c.border } });

    const area: Rect = .{ .x = rect.x, .y = bar.y + bar.h, .w = rect.w, .h = @max(0, rect.h - bar.h) };
    p.area = area;
    const sbar = @round(8 * s);
    const col_x = area.x + l.pad + l.gutter;
    const col_w = @max(area.w - 2 * l.pad - l.gutter - sbar, 40);
    try layout(v, f, p, nb, l, col_w);

    const sid = f.id(@src(), 0);
    const sc = try f.state(zui.Scroll, sid);
    const bounds: zui.Scroll.Bounds = .{ .hit = area, .view = area, .content_w = area.w, .content_h = p.height + 2 * l.pad, .step = 3 * l.size * s * 1.4, .bar = sbar };
    if (p.reveal and p.selected < p.tops.items.len) {
        p.reveal = false;
        const top = p.tops.items[p.selected];
        const bottom = if (p.selected + 1 < p.tops.items.len) p.tops.items[p.selected + 1] else p.height;
        if (top < sc.y) sc.y = top else if (bottom + 2 * l.pad > sc.y + area.h) sc.y = @max(0, @min(top, bottom + 2 * l.pad - area.h));
    }
    try sc.update(f, sid, bounds);

    // The list of cells: has the keys between cells (command mode).
    try f.pushId(sid);
    defer f.popId();
    p.list_id = f.id(@src(), 0);
    const li = try f.interact(p.list_id, area, .{ .focus = true });
    const list_label = try std.fmt.allocPrint(f.arena, "Cells: {d}", .{nb.cells.items.len});
    try f.beginNode(.{ .id = p.list_id, .role = .list, .label = list_label, .bounds = area });
    if (li.focused) p.editing = false;
    if (p.focus == .list) {
        p.focus = .none;
        f.focus(p.list_id);
    }
    if (try listKeys(v, f, p, d, nb)) {
        f.redrawIn(0);
        // Read again (an undo) or changed: laid out anew.
        if (p.read_at != d.editor.buffer.changes) {
            f.endNode();
            return;
        }
        try layout(v, f, p, nb, l, col_w);
    }

    try sc.begin(f, area);
    const y0 = area.y + l.pad - @as(f32, @floatCast(sc.y));
    var i = firstAt(p.tops.items, @floatCast(sc.y - l.pad));
    // A cell's keys (Shift+Enter) may add one: only those laid out.
    while (i < nb.cells.items.len and i < p.tops.items.len) : (i += 1) {
        const top = y0 + p.tops.items[i];
        if (top > area.y + area.h) break;
        const h = (if (i + 1 < p.tops.items.len) p.tops.items[i + 1] else p.height) - p.tops.items[i] - l.gap;
        try drawCell(v, f, p, d, nb, i, l, .{ .x = col_x, .y = top, .w = col_w, .h = h });
    }
    try sc.end(f);
    f.endNode();
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
    if (nb.cells.items.len == 0) try zui.widgets.label(f, .{ .x = col_x, .y = area.y + l.pad, .w = col_w, .h = ch }, "No cells: + Code or + Markdown adds one, or B on the list.", .{ .color = c.text_muted });

    if (show_json) {
        p.as_text = true;
        v.focus_text = true;
        f.redrawIn(0);
    }
    if (asked) |a| {
        try perform(v, p, d, nb, a, ask_kind, Buffer.local);
        f.redrawIn(0);
    }
    // What was typed into a cell this frame, into the document.
    try p.flush(d, Buffer.local);
}

/// The page for a file that isn't a notebook swala can read: why, and
/// its JSON as text.
fn damaged(v: *View, f: *zui.Ui.Frame, p: *Page, d: *Document, rect: Rect) !void {
    const c = f.theme.colors;
    const s = f.scale;
    const name = std.fs.path.basename(d.path);
    try f.beginNode(.{ .role = .region, .label = try std.fmt.allocPrint(f.arena, "{f}: not read as a notebook", .{std.unicode.fmtUtf8(name)}), .bounds = rect });
    defer f.endNode();
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(f.theme.spacing.xl * s);
    const w = @max(0, @min(rect.w - 2 * pad, 560 * s));
    const x = rect.x + @max(pad, (rect.w - w) / 2);
    var y = rect.y + @max(pad, @min(rect.h / 4, rect.h - 4 * ch));
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, try std.fmt.allocPrint(f.arena, "{f} isn't a notebook swala can read.", .{std.unicode.fmtUtf8(name)}), .{ .size = f.theme.text_sizes.title * s });
    y += ch + @round(8 * s);
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, p.damage.why, .{ .color = c.text_muted });
    y += ch + @round(16 * s);
    const bw = @ceil(zui.text.width(f.faces, "Show JSON", f.theme.text_sizes.body * s)) + 2 * @round(f.theme.spacing.lg * s);
    if (try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = bw, .h = ch }, "Show JSON", .{})) {
        p.as_text = true;
        v.focus_text = true;
        f.redrawIn(0);
    }
}

/// Each cell's top, from the cells' heights at `w`.
fn layout(v: *View, f: *zui.Ui.Frame, p: *Page, nb: *nbm.Notebook, l: Look, w: f32) !void {
    try p.tops.resize(p.gpa, nb.cells.items.len);
    if (p.row_h == 0) p.row_h = @ceil(zui.text.lineMetrics(v.faces[0].font, l.size * f.scale).height);
    var y: f32 = 0;
    for (nb.cells.items, 0..) |c, i| {
        p.tops.items[i] = y;
        y += try cellHeight(v, f, p, c, i, l, w) + l.gap;
    }
    p.height = y;
}

fn viewOf(p: *Page, c: *const nbm.Cell) error{OutOfMemory}!*CellView {
    const got = try p.views.getOrPut(p.gpa, c.serial);
    if (!got.found_existing) got.value_ptr.* = .{};
    return got.value_ptr;
}

/// Whether cell `i` is drawn as Markdown, not edited.
fn rendered(p: *const Page, c: *const nbm.Cell, i: usize) bool {
    return c.kind == .markdown and !(p.editing and p.selected == i);
}

fn cellHeight(v: *View, f: *zui.Ui.Frame, p: *Page, c: *nbm.Cell, i: usize, l: Look, w: f32) !f32 {
    const cv = try viewOf(p, c);
    var h: f32 = 0;
    if (rendered(p, c, i)) {
        try parseMarkdown(c, cv);
        if (cv.md_w != w) {
            cv.md_h = if (cv.blocks.len == 0) p.row_h else try md_blocks.height(f, cv.blocks, w - 2 * l.inner, .{ .code_faces = v.faces, .colors = codeColors(v) });
            cv.md_w = w;
        }
        h = cv.md_h + 2 * l.inner;
    } else {
        const lines = c.buffer.text.lineCount() orelse 1;
        const rows = @max(cv.rows, lines);
        h = @as(f32, @floatFromInt(@max(rows, 1))) * p.row_h + 2 * l.inner;
    }
    return h + try outputs.height(v, f, &p.out, c, w);
}

fn parseMarkdown(c: *nbm.Cell, cv: *CellView) !void {
    if (cv.md_at == c.buffer.changes) return;
    _ = cv.md_arena.reset(.retain_capacity);
    const a = cv.md_arena.allocator();
    cv.blocks = try md.parse(a, try c.text(a));
    cv.md_at = c.buffer.changes;
    cv.md_w = -1;
}

fn drawCell(v: *View, f: *zui.Ui.Frame, p: *Page, d: *Document, nb: *nbm.Notebook, i: usize, l: Look, r: Rect) !void {
    _ = d;
    const c = nb.cells.items[i];
    const cv = try viewOf(p, c);
    const colors = f.theme.colors;
    const s = f.scale;
    const selected = i == p.selected;
    const kind_word = switch (c.kind) {
        .code => "Code",
        .markdown => "Markdown",
        .raw => "Raw",
    };
    const label = try std.fmt.allocPrint(f.arena, "{s} cell {d}", .{ kind_word, i + 1 });
    const box_h = r.h - try outputs.height(v, f, &p.out, c, r.w);
    const whole: Rect = .{ .x = r.x - l.gutter, .y = r.y, .w = r.w + l.gutter, .h = r.h };
    try f.beginNode(.{ .role = .list_item, .label = label, .bounds = whole, .selected = selected });
    defer f.endNode();
    // A press beside the text selects the cell, the keys on the list.
    const cid = f.id(@src(), c.serial);
    const hit = try f.interact(cid, whole, .{ .click = true });
    if (hit.pressed) {
        p.selected = i;
        p.editing = false;
        f.focus(p.list_id);
        f.redrawIn(0);
    }
    if (selected) try f.draw(.{ .rect = .{ .bounds = .{ .x = whole.x, .y = r.y, .w = l.bar, .h = r.h }, .color = if (p.editing) colors.accent else colors.text_muted, .radius = .all(@round(s)) } });
    // The prompt: In [n], [*] while running.
    if (c.kind == .code) {
        var buf: [32]u8 = undefined;
        const prompt = switch (c.run) {
            .queued, .running => "[*]",
            .idle => if (c.execution_count) |n| std.fmt.bufPrint(&buf, "[{d}]", .{n}) catch "[ ]" else "[ ]",
        };
        const faces = f.faces;
        f.faces = v.faces;
        defer f.faces = faces;
        try zui.widgets.label(f, .{ .x = whole.x + l.bar + l.inner, .y = r.y + l.inner, .w = l.gutter - l.bar - 2 * l.inner, .h = p.row_h }, try f.arena.dupe(u8, prompt), .{ .color = colors.text_muted });
    }
    const box: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = box_h };
    const editing_this = p.editing and selected;
    if (rendered(p, c, i)) {
        try parseMarkdown(c, cv);
        if (cv.blocks.len == 0) {
            try zui.widgets.label(f, .{ .x = box.x + l.inner, .y = box.y + l.inner, .w = box.w, .h = p.row_h }, "Empty Markdown cell", .{ .color = colors.text_muted });
        } else _ = try md_blocks.draw(f, cv.blocks, box.x + l.inner, box.y + l.inner, box.w - 2 * l.inner, .{ .code_faces = v.faces, .key = c.serial, .colors = codeColors(v) });
        // A double click, or Enter, edits it.
        if (hit.pressed and v.last_click != null and editTwice(v, f)) {
            p.editing = true;
            p.focus = .cell;
        }
    } else {
        try f.draw(.{ .rect = .{ .bounds = box, .color = colors.surface, .radius = .all(@round(4 * s)) } });
        if (editing_this) try f.draw(.{ .border = .{ .bounds = box, .color = colors.accent, .width = @max(1, @round(s)), .radius = .all(@round(4 * s)) } });
        try editCell(v, f, p, c, cv, i, box, label);
    }
    // Outputs lined up with the text (zui's text area's `spacing.md`).
    const in = @round(f.theme.spacing.md * s);
    try outputs.draw(v, f, &p.out, c, i, .{ .x = r.x + in, .y = r.y + box_h, .w = r.w - in, .h = r.h - box_h }, p.area);
}

/// Whether this press is the second of a double click on a cell.
fn editTwice(v: *View, f: *zui.Ui.Frame) bool {
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.button == .left) {
        const t = e.pointer_button.time;
        const was = v.notebook_click;
        v.notebook_click = t;
        return t -% was <= (f.system.double_click_ms orelse 400);
    };
    return false;
}

/// The cell's text area over its buffer: what's typed an op by the
/// person at the keyboard, Ctrl+Z the buffer's undo.
fn editCell(v: *View, f: *zui.Ui.Frame, p: *Page, c: *nbm.Cell, cv: *CellView, i: usize, box: Rect, label: []const u8) !void {
    const gpa = p.gpa;
    // The keys the cell's editor doesn't take: those are the notebook's.
    if (cv.area != .none) for (f.events, 0..) |e, ei| {
        if (e != .key or !e.key.pressed or ei >= f.targets.len or f.targets[ei] != cv.area) continue;
        const k = e.key;
        const m = k.mods;
        if (k.sym == .escape and !f.escape_taken) {
            f.escape_taken = true;
            p.editing = false;
            f.focusAfter(p.list_id, ei);
            take(f, ei);
        } else if (k.sym == .enter and (m.shift or m.ctrl) and !m.alt) {
            p.selected = i;
            p.editing = true;
            try perform(v, p, v.document.?, &p.nb.?, if (m.shift) .run_cell_and_select_below else .run_cell, .code, Buffer.local);
            if (!p.editing) f.focusAfter(p.list_id, ei);
            take(f, ei);
        } else if (m.ctrl and !m.alt and (k.sym == .z or k.sym == .y)) {
            take(f, ei);
            const redo = k.sym == .y or m.shift;
            _ = (if (redo) c.buffer.redo(Buffer.local) else c.buffer.undo(Buffer.local)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => false,
            };
        }
        // Structural keys past this frame's cells: done.
        if (p.nb.?.cells.items.len <= i or p.nb.?.cells.items[i] != c) return;
    };
    // The copy the area edits, from the buffer when it moved (an undo,
    // an agent's edit).
    if (cv.mirror_at != c.buffer.changes or cv.mirror.items.len != c.buffer.len()) {
        cv.mirror.clearRetainingCapacity();
        try cv.mirror.ensureTotalCapacity(gpa, c.buffer.len());
        const t = try c.text(f.arena);
        cv.mirror.appendSliceAssumeCapacity(t);
        cv.mirror_at = c.buffer.changes;
    }
    const spans = if (c.kind == .code) try codeSpans(f, p, cv.mirror.items) else &.{};
    const faces = f.faces;
    if (c.kind == .code or c.kind == .raw) f.faces = v.faces;
    defer f.faces = faces;
    // zui's text area pads its text by `spacing.sm` above and below, as
    // `cellHeight` leaves room for.
    const inner = box;
    const before = try f.arena.dupe(u8, cv.mirror.items);
    const r = try zui.widgets.textArea(f, @src(), inner, gpa, &cv.mirror, .{ .key = c.serial, .label = label, .spans = spans, .placeholder = if (c.kind == .markdown) "Markdown" else "" });
    cv.area = r.id;
    if (r.visible.row_h > 0) p.row_h = r.visible.row_h;
    if (r.visible.lines.len == r.visible.count) {
        var rows: usize = 0;
        for (r.visible.lines) |vl| rows += vl.rows;
        if (rows != cv.rows) {
            cv.rows = rows;
            f.redrawIn(0);
        }
    }
    if (f.input) |in| if (in.focused == r.id) {
        if (p.selected != i or !p.editing) f.redrawIn(0);
        p.selected = i;
        p.editing = true;
    };
    if (p.focus == .cell and p.selected == i) {
        p.focus = .none;
        f.focus(r.id);
    }
    if (r.changed) {
        if (format.smallestEdit(before, cv.mirror.items)) |e| {
            c.buffer.editWith(Buffer.local, &.{.{ .from = e.from, .to = e.to, .text = e.text }}, .{ .merge = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidEdit => {
                    // The copy wasn't the cell's text: never a crash, the
                    // copy made from the cell again (what was typed lost).
                    log.warn("cell {d}: its editor's text wasn't the cell's; read again", .{i + 1});
                    cv.mirror_at = std.math.maxInt(usize);
                    return;
                },
            };
        }
        cv.mirror_at = c.buffer.changes;
    }
}

/// Event `ei` taken from the widget it went to: the notebook acted on
/// it (Shift+Enter, Escape, undo in a cell). After any `focusAfter` at
/// it, which reads where it went.
// ponytail: through the frame's own copy of the targets, as zui's
// `focusAfter` reroutes them; zui would need a `Frame.take(event)`
// for this (a zui issue).
fn take(f: *zui.Ui.Frame, ei: usize) void {
    const targets: []zui.Id = @constCast(f.targets);
    targets[ei] = .none;
}

/// The keys on the list of cells (command mode); true when one did
/// something.
fn listKeys(v: *View, f: *zui.Ui.Frame, p: *Page, d: *Document, nb: *nbm.Notebook) !bool {
    var did = false;
    for (f.events, 0..) |e, ei| {
        if (e != .key or !e.key.pressed or ei >= f.targets.len or f.targets[ei] != p.list_id) continue;
        const k = e.key;
        const m = k.mods;
        const plain = !m.ctrl and !m.alt and !m.super;
        const act: ?Act = switch (k.sym) {
            .up, .k => if (m.alt and k.sym == .up) .move_cell_up else if (plain) .previous_cell else null,
            .down, .j => if (m.alt and k.sym == .down) .move_cell_down else if (plain) .next_cell else null,
            .enter => if (m.shift) .run_cell_and_select_below else if (m.ctrl) .run_cell else if (plain) .edit_cell else null,
            .a => if (plain and !m.shift) .insert_cell_above else null,
            .b => if (plain and !m.shift) .insert_cell_below else null,
            .m => if (plain and !m.shift) .cell_to_markdown else null,
            .y => if (plain and !m.shift) .cell_to_code else if (m.ctrl and !m.alt) blk: {
                _ = try undoDoc(d, true);
                did = true;
                break :blk null;
            } else null,
            .r => if (plain and !m.shift) .cell_to_raw else null,
            .d => if (plain and !m.shift) blk: {
                if (p.d_pending) {
                    p.d_pending = false;
                    break :blk .delete_cell;
                }
                p.d_pending = true;
                break :blk null;
            } else null,
            .z => if (m.ctrl and !m.alt) blk: {
                _ = try undoDoc(d, m.shift);
                did = true;
                break :blk null;
            } else null,
            .home => if (plain) blk: {
                select(p, 0);
                did = true;
                break :blk null;
            } else null,
            .end => if (plain) blk: {
                select(p, nb.cells.items.len);
                did = true;
                break :blk null;
            } else null,
            else => null,
        };
        if (k.sym != .d) p.d_pending = false;
        const a = act orelse continue;
        // A stale notebook (an undo above read it again): next frame.
        if (p.read_at != d.editor.buffer.changes) return true;
        try perform(v, p, d, nb, a, if (a == .insert_cell_above or a == .insert_cell_below) .code else .code, Buffer.local);
        if (p.focus == .cell) f.focusAfter(p.list_id, ei);
        did = true;
    }
    return did;
}

/// The document's own undo (or redo), by the person at the keyboard: a
/// cell added, moved or deleted put back; the notebook read again.
fn undoDoc(d: *Document, redo: bool) !bool {
    const b = &d.editor.buffer;
    return (if (redo) b.redo(Buffer.local) else b.undo(Buffer.local)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
}

/// The first cell ending below `y`.
fn firstAt(tops: []const f32, y: f32) usize {
    var lo: usize = 0;
    var hi: usize = tops.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tops[mid] <= y) lo = mid + 1 else hi = mid;
    }
    return lo -| 1;
}

/// A code cell's colors: its notebook language's lexer, one line at a
/// time; Python's rules when swala has none for it.
fn codeSpans(f: *zui.Ui.Frame, p: *const Page, text: []const u8) ![]const zui.widgets.TextAreaSpan {
    // ponytail: past 256 KiB a cell isn't colored (the lexer reads every
    // line of it each frame it shows).
    if (text.len > 256 << 10) return &.{};
    const lang = if (p.nb) |nb| nb.language else "python";
    const rules: *const lexer.Rules = if (languages.byName(lang)) |l| (if (hasRules(&l.lexer)) &l.lexer else &python) else &python;
    var out: std.ArrayList(zui.widgets.TextAreaSpan) = .empty;
    var toks: std.ArrayList(lexer.Token) = .empty;
    var start: usize = 0;
    while (start <= text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        toks.clearRetainingCapacity();
        try lexer.lex(f.arena, rules, text[start..end], &toks);
        for (toks.items) |t| {
            const first = std.mem.sliceTo(t.name, '.');
            const role = std.meta.stringToEnum(zui.Theme.Syntax, first) orelse continue;
            const st = f.theme.syntax.get(role);
            try out.append(f.arena, .{ .start = start + t.start, .end = start + t.end, .color = st.color, .italic = st.italic, .bold = st.bold });
        }
        if (end == text.len) break;
        start = end + 1;
    }
    return out.items;
}

/// A Markdown cell's code blocks in their languages' colors (#401).
fn codeColors(v: *View) ?md_blocks.Colors {
    const fs = v.files orelse return null;
    return .{ .gpa = v.editor.gpa, .set = fs.set, .cache = &v.code_colors };
}

fn hasRules(r: *const lexer.Rules) bool {
    return r.line_comments.len > 0 or r.quotes.len > 0 or r.numbers or r.keywords.len > 0;
}

/// Python's, for a notebook whose language swala has no lexer for.
const python: lexer.Rules = .{
    .line_comments = &.{"#"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' } },
    .numbers = true,
    .keywords = &.{ "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield" },
};
