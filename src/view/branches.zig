// SPDX-License-Identifier: MIT

//! The branch picker (#421): Source Control's branch button opens it
//! under the button. A field ("Find a branch, or type a name to create
//! one") filters the local branches (each with how far it is from its
//! upstream) and the remote ones; a name no branch has offers "Create
//! branch <name>", made at HEAD and switched to. Choosing a branch
//! switches to it (`git/checkout.zig`: refused, naming the files, when
//! local changes or unsaved edits would be lost; the open files it
//! changes reloaded); a remote one is switched to through a local branch
//! of its name, made to track it when there's none. On the row under
//! the pointer or the one selected: Merge into the current branch
//! (fast-forward only, else said), Rename (the field takes the new
//! name), Delete (asked in "Delete Branch?", saying how many commits
//! aren't in the current branch; none for the current one). On a remote
//! branch's row Delete deletes it on its remote (#465), asked in "Delete
//! Remote Branch?" first, then pushed as `git push --delete` (refused
//! when it moved since the last fetch). Rebase on a row, or the picker
//! opened by `rebase_onto` (its field "Rebase <branch> onto…", no branch
//! made), rebases the current branch onto the one chosen (#430,
//! `rebasing.zig`). Branches as
//! `git switch` and `git branch` do them
//! (https://git-scm.com/docs/git-switch, https://git-scm.com/docs/git-branch).

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Repo = @import("../git/Repo.zig");
const object = @import("../git/object.zig");
const refs = @import("../git/refs.zig");
const checkout = @import("../git/checkout.zig");
const shortRef = @import("../scm_panel.zig").shortRef;

const Oid = object.Oid;
const log = std.log.scoped(.swala);

/// Tests only: called once a checkout's files are written, before any
/// ref moves (#470: the locks seen held there).
pub var after_apply: ?*const fn (repo: *Repo) void = null;

/// Local branches whose distance from their upstream is counted when the
/// picker opens; past these, none shown.
pub const max_counted = 50;
/// Rows the list shows before scrolling.
pub const max_rows = 12;

pub const Picker = struct {
    open: bool = false,
    /// The button it opens under.
    anchor: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    query: std.ArrayList(u8) = .empty,
    focus_field: bool = false,
    selected: usize = 0,
    list: ?refs.Branches = null,
    /// Each local branch's distance from its upstream, as `list.local`.
    aparts: std.ArrayList(?refs.Apart) = .empty,
    /// HEAD's branch; null when detached.
    current: ?[]u8 = null,
    head: ?Oid = null,
    /// Renaming this branch: the field holds its new name.
    renaming: ?[]u8 = null,
    /// `switch_branch` asked: opened under the branch button once it's
    /// drawn.
    wanted: bool = false,
    /// `rebase_onto` asked (#430): choosing a branch rebases the current
    /// one onto it (`rebasing.zig`); no branch is made.
    rebasing: bool = false,
    /// Enter came in the frame the query changed: picked next frame,
    /// from the list for the new query (#469).
    submit_next: bool = false,
    /// The repository the list was read from (its git folder): an action
    /// on another is refused (#469).
    git_dir: []u8 = &.{},
    /// What the last switch left stale (open tabs not the branch's now),
    /// said with the notice that ends it (#469).
    stale_buf: [320]u8 = undefined,
    stale_len: usize = 0,
    /// "Delete Branch?" waits on this.
    ask: ?Ask = null,
    ask_open: bool = false,

    pub const Ask = struct {
        name: []u8,
        oid: Oid,
        /// The repository it was asked in (its git folder): another
        /// folder opened since, nothing's deleted.
        git_dir: []u8 = &.{},
        /// Its commits not in the current branch; null when not counted.
        lost: ?u32,
        /// A remote branch ("origin/feature"): deleted on its remote, the
        /// remote and branch its refspecs map it from (`push.sourceOf`),
        /// shown and passed on as confirmed.
        remote: bool = false,
        on_remote: []u8 = &.{},
        on_branch: []u8 = &.{},
    };

    pub fn deinit(p: *Picker, gpa: std.mem.Allocator) void {
        p.forget(gpa);
        p.query.deinit(gpa);
        p.dropAsk(gpa);
    }

    fn forget(p: *Picker, gpa: std.mem.Allocator) void {
        if (p.list) |*l| l.deinit();
        p.list = null;
        p.aparts.clearAndFree(gpa);
        if (p.current) |c| gpa.free(c);
        p.current = null;
        if (p.renaming) |r| gpa.free(r);
        p.renaming = null;
        gpa.free(p.git_dir);
        p.git_dir = &.{};
    }

    /// Closed and its list dropped: another folder opened (#469).
    pub fn close(p: *Picker, gpa: std.mem.Allocator) void {
        p.forget(gpa);
        p.open = false;
        p.submit_next = false;
        p.wanted = false;
        p.rebasing = false;
        p.dropAsk(gpa);
    }

    fn dropAsk(p: *Picker, gpa: std.mem.Allocator) void {
        if (p.ask) |a| {
            gpa.free(a.name);
            gpa.free(a.git_dir);
            gpa.free(a.on_remote);
            gpa.free(a.on_branch);
        }
        p.ask = null;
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
    }) orelse null;
}

/// Opens the picker under `at`, the branches read now.
pub fn show(v: *View, at: zui.DrawList.Rect) !void {
    const p = &v.branches;
    const gpa = v.editor.gpa;
    p.forget(gpa);
    var repo = openRepo(v) orelse return;
    defer repo.deinit();
    p.git_dir = try gpa.dupe(u8, repo.git_dir);
    p.list = refs.list(gpa, &repo) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "The branches couldn't be read ({t}).", .{e}),
    };
    var buf: [512]u8 = undefined;
    const head = repo.head(&buf) catch null;
    if (head) |h| {
        if (h.branch) |b| p.current = try gpa.dupe(u8, b);
        p.head = h.oid;
    }
    var counted: usize = 0;
    for (p.list.?.local) |b| {
        const ap: ?refs.Apart = if (b.upstream_oid) |u| if (counted < max_counted) blk: {
            counted += 1;
            break :blk refs.apart(gpa, &repo, b.oid, u) catch null;
        } else null else null;
        try p.aparts.append(gpa, ap);
    }
    p.query.clearRetainingCapacity();
    p.anchor = at;
    p.open = true;
    p.submit_next = false;
    p.focus_field = true;
    p.selected = 0;
}

const Row = union(enum) {
    heading: []const u8,
    local: usize,
    remote: usize,
    create,
};

/// The rows for the query: a "Create branch" row (first when nothing
/// matches, else last), the matching local branches, then remote ones.
fn rowsOf(p: *const Picker, a: std.mem.Allocator) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    const q = std.mem.trim(u8, p.query.items, " ");
    const l = p.list orelse return out.items;
    var matched = false;
    var exact = false;
    var locals: std.ArrayList(Row) = .empty;
    for (l.local, 0..) |b, i| if (matches(b.name, q)) {
        try locals.append(a, .{ .local = i });
        if (std.mem.eql(u8, b.name, q)) exact = true;
    };
    var remotes: std.ArrayList(Row) = .empty;
    for (l.remote, 0..) |b, i| if (matches(b.name, q)) try remotes.append(a, .{ .remote = i });
    matched = locals.items.len + remotes.items.len > 0;
    const offer = !p.rebasing and q.len > 0 and !exact and refs.validBranchName(q) and p.head != null;
    if (offer and !matched) try out.append(a, .create);
    if (locals.items.len > 0) {
        try out.append(a, .{ .heading = "Local branches" });
        try out.appendSlice(a, locals.items);
    }
    if (remotes.items.len > 0) {
        try out.append(a, .{ .heading = "Remote branches" });
        try out.appendSlice(a, remotes.items);
    }
    if (offer and matched) try out.append(a, .create);
    return out.items;
}

/// Case aside, the query anywhere in the name.
fn matches(name: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    if (q.len > name.len) return false;
    for (0..name.len - q.len + 1) |i| if (std.ascii.eqlIgnoreCase(name[i..][0..q.len], q)) return true;
    return false;
}

const Asked = union(enum) {
    switch_local: []const u8,
    switch_remote: []const u8,
    create: []const u8,
    merge: struct { name: []const u8, remote: bool },
    rename: []const u8,
    delete: []const u8,
    delete_remote: []const u8,
    rebase: struct { name: []const u8, remote: bool },
};

/// The `switch_branch` command: Source Control shown, the picker opened
/// under its branch button.
pub fn request(v: *View) !void {
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository to switch branches.", .{});
    if (!v.scm.shown) try v.toggleSourceControl();
    v.branches.wanted = true;
}

/// The picker while open, and what it was asked to do done.
pub fn build(v: *View, f: *zui.Ui.Frame) !void {
    const p = &v.branches;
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
    // The selection off a heading.
    if (p.selected >= rows.len) p.selected = rows.len -| 1;
    if (rows.len > 0 and rows[p.selected] == .heading) p.selected = @min(p.selected + 1, rows.len - 1);
    const width = @round(@min(f.width * 0.9, 420 * s));
    const shown: f32 = @floatFromInt(@max(1, @min(rows.len, max_rows)));
    const height = 2 * pad + ch + pad + shown * ch;
    const anchor: zui.DrawList.Rect = .{ .x = p.anchor.x, .y = p.anchor.y, .w = p.anchor.w, .h = p.anchor.h };
    var asked: ?Asked = null;
    const field_label = if (p.renaming) |r|
        try std.fmt.allocPrint(f.arena, "New name for {s}", .{r})
    else if (p.rebasing)
        try std.fmt.allocPrint(f.arena, "Rebase {s} onto…", .{p.current orelse "HEAD"})
    else
        "Find a branch, or type a name to create one";
    if (try w.beginPopup(f, @src(), &p.open, anchor, width, height, .{ .role = .dialog, .label = "Branches" })) |pop| {
        const r = pop.rect;
        const field_id = f.id(field_src, 0);
        if (p.focus_field) {
            f.focus(field_id);
            try w.textInputSelectAll(f, field_id);
            p.focus_field = false;
        }
        // Up and Down in the field move the selection.
        if (f.input.?.focused == field_id) for (f.events) |e| switch (e) {
            .key => |k| if (k.pressed) switch (k.sym) {
                .down => p.selected = nextRow(rows, p.selected, 1),
                .up => p.selected = nextRow(rows, p.selected, -1),
                else => {},
            },
            else => {},
        };
        const fr = try w.textInput(f, field_src, .{ .x = r.x, .y = r.y, .w = r.w, .h = ch }, gpa, &p.query, .{ .key = 0, .label = field_label, .placeholder = field_label });
        if (fr.changed) p.selected = 0;
        if (p.submit_next and p.renaming == null) {
            p.submit_next = false;
            // Typed again since the Enter: the rows are of what was
            // submitted, the field isn't; nothing picked.
            if (rows.len > 0 and !fr.changed) asked = pick(p, rows[p.selected]);
        }
        if (fr.submitted) {
            if (p.renaming) |old| {
                asked = .{ .rename = old };
            } else if (fr.changed) {
                p.submit_next = true;
            } else if (rows.len > 0) asked = pick(p, rows[p.selected]);
        }
        if (p.renaming == null) {
            const list_rect: zui.DrawList.Rect = .{ .x = r.x, .y = r.y + ch + pad, .w = r.w, .h = r.h - ch - pad };
            var l = try w.beginList(f, @src(), list_rect, rows.len, &p.selected, .{ .label = "Branches" });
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
    if (!p.open) {
        if (p.renaming) |rn| gpa.free(rn);
        p.renaming = null;
    }
    // Closed by a choice or not: the next opening is for switching.
    defer if (!p.open) {
        p.rebasing = false;
    };
    const a = asked orelse return;
    try act(v, a);
}

fn nextRow(rows: []const Row, at: usize, step: i32) usize {
    var i: i64 = @intCast(at);
    while (true) {
        i += step;
        if (i < 0 or i >= rows.len) return at;
        if (rows[@intCast(i)] != .heading) return @intCast(i);
    }
}

/// What choosing a row does.
fn pick(p: *Picker, row: Row) ?Asked {
    const l = p.list orelse return null;
    if (p.rebasing) return switch (row) {
        .heading, .create => null,
        .local => |i| .{ .rebase = .{ .name = l.local[i].name, .remote = false } },
        .remote => |i| .{ .rebase = .{ .name = l.remote[i].name, .remote = true } },
    };
    return switch (row) {
        .heading => null,
        .local => |i| .{ .switch_local = l.local[i].name },
        .remote => |i| .{ .switch_remote = l.remote[i].name },
        .create => .{ .create = std.mem.trim(u8, p.query.items, " ") },
    };
}

/// One row: the current branch's check, the name, how far from its
/// upstream; on the row under the pointer or the one selected its
/// buttons.
fn drawRow(p: *Picker, f: *zui.Ui.Frame, row: zui.widgets.ListRow, what: Row) !?Asked {
    const c = f.theme.colors;
    const w = zui.widgets;
    const s = f.scale;
    const pad = @round(6 * s);
    const size = @round(16 * s);
    const node = &f.semantics.nodes.items[row.node];
    const rect = row.rect;
    const l = p.list.?;
    switch (what) {
        .heading => |t| {
            node.label = t;
            try w.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = rect.w - 2 * pad, .h = rect.h }, t, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
            return null;
        },
        .create => {
            const t = try std.fmt.allocPrint(f.arena, "Create branch {s}", .{std.mem.trim(u8, p.query.items, " ")});
            node.label = t;
            node.description = if (p.current) |cur| try std.fmt.allocPrint(f.arena, "From {s}", .{cur}) else "From this commit";
            try w.icon(f, .{ .x = rect.x + pad, .y = rect.y + @round((rect.h - size) / 2), .w = size, .h = size }, zui.icons.lucide.git_branch_plus, .{ .color = c.accent });
            try w.label(f, .{ .x = rect.x + 2 * pad + size, .y = rect.y, .w = rect.w - 3 * pad - size, .h = rect.h }, t, .{});
            return null;
        },
        .local, .remote => {},
    }
    const local = what == .local;
    const b = if (local) l.local[what.local] else l.remote[what.remote];
    const current = local and p.current != null and std.mem.eql(u8, p.current.?, b.name);
    node.label = b.name;
    var desc: std.ArrayList(u8) = .empty;
    if (current) try desc.appendSlice(f.arena, "Current branch");
    var marks: std.ArrayList(u8) = .empty;
    if (local) if (p.aparts.items[what.local]) |ap| {
        const up = shortRef(b.upstream.?);
        if (desc.items.len > 0) try desc.appendSlice(f.arena, ", ");
        if (ap.ahead > 0 and ap.behind > 0) {
            try desc.print(f.arena, "{d} ahead of and {d} behind {s}", .{ ap.ahead, ap.behind, up });
        } else if (ap.ahead > 0) {
            try desc.print(f.arena, "{d} ahead of {s}", .{ ap.ahead, up });
        } else if (ap.behind > 0) {
            try desc.print(f.arena, "{d} behind {s}", .{ ap.behind, up });
        } else try desc.print(f.arena, "up to date with {s}", .{up});
        if (ap.ahead > 0) try marks.print(f.arena, "\u{2191}{d}", .{ap.ahead});
        if (ap.behind > 0) try marks.print(f.arena, "{s}\u{2193}{d}", .{ if (marks.items.len > 0) " " else "", ap.behind });
    };
    if (!local) try desc.appendSlice(f.arena, "Remote branch");
    node.description = desc.items;
    var x = rect.x + pad;
    if (current) try w.icon(f, .{ .x = x, .y = rect.y + @round((rect.h - size) / 2), .w = size, .h = size }, zui.icons.lucide.check, .{ .color = c.accent });
    x += size + pad;
    var right = rect.x + rect.w - pad;
    var asked: ?Asked = null;
    const hot = if (f.pointer) |pt| pt.x >= rect.x and pt.x < rect.x + rect.w and pt.y >= rect.y and pt.y < rect.y + rect.h else false;
    if (hot or row.index == p.selected) {
        const Act = struct { icon: zui.icons.Icon, name: []const u8, out: Asked };
        var acts: std.ArrayList(Act) = .empty;
        if (!current and p.current != null)
            try acts.append(f.arena, .{ .icon = zui.icons.lucide.git_merge, .name = try std.fmt.allocPrint(f.arena, "Merge {s} into {s}", .{ b.name, p.current.? }), .out = .{ .merge = .{ .name = b.name, .remote = !local } } });
        if (!current and p.current != null)
            try acts.append(f.arena, .{ .icon = zui.icons.lucide.git_compare, .name = try std.fmt.allocPrint(f.arena, "Rebase {s} onto {s}", .{ p.current.?, b.name }), .out = .{ .rebase = .{ .name = b.name, .remote = !local } } });
        if (local) try acts.append(f.arena, .{ .icon = zui.icons.lucide.pencil, .name = try std.fmt.allocPrint(f.arena, "Rename {s}", .{b.name}), .out = .{ .rename = b.name } });
        if (local and !current) try acts.append(f.arena, .{ .icon = zui.icons.lucide.trash, .name = try std.fmt.allocPrint(f.arena, "Delete {s}", .{b.name}), .out = .{ .delete = b.name } });
        // Which remote and branch it is comes from the refspecs, asked in
        // the dialog: the name isn't split here.
        if (!local) try acts.append(f.arena, .{ .icon = zui.icons.lucide.trash, .name = try std.fmt.allocPrint(f.arena, "Delete {s} on its remote", .{b.name}), .out = .{ .delete_remote = b.name } });
        const btn = rect.h;
        var k = acts.items.len;
        while (k > 0) {
            k -= 1;
            if (right - btn < x + 64 * s) break;
            right -= btn;
            if (try w.iconButton(f, @src(), .{ .x = right, .y = rect.y, .w = btn, .h = btn }, acts.items[k].icon, acts.items[k].name, .{ .key = @as(u64, row.index) * 4 + k })) asked = acts.items[k].out;
        }
    }
    if (marks.items.len > 0) {
        const mw = @ceil(zui.text.width(f.faces, marks.items, f.theme.text_sizes.caption * s));
        if (right - mw - pad > x + 48 * s) {
            right -= mw;
            try w.label(f, .{ .x = right, .y = rect.y, .w = mw, .h = rect.h }, marks.items, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
            right -= pad;
        }
    }
    try w.label(f, .{ .x = x, .y = rect.y, .w = @max(0, right - x), .h = rect.h }, b.name, .{});
    return asked;
}

/// Does what was asked; the picker closes unless a rename starts.
fn act(v: *View, a: Asked) !void {
    const p = &v.branches;
    const gpa = v.editor.gpa;
    switch (a) {
        .rename => |name| if (p.renaming == null) {
            // Rename asked: the field takes the new name.
            p.renaming = try gpa.dupe(u8, name);
            p.query.clearRetainingCapacity();
            try p.query.appendSlice(gpa, name);
            p.focus_field = true;
            return;
        },
        else => {},
    }
    p.open = false;
    // A fetch or push decided its ref updates against the branches as they
    // were (a push reads HEAD once it's started): none made, moved,
    // switched to or renamed under it.
    if (v.fetcher.busy()) return v.say(.info, "A {s} is under way: try again once it's done (its progress is in the status bar).", .{v.fetcher.doing()});
    var repo = openRepo(v) orelse return;
    defer repo.deinit();
    if (!std.mem.eql(u8, repo.git_dir, p.git_dir)) return v.say(.info, "Another folder is open now: open the branches again.", .{});
    defer changed(v);
    switch (a) {
        .switch_local => |name| try switchTo(v, &repo, name),
        .switch_remote => |name| try switchRemote(v, &repo, name),
        .create => |name| try create(v, &repo, name),
        .merge => |m| try merge(v, &repo, m.name, m.remote),
        .rebase => |rb| try rebaseOnto(v, &repo, rb.name, rb.remote),
        .rename => {
            const old = p.renaming.?;
            const new = std.mem.trim(u8, p.query.items, " ");
            refs.renameBranch(gpa, &repo, old, new) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return v.say(.warning, "{s} couldn't be renamed {s}: {s}.", .{ old, new, refusal(e) }),
            };
            v.say(.info, "Renamed {s} to {s}.", .{ old, new });
        },
        .delete => |name| {
            const b = p.list.?.findLocal(name) orelse return;
            const lost: ?u32 = if (p.head) |h| if (refs.apart(gpa, &repo, b.oid, h) catch null) |ap| ap.ahead else null else null;
            p.dropAsk(gpa);
            p.ask = .{ .name = try gpa.dupe(u8, name), .oid = b.oid, .lost = lost, .git_dir = try gpa.dupe(u8, repo.git_dir) };
            p.ask_open = true;
        },
        .delete_remote => |name| {
            const b = for (p.list.?.remote) |x| {
                if (std.mem.eql(u8, x.name, name)) break x;
            } else return;
            // Where it really comes from, through the refspecs: that's what's
            // asked about and deleted.
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const remotes = try @import("../git/fetch.zig").remotes(arena.allocator(), &repo);
            const tracking = try std.fmt.allocPrint(arena.allocator(), "refs/remotes/{s}", .{name});
            const src = switch (try @import("../git/push.zig").sourceOf(arena.allocator(), remotes, tracking)) {
                .found => |f| f,
                .none => return v.say(.info, "{s} isn't a branch of any remote's, as their fetch refspecs say: nothing to delete.", .{name}),
                .ambiguous => return v.say(.info, "More than one remote branch maps to {s}: it isn't deleted from here.", .{name}),
            };
            p.dropAsk(gpa);
            const on_remote = try gpa.dupe(u8, src.remote.name);
            errdefer gpa.free(on_remote);
            const on_branch = try gpa.dupe(u8, src.branch);
            errdefer gpa.free(on_branch);
            p.ask = .{ .name = try gpa.dupe(u8, name), .oid = b.oid, .lost = null, .remote = true, .on_remote = on_remote, .on_branch = on_branch, .git_dir = try gpa.dupe(u8, repo.git_dir) };
            p.ask_open = true;
        },
    }
}

/// After a change: Source Control, Review and the gutter read again.
fn changed(v: *View) void {
    v.scm.stale = true;
    v.review.stale = true;
    v.diff_view.staged = null;
    v.git_marks.stale();
}

fn refusal(e: anyerror) []const u8 {
    return switch (e) {
        error.Exists => "there's a branch of that name, or one it would sit under or over",
        error.BadName => "not a name a branch can have",
        error.Locked => "Git holds a lock on it (another git command running?)",
        error.Changed => "it moved meanwhile",
        error.CheckedOut => "it's checked out (here or in another worktree)",
        else => @errorName(e),
    };
}

/// The work tree, index and open files moved to `to`; false (said, as
/// "Can't <verb> <what>: …") when that would lose work.
fn moveTo(v: *View, repo: *Repo, to: Oid, verb: []const u8, what: []const u8) !bool {
    v.branches.stale_len = 0;
    const gpa = v.editor.gpa;
    const io = repo.io;
    var buf: [512]u8 = undefined;
    const from = (repo.head(&buf) catch null) orelse return false;
    if (from.oid) |o| if (std.mem.eql(u8, &o, &to)) {
        // No files to write, but a conflict in the index still stops it,
        // as git switch does.
        var idx = (repo.readIndex(gpa) catch null) orelse return true;
        defer idx.deinit();
        for (idx.entries) |e| if (e.stage != 0) {
            v.say(.warning, "Can't {s} {s}: {s} has a merge conflict. Resolve it first.", .{ verb, what, e.path });
            return false;
        };
        return true;
    };
    var plan = checkout.plan(gpa, io, repo, from.oid, to) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            v.say(.warning, "Can't {s} {s}: {t}.", .{ verb, what, e });
            return false;
        },
    };
    defer plan.deinit();
    const root = repo.work_tree orelse return false;
    // Unsaved edits to a file it changes: refused too.
    var unsaved: std.ArrayList([]const u8) = .empty;
    defer unsaved.deinit(gpa);
    if (v.files) |fs| for (plan.changes) |c| {
        const full = try std.fs.path.join(gpa, &.{ root, c.path });
        defer gpa.free(full);
        if (fs.find(full)) |o| if (o.doc.modified()) try unsaved.append(gpa, c.path);
    };
    for (plan.blocked) |b| if (b.why == .unsafe) {
        v.say(.warning, "Can't {s} {s}: it has a path that would be written outside the folder or into .git ({s}). Nothing changed.", .{ verb, what, b.path });
        return false;
    };
    if (plan.blocked.len > 0 or unsaved.items.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(gpa);
        var n: usize = 0;
        for (plan.blocked) |b| {
            if (n < 3) try names.print(gpa, "{s}{s}", .{ if (n > 0) ", " else "", b.path });
            n += 1;
        }
        for (unsaved.items) |path| {
            if (n < 3) try names.print(gpa, "{s}{s} (unsaved)", .{ if (n > 0) ", " else "", path });
            n += 1;
        }
        if (n > 3) try names.print(gpa, " and {d} more", .{n - 3});
        v.say(.warning, "Can't {s} {s}: your changes to {s} would be lost. Commit, stash or roll them back first.", .{ verb, what, names.items });
        return false;
    }
    checkout.apply(io, repo, &plan) catch |e| {
        v.say(.warning, "Can't {s} {s}: it stopped part way ({t}): see Source Control.", .{ verb, what, e });
        return false;
    };
    if (@import("builtin").is_test) if (after_apply) |f| f(repo);
    // The open files it changed, as they are now; a tab whose file went,
    // or couldn't be read again, said (it shows the old branch's text).
    // Nothing here fails the switch: it's done (#469); a path that
    // doesn't fit is a tab left as it was.
    var stale: usize = 0;
    var first: ?[]const u8 = null;
    if (v.files) |fs| for (plan.changes) |c| {
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&fb, "{s}{c}{s}", .{ root, std.fs.path.sep, c.path }) catch {
            stale += 1;
            if (first == null) first = c.path;
            continue;
        };
        const o = fs.find(full) orelse continue;
        const ok = if (c.to == null) false else if (o.doc.reload()) |_| true else |e| blk: {
            log.info("branches: {s} not reloaded: {t}", .{ c.path, e });
            break :blk false;
        };
        if (!ok) {
            stale += 1;
            if (first == null) first = c.path;
        }
    };
    // A .gitattributes it changed: every open file's line ending and
    // binary mark worked out again, those it didn't write too (#470).
    const attrs = for (plan.changes) |c| {
        if (std.mem.eql(u8, std.fs.path.basenamePosix(c.path), ".gitattributes")) break true;
    } else false;
    if (attrs) if (v.files) |fs| for (fs.list.items) |o| o.doc.redoKind() catch |e| {
        log.info("branches: {s}'s attributes not read again: {t}", .{ o.doc.target, e });
    };
    if (stale > 0) {
        const name = first.?[0..@min(first.?.len, 120)];
        const note = std.fmt.bufPrint(&v.branches.stale_buf, "A tab isn't the branch's now (gone, or not read again): {s}{s}{s}; close it or reopen it.", .{ name, if (name.len < first.?.len) "…" else "", if (stale > 1) " and others" else "" }) catch v.branches.stale_buf[0..0];
        v.branches.stale_len = note.len;
    }
    return true;
}

/// The notice that ends a switch, with what it left stale when it did
/// (then a warning).
fn done(v: *View, tone: enum { info, warning }, comptime fmt: []const u8, args: anytype) void {
    const p = &v.branches;
    defer p.stale_len = 0;
    var buf: [600]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..0];
    // The stale tab first: a long result can't cut it off (#469).
    if (p.stale_len > 0) return v.say(.warning, "{s} {s}", .{ p.stale_buf[0..p.stale_len], text });
    switch (tone) {
        .info => v.say(.info, "{s}", .{text}),
        .warning => v.say(.warning, "{s}", .{text}),
    }
}

/// `name`'s lock ("HEAD" or "refs/heads/x") taken and held; null, said,
/// when another git holds it or it can't be made.
fn holdOr(v: *View, repo: *Repo, name: []const u8) ?refs.Held {
    const got = if (std.mem.eql(u8, name, "HEAD")) refs.Held.head(repo) else refs.Held.ref(repo, name);
    return got catch |e| {
        if (e == error.Locked) {
            v.say(.warning, "Git holds a lock on {s} (another git command running?): nothing changed.", .{name});
        } else v.say(.warning, "{s} couldn't be locked: {s}.", .{ name, refusal(e) });
        return null;
    };
}

/// Whether another git holds `<git dir>/<name>.lock` (a ref it's
/// writing): said, so nothing in the work tree changes first.
fn lockedBy(v: *View, repo: *Repo, name: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = if (std.mem.eql(u8, name, "HEAD")) repo.git_dir else repo.common_dir;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}.lock", .{ dir, name }) catch return false;
    _ = std.Io.Dir.cwd().statFile(repo.io, path, .{}) catch return false;
    v.say(.warning, "Git holds a lock on {s} (another git command running?): nothing changed.", .{name});
    return true;
}

fn switchTo(v: *View, repo: *Repo, name: []const u8) !void {
    if (v.branches.current) |c| if (std.mem.eql(u8, c, name)) return;
    if (lockedBy(v, repo, "HEAD")) return;
    var buf: [256]u8 = undefined;
    const ref = std.fmt.bufPrint(&buf, "refs/heads/{s}", .{name}) catch return;
    // HEAD's lock and the branch's held from here until HEAD moves
    // (#470): nothing moves either while the files are written.
    var head = holdOr(v, repo, "HEAD") orelse return;
    defer head.drop(repo);
    var branch = holdOr(v, repo, ref) orelse return;
    defer branch.drop(repo);
    const oid = (repo.resolve(ref) catch null) orelse return v.say(.warning, "{s} is gone.", .{name});
    if (!try moveTo(v, repo, oid, "switch to", name)) return;
    head.setHead(repo, name, null) catch |e| return done(v, .warning, "HEAD couldn't be set to {s}: {s}.", .{ name, refusal(e) });
    done(v, .info, "Switched to {s}.", .{name});
}

/// A remote's branch: its local namesake switched to, made to track it
/// when there's none.
fn switchRemote(v: *View, repo: *Repo, name: []const u8) !void {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return;
    const remote = name[0..slash];
    const branch = name[slash + 1 ..];
    if (v.branches.list.?.findLocal(branch) != null) return switchTo(v, repo, branch);
    var buf: [256]u8 = undefined;
    const ref = std.fmt.bufPrint(&buf, "refs/remotes/{s}", .{name}) catch return;
    const oid = (repo.resolve(ref) catch null) orelse return v.say(.warning, "{s} is gone.", .{name});
    if (lockedBy(v, repo, "HEAD")) return;
    // The branch made first (its name checked, its ref locked and
    // written): a name it can't have stops it before any file changes.
    refs.createBranch(v.editor.gpa, repo, branch, oid) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "{s} couldn't be made: {s}.", .{ branch, refusal(e) }),
    };
    // Refused or failed: the ref made here taken back (only as made; it
    // has no config yet, so the config's lock isn't needed), said when
    // it can't be (#469).
    var lb: [256]u8 = undefined;
    const local = std.fmt.bufPrint(&lb, "refs/heads/{s}", .{branch}) catch return;
    // Held until HEAD moves (#470), as `switchTo`'s.
    var head = holdOr(v, repo, "HEAD") orelse return unmake(v, repo, branch, oid);
    defer head.drop(repo);
    var held = holdOr(v, repo, local) orelse return unmake(v, repo, branch, oid);
    const moved = moveTo(v, repo, oid, "switch to", name) catch |e| {
        held.drop(repo);
        unmake(v, repo, branch, oid);
        return e;
    };
    // Let go first: taking the branch back needs its lock.
    held.drop(repo);
    if (!moved) return unmake(v, repo, branch, oid);
    head.setHead(repo, branch, null) catch |e| return done(v, .warning, "HEAD couldn't be set to {s}: {s}.", .{ branch, refusal(e) });
    refs.setUpstream(repo, branch, remote, branch) catch |e|
        return done(v, .warning, "Switched to {s}, a new branch; it isn't tracking {s}: {s}.", .{ branch, name, refusal(e) });
    done(v, .info, "Switched to {s}, a new branch tracking {s}.", .{ branch, name });
}

/// The branch `switchRemote` made, deleted again while it's at `oid`.
fn unmake(v: *View, repo: *Repo, branch: []const u8, oid: Oid) void {
    var buf: [256]u8 = undefined;
    const ref = std.fmt.bufPrint(&buf, "refs/heads/{s}", .{branch}) catch return;
    // Another worktree may have checked it out meanwhile: left for it.
    if (refs.checkedOutElsewhere(repo, branch) catch true) {
        v.say(.warning, "Not switched; the branch {s} made for it is checked out in another worktree now, so it's kept.", .{branch});
        return;
    }
    refs.deleteRef(repo, ref, .{ .is = oid }) catch |e| {
        log.warn("branches: {s} made for the switch couldn't be taken back: {t}", .{ branch, e });
        v.say(.warning, "Not switched; the branch {s} made for it is still there ({s}): delete it if you don't want it.", .{ branch, refusal(e) });
    };
}

fn create(v: *View, repo: *Repo, name: []const u8) !void {
    // HEAD as it is now: the work tree and index are its.
    var buf: [512]u8 = undefined;
    const live = (repo.head(&buf) catch null) orelse return v.say(.info, "There's no commit to make {s} from yet.", .{name});
    const head = live.oid orelse return v.say(.info, "There's no commit to make {s} from yet.", .{name});
    refs.createBranch(v.editor.gpa, repo, name, head) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "{s} couldn't be made: {s}.", .{ name, refusal(e) }),
    };
    refs.setHead(repo, name, null) catch |e| return v.say(.warning, "HEAD couldn't be set to {s}: {s}.", .{ name, refusal(e) });
    v.say(.info, "Made {s} and switched to it.", .{name});
}

/// The current branch rebased onto `name` (#430): the local branch or
/// the remote one of that name resolved here, git given its commit id.
fn rebaseOnto(v: *View, repo: *Repo, name: []const u8, remote: bool) !void {
    if (!remote and v.branches.current != null and std.mem.eql(u8, v.branches.current.?, name))
        return v.say(.info, "{s} is the branch checked out: choose another to rebase onto.", .{name});
    // HEAD still the branch and commit the picker showed, as for a merge.
    const current = v.branches.current orelse return;
    const head = v.branches.head orelse return;
    var hb: [512]u8 = undefined;
    const live = (repo.head(&hb) catch null) orelse return;
    const same = if (live.branch) |br| std.mem.eql(u8, br, current) and live.oid != null and std.mem.eql(u8, &live.oid.?, &head) else false;
    if (!same) return v.say(.info, "{s} moved or isn't checked out now: open the branches again.", .{current});
    var rb: [300]u8 = undefined;
    const chosen = std.fmt.bufPrint(&rb, "refs/{s}/{s}", .{ if (remote) "remotes" else "heads", name }) catch return;
    const oid = (repo.resolve(chosen) catch null) orelse return v.say(.warning, "{s} is gone.", .{name});
    const hex = object.hex(oid);
    try @import("rebasing.zig").start(v, &hex, name);
}

/// `name` merged into the current branch: a fast-forward only.
// ponytail: a merge commit (diverged branches) comes with the commit
// story; said for now.
fn merge(v: *View, repo: *Repo, name: []const u8, remote: bool) !void {
    const gpa = v.editor.gpa;
    const current = v.branches.current orelse return;
    const head = v.branches.head orelse return;
    // HEAD still the branch and commit the picker showed: else it moved
    // outside swala meanwhile.
    var hb: [512]u8 = undefined;
    const live = (repo.head(&hb) catch null) orelse return;
    const same = if (live.branch) |br| std.mem.eql(u8, br, current) and live.oid != null and std.mem.eql(u8, &live.oid.?, &head) else false;
    if (!same) return v.say(.info, "{s} moved or isn't checked out now: open the branches again.", .{current});
    // The ref chosen: the local branch or the remote one of that name.
    var rb: [300]u8 = undefined;
    const chosen = std.fmt.bufPrint(&rb, "refs/{s}/{s}", .{ if (remote) "remotes" else "heads", name }) catch return;
    const theirs = (repo.resolve(chosen) catch null) orelse return v.say(.warning, "{s} is gone.", .{name});
    var cb: [300]u8 = undefined;
    if (lockedBy(v, repo, std.fmt.bufPrint(&cb, "refs/heads/{s}", .{current}) catch return)) return;
    if ((refs.isAncestor(gpa, repo, theirs, head) catch null) orelse false)
        return v.say(.info, "{s} is already in {s}.", .{ name, current });
    const ff = (refs.isAncestor(gpa, repo, head, theirs) catch null) orelse
        return v.say(.info, "{s} and {s} are too far apart to tell.", .{ name, current });
    if (!ff) return v.say(.info, "{s} and {s} have diverged: only a fast-forward merge for now.", .{ name, current });
    var buf: [256]u8 = undefined;
    const ref = std.fmt.bufPrint(&buf, "refs/heads/{s}", .{current}) catch return;
    // HEAD's lock and the branch's held across the checkout (#470, as a
    // switch and a pull take them), HEAD and the commit checked under
    // them first: another git switching branches meanwhile waits.
    var head_held = holdOr(v, repo, "HEAD") orelse return;
    defer head_held.drop(repo);
    var held = holdOr(v, repo, ref) orelse return;
    defer held.drop(repo);
    var hb2: [512]u8 = undefined;
    const still = (repo.head(&hb2) catch null) orelse return v.say(.warning, "HEAD doesn't read.", .{});
    if (still.branch == null or !std.mem.eql(u8, still.branch.?, current)) return v.say(.info, "{s} isn't checked out now: open the branches again.", .{current});
    const now = (repo.resolve(ref) catch null) orelse return v.say(.warning, "{s} is gone.", .{current});
    if (!std.mem.eql(u8, &now, &head)) return v.say(.info, "{s} moved: open the branches again.", .{current});
    if (!try moveTo(v, repo, theirs, "merge", name)) return;
    held.writeRef(repo, ref, theirs, .{ .is = head }) catch |e| return done(v, .warning, "{s} couldn't be moved: {s}.", .{ current, refusal(e) });
    done(v, .info, "Fast-forwarded {s} to {s}.", .{ current, name });
}

/// "Delete Branch?" while one is asked about.
fn dialog(v: *View, f: *zui.Ui.Frame) !void {
    const p = &v.branches;
    const gpa = v.editor.gpa;
    const a = p.ask orelse return;
    if (!p.ask_open) return p.dropAsk(gpa);
    const s = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const pad = @round(f.theme.spacing.lg * s);
    const w = @min(f.width, 420 * s);
    const text_h = 2 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const cur = p.current orelse "the current branch";
    const said = if (a.remote)
        try std.fmt.allocPrint(f.arena, "Delete {s} on {s}? It goes for everyone who fetches from {s}; your {s} goes with it.", .{ a.on_branch, a.on_remote, a.on_remote, a.name })
    else if (a.lost) |n| (if (n == 0)
        try std.fmt.allocPrint(f.arena, "Delete {s}? It's merged into {s}.", .{ a.name, cur })
    else
        try std.fmt.allocPrint(f.arena, "Delete {s}? Its {d} commit{s} not in {s} will be lost.", .{ a.name, n, if (n == 1) "" else "s", cur })) else try std.fmt.allocPrint(f.arena, "Delete {s}? Its commits not in {s} may be lost.", .{ a.name, cur });
    const dlg = try zui.widgets.beginDialog(f, @src(), &p.ask_open, w, h, .{ .title = if (a.remote) "Delete Remote Branch?" else "Delete Branch?" }) orelse return;
    const r = dlg.rect;
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const bw = @min(110 * s, @max(0, (r.w - gap) / 2));
    const y = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ctrl }, "Delete", .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } });
    if (cancel or go) p.ask_open = false;
    try dlg.end();
    if (!go) {
        if (!p.ask_open) p.dropAsk(gpa);
        return;
    }
    defer p.dropAsk(gpa);
    var repo = openRepo(v) orelse return;
    defer repo.deinit();
    if (!std.mem.eql(u8, repo.git_dir, a.git_dir)) return v.say(.info, "Another folder is open now: {s} wasn't deleted.", .{a.name});
    // On its remote, in the background: what's there is checked against
    // what we last fetched (`push.deleteBranch`).
    if (a.remote) return @import("fetching.zig").requestDeleteRemote(v, a.name, a.on_remote, a.on_branch, a.oid);
    defer changed(v);
    refs.deleteBranch(&repo, a.name, a.oid) catch |e| return v.say(.warning, "{s} couldn't be deleted: {s}.", .{ a.name, refusal(e) });
    v.say(.info, "Deleted {s}.", .{a.name});
}

const field_src = fieldSrc();
fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}

/// How `fastForward` ended.
pub const Pulled = enum { up_to_date, forwarded, forwarded_stale, stopped };

/// Pull's second half (#453): `branch`, still checked out, fast-forwarded
/// to its upstream as just fetched, the files with it (`moveTo`: refused,
/// naming them, when local changes or unsaved edits would be lost). A
/// branch that has diverged is said and left to git (`git pull
/// --ff-only`). Only in `git_dir`, the repository the fetch went
/// into, and only to `upstream`, the remote-tracking ref its remote was
/// chosen by. HEAD's lock and the branch's held across the checkout.
/// What happened is written to `out` unless `stopped`, which says its
/// own words.
// ponytail: fast-forwards only; a merge or rebase comes with the commit
// story.
pub fn fastForward(v: *View, branch: []const u8, git_dir: []const u8, upstream: []const u8, out: *std.Io.Writer) !Pulled {
    const gpa = v.editor.gpa;
    v.branches.stale_len = 0;
    var repo = openRepo(v) orelse {
        v.say(.warning, "Not pulled: the repository can't be read now.", .{});
        return .stopped;
    };
    defer repo.deinit();
    // The repository the fetch went into, and no other (#453 review).
    if (!std.mem.eql(u8, repo.git_dir, git_dir)) {
        v.say(.warning, "Not pulled: the folder open is in another repository now. Pull again there.", .{});
        return .stopped;
    }
    defer changed(v);
    var hb: [512]u8 = undefined;
    const head = (repo.head(&hb) catch null) orelse {
        v.say(.warning, "Not pulled: HEAD doesn't read.", .{});
        return .stopped;
    };
    const ours = head.oid orelse {
        v.say(.info, "Not pulled: {s} has no commit yet.", .{branch});
        return .stopped;
    };
    if (head.branch == null or !std.mem.eql(u8, head.branch.?, branch)) {
        v.say(.info, "Not pulled: {s} isn't checked out now.", .{branch});
        return .stopped;
    }
    var list = try refs.list(gpa, &repo);
    defer list.deinit();
    const b = list.findLocal(branch) orelse {
        v.say(.warning, "Not pulled: {s} is gone.", .{branch});
        return .stopped;
    };
    const up = shortRef(b.upstream orelse {
        v.say(.info, "Not pulled: {s} has no upstream.", .{branch});
        return .stopped;
    });
    // Another upstream set while it fetched: not the one fetched.
    if (!std.mem.eql(u8, b.upstream.?, upstream)) {
        v.say(.warning, "Not pulled: {s}'s upstream is {s} now, not {s} as fetched. Pull again.", .{ branch, up, shortRef(upstream) });
        return .stopped;
    }
    const theirs = b.upstream_oid orelse {
        v.say(.warning, "Not pulled: {s}'s upstream {s} isn't there (gone from the remote?).", .{ branch, up });
        return .stopped;
    };
    if (std.mem.eql(u8, &ours, &theirs) or ((refs.isAncestor(gpa, &repo, theirs, ours) catch null) orelse false)) {
        out.print("{s} is up to date with {s}.", .{ branch, up }) catch {};
        return .up_to_date;
    }
    const ff = (refs.isAncestor(gpa, &repo, ours, theirs) catch null) orelse {
        v.say(.warning, "Not pulled: {s} and {s} are too far apart to tell whether it's a fast-forward; pull with git.", .{ branch, up });
        return .stopped;
    };
    const ap = refs.apart(gpa, &repo, ours, theirs) catch null;
    if (!ff) {
        if (ap) |x|
            v.say(.warning, "Not pulled: {s} and {s} have diverged ({d} and {d} commits of their own). swala only fast-forwards for now: merge or rebase with git.", .{ branch, up, x.ahead, x.behind })
        else
            v.say(.warning, "Not pulled: {s} and {s} have diverged. swala only fast-forwards for now: merge or rebase with git.", .{ branch, up });
        return .stopped;
    }
    var rb: [300]u8 = undefined;
    const ref = std.fmt.bufPrint(&rb, "refs/heads/{s}", .{branch}) catch return .stopped;
    // HEAD's lock and the branch's held across the checkout (#470, #478
    // review), as a switch's: no switch or commit in the middle; both
    // checked under them first.
    var head_held = holdOr(v, &repo, "HEAD") orelse return .stopped;
    defer head_held.drop(&repo);
    var held = holdOr(v, &repo, ref) orelse return .stopped;
    defer held.drop(&repo);
    var hb2: [512]u8 = undefined;
    const still = (repo.head(&hb2) catch null) orelse {
        v.say(.warning, "Not pulled: HEAD doesn't read.", .{});
        return .stopped;
    };
    if (still.branch == null or !std.mem.eql(u8, still.branch.?, branch)) {
        v.say(.info, "Not pulled: {s} isn't checked out now.", .{branch});
        return .stopped;
    }
    const now = (repo.resolve(ref) catch null) orelse {
        v.say(.warning, "Not pulled: {s} is gone.", .{branch});
        return .stopped;
    };
    if (!std.mem.eql(u8, &now, &ours)) {
        v.say(.info, "Not pulled: {s} moved meanwhile; pull again.", .{branch});
        return .stopped;
    }
    if (!try moveTo(v, &repo, theirs, "pull", up)) return .stopped;
    held.writeRef(&repo, ref, theirs, .{ .is = ours }) catch |e| {
        v.say(.warning, "Pulled {s}'s files, but {s} couldn't be moved: {s}.", .{ up, branch, refusal(e) });
        return .stopped;
    };
    const stale = v.branches.stale_len > 0;
    if (stale) out.print("{s} ", .{v.branches.stale_buf[0..v.branches.stale_len]}) catch {};
    v.branches.stale_len = 0;
    const n: u32 = if (ap) |x| x.behind else 0;
    if (n > 0)
        out.print("Pulled {d} commit{s} from {s} into {s}.", .{ n, if (n == 1) "" else "s", up, branch }) catch {}
    else
        out.print("Pulled {s} into {s}.", .{ up, branch }) catch {};
    return if (stale) .forwarded_stale else .forwarded;
}
