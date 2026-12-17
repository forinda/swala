// SPDX-License-Identifier: MIT

//! A linter's output as problems (#102): each line its `pattern` (swala's
//! regex, `regex/Regex.zig`) matches is a decoration (`decorations.zig`)
//! at the place its named groups give: `line` (needed), `column`,
//! `end_line`, `end_column` (1-based; columns in code points, as most
//! linters count them), `severity`, `message` and `code`. A line without
//! a column marks its whole line; a column without an end, the word
//! there (at least a character). Bounded: at most `max_lines` lines read,
//! `decorations.max_items` problems kept.

const std = @import("std");
const Regex = @import("regex/Regex.zig");
const Bytes = @import("regex/input.zig").Bytes;
const Rope = @import("rope.zig").Rope;
const position = @import("lsp/position.zig");
const decorations = @import("decorations.zig");

/// Output lines read, at most.
pub const max_lines = 100_000;

/// The problems in `output` against `text`, allocated in `a`.
pub fn problems(a: std.mem.Allocator, re: *const Regex, text: *const Rope, output: []const u8) error{OutOfMemory}![]const decorations.Input {
    var m = try Regex.Matcher.init(a, re, .{});
    defer m.deinit();
    const g: Groups = .{
        .line = re.groupNamed("line") orelse return &.{},
        .column = re.groupNamed("column"),
        .end_line = re.groupNamed("end_line"),
        .end_column = re.groupNamed("end_column"),
        .severity = re.groupNamed("severity"),
        .message = re.groupNamed("message"),
        .code = re.groupNamed("code"),
    };
    var out: std.ArrayList(decorations.Input) = .empty;
    var it = std.mem.splitScalar(u8, output, '\n');
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        if (n == max_lines or out.items.len == decorations.max_items) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var hay: Bytes = .{ .bytes = line };
        _ = try m.find(&hay, 0) orelse continue;
        const at = number(line, m.group(g.line)) orelse continue;
        if (at == 0) continue;
        var in: decorations.Input = .{ .from = 0, .to = 0, .tone = tone(part(line, if (g.severity) |x| m.group(x) else null)) };
        const col = number(line, if (g.column) |c| m.group(c) else null);
        if (col) |c| {
            in.from = position.offset(text, .{ .line = clamp(at - 1), .character = clamp(c -| 1) }, .code_points);
            const end_line = number(line, if (g.end_line) |e| m.group(e) else null) orelse at;
            if (number(line, if (g.end_column) |e| m.group(e) else null)) |ec| {
                in.to = position.offset(text, .{ .line = clamp(end_line -| 1), .character = clamp(ec -| 1) }, .code_points);
            } else in.to = wordEnd(text, in.from);
        } else {
            in.from = position.offset(text, .{ .line = clamp(at - 1), .character = 0 }, .code_points);
            in.to = text.lineEndAt(in.from);
        }
        if (in.to < in.from) in.to = in.from;
        const message = part(line, if (g.message) |x| m.group(x) else null) orelse line;
        const code = part(line, if (g.code) |x| m.group(x) else null);
        in.message = if (code) |cd| try std.fmt.allocPrint(a, "{s} [{s}]", .{ message, cd }) else try a.dupe(u8, message);
        try out.append(a, in);
    }
    return out.items;
}

const Groups = struct {
    line: usize,
    column: ?usize,
    end_line: ?usize,
    end_column: ?usize,
    severity: ?usize,
    message: ?usize,
    code: ?usize,
};

fn part(line: []const u8, span: ?Regex.Span) ?[]const u8 {
    const s = span orelse return null;
    const t = std.mem.trim(u8, line[s.start..s.end], " \t");
    return if (t.len == 0) null else t;
}

fn number(line: []const u8, span: ?Regex.Span) ?u64 {
    return std.fmt.parseInt(u64, part(line, span) orelse return null, 10) catch null;
}

fn clamp(x: u64) u32 {
    return @intCast(@min(x, std.math.maxInt(u32)));
}

/// error, warning, info or hint by a severity's first letters; none or
/// unknown: a warning.
fn tone(severity: ?[]const u8) decorations.Tone {
    const s = severity orelse return .warning;
    if (s.len == 1) return switch (std.ascii.toLower(s[0])) {
        'e', 'f' => .@"error",
        'i', 'n' => .info,
        'h' => .hint,
        else => .warning,
    };
    const starts = struct {
        fn f(x: []const u8, p: []const u8) bool {
            return std.ascii.startsWithIgnoreCase(x, p);
        }
    }.f;
    if (starts(s, "err") or starts(s, "fatal")) return .@"error";
    if (starts(s, "warn")) return .warning;
    if (starts(s, "info") or starts(s, "note")) return .info;
    if (starts(s, "hint") or starts(s, "help") or starts(s, "style") or starts(s, "refactor")) return .hint;
    return .warning;
}

/// The end of the word at `at` (letters, digits, `_`, anything not
/// ASCII), at least a
/// character on, never past the line.
fn wordEnd(text: *const Rope, at: usize) usize {
    const end = text.lineEndAt(at);
    var buf: [256]u8 = undefined;
    const got = text.copy(at, buf[0..@min(buf.len, end - at)]);
    var i: usize = 0;
    while (i < got.len and (std.ascii.isAlphanumeric(got[i]) or got[i] == '_' or got[i] >= 0x80)) i += 1;
    if (i == 0 and got.len > 0) i = std.unicode.utf8ByteSequenceLength(got[0]) catch 1;
    return @min(at + i, end);
}

const testing = std.testing;

fn run(pattern: []const u8, text: []const u8, output: []const u8) ![]const decorations.Input {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var re = try Regex.compile(testing.allocator, pattern, null);
    defer re.deinit(testing.allocator);
    var rope = try Rope.init(testing.allocator, text);
    defer rope.deinit();
    return problems(arena.allocator(), &re, &rope, output);
}

test "linters (#102): lines, columns in code points, ends, severities, messages and codes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var re = try Regex.compile(testing.allocator, "^[^:]+:(?<line>\\d+)(?::(?<column>\\d+))?(?:-(?<end_column>\\d+))?: (?<severity>\\w+)?:? ?(?<message>[^\\[]*?)(?: \\[(?<code>[^\\]]+)\\])?$", null);
    defer re.deinit(testing.allocator);
    var rope = try Rope.init(testing.allocator, "let é_x = 1;\nfoo bar\n");
    defer rope.deinit();
    const got = try problems(a, &re, &rope,
        \\f.rs:1:5: error: unused é_x [W0612]
        \\f.rs:2: warning: whole line
        \\f.rs:2:5-8: note: bar here
        \\noise that doesn't match
        \\f.rs:0:1: error: line 0 isn't one
        \\f.rs:9:9: info: past the end
    );
    try testing.expectEqual(4, got.len);
    // Column 5 is é (code points), the word é_x: bytes 4 to 8.
    try testing.expectEqual(4, got[0].from);
    try testing.expectEqual(8, got[0].to);
    try testing.expectEqual(.@"error", got[0].tone);
    try testing.expectEqualStrings("unused é_x [W0612]", got[0].message);
    try testing.expectEqual(14, got[1].from);
    try testing.expectEqual(21, got[1].to);
    try testing.expectEqual(.warning, got[1].tone);
    try testing.expectEqual(18, got[2].from);
    try testing.expectEqual(21, got[2].to);
    try testing.expectEqual(.info, got[2].tone);
    // Past the end: clamped to the text's end.
    try testing.expectEqual(22, got[3].from);
}

test "linters (#102): a pattern without line finds nothing; no severity is a warning; the message the whole line without one" {
    {
        var re = try Regex.compile(testing.allocator, "(?<col>\\d+)", null);
        defer re.deinit(testing.allocator);
        var rope = try Rope.init(testing.allocator, "x\n");
        defer rope.deinit();
        try testing.expectEqual(0, (try problems(testing.allocator, &re, &rope, "1\n")).len);
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var re = try Regex.compile(testing.allocator, "^L(?<line>\\d+)", null);
    defer re.deinit(testing.allocator);
    var rope = try Rope.init(testing.allocator, "x\ny\n");
    defer rope.deinit();
    const got = try problems(arena.allocator(), &re, &rope, "L2 something odd\r\n");
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(.warning, got[0].tone);
    try testing.expectEqualStrings("L2 something odd", got[0].message);
    try testing.expectEqual(2, got[0].from);
    try testing.expectEqual(3, got[0].to);
}

test "linters (#102): at most max_items problems" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var re = try Regex.compile(testing.allocator, "^(?<line>\\d+)", null);
    defer re.deinit(testing.allocator);
    var rope = try Rope.init(testing.allocator, "x\n");
    defer rope.deinit();
    const out = try arena.allocator().alloc(u8, (decorations.max_items + 10) * 2);
    for (0..decorations.max_items + 10) |i| @memcpy(out[2 * i ..][0..2], "1\n");
    try testing.expectEqual(decorations.max_items, (try problems(arena.allocator(), &re, &rope, out)).len);
}
