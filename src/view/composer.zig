// SPDX-License-Identifier: MIT

//! The composer (#514, E15 #508): an agent in the side bar, in the
//! explorer's place (`toggle_composer` Ctrl+Alt+I, View › Composer, the
//! activity bar's button; all of them only while a plugin's composer is
//! on, `available`). Started as a debugger is: the plugin's program, in
//! the folder's merged environment (`Servers.launch`), its own copy run
//! by Node for `runtime: node`; only in a trusted folder (else Trust
//! Folder). Its session (`acp/Session.zig`) opens at the folder's root;
//! sign-in methods are buttons when the agent asks for one; its stderr
//! goes to Output's "Agent: <title>"; its end is said, with Start Again.
//!
//! The view: a header (the backend when there are several, New Session),
//! the transcript laid out by height (only what's in view drawn): the
//! person's messages and the agent's as Markdown, thoughts folded, tool
//! calls as cards (kind, title, status as a chip of an icon and words;
//! content: text, a diff in the diff colors, a terminal), the plan as a
//! checklist, and permission questions as cards outlined in the warning
//! color with the agent's options as buttons, said as alerts. Under it
//! the message box ("Message <title>"): Enter sends, Shift+Enter a new
//! line, Escape stops the turn (Send turns Stop); the mode picker beside
//! Send. New agent text is said as a status, at most every `announce_ms`.
//! https://agentclientprotocol.com/protocol/v1/overview
// ponytail: each entry's height is kept and measured again only when it
// changes, but the walk over the entries to place them is O(entries) per
// change (at most `Thread.Limits.max_entries`); a tree of sums if 10,000
// entries show it.

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const lucide = zui.icons.lucide;
const View = @import("../view.zig").View;
const Session = @import("../acp/Session.zig");
const Thread = @import("../acp/Thread.zig");
const Client = @import("../acp/Client.zig");
const fs = @import("../acp/fs.zig");
const acp_history = @import("../acp/history.zig");
const session_file = @import("../session.zig");
const fetching = @import("fetching.zig");
const builtin = @import("builtin");
const terminal_panel = @import("terminal_panel.zig");
const config = @import("../config.zig");
const md = @import("../markdown.zig");
const md_blocks = @import("../markdown_blocks.zig");
const diff_colors = @import("../diff_colors.zig");
const keymap = @import("../keymap.zig");
const log = std.log.scoped(.acp);

const Rect = zui.DrawList.Rect;
// ponytail: zui 0.14 doesn't export text_area's Atomic by name; taken
// from the option's type until it does.
const Atomic = std.meta.Child(@FieldType(w.TextAreaOptions, "atomic"));

/// The list `@` or `/` opens at the box's caret (#518), and the
/// mentions it inserted, drawn as chips the caret steps over.
pub const Pick = struct {
    open: bool = false,
    selected: usize = 0,
    query_hash: u64 = 0,
    /// The box's length and caret when Escape closed it: closed until
    /// either changes.
    hushed: ?[2]usize = null,
    /// Set by the keys, done once the list is ranked this frame.
    move: i32 = 0,
    accept: bool = false,
    /// The box's main caret, as its last frame left it.
    caret: usize = 0,
    /// Put the box's caret there next frame (after an insert).
    place: ?usize = null,
    /// The tokens inserted (`@src/a.zig`, `/review`), owned, at most
    /// `max_chips`: found again in the text as it changes (`chips`).
    picked: std.ArrayList([]u8) = .empty,
    /// Where `picked` are in the text, given to the box as atomic
    /// ranges; worked out again when `stale`.
    chips: std.ArrayList(Atomic) = .empty,
    stale: bool = false,
    /// The folder's files, walked when `@` first opens the list (`root`
    /// its hash), dropped when it closes.
    files: ?std.heap.ArenaAllocator = null,
    list: []const []const u8 = &.{},
    root: u64 = 0,
};

/// Rows the list offers, at most.
pub const max_pick = 50;
/// A mentioned file's text embedded, at most; past it a link.
pub const max_embed = 1 << 20;
/// Embedded text in one message, at most; past it links.
pub const max_embed_total = 8 << 20;
/// Mentions kept as chips, at most.
pub const max_chips = 64;
/// Past this the box's text isn't searched for chips (every change).
pub const max_chip_text = 64 << 10;
/// What `@` offers before the files.
const special = [_][]const u8{ "selection", "problems" };

/// The word being typed up to `caret`, when it asks for the list: `@…`
/// anywhere, `/…` as the message's first word. `end` is where the word
/// ends past the caret, what a choice replaces.
pub fn triggerOf(text: []const u8, caret: usize) ?struct { start: usize, end: usize, slash: bool, query: []const u8 } {
    const at = @min(caret, text.len);
    const ws = " \t\r\n";
    const from = if (std.mem.lastIndexOfAny(u8, text[0..at], ws)) |i| i + 1 else 0;
    const end = if (std.mem.indexOfAnyPos(u8, text, at, ws)) |i| i else text.len;
    const word = text[from..at];
    if (word.len == 0 or end - from > 256) return null;
    if (word[0] == '@') return .{ .start = from, .end = end, .slash = false, .query = word[1..] };
    if (word[0] == '/' and from == 0) return .{ .start = from, .end = end, .slash = true, .query = word[1..] };
    return null;
}

/// Where the picked tokens stand in `text`, each starting a word (what
/// follows may touch it: a Backspace took its space), as the box's
/// atomic chips; none past `max_chip_text`.
fn findChips(p: *Pick, gpa: std.mem.Allocator, text: []const u8) !void {
    p.chips.clearRetainingCapacity();
    p.stale = false;
    if (text.len > max_chip_text) return;
    const ws = " \t\r\n";
    for (p.picked.items) |tok| {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, text, i, tok)) |k| : (i = k + 1) {
            const e = k + tok.len;
            if (k > 0 and std.mem.indexOfScalar(u8, ws, text[k - 1]) == null) continue;
            try p.chips.append(gpa, .{ .start = k, .end = e, .chip = true });
        }
    }
}

fn forgetChips(p: *Pick, gpa: std.mem.Allocator) void {
    for (p.picked.items) |t| gpa.free(t);
    p.picked.clearRetainingCapacity();
    p.chips.clearRetainingCapacity();
}

/// The list's names for `slash` (the agent's commands) or `@` (the
/// specials, then the folder's files), in `a`.
fn pickNames(v: *View, cm: *Composer, a: std.mem.Allocator, slash: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (slash) {
        for (cm.session.thread.commands) |k| try out.append(a, k.name);
        return out.items;
    }
    try out.appendSlice(a, &special);
    const h = std.hash.Wyhash.hash(0, v.project.root);
    if (cm.pick.files == null or cm.pick.root != h) {
        if (cm.pick.files) |*x| x.deinit();
        cm.pick.files = .init(v.editor.gpa);
        cm.pick.root = h;
        cm.pick.list = if (v.hasProject()) (try v.walkProject(cm.pick.files.?.allocator())) orelse &.{} else &.{};
    }
    try out.appendSlice(a, cm.pick.list);
    return out.items;
}

/// The list under `anchor` (the box's caret) while a trigger is typed.
fn pickPopup(v: *View, f: *zui.Ui.Frame, cm: *Composer, anchor: Rect) !void {
    const p = &cm.pick;
    defer {
        p.move = 0;
        p.accept = false;
    }
    const t = triggerOf(cm.input.items, p.caret) orelse return closePick(p);
    if (p.hushed) |n| {
        if (n[0] == cm.input.items.len and n[1] == p.caret) return closePick(p);
        p.hushed = null;
    }
    const names = try pickNames(v, cm, f.arena, t.slash);
    const Ctx = struct {
        names: []const []const u8,
        pub fn label(c: @This(), k: usize) ?[]const u8 {
            return c.names[k];
        }
    };
    const id = f.id(@src(), 0);
    const ranked = try f.rank(id, t.query, names.len, Ctx{ .names = names });
    const n = @min(ranked.len, max_pick);
    if (n == 0) return closePick(p);
    const hash = std.hash.Wyhash.hash(@intFromBool(t.slash), t.query);
    if (hash != p.query_hash) p.selected = 0;
    p.query_hash = hash;
    const ni: i32 = @intCast(n);
    p.selected = @intCast(@mod(@as(i32, @intCast(@min(p.selected, n - 1))) + p.move, ni));
    if (p.accept) return insertPick(v, cm, t.start, t.end, t.slash, names[ranked[p.selected]]);
    p.open = true;
    const sc = f.scale;
    const c = f.theme.colors;
    const row_h = w.controlHeight(f);
    const pad = @round(f.theme.spacing.sm * sc);
    const width = @round(@min(f.width * 0.6, 420 * sc));
    const rows: f32 = @floatFromInt(@min(n, 8));
    const label = if (t.slash) "Commands" else "Mentions";
    const pop = (try w.beginPopup(f, @src(), &p.open, anchor, width, rows * row_h + 2 * pad, .{ .label = label })) orelse return;
    var sel = p.selected;
    var l = try w.beginList(f, @src(), pop.rect, n, &sel, .{ .label = label, .row_h = row_h / sc, .focusable = false });
    while (try l.next()) |row| {
        const k = ranked[row.index];
        const name = try std.fmt.allocPrint(f.arena, "{c}{s}", .{ @as(u8, if (t.slash) '/' else '@'), names[k] });
        f.semantics.nodes.items[row.node].label = name;
        const r = row.inner();
        const detail = if (t.slash) cm.session.thread.commands[k].description else if (k < special.len) (if (k == 0) "The editor's selection" else "The open files' problems") else "";
        const dw = if (detail.len > 0) @round(@min(r.w * 0.45, 200 * sc)) else 0;
        try w.labelDraw(f, .{ .x = r.x + pad, .y = r.y, .w = @max(0, r.w - dw - 2 * pad), .h = r.h }, name, .{});
        if (dw > 0) try w.labelDraw(f, .{ .x = r.x + r.w - dw - pad, .y = r.y, .w = dw, .h = r.h }, detail, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
    }
    const res = try l.end();
    p.selected = sel;
    try pop.end();
    if (res.pressed) |k| if (k < n) try insertPick(v, cm, t.start, t.end, t.slash, names[ranked[k]]);
}

fn closePick(p: *Pick) void {
    p.open = false;
    if (p.files) |*a| a.deinit();
    p.files = null;
    p.list = &.{};
}

/// The word `at..end` replaced by the chosen name, and a space unless
/// one follows; the caret after it. The name kept as a chip.
fn insertPick(v: *View, cm: *Composer, at_in: usize, end_in: usize, slash: bool, name: []const u8) !void {
    const gpa = v.editor.gpa;
    // A path's spaces and `%` percent-encoded (#556 review): a mention is
    // one word, read back by `mentionBlocks`.
    var tok_list: std.ArrayList(u8) = .empty;
    errdefer tok_list.deinit(gpa);
    try tok_list.append(gpa, if (slash) '/' else '@');
    for (name) |ch| switch (ch) {
        ' ', '\t', '\r', '\n', '%' => try tok_list.print(gpa, "%{X:0>2}", .{ch}),
        else => try tok_list.append(gpa, ch),
    };
    const tok = try tok_list.toOwnedSlice(gpa);
    var owned = true;
    defer if (owned) gpa.free(tok);
    var at = at_in;
    var end = end_in;
    // Glued to a word before it (#556 review): a space first, so it's a
    // mention of its own.
    if (at > 0 and std.mem.indexOfScalar(u8, " \t\r\n", cm.input.items[at - 1]) == null) {
        try cm.input.insert(gpa, at, ' ');
        at += 1;
        end += 1;
    }
    const spaced = end < cm.input.items.len and std.mem.indexOfScalar(u8, " \t\r\n", cm.input.items[end]) != null;
    try cm.input.replaceRange(gpa, at, end - at, tok);
    if (!spaced) try cm.input.insert(gpa, at + tok.len, ' ');
    var known = false;
    for (cm.pick.picked.items) |x| known = known or std.mem.eql(u8, x, tok);
    if (!known and cm.pick.picked.items.len < max_chips) {
        try cm.pick.picked.append(gpa, tok);
        owned = false;
    }
    cm.pick.stale = true;
    if (cm.history) |*h| h.clear();
    cm.pick.place = at + tok.len + 1;
    // Tab (or a click on a row) may have moved the focus: back to the box.
    cm.focus_input = true;
    closePick(&cm.pick);
}

/// `%XX` in a mention's path back to its byte; anything else as it is.
fn percentDecoded(a: std.mem.Allocator, t: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, t, '%') == null) return t;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        if (t[i] == '%' and i + 2 < t.len) if (std.fmt.parseInt(u8, t[i + 1 .. i + 3], 16)) |b| {
            try out.append(a, b);
            i += 2;
            continue;
        } else |_| {};
        try out.append(a, t[i]);
    }
    return out.items;
}

/// `file://` and `path` with what a URI can't hold percent-encoded.
fn fileUri(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    // On Windows `file:///C:/a%20b/x` (#680), as the language servers'.
    return @import("../lsp/Servers.zig").fileUri(a, "", path);
}

/// The blocks a message's mentions send (#518): `@<path>` inside the
/// folder a link, or the file's text when the agent takes embedded
/// context (each at most `max_embed`, `max_embed_total` in all);
/// `@selection` the editor's selection; `@problems` the open files'
/// problems as text. Anything else stays plain text in the message.
pub fn mentionBlocks(v: *View, cm: *Composer, a: std.mem.Allocator, body: []const u8) ![]const Session.Block {
    var out: std.ArrayList(Session.Block) = .empty;
    const embed = cm.session.client.caps.embedded_context;
    var total: usize = 0;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.tokenizeAny(u8, body, " \t\r\n");
    while (it.next()) |word| {
        if (word.len < 2 or word[0] != '@') continue;
        const name = std.mem.trimEnd(u8, word[1..], ".,;:!?)\"'");
        if (name.len == 0 or (try seen.getOrPut(a, name)).found_existing) continue;
        if (std.mem.eql(u8, name, "selection")) {
            const doc = v.document orelse continue;
            // Only a file the agent may read itself (#518 review).
            const files = v.files orelse continue;
            if (doc.isUntitled() or !v.hasProject() or !try fs.allowed(files, a, v.project.root, doc.path)) continue;
            const sels = v.editor.selectionsOf(@import("../Buffer.zig").local) catch continue;
            var size: usize = 0;
            for (0..sels.list.items.len) |i| {
                const from, const to = sels.range(&v.editor.buffer, i);
                size += to - from;
            }
            if (size == 0 or size > max_embed) continue;
            const text = try v.editor.selectedText(@import("../Buffer.zig").local, a);
            const where = doc.path;
            if (embed and total + text.len <= max_embed_total) {
                total += text.len;
                try out.append(a, .embedded(try fileUri(a, doc.path), text));
            } else try out.append(a, .{ .text = try std.fmt.allocPrint(a, "The selection in {s}:\n{s}", .{ where, text }) });
        } else if (std.mem.eql(u8, name, "problems")) {
            const pp = @import("../problems_panel.zig");
            // The problems of files the agent may read itself (#518 review).
            const files = v.files orelse continue;
            if (!v.hasProject()) continue;
            var docs: std.ArrayList(*const @import("../Document.zig")) = .empty;
            for (try pp.docsOf(a, files, v.document)) |d| {
                if (!d.isUntitled() and try fs.allowed(files, a, v.project.root, d.path)) try docs.append(a, d);
            }
            const rows = try pp.collect(a, docs.items);
            try out.append(a, .{ .text = try std.fmt.allocPrint(a, "The open files' problems:\n{s}", .{try pp.json(a, rows)}) });
        } else {
            const rel = try percentDecoded(a, name);
            if (!v.hasProject() or std.fs.path.isAbsolute(rel)) continue;
            const files = v.files orelse continue;
            const t = if (cm.tracker) |*x| x else continue;
            const path = try std.fs.path.join(a, &.{ v.project.root, rel });
            const room = @min(max_embed, max_embed_total - total);
            switch (try fs.mention(t, files, a, v.project.root, path, embed, room)) {
                .embed => |e| {
                    total += e.text.len;
                    try out.append(a, .embedded(try fileUri(a, e.real), e.text));
                },
                .link => |l| try out.append(a, .link(try fileUri(a, l.real), std.fs.path.basename(l.real))),
                .refused => {},
            }
        }
    }
    return out.items;
}

/// The agent's text said at most this often, in milliseconds.
pub const announce_ms = 2000;
/// A diff's lines shown, at most, each side.
pub const max_diff_lines = 40;
/// The agent's file reads and writes answered a frame, at most.
pub const max_file_asks = 8;
/// Writes remembered for Review and Undo, at most (the oldest go).
pub const max_writes = 64;
/// A write's texts kept for Review, at most, each side: past it Review
/// opens the file alone.
pub const max_review = 2 << 20;

/// An agent's write swala applied (#515): what was there and what it
/// wrote, for Review; Undo by its path.
pub const Write = struct {
    /// As the agent gave it.
    path: []const u8,
    /// Null when past `max_review`.
    before: ?[]const u8,
    after: ?[]const u8,
    undone: bool = false,

    fn deinit(w_: *Write, gpa: std.mem.Allocator) void {
        gpa.free(w_.path);
        if (w_.before) |b| gpa.free(b);
        if (w_.after) |a| gpa.free(a);
    }
};

/// A composer: its session and what the view keeps.
pub const Composer = struct {
    /// The message box, and the frame it was laid out in: a drop's
    /// mentions land there (#542).
    box_rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    box_serial: u64 = 0,
    session: Session,
    /// Which of `Config.composers` runs (or will).
    backend: usize = 0,
    /// The backend the session runs: its plugin's id, a NUL, its name
    /// (`keyOf`); empty when none fit, which `stillHome` refuses.
    ran: [256]u8 = undefined,
    ran_len: usize = 0,
    /// The message box.
    input: std.ArrayList(u8) = .empty,
    history: ?w.TextHistory = null,
    /// The box's id last frame, for its keys (Enter, Escape).
    input_id: zui.Id = .none,
    /// Give the box the keys next frame.
    focus_input: bool = false,
    /// The `@` or `/` list over the box (#518).
    pick: Pick = .{},
    /// Give them once the session opens: the person started it (an
    /// agent's start clears it, `spec.keepKeys`).
    focus_on_open: bool = false,
    /// How the program ran (#151), for Output and the status.
    tool: Client.Tool = .{},
    /// Tests start the fake agent here.
    launcher: ?Client.Launch = null,
    /// Thoughts opened, by entry index.
    open_thoughts: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Diffs shown whole, by entry index: a bit per diff.
    open_diffs: std.AutoHashMapUnmanaged(usize, u64) = .empty,
    /// Each item's top, laid out at `laid_w` for `laid_gen`.
    tops: std.ArrayList(f32) = .empty,
    /// Each entry's height and what it was measured for; the first
    /// `keyed` are good.
    keys: std.ArrayList(Key) = .empty,
    heights: std.ArrayList(f32) = .empty,
    keyed: usize = 0,
    dropped: usize = 0,
    height: f32 = 0,
    laid_w: f32 = -1,
    laid_gen: u64 = std.math.maxInt(u64),
    /// Keep the transcript at its end while it was there.
    at_end: bool = true,
    /// The agent text said last, and when.
    said: std.ArrayList(u8) = .empty,
    said_ms: i64 = -announce_ms,
    /// Permission questions already said as alerts.
    alerted: usize = 0,
    /// The files the session read and wrote (#515), by its author.
    tracker: ?fs.Tracker = null,
    /// Sessions started: each its own author, `1 << 30` and up.
    sessions: u32 = 0,
    /// Its writes, oldest first; `writes_gen` moves with each.
    writes: std.ArrayList(Write) = .empty,
    writes_gen: u64 = 0,
    /// The agent's terminals (#516), in the terminal panel by capture.
    terms: std.ArrayList(AgentTerm) = .empty,
    /// `terminal/create`s waiting for the panel's run slot, oldest first.
    creates: std.ArrayList(Session.TermAsk) = .empty,
    /// The create the panel is starting, by its token.
    creating: ?u64 = null,
    /// The folder's sessions (#517), read when the folder is first seen
    /// (`kept_root`: a hash of its root), written when they change.
    kept: ?acp_history.History = null,
    kept_root: u64 = 0,
    kept_written: u64 = 0,
    /// A session started afresh: the last one's terminals released at
    /// the next poll (where their fds are unwatched).
    drop_terms: bool = false,
    /// The descriptors watched (`flush`).
    watched_from: i32 = -1,
    watched_to: i32 = -1,
    watched_err: i32 = -1,
    /// Windows (#680): the agent's stdin while output waits for it (zui
    /// reads its stdout and stderr and wakes the window itself).
    watched_in: ?*anyopaque = null,

    fn deinit(c: *Composer, gpa: std.mem.Allocator) void {
        if (c.pick.files) |*a| a.deinit();
        forgetChips(&c.pick, gpa);
        c.pick.picked.deinit(gpa);
        c.pick.chips.deinit(gpa);
        c.session.deinit();
        c.input.deinit(gpa);
        if (c.history) |*h| h.deinit();
        c.open_thoughts.deinit(gpa);
        c.open_diffs.deinit(gpa);
        c.tops.deinit(gpa);
        c.keys.deinit(gpa);
        c.heights.deinit(gpa);
        c.said.deinit(gpa);
        if (c.tracker) |*t| t.deinit();
        for (c.writes.items) |*x| x.deinit(gpa);
        c.writes.deinit(gpa);
        for (c.terms.items) |*t| t.waiters.deinit(gpa);
        c.terms.deinit(gpa);
        for (c.creates.items) |*a| a.deinit();
        c.creates.deinit(gpa);
        if (c.kept) |*k| k.deinit();
    }
};

/// The view's composer, made on first use.
pub fn of(v: *View) error{OutOfMemory}!*Composer {
    if (v.composer) |c| return c;
    const gpa = v.editor.gpa;
    const c = try gpa.create(Composer);
    c.* = .{ .session = .init(gpa) };
    v.composer = c;
    return c;
}

/// Frees it, the agent stopped.
pub fn deinit(v: *View) void {
    const c = v.composer orelse return;
    c.deinit(v.editor.gpa);
    v.editor.gpa.destroy(c);
    v.composer = null;
}

/// The composers enabled plugins bring, the default first.
pub fn backends(v: *const View) []const config.ComposerOf {
    return if (v.files) |x| x.config.composers else &.{};
}

/// Whether there's a composer to show: one plugin's is on.
pub fn available(v: *const View) bool {
    return backends(v).len > 0;
}

/// The backend chosen, or null when none is on.
fn chosen(v: *const View, c: *const Composer) ?config.ComposerOf {
    const list = backends(v);
    if (list.len == 0) return null;
    return list[@min(c.backend, list.len - 1)];
}

/// What the composer's title is: the backend's, else its name.
fn titleOf(b: config.ComposerOf) []const u8 {
    return if (b.composer.title.len > 0) b.composer.title else b.composer.name;
}

/// Output's channel for it.
fn channel(arena: std.mem.Allocator, b: config.ComposerOf) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "Agent: {s}", .{titleOf(b)});
}

/// `toggle_composer`: shown in the side bar (the others hidden), the
/// box given the keys; or hidden.
pub fn toggle(v: *View) error{OutOfMemory}!void {
    if (v.composer_shown) return @import("places.zig").hide(v, .composer);
    try show(v);
}

/// Whether Escape on `id` is the composer's: its box while a turn runs
/// (it stops the turn) or its list is open (#606 review), not the
/// panel's to hide.
pub fn takesEscape(v: *const View, id: zui.Id) bool {
    const c = v.composer orelse return false;
    if (id == .none or id != c.input_id) return false;
    return c.pick.open or c.session.state == .prompting;
}

pub fn show(v: *View) error{OutOfMemory}!void {
    if (!available(v)) return v.say(.info, "No composer is on: turn on a plugin that brings one (Claude, in the Plugins view)", .{});
    const places = @import("places.zig");
    if (places.placeOf(v, .composer) == .panel) {
        @import("dock.zig").show(v, .composer);
    } else {
        places.clearFor(v, .composer);
        v.composer_shown = true;
    }
    (try of(v)).focus_input = true;
}

/// `@<rel>` put in the box at its caret as a chip, the composer shown
/// (#531's Mention in Composer).
pub fn mentionPath(v: *View, rel: []const u8) !void {
    try show(v);
    if (!available(v)) return;
    const cm = try of(v);
    const at = @min(cm.pick.caret, cm.input.items.len);
    try insertPick(v, cm, at, at, false, if (rel.len == 0) "." else rel);
}

/// Whether the agent's session still runs where it may: the folder it
/// started in still open and trusted, its backend still on.
fn stillHome(v: *View, c: *Composer) bool {
    if (!trusted(v) or !std.mem.eql(u8, c.session.cwd.items, v.project.root) or c.ran_len == 0) return false;
    for (backends(v)) |b| {
        var buf: [256]u8 = undefined;
        if (std.mem.eql(u8, keyOf(&buf, b) catch continue, c.ran[0..c.ran_len])) return true;
    }
    return false;
}

pub fn keyOf(buf: *[256]u8, b: config.ComposerOf) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}\x00{s}", .{ b.plugin.id, b.composer.name });
}

/// Whether the folder is one the agent may run in.
fn trusted(v: *View) bool {
    return v.hasProject() and v.trust.trusts(v.project.root);
}

/// Starts the chosen backend in the folder; why not, in words (in
/// `arena`), else null.
pub fn start(v: *View, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    // Linux and Windows (#680), the language servers' pipes.
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return "Agents aren't " ++ @import("../lsp/Servers.zig").not_here ++ " yet";
    const c = try of(v);
    const b = chosen(v, c) orelse return "No composer is on";
    if (!v.hasProject()) return "Open a folder first: an agent works in one";
    if (!trusted(v)) return try std.fmt.allocPrint(arena, "{s} runs programs in the folder: trust it first (Trust Folder)", .{titleOf(b)});
    if (c.session.state != .idle) return null;
    var launcher: Client.Launch = c.launcher orelse if (v.servers) |s| s.launch else return "Agents can't be started here";
    const argv = b.composer.command;
    c.tool = .{};
    if (argv.len > 0 and std.fs.path.isAbsolute(argv[0])) {
        // The plugin's own copy: PATH's wins; a Node program run by the
        // Node the servers use.
        c.tool.bundled = true;
        if (b.composer.runtime == .node) if (v.servers) |s| {
            c.tool.node = s.nodePath();
        };
    }
    launcher.tool = &c.tool;
    _ = c.open_thoughts.clearRetainingCapacity();
    c.open_diffs.clearRetainingCapacity();
    c.keyed = 0;
    c.focus_on_open = true;
    c.laid_gen = std.math.maxInt(u64);
    c.alerted = 0;
    c.at_end = true;
    c.ran_len = if (keyOf(&c.ran, b)) |k| k.len else |_| 0;
    // Its own author, its files offered (#515).
    c.sessions +%= 1;
    c.drop_terms = true;
    const author: u32 = (1 << 30) + c.sessions;
    if (c.tracker) |*t| {
        t.clear();
        t.author = author;
    } else c.tracker = .init(v.editor.gpa, author);
    for (c.writes.items) |*x| x.deinit(v.editor.gpa);
    c.writes.clearRetainingCapacity();
    c.writes_gen +%= 1;
    c.session.fs = v.files != null;
    c.session.terminals = v.terminals.gpa != null;
    c.session.start(launcher, argv, v.project.root, titleOf(b)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => null,
        error.NotFound, error.NotThere => if (b.composer.install_hint.len > 0)
            try std.fmt.allocPrint(arena, "{s} isn't installed: {s}", .{ std.fs.path.basename(argv[0]), b.composer.install_hint })
        else
            try std.fmt.allocPrint(arena, "{s} isn't installed", .{std.fs.path.basename(argv[0])}),
        error.Failed => try std.fmt.allocPrint(arena, "{s} couldn't be started", .{std.fs.path.basename(argv[0])}),
    };
    return null;
}

/// `start`, what stopped it said.
pub fn startSaid(v: *View, arena: std.mem.Allocator) error{OutOfMemory}!void {
    if (try start(v, arena)) |why| v.say(.warning, "{s}", .{why});
}

/// `new_composer_session`: the agent stopped and started afresh.
pub fn newSession(v: *View, arena: std.mem.Allocator) error{OutOfMemory}!void {
    const c = try of(v);
    c.session.stop();
    try startSaid(v, arena);
}

/// Sends the box's text (or `text`) to the open session; why not, in
/// words.
pub fn send(v: *View, arena: std.mem.Allocator, text: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const c = try of(v);
    const body = std.mem.trim(u8, text orelse c.input.items, " \t\r\n");
    if (body.len == 0) return "Type a message first";
    if (c.session.state == .prompting) return "The agent is still working: wait, or Stop it";
    if (c.session.state != .ready) return "The agent isn't ready yet";
    if (!stillHome(v, c)) return "The agent's folder is closed or no longer trusted";
    const blocks = try mentionBlocks(v, c, arena, body);
    c.session.sendWith(body, blocks) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotReady => "The agent isn't ready yet",
        error.TooLarge => "The message is too long",
    };
    if (c.kept) |*k| try k.title(c.session.session_id.items, body);
    if (text == null) {
        c.input.clearRetainingCapacity();
        if (c.history) |*h| h.clear();
        forgetChips(&c.pick, v.editor.gpa);
    }
    c.at_end = true;
    return null;
}

/// Each frame, before the view: what the agent said taken in, notices
/// said, its stderr into Output.
pub fn poll(v: *View, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    const c = v.composer orelse return;
    const s = &c.session;
    // Its terminals released once the session is over (a folder switch
    // or lost trust stops it first: killed).
    if (s.state == .idle or c.drop_terms) dropTerms(v, c, f.sources);
    if (s.state == .idle and s.client.state == .dead and s.said.items.len == 0) return;
    if (s.state != .idle and !stillHome(v, c)) {
        s.stop();
        dropTerms(v, c, f.sources);
        v.say(.warning, "{s} was stopped: its folder is closed or no longer trusted", .{s.title.items});
    }
    try s.poll(f.time_ms, f.arena);
    // Each answered from its own arena, freed once answered: one file's
    // text held at a time; at most `max_file_asks` a frame, the rest
    // next frame.
    var asked: usize = 0;
    while (asked < max_file_asks) : (asked += 1) {
        var ask = s.takeFileAsk() orelse break;
        defer ask.deinit();
        try answerFile(v, c, &ask, ask.arena.allocator());
    }
    if (s.file_asks.items.len > 0) f.redrawIn(0);
    try pumpTerms(v, c, f);
    if (s.client.err.isOpen()) s.client.readErrors();
    if (s.client.errors.items.len > 0) {
        if (v.output) |o| if (chosen(v, c)) |b| o.append(try channel(f.arena, b), s.client.errors.items);
        s.client.errors.clearRetainingCapacity();
    }
    var said: std.ArrayList(Session.Said) = .empty;
    try s.takeSaid(&said, f.arena);
    const title = s.title.items;
    for (said.items) |x| switch (x) {
        // The box takes the keys: what's typed next is the message.
        .opened => {
            if (c.focus_on_open) {
                c.focus_input = true;
                c.focus_on_open = false;
            }
            // Kept for the folder (#517).
            if (keptOf(v, c)) |k| {
                const now = if (v.recent_store) |st| std.Io.Clock.real.now(st.io).toSeconds() else 0;
                try k.note(.{ .id = s.session_id.items, .backend = c.ran[0..c.ran_len], .time = now, .reopenable = s.client.caps.load_session });
                try k.setBackend(c.ran[0..c.ran_len]);
            }
        },
        .turn_ended => |stop| switch (stop) {
            .refusal => v.say(.warning, "{s} refused to go on", .{title}),
            .max_tokens, .max_turn_requests => v.say(.warning, "{s} stopped: it reached its limit", .{title}),
            else => {},
        },
        .failed => |why| v.say(.warning, "{s}: {s}", .{ title, why }),
        .ended => |why| v.say(.warning, "{s} stopped: {s}", .{ title, why }),
    };
    // A new question said as an alert (once each).
    if (s.permissions.items.len > c.alerted) {
        const p = s.permissions.items[s.permissions.items.len - 1];
        v.say(.warning, "{s} asks: {s}", .{ title, p.title });
    }
    c.alerted = s.permissions.items.len;
    if (s.state != .idle) f.redrawIn(announce_ms);
    saveKept(v, c);
}

/// The file of the composer sessions of the folder whose root hashes to
/// `hash`, in the state folder.
fn keptName(buf: []u8, hash: u64) []const u8 {
    return std.fmt.bufPrint(buf, "sessions/{x:0>16}.composer.json", .{hash}) catch unreachable;
}

/// The folder's sessions, read when it's first asked for (none without
/// a folder or a state folder); the backend used last chosen again.
pub fn keptOf(v: *View, c: *Composer) ?*acp_history.History {
    if (v.project.root.len == 0) return null;
    const store = v.recent_store orelse return null;
    const h = std.hash.Wyhash.hash(0, v.project.root);
    if (c.kept != null and c.kept_root == h) return &c.kept.?;
    // Another folder's: written to its own file first.
    saveKept(v, c);
    if (c.kept) |*k| k.deinit();
    c.kept = null;
    var name_buf: [64]u8 = undefined;
    const name = keptName(&name_buf, h);
    const gpa = v.editor.gpa;
    const bytes = store.dir.readFileAlloc(store.io, name, gpa, .limited(acp_history.max_file)) catch |e| blk: {
        if (e != error.FileNotFound) log.warn("{s}: {t}; no composer sessions read", .{ name, e });
        break :blk null;
    };
    defer if (bytes) |b| gpa.free(b);
    c.kept = acp_history.History.parse(gpa, bytes orelse "") catch return null;
    c.kept_root = h;
    c.kept_written = c.kept.?.generation;
    // The backend used last in this folder, when it's still on.
    if (c.session.state == .idle) for (backends(v), 0..) |b, i| {
        var kb: [256]u8 = undefined;
        const key = keyOf(&kb, b) catch continue;
        if (std.mem.eql(u8, key, c.kept.?.backend)) c.backend = i;
    };
    return &c.kept.?;
}

/// The folder's sessions written when they changed.
fn saveKept(v: *View, c: *Composer) void {
    const k = if (c.kept) |*x| x else return;
    if (k.generation == c.kept_written) return;
    const store = v.recent_store orelse return;
    var out: std.Io.Writer.Allocating = .init(v.editor.gpa);
    defer out.deinit();
    k.write(&out.writer) catch return;
    c.kept_written = k.generation;
    // The folder they were read for, whatever is open now.
    var name_buf: [64]u8 = undefined;
    const name = keptName(&name_buf, c.kept_root);
    store.dir.createDirPath(store.io, "sessions") catch |e| return log.warn("sessions: {t}; composer sessions not kept", .{e});
    session_file.write(store.dir, store.io, name, out.written()) catch |e| log.warn("{s}: {t}; composer sessions not kept", .{ name, e });
}

/// `open_composer_session`: session `id` of this folder reopened in its
/// backend (the one running stopped first).
pub fn reopen(v: *View, arena: std.mem.Allocator, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const c = try of(v);
    const k = keptOf(v, c) orelse return "No sessions are kept here";
    const i = k.find(id) orelse return "No such session in this folder";
    const e = k.entries.items[i];
    if (!e.reopenable) return "That session's agent can't reopen it";
    const at = for (backends(v), 0..) |b, n| {
        var kb: [256]u8 = undefined;
        const key = keyOf(&kb, b) catch continue;
        if (std.mem.eql(u8, key, e.backend)) break n;
    } else return "That session's composer is off";
    c.session.stop();
    c.backend = at;
    try c.session.reopen(e.id);
    // Refused or failed: not left for a later start (another folder's).
    errdefer c.session.load_want.clearRetainingCapacity();
    const why = try start(v, arena);
    if (why != null) c.session.load_want.clearRetainingCapacity();
    return why;
}

/// Terminals an agent has at once, at most (#516; the panel's own limit).
pub const max_terminals = 8;

/// One of the agent's terminals: its capture in the panel, and the
/// `terminal/wait_for_exit`s waiting on it.
pub const AgentTerm = struct {
    capture: u32,
    waiters: std.ArrayList(u64) = .empty,
};

/// `terminal/*` answered: creates handed to the panel one at a time,
/// output read from its capture, waits answered once it ends.
fn pumpTerms(v: *View, c: *Composer, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    const s = &c.session;
    const gpa = v.editor.gpa;
    while (s.takeTermAsk()) |taken| {
        var ask = taken;
        var keep = false;
        defer if (!keep) ask.deinit();
        if (ask.method == .terminal_create) {
            if (try refuseCreate(v, c, &ask)) |why| {
                try s.refuseTerm(ask.token, why);
                continue;
            }
            try c.creates.append(gpa, ask);
            keep = true;
            continue;
        }
        const k = termIndex(c, ask.terminal_id) orelse {
            try s.refuseTerm(ask.token, try std.fmt.allocPrint(ask.arena.allocator(), "No terminal {s}: released, or never made", .{ask.terminal_id}));
            continue;
        };
        const t = &c.terms.items[k];
        const cap = v.terminals.captureOf(t.capture) orelse {
            try s.refuseTerm(ask.token, "That terminal is gone");
            continue;
        };
        switch (ask.method) {
            .terminal_output => try s.answerTerm(ask.token, .{ .output = cap.text.items, .truncated = cap.truncated, .exitStatus = exitStatus(cap.exit) }),
            .terminal_wait_for_exit => if (cap.exit) |e| try s.answerTerm(ask.token, exitStatus(e).?) else try t.waiters.append(gpa, ask.token),
            .terminal_kill => {
                v.terminals.killCapture(t.capture);
                try s.answerTerm(ask.token, .{});
            },
            .terminal_release => {
                for (t.waiters.items) |w_| try s.refuseTerm(w_, "The terminal was released");
                t.waiters.deinit(gpa);
                v.terminals.releaseCapture(t.capture, f.sources);
                _ = c.terms.orderedRemove(k);
                try s.answerTerm(ask.token, .{});
            },
            else => unreachable,
        }
    }
    // The panel's answer to the create it was starting; one nobody
    // waits for any more (its session gone) released, its program too.
    if (v.terminals.takeRun(.agent)) |ran| {
        if (c.creating == ran.token) {
            c.creating = null;
            if (ran.capture) |id| {
                try c.terms.append(gpa, .{ .capture = id });
                try s.answerTerm(ran.token, .{ .terminalId = try termId(f.arena, id) });
            } else try s.refuseTerm(ran.token, ran.why);
        } else if (ran.capture) |id| v.terminals.releaseCapture(id, f.sources);
    }
    v.terminals.keepRun(.agent, c.creating);
    // Nothing more started once the session is over or its folder isn't
    // home and trusted any more.
    if (s.state == .idle or !stillHome(v, c)) {
        dropTerms(v, c, f.sources);
        return;
    }
    // The next create, once the panel's slot is free.
    if (c.creating == null and v.terminals.want_run == null and c.creates.items.len > 0) {
        var ask = c.creates.orderedRemove(0);
        defer ask.deinit();
        const ar = ask.arena.allocator();
        const env = try ar.alloc(@import("../env_probe.zig").Var, ask.env.len);
        for (ask.env, env) |x, *o| o.* = .{ .name = x.name, .value = x.value };
        const title = try std.fmt.allocPrint(ar, "Agent: {s}", .{std.fs.path.basename(ask.command)});
        var path = ask.command;
        var args = ask.args;
        var vars = env;
        // Windows: a batch file (npm's shims) through cmd.exe (#680).
        if (builtin.os.tag == .windows) if (v.terminals.io) |tio| {
            const run_file = @import("run_file.zig");
            var map = try run_file.mergedEnv(v, ar);
            // The program looked for as the terminal will: on the request's
            // PATH when it gives one; nothing else of it chooses cmd.exe
            // (#698 review).
            for (ask.env) |x| if (std.ascii.eqlIgnoreCase(x.name, "PATH") or std.ascii.eqlIgnoreCase(x.name, "PATHEXT")) try map.put(x.name, x.value);
            var why: []const u8 = "";
            const got = run_file.viaCmd(ar, tio, &map, ask.command, ask.args, &why) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => return s.refuseTerm(ask.token, why),
            };
            if (got) |sh| {
                path = sh.path;
                args = sh.args;
                vars = try std.mem.concat(ar, @import("../env_probe.zig").Var, &.{ env, sh.env });
            }
        };
        try v.terminals.openRunFor(.agent, ask.token, .{ .name = title, .path = path, .args = args, .env = vars, .cwd = ask.cwd }, @intCast(@min(ask.output_limit orelse terminal_panel.max_capture, terminal_panel.max_capture)));
        c.creating = ask.token;
    }
    if (c.creating != null or c.creates.items.len > 0) f.redrawIn(16);
    // Waits answered once their terminal ended.
    for (c.terms.items) |*t| if (t.waiters.items.len > 0) {
        const cap = v.terminals.captureOf(t.capture) orelse continue;
        const e = cap.exit orelse {
            f.redrawIn(50);
            continue;
        };
        for (t.waiters.items) |w_| try s.answerTerm(w_, exitStatus(e).?);
        t.waiters.clearRetainingCapacity();
    };
}

/// Why `ask`'s terminal can't be made: past the limit, an untrusted
/// folder, a folder outside the project. Its `cwd` made real (the
/// project's root when none).
fn refuseCreate(v: *View, c: *Composer, ask: *Session.TermAsk) error{OutOfMemory}!?[]const u8 {
    if (c.terms.items.len + c.creates.items.len + @intFromBool(c.creating != null) >= max_terminals) return "At most 8 terminals at once: release one first";
    if (!stillHome(v, c)) return "The folder is closed or no longer trusted";
    const ar = ask.arena.allocator();
    const io = v.terminals.io orelse return "Terminals aren't open here";
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, v.project.root, ar) catch return "The folder can't be reached";
    const want = ask.cwd orelse root;
    // Neither the folder nor the program a share, before anything touches
    // it: on Windows reaching one sends the user's credentials to its host
    // (#680 review).
    const local = @import("../dap/Client.zig").localAbsolute;
    if (!local(builtin.os.tag, want)) return "cwd isn't an absolute path on this machine";
    if (std.fs.path.isAbsolute(ask.command) and !local(builtin.os.tag, ask.command)) return "The program isn't a path on this machine: give its whole path from its drive, or its name on PATH";
    // Nor a link on the way to one (#698 review).
    const dap = @import("../dap/Client.zig");
    if (!dap.localAllTheWay(io, want)) return "cwd leads through a link to a share or a path not on this machine";
    if (std.fs.path.isAbsolute(ask.command) and !dap.localAllTheWay(io, ask.command)) return "The program leads through a link to a share or a path not on this machine";
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, want, ar) catch return "cwd isn't a folder swala can reach";
    if (!std.mem.eql(u8, real, std.mem.trimEnd(u8, root, "/")) and fs.inside(root, real) == null) return "cwd is outside the folder: terminals run only inside it";
    ask.cwd = real;
    return null;
}

/// Lines of a terminal shown on its card.
pub const term_lines = 5;

/// The last `n` lines of `text` (a last line break left out), oldest first.
fn lastLines(text: []const u8, n: usize) std.mem.SplitIterator(u8, .scalar) {
    const t = std.mem.trimEnd(u8, text, "\n");
    var from = t.len;
    var k: usize = 0;
    while (from > 0) {
        if (t[from - 1] == '\n') {
            k += 1;
            if (k == n) break;
        }
        from -= 1;
    }
    return std.mem.splitScalar(u8, t[from..], '\n');
}

/// The terminal named `id` ("term-3").
fn termIndex(c: *Composer, id: []const u8) ?usize {
    const n = std.fmt.parseInt(u32, if (std.mem.startsWith(u8, id, "term-")) id[5..] else return null, 10) catch return null;
    for (c.terms.items, 0..) |t, i| if (t.capture == n) return i;
    return null;
}

fn termId(arena: std.mem.Allocator, capture: u32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "term-{d}", .{capture});
}

const ExitStatus = struct { exitCode: ?u32 = null, signal: ?[]const u8 = null };

fn exitStatus(e: ?@import("../terminal/pty.zig").Exit) ?ExitStatus {
    return switch (e orelse return null) {
        .code => |x| .{ .exitCode = x },
        .signal => |x| .{ .signal = switch (x) {
            1 => "SIGHUP",
            2 => "SIGINT",
            3 => "SIGQUIT",
            6 => "SIGABRT",
            9 => "SIGKILL",
            11 => "SIGSEGV",
            13 => "SIGPIPE",
            15 => "SIGTERM",
            else => "SIGNAL",
        } },
    };
}

/// The session's terminals released (their programs hung up), the
/// creates waiting dropped.
fn dropTerms(v: *View, c: *Composer, sources: ?*zui.Sources) void {
    const gpa = v.editor.gpa;
    for (c.terms.items) |*t| {
        v.terminals.releaseCapture(t.capture, sources);
        t.waiters.deinit(gpa);
    }
    c.terms.clearRetainingCapacity();
    for (c.creates.items) |*a| a.deinit();
    c.creates.clearRetainingCapacity();
    v.terminals.keepRun(.agent, null);
    // Started but not claimed yet: released, its program hung up.
    if (v.terminals.takeRun(.agent)) |ran| if (ran.capture) |id| v.terminals.releaseCapture(id, sources);
    c.creating = null;
    c.drop_terms = false;
}

/// An agent's read or write answered through swala's buffers.
fn answerFile(v: *View, c: *Composer, ask: *Session.FileAsk, arena: std.mem.Allocator) error{OutOfMemory}!void {
    const s = &c.session;
    if (!stillHome(v, c)) return s.refuseFile(ask.token, false, "The folder is closed or no longer trusted");
    const files = v.files orelse return s.refuseFile(ask.token, false, "swala has no files open here");
    const t = if (c.tracker) |*x| x else return s.refuseFile(ask.token, false, "No session");
    const root = files.dir.realPathFileAlloc(files.io, v.project.root, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return s.refuseFile(ask.token, false, "The folder can't be reached"),
    };
    if (!ask.write) return switch (try fs.read(t, files, arena, root, ask.path, ask.line, ask.limit)) {
        .ok => |text| s.answerRead(ask.token, text),
        .refused => |why| s.refuseFile(ask.token, false, why),
        .missing => |why| s.refuseFile(ask.token, true, why),
    };
    switch (try fs.write(t, files, arena, root, ask.path, ask.content)) {
        .refused => |why| return s.refuseFile(ask.token, false, why),
        .ok => |done| {
            try remember(v, c, ask.path, done.before, ask.content);
            try s.answerWrite(ask.token);
        },
    }
}

/// A write kept for Review and Undo.
fn remember(v: *View, c: *Composer, path: []const u8, before: []const u8, after: []const u8) error{OutOfMemory}!void {
    const gpa = v.editor.gpa;
    try c.writes.ensureUnusedCapacity(gpa, 1);
    var x: Write = .{ .path = try gpa.dupe(u8, path), .before = null, .after = null };
    errdefer x.deinit(gpa);
    if (before.len <= max_review and after.len <= max_review) {
        x.before = try gpa.dupe(u8, before);
        x.after = try gpa.dupe(u8, after);
    }
    if (c.writes.items.len == max_writes) {
        var old = c.writes.orderedRemove(0);
        old.deinit(gpa);
    }
    c.writes.appendAssumeCapacity(x);
    c.writes_gen +%= 1;
}

/// The last write to `path`, if any.
fn writeOf(c: *Composer, path: []const u8) ?*Write {
    var i = c.writes.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, c.writes.items[i].path, path)) return &c.writes.items[i];
    }
    return null;
}

/// Review: the file shown, and what swala applied beside what was there.
pub fn review(v: *View, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const c = v.composer orelse return "No composer session";
    const x = writeOf(c, path) orelse return "The agent hasn't written that file";
    if (!(v.openFile(path) catch false)) return "The file can't be opened";
    const before = x.before orelse return null;
    const after = x.after.?;
    var line: u32 = 0;
    var k: usize = 0;
    while (k < @min(before.len, after.len) and before[k] == after[k]) : (k += 1) {
        if (before[k] == '\n') line += 1;
    }
    var label_buf: [160]u8 = undefined;
    var title_buf: [300]u8 = undefined;
    try v.diff_view.openCompare(v.editor.gpa, before, after, .{
        .k = 0,
        .n = 1,
        .line = line,
        .current = "Before",
        .incoming = std.fmt.bufPrint(&label_buf, "{s}'s change", .{c.session.title.items}) catch "The agent's change",
        .serial = v.openingSerial(),
        // Not a conflict (#606 review).
        .title = std.fmt.bufPrint(&title_buf, "{s}: before and the agent's change", .{std.fs.path.basename(path)}) catch "Before and the agent's change",
    });
    return null;
}

/// Undo: the session's last write to `path` taken back.
pub fn undoWrite(v: *View, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const c = v.composer orelse return "No composer session";
    const t = if (c.tracker) |*x| x else return "No composer session";
    const files = v.files orelse return "No files here";
    const root = files.dir.realPathFileAlloc(files.io, v.project.root, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "The folder can't be reached",
    };
    return switch (try fs.undo(t, files, arena, root, path)) {
        .ok => blk: {
            if (writeOf(c, path)) |x| x.undone = true;
            c.writes_gen +%= 1;
            break :blk null;
        },
        .refused, .missing => |why| why,
    };
}

/// After the view: the agent's ends watched, so what it writes wakes
/// the window.
pub fn flush(v: *View, f: *zui.Ui.Frame) void {
    const c = v.composer orelse return;
    const sources = f.sources orelse return;
    const cl = &c.session.client;
    const live = cl.state != .dead;
    if (comptime builtin.os.tag == .windows) return watchWindows(c, sources, live);
    watch(sources, &c.watched_from, if (live) cl.from.fdOf() else -1, .{ .readable = true });
    watch(sources, &c.watched_err, if (live) cl.err.fdOf() else -1, .{ .readable = true });
    watch(sources, &c.watched_to, if (live and cl.wantsWrite() and cl.to.fdOf() != cl.from.fdOf()) cl.to.fdOf() else -1, .{ .writable = true });
}

/// Windows (#680), as the debugger's (`debug/Session.watchWindows`): the
/// stdin watch goes with its child (`Sources.kill`), so another child's
/// isn't taken for it.
fn watchWindows(c: *Composer, sources: *zui.Sources, live: bool) void {
    const cl = &c.session.client;
    const child = cl.child orelse {
        c.watched_in = null;
        return;
    };
    const stdin = (sources.pipes(child.process) orelse return).stdin orelse return;
    if (c.watched_in != null and c.watched_in != stdin) c.watched_in = null;
    const wants = live and cl.wantsWrite();
    if (wants and c.watched_in == null) {
        if (sources.watchFd(stdin, .{ .writable = true })) |_| {
            c.watched_in = stdin;
        } else |e| log.warn("the agent's input isn't watched: {t}", .{e});
    } else if (!wants and c.watched_in != null) {
        sources.unwatchFd(stdin);
        c.watched_in = null;
    }
}

fn watch(sources: *zui.Sources, at: *i32, fd: i32, how: zui.Sources.Ready) void {
    if (at.* == fd) return;
    if (at.* >= 0) sources.unwatchFd(at.*);
    at.* = -1;
    if (fd >= 0) if (sources.watchFd(fd, how)) |_| {
        at.* = fd;
    } else |e| log.warn("the agent isn't watched: {t}", .{e});
}

// --- the transcript's items

const Item = union(enum) {
    entry: usize,
    plan,
    permission: usize,
};

fn items(arena: std.mem.Allocator, s: *const Session) error{OutOfMemory}![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (0..s.thread.entries.items.len) |i| try out.append(arena, .{ .entry = i });
    if (s.thread.plan.len > 0) try out.append(arena, .plan);
    for (0..s.permissions.items.len) |i| try out.append(arena, .{ .permission = i });
    return out.items;
}

const Look = struct {
    pad: f32,
    gap: f32,
    line: f32,
    size: f32,
    diff: diff_colors.Colors,
    md: md_blocks.Options,
};

/// An item's words, read aloud.
fn itemLabel(arena: std.mem.Allocator, s: *const Session, it: Item) error{OutOfMemory}![]const u8 {
    return switch (it) {
        .entry => |i| blk: {
            const e = s.thread.entries.items[i];
            break :blk switch (e.kind) {
                .user => try std.fmt.allocPrint(arena, "You: {s}", .{e.text.items}),
                .agent => try std.fmt.allocPrint(arena, "{s}: {s}", .{ s.title.items, e.text.items }),
                .thought => "Thought",
                .tool => if (e.tool) |t| try std.fmt.allocPrint(arena, "{s}, {s}", .{ t.title, statusWords(t.status) }) else "Tool call",
            };
        },
        .plan => "Plan",
        .permission => |i| try std.fmt.allocPrint(arena, "{s} asks: {s}", .{ s.title.items, s.permissions.items[i].title }),
    };
}

fn statusWords(st: Thread.Status) []const u8 {
    return switch (st) {
        .pending => "Waiting",
        .in_progress => "Running",
        .completed => "Done",
        .failed => "Failed",
    };
}

fn statusIcon(st: Thread.Status) zui.icons.Icon {
    return switch (st) {
        .pending => lucide.clock,
        .in_progress => lucide.loader,
        .completed => lucide.circle_check,
        .failed => lucide.circle_x,
    };
}

fn kindIcon(k: Thread.ToolKind) zui.icons.Icon {
    return switch (k) {
        .read => lucide.file_text,
        .edit => lucide.file_pen,
        .delete => lucide.trash_2,
        .move => lucide.move,
        .search => lucide.search,
        .execute => lucide.terminal,
        .think => lucide.brain,
        .fetch => lucide.globe,
        .switch_mode, .other => lucide.sparkles,
    };
}

/// `text` wrapped at `width`: its height.
fn wrapped(f: *zui.Ui.Frame, text: []const u8, width: f32) error{OutOfMemory}!f32 {
    const ct = try w.labelContent(f, text, .{ .wrap = true });
    return ct.height(ct.ctx, width);
}

/// Item `it` at `x`, `y`, `width` wide: its height; drawn when `paint`.
fn drawItem(v: *View, f: *zui.Ui.Frame, cm: *Composer, it: Item, x: f32, y: f32, width: f32, l: Look, comptime paint: bool) !f32 {
    const s = &cm.session;
    const c = f.theme.colors;
    const inner = width - 2 * l.pad;
    switch (it) {
        .entry => |i| {
            const e = &s.thread.entries.items[i];
            switch (e.kind) {
                .user, .agent => {
                    const blocks = try md.parse(f.arena, e.text.items);
                    const head = if (e.kind == .user) "You" else s.title.items;
                    var h = l.line;
                    if (paint) try w.label(f, .{ .x = x + l.pad, .y = y, .w = inner, .h = l.line }, head, .{ .color = c.text_muted });
                    const body_h = if (blocks.len == 0) l.line else try md_blocks.height(f, blocks, inner, l.md);
                    if (paint) {
                        if (e.kind == .user) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y + h, .w = width, .h = body_h + l.pad }, .color = c.control, .radius = .all(f.theme.radii.sm * f.scale) } });
                        _ = try md_blocks.draw(f, blocks, x + l.pad, y + h + l.pad / 2, inner, l.md);
                    }
                    h += body_h + l.pad;
                    return h;
                },
                .thought => {
                    const open = cm.open_thoughts.contains(i);
                    if (paint) {
                        const r: Rect = .{ .x = x, .y = y, .w = width, .h = l.line };
                        if (try w.button(f, @src(), r, if (open) "Thought ▾" else "Thought ▸", .{ .key = i, .variant = .flat })) {
                            if (open) _ = cm.open_thoughts.remove(i) else try cm.open_thoughts.put(v.editor.gpa, i, {});
                            cm.laid_gen = std.math.maxInt(u64);
                        }
                    }
                    if (!open) return l.line;
                    const blocks = try md.parse(f.arena, e.text.items);
                    const body_h = if (blocks.len == 0) 0 else try md_blocks.height(f, blocks, inner, l.md);
                    if (paint) _ = try md_blocks.draw(f, blocks, x + l.pad, y + l.line, inner, l.md);
                    return l.line + body_h;
                },
                .tool => {
                    const t = e.tool orelse return 0;
                    var h: f32 = l.pad / 2;
                    // Kind, title, status chip.
                    if (paint) {
                        try w.icon(f, .{ .x = x + l.pad, .y = y + h, .w = l.line, .h = l.line }, kindIcon(t.kind), .{ .color = c.text_muted });
                        const chip = statusWords(t.status);
                        const cw = @ceil(zui.text.width(f.faces, chip, l.size)) + l.line + l.pad;
                        const tx = x + l.pad + l.line + l.pad / 2;
                        try w.label(f, .{ .x = tx, .y = y + h, .w = @max(0, width - (tx - x) - cw - l.pad), .h = l.line }, t.title, .{});
                        const chip_x = x + width - l.pad - cw;
                        const tone = if (t.status == .failed) c.invalid else c.text_muted;
                        try w.icon(f, .{ .x = chip_x, .y = y + h, .w = l.line, .h = l.line }, statusIcon(t.status), .{ .color = tone });
                        try w.label(f, .{ .x = chip_x + l.line, .y = y + h, .w = cw - l.line, .h = l.line }, chip, .{ .color = tone });
                    }
                    h += l.line;
                    for (t.content, 0..) |ct, di| switch (ct) {
                        .text => |txt| {
                            const blocks = try md.parse(f.arena, txt);
                            const bh = if (blocks.len == 0) 0 else try md_blocks.height(f, blocks, inner, l.md);
                            if (paint) _ = try md_blocks.draw(f, blocks, x + l.pad, y + h, inner, l.md);
                            h += bh;
                        },
                        .diff => |d| {
                            // The whole path: a file outside the folder
                            // shows as one.
                            const ph = @max(l.line, @ceil(try wrapped(f, d.path, inner)));
                            if (paint) try w.label(f, .{ .x = x + l.pad, .y = y + h, .w = inner, .h = ph }, d.path, .{ .color = c.text_muted, .wrap = true });
                            h += ph;
                            // A write swala applied there (#515): Review
                            // what it did, Undo it.
                            if (writeOf(cm, d.path)) |wr| {
                                const bh = w.controlHeight(f);
                                if (paint) {
                                    const rw = @ceil(zui.text.width(f.faces, "Review", l.size)) + 3 * l.pad;
                                    if (try w.button(f, @src(), .{ .x = x + l.pad, .y = y + h, .w = rw, .h = bh }, "Review", .{ .key = di })) {
                                        if (try review(v, d.path)) |why| v.say(.info, "{s}", .{why});
                                    }
                                    if (wr.undone) {
                                        try w.label(f, .{ .x = x + 2 * l.pad + rw, .y = y + h, .w = @max(0, inner - rw - l.pad), .h = bh }, "Undone", .{ .color = c.text_muted });
                                    } else if (try w.button(f, @src(), .{ .x = x + 2 * l.pad + rw, .y = y + h, .w = @ceil(zui.text.width(f.faces, "Undo", l.size)) + 3 * l.pad, .h = bh }, "Undo", .{ .key = di })) {
                                        if (try undoWrite(v, f.arena, d.path)) |why| v.say(.warning, "{s}", .{why});
                                        cm.laid_gen = std.math.maxInt(u64);
                                    }
                                }
                                h += bh + l.pad / 2;
                            }
                            // Each side's first `max_diff_lines`, until
                            // Show All: what's left counted beside it.
                            // Open per diff: a bit each (at most
                            // `Thread.Limits.max_tool_content`, 64).
                            const bit: u64 = @as(u64, 1) << @intCast(@min(di, 63));
                            const mask = cm.open_diffs.get(i) orelse 0;
                            const all = mask & bit != 0;
                            const old = try diffLines(f, d.old orelse "", '-', l.diff.removed_line, x, y + h, width, l, all, paint);
                            h += old.h;
                            const new = try diffLines(f, d.new, '+', l.diff.added_line, x, y + h, width, l, all, paint);
                            h += new.h;
                            if (old.left + new.left > 0 or all) {
                                const t_ = if (all) "Show Less" else try std.fmt.allocPrint(f.arena, "Show All ({d} more lines not shown)", .{old.left + new.left});
                                const bh = w.controlHeight(f);
                                if (paint and try w.button(f, @src(), .{ .x = x + l.pad, .y = y + h + l.pad / 4, .w = inner, .h = bh }, t_, .{ .variant = .flat, .key = di })) {
                                    try cm.open_diffs.put(v.editor.gpa, i, mask ^ bit);
                                    cm.laid_gen = std.math.maxInt(u64);
                                }
                                h += bh + l.pad / 2;
                            }
                        },
                        .terminal => |id| {
                            // Its last lines and Show Terminal (#516); the
                            // height fixed, so the output moving doesn't
                            // lay the transcript out again.
                            const cap = if (termIndex(cm, id)) |k| v.terminals.captureOf(cm.terms.items[k].capture) else null;
                            if (paint) {
                                const head = if (cap) |cp| (if (cp.exit) |how| switch (how) {
                                    .code => |x_| try std.fmt.allocPrint(f.arena, "Terminal: exited with code {d}", .{x_}),
                                    .signal => |x_| try std.fmt.allocPrint(f.arena, "Terminal: ended by signal {d}", .{x_}),
                                } else "Terminal: running") else "Terminal: released";
                                try w.label(f, .{ .x = x + l.pad, .y = y + h, .w = inner, .h = l.line }, head, .{ .color = c.text_muted });
                            }
                            h += l.line;
                            if (paint) if (cap) |cp| {
                                var lines = lastLines(cp.text.items, term_lines);
                                var k: usize = 0;
                                while (lines.next()) |line| : (k += 1)
                                    try w.label(f, .{ .x = x + l.pad, .y = y + h + @as(f32, @floatFromInt(k)) * l.line, .w = inner, .h = l.line }, try visible(f.arena, line), .{ .color = c.text });
                            };
                            h += l.line * term_lines;
                            const bh = w.controlHeight(f);
                            if (paint and cap != null and try w.button(f, @src(), .{ .x = x + l.pad, .y = y + h + l.pad / 4, .w = @ceil(zui.text.width(f.faces, "Show Terminal", l.size)) + 3 * l.pad, .h = bh }, "Show Terminal", .{ .key = di }))
                                if (!v.terminals.showCapture(cm.terms.items[termIndex(cm, id).?].capture)) v.say(.info, "That terminal's tab was closed", .{});
                            h += bh + l.pad / 2;
                        },
                    };
                    h += l.pad / 2;
                    if (paint) try f.draw(.{ .border = .{ .bounds = .{ .x = x, .y = y, .w = width, .h = h }, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(f.theme.radii.sm * f.scale) } });
                    return h;
                },
            }
        },
        .plan => {
            var h = l.line;
            if (paint) try w.label(f, .{ .x = x + l.pad, .y = y, .w = inner, .h = l.line }, "Plan", .{ .color = c.text_muted });
            for (s.thread.plan) |st| {
                if (paint) {
                    const mark = switch (st.status) {
                        .completed => lucide.square_check,
                        .in_progress => lucide.square_dot,
                        else => lucide.square,
                    };
                    try f.beginNode(.{ .role = .checkbox, .label = st.text, .checked = st.status == .completed, .checkable = true, .bounds = .{ .x = x, .y = y + h, .w = width, .h = l.line } });
                    defer f.endNode();
                    try w.icon(f, .{ .x = x + l.pad, .y = y + h, .w = l.line, .h = l.line }, mark, .{ .color = if (st.status == .completed) c.accent else c.text_muted });
                    try w.label(f, .{ .x = x + l.pad + l.line + l.pad / 2, .y = y + h, .w = @max(0, inner - l.line - l.pad / 2), .h = l.line }, st.text, .{});
                }
                h += l.line;
            }
            return h;
        },
        .permission => |i| {
            const p = s.permissions.items[i];
            var h = l.pad;
            // The whole question, over as many lines as it takes: what's
            // allowed is never cut short beside its buttons.
            const th = @max(l.line, @ceil(try wrapped(f, p.title, inner)));
            if (paint) try w.label(f, .{ .x = x + l.pad, .y = y + h, .w = inner, .h = th }, p.title, .{ .wrap = true });
            h += th + l.pad / 2;
            // The options, as many a row as fit.
            const bh = w.controlHeight(f);
            var bx = x + l.pad;
            for (p.options, 0..) |o, k| {
                const bw = @min(inner, @ceil(zui.text.width(f.faces, o.name, l.size)) + 4 * l.pad);
                if (bx > x + l.pad and bx + bw > x + l.pad + inner) {
                    bx = x + l.pad;
                    h += bh + l.pad / 2;
                }
                if (paint) {
                    const allow = std.mem.startsWith(u8, o.kind, "allow");
                    if (try w.button(f, @src(), .{ .x = bx, .y = y + h, .w = bw, .h = bh }, o.name, .{ .key = i * 64 + k, .kind = if (allow and k == 0) .primary else .normal })) {
                        // The person's answer: this is their window.
                        s.answerPermission(i, o.id) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.NotFound => {},
                        };
                        cm.laid_gen = std.math.maxInt(u64);
                        cm.focus_input = true;
                        return h + bh + l.pad;
                    }
                }
                bx += bw + l.pad / 2;
            }
            h += bh + l.pad;
            if (paint) try f.draw(.{ .border = .{ .bounds = .{ .x = x, .y = y, .w = width, .h = h }, .color = f.theme.colors.warningColor(), .width = @max(2, @round(2 * f.scale)), .radius = .all(f.theme.radii.sm * f.scale) } });
            return h;
        },
    }
}

/// A side of a diff, a line a row (at most `max_diff_lines`).
fn diffLines(f: *zui.Ui.Frame, text: []const u8, sign: u8, fill: zui.Color, x: f32, y: f32, width: f32, l: Look, all: bool, comptime paint: bool) !struct { h: f32, left: usize } {
    if (text.len == 0) return .{ .h = 0, .left = 0 };
    var h: f32 = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var n: usize = 0;
    const tw = width - 2 * l.pad;
    while (it.next()) |line| : (n += 1) {
        if (n == max_diff_lines and !all) {
            var left: usize = 1;
            while (it.next()) |_| left += 1;
            return .{ .h = h, .left = left };
        }
        // Wrapped, never cut at the side; what can hide or reorder
        // text shown as an escape.
        const shown = try std.fmt.allocPrint(f.arena, "{c} {s}", .{ sign, try visible(f.arena, line) });
        const lh = @max(l.line, @ceil(try wrapped(f, shown, tw)));
        if (paint) {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y + h, .w = width, .h = lh }, .color = fill } });
            try w.label(f, .{ .x = x + l.pad, .y = y + h, .w = tw, .h = lh }, shown, .{ .wrap = true });
        }
        h += lh;
    }
    return .{ .h = h, .left = 0 };
}

/// Whether `c` hides or reorders text: controls but tab, bidi controls,
/// `line` with what would hide or reorder text (controls but tab, bidi
/// controls, zero-width characters, bytes not UTF-8) as `<U+XXXX>` (a
/// bad byte as `<XX>`): a change asked about shows what it is.
pub fn visible(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const n = std.unicode.utf8ByteSequenceLength(line[i]) catch 0;
        const cp: ?u21 = if (n == 0 or i + n > line.len) null else std.unicode.utf8Decode(line[i..][0..n]) catch null;
        if (cp) |c| {
            if (Thread.hidden(c)) try out.print(arena, "<U+{X:0>4}>", .{c}) else try out.appendSlice(arena, line[i..][0..n]);
            i += n;
        } else {
            try out.print(arena, "<{X:0>2}>", .{line[i]});
            i += 1;
        }
    }
    return out.items;
}

/// The composer in `rect`.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: Rect) !void {
    const cm = try of(v);
    const s = &cm.session;
    const c = f.theme.colors;
    const sc_ = f.scale;
    const ch = w.controlHeight(f);
    const pad = @round(8 * sc_);
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    const b = chosen(v, cm) orelse {
        try w.label(f, .{ .x = rect.x + pad, .y = rect.y + pad, .w = rect.w - 2 * pad, .h = ch }, "No composer is on", .{ .color = c.text_muted });
        return;
    };
    const title = titleOf(b);
    var y = rect.y;
    // The header: the backend, New Session.
    {
        const list = backends(v);
        const nw = ch;
        const hr: Rect = .{ .x = rect.x + pad, .y = y, .w = @max(0, rect.w - 3 * pad - nw), .h = ch };
        if (list.len > 1) {
            const names = try f.arena.alloc([]const u8, list.len);
            for (list, names) |x, *n| n.* = titleOf(x);
            var sel = @min(cm.backend, list.len - 1);
            if (try w.dropdown(f, @src(), hr, names, &sel, .{ .label = "Composer" }) and sel != cm.backend) {
                cm.backend = sel;
                if (s.state != .idle) v.say(.info, "{s} stopped: another composer was chosen", .{s.title.items});
                s.stop();
            }
        } else try w.label(f, hr, title, .{});
        if (try w.iconButton(f, @src(), .{ .x = rect.x + rect.w - pad - nw, .y = y, .w = nw, .h = nw }, lucide.message_square_plus, "New Session", .{ .variant = .flat })) {
            v.menu_action = keymap.Keymap.actionOf(f.arena, .{ .string = "new_composer_session" }) catch null;
        }
        try w.tooltip(f, @src(), .{ .x = rect.x + rect.w - pad - nw, .y = y, .w = nw, .h = nw }, "New Session", .{});
        y += ch + pad;
    }
    // The box and its row at the bottom.
    const box_h = @round(ch * 2.5);
    const bottom = rect.y + rect.h - pad - ch - pad / 2 - box_h;
    // Ended with a transcript: Start Again under it, not over its end.
    const ended = s.state == .idle and s.thread.entries.items.len > 0;
    const area: Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = @max(0, bottom - pad - y - if (ended) ch + pad / 2 else 0) };
    // What's in place of a transcript before a session is open.
    switch (s.state) {
        .idle, .starting, .opening, .signing_in => if (s.thread.entries.items.len == 0 or s.state != .idle) {
            try place(v, f, cm, b, .{ .x = area.x + pad, .y = area.y, .w = area.w - 2 * pad, .h = area.h });
        } else try transcript(v, f, cm, area),
        else => try transcript(v, f, cm, area),
    }
    if (ended) {
        // Ended: the transcript stays, Start Again under it.
        const why = s.why();
        const r: Rect = .{ .x = rect.x + pad, .y = area.y + area.h + pad / 2, .w = rect.w - 2 * pad, .h = ch };
        try f.draw(.{ .rect = .{ .bounds = r, .color = c.surface } });
        const bw = @ceil(zui.text.width(f.faces, "Start Again", f.theme.text_sizes.body * sc_)) + 4 * pad;
        if (why.len > 0) try w.label(f, .{ .x = r.x, .y = r.y, .w = @max(0, r.w - bw - pad), .h = ch }, try std.fmt.allocPrint(f.arena, "Stopped: {s}", .{why}), .{ .color = c.text_muted });
        if (try w.button(f, @src(), .{ .x = r.x + r.w - bw, .y = r.y, .w = bw, .h = ch }, "Start Again", .{ .kind = .primary })) try startSaid(v, f.arena);
    }
    // The message box: Enter sends, Shift+Enter a new line, Escape stops.
    var sending = false;
    for (f.events, 0..) |e, ei| {
        if (e != .key or !e.key.pressed or ei >= f.targets.len or f.targets[ei] != cm.input_id or cm.input_id == .none) continue;
        const m = e.key.mods;
        const plain = !m.shift and !m.ctrl and !m.alt and !m.super;
        // The list's keys while it's open (#518).
        if (cm.pick.open and plain) switch (e.key.sym) {
            .up, .down => {
                take(f, ei);
                cm.pick.move += if (e.key.sym == .up) -1 else 1;
                continue;
            },
            .enter, .tab => {
                take(f, ei);
                cm.pick.accept = true;
                continue;
            },
            .escape => {
                take(f, ei);
                cm.pick.hushed = .{ cm.input.items.len, cm.pick.caret };
                closePick(&cm.pick);
                continue;
            },
            else => {},
        };
        if (e.key.sym == .enter and plain) {
            take(f, ei);
            sending = true;
        } else if (e.key.sym == .escape and s.state == .prompting) {
            take(f, ei);
            try s.cancel();
        }
    }
    if (cm.history == null) cm.history = .init(v.editor.gpa);
    const label = try std.fmt.allocPrint(f.arena, "Message {s}", .{title});
    if (cm.pick.stale) try findChips(&cm.pick, v.editor.gpa, cm.input.items);
    cm.box_rect = .{ .x = rect.x + pad, .y = bottom, .w = rect.w - 2 * pad, .h = box_h };
    cm.box_serial = f.serial;
    const box = try w.textArea(f, @src(), cm.box_rect, v.editor.gpa, &cm.input, .{
        .label = label,
        .placeholder = try std.fmt.allocPrint(f.arena, "{s} (Enter to send, Shift+Enter for a new line)", .{label}),
        .max_len = Session.max_prompt,
        .history = &cm.history.?,
        .select = if (cm.pick.place) |at| .{ .anchor = at, .caret = at } else null,
        .atomic = cm.pick.chips.items,
        .disabled = s.state == .idle and !trusted(v),
    });
    cm.input_id = box.id;
    cm.pick.place = null;
    cm.pick.caret = box.caret;
    if (box.changed) cm.pick.stale = true;
    if (s.state == .ready or s.state == .prompting) {
        const at: Rect = if (f.text_area) |ta| .{ .x = ta.x, .y = ta.y, .w = ta.w, .h = ta.h } else .{ .x = rect.x + pad, .y = bottom, .w = 1, .h = box_h };
        try pickPopup(v, f, cm, at);
    } else closePick(&cm.pick);
    if (cm.focus_input) {
        cm.focus_input = false;
        f.focus(box.id);
    }
    if (box.submitted) sending = true;
    // Send or Stop; the mode beside them.
    const ry = bottom + box_h + pad / 2;
    const prompting = s.state == .prompting;
    const sw = @ceil(zui.text.width(f.faces, "Send", f.theme.text_sizes.body * sc_)) + 4 * pad;
    const sr: Rect = .{ .x = rect.x + rect.w - pad - sw, .y = ry, .w = sw, .h = ch };
    if (prompting) {
        if (try w.button(f, @src(), sr, "Stop", .{})) try s.cancel();
    } else {
        const empty = std.mem.trim(u8, cm.input.items, " \t\r\n").len == 0;
        if (try w.button(f, @src(), sr, "Send", .{ .kind = .primary, .disabled = empty or s.state != .ready })) sending = true;
    }
    if (s.modes.len > 0) {
        const names = try f.arena.alloc([]const u8, s.modes.len);
        var sel: usize = s.modes.len;
        for (s.modes, names, 0..) |m, *n, k| {
            n.* = m.name;
            if (std.mem.eql(u8, m.id, s.currentMode())) sel = k;
        }
        const was = sel;
        if (sel == s.modes.len) sel = 0;
        const mr: Rect = .{ .x = rect.x + pad, .y = ry, .w = @max(0, @min(rect.w / 2, sr.x - rect.x - 2 * pad)), .h = ch };
        if (try w.dropdown(f, @src(), mr, names, &sel, .{ .label = "Mode" }) and sel != was) {
            s.setMode(s.modes[sel].id) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotReady, error.NotFound => v.say(.info, "{s} is still switching modes", .{title}),
            };
        }
    }
    if (sending and !prompting) if (try send(v, f.arena, null)) |why| {
        if (s.state == .ready) v.say(.info, "{s}", .{why});
    };
    try announce(v, f, cm, rect);
}

/// What shows before the transcript: Start, Trust Folder, starting,
/// sign-in.
fn place(v: *View, f: *zui.Ui.Frame, cm: *Composer, b: config.ComposerOf, r: Rect) !void {
    const s = &cm.session;
    const c = f.theme.colors;
    const ch = w.controlHeight(f);
    const pad = @round(8 * f.scale);
    const title = titleOf(b);
    var y = r.y;
    const line = struct {
        /// One line, or as many as the text needs at the side bar's width:
        /// a why or an install command is read whole, never cut short.
        fn at(fr: *zui.Ui.Frame, rr: Rect, yy: *f32, text: []const u8, color: zui.Color) !void {
            const one = w.controlHeight(fr);
            const m = try w.labelContent(fr, text, .{ .wrap = true });
            const tall = m.height(m.ctx, rr.w);
            const h = if (tall > one) tall else one;
            try w.label(fr, .{ .x = rr.x, .y = yy.*, .w = rr.w, .h = h }, text, .{ .color = color, .wrap = tall > one });
            yy.* += h;
        }
    }.at;
    switch (s.state) {
        .starting, .opening => try line(f, r, &y, try std.fmt.allocPrint(f.arena, "Starting {s}…", .{title}), c.text_muted),
        .signing_in => {
            try line(f, r, &y, try std.fmt.allocPrint(f.arena, "Sign in to {s}:", .{title}), c.text);
            y += pad / 2;
            for (s.auth, 0..) |m, k| {
                if (try w.button(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ch }, m.name, .{ .key = k })) {
                    s.authenticate(m.id) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => v.say(.warning, "{s}: the sign-in couldn't be asked for", .{title}),
                    };
                }
                y += ch + pad / 2;
                if (m.description.len > 0) try line(f, r, &y, m.description, c.text_muted);
            }
        },
        else => {
            const why = s.why();
            if (why.len > 0) try line(f, r, &y, try std.fmt.allocPrint(f.arena, "{s} stopped: {s}", .{ title, why }), c.text_muted);
            if (!v.hasProject()) {
                try line(f, r, &y, "Open a folder first: an agent works in one.", c.text_muted);
            } else if (!trusted(v)) {
                try line(f, r, &y, try std.fmt.allocPrint(f.arena, "{s} runs programs in this folder: trust it first.", .{title}), c.text_muted);
                y += pad / 2;
                if (try w.button(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ch }, "Trust Folder", .{ .kind = .primary }))
                    v.menu_action = keymap.Keymap.actionOf(f.arena, .{ .string = "trust_folder" }) catch null;
            } else {
                y += pad / 2;
                const t = if (why.len > 0) try std.fmt.allocPrint(f.arena, "Start {s} Again", .{title}) else try std.fmt.allocPrint(f.arena, "Start {s}", .{title});
                if (try w.button(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ch }, t, .{ .kind = .primary })) try startSaid(v, f.arena);
                y += ch + pad / 2;
                if (b.composer.install_hint.len > 0) try line(f, r, &y, try std.fmt.allocPrint(f.arena, "Needs {s}: {s}", .{ std.fs.path.basename(b.composer.command[0]), b.composer.install_hint }), c.text_muted);
                try recent(v, f, cm, r, &y);
            }
        },
    }
}

/// Sessions listed in the idle view, at most (`composer_sessions` has all).
pub const max_listed = 8;

/// The folder's sessions, newest first (#517): a reopenable one a button,
/// the others said so.
fn recent(v: *View, f: *zui.Ui.Frame, cm: *Composer, r: Rect, y: *f32) !void {
    const k = keptOf(v, cm) orelse return;
    if (k.entries.items.len == 0) return;
    const c = f.theme.colors;
    const ch = w.controlHeight(f);
    const pad = @round(8 * f.scale);
    y.* += pad;
    try w.label(f, .{ .x = r.x, .y = y.*, .w = r.w, .h = ch }, "Recent sessions", .{ .role = .heading, .weight = .semibold });
    y.* += ch;
    const now = if (v.recent_store) |st| std.Io.Clock.real.now(st.io).toSeconds() else 0;
    for (k.entries.items[0..@min(k.entries.items.len, max_listed)], 0..) |e, i| {
        var ab: [32]u8 = undefined;
        const name = if (e.title.len > 0) e.title else "Untitled session";
        const when = fetching.ago(&ab, now - e.time);
        if (e.reopenable) {
            const t = try std.fmt.allocPrint(f.arena, "{s} · {s}", .{ name, when });
            if (try w.button(f, @src(), .{ .x = r.x, .y = y.*, .w = r.w, .h = ch }, t, .{ .variant = .flat, .key = i })) {
                if (try reopen(v, f.arena, e.id)) |why| v.say(.warning, "{s}", .{why});
                return;
            }
        } else {
            const t = try std.fmt.allocPrint(f.arena, "{s} · {s} (its agent can't reopen it)", .{ name, when });
            try w.label(f, .{ .x = r.x, .y = y.*, .w = r.w, .h = ch }, t, .{ .color = c.text_muted });
        }
        y.* += ch;
    }
    if (k.entries.items.len > max_listed) try w.label(f, .{ .x = r.x, .y = y.*, .w = r.w, .h = ch }, try std.fmt.allocPrint(f.arena, "and {d} more", .{k.entries.items.len - max_listed}), .{ .color = c.text_muted });
}

/// The transcript in `area`, scrolled, at its end while it was there.
fn transcript(v: *View, f: *zui.Ui.Frame, cm: *Composer, area: Rect) !void {
    const s = &cm.session;
    const sc_ = f.scale;
    const size = f.theme.text_sizes.body * sc_;
    const l: Look = .{
        .pad = @round(8 * sc_),
        .gap = @round(8 * sc_),
        .line = w.controlHeight(f),
        .size = size,
        .diff = diff_colors.resolve(v.diff_colors, f.theme),
        .md = .{ .code_faces = v.faces, .key = 1 },
    };
    const sbar = @round(8 * sc_);
    const width = @max(40, area.w - 2 * l.pad - sbar);
    const all = try items(f.arena, s);
    const gen = s.thread.generation +% (@as(u64, s.permissions.items.len) << 48) +% (@as(u64, cm.open_thoughts.count()) << 40) +% (cm.writes_gen << 20);
    if (gen != cm.laid_gen or width != cm.laid_w or cm.tops.items.len != all.len) {
        const gpa = v.editor.gpa;
        try cm.tops.resize(gpa, all.len);
        // Entries measured again only when they changed (a chunk, a
        // tool's update, a thought opened) or the width did: a stream
        // into a long transcript measures one entry a frame.
        const n = s.thread.entries.items.len;
        try cm.keys.resize(gpa, n);
        try cm.heights.resize(gpa, n);
        if (cm.keyed > n) cm.keyed = n;
        // Entries dropped from the front: every index moved.
        if (width != cm.laid_w or s.thread.dropped != cm.dropped) cm.keyed = 0;
        cm.dropped = s.thread.dropped;
        var y: f32 = 0;
        for (all, 0..) |it, k| {
            cm.tops.items[k] = y;
            const h = switch (it) {
                .entry => |i| blk: {
                    const key = keyOf_(s, cm, i);
                    if (i < cm.keyed and std.meta.eql(cm.keys.items[i], key)) break :blk cm.heights.items[i];
                    const hh = try drawItem(v, f, cm, it, 0, 0, width, l, false);
                    cm.keys.items[i] = key;
                    cm.heights.items[i] = hh;
                    break :blk hh;
                },
                else => try drawItem(v, f, cm, it, 0, 0, width, l, false),
            };
            y += h + l.gap;
        }
        cm.keyed = n;
        cm.height = y;
        cm.laid_gen = gen;
        cm.laid_w = width;
    }
    const sid = f.id(@src(), 0);
    const sc = try f.state(zui.Scroll, sid);
    const bounds: zui.Scroll.Bounds = .{ .hit = area, .view = area, .content_w = area.w, .content_h = cm.height + l.pad, .step = 3 * l.line, .bar = sbar };
    const end_y = @max(0, cm.height + l.pad - area.h);
    if (cm.at_end) sc.y = end_y;
    try sc.update(f, sid, bounds);
    cm.at_end = sc.y >= end_y - 1;
    try f.beginNode(.{ .role = .list, .label = try std.fmt.allocPrint(f.arena, "Transcript: {d}", .{all.len}), .bounds = area });
    defer f.endNode();
    try sc.begin(f, area);
    const y0 = area.y + l.pad / 2 - @as(f32, @floatCast(sc.y));
    var k = firstAt(cm.tops.items, @floatCast(sc.y));
    while (k < all.len) : (k += 1) {
        const top = y0 + cm.tops.items[k];
        if (top > area.y + area.h) break;
        const h = (if (k + 1 < all.len) cm.tops.items[k + 1] else cm.height) - cm.tops.items[k] - l.gap;
        const it = all[k];
        const r: Rect = .{ .x = area.x + l.pad, .y = top, .w = width, .h = h };
        const role: zui.semantics.Role = if (it == .permission) .alert else .list_item;
        try f.beginNode(.{ .role = role, .label = try itemLabel(f.arena, s, it), .bounds = r });
        defer f.endNode();
        try f.pushId(.of(sid, @src(), k));
        defer f.popId();
        _ = try drawItem(v, f, cm, it, r.x, r.y, r.w, l, true);
        // An answer drops the question: laid out anew next frame.
        if (cm.laid_gen == std.math.maxInt(u64)) {
            f.redrawIn(0);
            break;
        }
    }
    try sc.end(f);
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
}

/// What an entry's height depends on: its text's length, its tool (a
/// new one each update), whether it's cut and whether it's open.
const Key = struct { len: usize, tool: u64, full: bool, open: bool, diffs: u64, writes: u64 };

fn keyOf_(s: *const Session, cm: *const Composer, i: usize) Key {
    const e = s.thread.entries.items[i];
    return .{ .len = e.text.items.len, .tool = if (e.tool) |t| t.rev else 0, .full = e.full, .open = cm.open_thoughts.contains(i), .diffs = cm.open_diffs.get(i) orelse 0, .writes = cm.writes_gen };
}

/// The first item ending below `y`.
fn firstAt(tops: []const f32, y: f32) usize {
    var lo: usize = 0;
    var hi: usize = tops.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tops[mid] <= y) lo = mid + 1 else hi = mid;
    }
    return lo -| 1;
}

/// The agent's newest words as a status node, changed at most every
/// `announce_ms`: a screen reader hears what it says as it works.
fn announce(v: *View, f: *zui.Ui.Frame, cm: *Composer, rect: Rect) !void {
    _ = v;
    const s = &cm.session;
    var latest: []const u8 = "";
    var i = s.thread.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = s.thread.entries.items[i];
        if (e.kind == .agent) {
            latest = e.text.items;
            break;
        }
    }
    if (!std.mem.eql(u8, latest, cm.said.items) and f.time_ms - cm.said_ms >= announce_ms) {
        cm.said.clearRetainingCapacity();
        try cm.said.appendSlice(s.gpa, latest);
        cm.said_ms = f.time_ms;
    }
    // Its last sentence or two: what's new.
    const t = cm.said.items;
    var from: usize = if (t.len > 240) t.len - 240 else 0;
    while (from < t.len and t[from] & 0xc0 == 0x80) from += 1;
    const tail = t[from..];
    try f.describe(.{ .role = .status, .label = tail, .bounds = .{ .x = rect.x, .y = rect.y, .w = 0, .h = 0 } });
}

fn take(f: *zui.Ui.Frame, ei: usize) void {
    const targets: []zui.Id = @constCast(f.targets);
    targets[ei] = .none;
}

/// The session as agents read it (`composer_session`).
pub fn json(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const E = struct { kind: []const u8, text: []const u8 = "", title: []const u8 = "", status: []const u8 = "" };
    const P = struct { index: usize, title: []const u8, options: []const Session.Option };
    const M = struct { id: []const u8, name: []const u8 };
    const Wr = struct { path: []const u8, undone: bool };
    const Out = struct {
        available: bool,
        backends: []const []const u8,
        backend: ?[]const u8,
        state: []const u8,
        why: []const u8,
        mode: []const u8,
        modes: []const M,
        entries: []const E,
        permissions: []const P,
        writes: []const Wr,
    };
    const list = backends(v);
    const names = try arena.alloc([]const u8, list.len);
    for (list, names) |b, *n| n.* = b.composer.name;
    const cm = v.composer;
    var out: Out = .{ .available = list.len > 0, .backends = names, .backend = if (cm) |x| if (chosen(v, x)) |b| b.composer.name else null else if (list.len > 0) list[0].composer.name else null, .state = "idle", .why = "", .mode = "", .modes = &.{}, .entries = &.{}, .permissions = &.{}, .writes = &.{} };
    if (cm) |x| {
        const s = &x.session;
        out.state = @tagName(s.state);
        out.why = s.why();
        out.mode = s.currentMode();
        const ms = try arena.alloc(M, s.modes.len);
        for (s.modes, ms) |m, *o| o.* = .{ .id = m.id, .name = m.name };
        out.modes = ms;
        const es = try arena.alloc(E, s.thread.entries.items.len);
        for (s.thread.entries.items, es) |e, *o| o.* = if (e.tool) |t| .{ .kind = "tool", .title = t.title, .status = @tagName(t.status) } else .{ .kind = @tagName(e.kind), .text = e.text.items };
        out.entries = es;
        const ps = try arena.alloc(P, s.permissions.items.len);
        for (s.permissions.items, ps, 0..) |p, *o, k| o.* = .{ .index = k, .title = p.title, .options = p.options };
        out.permissions = ps;
        const ws = try arena.alloc(Wr, x.writes.items.len);
        for (x.writes.items, ws) |wr, *o| o.* = .{ .path = wr.path, .undone = wr.undone };
        out.writes = ws;
    }
    return std.json.Stringify.valueAlloc(arena, out, .{});
}
