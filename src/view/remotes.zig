// SPDX-License-Identifier: MIT

//! The Remotes popup (#454): Source Control's … menu (Remotes…) and the
//! `manage_remotes` command open it under the branch row. A field ("Find
//! a remote, or type a name to add one") filters the remotes, each with
//! its fetch and push URLs; a name no remote has offers "Add remote
//! <name>", and the field then asks its URL. On the row under the
//! pointer or the one selected: Rename (the field takes the new name),
//! Remove (asked in "Remove Remote?"). Remotes as `git remote` manages
//! them (`git/remotes.zig`, https://git-scm.com/docs/git-remote); a URL
//! that would run a program or read as an option is refused and said.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Repo = @import("../git/Repo.zig");
const fetch = @import("../git/fetch.zig");
const remotes = @import("../git/remotes.zig");

/// Rows the list shows before scrolling.
pub const max_rows = 10;

pub const Picker = struct {
    open: bool = false,
    /// The row it opens under.
    anchor: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    query: std.ArrayList(u8) = .empty,
    focus_field: bool = false,
    selected: usize = 0,
    arena: ?std.heap.ArenaAllocator = null,
    list: []const fetch.Remote = &.{},
    /// What the field holds: a query, a new remote's URL, a new name.
    mode: Mode = .find,
    /// `manage_remotes` asked: opened under the branch row once drawn.
    wanted: bool = false,
    /// The repository the list was read from (its git folder): an
    /// action on another is refused.
    git_dir: []u8 = &.{},
    /// "Remove Remote?" waits on this remote's name.
    ask: ?[]u8 = null,
    ask_git_dir: []u8 = &.{},
    ask_open: bool = false,

    pub const Mode = union(enum) {
        find,
        /// The URL of a remote of this name.
        add: []u8,
        /// The new name of this remote.
        rename: []u8,
    };

    pub fn deinit(p: *Picker, gpa: std.mem.Allocator) void {
        p.forget(gpa);
        p.query.deinit(gpa);
        p.dropAsk(gpa);
    }

    fn forget(p: *Picker, gpa: std.mem.Allocator) void {
        if (p.arena) |*a| a.deinit();
        p.arena = null;
        p.list = &.{};
        p.setMode(gpa, .find);
        gpa.free(p.git_dir);
        p.git_dir = &.{};
    }

    fn setMode(p: *Picker, gpa: std.mem.Allocator, m: Mode) void {
        switch (p.mode) {
            .find => {},
            .add, .rename => |n| gpa.free(n),
        }
        p.mode = m;
    }

    /// Closed and its list dropped: another folder opened.
    pub fn close(p: *Picker, gpa: std.mem.Allocator) void {
        p.forget(gpa);
        p.open = false;
        p.wanted = false;
        p.dropAsk(gpa);
    }

    fn dropAsk(p: *Picker, gpa: std.mem.Allocator) void {
        if (p.ask) |n| gpa.free(n);
        gpa.free(p.ask_git_dir);
        p.ask = null;
        p.ask_git_dir = &.{};
        p.ask_open = false;
    }
};

/// Opens the repository the project is in; null (said) when it can't.
fn openRepo(v: *View) ?Repo {
    const bg = v.project.background orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(bg.io, v.project.root, &buf) catch return null];
    return (Repo.discover(v.editor.gpa, bg.io, abs, .{}) catch |e| {
        v.say(.warning, "The repository couldn't be read ({t}).", .{e});
        return null;
    }) orelse {
        v.say(.info, "The folder isn't in a Git repository.", .{});
        return null;
    };
}

/// Opens the popup under `at`, the remotes read now.
pub fn show(v: *View, at: zui.DrawList.Rect) !void {
    const p = &v.remotes;
    const gpa = v.editor.gpa;
    p.forget(gpa);
    var repo = openRepo(v) orelse return;
    defer repo.deinit();
    p.git_dir = try gpa.dupe(u8, repo.git_dir);
    p.arena = .init(gpa);
    p.list = try remotes.list(p.arena.?.allocator(), &repo);
    p.query.clearRetainingCapacity();
    p.anchor = at;
    p.open = true;
    p.focus_field = true;
    p.selected = 0;
}

/// The `manage_remotes` command: Source Control shown, the popup opened
/// under its branch row.
pub fn request(v: *View) !void {
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository to manage its remotes.", .{});
    if (!v.scm.shown) try v.toggleSourceControl();
    v.remotes.wanted = true;
}

const Row = union(enum) {
    remote: usize,
    add,
};

fn rowsOf(p: *const Picker, a: std.mem.Allocator) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    if (p.mode != .find) return out.items;
    const q = std.mem.trim(u8, p.query.items, " ");
    var exact = false;
    for (p.list, 0..) |r, i| if (contains(r.name, q)) {
        try out.append(a, .{ .remote = i });
        if (std.mem.eql(u8, r.name, q)) exact = true;
    };
    // Last: the only row when nothing matches.
    if (q.len > 0 and !exact and remotes.validName(q)) try out.append(a, .add);
    return out.items;
}

fn contains(name: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    if (q.len > name.len) return false;
    for (0..name.len - q.len + 1) |i| if (std.ascii.eqlIgnoreCase(name[i..][0..q.len], q)) return true;
    return false;
}

const Asked = union(enum) {
    add: []const u8,
    rename: []const u8,
    remove: []const u8,
    /// The field's text submitted in a mode that takes it.
    submit,
};

/// The popup while open, "Remove Remote?" while asked, and what they
/// were asked to do done.
pub fn build(v: *View, f: *zui.Ui.Frame) !void {
    const p = &v.remotes;
    const gpa = v.editor.gpa;
    if (p.wanted) {
        if (v.scm.branch_at) |at| {
            p.wanted = false;
            try show(v, at);
        } else if (v.scm.status) |st| if (st.no_repo) {
            p.wanted = false;
            v.say(.info, "The folder isn't in a Git repository.", .{});
        };
    }
    try dialog(v, f);
    if (!p.open) return;
    const w = zui.widgets;
    const s = f.scale;
    const ch = w.controlHeight(f);
    const pad = @round(f.theme.spacing.sm * s);
    const rows = try rowsOf(p, f.arena);
    if (p.selected >= rows.len) p.selected = rows.len -| 1;
    const width = @round(@min(f.width * 0.9, 480 * s));
    const listed: f32 = if (p.mode == .find) @floatFromInt(@max(1, @min(rows.len, max_rows))) else 0;
    const height = 2 * pad + ch + (if (p.mode == .find) pad + listed * ch else 0);
    const label = switch (p.mode) {
        .find => "Find a remote, or type a name to add one",
        .add => |n| try std.fmt.allocPrint(f.arena, "URL for {s}", .{n}),
        .rename => |n| try std.fmt.allocPrint(f.arena, "New name for {s}", .{n}),
    };
    var asked: ?Asked = null;
    if (try w.beginPopup(f, @src(), &p.open, p.anchor, width, height, .{ .role = .dialog, .label = "Remotes" })) |pop| {
        const r = pop.rect;
        const field_id = f.id(field_src, 0);
        if (p.focus_field) {
            f.focus(field_id);
            try w.textInputSelectAll(f, field_id);
            p.focus_field = false;
        }
        if (f.input.?.focused == field_id and rows.len > 0) for (f.events) |e| switch (e) {
            .key => |k| if (k.pressed) switch (k.sym) {
                .down => p.selected = @min(p.selected + 1, rows.len - 1),
                .up => p.selected -|= 1,
                else => {},
            },
            else => {},
        };
        const fr = try w.textInput(f, field_src, .{ .x = r.x, .y = r.y, .w = r.w, .h = ch }, gpa, &p.query, .{ .key = 0, .label = label, .placeholder = label });
        if (fr.changed) p.selected = 0;
        if (fr.submitted) {
            if (p.mode != .find) {
                asked = .submit;
            } else {
                // The rows for the text as it is now (typed this frame too).
                const now = try rowsOf(p, f.arena);
                if (now.len > 0) asked = pick(p, now[@min(p.selected, now.len - 1)]);
            }
        }
        if (p.mode == .find) {
            const list_rect: zui.DrawList.Rect = .{ .x = r.x, .y = r.y + ch + pad, .w = r.w, .h = r.h - ch - pad };
            var l = try w.beginList(f, @src(), list_rect, rows.len, &p.selected, .{ .label = "Remotes" });
            while (l.next() catch |err| {
                _ = try l.end();
                return err;
            }) |row| {
                if (try drawRow(p, f, row, rows[row.index])) |a| asked = a;
            }
            const res = try l.end();
            if (res.pressed orelse res.activated) |i| if (i < rows.len and asked == null) {
                asked = pick(p, rows[i]);
            };
        }
        try pop.end();
    }
    if (!p.open) p.setMode(gpa, .find);
    const a = asked orelse return;
    try act(v, a);
}

fn pick(p: *Picker, row: Row) ?Asked {
    return switch (row) {
        .remote => null,
        .add => .{ .add = std.mem.trim(u8, p.query.items, " ") },
    };
}

/// One row: the name, its URLs; on the row under the pointer or the one
/// selected, Rename and Remove.
fn drawRow(p: *Picker, f: *zui.Ui.Frame, row: zui.widgets.ListRow, what: Row) !?Asked {
    const c = f.theme.colors;
    const w = zui.widgets;
    const s = f.scale;
    const pad = @round(6 * s);
    const size = @round(16 * s);
    const node = &f.semantics.nodes.items[row.node];
    const rect = row.rect;
    const i = switch (what) {
        .add => {
            const t = try std.fmt.allocPrint(f.arena, "Add remote {s}", .{std.mem.trim(u8, p.query.items, " ")});
            node.label = t;
            node.description = "Asks its URL next";
            try w.icon(f, .{ .x = rect.x + pad, .y = rect.y + @round((rect.h - size) / 2), .w = size, .h = size }, zui.icons.lucide.plus, .{ .color = c.accent });
            try w.label(f, .{ .x = rect.x + 2 * pad + size, .y = rect.y, .w = @max(0, rect.w - 3 * pad - size), .h = rect.h }, t, .{});
            return null;
        },
        .remote => |i| i,
    };
    const r = p.list[i];
    // Never a password the URL holds: read aloud, captured on screen.
    const fetch_url = try remotes.redacted(f.arena, r.url);
    const push = try remotes.redacted(f.arena, remotes.pushUrl(r));
    node.label = r.name;
    node.description = try std.fmt.allocPrint(f.arena, "Fetch {s}, push {s}", .{ fetch_url, push });
    var x = rect.x + pad;
    try w.icon(f, .{ .x = x, .y = rect.y + @round((rect.h - size) / 2), .w = size, .h = size }, zui.icons.lucide.cloud, .{ .color = c.text_muted });
    x += size + pad;
    var right = rect.x + rect.w - pad;
    var asked: ?Asked = null;
    const hot = if (f.pointer) |pt| pt.x >= rect.x and pt.x < rect.x + rect.w and pt.y >= rect.y and pt.y < rect.y + rect.h else false;
    if (hot or row.index == p.selected) {
        const Act = struct { icon: zui.icons.Icon, name: []const u8, out: Asked };
        const acts = [_]Act{
            .{ .icon = zui.icons.lucide.pencil, .name = try std.fmt.allocPrint(f.arena, "Rename {s}", .{r.name}), .out = .{ .rename = r.name } },
            .{ .icon = zui.icons.lucide.trash, .name = try std.fmt.allocPrint(f.arena, "Remove {s}", .{r.name}), .out = .{ .remove = r.name } },
        };
        const btn = rect.h;
        var k = acts.len;
        while (k > 0) {
            k -= 1;
            if (right - btn < x + 64 * s) break;
            right -= btn;
            if (try w.iconButton(f, @src(), .{ .x = right, .y = rect.y, .w = btn, .h = btn }, acts[k].icon, acts[k].name, .{ .key = @as(u64, row.index) * 4 + k })) asked = acts[k].out;
        }
    }
    // The name, then the fetch URL (and the push URL when it differs),
    // muted, as far as they fit.
    const nw = @min(@ceil(zui.text.width(f.faces, r.name, f.theme.text_sizes.body * s)) + pad, @max(0, right - x));
    try w.label(f, .{ .x = x, .y = rect.y, .w = nw, .h = rect.h }, r.name, .{});
    x += nw + pad;
    const urls = if (std.mem.eql(u8, push, fetch_url)) fetch_url else try std.fmt.allocPrint(f.arena, "{s} \u{2191} {s}", .{ fetch_url, push });
    if (right - x > 24 * s) try w.label(f, .{ .x = x, .y = rect.y, .w = right - x, .h = rect.h }, urls, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
    return asked;
}

/// Does what was asked; the popup stays open while the field asks a URL
/// or a new name, or an answer was refused.
fn act(v: *View, a: Asked) !void {
    const p = &v.remotes;
    const gpa = v.editor.gpa;
    switch (a) {
        .add => |name| {
            p.setMode(gpa, .{ .add = try gpa.dupe(u8, name) });
            p.query.clearRetainingCapacity();
            p.focus_field = true;
            return;
        },
        .rename => |name| {
            const old = try gpa.dupe(u8, name);
            p.setMode(gpa, .{ .rename = old });
            p.query.clearRetainingCapacity();
            try p.query.appendSlice(gpa, old);
            p.focus_field = true;
            return;
        },
        .remove => |name| {
            p.dropAsk(gpa);
            p.ask = try gpa.dupe(u8, name);
            p.ask_git_dir = try gpa.dupe(u8, p.git_dir);
            p.ask_open = true;
            p.open = false;
            return;
        },
        .submit => {},
    }
    // A fetch or push maps refs through the remotes as they were.
    if (v.fetcher.busy()) return v.say(.info, "A {s} is under way: try again once it's done (its progress is in the status bar).", .{v.fetcher.doing()});
    var repo = openRepo(v) orelse return;
    defer repo.deinit();
    if (!std.mem.eql(u8, repo.git_dir, p.git_dir)) {
        p.open = false;
        return v.say(.info, "Another folder is open now: open the remotes again.", .{});
    }
    const text = std.mem.trim(u8, p.query.items, " ");
    switch (p.mode) {
        .find => return,
        .add => |name| {
            remotes.add(gpa, &repo, name, text) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return v.say(.warning, "{s} couldn't be added: {s}.", .{ name, refusal(e) }),
            };
            v.say(.info, "Added remote {s}.", .{name});
        },
        .rename => |old| {
            remotes.rename(gpa, &repo, old, text) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return v.say(.warning, "{s} couldn't be renamed {s}: {s}.", .{ old, text, refusal(e) }),
            };
            v.say(.info, "Renamed remote {s} to {s}.", .{ old, text });
        },
    }
    p.open = false;
    p.setMode(gpa, .find);
    changed(v);
}

/// After a change: Source Control (its branch row's upstream) read again.
fn changed(v: *View) void {
    v.scm.stale = true;
}

/// Why a change was refused, in words.
pub fn refusal(e: anyerror) []const u8 {
    return switch (e) {
        error.BadUrl => "that URL isn't one swala adds (it reads as an option, or would run a program: a remote helper like ext::, or a scheme git hands to another program)",
        error.BadName => "not a name a remote can have (no slashes, spaces, quotes, or a leading -)",
        error.Exists => "there's a remote of that name, or remote-tracking branches where its would go",
        error.NotFound => "there's no remote of that name",
        error.Unsupported => "the config has a value continued on the next line (a trailing backslash) where swala would edit it; edit it with git instead",
        error.Locked => "another program holds .git/config.lock or a ref's lock; try again once it's done",
        else => @errorName(e),
    };
}

/// "Remove Remote?" while one is asked about.
fn dialog(v: *View, f: *zui.Ui.Frame) !void {
    const p = &v.remotes;
    const gpa = v.editor.gpa;
    const name = p.ask orelse return;
    if (!p.ask_open) return p.dropAsk(gpa);
    const s = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const pad = @round(f.theme.spacing.lg * s);
    const w = @min(f.width, 440 * s);
    const text_h = 3 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const said = try std.fmt.allocPrint(f.arena, "Remove {s}? Its remote-tracking branches go with it, and branches tracking it stop tracking it. The remote's own repository isn't changed.", .{name});
    const dlg = try zui.widgets.beginDialog(f, @src(), &p.ask_open, w, h, .{ .title = "Remove Remote?" }) orelse return;
    const r = dlg.rect;
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const bw = @min(110 * s, @max(0, (r.w - gap) / 2));
    const y = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ctrl }, "Remove", .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } });
    if (cancel or go) p.ask_open = false;
    try dlg.end();
    if (!go) {
        if (!p.ask_open) p.dropAsk(gpa);
        return;
    }
    defer p.dropAsk(gpa);
    if (v.fetcher.busy()) return v.say(.info, "A {s} is under way: {s} wasn't removed; try again once it's done.", .{ v.fetcher.doing(), name });
    var repo = openRepo(v) orelse return;
    defer repo.deinit();
    if (!std.mem.eql(u8, repo.git_dir, p.ask_git_dir)) return v.say(.info, "Another folder is open now: {s} wasn't removed.", .{name});
    // Told even when it fails: the config may have changed before a ref
    // couldn't be deleted.
    defer changed(v);
    remotes.remove(gpa, &repo, name) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "{s} couldn't be removed: {s}.", .{ name, refusal(e) }),
    };
    v.say(.info, "Removed {s}.", .{name});
}

const field_src = fieldSrc();
fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}
