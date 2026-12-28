// SPDX-License-Identifier: MIT

//! The settings window's Keyboard Shortcuts page (#583): every action a
//! key can name, with its keys, where they come from and what's wrong
//! with them (`Keymap.listing`), searchable by text, by keys typed out
//! or recorded, `@conflicts` and `@source:`; a binding recorded (up to
//! four strokes, Enter keeps, Escape cancels), removed or reset, each a
//! change to the user's keymap.json (`keymap_file.zig`) the app reloads
//! at once. The keymap's format: `keymap.zig`; VS Code's Keyboard
//! Shortcuts editor is the model
//! (https://code.visualstudio.com/docs/getstarted/keybindings).
//! ponytail: Enter, Escape and Tab can't be recorded (they keep, cancel
//! and move the focus): bound through keymap.json alone, said in
//! docs/keys.md; zui's shortcut field (forinda/z-ui#1044) when released.

const std = @import("std");
const zui = @import("zui");
const keymap = @import("keymap.zig");
const Keymap = keymap.Keymap;
const keymap_file = @import("keymap_file.zig");
const commands = @import("commands.zig");
const Editor = @import("Editor.zig");
const theme = @import("theme.zig");

/// The most strokes a recorded binding has.
pub const max_strokes = 4;

/// The actions keymap.json binds that aren't registry commands, titled.
const builtin_titles = [_]struct { []const u8, []const u8 }{
    .{ "copy", "Copy" },
    .{ "cut", "Cut" },
    .{ "paste", "Paste" },
    .{ "open_find", "Find" },
    .{ "open_replace", "Replace" },
    .{ "open_palette", "Show All Commands" },
    .{ "open_project_search", "Search in Folder" },
};

/// One row: a binding, or an action with none.
pub const Entry = struct {
    title: []const u8,
    /// As keymap.json names it ("save", "upper_case").
    action: []const u8,
    /// As the menus write them ("Ctrl+K Ctrl+S"); empty: none.
    keys: []const u8 = "",
    source: ?Keymap.Source = null,
    /// Bound with arguments: removed or reset here, changed in keymap.json.
    args: bool = false,
    in_preset: bool = false,
    /// Taken away by `source`'s keymap.json: listed to be reset.
    removed: bool = false,
    conflicts: []const Keymap.Conflict = &.{},
    /// keymap.json's value binding it; null: it needs arguments.
    value: ?[]const u8 = null,
};

/// An action's title: the palette's, else a built-in's, else its name.
pub fn titleOf(action: []const u8) []const u8 {
    for (builtin_titles) |b| if (std.mem.eql(u8, b[0], action)) return b[1];
    if (commands.find(action)) |s| if (s.title) |t| return t;
    return action;
}

/// keymap.json's value naming `action` with no arguments (`"save"`, an
/// editor command's `{"upper_case": {}}`); null when it needs some.
pub fn valueOf(a: std.mem.Allocator, action: []const u8) error{OutOfMemory}!?[]const u8 {
    const Tag = std.meta.Tag(keymap.Action);
    if (std.meta.stringToEnum(Tag, action)) |tag| {
        inline for (@typeInfo(keymap.Action).@"union".field_names, @typeInfo(keymap.Action).@"union".field_types) |n, T|
            if (T == void and std.mem.eql(u8, n, @tagName(tag))) return try std.fmt.allocPrint(a, "\"{s}\"", .{action});
        return null;
    }
    for (std.meta.fieldNames(Editor.Command)) |n| if (std.mem.eql(u8, n, action)) {
        const s = commands.find(action) orelse return null;
        if (std.mem.indexOf(u8, s.args, "\"required\"") != null) return null;
        return try std.fmt.allocPrint(a, "{{\"{s}\": {{}}}}", .{action});
    };
    return null;
}

/// Every binding of `km` (preset `p` beneath it), then each action a key
/// can name that has none, by title. In `a`.
pub fn entries(a: std.mem.Allocator, km: *const Keymap, p: keymap.Preset) error{OutOfMemory}![]Entry {
    const rows = try km.listing(a, p);
    var out: std.ArrayList(Entry) = .empty;
    for (rows) |r| try out.append(a, .{
        .title = titleOf(r.action),
        .action = r.action,
        .keys = r.keys,
        .source = r.source,
        .args = r.args,
        .in_preset = r.in_preset,
        .removed = r.removed,
        .conflicts = r.conflicts,
        .value = if (r.args) null else try valueOf(a, r.action),
    });
    // Every action keymap.json can name (#593 review: those needing
    // arguments too, listed to browse, their keys set in the file).
    const action_names = comptime blk: {
        var list: []const []const u8 = &.{};
        for (std.meta.fieldNames(keymap.Action)) |n| {
            if (std.mem.eql(u8, n, "command")) continue;
            list = list ++ .{if (std.mem.eql(u8, n, "option")) "set_option" else n};
        }
        break :blk list ++ std.meta.fieldNames(Editor.Command);
    };
    outer: for (action_names) |n| {
        for (rows) |r| if (std.mem.eql(u8, r.action, n)) continue :outer;
        for (out.items[rows.len..]) |e| if (std.mem.eql(u8, e.action, n)) continue :outer;
        const v = try valueOf(a, n);
        try out.append(a, .{ .title = titleOf(n), .action = n, .value = v, .args = v == null });
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return switch (std.ascii.orderIgnoreCase(x.title, y.title)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, x.keys, y.keys),
            };
        }
    }.lt);
    return out.items;
}

/// `@source:`'s word for a source.
fn sourceWord(s: ?Keymap.Source) []const u8 {
    return switch (s orelse return "builtin") {
        .shipped => "shipped",
        .machine => "machine",
        .user => "user",
        .project => "folder",
    };
}

/// Where a binding comes from, as a row reads it.
pub fn sourceText(e: Entry) []const u8 {
    if (e.keys.len == 0) return "no keys";
    if (e.removed) return switch (e.source orelse .user) {
        .shipped => "removed by swala's keymap.json",
        .machine => "removed for this machine",
        .user => "removed in your keymap.json",
        .project => "removed by this folder's keymap.json",
    };
    return switch (e.source orelse return "built in") {
        .shipped => "shipped with swala",
        .machine => "set for this machine",
        .user => "from your keymap.json",
        .project => "from this folder's keymap.json",
    };
}

/// Whether `e` shows for the search `q`: each word in its title, action
/// or keys (any case: "ctrl+s"), `@conflicts`, `@source:<user|machine|
/// shipped|builtin>`; keys in quotes (`"Ctrl+S"`, what Record Keys
/// writes) its keys exactly, or a chord they start.
pub fn matches(e: Entry, q: []const u8) bool {
    if (q.len >= 2 and q[0] == '"' and q[q.len - 1] == '"') {
        const want = q[1 .. q.len - 1];
        if (e.keys.len < want.len or !std.ascii.eqlIgnoreCase(e.keys[0..want.len], want)) return false;
        return e.keys.len == want.len or e.keys[want.len] == ' ';
    }
    var it = std.mem.tokenizeScalar(u8, q, ' ');
    while (it.next()) |t| {
        if (std.mem.eql(u8, t, "@conflicts")) {
            if (e.conflicts.len == 0) return false;
            continue;
        }
        if (std.mem.cutPrefix(u8, t, "@source:")) |s| {
            if (e.keys.len == 0 or !std.mem.eql(u8, s, sourceWord(e.source))) return false;
            continue;
        }
        // Keys as typed ("ctrl+s"), or recorded into the search.
        if (std.ascii.findIgnoreCase(e.title, t) != null or std.ascii.findIgnoreCase(e.action, t) != null or std.ascii.findIgnoreCase(e.keys, t) != null) continue;
        return false;
    }
    return true;
}

/// A change of the user's keymap.json.
pub const Write = keymap_file.Edit;

/// What a frame asks of the settings window: written together.
pub const Asked = struct {
    writes: [2]Write = undefined,
    n: usize = 0,

    fn add(x: *Asked, w: Write) void {
        x.writes[x.n] = w;
        x.n += 1;
    }
};

/// keymap.json's spelling of keys the menus wrote: lower case.
fn fileKeys(a: std.mem.Allocator, keys: []const u8) error{OutOfMemory}![]const u8 {
    return std.ascii.allocLowerString(a, keys);
}

/// Keys taken from `e` (Remove, and Change's old keys): the user's own
/// binding taken out of keymap.json, unless something below binds those
/// keys too (the preset, a machine's file); else `null`.
pub fn removal(a: std.mem.Allocator, e: Entry) error{OutOfMemory}!Write {
    return .{ .keys = try fileKeys(a, e.keys), .change = if (e.source == .user and !e.in_preset) .reset else .unbind };
}

/// `e` given `keys` (menu spelling): bound, its old keys (other than
/// those) taken away; reset when they were the user's.
pub fn changed(a: std.mem.Allocator, e: Entry, keys: []const u8, out: *Asked) error{OutOfMemory}!void {
    out.add(.{ .keys = try fileKeys(a, keys), .change = .{ .bind = e.value.? } });
    if (e.keys.len == 0 or e.removed or sameKeys(e.keys, keys)) return;
    out.add(try removal(a, e));
}

fn sameKeys(x: []const u8, y: []const u8) bool {
    const a = keymap.parseKeys(x) catch return false;
    const b = keymap.parseKeys(y) catch return false;
    return keymap.sameStrokes(a.slice(), b.slice());
}

/// The page's state, kept by the settings window.
pub const State = struct {
    search: std.ArrayList(u8) = .empty,
    sel: usize = 0,
    rec: ?Rec = null,
    /// Recordings started, for `Rec.key`.
    recs: u64 = 0,
    /// What the last change did, or why it wasn't made.
    said_buf: [200]u8 = undefined,
    said: []const u8 = "",
    /// It says something failed: drawn as text, not muted.
    said_failed: bool = false,
    /// The search `said` was said under: a new search drops it.
    said_search: u64 = 0,
    /// `entries` kept for the keymap of `cache_gen` (built once a change).
    cache: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    cache_gen: ?u64 = null,
    cache_list: []const Entry = &.{},
    /// The entry to select once listed again (action, keys), after a
    /// recording or a change; and the list given the focus back then.
    want_buf: [256]u8 = undefined,
    want: ?struct { usize, usize } = null,
    refocus: bool = false,
    /// The search field takes the focus next frame (the page opened by
    /// its key).
    focus_search: bool = false,

    /// A recording under way: for an entry (by action and its old keys),
    /// or into the search.
    pub const Rec = struct {
        search: bool = false,
        action_buf: [96]u8 = undefined,
        action_len: usize = 0,
        old_buf: [160]u8 = undefined,
        old_len: usize = 0,
        strokes: [max_strokes]keymap.Stroke = undefined,
        n: usize = 0,
        /// Not yet started: zui's field starts recording next frame.
        fresh: bool = true,
        /// The field's own key, new each recording: one left recording
        /// (the page closed, Record Keys pressed meanwhile) isn't reused.
        key: u64 = 0,

        fn action(r: *const Rec) []const u8 {
            return r.action_buf[0..r.action_len];
        }
        fn old(r: *const Rec) []const u8 {
            return r.old_buf[0..r.old_len];
        }
    };

    pub fn deinit(st: *State, gpa: std.mem.Allocator) void {
        st.search.deinit(gpa);
        st.cache.deinit();
        st.* = undefined;
    }

    /// A recording ended unseen (its page left): nothing changed, the
    /// focus left where it went.
    pub fn cancel(st: *State) void {
        const r = st.rec orelse return;
        st.ended(r.action(), r.old());
        st.refocus = false;
        st.say("Not changed: the page was left.", .{});
    }

    /// Keys are being recorded: the window's keymap gives them up.
    pub fn recording(st: *const State) bool {
        return st.rec != null;
    }

    pub fn say(st: *State, comptime fmt: []const u8, args: anytype) void {
        st.said = std.fmt.bufPrint(&st.said_buf, fmt, args) catch st.said_buf[0..st.said_buf.len];
        st.said_failed = false;
        st.said_search = std.hash.Wyhash.hash(0, st.search.items);
    }

    /// `say` for a failure.
    pub fn sayFailed(st: *State, comptime fmt: []const u8, args: anytype) void {
        st.say(fmt, args);
        st.said_failed = true;
    }

    /// A recording ended: the list gets the focus back, `e`'s row (as
    /// action and keys) selected.
    fn ended(st: *State, action: []const u8, keys: []const u8) void {
        st.rec = null;
        st.refocus = true;
        if (action.len + keys.len > st.want_buf.len) return;
        @memcpy(st.want_buf[0..action.len], action);
        @memcpy(st.want_buf[action.len..][0..keys.len], keys);
        st.want = .{ action.len, keys.len };
    }

    fn startFor(st: *State, e: Entry) void {
        var r: Rec = .{};
        r.action_len = @min(e.action.len, r.action_buf.len);
        @memcpy(r.action_buf[0..r.action_len], e.action[0..r.action_len]);
        r.old_len = @min(e.keys.len, r.old_buf.len);
        @memcpy(r.old_buf[0..r.old_len], e.keys[0..r.old_len]);
        st.begin(r);
    }

    fn begin(st: *State, r: Rec) void {
        st.recs +%= 1;
        st.rec = r;
        st.rec.?.key = st.recs;
        st.said = "";
    }
};

/// The strokes as the menus write them.
fn written(a: std.mem.Allocator, strokes: []const keymap.Stroke) error{OutOfMemory}![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (strokes, 0..) |s, i| keymap.writeStroke(&w.writer, s, i > 0) catch return error.OutOfMemory;
    return w.written();
}

/// What a page needs from the window.
pub const Context = struct {
    gpa: std.mem.Allocator,
    keymap: *const Keymap,
    /// Why nothing can be changed here (no user folder, the user's
    /// keymap.json unreadable, the Folder tab); null: it can.
    locked: ?[]const u8 = null,
};

/// The listing of `km`, kept until it changes.
fn listOf(st: *State, km: *const Keymap) ![]const Entry {
    if (st.cache_gen != km.generation) {
        _ = st.cache.reset(.retain_capacity);
        st.cache_list = try entries(st.cache.allocator(), km, km.preset_of);
        st.cache_gen = km.generation;
    }
    return st.cache_list;
}

/// Text at least 4.5:1 (7:1 under high contrast) on both the background
/// and a selected row.
fn readable(t: *const zui.Theme, c: zui.Color) zui.Color {
    const min: f32 = if (t.level == .aaa) 7 else 4.5;
    return theme.raised(theme.raised(c, t.colors.selection, min), t.colors.background, min);
}

/// Why `e` can't be given keys here; null: it can.
fn noRecord(e: Entry, ctx: Context) ?[]const u8 {
    if (ctx.locked) |why| return why;
    if (e.value == null) return "Bound with arguments: change it in keymap.json";
    return null;
}

fn noRemove(e: Entry, ctx: Context) ?[]const u8 {
    if (ctx.locked) |why| return why;
    if (e.keys.len == 0) return "It has no keys";
    if (e.removed) return "Already removed: Reset brings it back";
    if (e.source == .project) return "Set by this folder's keymap.json";
    return null;
}

fn noReset(e: Entry, ctx: Context) ?[]const u8 {
    if (ctx.locked) |why| return why;
    if (e.keys.len == 0 or e.source != .user) return "Not from your keymap.json";
    return null;
}

/// The page in `rect`; what it asks the window to write.
pub fn build(st: *State, f: *zui.Ui.Frame, ctx: Context, rect: zui.DrawList.Rect) !Asked {
    const ws = zui.widgets;
    const a = f.arena;
    const s = f.scale;
    const gap = @round(f.theme.spacing.lg * s);
    const lh = ws.controlHeight(f);
    var asked: Asked = .{};
    const all = try listOf(st, ctx.keymap);
    var y = rect.y;
    // The search, and recording into it.
    {
        const bw = @ceil(zui.text.width(f.faces, "Record Keys", f.theme.text_sizes.body * s)) + 2 * gap;
        const sw = @max(0, rect.w - bw - gap);
        const sr = try ws.searchField(f, @src(), .{ .x = rect.x, .y = y, .w = sw, .h = lh }, ctx.gpa, &st.search, .{ .label = "Search keyboard shortcuts", .placeholder = "Search by name, keys, @conflicts" });
        if (st.focus_search) {
            f.focus(sr.id);
            st.focus_search = false;
        }
        const searching = if (st.rec) |r| r.search else false;
        var on = searching;
        if (try ws.toggleButton(f, @src(), .{ .x = rect.x + rect.w - bw, .y = y, .w = bw, .h = lh }, "Record Keys", &on, .{})) {
            if (on) st.begin(.{ .search = true }) else st.rec = null;
        }
        y += lh + gap;
    }
    const q = std.mem.trim(u8, st.search.items, " ");
    // What was said goes with a new search.
    if (st.said.len > 0 and st.rec == null and std.hash.Wyhash.hash(0, st.search.items) != st.said_search) st.said = "";
    var shown: std.ArrayList(Entry) = .empty;
    for (all) |e| if (matches(e, q)) try shown.append(a, e);
    if (st.want) |w| {
        const action = st.want_buf[0..w[0]];
        const keys = st.want_buf[w[0]..][0..w[1]];
        for (shown.items, 0..) |e, i| if (std.mem.eql(u8, e.action, action) and (std.mem.eql(u8, e.keys, keys) or (st.rec == null and e.keys.len > 0))) {
            st.sel = i;
            if (std.mem.eql(u8, e.keys, keys)) break;
        };
        st.want = null;
    }
    if (st.sel >= shown.items.len) st.sel = if (shown.items.len > 0) shown.items.len - 1 else 0;
    const sel: ?Entry = if (shown.items.len > 0) shown.items[st.sel] else null;
    // The recorder, or the selected row's actions.
    if (st.rec) |*r| rec: {
        const what = if (r.search) "the search" else titleOf(r.action());
        // zui's field records (z-ui#1049: started from here, the strokes
        // so far read back for the warnings).
        const box: zui.DrawList.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = lh };
        var value: ws.ShortcutChord = .{};
        var pending: ws.ShortcutChord = .{};
        const got = try ws.shortcutField(f, @src(), box, &value, .{ .label = try std.fmt.allocPrint(a, "Keys for {s}", .{what}), .key = r.key, .max_strokes = max_strokes, .start = r.fresh, .pending = &pending });
        r.fresh = false;
        y += lh + gap;
        switch (got) {
            .kept => {
                r.n = strokesOf(&value, &r.strokes);
                try keep(st, a, all, ctx, &asked);
                break :rec;
            },
            .cancelled => {
                st.ended(r.action(), r.old());
                if (f.escape_taken) st.say("Not changed.", .{}) else st.say("Not changed: the focus left.", .{});
                break :rec;
            },
            .none, .started => r.n = strokesOf(&pending, &r.strokes),
        }
        const keys = try written(a, r.strokes[0..r.n]);
        // What's wrong with the keys so far, said while recording.
        var warn: std.ArrayList(u8) = .empty;
        if (!r.search and r.n > 0) {
            const strokes = r.strokes[0..r.n];
            if (ctx.keymap.boundTo(strokes)) |other| {
                if (!std.mem.eql(u8, other, r.action())) try warn.print(a, "{s} is {s}'s now: Enter gives it to {s}. ", .{ keys, titleOf(other), what });
            } else if (try ctx.keymap.waitsWith(a, strokes)) |w| {
                try warn.print(a, "{s} ({s}) and {s} share a start: the shorter waits for the longer and never runs alone. ", .{ w[1], titleOf(w[0]), keys });
            }
            if (Keymap.desktopTakes(strokes)) |why| try warn.print(a, "The desktop may take it first: {s}. ", .{why});
            if (r.n == max_strokes) try warn.print(a, "No more strokes fit. ", .{});
        }
        // The warning its own status, wrapped: read as it changes.
        if (warn.items.len > 0) {
            const text = std.mem.trimEnd(u8, warn.items, " ");
            const wr: zui.DrawList.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = 2 * lh };
            try f.describe(.{ .role = .status, .label = text, .bounds = wr });
            try ws.labelDraw(f, wr, text, .{ .wrap = true, .color = readable(f.theme, f.theme.colors.warningColor()) });
            y += 2 * lh;
        }
    } else {
        var x = rect.x;
        const add_label = if (sel != null and sel.?.keys.len > 0 and !sel.?.removed) "Change Keys…" else "Add Keys…";
        inline for (.{ .{ add_label, noRecord, 0 }, .{ "Remove", noRemove, 1 }, .{ "Reset", noReset, 2 } }) |b| {
            const why: ?[]const u8 = if (sel) |e| b[1](e, ctx) else "Nothing selected";
            const w = @ceil(zui.text.width(f.faces, b[0], f.theme.text_sizes.body * s)) + 2 * gap;
            const pressed = try ws.button(f, @src(), .{ .x = x, .y = y, .w = w, .h = lh }, b[0], .{ .key = b[2], .disabled = why != null });
            // Which binding it acts on, or why it can't.
            const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
            if (node.role == .button) node.description = if (why) |reason| reason else try std.fmt.allocPrint(a, "For {s}: {s}", .{ sel.?.title, if (sel.?.keys.len > 0) sel.?.keys else "no keys" });
            if (pressed and why == null) try act(st, a, sel.?, b[2], &asked);
            x += w + gap;
        }
        y += lh + gap;
    }
    // What the last change did, why the page can't change anything, how
    // many show.
    {
        const n = shown.items.len;
        const count = if (n == 0) "No shortcuts found" else if (n == 1) "1 shortcut" else try std.fmt.allocPrint(a, "{d} shortcuts", .{n});
        var said: []const u8 = count;
        if (ctx.locked) |why| said = try std.fmt.allocPrint(a, "Read only: {s}. {s}", .{ why, said });
        if (st.said.len > 0) said = try std.fmt.allocPrint(a, "{s} {s}", .{ st.said, said });
        const r: zui.DrawList.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = lh };
        try f.describe(.{ .role = .status, .label = said, .bounds = r });
        try ws.labelDraw(f, r, said, .{ .color = if (st.said_failed) f.theme.colors.text else f.theme.colors.text_muted });
        y += lh;
    }
    // The rows.
    const list_r: zui.DrawList.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = @max(0, rect.y + rect.h - y) };
    var l = try ws.beginList(f, @src(), list_r, shown.items.len, &st.sel, .{ .label = "Keyboard shortcuts" });
    const list_id = l.id;
    const warn_c = readable(f.theme, f.theme.colors.warningColor());
    while (l.next() catch |err| {
        _ = try l.end();
        return err;
    }) |row| {
        const e = shown.items[row.index];
        const node = &f.semantics.nodes.items[row.node];
        node.label = try std.fmt.allocPrint(a, "{s}: {s}, {s}", .{ e.title, if (e.keys.len > 0) e.keys else "no keys", sourceText(e) });
        const conflicts = try conflictsText(a, e.conflicts);
        if (conflicts.len > 0) node.description = conflicts;
        const c = row.inner();
        const tw = @round(c.w * 0.4);
        const kw = @round(c.w * 0.25);
        try ws.labelDraw(f, .{ .x = c.x, .y = c.y, .w = tw - gap, .h = c.h }, e.title, .{});
        try ws.labelDraw(f, .{ .x = c.x + tw, .y = c.y, .w = kw - gap, .h = c.h }, if (e.keys.len > 0) e.keys else "—", .{ .color = if (e.keys.len > 0 and !e.removed) f.theme.colors.text else f.theme.colors.text_muted });
        // Where it comes from, then what's wrong with it.
        const note = if (conflicts.len > 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ sourceText(e), conflicts }) else sourceText(e);
        try ws.labelDraw(f, .{ .x = c.x + tw + kw, .y = c.y, .w = @max(0, c.w - tw - kw), .h = c.h }, note, .{ .color = if (conflicts.len > 0) warn_c else f.theme.colors.text_muted });
    }
    const lr = try l.end();
    if (st.refocus) {
        f.focus(list_id);
        st.refocus = false;
    }
    // Enter or a double click on a row: its keys recorded; Delete
    // removes them.
    if (lr.activated) |i| if (i < shown.items.len) {
        const e = shown.items[i];
        if (noRecord(e, ctx)) |why| st.say("{s}.", .{why}) else try act(st, a, e, 0, &asked);
    };
    // The row as the list left it (a Down in the same frame), and one
    // removal a frame however many Deletes came (#593 review).
    if (st.rec == null and st.sel < shown.items.len) for (f.events, 0..) |e, ei| {
        if (e != .key or !e.key.pressed or e.key.repeat or e.key.sym != .delete or ei >= f.targets.len or f.targets[ei] != list_id) continue;
        const now = shown.items[st.sel];
        if (noRemove(now, ctx)) |why| st.say("{s}.", .{why}) else try act(st, a, now, 1, &asked);
        break;
    };
    return asked;
}

/// Add/Change Keys (0), Remove (1) or Reset (2) on `e`.
fn act(st: *State, a: std.mem.Allocator, e: Entry, which: u8, asked: *Asked) !void {
    switch (which) {
        0 => st.startFor(e),
        1 => {
            const w = try removal(a, e);
            asked.add(w);
            // Only an unbinding leaves a row to Reset (#593 review).
            if (w.change == .reset) st.say("{s}: {s} removed.", .{ e.title, e.keys }) else st.say("{s}: {s} removed; Reset brings it back.", .{ e.title, e.keys });
        },
        else => {
            asked.add(.{ .keys = try fileKeys(a, e.keys), .change = .reset });
            st.say("{s}: {s} reset.", .{ e.title, e.keys });
        },
    }
    st.want = null;
    if (which != 0) {
        // Its row once listed again, if still there.
        if (e.action.len + e.keys.len <= st.want_buf.len) {
            @memcpy(st.want_buf[0..e.action.len], e.action);
            @memcpy(st.want_buf[e.action.len..][0..e.keys.len], e.keys);
            st.want = .{ e.action.len, e.keys.len };
        }
    }
}

/// A binding's conflicts in words, joined; "" for none.
fn conflictsText(a: std.mem.Allocator, cs: []const Keymap.Conflict) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cs, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, "; ");
        try out.appendSlice(a, try conflictText(a, c));
    }
    return out.items;
}

/// A conflict in words.
fn conflictText(a: std.mem.Allocator, c: Keymap.Conflict) error{OutOfMemory}![]const u8 {
    return switch (c) {
        .shadowed => "Waits for a longer chord: never runs alone",
        .replaces => |other| try std.fmt.allocPrint(a, "Replaces {s}", .{titleOf(other)}),
        .desktop => |why| try std.fmt.allocPrint(a, "The desktop may take it first: {s}", .{why}),
    };
}

/// A chord zui's field recorded as the keymap's strokes; how many.
fn strokesOf(c: *const zui.widgets.ShortcutChord, out: *[max_strokes]keymap.Stroke) usize {
    const got = c.strokes();
    for (got, 0..) |k, i| out[i] = .{ .key = k.key, .ctrl = k.mods.ctrl, .shift = k.mods.shift, .alt = k.mods.alt, .super = k.mods.super };
    return got.len;
}

/// Enter in the recorder: the search takes the keys, or the entry is
/// bound to them.
fn keep(st: *State, a: std.mem.Allocator, all: []const Entry, ctx: Context, asked: *Asked) !void {
    const r = st.rec.?;
    st.ended(r.action(), r.old());
    if (r.n == 0) {
        st.say("Not changed: no keys pressed.", .{});
        return;
    }
    const keys = try written(a, r.strokes[0..r.n]);
    if (r.search) {
        st.search.clearRetainingCapacity();
        try st.search.print(ctx.gpa, "\"{s}\"", .{keys});
        return;
    }
    const e = for (all) |e| {
        if (std.mem.eql(u8, e.action, r.action()) and std.mem.eql(u8, e.keys, r.old())) break e;
    } else {
        st.say("Not changed: that binding is gone.", .{});
        return;
    };
    // keymap.json read again while recording may have changed it.
    if (noRecord(e, ctx)) |why| {
        st.say("Not changed: {s}.", .{why});
        return;
    }
    if (e.keys.len > 0 and !e.removed and sameKeys(e.keys, keys)) {
        st.say("{s}: already {s}.", .{ e.title, keys });
        return;
    }
    try changed(a, e, keys, asked);
    st.ended(e.action, keys);
    st.say("{s}: {s}.", .{ e.title, keys });
}

const testing = std.testing;

test "keyboard shortcuts page (#593 review): actions needing arguments are listed too, to be set in keymap.json" {
    var km = try Keymap.preset(testing.allocator, .vscode);
    defer km.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try entries(arena.allocator(), &km, .vscode);
    for ([_][]const u8{ "set_option", "select" }) |want| {
        const e = for (list) |e| {
            if (std.mem.eql(u8, e.action, want)) break e;
        } else return error.TestMissing;
        try testing.expectEqual(null, e.value);
        try testing.expect(noRecord(e, .{ .gpa = testing.allocator, .keymap = &km }) != null);
    }
}

test "keyboard shortcuts page (#583): every action a key can name is listed once per binding, titled; unbound ones too" {
    var km = try Keymap.preset(testing.allocator, .vscode);
    defer km.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try entries(arena.allocator(), &km, .vscode);
    var save = false;
    var upper = false;
    for (list) |e| {
        if (std.mem.eql(u8, e.action, "save") and std.mem.eql(u8, e.keys, "Ctrl+S")) {
            save = true;
            try testing.expectEqualStrings("\"save\"", e.value.?);
            try testing.expectEqualStrings("built in", sourceText(e));
        }
        if (std.mem.eql(u8, e.action, "upper_case")) {
            upper = true;
            try testing.expectEqualStrings("{\"upper_case\": {}}", e.value.?);
        }
    }
    try testing.expect(save and upper);
    // One with no keys in the preset is still there.
    const no_keys = for (list) |e| {
        if (e.keys.len == 0) break e;
    } else return error.TestNoUnbound;
    try testing.expectEqualStrings("no keys", sourceText(no_keys));
}

test "keyboard shortcuts page (#583): search by text, by keys typed, @conflicts and @source:" {
    const e: Entry = .{ .title = "Save", .action = "save", .keys = "Ctrl+S", .source = .user, .conflicts = &.{.shadowed} };
    try testing.expect(matches(e, ""));
    try testing.expect(matches(e, "sav"));
    try testing.expect(matches(e, "ctrl+s"));
    try testing.expect(matches(e, "@conflicts save"));
    try testing.expect(matches(e, "@source:user"));
    try testing.expect(!matches(e, "@source:builtin"));
    try testing.expect(!matches(e, "copy"));
    const plain: Entry = .{ .title = "Copy", .action = "copy", .keys = "Ctrl+C" };
    try testing.expect(!matches(plain, "@conflicts"));
    try testing.expect(matches(plain, "@source:builtin"));
}

test "keyboard shortcuts page (#583): a change binds the new keys and takes the old away; Remove resets or unbinds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Built in: the old keys unbound (the preset's taken away).
    var x: Asked = .{};
    try changed(a, .{ .title = "Save", .action = "save", .keys = "Ctrl+S", .value = "\"save\"", .in_preset = true }, "Ctrl+Alt+S", &x);
    try testing.expectEqual(2, x.n);
    try testing.expectEqualStrings("ctrl+alt+s", x.writes[0].keys);
    try testing.expectEqualStrings("\"save\"", x.writes[0].change.bind);
    try testing.expectEqualStrings("ctrl+s", x.writes[1].keys);
    try testing.expect(x.writes[1].change == .unbind);
    // The user's: reset.
    var y: Asked = .{};
    try changed(a, .{ .title = "Save", .action = "save", .keys = "Ctrl+Q", .source = .user, .value = "\"save\"" }, "Ctrl+W", &y);
    try testing.expect(y.writes[1].change == .reset);
    // None before: one write.
    var z: Asked = .{};
    try changed(a, .{ .title = "Save", .action = "save", .value = "\"save\"" }, "Ctrl+W", &z);
    try testing.expectEqual(1, z.n);
    // Remove: the user's own reset; over the preset's, or built in, unbound.
    try testing.expect((try removal(a, .{ .title = "", .action = "save", .keys = "Ctrl+Q", .source = .user })).change == .reset);
    try testing.expect((try removal(a, .{ .title = "", .action = "save", .keys = "Ctrl+S", .source = .user, .in_preset = true })).change == .unbind);
    try testing.expect((try removal(a, .{ .title = "", .action = "save", .keys = "Ctrl+S", .in_preset = true })).change == .unbind);
}

test "keyboard shortcuts page (#583 review): Change on a binding of yours the preset has too unbinds the old keys, as Remove does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e: Entry = .{ .title = "Save", .action = "save", .keys = "Ctrl+S", .source = .user, .in_preset = true, .value = "\"save\"" };
    var out: Asked = .{};
    try changed(a, e, "Ctrl+Alt+S", &out);
    try testing.expectEqual(2, out.n);
    try testing.expectEqualStrings("ctrl+s", out.writes[1].keys);
    try testing.expect(out.writes[1].change == .unbind);
    // Only yours: taken out of the file.
    out = .{};
    try changed(a, .{ .title = "Save", .action = "save", .keys = "Ctrl+Q", .source = .user, .value = "\"save\"" }, "Ctrl+Alt+S", &out);
    try testing.expect(out.writes[1].change == .reset);
}

test "keyboard shortcuts page (#583 review): a machine's binding under yours is what Remove leaves, so it unbinds" {
    var km = try Keymap.preset(testing.allocator, .vscode);
    defer km.deinit();
    km.from = .machine;
    _ = try km.apply("{ \"ctrl+u\": \"save\" }", "machine");
    km.from = .user;
    _ = try km.apply("{ \"ctrl+u\": \"copy\", \"ctrl+s\": null }", "user");
    km.from = null;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try entries(arena.allocator(), &km, .vscode);
    var copy: ?Entry = null;
    var save: ?Entry = null;
    for (list) |e| {
        if (std.mem.eql(u8, e.keys, "Ctrl+U")) copy = e;
        if (e.removed and std.mem.eql(u8, e.keys, "Ctrl+S")) save = e;
    }
    try testing.expect((try removal(arena.allocator(), copy.?)).change == .unbind);
    // The key you took away listed, to be reset.
    try testing.expectEqualStrings("save", save.?.action);
    try testing.expectEqualStrings("removed in your keymap.json", sourceText(save.?));
    try testing.expectEqual(null, noReset(save.?, .{ .gpa = testing.allocator, .keymap = &km }));
    try testing.expect(noRemove(save.?, .{ .gpa = testing.allocator, .keymap = &km }) != null);
}

test "keyboard shortcuts page (#583 review): recorded keys search by strokes, not as words" {
    const e = struct {
        fn of(keys: []const u8) Entry {
            return .{ .title = "X", .action = "x", .keys = keys };
        }
    }.of;
    try testing.expect(matches(e("Ctrl+S"), "\"Ctrl+S\""));
    try testing.expect(matches(e("Ctrl+S Ctrl+A"), "\"ctrl+s\""));
    try testing.expect(!matches(e("Ctrl+Shift+S"), "\"Ctrl+S\""));
    try testing.expect(!matches(e("Ctrl+Space"), "\"Ctrl+S\""));
    // No keys isn't built in.
    try testing.expect(!matches(e(""), "@source:builtin"));
    try testing.expect(matches(e("Ctrl+S"), "@source:builtin"));
}

test "keyboard shortcuts page (#583 review): a conflict's text is readable on a selected row in every preset theme" {
    const T = theme.Theme;
    for ([_]zui.Theme{ T.vscode_dark.ui, T.vscode_light.ui, T.vscode_dark.ui.highContrast(), T.vscode_light.ui.highContrast() }) |t| {
        const c = readable(&t, t.colors.warningColor());
        const min: f32 = if (t.level == .aaa) 7 else 4.5;
        try testing.expect(zui.Theme.contrast(c, t.colors.background) >= min - 0.05);
        try testing.expect(zui.Theme.contrast(c, t.colors.selection) >= min - 0.05);
    }
}
