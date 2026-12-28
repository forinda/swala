// SPDX-License-Identifier: MIT

//! The user's keymap.json edited one binding at a time (#583), for the
//! Keyboard Shortcuts page: a binding set, unbound (`null`, which takes a
//! preset's key away) or reset (taken out of the file, so the keys below
//! apply again). Keys are matched by the strokes they name, however the
//! file spells them ("Ctrl+S" and "ctrl+s" are one binding); comments and
//! the other bindings are kept (`jsonc.setKey`/`removeKey`). The file is
//! untrusted: one that isn't a JSON object is refused and never written.
//! The format: `keymap.zig`.

const std = @import("std");
const jsonc = @import("jsonc.zig");
const keymap = @import("keymap.zig");

/// What to do with a binding.
pub const Change = union(enum) {
    /// Bind to this action, as keymap.json's value (JSON text:
    /// `"save"`, `{"insert": {"text": "x"}}`).
    bind: []const u8,
    /// `null`: the keys do nothing, the preset's binding taken away.
    unbind,
    /// Taken out of the file: what's below (the preset's) applies.
    reset,
};

/// One binding's change: its keys (any spelling) and what to do.
pub const Edit = struct { keys: []const u8, change: Change };

pub const Error = error{ OutOfMemory, Broken, InvalidBinding };

/// keymap.json's `text` with the binding of `keys` changed: every member
/// naming the same strokes taken out, then (unless reset) `keys` set to
/// the change's value. Owned by `gpa`. `error.Broken` when `text` isn't
/// a JSON object (empty text is a new one); `error.InvalidBinding` when
/// `keys` aren't keys swala knows.
pub fn edited(gpa: std.mem.Allocator, text: []const u8, keys: []const u8, change: Change) Error![]u8 {
    const want = try keymap.parseKeys(keys);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out = try gpa.dupe(u8, text);
    errdefer gpa.free(out);
    if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(arena.allocator(), text, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return error.Broken,
        };
        if (root != .object) return error.Broken;
        // Every spelling of the same strokes taken out but the last,
        // which a change rewrites in place, its comments kept (#593
        // review).
        var last: ?[]const u8 = null;
        for (root.object.keys()) |k| {
            const strokes = keymap.parseKeys(k) catch continue;
            if (keymap.sameStrokes(strokes.slice(), want.slice())) last = k;
        }
        for (root.object.keys()) |k| {
            const strokes = keymap.parseKeys(k) catch continue;
            if (!keymap.sameStrokes(strokes.slice(), want.slice())) continue;
            if (change != .reset and std.mem.eql(u8, k, last.?)) continue;
            const next = try fileOp(jsonc.removeKey(gpa, out, k));
            gpa.free(out);
            out = next;
        }
        if (change != .reset) if (last) |k| {
            const value = if (change == .bind) change.bind else "null";
            if (try fileOpMaybe(jsonc.replaceMember(gpa, out, k, keys, value))) |next| {
                gpa.free(out);
                return next;
            }
        };
    }
    const value = switch (change) {
        .bind => |v| v,
        .unbind => "null",
        .reset => return out,
    };
    const next = try fileOp(jsonc.setKey(gpa, out, keys, value));
    gpa.free(out);
    return next;
}

/// `fileOp` for an edit that may find nothing to change.
fn fileOpMaybe(r: jsonc.Error!?[]u8) Error!?[]u8 {
    return r catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError => error.Broken,
    };
}

/// A jsonc edit's result, its syntax error the file's being broken.
fn fileOp(r: jsonc.Error![]u8) Error![]u8 {
    return r catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError => error.Broken,
    };
}

/// `edited` on the user's keymap.json in the folder at `user_path` (made
/// when missing), written whole and atomically. `error.NoHome` without a
/// user folder.
pub fn write(gpa: std.mem.Allocator, io: std.Io, user_path: ?[]const u8, edits: []const Edit) !void {
    const path = user_path orelse return error.NoHome;
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    var text = dir.readFileAlloc(io, keymap.Keymap.file_name, gpa, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => try gpa.dupe(u8, ""),
        else => |other| return other,
    };
    defer gpa.free(text);
    // Every edit made on the text first: one write, all or none.
    for (edits) |ed| {
        const next = try edited(gpa, text, ed.keys, ed.change);
        gpa.free(text);
        text = next;
    }
    var file = try dir.createFileAtomic(io, keymap.Keymap.file_name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.file.sync(io);
    try file.replace(io);
}

const testing = std.testing;

test "keymap.json edited (#583): a binding spelled another way is the one changed; comments and the rest kept" {
    const text =
        \\{
        \\  // mine
        \\  "Ctrl+S": "copy",
        \\  "ctrl+y": null
        \\}
    ;
    const out = try edited(testing.allocator, text, "ctrl+s", .{ .bind = "\"save\"" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "// mine") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"ctrl+y\": null") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Ctrl+S") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"ctrl+s\": \"save\"") != null);
}

test "keymap.json edited (#593 review): a key spelled with escapes is found; a changed binding keeps its comment" {
    const reset = try edited(testing.allocator, "{\"ctrl+\\u0073\": \"copy\"}", "ctrl+s", .reset);
    defer testing.allocator.free(reset);
    try testing.expect(std.mem.indexOf(u8, reset, "copy") == null);
    const text =
        \\{
        \\  "ctrl+s": "copy" // keep this explanation
        \\}
    ;
    const out = try edited(testing.allocator, text, "ctrl+s", .{ .bind = "\"save\"" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"ctrl+s\": \"save\" // keep this explanation") != null);
    const un = try edited(testing.allocator, text, "Ctrl+S", .unbind);
    defer testing.allocator.free(un);
    try testing.expect(std.mem.indexOf(u8, un, "\"Ctrl+S\": null // keep this explanation") != null);
}

test "keymap.json edited (#583): unbind writes null, reset takes it out; an empty file is a new object" {
    const un = try edited(testing.allocator, "", "ctrl+k ctrl+s", .unbind);
    defer testing.allocator.free(un);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var place: jsonc.Place = undefined;
    const root = try jsonc.parse(arena.allocator(), un, &place);
    try testing.expect(root.object.get("ctrl+k ctrl+s").? == .null);
    const back = try edited(testing.allocator, un, "Ctrl+K Ctrl+S", .reset);
    defer testing.allocator.free(back);
    const again = try jsonc.parse(arena.allocator(), back, &place);
    try testing.expectEqual(0, again.object.count());
}

test "keymap.json edited (#583): a file that isn't an object refused; keys swala doesn't know refused" {
    for ([_][]const u8{ "[1]", "{ \"a\": ", "\"x\"" }) |bad|
        try testing.expectError(error.Broken, edited(testing.allocator, bad, "ctrl+s", .{ .bind = "\"save\"" }));
    try testing.expectError(error.InvalidBinding, edited(testing.allocator, "{}", "ctrl+nope", .reset));
}

test "keymap.json edited (#583): out of memory anywhere leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const out = try edited(gpa, "{ \"Ctrl+S\": \"copy\", /* c */ \"ctrl+y\": null }", "ctrl+s", .{ .bind = "\"save\"" });
            gpa.free(out);
        }
    }.run, .{});
}

test "keymap.json written (#583): the user's file, atomically, made when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = pb[0..try tmp.dir.realPathFile(testing.io, ".", &pb)];
    var sub: [std.fs.max_path_bytes]u8 = undefined;
    const user = try std.fmt.bufPrint(&sub, "{s}/swala", .{root});
    try write(testing.allocator, testing.io, user, &.{.{ .keys = "ctrl+k ctrl+s", .change = .{ .bind = "\"open_settings\"" } }});
    var buf: [256]u8 = undefined;
    const got = try tmp.dir.readFile(testing.io, "swala/keymap.json", &buf);
    try testing.expect(std.mem.indexOf(u8, got, "\"ctrl+k ctrl+s\": \"open_settings\"") != null);
    try testing.expectError(error.NoHome, write(testing.allocator, testing.io, null, &.{.{ .keys = "ctrl+s", .change = .reset }}));
}
