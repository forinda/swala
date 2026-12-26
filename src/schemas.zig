// SPDX-License-Identifier: MIT

//! swala's own JSON schemas (#505), served to the JSON language server as
//! `swala://schemas/<name>.json` (`lsp/schemas.zig`) and offered for
//! swala's files that have no `$schema`: `config.json` (made from the
//! shipped `assets/config.json`: each setting, its comment as its
//! description, a type from its default), `keymap.json` (every command a
//! key can run, `null` to unbind), `plugin.json`, `.swala/launch.json`
//! and theme files (written by hand in `schemas/`).
//!
//! Spec: https://json-schema.org/draft-07/json-schema-release-notes
//! (`allowComments` and `allowTrailingCommas` are VS Code's JSON
//! service's own).
// ponytail: plugin, launch and theme schemas written by hand; generated
// from their parsers when they drift.

const std = @import("std");
const config = @import("config.zig");
const keymap = @import("keymap.zig");
const Editor = @import("Editor.zig");
const commands = @import("commands.zig");
const Own = @import("lsp/schemas.zig").Own;

/// `o`'s schema, in `gpa` (the hand-written ones are copied).
pub fn text(gpa: std.mem.Allocator, o: Own) error{OutOfMemory}![]u8 {
    return switch (o) {
        .config => configSchema(gpa, @embedFile("shipped_config")),
        .keymap => keymapSchema(gpa),
        .plugin => gpa.dupe(u8, @embedFile("schemas/plugin.json")),
        .launch => gpa.dupe(u8, @embedFile("schemas/launch.json")),
        .theme => gpa.dupe(u8, @embedFile("schemas/theme.json")),
    };
}

/// A setting read from the shipped config.json: its key, the comment
/// above it, its default's JSON type (null for `null` and strings, which
/// take other forms too: `theme`'s `{ "light", "dark" }`).
const Setting = struct { key: []const u8, description: []const u8, kind: ?[]const u8, default: []const u8 };

/// The schema of config.json from `shipped` (comments over each
/// top-level key, `// ` lines; a key straight after another without
/// its own shares its comment).
pub fn configSchema(gpa: std.mem.Allocator, shipped: []const u8) error{OutOfMemory}![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(Setting) = .empty;
    var comment: std.ArrayList(u8) = .empty;
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, shipped, '\n');
    var depth: i32 = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trim(u8, line, " ");
        if (depth == 1 and std.mem.startsWith(u8, t, "//")) {
            if (comment.items.len > 0) try comment.append(a, ' ');
            try comment.appendSlice(a, std.mem.trim(u8, t[2..], " "));
        } else if (depth == 1 and t.len == 0) {
            comment.clearRetainingCapacity();
            last = "";
        } else if (depth == 1 and std.mem.startsWith(u8, t, "\"")) {
            const end = std.mem.indexOfScalarPos(u8, t, 1, '"') orelse continue;
            const key = t[1..end];
            const value = std.mem.trimEnd(u8, std.mem.trim(u8, t[end + 1 ..], " :"), ",");
            const description = if (comment.items.len > 0) try a.dupe(u8, comment.items) else last;
            const kind: ?[]const u8 = if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")) "boolean" else if (value.len > 0 and (std.ascii.isDigit(value[0]) or value[0] == '-')) "number" else if (std.mem.startsWith(u8, value, "{")) "object" else null;
            try list.append(a, .{ .key = key, .description = description, .kind = kind, .default = value });
            last = description;
            comment.clearRetainingCapacity();
        }
        for (t) |c| switch (c) {
            '{', '[' => depth += 1,
            '}', ']' => depth -= 1,
            else => {},
        };
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var s: std.json.Stringify = .{ .writer = w };
    write(&s, list.items) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(s: *std.json.Stringify, list: []const Setting) !void {
    try s.beginObject();
    try field(s, "$schema", "http://json-schema.org/draft-07/schema#");
    try field(s, "title", "swala config.json");
    try field(s, "description", "swala's settings (docs/configuring.md). Plugins' settings, dotted under their id, are allowed too.");
    try s.objectField("allowComments");
    try s.write(true);
    try s.objectField("allowTrailingCommas");
    try s.write(true);
    try field(s, "type", "object");
    try s.objectField("properties");
    try s.beginObject();
    for (list) |st| {
        try s.objectField(st.key);
        try s.beginObject();
        try field(s, "description", st.description);
        if (st.kind) |k| try field(s, "type", k);
        // The default as written: a JSON value (or `{` for one spanning lines).
        if (std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, st.default, .{})) |v| {
            defer v.deinit();
            try s.objectField("default");
            try s.write(v.value);
        } else |_| {}
        try s.endObject();
    }
    try s.endObject();
    try s.endObject();
}

fn field(s: *std.json.Stringify, name: []const u8, value: []const u8) !void {
    try s.objectField(name);
    try s.write(value);
}

/// The names a keymap.json binding takes as a string: the keymap's
/// actions without a value (not its own `command` and `option`).
const as_string: []const []const u8 = blk: {
    @setEvalBranchQuota(400_000);
    const u = @typeInfo(keymap.Action).@"union";
    var names: [u.field_names.len][]const u8 = undefined;
    var n = 0;
    for (u.field_names, u.field_types) |name, T| if (T == void) {
        names[n] = name;
        n += 1;
    };
    const done = names[0..n].*;
    break :blk &done;
};

/// The names an object binding takes (#556 review): the editor's
/// commands, with their arguments, and `set_option`.
const as_object: []const []const u8 = blk: {
    const editor = std.meta.fieldNames(Editor.Command);
    var names: [editor.len + 1][]const u8 = undefined;
    for (editor, 0..) |name, i| names[i] = name;
    names[editor.len] = "set_option";
    const done = names;
    break :blk &done;
};

/// A command's description by name, or "".
fn describe(name: []const u8) []const u8 {
    for (commands.all) |c| if (std.mem.eql(u8, c.name, name)) return c.description;
    return "";
}

/// The schema of keymap.json: each key a command's name, an object of
/// one command and its arguments, or `null`.
pub fn keymapSchema(gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    writeKeymap(&s) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeKeymap(s: *std.json.Stringify) !void {
    try s.beginObject();
    try field(s, "$schema", "http://json-schema.org/draft-07/schema#");
    try field(s, "title", "swala keymap.json");
    try field(s, "description", "Keys bound over the preset's (docs/keys.md): \"ctrl+shift+s\": \"save\", a chord's strokes separated by a space, null to unbind.");
    try s.objectField("allowComments");
    try s.write(true);
    try s.objectField("allowTrailingCommas");
    try s.write(true);
    try field(s, "type", "object");
    try s.objectField("additionalProperties");
    try s.beginObject();
    try s.objectField("anyOf");
    try s.beginArray();
    {
        try s.beginObject();
        try field(s, "type", "null");
        try field(s, "description", "Unbinds the key.");
        try s.endObject();
    }
    {
        try s.beginObject();
        try s.objectField("enum");
        try s.write(as_string);
        try s.objectField("enumDescriptions");
        try s.beginArray();
        for (as_string) |n| try s.write(describe(n));
        try s.endArray();
        try s.endObject();
    }
    {
        try s.beginObject();
        try field(s, "type", "object");
        try field(s, "description", "A command and its arguments: { \"add_cursor\": {} }.");
        try s.objectField("minProperties");
        try s.write(1);
        try s.objectField("maxProperties");
        try s.write(1);
        try s.objectField("propertyNames");
        try s.beginObject();
        try s.objectField("enum");
        try s.write(as_object);
        try s.endObject();
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
}

const testing = std.testing;

test "the config schema (#505) names every setting, each with a description and its default's type" {
    const t = try text(testing.allocator, .config);
    defer testing.allocator.free(t);
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, t, .{});
    defer v.deinit();
    try testing.expect(v.value.object.get("allowComments").?.bool);
    const props = v.value.object.get("properties").?.object;
    try testing.expectEqual(config.settings.len, props.count());
    for (config.settings) |k| {
        const p = props.get(k) orelse return error.Missing;
        try testing.expect(p.object.get("description").?.string.len > 0);
    }
    try testing.expectEqualStrings("number", props.get("tab_width").?.object.get("type").?.string);
    try testing.expectEqual(4, props.get("tab_width").?.object.get("default").?.integer);
    try testing.expectEqualStrings("boolean", props.get("hot_exit").?.object.get("type").?.string);
    try testing.expectEqualStrings("object", props.get("languages").?.object.get("type").?.string);
    // A string or null takes other forms: no type said.
    try testing.expect(props.get("theme").?.object.get("type") == null);
    // A key sharing the comment above the one before it.
    try testing.expectEqualStrings(props.get("ui_font").?.object.get("description").?.string, props.get("ui_font_size").?.object.get("description").?.string);
}

test "the keymap schema (#505): every action by name, null, or one editor command with arguments" {
    const t = try text(testing.allocator, .keymap);
    defer testing.allocator.free(t);
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, t, .{});
    defer v.deinit();
    const any = v.value.object.get("additionalProperties").?.object.get("anyOf").?.array.items;
    const names = any[1].object.get("enum").?.array.items;
    var found: usize = 0;
    for (names) |n| {
        if (std.mem.eql(u8, n.string, "save") or std.mem.eql(u8, n.string, "toggle_panel")) found += 1;
        try testing.expect(!std.mem.eql(u8, n.string, "command"));
        try testing.expect(!std.mem.eql(u8, n.string, "set_option"));
    }
    try testing.expectEqual(2, found);
    try testing.expectEqual(names.len, any[1].object.get("enumDescriptions").?.array.items.len);
}

test "the keymap schema (#556 review): each name its string form offers binds as a string; its object form names an editor command or set_option" {
    const t = try text(testing.allocator, .keymap);
    defer testing.allocator.free(t);
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, t, .{});
    defer v.deinit();
    const any = v.value.object.get("additionalProperties").?.object.get("anyOf").?.array.items;
    for (any[1].object.get("enum").?.array.items) |n| {
        _ = keymap.Keymap.actionOf(testing.allocator, n) catch |e| {
            std.debug.print("{s}: {t}\n", .{ n.string, e });
            return e;
        };
    }
    var set_option = false;
    for (any[2].object.get("propertyNames").?.object.get("enum").?.array.items) |n| {
        if (std.mem.eql(u8, n.string, "set_option")) {
            set_option = true;
            continue;
        }
        const known = for (std.meta.fieldNames(Editor.Command)) |f| {
            if (std.mem.eql(u8, f, n.string)) break true;
        } else false;
        try testing.expect(known);
    }
    try testing.expect(set_option);
}

test "every own schema (#505) is JSON" {
    for (std.enums.values(Own)) |o| {
        const t = try text(testing.allocator, o);
        defer testing.allocator.free(t);
        const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, t, .{});
        v.deinit();
    }
}
