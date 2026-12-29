// SPDX-License-Identifier: MIT
//! Panels and pages (#482's area): problems, output, project search, welcome, about, Markdown preview.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");

fn movePanel(v: *View, c: Call) Error!?[]const u8 {
    const PanelPosition = @import("../config.zig").PanelPosition;
    const p = c.args.get("position") orelse std.json.Value.null;
    if (c.args.count() > 1 or (c.args.count() == 1 and c.args.get("position") == null)) return error.BadArguments;
    if (p == .null) {
        if (c.author != Buffer.local) return try std.json.Stringify.valueAlloc(c.arena, .{ .refused = "Name a position: bottom, left or right." }, .{});
        v.openPalette(.panel_position) catch return error.OutOfMemory;
        return null;
    }
    if (p != .string) return error.BadArguments;
    v.movePanel(std.meta.stringToEnum(PanelPosition, p.string) orelse return error.BadArguments);
    return null;
}

fn moveView(v: *View, c: Call) Error!?[]const u8 {
    const cfg = @import("../config.zig");
    const places = @import("../view/places.zig");
    var it = c.args.iterator();
    while (it.next()) |e| if (!std.mem.eql(u8, e.key_ptr.*, "view") and !std.mem.eql(u8, e.key_ptr.*, "place")) return error.BadArguments;
    const view = c.args.get("view") orelse std.json.Value.null;
    const place = c.args.get("place") orelse std.json.Value.null;
    if ((view != .null and view != .string) or (place != .null and place != .string)) return error.BadArguments;
    // Each one given read first (#606 review): a bad one opens no picker.
    if (view == .string and std.meta.stringToEnum(cfg.ViewId, view.string) == null) return error.BadArguments;
    if (place == .string and std.meta.stringToEnum(cfg.ViewPlace, place.string) == null) return error.BadArguments;
    if (view == .null or place == .null) {
        if (c.author != Buffer.local) return try std.json.Stringify.valueAlloc(c.arena, .{ .refused = "Name a view (explorer, search, source_control, outline, run_and_debug, composer, plugins, terminal) and a place (primary, secondary, panel)." }, .{});
        v.move_view_pick = if (view == .string) std.meta.stringToEnum(cfg.ViewId, view.string) orelse return error.BadArguments else null;
        v.openPalette(if (v.move_view_pick == null) .move_view else .move_view_place) catch return error.OutOfMemory;
        return null;
    }
    const id = std.meta.stringToEnum(cfg.ViewId, view.string) orelse return error.BadArguments;
    const to = std.meta.stringToEnum(cfg.ViewPlace, place.string) orelse return error.BadArguments;
    // The person's: shown there and given the keys. An agent's moves
    // it, the keys left where they are (a shell or the composer's box
    // never given them by an agent).
    const person = c.author == Buffer.local;
    (if (person) places.moveShown(v, id, to) else places.move(v, id, to)) catch |e| switch (e) {
        error.NotAllowed => return try std.json.Stringify.valueAlloc(c.arena, .{ .refused = try std.fmt.allocPrint(c.arena, "The {s} can't go in the panel: only the Terminal and the Composer do.", .{places.titleOf(id)}) }, .{}),
        else => |x| return x,
    };
    return null;
}

pub const commands = [_]Spec{
    .{
        .name = "search_project",
        .title = null,
        .description = "Search every file in the folder (ignore rules apply) for `query`, as the project search panel does; read the results with project_results.",
        .args = spec.schema(struct { query: []const u8, regex: bool = false, case_sensitive: bool = false, whole_word: bool = false, files: []const u8 = "" }),
        .run = searchProject,
        .action = false,
    },
    .{
        .name = "replace_project",
        .title = null,
        .description = "Replace every match of the finished project search with `with` ($1, ${name} fill from groups), one undo step per file; files changed since the search are left alone. Returns what changed.",
        .args = spec.schema(struct { with: []const u8 }),
        .run = replaceProject,
        .action = false,
    },
    .{
        .name = "project_results",
        .title = null,
        .description = "The project search's results so far: done, files searched, matches (path, line, column, text).",
        .run = projectResults,
        .action = false,
    },
    .{
        .name = "toggle_problems",
        .title = "Toggle Problems",
        .description = "Show or hide the problems panel: the errors, warnings and infos of the open files.",
        .run = simple(View.toggleProblems),
        .in_fields = true,
        .over_terminal = true,
    },
    .{
        .name = "focus_problems",
        .title = "Focus Problems",
        .description = "Show the problems panel and give it the keys.",
        .run = simple(View.focusProblems),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+m"},
    },
    .{
        .name = "toggle_output",
        .title = "Toggle Output",
        .description = "Show or hide Output: what swala, its language servers and its plugins said.",
        .run = simple(View.toggleOutput),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+k ctrl+h"},
    },
    .{
        .name = "toggle_panel",
        .title = "Toggle Panel",
        .description = "Show or hide the bottom panel, on the tab shown last (the terminal included).",
        .run = simple(View.togglePanel),
        // Its last tab may be the terminal: a shell taking the keys, the
        // person's alone, as `toggle_terminal`.
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+j"},
    },
    .{
        .name = "toggle_maximized_panel",
        .title = "Toggle Maximized Panel",
        .description = "Give the bottom panel the text's room, or give it back (shows the panel on its last tab when hidden).",
        .run = simple(View.toggleMaximizedPanel),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
    },
    .{
        .name = "move_panel",
        .title = "Panel Position…",
        .description = "Put the panel (Problems, Output, Terminal…) at `position`: bottom, left or right of the editor, written as `panel.position` in the user's config.json; with none, the palette lists the three (the person's window only: an agent or remote client names one).",
        .args = spec.schema(struct { position: ?@import("../config.zig").PanelPosition = null }),
        .run = movePanel,
        .opens_palette = true,
        .in_fields = true,
        .over_terminal = true,
    },
    .{
        .name = "move_view",
        .title = "Move View…",
        .description = "Move a view to a place: `view` explorer, search, source_control, outline, run_and_debug, composer, plugins or terminal; `place` primary (the side bar left of the editor), secondary (right of it) or panel (the terminal and composer only). Kept as `layout.views` in the user's config.json; it keeps what it holds (results, shells, a running session). With none, the palette asks (the person's window only: an agent or remote client names both).",
        .args = spec.schema(struct { view: ?@import("../config.zig").ViewId = null, place: ?@import("../config.zig").ViewPlace = null }),
        .run = moveView,
        .opens_palette = true,
        .in_fields = true,
        .over_terminal = true,
    },
    .{
        .name = "toggle_primary_side_bar",
        .title = "Toggle Primary Side Bar",
        .description = "Hide the side bar left of the editor, or show the view it hid again (the Explorer at first).",
        .run = simple(View.togglePrimarySideBar),
        // The terminal may live there: a shell given the keys is the
        // person's alone, as toggle_terminal (#497 review).
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
    },
    .{
        .name = "markdown_preview",
        .title = "Open Markdown Preview to the Side",
        .description = "The shown Markdown file's preview in a new editor group right of the text, following its scroll; the keys stay with the text.",
        .run = simple(View.markdownPreview),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+k v"},
    },
    .{
        .name = "markdown_preview_toggle",
        .title = "Toggle Markdown Preview",
        .description = "The shown Markdown file's preview in the text's place, or the text again.",
        .run = simple(View.toggleMarkdownPreview),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+shift+v"},
    },
    .{
        .name = "show_welcome",
        .title = "Welcome",
        .description = "Show the Welcome tab: ways to start and the folders and files opened lately.",
        .run = simple(View.showWelcome),
        .in_fields = true,
    },
    .{
        .name = "show_about",
        .title = "About swala",
        .description = "Show the About swala tab: swala, its build and the system, as swala --info prints them, with a Copy button.",
        .run = simple(View.showAbout),
        .in_fields = true,
    },
    .{
        .name = "show_release_notes",
        .title = "What's New",
        .description = "Show What's New: the release notes built into this swala, its version's first and those before it, in the About tab's place.",
        .run = simple(View.showReleaseNotes),
        .in_fields = true,
    },
    .{
        .name = "release_notes",
        .title = null,
        .description = "The release notes built into this swala as JSON: each version (newest first, up to this one), its date and its items. With since (a version), only those after it.",
        .args = spec.schema(struct { since: []const u8 = "" }),
        .run = releaseNotes,
        .action = false,
    },
    .{
        .name = "problems",
        .title = null,
        .description = "The errors, warnings and infos of the open files, from every source: path, line and column (from 1, columns in code points), severity, message, source.",
        .run = problems,
        .action = false,
    },
};

fn problems(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    const p = @import("../problems_panel.zig");
    return try p.json(c.arena, try p.collect(c.arena, try p.docsOf(c.arena, v.files, v.document)));
}

fn searchProject(v: *View, c: Call) Error!?[]const u8 {
    const o = c.args;
    const q = o.get("query") orelse return error.BadArguments;
    if (q != .string or q.string.len == 0) return error.BadArguments;
    // Every argument checked before anything changes.
    var it = o.iterator();
    while (it.next()) |kv| {
        const known = for ([_][]const u8{ "query", "regex", "case_sensitive", "whole_word", "files" }) |k| {
            if (std.mem.eql(u8, k, kv.key_ptr.*)) break true;
        } else false;
        if (!known) return error.BadArguments;
    }
    var flags: [3]bool = .{ false, false, false };
    inline for (.{ "regex", "case_sensitive", "whole_word" }, &flags) |flag, *on| {
        if (o.get(flag)) |b| on.* = if (b == .bool) b.bool else return error.BadArguments;
    }
    var files: []const u8 = "";
    if (o.get("files")) |g| files = if (g == .string) g.string else return error.BadArguments;
    var p = &v.project;
    p.regex, p.case_sensitive, p.whole_word = flags;
    const gpa = v.editor.gpa;
    p.query.clearRetainingCapacity();
    try p.query.appendSlice(gpa, q.string);
    p.files.clearRetainingCapacity();
    try p.files.appendSlice(gpa, files);
    // The side bar left as it is (#488): the person's.
    p.restart(v) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.scoped(.swala).warn("search_project: {t}", .{e});
            return error.NotStarted;
        },
    };
    if (p.invalid) return error.BadArguments;
    return "{\"started\":true}";
}

fn replaceProject(v: *View, c: Call) Error!?[]const u8 {
    const o = c.args;
    const with = o.get("with") orelse return error.BadArguments;
    if (with != .string or o.count() != 1) return error.BadArguments;
    const p = &v.project;
    if (p.search == null) return error.BadArguments; // nothing searched
    try p.poll(v.editor.gpa);
    if (!p.progress.done) return error.Busy;
    p.with.clearRetainingCapacity();
    try p.with.appendSlice(v.editor.gpa, with.string);
    const ran = p.replaceAll(v, c.arena, c.author) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.scoped(.swala).warn("replace_project: {t}", .{e});
            return error.NotStarted;
        },
    };
    const out = ran orelse return error.NotStarted; // no files to edit
    return std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(out, .{})}) catch return error.OutOfMemory;
}

fn projectResults(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return v.project.json(v.editor.gpa, c.arena) catch return error.OutOfMemory; // writing to memory
}

/// `release_notes` (#586): the built-in changelog's sections as JSON.
fn releaseNotes(_: *View, c: Call) Error!?[]const u8 {
    const rn = @import("../release_notes.zig");
    if (c.args.count() > @intFromBool(c.args.contains("since"))) return error.BadArguments;
    const since_text = if (c.args.get("since")) |x| (if (x == .string) x.string else return error.BadArguments) else "";
    const since: ?rn.Version = if (since_text.len == 0) .{ .major = 0, .minor = 0, .patch = 0 } else rn.Version.parse(since_text) orelse return error.BadArguments;
    const all = try rn.sections(c.arena, rn.changelog);
    const current = rn.Version.parse(@import("build_options").version) orelse return try rn.json(c.arena, all);
    const upto = if (rn.has(all, current) or all.len == 0) current else all[0].version;
    return try rn.json(c.arena, try rn.pick(c.arena, all, since, upto));
}
