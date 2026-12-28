// SPDX-License-Identifier: MIT

//! Lenient JSON for files people write by hand (config.json,
//! keymap.json): `//` and `/* */` comments and trailing commas are
//! allowed, as in JSONC (https://code.visualstudio.com/docs/languages/json#_json-with-comments).
//! They are blanked out (newlines kept, so every byte stays where it
//! was) and what's left is parsed by std.json; a syntax error comes back
//! with its line and column.

const std = @import("std");

/// Where a parse failed: 1-based line and column (in bytes).
pub const Place = struct { line: u64, column: u64 };

pub const Error = error{ OutOfMemory, SyntaxError };

/// `text` parsed as a JSON value, in `arena`. On `SyntaxError`,
/// `place` says where.
pub fn parse(arena: std.mem.Allocator, text: []const u8, place: *Place) Error!std.json.Value {
    const plain = try blank(arena, text);
    var scanner: std.json.Scanner = .initCompleteInput(arena, plain);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    // A key given twice: the last wins, as in other editors' settings.
    return std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &scanner, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            place.* = .{ .line = diagnostics.getLine(), .column = diagnostics.getColumn() };
            return error.SyntaxError;
        },
    };
}

/// `text` with comments and trailing commas turned into spaces, in
/// `gpa`'s memory; strings are left as they are. An unclosed block
/// comment is left as it is (std.json then reports it where it starts).
pub fn blank(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    const out = try gpa.dupe(u8, text);
    // Comments.
    var i: usize = 0;
    while (i < out.len) {
        switch (out[i]) {
            '"' => i = stringEnd(out, i),
            '/' => if (i + 1 < out.len and out[i + 1] == '/') {
                const end = std.mem.indexOfScalarPos(u8, out, i, '\n') orelse out.len;
                @memset(out[i..end], ' ');
                i = end;
            } else if (i + 1 < out.len and out[i + 1] == '*') {
                // Unclosed: left as it is, for std.json to report there.
                const end = (std.mem.indexOfPos(u8, out, i + 2, "*/") orelse break) + 2;
                for (out[i..end]) |*c| {
                    if (c.* != '\n') c.* = ' ';
                }
                i = end;
            } else {
                i += 1;
            },
            else => i += 1,
        }
    }
    // Trailing commas: after a value, with only spaces before `]` or `}`.
    i = 0;
    while (i < out.len) {
        switch (out[i]) {
            '"' => i = stringEnd(out, i),
            ',' => {
                var j = i + 1;
                while (j < out.len and std.ascii.isWhitespace(out[j])) j += 1;
                // After a value: not `{,}` or `[1,,]`.
                var k = i;
                while (k > 0 and std.ascii.isWhitespace(out[k - 1])) k -= 1;
                const after_value = k > 0 and std.mem.indexOfScalar(u8, "{[,:", out[k - 1]) == null;
                if (after_value and j < out.len and (out[j] == ']' or out[j] == '}')) out[i] = ' ';
                i += 1;
            },
            else => i += 1,
        }
    }
    return out;
}

/// Just past the string starting at `start` (its opening quote), or the
/// end of the text if it isn't closed.
fn stringEnd(text: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => i += 1,
        '"' => return i + 1,
        else => {},
    };
    return text.len;
}

const testing = std.testing;

test "comments and trailing commas are blanked, strings left alone, offsets kept" {
    const gpa = testing.allocator;
    const text =
        \\{
        \\  // a comment, with "quotes"
        \\  "a": "x // not a comment", /* block
        \\  over lines */ "b": [1, 2,],
        \\  "c": "\"/*\"",
        \\}
    ;
    const out = try blank(gpa, text);
    defer gpa.free(out);
    try testing.expectEqual(text.len, out.len);
    try testing.expectEqual(std.mem.count(u8, text, "\n"), std.mem.count(u8, out, "\n"));
    try testing.expect(std.mem.indexOf(u8, out, "comment, with") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"x // not a comment\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "over lines") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"\\\"/*\\\"\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "2,]") == null);
}

test "parse: lenient JSON to a value; a syntax error says where" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var place: Place = undefined;
    const v = try parse(arena.allocator(), "{\n  // tabs\n  \"tab_width\": 2, /* x */\n}\n", &place);
    try testing.expectEqual(2, v.object.get("tab_width").?.integer);
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), "{\n  \"a\": 1\n  \"b\": 2\n}", &place));
    try testing.expectEqual(Place{ .line = 3, .column = 3 }, place);
    // Unclosed comment, unclosed string, nothing at all: errors, no panic.
    for ([_][]const u8{ "{ /* forever", "{\"a\": \"open", "", "/", "{,}", "[1,,]" }) |bad|
        try testing.expectError(error.SyntaxError, parse(arena.allocator(), bad, &place));
}

test "an unclosed block comment is an error where it starts, even after a whole value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var place: Place = .{ .line = 0, .column = 0 };
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), "{\"tab_width\": 2}\n  /* unfinished", &place));
    try testing.expectEqual(2, place.line);
    // A closed one at the end is fine.
    _ = try parse(arena.allocator(), "{\"tab_width\": 2} /* done */", &place);
}

/// A top-level member of an object, by byte offsets: `"key"` from
/// `key_start`, its value `value_start..value_end`.
const Member = struct { key: []const u8, key_start: usize, value_start: usize, value_end: usize };

/// The top-level object's members, in `plain` (`blank`'s output), and
/// where its braces are; null when it isn't an object.
fn members(gpa: std.mem.Allocator, plain: []const u8) error{OutOfMemory}!?struct { open: usize, close: usize, list: []Member } {
    var i = skipSpace(plain, 0);
    if (i >= plain.len or plain[i] != '{') return null;
    const open = i;
    var list: std.ArrayList(Member) = .empty;
    errdefer list.deinit(gpa);
    i = skipSpace(plain, i + 1);
    while (i < plain.len and plain[i] == '"') {
        const key_end = stringEnd(plain, i);
        const key = plain[i + 1 .. key_end -| 1];
        var j = skipSpace(plain, key_end);
        if (j >= plain.len or plain[j] != ':') return null;
        j = skipSpace(plain, j + 1);
        const end = valueEnd(plain, j) orelse return null;
        try list.append(gpa, .{ .key = key, .key_start = i, .value_start = j, .value_end = end });
        i = skipSpace(plain, end);
        if (i < plain.len and plain[i] == ',') i = skipSpace(plain, i + 1);
    }
    if (i >= plain.len or plain[i] != '}') return null;
    return .{ .open = open, .close = i, .list = try list.toOwnedSlice(gpa) };
}

fn skipSpace(t: []const u8, from: usize) usize {
    var i = from;
    while (i < t.len and std.ascii.isWhitespace(t[i])) i += 1;
    return i;
}

/// Where the value starting at `i` ends: a string, a bracketed value
/// (strings inside skipped) or a literal.
fn valueEnd(t: []const u8, i: usize) ?usize {
    if (i >= t.len) return null;
    switch (t[i]) {
        '"' => return stringEnd(t, i),
        '{', '[' => {
            var depth: usize = 0;
            var j = i;
            while (j < t.len) {
                switch (t[j]) {
                    '"' => {
                        j = stringEnd(t, j);
                        continue;
                    },
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return j + 1;
                    },
                    else => {},
                }
                j += 1;
            }
            return null;
        },
        else => {
            var j = i;
            while (j < t.len and !std.ascii.isWhitespace(t[j]) and t[j] != ',' and t[j] != '}') j += 1;
            return if (j == i) null else j;
        },
    }
}

/// Whether a member's name as written (`raw`, escapes and all) is `key`
/// (#593 review: `"ctrl+\u0073"` is `ctrl+s`). A name that doesn't
/// decode, or past 256 bytes decoded, is compared as written.
fn nameIs(raw: []const u8, key: []const u8) bool {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return std.mem.eql(u8, raw, key);
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const quoted = std.fmt.allocPrint(fba.allocator(), "\"{s}\"", .{raw}) catch return std.mem.eql(u8, raw, key);
    const name = std.json.parseFromSliceLeaky([]const u8, fba.allocator(), quoted, .{}) catch return std.mem.eql(u8, raw, key);
    return std.mem.eql(u8, name, key);
}

/// `text` (JSONC, an object) with its last top-level member named `key`
/// written anew in place as `new_key`: `value`: its name and value
/// replaced, the comments around it kept. Null when there's none.
/// `error.SyntaxError` when it isn't an object. Owned by `gpa`.
pub fn replaceMember(gpa: std.mem.Allocator, text: []const u8, key: []const u8, new_key: []const u8, value: []const u8) Error!?[]u8 {
    if (skipSpace(text, 0) == text.len) return null;
    const plain = try blank(gpa, text);
    defer gpa.free(plain);
    const obj = (try members(gpa, plain)) orelse return error.SyntaxError;
    defer gpa.free(obj.list);
    var i = obj.list.len;
    while (i > 0) {
        i -= 1;
        const m = obj.list[i];
        if (!nameIs(m.key, key)) continue;
        const key_end = m.key_start + m.key.len + 2;
        return try std.fmt.allocPrint(gpa, "{s}\"{s}\"{s}{s}{s}", .{ text[0..m.key_start], new_key, text[key_end..m.value_start], value, text[m.value_end..] });
    }
    return null;
}

/// `text` (JSONC, an object) with its top-level `key` set to `value`
/// (JSON text): the last one given replaced in place, else added after
/// the last member in its indent; comments and the rest left as they
/// are. Empty text is a new object. `error.SyntaxError` when it isn't an
/// object. Owned by `gpa`.
pub fn setKey(gpa: std.mem.Allocator, text: []const u8, key: []const u8, value: []const u8) Error![]u8 {
    if (skipSpace(text, 0) == text.len) return std.fmt.allocPrint(gpa, "{{\n  \"{s}\": {s}\n}}\n", .{ key, value });
    const plain = try blank(gpa, text);
    defer gpa.free(plain);
    const obj = (try members(gpa, plain)) orelse return error.SyntaxError;
    defer gpa.free(obj.list);
    var i = obj.list.len;
    while (i > 0) {
        i -= 1;
        const m = obj.list[i];
        if (nameIs(m.key, key)) return std.mem.concat(gpa, u8, &.{ text[0..m.value_start], value, text[m.value_end..] });
    }
    if (obj.list.len == 0) return std.fmt.allocPrint(gpa, "{s}\n  \"{s}\": {s}\n{s}", .{ text[0 .. obj.open + 1], key, value, text[obj.close..] });
    const last = obj.list[obj.list.len - 1];
    const line = if (std.mem.lastIndexOfScalar(u8, text[0..last.key_start], '\n')) |n| n + 1 else 0;
    const indent = if (std.mem.trim(u8, text[line..last.key_start], " \t").len == 0) text[line..last.key_start] else "  ";
    return std.fmt.allocPrint(gpa, "{s},\n{s}\"{s}\": {s}{s}", .{ text[0..last.value_end], indent, key, value, text[last.value_end..] });
}

/// Where the value of `text`'s top-level `key` is (the last one given):
/// its first byte and one past its last; null when it isn't there.
/// `error.SyntaxError` when `text` isn't an object.
pub fn valueSpan(gpa: std.mem.Allocator, text: []const u8, key: []const u8) Error!?[2]usize {
    if (skipSpace(text, 0) == text.len) return null;
    const plain = try blank(gpa, text);
    defer gpa.free(plain);
    const obj = (try members(gpa, plain)) orelse return error.SyntaxError;
    defer gpa.free(obj.list);
    var i = obj.list.len;
    while (i > 0) {
        i -= 1;
        const m = obj.list[i];
        if (nameIs(m.key, key)) return .{ m.value_start, m.value_end };
    }
    return null;
}

/// `text` (JSONC, an object) without its top-level `key` (each time it's
/// given): a member alone on its line goes with the line and its
/// trailing comment; the commas left stay valid JSONC. Unchanged when
/// it isn't there. Owned by `gpa`.
pub fn removeKey(gpa: std.mem.Allocator, text: []const u8, key: []const u8) Error![]u8 {
    var out = try gpa.dupe(u8, text);
    errdefer gpa.free(out); // #556 review: out of memory frees it too
    while (true) {
        const plain = try blank(gpa, out);
        defer gpa.free(plain);
        const obj = (try members(gpa, plain)) orelse return error.SyntaxError;
        defer gpa.free(obj.list);
        const at = for (obj.list, 0..) |m, n| {
            if (nameIs(m.key, key)) break n;
        } else return out;
        const m = obj.list[at];
        var start = m.key_start;
        var end = skipSpace(plain, m.value_end);
        const separated = end < plain.len and plain[end] == ',';
        // A comma the original has (a trailing one, blanked).
        const after = skipSpace(out, m.value_end);
        const trailing = !separated and after < out.len and out[after] == ',';
        end = if (separated) end + 1 else m.value_end;
        const line = if (std.mem.lastIndexOfScalar(u8, out[0..start], '\n')) |n| n + 1 else 0;
        const rest_end = std.mem.indexOfScalarPos(u8, plain, m.value_end, '\n');
        const alone = std.mem.trim(u8, out[line..start], " \t").len == 0 and rest_end != null and
            std.mem.trim(u8, plain[m.value_end..rest_end.?], " \t,").len == 0;
        if (alone) {
            start = line;
            end = rest_end.? + 1;
        } else if (separated) {
            while (end < out.len and (out[end] == ' ' or out[end] == '\t')) end += 1;
        }
        // The last member: the comma before it, unless the file ends its
        // lists with one.
        var before: ?usize = null;
        if (!separated and !trailing and at > 0) {
            var b = m.key_start;
            while (b > 0 and plain[b - 1] != ',') b -= 1;
            if (b > 0) before = b - 1;
        }
        const next = try gpa.alloc(u8, out.len - (end - start) - @intFromBool(before != null));
        var w: usize = 0;
        for (out, 0..) |c, n| {
            if ((n >= start and n < end) or n == before) continue;
            next[w] = c;
            w += 1;
        }
        gpa.free(out);
        out = next;
    }
}

fn expectSet(text: []const u8, key: []const u8, value: []const u8, want: []const u8) !void {
    const got = try setKey(std.testing.allocator, text, key, value);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn expectRemove(text: []const u8, key: []const u8, want: []const u8) !void {
    const got = try removeKey(std.testing.allocator, text, key);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "setKey: a value replaced in place, comments and the rest kept" {
    try expectSet(
        \\{
        \\  // Spaces per tab.
        \\  "tab_width": 4, // the default
        \\  "font": "x", /* a // "tab_width": 1 */
        \\}
    , "tab_width", "2",
        \\{
        \\  // Spaces per tab.
        \\  "tab_width": 2, // the default
        \\  "font": "x", /* a // "tab_width": 1 */
        \\}
    );
    // Objects, strings with braces, the last of a key given twice.
    try expectSet("{ \"a\": { \"b\": \"}\" }, \"a\": [1, {}] }", "a", "true", "{ \"a\": { \"b\": \"}\" }, \"a\": true }");
}

test "setKey: a new key after the last, in its indent; an empty object; no file" {
    try expectSet(
        \\{
        \\    "font": "x" // mine
        \\}
    , "tab_width", "2",
        \\{
        \\    "font": "x",
        \\    "tab_width": 2 // mine
        \\}
    );
    try expectSet("{\n  \"font\": \"x\",\n}\n", "tab_width", "2", "{\n  \"font\": \"x\",\n  \"tab_width\": 2,\n}\n");
    try expectSet("{}", "tab_width", "2", "{\n  \"tab_width\": 2\n}");
    try expectSet("// nothing\n{ }\n", "a", "1", "// nothing\n{\n  \"a\": 1\n}\n");
    try expectSet("", "a", "1", "{\n  \"a\": 1\n}\n");
}

test "removeKey: the key's line goes, its trailing comment too; commas stay valid" {
    try expectRemove(
        \\{
        \\  "a": 1, // about a
        \\  "b": 2, // about b
        \\  "c": 3
        \\}
    , "b",
        \\{
        \\  "a": 1, // about a
        \\  "c": 3
        \\}
    );
    try expectRemove(
        \\{
        \\  "a": 1, // about a
        \\  "c": 3 // about c
        \\}
    , "c",
        \\{
        \\  "a": 1 // about a
        \\}
    );
    try expectRemove("{\n  \"a\": 1,\n  \"c\": 3,\n}", "c", "{\n  \"a\": 1,\n}");
    try expectRemove("{ \"a\": 1, \"a\": 2, \"b\": 3 }", "a", "{ \"b\": 3 }");
    try expectRemove("{ \"a\": 1 }", "z", "{ \"a\": 1 }");
    try expectRemove("{ \"a\": 1 }", "a", "{  }");
}

test "setKey and removeKey: what they write parses, with the key set or gone" {
    const gpa = std.testing.allocator;
    const texts = [_][]const u8{
        "{}",                                            "{ \"a\": 1 }",                   "{\n  \"a\": [1, 2], // x\n  \"b\": \"}\",\n}",
        "/* lead */ { \"a\": {\"b\": {}} /* end */ }\n", "{\"a\":1,\"key\":2,\"key\":{}}", "{\n  \"key\": 1 // only\n}",
    };
    for (texts) |t| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var place: Place = undefined;
        const set = try setKey(gpa, t, "key", "[\"v\"]");
        defer gpa.free(set);
        const v = try parse(arena.allocator(), set, &place);
        try std.testing.expectEqualStrings("v", v.object.get("key").?.array.items[0].string);
        const gone = try removeKey(gpa, set, "key");
        defer gpa.free(gone);
        const w = try parse(arena.allocator(), gone, &place);
        try std.testing.expect(w.object.get("key") == null);
        const before = try parse(arena.allocator(), t, &place);
        try std.testing.expectEqual(before.object.count() - @intFromBool(before.object.contains("key")), w.object.count());
    }
    try std.testing.expectError(error.SyntaxError, setKey(gpa, "[1]", "a", "1"));
    try std.testing.expectError(error.SyntaxError, removeKey(gpa, "{ \"a\" 1 }", "a"));
}

test "removeKey (#556 review): out of memory at any allocation leaks nothing" {
    const T = struct {
        fn run(a: std.mem.Allocator) !void {
            const got = try removeKey(a, "{ // c\n  \"a\": 1,\n  \"b\": 2,\n  \"a\": 3\n}", "a");
            a.free(got);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, T.run, .{});
}
