// SPDX-License-Identifier: MIT

//! A small lexer per language, for when tree-sitter isn't used: a file
//! over the size cap or past 4 GiB, a parse over its time budget, or a
//! grammar that crashed swala (#259). It colors what a line alone can
//! tell: comments, strings, numbers (and Markdown's headings and code
//! spans). It reads one line at a time, so only what's on screen is
//! looked at; a string or comment that started on an earlier line
//! isn't known.
//!
//! Styles come by capture name, as from a highlights query
//! (`string`, `comment`, `number`, `string.escape`), so a theme colors
//! both alike.

const std = @import("std");

/// What a language's lexer knows.
pub const Rules = struct {
    /// Where a comment runs to the end of the line: `//`, `#`.
    line_comments: []const []const u8 = &.{},
    /// A block comment's opening and closing markers (`/*`, `*/`), for
    /// Toggle Block Comment (#557); not colored (the lexer reads one line
    /// at a time).
    block_comments: ?[2][]const u8 = null,
    /// Quoted text: the quote, and the capture name it's drawn as.
    quotes: []const Quote = &.{},
    /// A prefix that makes the rest of the line a string (Zig's `\\`).
    line_strings: []const []const u8 = &.{},
    /// Decimal and `0x` numbers, not inside a word.
    numbers: bool = false,
    /// A line starting with this (after spaces) is a heading: `#`.
    heading: ?u8 = null,
    /// Words drawn as keywords (`export`), whole words only.
    keywords: []const []const u8 = &.{},
    /// A line starting (after spaces and keywords) with a key and this
    /// (`KEY=value`, `.env`'s): the key a property, this an operator.
    key_value: ?u8 = null,
    /// References that start with this (`$NAME`, `${NAME}`), outside
    /// quotes and in `interpolate` ones: variables.
    variables: ?u8 = null,
    /// With `key_value`: a key's value is hidden on screen until shown
    /// (`.env`'s secrets, #220); `concealed` says where.
    conceal: bool = false,
    /// A line whose first byte is this is a comment, and only such a
    /// line (git's comment lines, #427: `#` mid-line is text).
    comment_lines: ?u8 = null,
    /// A line's first word, when one of these, is a keyword (a rebase
    /// todo's commands, #427); nowhere else.
    commands: []const []const u8 = &.{},

    pub const Quote = struct { char: u8, name: []const u8 = "string", interpolate: bool = false };
};

/// The bytes of `line` to hide: a `key_value` line's value, from after
/// the sign to a comment or the line's end, its spaces at either end
/// left out; null when the rules don't conceal or nothing is there.
pub fn concealed(gpa: std.mem.Allocator, rules: *const Rules, line: []const u8) error{OutOfMemory}!?[2]usize {
    if (!rules.conceal or rules.key_value == null) return null;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    try lex(gpa, rules, line, &tokens);
    // The key's sign: an operator right after the property.
    var start: ?usize = null;
    var end = trimEnd(line);
    for (tokens.items, 0..) |t, k| {
        if (start == null) {
            if (k > 0 and std.mem.eql(u8, t.name, "operator") and std.mem.eql(u8, tokens.items[k - 1].name, "property")) start = t.end;
        } else if (std.mem.eql(u8, t.name, "comment")) {
            end = t.start;
            break;
        }
    }
    var from = start orelse return null;
    while (from < end and (line[from] == ' ' or line[from] == '\t')) from += 1;
    while (end > from and (line[end - 1] == ' ' or line[end - 1] == '\t')) end -= 1;
    return if (from < end) .{ from, end } else null;
}

/// A span of a line and the capture name it's drawn as.
pub const Token = struct { start: usize, end: usize, name: []const u8 };

/// Appends `line`'s tokens to `out`, offsets within `line`, sorted.
pub fn lex(gpa: std.mem.Allocator, rules: *const Rules, line: []const u8, out: *std.ArrayList(Token)) error{OutOfMemory}!void {
    if (rules.heading) |h| {
        const first = std.mem.indexOfNone(u8, line, " \t") orelse return;
        if (line[first] == h) return out.append(gpa, .{ .start = first, .end = trimEnd(line), .name = "markup.heading" });
    }
    if (rules.comment_lines) |c| if (line.len > 0 and line[0] == c) return add(gpa, out, 0, trimEnd(line), "comment");
    if (rules.commands.len > 0) {
        const start = std.mem.indexOfNone(u8, line, " \t") orelse return;
        var end = start;
        while (end < line.len and (isWord(line[end]) or line[end] == '-')) end += 1;
        for (rules.commands) |k| if (std.mem.eql(u8, line[start..end], k)) return add(gpa, out, start, end, "keyword");
        return;
    }
    var i: usize = if (rules.key_value) |kv| try keyValue(gpa, rules, line, kv, out) else 0;
    scan: while (i < line.len) {
        const rest = line[i..];
        for (rules.line_strings) |prefix| if (std.mem.startsWith(u8, rest, prefix)) {
            return add(gpa, out, i, trimEnd(line), "string");
        };
        for (rules.line_comments) |prefix| if (std.mem.startsWith(u8, rest, prefix)) {
            return add(gpa, out, i, trimEnd(line), "comment");
        };
        for (rules.quotes) |q| if (line[i] == q.char) {
            i = try quoted(gpa, rules, line, i, q, out);
            continue :scan;
        };
        if (rules.variables) |v| if (line[i] == v) if (reference(line, i)) |end| {
            try add(gpa, out, i, end, "variable");
            i = end;
            continue;
        };
        if (rules.keywords.len > 0 and isWord(line[i]) and (i == 0 or !isWord(line[i - 1]))) {
            var j = i;
            while (j < line.len and isWord(line[j])) j += 1;
            // One token, however often it's listed; a word that isn't
            // one goes on to the number rule.
            for (rules.keywords) |k| if (std.mem.eql(u8, line[i..j], k)) {
                try add(gpa, out, i, j, "keyword");
                i = j;
                continue :scan;
            };
        }
        if (rules.numbers and std.ascii.isDigit(line[i]) and (i == 0 or !isWord(line[i - 1]))) {
            var j = i + 1;
            while (j < line.len) : (j += 1) {
                const c = line[j];
                if (isWord(c) or c == '.') continue;
                // An exponent's sign: `1e-3`.
                if ((c == '-' or c == '+') and (line[j - 1] == 'e' or line[j - 1] == 'E') and !hasHex(line[i..j])) continue;
                break;
            }
            try add(gpa, out, i, j, "number");
            i = j;
            continue;
        }
        i += 1;
    }
}

/// The text quoted from `line[at]` (the opening quote) to its closing
/// one, or the line's end; escapes (`\"`) apart. Returns where it ends.
fn quoted(gpa: std.mem.Allocator, rules: *const Rules, line: []const u8, at: usize, q: Rules.Quote, out: *std.ArrayList(Token)) error{OutOfMemory}!usize {
    var piece = at;
    var j = at + 1;
    while (j < line.len) {
        if (q.interpolate and rules.variables != null and line[j] == rules.variables.?) if (reference(line, j)) |end| {
            try add(gpa, out, piece, j, q.name);
            try add(gpa, out, j, end, "variable");
            j = end;
            piece = j;
            continue;
        };
        if (line[j] == '\\' and j + 1 < line.len) {
            try add(gpa, out, piece, j, q.name);
            try add(gpa, out, j, j + 2, "string.escape");
            j += 2;
            piece = j;
        } else if (line[j] == q.char) {
            try add(gpa, out, piece, j + 1, q.name);
            return j + 1;
        } else j += 1;
    }
    const end = @max(piece, trimEnd(line));
    try add(gpa, out, piece, end, q.name);
    return line.len;
}

/// `KEY=` at the line's start (after spaces and keywords): the key and
/// the `=` added; returns where the value starts, else 0 (none added).
fn keyValue(gpa: std.mem.Allocator, rules: *const Rules, line: []const u8, kv: u8, out: *std.ArrayList(Token)) error{OutOfMemory}!usize {
    var j = std.mem.indexOfNone(u8, line, " \t") orelse return 0;
    var keyword: ?[2]usize = null;
    for (rules.keywords) |k| if (std.mem.startsWith(u8, line[j..], k) and j + k.len < line.len and (line[j + k.len] == ' ' or line[j + k.len] == '\t')) {
        keyword = .{ j, j + k.len };
        j = std.mem.indexOfNonePos(u8, line, j + k.len, " \t") orelse return 0;
        break;
    };
    const start = j;
    while (j < line.len and (isWord(line[j]) or line[j] == '.' or line[j] == '-')) j += 1;
    if (j == start) return 0;
    const end = j;
    while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
    if (j == line.len or line[j] != kv) return 0;
    if (keyword) |k| try add(gpa, out, k[0], k[1], "keyword");
    try add(gpa, out, start, end, "property");
    try add(gpa, out, j, j + 1, "operator");
    return j + 1;
}

/// The end of a reference at `line[at]` (its sign): `$NAME`, or `${…}` to
/// its `}` or the line's end; null for a sign alone.
fn reference(line: []const u8, at: usize) ?usize {
    if (at + 1 >= line.len) return null;
    if (line[at + 1] == '{') return if (std.mem.indexOfScalarPos(u8, line, at + 2, '}')) |c| c + 1 else trimEnd(line);
    var j = at + 1;
    while (j < line.len and isWord(line[j])) j += 1;
    return if (j > at + 1) j else null;
}

fn add(gpa: std.mem.Allocator, out: *std.ArrayList(Token), start: usize, end: usize, name: []const u8) error{OutOfMemory}!void {
    if (start < end) try out.append(gpa, .{ .start = start, .end = end, .name = name });
}

/// `line` without its line ending.
fn trimEnd(line: []const u8) usize {
    var n = line.len;
    while (n > 0 and (line[n - 1] == '\n' or line[n - 1] == '\r')) n -= 1;
    return n;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn hasHex(num: []const u8) bool {
    return num.len > 1 and num[0] == '0' and (num[1] == 'x' or num[1] == 'X');
}

const testing = std.testing;

fn expectTokens(rules: *const Rules, line: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(gpa);
    try lex(gpa, rules, line, &toks);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    for (toks.items, 0..) |t, i| {
        if (i > 0) try got.append(gpa, ' ');
        try got.print(gpa, "{s}:{s}", .{ line[t.start..t.end], t.name });
    }
    try testing.expectEqualStrings(want, got.items);
}

const zig_like: Rules = .{
    .line_comments = &.{"//"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'', .name = "character" } },
    .line_strings = &.{"\\\\"},
    .numbers = true,
};

test "comments, strings with escapes, numbers" {
    try expectTokens(&zig_like, "const x = 0x1F + 42; // done", "0x1F:number 42:number // done:comment");
    try expectTokens(&zig_like, "f(\"a\\\"b\", 'c', 1.5e3)", "\"a:string \\\":string.escape b\":string 'c':character 1.5e3:number");
    // Not numbers: inside a word.
    try expectTokens(&zig_like, "x1 = u8_2;", "");
    // A comment marker inside a string is the string's.
    try expectTokens(&zig_like, "\"// no\" // yes", "\"// no\":string // yes:comment");
    // A string left open runs to the end of the line.
    try expectTokens(&zig_like, "s = \"open", "\"open:string");
    try expectTokens(&zig_like, "    \\\\ multiline \"x\"", "\\\\ multiline \"x\":string");
}

test "Markdown: headings and code spans" {
    const md: Rules = .{ .quotes = &.{.{ .char = '`', .name = "markup.raw" }}, .heading = '#' };
    try expectTokens(&md, "## Title `x`", "## Title `x`:markup.heading");
    try expectTokens(&md, "Some `code` here", "`code`:markup.raw");
    try expectTokens(&md, "a # not a heading", "");
}

test "anything goes in: never out of bounds, tokens sorted and inside the line" {
    var prng: std.Random.DefaultPrng = .init(259);
    const r = prng.random();
    const alphabet = "\"'\\/#`0x1.e9 ab_\n\t";
    var buf: [64]u8 = undefined;
    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(testing.allocator);
    for (0..2000) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = if (r.boolean()) alphabet[r.uintLessThan(usize, alphabet.len)] else r.int(u8);
        toks.clearRetainingCapacity();
        try lex(testing.allocator, &zig_like, buf[0..n], &toks);
        var at: usize = 0;
        for (toks.items) |t| {
            try testing.expect(t.start >= at and t.start < t.end and t.end <= n);
            at = t.end;
        }
    }
}

const dotenv: Rules = .{
    .line_comments = &.{"#"},
    .quotes = &.{ .{ .char = '"', .interpolate = true }, .{ .char = '\'' } },
    .keywords = &.{"export"},
    .key_value = '=',
    .variables = '$',
};

test "key = value lines (.env, #210): keywords, the key, its value's references" {
    try expectTokens(&dotenv, "export API_KEY=abc # note", "export:keyword API_KEY:property =:operator # note:comment");
    try expectTokens(&dotenv, "  DB.url = \"pg://${HOST}:$PORT\\n\"", "DB.url:property =:operator \"pg://:string ${HOST}:variable ::string $PORT:variable \\n:string.escape \":string");
    try expectTokens(&dotenv, "PATH=$HOME/bin:'$literal'", "PATH:property =:operator $HOME:variable '$literal':string");
    // Not a key: no `=` after it, or something else before it.
    try expectTokens(&dotenv, "just text", "");
    try expectTokens(&dotenv, "a b=c", "");
    // `export` only as a word.
    try expectTokens(&dotenv, "exported=1", "exported:property =:operator");
    // An open quote ends at the line's end; a `$` alone is nothing.
    try expectTokens(&dotenv, "K=\"open $ end", "K:property =:operator \"open $ end:string");
    try expectTokens(&dotenv, "K=${", "K:property =:operator ${:variable");
}

test "concealed values (#220): a key's value to a comment, spaces left out; nothing without the rule" {
    var hiding = dotenv;
    hiding.conceal = true;
    const Case = struct { []const u8, ?[2]usize };
    for ([_]Case{
        .{ "API_KEY=abc", .{ 8, 11 } },
        .{ "export API_KEY = abc  # note", .{ 17, 20 } },
        .{ "K=\"a # not a comment\" # one", .{ 2, 21 } },
        .{ "K=", null },
        .{ "K=   # empty", null },
        .{ "# K=v", null },
        .{ "just text", null },
        .{ "K=v\r\n", .{ 2, 3 } },
    }) |c| {
        const got = try concealed(std.testing.allocator, &hiding, c[0]);
        if (c[1]) |want| try std.testing.expectEqual(want, got.?) else try std.testing.expectEqual(null, got);
    }
    try std.testing.expectEqual(null, try concealed(std.testing.allocator, &dotenv, "API_KEY=abc"));
}

test "keywords (review of #221): a keyword listed twice is one token; a word that isn't one keeps its number" {
    const r: Rules = .{ .keywords = &.{ "export", "export", "if" }, .numbers = true };
    try expectTokens(&r, "export", "export:keyword");
    try expectTokens(&r, "if 42 x7", "if:keyword 42:number");
}

test "anything goes in with every rule: never out of bounds, sorted" {
    var prng: std.Random.DefaultPrng = .init(210);
    const r = prng.random();
    const alphabet = "\"'\\#=$_{} export\n\tAZ.";
    var buf: [64]u8 = undefined;
    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(testing.allocator);
    for (0..4000) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = if (r.boolean()) alphabet[r.uintLessThan(usize, alphabet.len)] else r.int(u8);
        toks.clearRetainingCapacity();
        try lex(testing.allocator, &dotenv, buf[0..n], &toks);
        var at: usize = 0;
        for (toks.items) |t| {
            try testing.expect(t.start >= at and t.start < t.end and t.end <= n);
            at = t.end;
        }
    }
}

test "git's files (#427): a comment line only from its first byte; a rebase todo's command only as its first word" {
    const commit: Rules = .{ .comment_lines = '#' };
    try expectTokens(&commit, "# Please enter the commit message", "# Please enter the commit message:comment");
    try expectTokens(&commit, "fix #12: a # mid-line is text", "");
    try expectTokens(&commit, " # indented: text", "");
    try expectTokens(&commit, "#\r\n", "#:comment");
    const todo: Rules = .{ .comment_lines = '#', .commands = &.{ "pick", "p", "squash", "s" } };
    try expectTokens(&todo, "pick 1a2b3c4 s: add p to the parser", "pick:keyword");
    try expectTokens(&todo, "  s 1a2b3c4 squash it", "s:keyword");
    try expectTokens(&todo, "picked 1a2b3c4", "");
    try expectTokens(&todo, "# p, pick <commit> = use commit", "# p, pick <commit> = use commit:comment");
}
