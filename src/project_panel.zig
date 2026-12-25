// SPDX-License-Identifier: MIT

//! The Search view in the side bar (Ctrl+Shift+F, #488): a query, its
//! options (case, whole word, regex), a replacement and a files field
//! (globs: `*.zig` keeps only those, `!vendor` leaves a folder out), laid
//! out for a narrow bar, over the results as a tree: each file with
//! matches (its name, its folder, its count; Left and Right fold it), then
//! its matches (line and the line's text from a little before the match,
//! the match in the accent color). Typing searches again (the search in
//! flight stops: `project/search.zig`); Up and Down in the query move
//! through the matches, Enter opens the selected one, as a press on it
//! does. A replacement typed below the query shows in every row (the
//! match, then what takes its place); Replace all (or Ctrl+Alt+Enter)
//! applies it to the files listed (`project/replace.zig`), each in one
//! undo step. Agents run the same search with the `search_project`
//! command, read it with `project_results`, replace with
//! `replace_project`.
// ponytail: results are sorted by path as they come in, so the rows
// below the selection move while a search runs; a stable order (the
// walk's) would keep them still. The preview fills a template's groups
// from the match's line alone: a pattern looking past the line (`\n`,
// `$` before a line end) may preview differently from what replacing
// writes.

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const search = @import("project/search.zig");
const Search = search.Search;
const find = @import("find.zig");
const Rope = @import("rope.zig").Rope;
const View = @import("view.zig").View;
const icons = @import("icons.zig");
const replace = @import("project/replace.zig");
const Regex = @import("regex/Regex.zig");

pub const ProjectPanel = struct {
    open: bool = false,
    /// The query field takes the focus next frame, its text selected.
    focus_query: bool = false,
    /// The query changed from outside its field: search again.
    refind: bool = false,
    query: std.ArrayList(u8) = .empty,
    /// Globs, space-separated, as .gitignore lines are (`*.zig`,
    /// `src/*.zig`, `**/test`); a folder ending in `/` means the files
    /// under it; `!` in front leaves out.
    files: std.ArrayList(u8) = .empty,
    case_sensitive: bool = false,
    whole_word: bool = false,
    regex: bool = false,
    /// The folder searched, relative to the working folder.
    root: []const u8 = ".",
    /// How searches run: without it (no threads), none does.
    background: ?struct { io: std.Io, wake: Rope.Done } = null,
    search: ?*Search = null,
    /// Where the user's global ignore file is (`HOME`,
    /// `XDG_CONFIG_HOME`); unset in tests, so theirs is never read.
    global_ignore: @import("project/git_config.zig").Places = .{},
    results: std.ArrayList(search.FileMatches) = .empty,
    progress: Search.Progress = .{},
    /// The query isn't a valid regex.
    invalid: bool = false,
    /// The selected row (files and matches, as listed).
    selected: usize = 1, // the first match, not its file's row
    /// Matches listed; past these they're only counted (and a replace
    /// leaves them alone).
    max_matches: usize = 10_000,
    /// Tests: searches wait while it's raised (`search.Options.hold`).
    hold: ?*const std.atomic.Value(bool) = null,
    /// What replaces each match.
    with: std.ArrayList(u8) = .empty,
    /// What the last replace did, for the status line ("" for none).
    note: []const u8 = "",
    note_buf: [160]u8 = undefined,
    /// Files whose matches are folded away, by path (#488); a new
    /// search starts unfolded.
    folded: std.StringHashMapUnmanaged(void) = .empty,
    /// The opening (`Files.Open.serial`) each open file searched was, by
    /// path: a match follows that opening's edits only (#488 review).
    serials: std.StringHashMapUnmanaged(u64) = .empty,
    /// The query, replacement, files field and results last frame: Escape
    /// in them gives the text the keys (#488).
    ids: [8]zui.Id = @splat(.none),

    const query_src = srcHere();
    fn srcHere() std.builtin.SourceLocation {
        return @src();
    }
    const with_src = withHere();
    fn withHere() std.builtin.SourceLocation {
        return @src();
    }
    const files_src = filesHere();
    fn filesHere() std.builtin.SourceLocation {
        return @src();
    }
    const toggle_src = toggleHere();
    fn toggleHere() std.builtin.SourceLocation {
        return @src();
    }
    const all_src = allHere();
    fn allHere() std.builtin.SourceLocation {
        return @src();
    }

    pub fn queryId(f: *const zui.Ui.Frame) zui.Id {
        return f.id(query_src, 0);
    }

    pub fn deinit(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        p.stop(gpa);
        p.unfold(gpa);
        p.folded.deinit(gpa);
        p.serials.deinit(gpa);
        p.query.deinit(gpa);
        p.files.deinit(gpa);
        p.with.deinit(gpa);
    }

    /// Opens the panel with the query's text selected (typing replaces
    /// it), or `editor`'s selection as the query when that's one line.
    pub fn show(p: *ProjectPanel, gpa: std.mem.Allocator, editor: *@import("Editor.zig")) !void {
        p.open = true;
        p.focus_query = true;
        const s = try editor.selectionsOf(@import("Buffer.zig").local);
        const from, const to = s.range(&editor.buffer, 0);
        if (to > from and to - from <= 1000) {
            const text = try editor.buffer.text.dupe(gpa, from, to);
            defer gpa.free(text);
            if (std.mem.indexOfScalar(u8, text, '\n') == null) {
                p.query.clearRetainingCapacity();
                try p.query.appendSlice(gpa, text);
                p.refind = true;
            }
        }
    }

    /// Closes the panel, stopping its search; the fields stay, and
    /// opening it again searches again.
    pub fn close(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        p.open = false;
        p.stop(gpa);
    }

    fn unfold(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        var it = p.folded.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        p.folded.clearRetainingCapacity();
        var sit = p.serials.keyIterator();
        while (sit.next()) |k| gpa.free(k.*);
        p.serials.clearRetainingCapacity();
    }

    /// Whether `ids` holds `id`: a key for the view.
    pub fn holds(p: *const ProjectPanel, id: zui.Id) bool {
        return id != .none and std.mem.indexOfScalar(zui.Id, &p.ids, id) != null;
    }

    /// Ends the search under way, if any (its threads joined), and
    /// forgets its results.
    pub fn stop(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        if (p.search) |s| s.stop();
        p.search = null;
        p.unfold(gpa); // a new search, a new folder: unfolded (#488 review)
        p.results.clearAndFree(gpa);
        p.progress = .{};
        p.selected = 1; // the first match, not its file's row
    }

    /// Searches again for what the fields say (the search in flight
    /// stops). `v`'s open document is searched as its buffer is.
    pub fn restart(p: *ProjectPanel, v: *View) !void {
        const gpa = v.editor.gpa;
        p.stop(gpa);
        p.invalid = false;
        p.note = "";
        if (p.query.items.len == 0) return;
        const bg = p.background orelse return;
        var include: std.ArrayList([]const u8) = .empty;
        defer include.deinit(gpa);
        var exclude: std.ArrayList([]const u8) = .empty;
        defer exclude.deinit(gpa);
        var globs: std.heap.ArenaAllocator = .init(gpa); // the search copies them
        defer globs.deinit();
        var it = std.mem.tokenizeScalar(u8, p.files.items, ' ');
        while (it.next()) |g| {
            if (g[0] == '!') {
                if (g.len > 1) try exclude.append(gpa, g[1..]);
            } else if (g[g.len - 1] == '/') {
                // A folder: the files under it (as a gitignore line, "src/"
                // would match the folder alone, and no file).
                try include.append(gpa, try std.mem.concat(globs.allocator(), u8, &.{ g, "**" }));
            } else try include.append(gpa, g);
        }
        // Open files are searched as their buffers are (the search frees
        // their texts, even on failure).
        const buffers = if (v.files) |fs| try fs.buffers(gpa, p.root) else one: {
            const d = v.document orelse break :one try gpa.alloc(search.Open, 0);
            const rel = relative(p.root, d.path) orelse break :one try gpa.alloc(search.Open, 0);
            const one = try gpa.alloc(search.Open, 1);
            one[0] = .{ .path = rel, .text = v.editor.buffer.snapshot(), .ops = v.editor.buffer.log.items.len };
            break :one one;
        };
        defer gpa.free(buffers);
        // The search frees the texts once started; until then, ours.
        var texts_ours = true;
        errdefer if (texts_ours) for (buffers) |b| {
            var t = b.text;
            t.deinit();
        };
        // Which opening each was (#488 review).
        try p.serials.ensureTotalCapacity(gpa, @intCast(buffers.len));
        for (buffers) |b| {
            const serial = if (v.files) |fs| sr: {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                const full = if (std.mem.eql(u8, p.root, ".")) b.path else std.fmt.bufPrint(&pb, "{s}/{s}", .{ p.root, b.path }) catch break :sr 0;
                break :sr if (fs.find(full)) |o| o.serial else 0;
            } else v.openingSerial();
            // Keyed as results name files: `/`-separated (Windows gives `\`).
            const own = try gpa.dupe(u8, b.path);
            if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, own, std.fs.path.sep, '/');
            if (p.serials.contains(own)) {
                gpa.free(own);
                continue;
            }
            p.serials.putAssumeCapacity(own, serial);
        }
        texts_ours = false;
        p.search = Search.start(gpa, bg.io, p.root, .{
            .query = .{ .pattern = p.query.items, .regex = p.regex, .case_sensitive = p.case_sensitive, .whole_word = p.whole_word },
            .walk = .{ .include = include.items, .exclude = exclude.items, .global = p.global_ignore },
            .hold = p.hold,
            .max_matches = p.max_matches,
        }, buffers, bg.wake) catch |e| switch (e) {
            error.InvalidPattern => {
                p.invalid = true;
                return;
            },
            else => |x| return x,
        };
    }

    /// Takes in what the search found since the last frame.
    pub fn poll(p: *ProjectPanel, gpa: std.mem.Allocator) !void {
        const s = p.search orelse return;
        const before = p.results.items.len;
        p.progress = try s.poll(gpa, &p.results);
        if (p.results.items.len != before) std.mem.sort(search.FileMatches, p.results.items, {}, struct {
            fn less(_: void, a: search.FileMatches, b: search.FileMatches) bool {
                return std.mem.order(u8, a.path, b.path) == .lt;
            }
        }.less);
    }

    /// Row `k` as listed: a file (`match` null) or one of its matches.
    pub fn row(p: *const ProjectPanel, k: usize) ?struct { file: usize, match: ?usize } {
        var at: usize = 0;
        for (p.results.items, 0..) |fm, i| {
            const shown = p.shownOf(fm);
            if (k == at) return .{ .file = i, .match = null };
            if (k <= at + shown) return .{ .file = i, .match = k - at - 1 };
            at += 1 + shown;
        }
        return null;
    }

    /// The row of file `file`'s match `match` (null: the file's own row);
    /// its file's row when the match is folded away.
    fn indexOf(p: *const ProjectPanel, file: usize, match: ?usize) usize {
        var at: usize = 0;
        for (p.results.items[0..@min(file, p.results.items.len)]) |fm| at += 1 + p.shownOf(fm);
        if (file >= p.results.items.len) return at;
        const m = match orelse return at;
        return if (p.shownOf(p.results.items[file]) > m) at + 1 + m else at;
    }

    /// A file's matches listed: none while it's folded.
    fn shownOf(p: *const ProjectPanel, fm: search.FileMatches) usize {
        return if (p.folded.contains(fm.path)) 0 else fm.matches.len;
    }

    fn rows(p: *const ProjectPanel) usize {
        var n: usize = 0;
        for (p.results.items) |fm| n += 1 + p.shownOf(fm);
        return n;
    }

    /// Folds file `i`'s matches away (`on`) or shows them.
    pub fn fold(p: *ProjectPanel, gpa: std.mem.Allocator, i: usize, on: bool) !void {
        const path = p.results.items[i].path;
        if (on) {
            if (p.folded.contains(path)) return;
            const own = try gpa.dupe(u8, path);
            errdefer gpa.free(own);
            try p.folded.put(gpa, own, {});
        } else if (p.folded.fetchRemove(path)) |kv| gpa.free(kv.key);
    }

    /// What was chosen: open `path` and select `start`..`end` in it.
    pub const Choice = struct {
        path: []const u8,
        start: usize,
        end: usize,
        /// The text it was found in (#488: an open file's edits since
        /// followed), and which opening of it (`serials`).
        version: search.Version = .{ .buffer = 0 },
        serial: u64 = 0,
    };

    /// Draws the panel over `rect`; the match chosen (Enter or a press),
    /// if any. `text_id`: where Escape gives the keys back.
    pub fn build(p: *ProjectPanel, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, v: *View) !?Choice {
        const gpa = v.editor.gpa;
        const s = f.scale;
        const gap = @round(4 * s);
        const ch = w.controlHeight(f);
        const c = f.theme.colors;
        const query_id = queryId(f);
        // Every pixel painted, as the explorer does: one left clear shows
        // an older frame through where only damage is drawn again.
        try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
        if (p.focus_query) {
            f.focus(query_id);
            try w.textInputSelectAll(f, query_id);
            p.focus_query = false;
        }

        // Keys in the query: Up, Down and Enter are the results'.
        // Ctrl+Alt+Enter, there or in the replacement, replaces all.
        const with_id = f.id(with_src, 0);
        var move: isize = 0;
        var enter = false;
        var replace_all = false;
        for (f.events, 0..) |e, k| if (e == .key and e.key.pressed and k < f.targets.len and (f.targets[k] == query_id or f.targets[k] == with_id)) {
            const in_query = f.targets[k] == query_id;
            switch (e.key.sym) {
                .down => if (in_query) {
                    move += 1;
                },
                .up => if (in_query) {
                    move -= 1;
                },
                .enter => if (e.key.mods.ctrl and e.key.mods.alt) {
                    replace_all = !e.key.repeat;
                } else if (in_query) {
                    enter = !e.key.repeat;
                },
                else => {},
            }
        };

        // Laid out for the side bar (#488): the query with its options
        // beside it while the field keeps 100 px, else under it; the
        // replacement with Replace All as an icon; the files field.
        const toggle_w = @round(ch * 1.3);
        const inner_w = @max(0, rect.w - 2 * gap);
        const toggles_w = 3 * (toggle_w + gap);
        const beside = inner_w - toggles_w >= 100 * s;
        const field_w = if (beside) inner_w - toggles_w else inner_w;
        const row1 = rect.y + gap;
        // Opened again after a close: the fields' search runs again.
        var again = p.refind or (p.search == null and p.query.items.len > 0 and !p.invalid and p.background != null);
        p.refind = false;
        const q = try w.textInput(f, query_src, .{ .x = rect.x + gap, .y = row1, .w = field_w, .h = ch }, gpa, &p.query, .{ .placeholder = "Search", .label = "search the project" });
        if (q.changed) again = true;
        var x = if (beside) rect.x + gap + field_w + gap else rect.x + gap;
        const toggles_y = if (beside) row1 else row1 + ch + gap;
        // ponytail: short text on zui's toggle button, its node named
        // in words after it; zui's find bar draws Lucide icons in a
        // toggle of its own, not exported (`toggleButton` takes text
        // only): an icon option there would let these match the bar's.
        inline for (.{ .{ "Aa", "Match Case", "case_sensitive" }, .{ "ab", "Match Whole Word", "whole_word" }, .{ ".*", "Use Regular Expression", "regex" } }, 0..) |t, i| {
            const on = &@field(p, t[2]);
            const r: zui.DrawList.Rect = .{ .x = x, .y = toggles_y, .w = @min(toggle_w, @max(0, rect.x + rect.w - gap - x)), .h = ch };
            const nodes = f.semantics.nodes.items.len;
            if (try w.toggleButton(f, toggle_src, r, t[0], on, .{ .key = i })) {
                again = true;
                f.focus(query_id);
            }
            if (f.semantics.nodes.items.len > nodes) f.semantics.nodes.items[nodes].label = t[1];
            try w.tooltip(f, @src(), r, t[1], .{ .key = i });
            x += toggle_w + gap;
        }
        const row_r = toggles_y + ch + gap;
        const with_w = @max(0, inner_w - ch - gap);
        _ = try w.textInput(f, with_src, .{ .x = rect.x + gap, .y = row_r, .w = with_w, .h = ch }, gpa, &p.with, .{ .placeholder = "Replace", .label = "replace with" });
        const all_rect: zui.DrawList.Rect = .{ .x = rect.x + gap + with_w + gap, .y = row_r, .w = @min(ch, inner_w), .h = ch };
        if (try w.iconButton(f, all_src, all_rect, zui.icons.lucide.replace_all, "Replace All", .{})) replace_all = true;
        try w.tooltip(f, @src(), all_rect, "Replace All (Ctrl+Alt+Enter)", .{});
        const files_y = row_r + ch + gap;
        const files_id = f.id(files_src, 0);
        const g = try w.textInput(f, files_src, .{ .x = rect.x + gap, .y = files_y, .w = inner_w, .h = ch }, gpa, &p.files, .{ .placeholder = "files: src/ *.zig !vendor", .label = "files to search" });
        if (g.changed) again = true;
        if (again) try p.restart(v);
        try p.poll(gpa);
        if (replace_all) {
            _ = try p.replaceAll(v, f.arena, @import("Buffer.zig").local);
            f.focus(query_id);
        }
        const row2 = files_y + ch + gap;
        var buf: [128]u8 = undefined;
        const said = p.status(&buf);
        try w.label(f, .{ .x = rect.x + gap, .y = row2, .w = inner_w, .h = ch }, said, .{ .color = if (p.invalid) c.accent else c.text_muted, .size = f.theme.text_sizes.caption });

        const n = p.rows();
        if (n > 0) {
            p.selected = @min(p.selected, n - 1);
            // Up and Down step from match to match, over the files' rows.
            var left = move;
            while (left != 0) {
                const step: isize = if (left > 0) 1 else -1;
                var k: isize = @intCast(p.selected);
                while (true) {
                    k += step;
                    if (k < 0 or k >= n) break;
                    if (p.row(@intCast(k)).?.match != null) {
                        p.selected = @intCast(k);
                        break;
                    }
                }
                left -= step;
            }
        }
        const list_y = row2 + ch;
        const list_rect: zui.DrawList.Rect = .{ .x = rect.x, .y = list_y, .w = rect.w, .h = @max(0, rect.y + rect.h - list_y) };
        var sel = p.selected;
        var l = try w.beginList(f, @src(), list_rect, n, &sel, .{ .label = "Search results", .tree = true });
        // Every control of the view: Escape and F6 know them as its.
        p.ids = .{ query_id, with_id, files_id, l.id, f.id(toggle_src, 0), f.id(toggle_src, 1), f.id(toggle_src, 2), f.id(all_src, 0) };
        const pad = @round(4 * s);
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |r| {
            const at = p.row(r.index) orelse continue;
            const fm = p.results.items[at.file];
            const node = &f.semantics.nodes.items[r.node];
            if (at.match != null) {
                const content = try r.disclosure(1, .leaf);
                // The match in the accent color; with a replacement, the
                // match muted and the replacement after it.
                const t = (try p.rowText(f.arena, r.index)).?;
                node.label = t.text;
                const hl = try f.arena.alloc(zui.text.run.Colored, 2);
                hl[0] = .{ .start = @intCast(t.old.start), .end = @intCast(t.old.end), .color = if (p.with.items.len > 0) c.text_muted else c.accent };
                hl[1] = .{ .start = @intCast(t.new.start), .end = @intCast(t.new.end), .color = c.accent };
                try w.labelDraw(f, .{ .x = content.x, .y = content.y, .w = @max(0, content.w - pad), .h = content.h }, t.text, .{ .highlight = hl });
            } else {
                const content = try r.disclosure(0, if (p.folded.contains(fm.path)) .closed else .open);
                // Its file's icon (#103), muted, its name, its folder
                // muted, its count.
                const name = std.fs.path.basename(fm.path);
                const folder = std.fs.path.dirname(fm.path) orelse "";
                const count = fm.matches.len;
                node.label = if (folder.len > 0)
                    try std.fmt.allocPrint(f.arena, "{s}, {s}, {d} {s}", .{ name, folder, count, if (count == 1) "match" else "matches" })
                else
                    try std.fmt.allocPrint(f.arena, "{s}, {d} {s}", .{ name, count, if (count == 1) "match" else "matches" });
                const isz = @round(16 * s);
                var at_x = content.x;
                const end = content.x + content.w - pad;
                if (end - at_x > isz + pad) {
                    try w.icon(f, .{ .x = at_x, .y = content.y + @round((content.h - isz) / 2), .w = isz, .h = isz }, icons.file(name, false, false), .{ .color = c.text_muted });
                    at_x += isz + pad;
                }
                const size = f.theme.text_sizes.body * s;
                const num = try std.fmt.allocPrint(f.arena, "{d}", .{count});
                const num_w = @ceil(zui.text.width(f.faces, num, size));
                const name_w = @min(@ceil(zui.text.width(f.faces, name, size)), @max(0, end - at_x - num_w - pad));
                try w.label(f, .{ .x = at_x, .y = content.y, .w = name_w, .h = content.h }, name, .{});
                at_x += name_w + pad;
                const folder_w = @max(0, end - num_w - pad - at_x);
                if (folder.len > 0 and folder_w > 0) try w.labelDraw(f, .{ .x = at_x, .y = content.y, .w = folder_w, .h = content.h }, folder, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
                if (end - num_w > content.x) try w.labelDraw(f, .{ .x = end - num_w, .y = content.y, .w = num_w, .h = content.h }, num, .{ .color = c.text_muted });
            }
        }
        const res = try l.end();
        if (n > 0) p.selected = sel; // none listed yet: the first match when they come
        // A file's row: Left, Right and its arrow fold it (#488); Left on
        // a match goes to its file's row, as a tree's does (a press on an
        // arrow selects its row first).
        if (res.toggle orelse res.expand orelse res.collapse) |k| if (p.row(k)) |at| {
            if (at.match != null) {
                if (res.collapse != null) p.selected = p.indexOf(at.file, null);
                return null;
            }
            const now = p.folded.contains(p.results.items[at.file].path);
            try p.fold(gpa, at.file, if (res.toggle != null) !now else res.collapse != null);
            return null;
        };
        if (res.pressed) |k| return p.choice(k);
        if (res.activated) |k| return p.choice(k);
        if (enter and n > 0) return p.choice(p.selected);
        return null;
    }

    pub const Span = struct { start: usize, end: usize };

    /// Row `k`'s text when it's a match: its line number and context,
    /// with the replacement (if any) right after the match; where the
    /// match (`old`) and the replacement (`new`) are in it.
    pub fn rowText(p: *const ProjectPanel, arena: std.mem.Allocator, k: usize) !?struct { text: []const u8, old: Span, new: Span } {
        const at = p.row(k) orelse return null;
        const m = p.results.items[at.file].matches[at.match orelse return null];
        const new = try p.preview(arena, m);
        // A narrow bar (#488): the line from `max_before` characters
        // before the match, "…" for what's cut.
        const from = cutBefore(m.context, m.context_start);
        const ell = if (from > 0) "…" else "";
        const ctx = m.context[from..];
        const text = try std.fmt.allocPrint(arena, "{d}: {s}{s}{s}{s}", .{ m.line + 1, ell, ctx[0 .. m.context_end - from], new, ctx[m.context_end - from ..] });
        const lead = text.len - ctx.len - new.len;
        const old: Span = .{ .start = lead + m.context_start - from, .end = lead + m.context_end - from };
        return .{ .text = text, .old = old, .new = .{ .start = old.end, .end = old.end + new.len } };
    }

    /// Characters of a line shown before its match at most (#488).
    pub const max_before = 20;

    /// Where to start `line`'s text for a match at `at`: `max_before`
    /// characters before it, or the start; on a character's boundary,
    /// leading spaces skipped.
    fn cutBefore(line: []const u8, at: usize) usize {
        var i = at;
        var n: usize = 0;
        while (i > 0 and n < max_before) : (n += 1) {
            i -= 1;
            while (i > 0 and line[i] & 0xC0 == 0x80) i -= 1;
        }
        if (i == 0) return 0;
        while (i < at and (line[i] == ' ' or line[i] == '\t')) i += 1;
        return i;
    }

    /// What replaces `m`: the template, its groups filled from the
    /// match in its line.
    fn preview(p: *const ProjectPanel, arena: std.mem.Allocator, m: search.Match) ![]const u8 {
        const template = p.with.items;
        if (std.mem.indexOfScalar(u8, template, '$') == null) return template;
        const s = p.search orelse return template;
        var line = try Rope.init(arena, m.context);
        defer line.deinit();
        var matcher = try Regex.Matcher.init(arena, &s.re, .{});
        defer matcher.deinit();
        var it = matcher.iterator(&line, m.context_start);
        const span = (try it.next()) orelse return template;
        if (span.start != m.context_start) return template;
        return find.expand(arena, template, &s.re, &matcher, &line);
    }

    /// Replaces every match listed (the search must be done), then
    /// searches again; what happened goes in `note` (and is returned,
    /// in `arena`), as `author`. Null when there was nothing to replace
    /// or no files to do it in.
    pub fn replaceAll(p: *ProjectPanel, v: *View, arena: std.mem.Allocator, author: @import("Buffer.zig").Author) !?replace.Outcome {
        const s = p.search orelse return null;
        const fs = v.files orelse return null;
        if (!p.progress.done) {
            p.note = "Wait for the search to finish";
            return null;
        }
        var out = try replace.apply(arena, fs, p.root, &s.re, p.with.items, p.results.items, author);
        out.unlisted = p.progress.more;
        // The files are changed: what was done is reported even when the
        // search showing the new state can't start.
        p.restart(v) catch |e| std.log.scoped(.swala).warn("project search not run again after the replace: {t}", .{e});
        p.note = noteFor(&p.note_buf, out);
        return out;
    }

    fn noteFor(buf: []u8, out: replace.Outcome) []const u8 {
        var b: std.Io.Writer = .fixed(buf);
        b.print("Replaced {d} {s} in {d} {s}", .{ out.replaced, if (out.replaced == 1) "match" else "matches", out.files, if (out.files == 1) "file" else "files" }) catch return b.buffered();
        if (out.refused.len > 0) b.print("; {d} changed since the search, left alone", .{out.refused.len}) catch return b.buffered();
        if (out.unsaved.len > 0) b.print("; {d} not saved (see the log)", .{out.unsaved.len}) catch return b.buffered();
        if (out.unlisted > 0) b.print("; {d} past the limit not replaced", .{out.unlisted}) catch return b.buffered();
        return b.buffered();
    }

    /// Row `k`'s match as chosen (tests).
    pub fn choiceAt(p: *const ProjectPanel, k: usize) ?Choice {
        return p.choice(k);
    }

    fn choice(p: *const ProjectPanel, k: usize) ?Choice {
        const at = p.row(k) orelse return null;
        const fm = p.results.items[at.file];
        const m = fm.matches[at.match orelse return null];
        return .{ .path = fm.path, .start = m.start, .end = m.end, .version = fm.version, .serial = p.serials.get(fm.path) orelse 0 };
    }

    /// "12 matches in 3 files", with how far the search is.
    fn status(p: *const ProjectPanel, buf: []u8) []const u8 {
        if (p.invalid) return "Not a valid regular expression";
        if (p.note.len > 0) return p.note;
        if (p.search == null) return if (p.query.items.len == 0) "Type to search every file in the folder" else "";
        var matches: usize = 0;
        for (p.results.items) |fm| matches += fm.matches.len;
        const pr = p.progress;
        const more = if (pr.more > 0) std.fmt.bufPrint(buf[64..], " ({d} more not shown)", .{pr.more}) catch "" else "";
        const files = p.results.items.len;
        if (pr.done) return std.fmt.bufPrint(buf[0..64], "{d} {s} in {d} {s}{s}", .{ matches, if (matches == 1) "match" else "matches", files, if (files == 1) "file" else "files", more }) catch "";
        return std.fmt.bufPrint(buf[0..64], "{d} matches, searching {d}/{d} files", .{ matches, pr.searched, pr.files orelse 0 }) catch "";
    }

    /// The results as JSON for `project_results`: progress, then each
    /// match (`path`, `line` and `column` from 1, `text` its line).
    pub fn json(p: *ProjectPanel, gpa: std.mem.Allocator, arena: std.mem.Allocator) ![]const u8 {
        try p.poll(gpa);
        var out: std.Io.Writer.Allocating = .init(arena);
        var j: std.json.Stringify = .{ .writer = &out.writer };
        try j.beginObject();
        try j.objectField("done");
        try j.write(p.search == null or p.progress.done);
        try j.objectField("searched");
        try j.write(p.progress.searched);
        try j.objectField("more");
        try j.write(p.progress.more);
        try j.objectField("matches");
        try j.beginArray();
        for (p.results.items) |fm| for (fm.matches) |m| {
            try j.beginObject();
            try j.objectField("path");
            try j.write(fm.path);
            try j.objectField("line");
            try j.write(m.line + 1);
            try j.objectField("column");
            try j.write(m.column + 1);
            try j.objectField("text");
            try j.write(m.context);
            try j.endObject();
        };
        try j.endArray();
        try j.endObject();
        return out.written();
    }
};

/// `path` relative to `root` ("." or a folder, both relative to the
/// working folder), written alike; null when it isn't under it. With
/// the files open (`View.files`), real paths are compared instead.
pub fn relative(root: []const u8, path: []const u8) ?[]const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (std.mem.eql(u8, root, ".") or root.len == 0) return if (std.fs.path.isAbsolute(p)) null else p;
    const r = std.mem.trimEnd(u8, root, "/");
    if (p.len > r.len and std.mem.startsWith(u8, p, r) and p[r.len] == '/') return p[r.len + 1 ..];
    return null;
}
