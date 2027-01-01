// SPDX-License-Identifier: MIT

//! The terminal dock (#93, E41): terminals in a pane under the text, a
//! tab each. Each is a shell on a pty (`terminal/pty.zig`) whose output is
//! read into a screen (`terminal/vt.zig`) and drawn here in the editor's
//! monospace faces, a cell at a time on the grid the faces' "0" makes.
//!
//! - `toggle_terminal` (Ctrl+`) shows the dock and gives the terminal the
//!   keys, a terminal opened if there's none; again hides it and gives
//!   the text the keys back. `new_terminal` (Ctrl+Shift+`) opens another.
//! - The shell is `$SHELL` (else `/bin/sh`) in the folder open (else the
//!   home folder), in the environment language servers get (#150).
//! - Each frame reads what the shells wrote (at most `max_read` each, the
//!   next frame asked for when there's more), answers what they asked,
//!   and writes what was typed. A shell that ends says how in its
//!   terminal; its tab stays until closed. Closing a tab hangs it up.
//! - Keys: text as typed, named keys as xterm sends them
//!   (`terminal/keys.zig`); a key swala binds is swala's, Escape too
//!   (the text gets the keys back). Ctrl+Shift+V pastes (bracketed when
//!   the program asked). The wheel and Shift+PageUp/PageDown scroll
//!   through the scrollback; typing goes back to the bottom.
//! - Selection: a drag selects by cell, a double click by word, a triple
//!   click by line, Shift+click from the last press; libghostty-vt keeps
//!   it on its text through output and scrolling. Let go, it's the
//!   primary selection (a middle click pastes it); Ctrl+Shift+C copies
//!   it. Ctrl+click opens a link (OSC 8, else a plain URL) through the
//!   desktop's OpenURI portal; the pointer is a hand over one.
//! - Read as a document: each line of the screen, the label "Terminal 1:
//!   zsh" (#95 goes further).
//!
//! - Mouse reporting: a program that asks (modes 9, 1000, 1002, 1003, in
//!   any format) is told presses, releases, the wheel and motion, by
//!   libghostty-vt's encoder; Shift keeps a press or the wheel swala's.
//!
//! - Bold and italic cells drawn in synthetic bold and italic.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");

fn menuSrc() std.builtin.SourceLocation {
    return @src();
}
/// The terminal menu's place (#487), so a right press on it is told apart.
const menu_src = menuSrc();
const pty_mod = @import("../terminal/pty.zig");
const conpty = @import("../terminal/conpty.zig");
/// Windows (#671): a terminal's process handle is watched (its exit),
/// and one event for every terminal's reads; Linux: each primary fd.
const on_windows = builtin.os.tag == .windows;
const vt = @import("../terminal/vt.zig");
const keys = @import("../terminal/keys.zig");
const Colors = @import("../terminal/colors.zig").Colors;
const env_probe = @import("../env_probe.zig");
const profiles_mod = @import("../terminal/profiles.zig");
const divider = @import("../divider.zig");
const Profile = profiles_mod.Profile;
const output = @import("../output.zig");
const log = std.log.scoped(.swala);

/// Bytes read from a shell per frame, at most: a program writing without
/// end doesn't hold the window.
pub const max_read = 1 << 20;
/// Bytes typed and not yet taken by the shell, at most.
pub const max_input = 1 << 20;
/// Terminals open at once, at most (zui watches 16 descriptors in all).
pub const max_terms = 8;

/// New output is announced at most once in this many ms, the last lines.
pub const announce_ms = 500;
/// How many of the last lines, and at most how many bytes of them.
const announce_lines = 3;
const announce_max = 400;
/// Output this soon after a key that isn't Enter is its echo.
const echo_ms = 300;

/// One terminal: its shell's pty and its screen, both owned, and freed
/// when `Terminals.close` closes it.
pub const Term = struct {
    pty: pty_mod.Pty,
    screen: *vt.Screen,
    /// "1", "2"…: its number, for its label.
    number: u32,
    /// The shell's name (`zsh`), or its profile's (#311), for its label.
    shell: []const u8,
    /// `shell` is a profile's name: the label has it beside the title.
    profiled: bool = false,
    rows: u16,
    cols: u16,
    /// What was typed and the shell hasn't taken yet.
    input: std.ArrayList(u8) = .empty,
    /// Its fd is watched in zui's `Sources` (the window wakes on output).
    watched: bool = false,
    /// Its watch's failure said (#684 review): once.
    watch_said: bool = false,
    /// It ended and said so.
    ended: bool = false,
    /// Its pty is closed (the shell's side gone).
    closed: bool = false,
    /// Output came that screen readers haven't been told of (#95).
    heard: bool = false,
    /// Output before this time (ms) is typing's echo, not announced.
    echo_until: i64 = 0,
    /// An agent's terminal (#516): its output kept here too.
    capture: ?*Capture = null,
    /// The dock tab it's in (#585): a tab is the run of terminals in
    /// `Terminals.list` with the same `tab`, side by side.
    tab: u32 = 0,
    /// Its share of its tab's width.
    pane: zui.widgets.Pane = .{ .min = 80 },
    /// Where it was drawn last, and its grid's id (`.none` while its
    /// tab isn't shown).
    rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    id: zui.Id = .none,

    fn deinit(t: *Term, gpa: std.mem.Allocator, sources: ?*zui.Sources) void {
        if (t.watched) if (sources) |s| s.unwatchFd(t.pty.waitable());
        // An agent's program killed, not only hung up: one ignoring
        // SIGHUP doesn't outlive its release (#516 review).
        if (t.capture != null) t.pty.kill();
        t.pty.hangup();
        _ = t.pty.reap();
        t.pty.deinit();
        t.screen.destroy();
        t.input.deinit(gpa);
        gpa.free(t.shell);
    }

    /// "1: zsh", or the title the program set.
    pub fn label(t: *Term, buf: []u8) []const u8 {
        const title = t.screen.title();
        // Too long for `buf`: cut at a character, not left empty (#353
        // review).
        var w: std.Io.Writer = .fixed(buf);
        if (t.profiled and title.len > 0)
            w.print("{d}: {s} — {s}", .{ t.number, t.shell, title }) catch {}
        else
            w.print("{d}: {s}", .{ t.number, if (title.len > 0) title else t.shell }) catch {};
        return cutAt(w.buffered());
    }
};

/// Who asked for a program in a terminal (`openRunFor`).
/// `runner`: Run on an entry point (#571).
pub const Owner = enum { debugger, agent, runner };

/// The most an agent's terminal keeps of its output (#516).
pub const max_capture = 1 << 20;

/// An agent's terminal's output as plain text, its last `limit` bytes
/// (escapes out, `output.Plain`), and how it ended: kept until released
/// (`releaseCapture`), its tab closed or not.
pub const Capture = struct {
    id: u32,
    limit: usize,
    text: std.ArrayList(u8) = .empty,
    plain: output.Plain = .{},
    /// Output was dropped from its start for the limit.
    truncated: bool = false,
    /// How it ended; a tab closed before it did: SIGHUP's.
    exit: ?pty_mod.Exit = null,

    fn take(c: *Capture, gpa: std.mem.Allocator, bytes: []const u8) void {
        c.plain.feed(gpa, &c.text, bytes) catch return;
        if (c.text.items.len <= c.limit) return;
        // The oldest dropped, at a character's start.
        var cut = c.text.items.len - c.limit;
        while (cut < c.text.items.len and c.text.items[cut] & 0xc0 == 0x80) cut += 1;
        c.text.replaceRangeAssumeCapacity(0, cut, &.{});
        c.truncated = true;
    }
};

/// `s` without a character cut short at its end.
fn cutAt(s: []const u8) []const u8 {
    var end = s.len;
    var i = s.len;
    // Back to the last character's first byte; drop it if it's whole no more.
    while (i > 0 and s[i - 1] & 0xc0 == 0x80) i -= 1;
    if (i > 0 and s[i - 1] >= 0xc0) {
        const need = std.unicode.utf8ByteSequenceLength(s[i - 1]) catch 1;
        if (s.len - (i - 1) < need) end = i - 1;
    }
    return s[0..end];
}

/// What came of `openRunFor`'s program: its process or why not, and an
/// agent's capture.
pub const Ran = struct { token: u64, pid: ?i32, why: []const u8, capture: ?u32 = null };

/// The dock's terminals, owned: opened by `toggle` and `new_terminal`,
/// pumped each frame, closed by `close` or `deinit`.
pub const Terminals = struct {
    /// Each row's height, a multiple of the font's (#502): the view's
    /// `terminal.line_height`, else `line_height`.
    line_height: f32 = 1,
    gpa: ?std.mem.Allocator = null,
    io: ?std.Io = null,
    list: std.ArrayList(*Term) = .empty,
    active: usize = 0,
    shown: bool = false,
    /// Shells whose tab closed before they ended (one ignoring SIGHUP a
    /// while): reaped by `pump` once they end, never waited for.
    orphans: std.ArrayList(pty_mod.Pid) = .empty,
    /// Windows (#671): the event every terminal's finished read sets
    /// (`conpty.makeEvent`), made at the first spawn; watched once.
    read_event: ?*anyopaque = null,
    event_watched: bool = false,
    /// Its watch failing said once.
    event_said: bool = false,
    /// The environment shells start in, as language servers': set by the
    /// app (`Servers.Spawner`'s).
    env: ?*const env_probe.Env = null,
    config_env: []const env_probe.Var = &.{},
    /// The folder shells start in; null: the home folder.
    root: ?[]const u8 = null,
    /// The profiles offered (#311, `terminal/profiles.zig`'s `offered`)
    /// and the one a new terminal runs (`terminal.default_profile`; null:
    /// `$SHELL`): set by the app.
    profiles: []const Profile = &.{},
    default_profile: ?[]const u8 = null,
    /// The shells `/etc/shells` lists that are there, read once by the
    /// app: the profiles offered while config.json sets none.
    shells: ?std.heap.ArenaAllocator = null,
    shell_profiles: []const Profile = &.{},
    /// The profile picked, by name (#353 review: a reload may reorder
    /// the list before it opens).
    want_profile: ?[]const u8 = null,
    want_profile_buf: [@import("../config.zig").max_profile_name]u8 = undefined,
    /// `failed`'s words when made here.
    failed_buf: [256]u8 = undefined,
    /// A debugger's or an agent's program to run (#327, #516:
    /// `openRunFor`), in its own arena, opened by the next build; what
    /// came of it, for `takeRun`, by who asked.
    want_run: ?struct { token: u64, owner: Owner = .debugger, profile: Profile, arena: std.heap.ArenaAllocator, capture: ?usize = null } = null,
    ran: [3]?Ran = .{ null, null, null },
    /// Agents' terminals' output and exits (#516), by `Capture.id`.
    captures: std.ArrayList(*Capture) = .empty,
    next_capture: u32 = 1,
    /// The colors terminals are drawn in (the theme's, #94).
    colors: ?Colors = null,
    next_number: u32 = 1,
    next_tab: u32 = 1,
    /// A new terminal asked for, opened in the next build (it needs the
    /// grid's size).
    want_new: bool = false,
    /// It splits the shown tab (#585) rather than opening a tab.
    want_split: bool = false,
    /// The split that had the keys last frame (#585), or none: when it
    /// goes (closed, another tab shown) the keys go to the one shown.
    held_id: zui.Id = .none,
    /// `split_terminal`'s keys, for the menu (the frame's).
    split_keys: []const u8 = "",
    /// The terminals' list's selection on the shown tab's own row, not
    /// its split (#585).
    list_on_tab: bool = false,
    /// The next terminal's folder (`openIn`), once.
    next_cwd: [std.fs.max_path_bytes]u8 = undefined,
    next_cwd_len: usize = 0,
    /// The grid takes the keys in the next frame.
    focus_grid: bool = false,
    /// Paste chosen from the menu (#487): the clipboard read by the view,
    /// which waits for it (`View.terminal_paste`).
    menu_paste: bool = false,
    /// What the menu's Copy or Clear did, for the view's toast.
    menu_said: ?[]const u8 = null,
    /// The menu opened by Shift+right click while the program has the
    /// mouse (#487): where, and whether it's up.
    shift_menu: bool = false,
    /// While the program has the mouse, the grid's region for right
    /// presses (zui sends them only to context regions): plain ones the
    /// program's, Shift's the menu.
    right_id: zui.Id = .none,
    shift_menu_at: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
    /// Give the list the keys next frame (one was closed from it).
    focus_list: bool = false,
    /// The text takes the keys back in the next frame.
    give_back: bool = false,
    /// `kill_terminal` (#369): the terminal shown then, by its number,
    /// closed in the next build (where its fd is unwatched) if it's
    /// still there.
    kill_number: ?u32 = null,
    /// The terminals' list, last built (two or more); `.none` else.
    list_id: zui.Id = .none,
    grid_id: zui.Id = .none,
    grid_rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The frame `grid_rect` was laid out in: a drop takes it only then
    /// (#542).
    grid_serial: u64 = 0,
    cell: struct { w: f32, h: f32 } = .{ .w = 8, .h = 16 },
    /// The last press on the grid, for double and triple clicks.
    last_press: ?struct { time: u32, at: vt.Screen.At, count: u8 } = null,
    /// A press held on the grid selects as it moves: from where, by what.
    drag: ?struct { from: vt.Screen.At, unit: vt.Screen.Unit } = null,
    /// A button the program was told went down (mouse reporting): its
    /// release is the program's too, wherever it's let go.
    mouse_held: ?vt.Screen.MouseButton = null,
    /// Where the last selection started, for Shift+click to extend it.
    anchor: ?vt.Screen.At = null,
    /// A link a Ctrl+click asked for, opened by the next build (it has
    /// the frame's portal); what went wrong opening one, for the view.
    open_link: ?[]u8 = null,
    link_failed: ?anyerror = null,
    /// A `file:` link's path, for the view to open in a tab.
    open_file: ?[]u8 = null,
    /// Why the last terminal couldn't open, said once by the view.
    failed: ?[]const u8 = null,
    /// When the cursor last moved or was typed at, and where it was:
    /// its blink starts over then.
    blink_from: ?i64 = null,
    blink_at: u64 = 0,
    /// The frame's time, for `send` (typing's echo).
    now: i64 = 0,
    /// What was last announced (#95), when, and how many times: each
    /// announcement a status node of its own, so screen readers hear it.
    said: [announce_max]u8 = undefined,
    said_len: usize = 0,
    said_at: i64 = std.math.minInt(i32),
    said_count: u32 = 0,
    /// Find in the terminal (#491): zui's find bar over the grid, and the
    /// terminal (by number) its query was last set on.
    find: zui.widgets.Find = .{},
    find_for: ?u32 = null,
    /// Why the bar's query finds nothing that isn't "no matches".
    find_problem: ?[]const u8 = null,
    /// When the count was last worked out: at most once per
    /// `announce_ms` while output comes, so it isn't said on every line.
    find_counted_at: i64 = 0,

    /// Every terminal closed: its shell hung up, fds unwatched, screens
    /// freed.
    pub fn deinit(p: *Terminals, sources: ?*zui.Sources) void {
        if (p.shells) |*a| a.deinit();
        p.shells = null;
        const gpa = p.gpa orelse return;
        for (p.list.items) |t| {
            t.deinit(gpa, sources);
            gpa.destroy(t);
        }
        p.list.deinit(gpa);
        p.find.deinit(gpa);
        if (comptime on_windows) if (p.read_event) |e| {
            if (p.event_watched) if (sources) |s| s.unwatchFd(e);
            conpty.closeEvent(e);
            p.read_event = null;
        };
        // Swala ending: those still running are init's to reap.
        for (p.orphans.items) |pid| _ = pty_mod.Pty.reapPid(pid);
        p.orphans.deinit(gpa);
        if (p.open_link) |l| gpa.free(l);
        if (p.open_file) |l| gpa.free(l);
        if (p.want_run) |*w| w.arena.deinit();
        for (p.captures.items) |c| {
            c.text.deinit(gpa);
            gpa.destroy(c);
        }
        p.captures.deinit(gpa);
        p.* = .{};
    }

    /// `toggle_terminal`: shown and given the keys (a terminal opened if
    /// none is), or hidden and the keys back to the text.
    pub fn toggle(p: *Terminals) void {
        if (p.shown) {
            p.shown = false;
            p.give_back = true;
            return;
        }
        p.shown = true;
        p.focus_grid = true;
        if (p.list.items.len == 0) p.want_new = true;
    }

    /// `new_terminal_with_profile`: another terminal running profile
    /// `i`, shown and given the keys.
    pub fn openProfile(p: *Terminals, i: usize) void {
        if (i >= p.profiles.len) return;
        const name = p.profiles[i].name;
        const n = @min(name.len, p.want_profile_buf.len);
        @memcpy(p.want_profile_buf[0..n], name[0..n]);
        p.want_profile = p.want_profile_buf[0..n];
        p.openNew();
        p.want_split = false;
    }

    /// Another terminal started in `dir` (absolute; #531's Open in
    /// Integrated Terminal), shown and given the keys.
    pub fn openIn(p: *Terminals, dir: []const u8) void {
        if (dir.len > p.next_cwd.len) return p.openNew();
        @memcpy(p.next_cwd[0..dir.len], dir);
        p.next_cwd_len = dir.len;
        p.openNew();
        p.want_split = false;
    }

    /// `new_terminal`: another terminal, shown and given the keys.
    pub fn openNew(p: *Terminals) void {
        p.shown = true;
        p.focus_grid = true;
        p.want_new = true;
        p.want_split = false;
    }

    /// `split_terminal` (#585): another terminal beside the shown one in
    /// its tab, given the keys; with none, the first.
    // ponytail: side by side only; a split starts in the folder, not the
    // shell beside it's cwd (OSC 7 would tell it); the right-click menu
    // opens on the split with the keys only; Ctrl+Shift+5 isn't typeable on
    // AZERTY (the palette is); the session keeps no layout (it keeps no
    // terminals). Each when someone asks.
    pub fn openSplit(p: *Terminals) void {
        p.openNew();
        p.want_split = p.list.items.len > 0;
    }

    /// The terminals of the tab terminal `i` is in: `list[from..to]`.
    pub fn tabRange(p: *const Terminals, i: usize) struct { from: usize, to: usize } {
        const items = p.list.items;
        if (i >= items.len) return .{ .from = i, .to = i };
        var from = i;
        while (from > 0 and items[from - 1].tab == items[i].tab) from -= 1;
        var to = i + 1;
        while (to < items.len and items[to].tab == items[i].tab) to += 1;
        return .{ .from = from, .to = to };
    }

    /// How many tabs there are.
    pub fn tabCount(p: *const Terminals) usize {
        var n: usize = 0;
        for (p.list.items, 0..) |t, i| {
            if (i == 0 or p.list.items[i - 1].tab != t.tab) n += 1;
        }
        return n;
    }

    /// Split `i` given the keys: the grid's id and rect become its; a
    /// selection by press starts over there.
    pub fn focusSplit(p: *Terminals, i: usize) void {
        if (i >= p.list.items.len or i == p.active) return;
        // A button the program in the split left still holds: let go
        // there, not in the one taking the keys (#593 review).
        // ponytail: at the split's top left cell, where the press was
        // isn't kept.
        if (p.mouse_held) |b| if (p.current()) |old| {
            var buf: [64]u8 = undefined;
            const out = old.screen.mouse(.release, b, 0, 0, .{}, p.cell.w, p.cell.h, false, &buf);
            if (out.len > 0) p.sendRaw(old, out);
        };
        p.active = i;
        p.list_on_tab = false;
        const t = p.list.items[i];
        if (t.id != .none) {
            p.grid_id = t.id;
            p.grid_rect = t.rect;
        }
        p.anchor = null;
        p.last_press = null;
        p.drag = null;
        p.mouse_held = null;
    }

    /// The next split of the shown tab (or the previous), wrapping; false
    /// when it has one.
    pub fn stepSplit(p: *Terminals, back: bool) bool {
        const r = p.tabRange(p.active);
        const n = r.to - r.from;
        if (n < 2) return false;
        const at = p.active - r.from;
        p.focusSplit(r.from + (if (back) at + n - 1 else at + 1) % n);
        return true;
    }

    fn splitOf_(p: *const Terminals, t: *const Term, r: anytype) SplitOf {
        var i: usize = 0;
        for (p.list.items[r.from..r.to], 0..) |x, j| if (x == t) {
            i = j;
        };
        return .{ .tab = p.list.items[r.from].number, .i = i, .n = r.to - r.from };
    }

    /// The split whose grid is `id`, among those shown.
    pub fn splitOf(p: *const Terminals, id: zui.Id) ?usize {
        if (id == .none) return null;
        for (p.list.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    /// A debugger's `runInTerminal` (#327): `profile` (its program, args,
    /// env, folder; `name` the tab's title) run in a new terminal, the
    /// dock shown without taking the keys. Copied; what came of it read
    /// back by `takeRun`. One waiting at a time: a newer one wins and the
    /// older is answered as not started.
    pub fn openRun(p: *Terminals, token: u64, profile: Profile) error{OutOfMemory}!void {
        return p.openRunFor(.debugger, token, profile, null);
    }

    /// `openRun` for `owner`; `capture`: an agent's terminal (#516), its
    /// output's last `capture` bytes kept (at most `max_capture`).
    pub fn openRunFor(p: *Terminals, owner: Owner, token: u64, profile: Profile, capture: ?usize) error{OutOfMemory}!void {
        const gpa = p.gpa orelse return error.OutOfMemory;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const args = try a.alloc([]const u8, profile.args.len);
        for (profile.args, args) |x, *o| o.* = try a.dupe(u8, x);
        const env = try a.alloc(env_probe.Var, profile.env.len);
        for (profile.env, env) |x, *o| o.* = .{ .name = try a.dupe(u8, x.name), .value = if (x.value) |v| try a.dupe(u8, v) else null };
        const owned: Profile = .{
            .name = try a.dupe(u8, profile.name),
            .path = try a.dupe(u8, profile.path),
            .args = args,
            .env = env,
            .cwd = if (profile.cwd) |c| try a.dupe(u8, c) else null,
        };
        if (p.want_run) |*old| {
            p.ran[@backingInt(old.owner)] = .{ .token = old.token, .pid = null, .why = "another program was started in its place" };
            old.arena.deinit();
        }
        p.want_run = .{ .token = token, .owner = owner, .profile = owned, .arena = arena, .capture = if (capture) |c| @min(c, max_capture) else null };
        p.shown = true;
        p.want_new = true;
    }

    /// What came of `openRun`'s program: its process, or why not.
    /// The program asked for, not started yet, dropped unless it's
    /// `waiting` (its session's request still): a session ended, timed
    /// out or a folder switched runs nothing later.
    pub fn keepRun(p: *Terminals, owner: Owner, waiting: ?u64) void {
        const w_ = p.want_run orelse return;
        if (w_.owner != owner or waiting == w_.token) return;
        w_.arena.deinit();
        p.want_run = null;
        // Nor the tab or the dock it opened.
        p.want_new = false;
        if (p.list.items.len == 0) p.shown = false;
    }

    pub fn takeRun(p: *Terminals, owner: Owner) ?Ran {
        const r = p.ran[@backingInt(owner)];
        p.ran[@backingInt(owner)] = null;
        return r;
    }

    /// An agent's terminal's capture, by id.
    pub fn captureOf(p: *Terminals, id: u32) ?*Capture {
        for (p.captures.items) |c| if (c.id == id) return c;
        return null;
    }

    fn termOf(p: *Terminals, c: *const Capture) ?usize {
        for (p.list.items, 0..) |t, i| if (t.capture == c) return i;
        return null;
    }

    /// An agent's `terminal/kill`: its program killed (its process
    /// group), the terminal kept.
    pub fn killCapture(p: *Terminals, id: u32) void {
        const c = p.captureOf(id) orelse return;
        if (p.termOf(c)) |i| p.list.items[i].pty.kill();
    }

    /// An agent's `terminal/release`: its tab closed (its program hung
    /// up), its capture freed.
    pub fn releaseCapture(p: *Terminals, id: u32, sources: ?*zui.Sources) void {
        const gpa = p.gpa orelse return;
        const c = p.captureOf(id) orelse return;
        if (p.termOf(c)) |i| p.close(i, sources);
        for (p.captures.items, 0..) |x, i| if (x == c) {
            _ = p.captures.orderedRemove(i);
            break;
        };
        c.text.deinit(gpa);
        gpa.destroy(c);
    }

    /// A capture let go of, its tab kept open (#573: a test run's output
    /// read once it ended).
    pub fn dropCapture(p: *Terminals, id: u32) void {
        const gpa = p.gpa orelse return;
        const c = p.captureOf(id) orelse return;
        if (p.termOf(c)) |i| p.list.items[i].capture = null;
        for (p.captures.items, 0..) |x, i| if (x == c) {
            _ = p.captures.orderedRemove(i);
            break;
        };
        c.text.deinit(gpa);
        gpa.destroy(c);
    }

    /// An agent's terminal shown in the dock, if its tab is open.
    pub fn showCapture(p: *Terminals, id: u32) bool {
        const c = p.captureOf(id) orelse return false;
        const i = p.termOf(c) orelse return false;
        p.active = i;
        p.shown = true;
        return true;
    }

    fn spawn(p: *Terminals, rows: u16, cols: u16) !void {
        const gpa = p.gpa.?;
        const io = p.io.?;
        // A folder asked for (`openIn`), taken whatever happens next.
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const asked_len = p.next_cwd_len;
        p.next_cwd_len = 0;
        @memcpy(cwd_buf[0..asked_len], p.next_cwd[0..asked_len]);
        const asked_cwd: ?[]const u8 = if (asked_len > 0) cwd_buf[0..asked_len] else null;
        // The profile picked, taken whatever happens next: a later
        // new_terminal opens the default (#353 review).
        var picked = p.want_profile;
        p.want_profile = null;
        // A debugger's program (#327): its own profile, its outcome kept.
        var run = p.want_run;
        p.want_run = null;
        // A split (#585): beside the shown one, running its profile when
        // it ran one offered (else the default; never a run's program).
        const split = p.want_split and run == null and p.active < p.list.items.len;
        p.want_split = false;
        if (split and picked == null) {
            const t = p.list.items[p.active];
            // The offered profile's own name, however long (#593 review).
            if (t.profiled and t.capture == null) for (p.profiles) |x| if (std.mem.eql(u8, x.name, t.shell)) {
                picked = x.name;
                break;
            };
        }
        defer if (run) |*w| {
            const r = &p.ran[@backingInt(w.owner)];
            if (r.* == null or r.*.?.token != w.token) r.* = .{ .token = w.token, .pid = null, .why = p.failed orelse "the terminal couldn't start it" };
            w.arena.deinit();
        };
        if (run != null) p.failed = null;
        if (p.list.items.len >= max_terms) {
            p.failed = "At most 8 terminals are open at once.";
            return;
        }
        var env = if (p.env) |e| try e.merged(gpa, p.root, p.config_env) else std.process.Environ.Map.init(gpa);
        defer env.deinit();
        // The profile picked, else the default one, else $SHELL (#311);
        // one gone since it was picked said, nothing run.
        const wanted = picked orelse p.default_profile;
        const prof: ?*const Profile = if (run) |*w| &w.profile else if (wanted) |name| for (p.profiles) |*x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else {
            p.failed = if (picked != null)
                std.fmt.bufPrint(&p.failed_buf, "The terminal profile {s} is gone; no terminal opened.", .{name}) catch "No such terminal profile."
            else
                std.fmt.bufPrint(&p.failed_buf, "No terminal profile is named {s} (terminal.default_profile); no terminal opened.", .{name}) catch "No such terminal profile.";
            return;
        } else null;
        var prog_buf: [std.fs.max_path_bytes]u8 = undefined;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        if (prof) |x| {
            for (x.env) |v| if (v.value) |val| try env.put(v.name, val) else {
                _ = env.orderedRemove(v.name);
            };
            const prog = profiles_mod.program(&prog_buf, io, &env, x) orelse {
                // Not the default shell in its place: said, nothing run.
                p.failed = if (run) |w|
                    std.fmt.bufPrint(&p.failed_buf, "The {s} asked to run {s}, which isn't there.", .{ @tagName(w.owner), x.path }) catch "The program asked for isn't there."
                else
                    std.fmt.bufPrint(&p.failed_buf, "The terminal profile {s} runs {s}, which isn't there; no terminal opened.", .{ x.name, x.path }) catch "A terminal profile's program isn't there.";
                return;
            };
            try argv.append(gpa, prog);
            try argv.appendSlice(gpa, x.args);
        } else if (on_windows) {
            try argv.append(gpa, profiles_mod.windowsShell(&prog_buf, io, &env) orelse {
                p.failed = "No shell found: PowerShell, Windows PowerShell and Command Prompt aren't there; add one to terminal.profiles. No terminal opened.";
                return;
            });
        } else try argv.append(gpa, pty_mod.shell(&env));
        const sh = argv.items[0];
        // The folder asked for first (#556 review): Open in Terminal's
        // is the point of it; a run's comes in its own profile.
        const cwd = asked_cwd orelse (if (prof) |x| x.cwd else null) orelse p.root orelse (if (on_windows) env.get("USERPROFILE") else null) orelse env.get("HOME");
        const colors = p.colors orelse @import("../terminal/colors.zig").forUi(&zui.Theme.dark);
        const screen = try vt.Screen.create(gpa, io, rows, cols, colors);
        errdefer screen.destroy();
        // Windows: the default shell named as its profile is.
        const name = try gpa.dupe(u8, if (prof) |x| x.name else if (on_windows) profiles_mod.windowsName(sh) else std.fs.path.basename(sh));
        errdefer gpa.free(name);
        const t = try gpa.create(Term);
        errdefer gpa.destroy(t);
        try p.list.ensureUnusedCapacity(gpa, 1);
        if (on_windows and p.read_event == null) p.read_event = conpty.makeEvent();
        // No event, no output heard while the window sleeps: not opened
        // (#684 review).
        if (on_windows and p.read_event == null) {
            log.warn("{s}: no terminal: no event for its output", .{sh});
            p.failed = "The terminal couldn't start its shell.";
            gpa.free(name);
            gpa.destroy(t);
            screen.destroy();
            return;
        }
        const pt = pty_mod.Pty.spawn(gpa, .{ .argv = argv.items, .env = &env, .cwd = cwd, .size = .{ .rows = rows, .cols = cols }, .event = p.read_event, .end_with_job = run != null }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s}: no terminal: {t}", .{ sh, e });
                p.failed = if (e == error.Script)
                    std.fmt.bufPrint(&p.failed_buf, "{s} is a .bat or .cmd file, which can't run on its own: run cmd.exe with /c and the file. No terminal opened.", .{sh}) catch "A .bat or .cmd file can't run on its own: run cmd.exe with /c and the file."
                else if (e == error.Unsupported and on_windows)
                    "The terminal needs Windows 10 version 1809 or later."
                else if (builtin.os.tag != .linux and !on_windows)
                    "The terminal isn't " ++ @import("../lsp/Servers.zig").not_here ++ " yet."
                else
                    "The terminal couldn't start its shell.";
                gpa.free(name);
                gpa.destroy(t);
                screen.destroy();
                return;
            },
        };
        t.* = .{ .pty = pt, .screen = screen, .number = p.next_number, .shell = name, .profiled = prof != null, .rows = rows, .cols = cols };
        p.next_number += 1;
        if (split) {
            // Half of the one split.
            const was = p.list.items[p.active];
            t.tab = was.tab;
            was.pane.size /= 2;
            t.pane.size = was.pane.size;
        } else {
            t.tab = p.next_tab;
            p.next_tab += 1;
        }
        // An agent's: its output kept (#516).
        var capture: ?u32 = null;
        if (run) |w| if (w.capture) |limit| {
            const c = gpa.create(Capture) catch |e| {
                t.deinit(gpa, null);
                gpa.destroy(t);
                return e;
            };
            c.* = .{ .id = p.next_capture, .limit = limit };
            p.captures.append(gpa, c) catch |e| {
                gpa.destroy(c);
                t.deinit(gpa, null);
                gpa.destroy(t);
                return e;
            };
            p.next_capture += 1;
            t.capture = c;
            capture = c.id;
        };
        if (run) |w| p.ran[@backingInt(w.owner)] = .{ .token = w.token, .pid = pt.pid, .why = "", .capture = capture };
        // An agent's tab goes last and isn't made the one shown: what the
        // person types stays with the terminal they were using (#516
        // review); Show Terminal shows it.
        if (capture != null and p.list.items.len > 0) {
            p.list.appendAssumeCapacity(t);
        } else {
            // A split right of the shown one; a tab after the shown tab's
            // last split (#585: never inside a split tab).
            const at = if (split) p.active + 1 else if (p.active < p.list.items.len) p.tabRange(p.active).to else p.list.items.len;
            p.list.insertAssumeCapacity(at, t);
            p.focusSplit(at);
        }
        if (p.list.items.len == 1) p.active = 0;
    }

    /// Closes terminal `i`: its shell hung up.
    pub fn close(p: *Terminals, i: usize, sources: ?*zui.Sources) void {
        const gpa = p.gpa orelse return;
        if (i >= p.list.items.len) return;
        // A split's room to its neighbour in its tab, the left one first,
        // which takes the keys if it had them (#585).
        const r = p.tabRange(i);
        const neighbour: ?usize = if (r.to - r.from < 2) null else if (i > r.from) i - 1 else i + 1;
        if (neighbour) |n| p.list.items[n].pane.size += p.list.items[i].pane.size;
        const t = p.list.orderedRemove(i);
        const pid = t.pty.pid;
        // An agent's, closed before it ended: hung up, as it is.
        if (t.capture) |c| if (c.exit == null) {
            c.exit = .{ .signal = 1 };
        };
        t.deinit(gpa, sources);
        // Not ended yet: reaped later, by `pump`.
        if (!pty_mod.Pty.reapPid(pid)) p.orphans.append(gpa, pid) catch log.warn("terminal: shell {d} left unreaped", .{pid});
        gpa.destroy(t);
        if (neighbour) |n| {
            const at = if (n > i) n - 1 else n;
            if (p.active == i) {
                p.active = at;
                p.focus_grid = true;
            } else if (p.active > i) p.active -= 1;
        } else p.active = zui.widgets.tabAfterClose(p.active, i, p.list.items.len + 1);
        if (p.list.items.len == 0) {
            p.shown = false;
            p.give_back = true;
        }
    }

    /// The theme changed: every terminal in its colors.
    pub fn setColors(p: *Terminals, colors: Colors) void {
        p.colors = colors;
        for (p.list.items) |t| t.screen.setColors(colors) catch {};
    }

    /// Reads what each shell wrote, answers it, writes what was typed,
    /// says how one ended. Run every frame, shown or not.
    pub fn pump(p: *Terminals, f: *zui.Ui.Frame) void {
        if (p.gpa == null) return;
        p.now = f.time_ms;
        var k: usize = 0;
        while (k < p.orphans.items.len) {
            if (pty_mod.Pty.reapPid(p.orphans.items[k])) _ = p.orphans.swapRemove(k) else k += 1;
        }
        if (p.orphans.items.len > 0) f.redrawIn(100);
        if (comptime on_windows) if (p.read_event) |e| {
            // Cleared before the reads it tells of are looked at.
            conpty.resetEvent(e);
            if (!p.event_watched) if (f.sources) |s| {
                // Tried each frame until it's watched (zui's watches full
                // now may not be later); meanwhile looked at every 50 ms
                // (#684 review).
                if (s.watchFd(e, .{ .readable = true })) |_| {
                    p.event_watched = true;
                } else |err| {
                    if (!p.event_said) log.warn("terminals: output not watched: {t}", .{err});
                    p.event_said = true;
                }
            };
            if (!p.event_watched and p.list.items.len > 0) f.redrawIn(50);
        };
        var buf: [64 * 1024]u8 = undefined;
        for (p.list.items) |t| {
            // Linux the primary fd until it's closed; Windows the process
            // until it has ended (a signalled handle wakes every turn).
            // Linux the primary fd until it's closed; Windows the process
            // until it has ended (a signalled handle wakes every turn: the
            // end then waits on `settling`'s redraws, not the watch).
            const live = if (on_windows) !t.ended and !t.pty.settling() else !t.closed;
            if (!t.watched and live) if (f.sources) |s| {
                // Watched once it takes; until then tried each frame and
                // the window woken to look (#684 review), said once.
                if (s.watchFd(t.pty.waitable(), .{ .readable = true })) {
                    t.watched = true;
                } else |e| {
                    if (!t.watch_said) log.warn("terminal {d}: output not watched: {t}", .{ t.number, e });
                    t.watch_said = true;
                    f.redrawIn(50);
                }
            };
            if (on_windows and t.watched and !live) {
                if (f.sources) |s| s.unwatchFd(t.pty.waitable());
                t.watched = false;
            }
            var got: usize = 0;
            while (!t.closed and got < max_read) {
                const n = t.pty.read(&buf) catch {
                    t.closed = true;
                    if (!on_windows) {
                        if (t.watched) if (f.sources) |s| s.unwatchFd(t.pty.waitable());
                        t.watched = false;
                    }
                    break;
                };
                if (n == 0) break;
                got += n;
                t.screen.feed(buf[0..n]);
                if (t.capture) |c| c.take(p.gpa.?, buf[0..n]);
            }
            if (got >= max_read) f.redrawIn(0);
            if (got > 0 and p.now >= t.echo_until) t.heard = true;
            const replies = t.screen.replies();
            if (replies.len > 0 and !t.closed) {
                t.screen.written(t.pty.write(replies));
                // Not all taken (the pty full): again soon, as typed
                // input is; a program waiting on a reply writes nothing
                // that would wake the window.
                if (t.screen.replies().len > 0) f.redrawIn(16);
            }
            if (t.input.items.len > 0 and !t.closed) {
                const n = t.pty.write(t.input.items);
                t.input.replaceRangeAssumeCapacity(0, n, &.{});
                if (t.input.items.len > 0) f.redrawIn(16);
            }
            if (!t.ended) if (t.pty.reap()) |e| {
                t.ended = true;
                if (t.capture) |c| c.exit = e;
                var b: [96]u8 = undefined;
                const said = switch (e) {
                    // Windows' NTSTATUS codes read better in hex too.
                    .code => |c| if (c > 255)
                        std.fmt.bufPrint(&b, "\r\n[Process exited with code {d} (0x{X:0>8})]\r\nPress Enter to close.\r\n", .{ c, c })
                    else
                        std.fmt.bufPrint(&b, "\r\n[Process exited with code {d}]\r\nPress Enter to close.\r\n", .{c}),
                    .signal => |s| std.fmt.bufPrint(&b, "\r\n[Process ended by signal {d}]\r\nPress Enter to close.\r\n", .{s}),
                } catch unreachable;
                t.screen.feed(said);
                if (on_windows) {
                    if (t.watched) if (f.sources) |s| s.unwatchFd(t.pty.waitable());
                    t.watched = false;
                }
            };
            // A shell gone but not reaped yet: look again soon.
            if (t.closed and !t.ended) f.redrawIn(50);
            // Windows: its end waits on output settling.
            if (t.pty.settling()) f.redrawIn(20);
        }
        // Windows: starting a read clears the event every terminal's
        // reads share, so one that finished while another started is
        // looked for here, after the last read began.
        if (on_windows) for (p.list.items) |t| if (t.pty.hasOutput()) {
            f.redrawIn(0);
            break;
        };
    }

    /// `bytes` for the shown terminal's shell, the view back at the
    /// bottom.
    pub fn send(p: *Terminals, bytes: []const u8) void {
        _ = p.sendTerm(p.current() orelse return, bytes);
    }

    /// The terminal numbered `n` (`Term.number`, never reused), if open.
    pub fn byNumber(p: *Terminals, n: u32) ?*Term {
        for (p.list.items) |t| if (t.number == n) return t;
        return null;
    }

    /// The number of the terminal running process `pid`, if open.
    pub fn numberOfPid(p: *Terminals, pid: i32) ?u32 {
        for (p.list.items) |t| if (t.pty.pid == pid) return t.number;
        return null;
    }

    /// `bytes` for terminal `n`'s program (#572: Run Selection's REPL);
    /// false when it's gone or ended, or its input is full.
    pub fn sendTo(p: *Terminals, n: u32, bytes: []const u8) bool {
        return p.sendTerm(p.byNumber(n) orelse return false, bytes);
    }

    fn sendTerm(p: *Terminals, t: *Term, bytes: []const u8) bool {
        if (t.ended) return false;
        if (t.input.items.len + bytes.len > max_input) return false;
        t.input.appendSlice(p.gpa.?, bytes) catch return false;
        t.screen.scrollToBottom();
        // What a command line echoes isn't announced; what Enter brings is.
        t.echo_until = if (std.mem.indexOfAny(u8, bytes, "\r\n") != null) 0 else p.now + echo_ms;
        return true;
    }

    /// The next terminal (or the previous), wrapping.
    /// By tab (#585), to its first split.
    /// ponytail: not the split used last in that tab.
    pub fn cycle(p: *Terminals, back: bool) void {
        const n = p.list.items.len;
        if (n == 0 or p.active >= n) return;
        const r = p.tabRange(p.active);
        const to = if (back) p.tabRange(if (r.from == 0) n - 1 else r.from - 1).from else if (r.to == n) 0 else r.to;
        // The old tab's grids aren't there any more: what comes for them
        // until the next build is the new tab's, which takes the keys.
        for (p.list.items) |x| x.id = .none;
        p.focusSplit(to);
        p.focus_grid = true;
    }

    /// A key pressed on the grid; whether it sent anything. Enter on a
    /// terminal whose shell ended closes it.
    pub fn key(p: *Terminals, k: zui.Key, mods: zui.Mods, sources: ?*zui.Sources) bool {
        const t = p.current() orelse return false;
        if (t.ended and k == .enter and !mods.ctrl and !mods.alt and !mods.shift) {
            p.close(p.active, sources);
            return true;
        }
        if (mods.shift and !mods.ctrl and (k == .page_up or k == .page_down)) {
            t.screen.scroll(if (k == .page_up) -@as(isize, t.rows -| 1) else t.rows -| 1);
            return true;
        }
        var b: [16]u8 = undefined;
        const bytes = keys.encode(k, mods, t.screen.applicationCursor(), &b) orelse return false;
        p.send(bytes);
        return true;
    }

    /// Text pasted into the shown terminal, whole or not at all: wrapped
    /// when the program asked for bracketed paste, with every ESC taken
    /// out of it (as xterm does) so no part of it can end the paste and
    /// run as typed.
    pub fn paste(p: *Terminals, text: []const u8) void {
        const t = p.current() orelse return;
        if (!t.screen.bracketedPaste()) return p.send(text);
        const gpa = p.gpa.?;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        buf.ensureTotalCapacity(gpa, text.len + 12) catch return;
        buf.appendSliceAssumeCapacity("\x1b[200~");
        for (text) |b| if (b != 0x1b) buf.appendAssumeCapacity(b);
        buf.appendSliceAssumeCapacity("\x1b[201~");
        p.send(buf.items);
    }

    /// The wheel over the grid: `steps` lines (down positive).
    pub fn wheel(p: *Terminals, steps: f32) void {
        const t = p.current() orelse return;
        t.screen.scroll(@intFromFloat(@round(steps * 3)));
    }

    /// The cell under a point of the grid, clamped onto it.
    fn cellAt(p: *const Terminals, t: *const Term, x: f32, y: f32) vt.Screen.At {
        const col = @floor((x - p.grid_rect.x) / p.cell.w);
        const row = @floor((y - p.grid_rect.y) / p.cell.h);
        return .{
            .row = @intFromFloat(std.math.clamp(row, 0, @as(f32, @floatFromInt(t.rows -| 1)))),
            .col = @intFromFloat(std.math.clamp(col, 0, @as(f32, @floatFromInt(t.cols -| 1)))),
        };
    }

    /// A left press on the grid at (`x`, `y`): Ctrl opens the link there;
    /// else one press starts a selection by cell, two by word, three by
    /// line (within `double_ms` of the last, on its cell); Shift selects
    /// from where the last press started.
    pub fn press(p: *Terminals, x: f32, y: f32, time: u32, mods: zui.Mods, double_ms: u32) void {
        const t = p.current() orelse return;
        const at = p.cellAt(t, x, y);
        if (mods.ctrl) {
            var buf: [4096]u8 = undefined;
            const link = t.screen.linkAt(at, &buf) orelse return;
            const gpa = p.gpa orelse return;
            if (p.open_link) |old| gpa.free(old);
            p.open_link = gpa.dupe(u8, link) catch null;
            return;
        }
        const count: u8 = if (p.last_press) |l|
            (if (std.meta.eql(l.at, at) and time -% l.time <= double_ms) l.count % 3 + 1 else 1)
        else
            1;
        p.last_press = .{ .time = time, .at = at, .count = count };
        const unit: vt.Screen.Unit = switch (count) {
            1 => .cell,
            2 => .word,
            else => .line,
        };
        if (mods.shift) if (p.anchor) |from| {
            t.screen.select(from, at, .cell);
            p.drag = .{ .from = from, .unit = .cell };
            return;
        };
        p.anchor = at;
        p.drag = .{ .from = at, .unit = unit };
        if (unit == .cell) t.screen.clearSelection() else t.screen.select(at, at, unit);
    }

    /// The press let go: the selection made is the primary selection
    /// (pasted by a middle click elsewhere), as in any X or Wayland
    /// terminal.
    pub fn release(p: *Terminals, f: *zui.Ui.Frame) !void {
        if (p.drag == null) return;
        p.drag = null;
        const t = p.current() orelse return;
        if (try t.screen.selectionText(f.arena)) |text| _ = try f.copyPrimary(text);
    }

    /// Ctrl+Shift+C: the selection to the clipboard; false with none.
    /// Opens find over the grid at the frame's event `k` (#491), the
    /// query the selection when it's one line; the field takes the keys.
    pub fn showFind(p: *Terminals, f: *zui.Ui.Frame, k: usize) !void {
        const gpa = p.gpa orelse return;
        try zui.widgets.findBarShow(f, findSrc(), find_options, &p.find, false, k);
        if (p.current()) |t| if (try t.screen.selectionText(gpa)) |text| {
            defer gpa.free(text);
            if (text.len <= vt.max_query and std.mem.indexOfScalar(u8, text, '\n') == null) {
                p.find.query.clearRetainingCapacity();
                try p.find.query.appendSlice(gpa, text);
                // The query shows it; left drawn it'd read as a match.
                t.screen.clearSelection();
            }
        };
        // The screen it was on stops; set on the shown one when built.
        p.stopFind();
    }

    /// Whether widget `id` is part of the terminal's find bar.
    pub fn findOwns(p: *const Terminals, f: *const zui.Ui.Frame, id: zui.Id) bool {
        _ = p;
        return zui.widgets.findBarOwns(f, findSrc(), find_options, id) != null;
    }

    /// The query on terminal `t`'s screen as the bar has it; regex isn't
    /// there yet (libghostty-vt's search is literal).
    fn setFind(p: *Terminals, t: *Term) void {
        if (p.find_for != t.number) p.stopFind();
        p.find_for = t.number;
        p.find_problem = null;
        if (p.find.regex) return t.screen.findClear();
        t.screen.findSet(p.find.query.items, .{ .case = p.find.match_case, .word = p.find.whole_word }) catch |err| {
            t.screen.findClear();
            p.find_problem = if (err == error.QueryTooLong) "Query too long" else "Out of memory";
        };
    }

    /// The terminal find was on stops finding (another shown, or the bar
    /// closed): nothing of it left drawn.
    fn stopFind(p: *Terminals) void {
        const n = p.find_for orelse return;
        for (p.list.items) |t| if (t.number == n) t.screen.findClear();
        p.find_for = null;
    }

    /// Before the grid is drawn: the search takes in this frame's output,
    /// resize and scroll, so what's drawn is the screen as it is; true
    /// once caught up.
    fn updateFind(p: *Terminals, f: *zui.Ui.Frame, t: *Term) bool {
        if (!p.find.revealed) return true;
        if (p.find_for != t.number) p.setFind(t);
        const due = f.time_ms - p.find_counted_at >= announce_ms;
        if (due) p.find_counted_at = f.time_ms;
        const done = t.screen.findUpdate(find_budget, due);
        if (!done) f.redrawIn(16) else if (t.screen.find_stale) {
            // Matches changed since the count: counted at the next due time.
            const since = f.time_ms - p.find_counted_at;
            f.redrawIn(@intCast(@max(0, announce_ms - since)));
        }
        return done;
    }

    /// The bar over the grid's right part, built after the grid so it's
    /// on top; what it's asked done on `t`'s screen (`done`: the search
    /// caught up, `updateFind`).
    fn buildFind(p: *Terminals, f: *zui.Ui.Frame, t: *Term, grid: zui.DrawList.Rect, done: bool) !void {
        const gpa = p.gpa orelse return;
        if (!p.find.revealed) {
            p.stopFind();
            return;
        }
        var opts = find_options;
        const n = t.screen.findCount();
        // Past `max_checked` it's "at least N", as a search under way.
        opts.count = .{ .total = n.total, .current = if (n.current) |c| c - 1 else null, .searching = (t.screen.find != null and !done) or n.more };
        if (p.find.regex) opts.problem = "Regex isn't available in the terminal yet" else if (p.find_problem) |why| opts.problem = why;
        const w = @min(grid.w, @round(480 * f.scale));
        const r = try zui.widgets.findBar(f, findSrc(), .{ .x = grid.x + grid.w - w, .y = grid.y, .w = w, .h = grid.h }, gpa, &p.find, opts);
        var stepped = false;
        for (r.changes) |c| switch (c) {
            .query, .options => {
                p.setFind(t);
                p.find_counted_at = 0;
            },
            .next => stepped = try t.screen.findStep(true) or stepped,
            .previous => stepped = try t.screen.findStep(false) or stepped,
            .closed => p.stopFind(),
            else => {},
        };
        // A match stepped to under the bar: the view moved down past it
        // (ponytail: at the scrollback's top it can't, and stays under).
        if (stepped) if (t.screen.findRow()) |row| {
            const covered: isize = @intFromFloat(@ceil(r.height / p.cell.h));
            if (row < covered) t.screen.scroll(-(covered - row));
        };
        if (r.changes.len > 0) f.redrawIn(0);
    }

    /// Shift+right click at (`x`, `y`) while the program has the mouse
    /// or a full-screen program shows (#487): the menu there, the grid
    /// given the keys (the menu hands them back when it closes).
    pub fn openShiftMenu(p: *Terminals, f: *zui.Ui.Frame, x: f32, y: f32) void {
        const t = p.current() orelse return;
        if (!t.screen.mouseWanted() and !t.screen.altScreen()) return;
        p.shift_menu = true;
        p.shift_menu_at = .{ .x = x, .y = y, .w = 1, .h = 1 };
        f.focus(p.grid_id);
    }

    /// The selection copied: where it went (zui's `Copied`), null with
    /// nothing selected.
    pub fn copy(p: *Terminals, f: *zui.Ui.Frame) !?zui.Ui.Clipboard.Copied {
        const t = p.current() orelse return null;
        const text = try t.screen.selectionText(f.arena) orelse return null;
        return try f.copy(text);
    }

    /// A mouse event at (`x`, `y`) for the program, when it asked for
    /// the mouse (htop, vim, tmux): whether it was its (sent, or one it
    /// doesn't want told). Shift keeps presses and the wheel swala's
    /// (select, scroll back), as in xterm; a release of a button the
    /// program has is always its.
    pub fn report(p: *Terminals, action: vt.Screen.MouseAction, button: ?vt.Screen.MouseButton, x: f32, y: f32, mods: zui.Mods) bool {
        const t = p.current() orelse return false;
        if (action == .release) {
            if (p.mouse_held == null) return false;
        } else if (!t.screen.mouseWanted() or (mods.shift and action == .press)) return false;
        const held = switch (action) {
            .press => button != null and button != .wheel_up and button != .wheel_down,
            .release => false,
            .motion => p.mouse_held != null,
        };
        var buf: [64]u8 = undefined;
        const out = t.screen.mouse(action, if (action == .motion) p.mouse_held else button, x - p.grid_rect.x, y - p.grid_rect.y, mods, p.cell.w, p.cell.h, held, &buf);
        switch (action) {
            .press => if (held) {
                p.mouse_held = button;
            },
            .release => p.mouse_held = null,
            .motion => {},
        }
        if (out.len > 0) p.sendRaw(t, out);
        return true;
    }

    /// Bytes for the shell that aren't typing: the view stays where it is.
    fn sendRaw(p: *Terminals, t: *Term, bytes: []const u8) void {
        if (t.ended or t.input.items.len + bytes.len > max_input) return;
        t.input.appendSlice(p.gpa.?, bytes) catch return;
    }

    /// The terminal shown; null when none is. Valid until the next
    /// `close`, `deinit` or a terminal opened (the list moves).
    pub fn current(p: *Terminals) ?*Term {
        if (p.active >= p.list.items.len) return null;
        return p.list.items[p.active];
    }

    /// The dock over `rect`: its tabs, a button for a new terminal and
    /// one to hide the dock, and the shown terminal.
    /// The terminals listed (#369): a row each, the shown one selected,
    /// a close button on each; Delete closes the selected one.
    fn buildList(p: *Terminals, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
        const ch = zui.widgets.controlHeight(f);
        // A row per tab; a split tab's under it a row per split (#585).
        // ponytail: split rows always shown, the tab's row not folding.
        const Row = struct { term: usize, root: bool, splits: usize };
        var rows: [2 * max_terms]Row = undefined;
        var n: usize = 0;
        var sel: usize = 0;
        var i: usize = 0;
        while (i < p.list.items.len) {
            const r = p.tabRange(i);
            const k = r.to - r.from;
            rows[n] = .{ .term = r.from, .root = true, .splits = k };
            const here = p.active >= r.from and p.active < r.to;
            if (here and (k < 2 or p.list_on_tab)) sel = n;
            n += 1;
            if (k >= 2) for (r.from..r.to) |j| {
                rows[n] = .{ .term = j, .root = false, .splits = k };
                if (p.active == j and !p.list_on_tab) sel = n;
                n += 1;
            };
            i = r.to;
        }
        var names: [2 * max_terms][96]u8 = undefined;
        const was = sel;
        var l = try zui.widgets.beginList(f, @src(), rect, n, &sel, .{ .label = "Terminals", .tree = true });
        p.list_id = l.id;
        if (p.focus_list) {
            p.focus_list = false;
            f.focus(l.id);
        }
        var close_at: ?Row = null;
        while (try l.next()) |r| {
            const row = rows[r.index];
            const t = p.list.items[row.term];
            var nb: [64]u8 = undefined;
            const label_ = if (row.root and row.splits >= 2)
                std.fmt.bufPrint(&names[r.index], "{s} ({d} splits)", .{ t.label(&nb), row.splits }) catch t.label(&names[r.index])
            else
                t.label(&names[r.index]);
            // ponytail: a split tab's row doesn't fold, so says nothing of it.
            const content = try r.disclosure(if (row.root) 0 else 1, .leaf);
            try zui.widgets.label(f, .{ .x = content.x, .y = r.rect.y, .w = @max(0, r.rect.x + r.rect.w - ch - content.x), .h = r.rect.h }, label_, .{});
            const close_label = try std.fmt.allocPrint(f.arena, "Close {s}", .{label_});
            if (try zui.widgets.iconButton(f, @src(), .{ .x = r.rect.x + r.rect.w - ch, .y = r.rect.y + @round((r.rect.h - ch) / 2), .w = ch, .h = ch }, zui.icons.lucide.x, close_label, .{ .key = @as(u64, t.number) * 2 + @intFromBool(row.root), .variant = .flat })) close_at = row;
        }
        const res = try l.end();
        // Delete on the list closes the selected one.
        for (f.events, 0..) |e, k| if (e == .key and e.key.pressed and e.key.sym == .delete and k < f.targets.len and f.targets[k] == l.id) {
            if (sel < n) close_at = rows[sel];
        };
        // Arrows choose which shows; a press or Enter gives it the keys.
        // The tab's own row selected stays there (Up past it, Delete on
        // it); its split shown is the one shown already when it's that tab.
        if (sel < n and sel != was) {
            const row = rows[sel];
            const r = p.tabRange(row.term);
            if (!(row.root and p.active >= r.from and p.active < r.to)) p.focusSplit(row.term);
            p.list_on_tab = row.root and row.splits >= 2;
        }
        if (res.pressed != null or res.activated != null) p.focus_grid = true;
        if (close_at) |row| {
            // A tab's row closes every split of it.
            if (row.root) {
                const r = p.tabRange(row.term);
                var j = r.to;
                while (j > r.from) {
                    j -= 1;
                    p.close(j, f.sources);
                }
            } else p.close(row.term, f.sources);
            // The keys stay in the list while it's there, else the grid's.
            p.list_on_tab = false;
            if (p.list.items.len >= 2) {
                p.focus_list = true;
                p.focus_grid = false;
            } else if (p.list.items.len == 1) p.focus_grid = true;
        }
    }

    pub fn build(p: *Terminals, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, faces: []const zui.text.Face, size: f32) !void {
        if (p.kill_number) |n| {
            p.kill_number = null;
            for (p.list.items, 0..) |t, i| if (t.number == n) {
                // Kill on Windows ends its job, what the shell started
                // too; a hangup leaves a program with a window of its own
                // running (#684 review).
                if (on_windows) t.pty.kill();
                p.close(i, f.sources);
                break;
            };
        }
        p.list_id = .none;
        if (!p.shown) {
            p.grid_id = .none;
            // A debugger's program asked for, the panel left before it
            // started: refused now, not left waiting till it's shown.
            if (p.want_run) |*w| {
                p.ran[@backingInt(w.owner)] = .{ .token = w.token, .pid = null, .why = "the terminal was hidden before it started" };
                w.arena.deinit();
                p.want_run = null;
                p.want_new = false;
            }
            return;
        }
        const s = f.scale;
        const c = f.theme.colors;
        const pad = @round(8 * s);
        const m = zui.text.lineMetrics(faces[0].font, size);
        p.cell = .{ .w = @max(1, zui.text.width(faces, "0", size)), .h = @max(1, @ceil(m.height * p.line_height)) };
        // The extra split above and below each row's text.
        const lead = @round((p.cell.h - @ceil(m.height)) / 2);
        // Two or more: listed down the right side (#369), each with its
        // close button; the grid left of them.
        const list_w: f32 = if (p.list.items.len + @intFromBool(p.want_new) >= 2) @round(@min(rect.w * 0.25, 200 * s)) else 0;
        const grid: zui.DrawList.Rect = .{ .x = rect.x + pad, .y = rect.y + pad / 2, .w = @max(0, rect.w - 2 * pad - list_w), .h = @max(0, rect.h - pad) };
        const cols: u16 = @intFromFloat(std.math.clamp(@floor(grid.w / p.cell.w), 1, 1000));
        const rows: u16 = @intFromFloat(std.math.clamp(@floor(grid.h / p.cell.h), 1, 500));
        if (p.want_new) {
            p.want_new = false;
            // A split starts at half (laid out again right after).
            try p.spawn(rows, if (p.want_split) @max(1, cols / 2) else cols);
        }

        if (list_w > 0) try p.buildList(f, .{ .x = rect.x + rect.w - list_w, .y = rect.y, .w = list_w, .h = rect.h });
        p.grid_serial = f.serial;
        for (p.list.items) |x| x.id = .none;
        if (p.current() == null) {
            p.grid_id = .none;
            p.grid_rect = grid;
            if (p.failed) |why| _ = try zui.text.draw(&f.list, f.arena, faces, why, grid.x, grid.y + m.ascent, size, c.text_muted);
            return;
        }
        // The shown tab's splits side by side (#585), a divider between
        // each two; each its own grid, pty size and node.
        // ponytail: side by side only, no splits stacked.
        const tr = p.tabRange(p.active);
        const nsplit = tr.to - tr.from;
        var panes: [max_terms]zui.widgets.Pane = undefined;
        for (p.list.items[tr.from..tr.to], 0..) |x, j| panes[j] = x.pane;
        const rects: []const zui.DrawList.Rect = if (nsplit < 2) &.{grid} else try zui.widgets.splitN(f, @src(), grid, .row, panes[0..nsplit], .{ .key = p.list.items[tr.from].tab, .label = "Resize Terminal Split" });
        var its: [max_terms]zui.Interaction = undefined;
        for (p.list.items[tr.from..tr.to], rects, 0..) |x, rr, j| {
            x.pane.size = panes[j].size;
            // A gap each side of the divider.
            const g = @round(4 * s);
            x.rect = if (nsplit < 2) rr else .{ .x = rr.x + (if (j > 0) g else 0), .y = rr.y, .w = @max(0, rr.w - (if (j > 0) g else 0) - (if (j + 1 < nsplit) g else 0)), .h = rr.h };
            x.id = f.id(@src(), x.number);
            const xc: u16 = @intFromFloat(std.math.clamp(@floor(x.rect.w / p.cell.w), 1, 1000));
            if (x.rows != rows or x.cols != xc) {
                x.rows = rows;
                x.cols = xc;
                x.pty.resize(.{ .rows = rows, .cols = xc, .width = @intFromFloat(x.rect.w), .height = @intFromFloat(x.rect.h) });
                x.screen.resize(rows, xc) catch {};
            }
        }
        // The keys asked for, or the split that had them gone: the shown
        // split's, before any split says it has them.
        const held_gone = p.held_id != .none and f.input != null and (f.input.?.focused == .none or f.input.?.focused == p.held_id) and for (p.list.items[tr.from..tr.to]) |x| {
            if (x.id == p.held_id) break false;
        } else true;
        if (p.focus_grid or held_gone) {
            p.focus_grid = false;
            f.focus(p.current().?.id);
        }
        for (p.list.items[tr.from..tr.to], 0..) |x, j| {
            its[j] = try f.interact(x.id, x.rect, .{ .click = true, .focus = true, .scroll = true });
            // F6 or a click gave another split the keys: it's the shown one.
            if (its[j].focused and tr.from + j != p.active) p.focusSplit(tr.from + j);
        }
        const t = p.current().?;
        p.grid_id = t.id;
        p.grid_rect = t.rect;
        const it = its[p.active - tr.from];
        p.held_id = if (it.focused) t.id else .none;
        // Output where the keys aren't isn't read later, stale, when they
        // come (#585). ponytail: nor said as it comes.
        for (p.list.items, 0..) |x, k| if (k != p.active) {
            x.heard = false;
        };
        // The others drawn as they are, unfocused; a find left on one the
        // keys just left cleared first (#593 review).
        if (p.find_for) |fnum| if (fnum != t.number) p.stopFind();
        for (p.list.items[tr.from..tr.to]) |x| if (x != t) {
            _ = try draw(f, x, x.rect, p.cell.w, p.cell.h, lead + m.ascent, faces, size, false, true, x.id, p.splitOf_(x, tr));
        };
        const area = t.rect;
        // Its menu (#487): a right click, or Shift+F10 or the Menu key with
        // the keys on the grid; while the program has the mouse or a
        // full-screen program's screen shows, Shift+right click (as xterm
        // keeps Shift's presses for itself).
        const items = [_]zui.widgets.MenuItem{
            .{ .label = "Copy", .shortcut = "Ctrl+Shift+C", .disabled = !t.screen.hasSelection() },
            .{ .label = "Paste", .shortcut = "Ctrl+Shift+V" },
            .{ .label = "Select All" },
            .{ .label = "Clear" },
            .{ .separator = true },
            .{ .label = "New Terminal" },
            .{ .label = "Split Terminal", .shortcut = p.split_keys },
            .{ .label = "Kill Terminal" },
        };
        var pick: ?zui.widgets.MenuPick = null;
        if (!t.screen.mouseWanted() and !t.screen.altScreen()) {
            p.shift_menu = false;
            p.right_id = .none;
            // A right press gives the grid the keys first, so the menu
            // hands them back here when it closes.
            const menu_id = f.id(menu_src, 0);
            for (f.events, 0..) |e, ei| if (ei < f.targets.len and f.targets[ei] == menu_id and e == .pointer_button and
                e.pointer_button.button == .right and e.pointer_button.pressed) f.focus(p.grid_id);
            pick = try zui.widgets.contextMenu(f, menu_src, area, &items, .{ .label = "Terminal" });
        } else {
            p.right_id = f.id(menu_src, 1);
            _ = try f.interact(p.right_id, area, .{ .context = true });
            if (p.shift_menu) pick = try zui.widgets.popupMenu(f, p.grid_id, p.shift_menu_at, &p.shift_menu, &items, .{ .label = "Terminal" });
        }
        if (pick) |got| switch (got.item) {
            0 => p.menu_said = if (try p.copy(f)) |went| switch (went) {
                .published => "Copied the selection",
                .local => "Copied the selection, for swala only: the desktop's clipboard didn't take it",
                .failed => "Couldn't copy the selection: there's no clipboard",
            } else "Nothing selected to copy",
            1 => p.menu_paste = true,
            2 => t.screen.selectAll(),
            3 => {
                t.screen.clear();
                p.menu_said = "Terminal cleared";
            },
            5 => p.openNew(),
            6 => p.openSplit(),
            7 => p.kill_number = t.number, // as the strip's Kill, next frame
            else => {},
        };
        // A held press selects as the pointer moves.
        if (p.drag) |d| if (it.active) if (f.pointer) |pt| {
            const at = p.cellAt(t, pt.x, pt.y);
            if (d.unit != .cell or !std.meta.eql(at, d.from)) t.screen.select(d.from, at, d.unit);
        };
        // Over a link, a hand, and where it goes in a tooltip: an OSC 8
        // link's text needn't say (it can show one site and go to
        // another), so its target is shown before Ctrl+click opens it.
        // Over the grid only (or while a drag selects): the divider above
        // and the rest of the window keep their own.
        if (it.hovered or it.active) f.cursor = .text;
        if (it.hovered) if (f.pointer) |pt| {
            var buf: [4096]u8 = undefined;
            const at = p.cellAt(t, pt.x, pt.y);
            if (t.screen.linkAt(at, &buf)) |link| {
                f.cursor = .pointer;
                const tip = try std.fmt.allocPrint(f.arena, "{s} (Ctrl+click to open)", .{try shownLink(f.arena, link)});
                const cell: zui.DrawList.Rect = .{ .x = area.x + @as(f32, @floatFromInt(at.col)) * p.cell.w, .y = area.y + @as(f32, @floatFromInt(at.row)) * p.cell.h, .w = p.cell.w, .h = p.cell.h };
                try zui.widgets.tooltip(f, @src(), cell, tip, .{ .widget = .none, .key = std.hash.Wyhash.hash(0, link), .delay_ms = 0 });
            }
        };
        if (p.open_link) |link| {
            p.open_link = null;
            defer p.gpa.?.free(link);
            // Checked by the parser the portal's opener uses. A `file:`
            // link opens as a tab here, never in the desktop's app for
            // it (which may run it: a script, a .desktop entry, a jar).
            const kind = zui.portal.open_uri.check(link) catch {
                p.link_failed = error.UnsafeUri;
                return;
            };
            switch (kind) {
                .file => {
                    var buf: [std.fs.max_path_bytes]u8 = undefined;
                    const path = zui.portal.open_uri.filePath(link, &buf) orelse {
                        p.link_failed = error.NotLocalFile;
                        return;
                    };
                    p.open_file = p.gpa.?.dupe(u8, path) catch null;
                },
                .uri => _ = f.openUri(link) catch |err| {
                    p.link_failed = err;
                },
            }
        }
        // The cursor blinks when the program asks (DECSCUSR, mode 12),
        // at the desktop's pace, starting over as it moves or is typed at.
        const cur = t.screen.cursor();
        const at = std.hash.Wyhash.hash(0, std.mem.asBytes(&[3]usize{ cur.row, cur.col, p.active }));
        var input = at != p.blink_at;
        for (f.events, 0..) |e, ei| if (ei < f.targets.len and f.targets[ei] == p.grid_id) switch (e) {
            .key, .text, .pointer_button => input = true,
            else => {},
        };
        p.blink_at = at;
        if (input or p.blink_from == null) p.blink_from = f.time_ms;
        const lit = !it.focused or !cur.blinking or @import("text_pane.zig").blinkOn(f, p.blink_from.?, false);
        const find_done = p.updateFind(f, t);
        const shown = try draw(f, t, area, p.cell.w, p.cell.h, lead + m.ascent, faces, size, it.focused, lit, p.grid_id, p.splitOf_(t, tr));
        // Which split has the keys, while there are two or more.
        // In the gap around it, off the cells.
        if (nsplit >= 2 and it.focused) {
            const o = @round(3 * s);
            try f.draw(.{ .border = .{ .bounds = .{ .x = area.x - o, .y = area.y - o, .w = area.w + 2 * o, .h = area.h + 2 * o }, .color = c.accent, .width = @round(2 * s), .radius = .all(0) } });
        }
        try p.buildFind(f, t, area, find_done);
        // New output, politely (#95): the last lines, at most once per
        // `announce_ms`, each time a status node of its own.
        if (t.heard) {
            const since = f.time_ms - p.said_at;
            if (since >= announce_ms) {
                t.heard = false;
                p.said_at = f.time_ms;
                p.said_count +%= 1;
                p.said_len = lastLines(shown.text, shown.cursor_row, &p.said).len;
            } else f.redrawIn(@intCast(announce_ms - since));
        }
        if (p.said_len > 0) try f.describe(.{ .id = f.id(@src(), p.said_count), .role = .status, .label = try std.fmt.allocPrint(f.arena, "Terminal: {s}", .{p.said[0..p.said_len]}), .bounds = area });
    }
};

/// The last `announce_lines` lines with text up to row `upto` of `text`
/// (a line per row), joined by spaces into `out`, cut on a character.
fn findSrc() std.builtin.SourceLocation {
    return @src();
}
/// The terminal's find bar: no replace row.
const find_options: zui.widgets.FindBarOptions = .{ .replace = false };
/// libghostty-vt's search steps a frame (a page of scrollback each).
const find_budget = 64;

fn lastLines(text: []const u8, upto: usize, out: []u8) []const u8 {
    var lines: [announce_lines][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var row: usize = 0;
    while (it.next()) |line| : (row += 1) {
        if (row > upto) break;
        const l = std.mem.trim(u8, line, " ");
        if (l.len == 0) continue;
        if (n == announce_lines) {
            std.mem.copyForwards([]const u8, lines[0 .. n - 1], lines[1..n]);
            n -= 1;
        }
        lines[n] = l;
        n += 1;
    }
    var w: std.Io.Writer = .fixed(out);
    for (lines[0..n], 0..) |l, i| {
        if (i > 0) w.writeByte(' ') catch break;
        w.writeAll(l) catch {
            w.end = out.len;
            break;
        };
    }
    // Lines are whole characters; only a cut can split one.
    var end = w.end;
    while (end > 0 and !std.unicode.utf8ValidateSlice(out[0..end])) end -= 1;
    return out[0..end];
}

test "lastLines: the last lines with text up to the cursor's row, joined, cut on a character" {
    var buf: [400]u8 = undefined;
    try std.testing.expectEqualStrings("b c $", lastLines("a\nb\n\nc\n$\nlater", 4, &buf));
    var small: [6]u8 = undefined;
    try std.testing.expectEqualStrings("ab é", lastLines("ab\né€", 1, &small));
    try std.testing.expectEqualStrings("", lastLines("\n  \n", 5, &buf));
}

/// Draws the screen and describes it; what it says, a line per row.
/// Which split of its tab a terminal is (#585), for its label.
const SplitOf = struct { tab: u32, i: usize, n: usize };

fn draw(f: *zui.Ui.Frame, t: *Term, rect: zui.DrawList.Rect, cw: f32, lh: f32, ascent: f32, faces: []const zui.text.Face, size: f32, focused: bool, lit: bool, id: zui.Id, split: SplitOf) !struct { text: []const u8, cursor_row: usize } {
    const colors = t.screen.drawnColors();
    try f.draw(.{ .rect = .{ .bounds = rect, .color = colors.background } });
    var cells: [1000]vt.Screen.Cell = undefined;
    var run: std.ArrayList(u8) = .empty;
    var text: std.ArrayList(u8) = .empty;
    const cur = t.screen.cursor();
    // The cursor as the node's caret (#95), when it's on the screen shown.
    const caret_shown = t.screen.atBottom() and cur.row < t.rows;
    var caret: usize = 0;
    // The current match as the node's caret, a selection (#491 review).
    var found: ?[2]usize = null;
    var found_from: ?usize = null;
    const min: f32 = if (f.theme.level == .aaa) 7 else 4.5;
    // Matches mixed from the terminal's own background, so its colors,
    // raised against that, are raised again only over the fill.
    const match_fill = colors.background.mix(f.theme.colors.accent, 0.3);
    const current_fill = colors.background.mix(f.theme.colors.accent, 0.5);
    var under: [1000]?zui.Color = undefined;
    for (0..t.rows) |ri| {
        const row = t.screen.row(@intCast(ri), &cells);
        const y = rect.y + @as(f32, @floatFromInt(ri)) * lh;
        // Backgrounds: runs of one color, the default's left out.
        var col: usize = 0;
        while (col < row.len) {
            const bg = row[col].bg;
            const start = col;
            while (col < row.len and std.meta.eql(row[col].bg, bg)) : (col += 1) {}
            if (!std.meta.eql(bg, colors.background)) try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x + @as(f32, @floatFromInt(start)) * cw, .y = y, .w = @as(f32, @floatFromInt(col - start)) * cw, .h = lh }, .color = bg } });
        }
        // The selection over the backgrounds, under the text.
        if (t.screen.selectedIn(@intCast(ri))) |sel| {
            const from: f32 = @floatFromInt(sel[0]);
            const to: f32 = @floatFromInt(@min(sel[1], t.cols));
            if (to > from) try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x + from * cw, .y = y, .w = (to - from) * cw, .h = lh }, .color = colors.selection } });
        }
        // Find's matches (#491): fills under the text, the current one
        // stronger and outlined in the cursor's color (not by color
        // alone); the text over them raised to read.
        var spans: [64]vt.Screen.FindSpan = undefined;
        @memset(under[0..row.len], null);
        var cur_span: ?vt.Screen.FindSpan = null;
        for (t.screen.findSpansIn(@intCast(ri), &spans)) |sp| {
            const to_col = @min(sp.to, row.len);
            if (to_col <= sp.from) continue;
            const fill = if (sp.current) current_fill else match_fill;
            @memset(under[sp.from..to_col], fill);
            const from: f32 = @floatFromInt(sp.from);
            const to: f32 = @floatFromInt(to_col);
            const b: zui.DrawList.Rect = .{ .x = rect.x + from * cw, .y = y, .w = (to - from) * cw, .h = lh };
            try f.draw(.{ .rect = .{ .bounds = b, .color = fill } });
            if (sp.current) {
                cur_span = sp;
                const th = @round(2 * f.scale);
                for ([_]zui.DrawList.Rect{ .{ .x = b.x, .y = b.y, .w = b.w, .h = th }, .{ .x = b.x, .y = b.y + b.h - th, .w = b.w, .h = th }, .{ .x = b.x, .y = b.y, .w = th, .h = b.h }, .{ .x = b.x + b.w - th, .y = b.y, .w = th, .h = b.h } }) |e| try f.draw(.{ .rect = .{ .bounds = e, .color = colors.cursor } });
            }
        }
        // Text: runs of one color and style, each cell at its column.
        // Bold and italic are synthetic, the editor's face drawn heavier
        // or slanted (zui's `FontStyle`).
        // ponytail: no bold or italic font files are loaded; a family's
        // own faces would come with the font settings.
        col = 0;
        while (col < row.len) {
            const fg = row[col].fg;
            const style: zui.DrawList.FontStyle = .{ .bold = row[col].bold, .italic = row[col].italic };
            const faint = row[col].faint;
            const start = col;
            run.clearRetainingCapacity();
            while (col < row.len and std.meta.eql(row[col].fg, fg) and row[col].bold == style.bold and row[col].italic == style.italic and row[col].faint == faint and std.meta.eql(under[col], under[start]) and (col == start or !row[col].wide)) : (col += 1) {
                const cell = row[col];
                if (cell.tail) continue;
                try appendCp(f.arena, &run, if (cell.cp == 0) ' ' else cell.cp);
                for (cell.more) |cp| try appendCp(f.arena, &run, cp);
                // A wide one ends its run, its tail with it: the next
                // run starts at the column after both.
                if (cell.wide) {
                    col += 2;
                    break;
                }
            }
            if (std.mem.trim(u8, run.items, " ").len == 0) continue;
            const plain = if (faint) fg.mix(colors.background, 0.4) else fg;
            const color = if (under[start]) |fill| @import("../theme.zig").raised(plain, fill, min) else plain;
            const from = f.list.commands.items.len;
            _ = try zui.text.draw(&f.list, f.arena, faces, run.items, rect.x + @as(f32, @floatFromInt(start)) * cw, y + ascent, size, color);
            if (@as(u2, @bitCast(style)) != 0) for (f.list.commands.items[from..]) |*cmd| if (cmd.* == .glyph) {
                cmd.glyph.synthetic = style;
            };
        }
        // Underlines and strikes, a line each per cell.
        for (row, 0..) |cell, i| if (cell.underline or cell.strike) {
            const x = rect.x + @as(f32, @floatFromInt(i)) * cw;
            const th = @max(1, @round(f.scale));
            const ly = if (cell.underline) y + ascent + 2 * th else y + lh / 2;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = ly, .w = cw, .h = th }, .color = cell.fg } });
        };
        // The screen as text for screen readers, a line per row.
        if (ri > 0) try text.append(f.arena, '\n');
        const line_start = text.items.len;
        for (row, 0..) |cell, ci| if (!cell.tail) {
            if (caret_shown and ri == cur.row and ci == cur.col) caret = text.items.len;
            // A match wrapped over rows: from its first row's start to its
            // last row's end.
            if (cur_span) |sp| {
                if (ci == sp.from and found_from == null) found_from = text.items.len;
                if (ci == sp.to and found_from != null) found = .{ found_from.?, text.items.len };
            }
            try appendCp(f.arena, &text, if (cell.cp == 0) ' ' else cell.cp);
            for (cell.more) |cp| try appendCp(f.arena, &text, cp);
        };
        if (caret_shown and ri == cur.row and cur.col >= row.len) caret = text.items.len;
        if (cur_span) |sp| if (found_from != null and sp.to >= row.len) {
            found = .{ found_from.?, text.items.len };
        };
        while (text.items.len > line_start and text.items[text.items.len - 1] == ' ') text.items.len -= 1;
        // A caret past the line's end (blanks trimmed) is at its end.
        if (caret_shown and ri == cur.row) caret = @min(caret, text.items.len);
    }
    // The cursor: in the program's shape (block, bar, underline), off
    // in a blink's dark half (`lit`); an outline when the grid hasn't
    // the keys; none while scrolled back or hidden by the program.
    if (cur.visible and t.screen.atBottom() and cur.row < t.rows and cur.col < t.cols) {
        const r: zui.DrawList.Rect = .{ .x = rect.x + @as(f32, @floatFromInt(cur.col)) * cw, .y = rect.y + @as(f32, @floatFromInt(cur.row)) * lh, .w = cw, .h = lh };
        const th = @max(1, @round(f.scale));
        if (!focused) {
            for ([_]zui.DrawList.Rect{ .{ .x = r.x, .y = r.y, .w = r.w, .h = th }, .{ .x = r.x, .y = r.y + r.h - th, .w = r.w, .h = th }, .{ .x = r.x, .y = r.y, .w = th, .h = r.h }, .{ .x = r.x + r.w - th, .y = r.y, .w = th, .h = r.h } }) |e| try f.draw(.{ .rect = .{ .bounds = e, .color = colors.cursor } });
        } else if (lit) switch (cur.style) {
            .block => {
                var cc = colors.cursor;
                cc.a = 0xb0;
                try f.draw(.{ .rect = .{ .bounds = r, .color = cc } });
            },
            .bar => try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y, .w = 2 * th, .h = r.h }, .color = colors.cursor } }),
            .underline => try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y + r.h - 2 * th, .w = r.w, .h = 2 * th }, .color = colors.cursor } }),
        };
        if (focused and f.text_area == null) f.text_area = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }
    var nb: [64]u8 = undefined;
    var lb: [80]u8 = undefined;
    const label = if (split.n < 2)
        std.fmt.bufPrint(&lb, "Terminal {s}", .{t.label(&nb)}) catch "Terminal"
    else blk: {
        const title = t.screen.title();
        break :blk std.fmt.bufPrint(&lb, "Terminal {d}, split {d} of {d}: {s}", .{
            t.number, split.i + 1, split.n,
            cutAt(blk2: {
                // The title, else the profile's name, at most 40 bytes either
                // way: the number and place always fit (#593 review).
                const name = if (title.len > 0) title else t.shell;
                break :blk2 name[0..@min(name.len, 40)];
            }),
        }) catch "Terminal";
    };
    try f.describe(.{ .id = id, .role = .document, .label = label, .value = text.items, .bounds = rect, .multiline = true, .read_only = true, .caret = if (found) |sel| zui.semantics.Caret.of(@min(sel[0], text.items.len), @min(sel[1], text.items.len), text.items.len) else if (caret_shown) zui.semantics.Caret.of(caret, caret, text.items.len) else null });
    return .{ .text = text.items, .cursor_row = if (caret_shown) cur.row else t.rows };
}

/// A link as its tooltip shows it: every byte that isn't printable ASCII
/// percent-escaped, so no look-alike letter, direction mark or control
/// character hides where it goes; past 200 bytes cut, with "…".
fn shownLink(a: std.mem.Allocator, link: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (link) |b| {
        if (out.items.len >= 200) {
            try out.appendSlice(a, "…");
            break;
        }
        if (b > ' ' and b < 0x7f) try out.append(a, b) else try out.print(a, "%{X:0>2}", .{b});
    }
    return out.items;
}

test "terminal links (#93): a link's tooltip text escapes all but printable ASCII and is cut" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A Cyrillic "а" and a right-to-left override, escaped.
    try std.testing.expectEqualStrings("https://p%D0%B0ypal.com/%E2%80%AEtxt", try shownLink(a, "https://p\u{430}ypal.com/\u{202e}txt"));
    try std.testing.expectEqualStrings("a%20b%09c", try shownLink(a, "a b\tc"));
    const long: [300]u8 = @splat('x');
    const cut = try shownLink(a, &long);
    try std.testing.expect(std.mem.endsWith(u8, cut, "…") and cut.len == 200 + "…".len);
}

fn appendCp(a: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch return out.append(a, '?');
    try out.appendSlice(a, b[0..n]);
}

test "terminal paste (#93): bracketed, no ESC of the text left, so a marker split around one can't end the paste; whole or nothing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var p: Terminals = .{ .gpa = gpa, .io = std.testing.io };
    defer p.deinit(null);
    try p.spawn(4, 20);
    const t = p.current().?;
    t.screen.feed("\x1b[?2004h");
    p.paste("a\x1b[20\x1b[201~1~b\x1b[201~c");
    try std.testing.expectEqualStrings("\x1b[200~a[20[201~1~b[201~c\x1b[201~", t.input.items);
    // Past the input bound: nothing sent, not a part.
    t.input.clearRetainingCapacity();
    const big = try gpa.alloc(u8, max_input);
    defer gpa.free(big);
    @memset(big, 'x');
    p.paste(big);
    try std.testing.expectEqual(0, t.input.items.len);
}
