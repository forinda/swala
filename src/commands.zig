// SPDX-License-Identifier: MIT

//! The command registry (#265): every command swala runs by name, with
//! a description and a JSON Schema (https://json-schema.org) of its
//! arguments, for agents and scripts to discover (`list_json`) and run
//! (`run`) as any author. Since #482 each command is one entry
//! (`commands/spec.zig`'s `Spec`) in its area's file under `commands/`;
//! `all` joins them, and the list, the palette and the dispatch are made
//! from it. The editor's own (`Editor.Command`) come from the union
//! (`commands/edit.zig`).

const std = @import("std");
const Editor = @import("Editor.zig");
const Buffer = @import("Buffer.zig");
const View = @import("view.zig").View;
const spec = @import("commands/spec.zig");

pub const Spec = spec.Spec;
pub const Error = spec.Error;

/// Every command, by area.
pub const all: []const Spec = &(@import("commands/edit.zig").commands ++
    @import("commands/navigation.zig").commands ++
    @import("commands/lsp.zig").commands ++
    @import("commands/files.zig").commands ++
    @import("commands/tabs.zig").commands ++
    @import("commands/panels.zig").commands ++
    @import("commands/layout.zig").commands ++
    @import("commands/changes.zig").commands ++
    @import("commands/git.zig").commands ++
    @import("commands/terminal.zig").commands ++
    @import("commands/settings.zig").commands ++
    @import("commands/plugins.zig").commands ++
    @import("commands/notebook.zig").commands ++
    @import("commands/debug.zig").commands ++
    @import("commands/composer.zig").commands);

comptime {
    @setEvalBranchQuota(200_000);
    for (all, 0..) |a, i| {
        checkPlain(a.description);
        for (all[0..i]) |b| if (std.mem.eql(u8, a.name, b.name)) @compileError("two commands named " ++ a.name);
    }
}

/// `all`'s index by name.
const by_name: std.StaticStringMap(u16) = blk: {
    @setEvalBranchQuota(200_000);
    var kvs: [all.len]struct { []const u8, u16 } = undefined;
    for (all, 0..) |s, i| kvs[i] = .{ s.name, i };
    break :blk .initComptime(kvs);
};

/// Command `name`'s entry; null when none has it.
pub fn find(name: []const u8) ?*const Spec {
    return &all[by_name.get(name) orelse return null];
}

/// Every command as a JSON array of `{"name", "description", "args"}`,
/// `args` a JSON Schema of its arguments object.
pub const list_json: []const u8 = blk: {
    @setEvalBranchQuota(200_000);
    var out: []const u8 = "[";
    for (all, 0..) |c, i| out = out ++ (if (i > 0) "," else "") ++ "{\"name\":\"" ++ c.name ++ "\",\"description\":\"" ++ c.description ++ "\",\"args\":" ++ c.args ++ "}";
    break :blk out ++ "]";
};

fn checkPlain(comptime text: []const u8) void {
    for (text) |c| if (c == '"' or c == '\\' or c < 0x20) @compileError("a description with a character JSON would need escaped: " ++ text);
}

pub const Described = struct { name: []const u8, description: []const u8 };

/// The commands that run with no arguments (none required), with their
/// descriptions: what a command palette offers.
pub const no_args: []const Described = blk: {
    @setEvalBranchQuota(200_000);
    var out: []const Described = &.{};
    for (all) |c| if (std.mem.indexOf(u8, c.args, "\"required\"") == null) {
        out = out ++ [_]Described{.{ .name = c.name, .description = c.description }};
    };
    break :blk out;
};

/// What the command palette lists: a command and its title, and whether
/// it's offered now (`Spec.shown`).
pub const Titled = struct { name: []const u8, title: []const u8, shown: ?*const fn (v: *const View) bool = null };

/// The commands the palette lists: those needing no arguments with a
/// title, in `all`'s order.
pub const palette: []const Titled = blk: {
    @setEvalBranchQuota(200_000);
    var out: []const Titled = &.{};
    for (all) |c| if (std.mem.indexOf(u8, c.args, "\"required\"") == null) if (c.title) |t| {
        out = out ++ [_]Titled{.{ .name = c.name, .title = t, .shown = c.shown }};
    };
    break :blk out;
};

/// Why a remote client (`swala --remote`) may not run `s` here, in words;
/// null: it may. A client names whatever author it likes, the local one
/// too, so this doesn't look at the author: `run`'s check comes after.
pub fn remoteRefusal(v: *View, s: *const Spec, pipe: @import("config.zig").Pipe) ?[]const u8 {
    return switch (s.who) {
        .anyone => null,
        .person => "only the person at swala's window may do that",
        .trusted_folder => if (v.trust.trusts(v.project.root)) null else "only in a trusted folder (Trust Folder in swala's window)",
        .trusted_repo => if (@import("view/stashes.zig").folderTrusted(v)) null else "only in a trusted folder and repository (Trust Folder in swala's window)",
        .pipe => if (pipe == .agents) null else "only when config.json's pipe is \"agents\" (\"user\" allows swala's window alone)",
    };
}

/// Whether `s` isn't `author`'s to run here. The person at the window
/// may run any (piping has its own rule, `piping.allowed`).
pub fn refused(v: *View, s: *const Spec, author: Buffer.Author) bool {
    if (author == Buffer.local) return false;
    return switch (s.who) {
        .anyone, .pipe => false,
        .person => true,
        .trusted_folder => !v.trust.trusts(v.project.root),
        .trusted_repo => !@import("view/stashes.zig").folderTrusted(v),
    };
}

/// Runs the command `name` with `args` (an object, or null for none) as
/// `author`. Arguments are untrusted: what doesn't fit is `BadArguments`.
/// `arena` holds what parsing the arguments needs, and the result: JSON,
/// or null for commands that give none.
pub fn run(v: *View, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Error!?[]const u8 {
    const given: std.json.Value = args orelse .{ .object = .empty };
    if (given != .object) return error.BadArguments;
    const s = find(name) orelse return error.UnknownCommand;
    if (refused(v, s, author)) return error.NotAllowed;
    return s.run(v, .{ .arena = arena, .author = author, .name = name, .args = given.object });
}

const testing = std.testing;

test "the palette lists the commands that need no arguments" {
    for ([_][]const u8{ "undo", "redo", "select_all", "find_next", "save", "add_cursor" }) |n| {
        for (no_args) |c| {
            if (std.mem.eql(u8, c.name, n)) break;
        } else return error.TestMissing;
    }
    for (no_args) |c| for ([_][]const u8{ "move", "insert", "set_option", "find", "replace_all" }) |n|
        try testing.expect(!std.mem.eql(u8, c.name, n));
}

test "the list names every command, with its arguments as a JSON Schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), list_json, .{});
    try testing.expectEqual(all.len, list.array.items.len);
    var found: usize = 0;
    for (list.array.items) |e| {
        try testing.expect(e.object.get("description").?.string.len > 0);
        const name = e.object.get("name").?.string;
        const args = e.object.get("args").?.object;
        try testing.expectEqualStrings("object", args.get("type").?.string);
        if (std.mem.eql(u8, name, "insert")) {
            found += 1;
            try testing.expectEqualStrings("string", args.get("properties").?.object.get("text").?.object.get("type").?.string);
            try testing.expectEqualStrings("text", args.get("required").?.array.items[0].string);
        } else if (std.mem.eql(u8, name, "move")) {
            found += 1;
            const motion = args.get("properties").?.object.get("motion").?.object.get("enum").?.array.items;
            try testing.expectEqualStrings("left", motion[0].string);
            // `extend` has a default: optional.
            try testing.expectEqual(1, args.get("required").?.array.items.len);
        } else if (std.mem.eql(u8, name, "set_option")) {
            found += 1;
            try testing.expectEqualStrings("tab_width", args.get("properties").?.object.get("name").?.object.get("enum").?.array.items[0].string);
        } else if (std.mem.eql(u8, name, "decorate")) {
            found += 1;
            const items = args.get("properties").?.object.get("items").?.object;
            try testing.expectEqualStrings("array", items.get("type").?.string);
            const item = items.get("items").?.object;
            try testing.expectEqualStrings("object", item.get("type").?.string);
            try testing.expect(item.get("properties").?.object.get("tone").?.object.get("enum").?.array.items.len == 5);
            try testing.expectEqual(2, item.get("required").?.array.items.len); // from, to
        } else if (std.mem.eql(u8, name, "clear_decorations")) {
            found += 1;
        }
    }
    try testing.expectEqual(5, found);
}

fn testView(gpa: std.mem.Allocator, editor: *Editor) !View {
    return View.init(gpa, &.{}, editor);
}

fn parse(arena: std.mem.Allocator, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
}

test "run: an editor command as any author; unknown names and bad arguments are refused" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = try Editor.init(gpa, "abc");
    defer editor.deinit();
    var view = try testView(gpa, &editor);
    defer view.deinit();
    const agent: Buffer.Author = 7;
    _ = try run(&view, a, agent, "move", try parse(a, "{\"motion\": \"doc_end\"}"));
    _ = try run(&view, a, agent, "insert", try parse(a, "{\"text\": \"!\"}"));
    // The user's caret didn't move with the agent's.
    _ = try run(&view, a, Buffer.local, "insert", try parse(a, "{\"text\": \"<\"}"));
    // No arguments: as `{}`; undo is the agent's own.
    _ = try run(&view, a, agent, "undo", null);
    const text = try editor.buffer.text.dupe(gpa, 0, editor.buffer.text.len());
    defer gpa.free(text);
    try testing.expectEqualStrings("<abc", text);
    try testing.expectError(error.UnknownCommand, run(&view, a, agent, "launch", null));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", null));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", try parse(a, "{\"text\": 5}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "move", try parse(a, "{\"motion\": \"sideways\"}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", try parse(a, "{\"text\": \"x\", \"extra\": 1}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "undo", try parse(a, "[]")));
}

test "run: set_option and save" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "x" });
    var doc = try @import("Document.zig").open(gpa, testing.io, tmp.dir, "f.txt");
    defer doc.deinit();
    var view = try testView(gpa, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    defer @import("lines.zig").setTabWidth(4);
    _ = try run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"line_numbers\", \"value\": false}"));
    try testing.expect(!view.options.line_numbers);
    try testing.expectError(error.BadArguments, run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"tab_width\", \"value\": 99}")));
    try testing.expectError(error.BadArguments, run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"colour\", \"value\": 1}")));
    // Set to what config.json already says: the window goes there, from
    // wherever the keys took it (#206 review).
    view.window_zoom = 130;
    _ = try run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"window_zoom\", \"value\": 100}"));
    try testing.expectEqual(100, view.window_zoom);
    _ = try run(&view, a, Buffer.local, "insert", try parse(a, "{\"text\": \"y\"}"));
    _ = try run(&view, a, Buffer.local, "save", null);
    const saved = try tmp.dir.readFileAlloc(testing.io, "f.txt", gpa, .limited(64));
    defer gpa.free(saved);
    try testing.expectEqualStrings("yx", saved);
}

test "run: a selection command answers with what it did; a preview with its edits" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = try Editor.init(gpa, "a=1\nb=2\n");
    defer editor.deinit();
    var view = try testView(gpa, &editor);
    defer view.deinit();
    const agent: Buffer.Author = 7;
    _ = try run(&view, a, agent, "select_all", null);
    try testing.expectEqualStrings(
        \\{"selections_before":1,"selections":2,"changed":0,"text":"1 selection, now 2"}
    , (try run(&view, a, agent, "split_lines", null)).?);
    try testing.expectEqualStrings(
        \\{"selections_before":2,"selections":2,"changed":2,"text":"Would replace 2","preview":[{"from":0,"to":3,"old":"a=1","new":"1=a"},{"from":4,"to":7,"old":"b=2","new":"2=b"}]}
    , (try run(&view, a, agent, "replace_in_selections", try parse(a, "{\"pattern\": \"(\\\\w)=(\\\\d)\", \"with\": \"$2=$1\", \"preview\": true}"))).?);
    try testing.expectEqual(null, try run(&view, a, agent, "select_all", null));
    try testing.expectError(error.NothingLeft, run(&view, a, agent, "keep_matching", try parse(a, "{\"pattern\": \"z\"}")));
    // A preview of text that isn't UTF-8 is still JSON: U+FFFD (review).
    const edits = [_]Editor.PreviewEdit{.{ .from = 0, .to = 2, .old = "\xffx", .new = "y" }};
    const answer = try @import("commands/edit.zig").summaryJson(a, .{ .selections_before = 1, .selections = 1, .changed = 1, .preview = &edits }, .{ .replace_in_selections = .{ .preview = true } });
    try testing.expect(std.unicode.utf8ValidateSlice(answer));
    try testing.expect(std.mem.indexOf(u8, answer, "\"old\":\"\u{FFFD}x\"") != null);
    // In the list, with their schemas; the palette has them (all defaulted).
    for ([_][]const u8{ "select_matches", "number_selections", "replace_in_selections", "split_lines" }) |n| {
        for (no_args) |c| {
            if (std.mem.eql(u8, c.name, n)) break;
        } else return error.TestMissing;
    }
}

test "#57 review: save on an untitled document says it isn't saved: the window asks where" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try @import("Document.zig").untitled(gpa, testing.io, tmp.dir);
    defer doc.deinit();
    var view = try testView(gpa, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    try testing.expectError(error.Untitled, run(&view, arena.allocator(), Buffer.local, "save", null));
    try testing.expect(view.save_wanted);
}
