// SPDX-License-Identifier: MIT

//! Worktrees from Source Control (#444): a repository's worktrees
//! (`git/worktree.zig`) listed in a Worktrees section when it has more
//! than one, and in the palette (`switch_worktree`, Switch Worktree…),
//! each by its folder's name and branch, the current one marked. One
//! chosen opens its folder in this window, as Open Folder does (through
//! Save Changes? when files have unsaved edits); one whose folder is
//! gone can't be. The status bar's branch says "(worktree)" in a linked
//! worktree, its description naming the main one.
// ponytail: opened in this window: a new window once swala has more than
// one; no `git worktree add`/`remove` yet.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Repo = @import("../git/Repo.zig");
const worktree = @import("../git/worktree.zig");

pub const State = struct {
    /// What the palette lists while it's in `.worktrees` mode.
    list: ?worktree.List = null,
    /// The folder of the worktree chosen, to open in the next frame.
    wanted: ?[]u8 = null,
    /// The status bar's: where the folder open is, read again when the
    /// folder changes and every `here_ms`.
    here: ?worktree.Here = null,
    here_buf: [2 * std.fs.max_path_bytes]u8 = undefined,
    here_root: std.ArrayList(u8) = .empty,
    here_at: ?i64 = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.list) |*l| l.deinit();
        if (s.wanted) |w| gpa.free(w);
        s.here_root.deinit(gpa);
        s.* = undefined;
    }
};

/// How often the status bar's branch is read again.
pub const here_ms = 2000;

/// `switch_worktree`: the palette of the repository's worktrees.
pub fn request(v: *View) !void {
    if (!v.hasProject()) return;
    const bg = v.project.background orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(bg.io, v.project.root, &buf) catch return v.say(.info, "The folder open can't be read.", .{})];
    var repo = (Repo.discover(v.editor.gpa, bg.io, abs, .{}) catch null) orelse return v.say(.info, "No Git repository here: no worktrees.", .{});
    defer repo.deinit();
    const l = try worktree.list(v.editor.gpa, &repo);
    if (v.worktrees.list) |*old| old.deinit();
    v.worktrees.list = l;
    try v.openPalette(.worktrees);
}

/// A worktree's line: its folder's name, its branch (or commit), and
/// whether it's current, locked or gone.
pub fn describe(a: std.mem.Allocator, w: worktree.Worktree, current: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (w.bare) try out.appendSlice(a, "Bare repository") else if (w.branch) |b| try out.print(a, "Branch {s}", .{b}) else if (w.oid) |o| try out.print(a, "Detached at {s}", .{@import("../git/object.zig").hex(o)[0..7]}) else try out.appendSlice(a, "No commit yet");
    if (w.main) try out.appendSlice(a, ", main worktree");
    if (current) try out.appendSlice(a, ", current");
    if (w.locked) |r| if (r.len > 0) try out.print(a, ", locked: {s}", .{r}) else try out.appendSlice(a, ", locked");
    if (w.prunable) try out.appendSlice(a, ", folder gone");
    try out.print(a, ", {s}", .{w.path});
    return out.items;
}

/// The palette in `.worktrees` mode.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    const io = (v.project.background orelse return).io;
    const ws = if (v.worktrees.list) |l| l.worktrees else &.{};
    const items = try f.arena.alloc(zui.widgets.PaletteItem, ws.len);
    const current = worktree.currentOf(io, v.project.root, ws);
    for (ws, items, 0..) |w, *it, i| {
        const cur = current == i;
        it.* = .{ .label = try std.fmt.allocPrint(f.arena, "{s}{s}", .{ std.fs.path.basename(w.path), if (cur) " (current)" else "" }), .detail = try describe(f.arena, w, cur) };
    }
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "Worktree", .placeholder = "Switch to a worktree", .return_focus = v.palette_return }) orelse return;
    try choose(v, ws[chosen].path, ws[chosen].prunable or ws[chosen].bare, current == chosen);
}

/// The worktree at `path` opened in the next frame; one gone said.
pub fn choose(v: *View, path: []const u8, unopenable: bool, current: bool) !void {
    const gpa = v.editor.gpa;
    if (unopenable) return v.say(.info, "{s} can't be opened: its folder is gone (or it's a bare repository).", .{std.fs.path.basename(path)});
    if (current) return v.say(.info, "{s} is the worktree open.", .{std.fs.path.basename(path)});
    // Opened by its real path (#444 review): trust compares real paths.
    const io = (v.project.background orelse return).io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const real = rb[0 .. std.Io.Dir.cwd().realPathFile(io, path, &rb) catch return v.say(.info, "{s} can't be opened: its folder can't be read.", .{std.fs.path.basename(path)})];
    if (v.worktrees.wanted) |w| gpa.free(w);
    v.worktrees.wanted = try gpa.dupe(u8, real);
}

/// Each frame: a worktree chosen opened, as Open Folder opens a folder.
pub fn frame(v: *View, f: *zui.Ui.Frame) !void {
    const path = v.worktrees.wanted orelse return;
    v.worktrees.wanted = null;
    defer v.editor.gpa.free(path);
    try v.switchFolder(f, path);
}

/// The branch the status bar shows, "(worktree)" after it in a linked
/// one, and its description; null outside a repository.
pub fn statusText(v: *View, f: *zui.Ui.Frame) !?struct { text: []const u8, description: []const u8, linked: bool } {
    const s = &v.worktrees;
    if (v.project.root.len == 0) return null;
    const io = (v.project.background orelse return null).io;
    const gpa = v.editor.gpa;
    const due = if (s.here_at) |t| f.time_ms - t >= here_ms else true;
    if (due or !std.mem.eql(u8, s.here_root.items, v.project.root)) {
        s.here_root.clearRetainingCapacity();
        try s.here_root.appendSlice(gpa, v.project.root);
        s.here_at = f.time_ms;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs = std.Io.Dir.cwd().realPathFile(io, v.project.root, &buf) catch null;
        s.here = if (abs) |n| worktree.locate(io, buf[0..n], &s.here_buf) else null;
    }
    f.redrawIn(here_ms);
    const h = s.here orelse return null;
    // What's under way beside it, as git's prompt (#428): "main · REBASING 3/7".
    const op = if (h.op) |o| try std.fmt.allocPrint(f.arena, " \u{00b7} {s}", .{o}) else "";
    if (h.main) |m| return .{
        .text = try std.fmt.allocPrint(f.arena, "{s} (worktree){s}", .{ h.head, op }),
        .description = try std.fmt.allocPrint(f.arena, "{s} {s}{s}, in a linked worktree of {s}", .{ if (h.detached) "Detached at" else "Branch", h.head, op, m }),
        .linked = true,
    };
    return .{ .text = try std.fmt.allocPrint(f.arena, "{s}{s}", .{ h.head, op }), .description = try std.fmt.allocPrint(f.arena, "{s} {s}{s}", .{ if (h.detached) "Detached at" else "Branch", h.head, op }), .linked = false };
}

test "a worktree described: branch, main, current, locked, gone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Branch feat, current, /w/linked", try describe(a, .{ .path = "/w/linked", .branch = "feat" }, true));
    try std.testing.expectEqualStrings("Branch main, main worktree, /w/main", try describe(a, .{ .path = "/w/main", .branch = "main", .main = true }, false));
    try std.testing.expectEqualStrings("Branch g, locked: usb, folder gone, /w/g", try describe(a, .{ .path = "/w/g", .branch = "g", .locked = "usb", .prunable = true }, false));
}
