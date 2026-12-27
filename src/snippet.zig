// SPDX-License-Identifier: MIT

//! Snippet bodies (#558) in VS Code's syntax, which LSP's snippets use
//! too: `$1`, `${1:default}` (nested), `${1|one,two|}`, `$0` the end,
//! variables `$NAME`, `${NAME:default}`, escapes `\$ \} \\`. `parse`
//! reads a body defensively (bounded: its bytes, stops, numbers and
//! nesting; refused in words with a column), `expand` makes one
//! instance's text and its stops' ranges: variables filled in, the line's
//! indentation after each line break, CRLF when the file uses it.
//!
//! Syntax: https://code.visualstudio.com/docs/editing/userdefinedsnippets#_snippet-syntax
//! and LSP 3.17's "Snippet Syntax" (§3.17 `InsertTextFormat.Snippet`).
// ponytail: a transform (`${TM_FILENAME/(.*)/${1:/upcase}/}`) is read
// and its variable inserted untransformed; a choice inserts its first
// option, no dropdown; an unknown variable inserts its name as text, not
// as a placeholder. Upgrades: `find.zig`'s templates and VS Code's format
// syntax; a popup at the stop as completion's; a stop numbered past the
// others.

const std = @import("std");

/// Most bytes of a body.
pub const max_body = 64 * 1024;
/// Most distinct stop numbers in a body.
pub const max_stops = 100;
/// The highest stop number.
pub const max_stop_number = 999;
/// Most nesting of `${…}`.
pub const max_depth = 8;

/// Where and why a body was refused: a 1-based column (a byte's).
pub const Diagnostic = struct { column: usize = 0, why: []const u8 = "" };

/// A piece of a parsed body.
pub const Piece = union(enum) {
    text: []const u8,
    stop: struct { number: u16, default: []const Piece = &.{} },
    variable: struct { name: []const u8, default: []const Piece = &.{} },
};

pub const Parsed = struct {
    pieces: []const Piece,
};

/// What the variables are.
pub const Vars = struct {
    /// The file's name, its folder left out.
    file_name: []const u8 = "",
    /// The selection the snippet replaces (`TM_SELECTED_TEXT`).
    selected: []const u8 = "",
    /// The caret's line, 0-based; null while unknown (lines still counted).
    line: ?usize = null,
    /// The clipboard; null: not read.
    clipboard: ?[]const u8 = null,
    /// Seconds since the epoch, for `CURRENT_*`; null: those empty.
    now_s: ?i64 = null,
    /// The local time's offset from UTC, in minutes.
    zone_min: i16 = 0,
    /// Line breaks as CRLF.
    crlf: bool = false,
    /// What a tab in the body becomes: the file's indent unit.
    tab: []const u8 = "\t",
};

/// Most bytes one expansion writes (`Budget.one`).
pub const max_output = 1 << 20;
/// Most pieces one expansion visits, mirrored ones counted again.
pub const max_steps = 1 << 20;

/// What expansions may still spend, shared by every instance of one
/// insertion: bytes written and pieces visited (#558 review: mirrors of
/// empty variables cost work while writing nothing).
pub const Budget = struct {
    bytes: usize,
    steps: usize,

    /// One expansion's worth.
    pub fn one() Budget {
        return .{ .bytes = max_output, .steps = max_steps };
    }
};

/// A stop's range in the expanded text; `$0` is number 0. `parent` the
/// stop it's nested in.
pub const Stop = struct { number: u16, from: usize, to: usize, parent: ?u16 = null };

pub const Expanded = struct { text: []const u8, stops: []const Stop };

/// Reads `body`; refused (`InvalidSnippet`, `diag` saying why) past the
/// limits or when a `${` isn't closed.
pub fn parse(a: std.mem.Allocator, body: []const u8, diag: *Diagnostic) error{ OutOfMemory, InvalidSnippet }!Parsed {
    if (body.len > max_body) {
        diag.* = .{ .column = max_body + 1, .why = std.fmt.comptimePrint("longer than {d} bytes", .{max_body}) };
        return error.InvalidSnippet;
    }
    var p: Parser = .{ .a = a, .s = body, .diag = diag };
    const pieces = try p.list(0, false);
    return .{ .pieces = pieces };
}

/// Whether `body` uses `name` as a variable (`CLIPBOARD` read first).
pub fn uses(p: Parsed, name: []const u8) bool {
    return usesIn(p.pieces, name);
}

fn usesIn(pieces: []const Piece, name: []const u8) bool {
    for (pieces) |pc| switch (pc) {
        .text => {},
        .stop => |st| if (usesIn(st.default, name)) return true,
        .variable => |v| if (std.mem.eql(u8, v.name, name) or usesIn(v.default, name)) return true,
    };
    return false;
}

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,
    diag: *Diagnostic,
    seen: [max_stop_number + 1]bool = @splat(false),
    distinct: usize = 0,

    fn fail(p: *Parser, at: usize, why: []const u8) error{InvalidSnippet} {
        p.diag.* = .{ .column = at + 1, .why = why };
        return error.InvalidSnippet;
    }

    /// Pieces up to the end, or (`inside`) a `}` it takes.
    fn list(p: *Parser, depth: usize, inside: bool) error{ OutOfMemory, InvalidSnippet }![]const Piece {
        var out: std.ArrayList(Piece) = .empty;
        var text: std.ArrayList(u8) = .empty;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '\\' and p.i + 1 < p.s.len and std.mem.indexOfScalar(u8, "$}\\", p.s[p.i + 1]) != null) {
                try text.append(p.a, p.s[p.i + 1]);
                p.i += 2;
            } else if (c == '}' and inside) {
                p.i += 1;
                try flush(p.a, &out, &text);
                return out.items;
            } else if (c == '$') {
                const start = p.i;
                if (try p.dollar(depth)) |pc| {
                    try flush(p.a, &out, &text);
                    try out.append(p.a, pc);
                } else {
                    p.i = start + 1;
                    try text.append(p.a, '$');
                }
            } else {
                try text.append(p.a, c);
                p.i += 1;
            }
        }
        if (inside) return p.fail(p.s.len, "a `${` not closed with `}`");
        try flush(p.a, &out, &text);
        return out.items;
    }

    fn flush(a: std.mem.Allocator, out: *std.ArrayList(Piece), text: *std.ArrayList(u8)) error{OutOfMemory}!void {
        if (text.items.len == 0) return;
        try out.append(a, .{ .text = text.items });
        text.* = .empty;
    }

    /// The piece at a `$`; null when it's a plain `$`.
    fn dollar(p: *Parser, depth: usize) error{ OutOfMemory, InvalidSnippet }!?Piece {
        const start = p.i;
        p.i += 1;
        if (p.i >= p.s.len) return null;
        const c = p.s[p.i];
        if (std.ascii.isDigit(c)) return .{ .stop = .{ .number = try p.number(start) } };
        if (isNameStart(c)) return .{ .variable = .{ .name = p.name() } };
        if (c != '{') return null;
        p.i += 1;
        if (depth + 1 > max_depth) return p.fail(start, std.fmt.comptimePrint("nested deeper than {d}", .{max_depth}));
        if (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) {
            const n = try p.number(start);
            if (p.i >= p.s.len) return p.fail(start, "a `${` not closed with `}`");
            switch (p.s[p.i]) {
                '}' => {
                    p.i += 1;
                    return .{ .stop = .{ .number = n } };
                },
                ':' => {
                    p.i += 1;
                    return .{ .stop = .{ .number = n, .default = try p.list(depth + 1, true) } };
                },
                '|' => {
                    p.i += 1;
                    const first = try p.choice(start);
                    const def = try p.a.alloc(Piece, 1);
                    def[0] = .{ .text = first };
                    return .{ .stop = .{ .number = n, .default = def } };
                },
                else => return p.fail(p.i, "a tab stop's number not followed by `}`, `:` or `|`"),
            }
        }
        if (p.i < p.s.len and isNameStart(p.s[p.i])) {
            const nm = p.name();
            if (p.i >= p.s.len) return p.fail(start, "a `${` not closed with `}`");
            switch (p.s[p.i]) {
                '}' => {
                    p.i += 1;
                    return .{ .variable = .{ .name = nm } };
                },
                ':' => {
                    p.i += 1;
                    return .{ .variable = .{ .name = nm, .default = try p.list(depth + 1, true) } };
                },
                '/' => {
                    try p.transform(start);
                    return .{ .variable = .{ .name = nm } };
                },
                else => return p.fail(p.i, "a variable's name not followed by `}`, `:` or `/`"),
            }
        }
        return p.fail(start, "`${` not followed by a number or a variable's name");
    }

    fn number(p: *Parser, start: usize) error{InvalidSnippet}!u16 {
        var n: usize = 0;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (p.i += 1) {
            n = n * 10 + (p.s[p.i] - '0');
            if (n > max_stop_number) return p.fail(start, std.fmt.comptimePrint("a tab stop past {d}", .{max_stop_number}));
        }
        if (!p.seen[n]) {
            p.seen[n] = true;
            p.distinct += 1;
            if (p.distinct > max_stops) return p.fail(start, std.fmt.comptimePrint("more than {d} tab stops", .{max_stops}));
        }
        return @intCast(n);
    }

    fn name(p: *Parser) []const u8 {
        const from = p.i;
        while (p.i < p.s.len and (isNameStart(p.s[p.i]) or std.ascii.isDigit(p.s[p.i]))) p.i += 1;
        return p.s[from..p.i];
    }

    /// A choice's options to its `|}`; the first, unescaped.
    fn choice(p: *Parser, start: usize) error{ OutOfMemory, InvalidSnippet }![]const u8 {
        var first: std.ArrayList(u8) = .empty;
        var in_first = true;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '\\' and p.i + 1 < p.s.len and std.mem.indexOfScalar(u8, "$}\\,|", p.s[p.i + 1]) != null) {
                if (in_first) try first.append(p.a, p.s[p.i + 1]);
                p.i += 2;
            } else if (c == '|') {
                if (p.i + 1 < p.s.len and p.s[p.i + 1] == '}') {
                    p.i += 2;
                    return first.items;
                }
                return p.fail(p.i, "a choice not closed with `|}`");
            } else {
                if (c == ',') in_first = false else if (in_first) try first.append(p.a, c);
                p.i += 1;
            }
        }
        return p.fail(start, "a choice not closed with `|}`");
    }

    /// `/regex/format/options}`, read over and left out (see the
    /// file's ponytail).
    fn transform(p: *Parser, start: usize) error{InvalidSnippet}!void {
        p.i += 1; // the first `/`
        // The regex, to an unescaped `/`.
        while (p.i < p.s.len and p.s[p.i] != '/') p.i += if (p.s[p.i] == '\\' and p.i + 1 < p.s.len) 2 else 1;
        if (p.i >= p.s.len) return p.fail(start, "a transform not closed with `/`");
        p.i += 1;
        // The format, its `${…}` skipped whole.
        var braces: usize = 0;
        while (p.i < p.s.len and (braces > 0 or p.s[p.i] != '/')) {
            const c = p.s[p.i];
            if (c == '\\' and p.i + 1 < p.s.len) {
                p.i += 2;
                continue;
            }
            if (c == '{') braces += 1;
            if (c == '}') braces -|= 1;
            p.i += 1;
        }
        if (p.i >= p.s.len) return p.fail(start, "a transform not closed with `/`");
        p.i += 1;
        while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
        if (p.i >= p.s.len or p.s[p.i] != '}') return p.fail(start, "a transform not closed with `}`");
        p.i += 1;
    }
};

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

/// One instance of `p`: its text (`indent` after each of the body's line
/// breaks, CRLF when `vars.crlf`, a tab as `vars.tab`; variables' values
/// as they are) and its stops, in the order they come, `$0` at the end
/// when none was written. A stop with no default takes the first default
/// its number has elsewhere (a mirror), as text, never inside its own
/// expansion. `TooLarge` past what `budget` has left; what's spent taken
/// from it.
pub fn expand(a: std.mem.Allocator, p: Parsed, vars: Vars, indent: []const u8, budget: *Budget) error{ OutOfMemory, TooLarge }!Expanded {
    // At most `max_output` a place, whatever the others leave (#568 review).
    var x: Expander = .{ .a = a, .vars = vars, .indent = indent, .budget = @min(budget.bytes, max_output), .steps = budget.steps };
    // Its visits counted too (#568 review: once a place, for every place).
    x.steps = std.math.sub(usize, x.steps, findDefaults(p.pieces, &x.defaults)) catch return error.TooLarge;
    try x.walk(p.pieces, null, true);
    budget.bytes -= x.out.items.len;
    budget.steps = x.steps;
    const has_end = for (x.stops.items) |st| {
        if (st.number == 0) break true;
    } else false;
    if (!has_end) try x.stops.append(a, .{ .number = 0, .from = x.out.items.len, .to = x.out.items.len });
    return .{ .text = x.out.items, .stops = x.stops.items };
}

/// The pieces visited.
fn findDefaults(pieces: []const Piece, defaults: *[max_stop_number + 1]?[]const Piece) usize {
    var n: usize = pieces.len;
    for (pieces) |pc| switch (pc) {
        .text => {},
        .stop => |st| {
            if (st.default.len > 0 and defaults[st.number] == null) defaults[st.number] = st.default;
            n += findDefaults(st.default, defaults);
        },
        .variable => |v| n += findDefaults(v.default, defaults),
    };
    return n;
}

const Expander = struct {
    a: std.mem.Allocator,
    vars: Vars,
    indent: []const u8,
    budget: usize,
    out: std.ArrayList(u8) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    defaults: [max_stop_number + 1]?[]const Piece = @splat(null),
    /// Mirrors being written: their own defaults' stops aren't recorded
    /// again, and one can't take itself in.
    mirroring: usize = 0,
    /// Pieces it may still visit.
    steps: usize,
    /// Stops being mirrored now: not mirrored inside themselves.
    active: std.StaticBitSet(max_stop_number + 1) = .empty,

    const Error = error{ OutOfMemory, TooLarge };

    fn add(x: *Expander, bytes: []const u8) Error!void {
        if (x.out.items.len + bytes.len > x.budget) return error.TooLarge;
        try x.out.appendSlice(x.a, bytes);
    }

    /// The body's own text: line breaks indented, tabs the indent unit.
    fn put(x: *Expander, text: []const u8) Error!void {
        for (text) |c| switch (c) {
            '\n' => {
                if (x.vars.crlf and !(x.out.items.len > 0 and x.out.items[x.out.items.len - 1] == '\r')) try x.add("\r");
                try x.add("\n");
                try x.add(x.indent);
            },
            '\t' => try x.add(x.vars.tab),
            else => try x.add(&.{c}),
        };
    }

    fn walk(x: *Expander, pieces: []const Piece, parent: ?u16, record: bool) Error!void {
        for (pieces) |pc| {
            if (x.steps == 0) return error.TooLarge;
            x.steps -= 1;
            try x.piece(pc, parent, record);
        }
    }

    fn piece(x: *Expander, pc: Piece, parent: ?u16, record: bool) Error!void {
        switch (pc) {
            .text => |t| try x.put(t),
            .stop => |st| {
                const from = x.out.items.len;
                if (st.default.len > 0) {
                    const was = x.active.isSet(st.number);
                    x.active.set(st.number);
                    defer if (!was) x.active.unset(st.number);
                    try x.walk(st.default, st.number, record);
                } else if (x.defaults[st.number]) |d| if (!x.active.isSet(st.number)) {
                    // A chain of mirrors deeper than that: refused, not
                    // left empty here and whole there (#568 review).
                    if (x.mirroring >= max_depth) return error.TooLarge;
                    x.mirroring += 1;
                    x.active.set(st.number);
                    defer {
                        x.mirroring -= 1;
                        x.active.unset(st.number);
                    }
                    try x.walk(d, st.number, false);
                };
                if (record) try x.stops.append(x.a, .{ .number = st.number, .from = from, .to = x.out.items.len, .parent = parent });
            },
            .variable => |v| {
                const value = try x.variable(v.name);
                if (value) |t| {
                    if (t.len > 0) return x.add(t); // as it is, not indented again
                }
                if (v.default.len > 0) {
                    try x.walk(v.default, parent, record);
                } else if (value == null) try x.put(v.name);
            },
        }
    }

    /// A variable's value; null for one swala doesn't know.
    fn variable(x: *Expander, n: []const u8) error{OutOfMemory}!?[]const u8 {
        const v = x.vars;
        if (eq(n, "TM_SELECTED_TEXT")) return v.selected;
        if (eq(n, "TM_FILENAME")) return v.file_name;
        if (eq(n, "TM_FILENAME_BASE")) {
            const dot = std.mem.lastIndexOfScalar(u8, v.file_name, '.') orelse return v.file_name;
            return if (dot == 0) v.file_name else v.file_name[0..dot];
        }
        if (eq(n, "TM_LINE_NUMBER")) return if (v.line) |l| try std.fmt.allocPrint(x.a, "{d}", .{l + 1}) else "";
        if (eq(n, "TM_LINE_INDEX")) return if (v.line) |l| try std.fmt.allocPrint(x.a, "{d}", .{l}) else "";
        if (eq(n, "CLIPBOARD")) return v.clipboard orelse "";
        const dated = [_][]const u8{ "CURRENT_YEAR", "CURRENT_YEAR_SHORT", "CURRENT_MONTH", "CURRENT_DATE", "CURRENT_HOUR", "CURRENT_MINUTE", "CURRENT_SECOND" };
        for (dated) |d| if (eq(n, d)) {
            // Within years 1970 to 9999; a zone within a day.
            const now = std.math.clamp(v.now_s orelse return "", 0, 253402300799);
            const zone = std.math.clamp(@as(i64, v.zone_min), -24 * 60, 24 * 60);
            const local: u64 = @intCast(std.math.clamp(now + zone * 60, 0, 253402300799));
            const es: std.time.epoch.EpochSeconds = .{ .secs = local };
            const day = es.getEpochDay().calculateYearDay();
            const md = day.calculateMonthDay();
            const ds = es.getDaySeconds();
            if (eq(n, "CURRENT_YEAR")) return try std.fmt.allocPrint(x.a, "{d}", .{day.year});
            if (eq(n, "CURRENT_YEAR_SHORT")) return try std.fmt.allocPrint(x.a, "{d:0>2}", .{day.year % 100});
            if (eq(n, "CURRENT_MONTH")) return try std.fmt.allocPrint(x.a, "{d:0>2}", .{md.month.numeric()});
            if (eq(n, "CURRENT_DATE")) return try std.fmt.allocPrint(x.a, "{d:0>2}", .{md.day_index + 1});
            if (eq(n, "CURRENT_HOUR")) return try std.fmt.allocPrint(x.a, "{d:0>2}", .{ds.getHoursIntoDay()});
            if (eq(n, "CURRENT_MINUTE")) return try std.fmt.allocPrint(x.a, "{d:0>2}", .{ds.getMinutesIntoHour()});
            return try std.fmt.allocPrint(x.a, "{d:0>2}", .{ds.getSecondsIntoMinute()});
        };
        return null;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

fn run(a: std.mem.Allocator, body: []const u8, vars: Vars, indent: []const u8) !Expanded {
    var d: Diagnostic = .{};
    var budget: Budget = .one();
    return expand(a, try parse(a, body, &d), vars, indent, &budget);
}

fn expectStop(x: Expanded, i: usize, number: u16, text: []const u8) !void {
    try testing.expectEqual(number, x.stops[i].number);
    try testing.expectEqualStrings(text, x.text[x.stops[i].from..x.stops[i].to]);
}

test "snippet (#558): stops, defaults nested, choices, $0, escapes; no $0: the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try run(a, "for (${1:i} = ${2:0}; $1 < ${3:n ${4:x}}) {$0}", .{}, "");
    try testing.expectEqualStrings("for (i = 0; i < n x) {}", one.text);
    try expectStop(one, 0, 1, "i");
    try expectStop(one, 1, 2, "0");
    try expectStop(one, 2, 1, "i"); // a mirror
    try expectStop(one, 3, 4, "x");
    try testing.expectEqual(3, one.stops[3].parent.?);
    try expectStop(one, 4, 3, "n x");
    try expectStop(one, 5, 0, "");
    const two = try run(a, "\\$x \\} \\\\ ${1|a\\,b,c|} ${2} $", .{}, "");
    try testing.expectEqualStrings("$x } \\ a,b  $", two.text);
    try expectStop(two, 0, 1, "a,b");
    try expectStop(two, 1, 2, "");
    try expectStop(two, 2, 0, ""); // none written: at the end
    try testing.expectEqual(two.text.len, two.stops[2].from);
    const three = try run(a, "${0:sel}x}", .{}, "");
    try testing.expectEqualStrings("selx}", three.text);
    try expectStop(three, 0, 0, "sel");
    try testing.expectEqual(1, three.stops.len);
}

test "snippet (#558): variables, their defaults; unknown ones their names; transforms untransformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 2026-12-27 01:02:03 UTC, three hours ahead locally.
    const vars: Vars = .{ .file_name = "main.zig", .selected = "sel", .line = 4, .clipboard = "clip", .now_s = 1798333323, .zone_min = 180 };
    const x = try run(a, "$TM_FILENAME ${TM_FILENAME_BASE} $TM_SELECTED_TEXT $TM_LINE_NUMBER $CLIPBOARD $CURRENT_YEAR-$CURRENT_MONTH-$CURRENT_DATE $CURRENT_HOUR $NOPE ${NOPE:d} ${TM_FILENAME/(.*)/${1:/upcase}/g}", vars, "");
    try testing.expectEqualStrings("main.zig main sel 5 clip 2026-12-27 04 NOPE d main.zig", x.text);
    // Empty: the default; unknown line: empty.
    const y = try run(a, "${TM_SELECTED_TEXT:none}|$TM_LINE_NUMBER|${CLIPBOARD:c}", .{}, "");
    try testing.expectEqualStrings("none||c", y.text);
    var d: Diagnostic = .{};
    try testing.expect(uses(try parse(a, "a ${1:${CLIPBOARD}}", &d), "CLIPBOARD"));
}

test "snippet (#558): the indentation after each line break; CRLF" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try run(a, "if ($1) {\n\t$0\n}", .{ .crlf = true }, "    ");
    try testing.expectEqualStrings("if () {\r\n    \t\r\n    }", x.text);
    try expectStop(x, 1, 0, "");
    try testing.expectEqual(14, x.stops[1].from);
}

test "snippet (#558 review): mirrors nested to blow up, and a long indentation, stop at the budget; values not indented again; $0 only in a default not used is no end; tabs as the indent unit; any time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostic = .{};
    // Each stop holds the one before ten times: 10^8 bytes.
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "${1:x}");
    for (2..9) |n| {
        try body.print(a, "${{{d}:", .{n});
        for (0..10) |_| try body.print(a, "${d}", .{n - 1});
        try body.appendSlice(a, "}");
    }
    var budget: Budget = .one();
    try testing.expectError(error.TooLarge, expand(a, try parse(a, body.items, &d), .{}, "", &budget));
    // The same nesting over an empty variable writes nothing: the steps stop it.
    body.clearRetainingCapacity();
    try body.appendSlice(a, "${1:$TM_SELECTED_TEXT}");
    for (2..9) |n| {
        try body.print(a, "${{{d}:", .{n});
        for (0..10) |_| try body.print(a, "${d}", .{n - 1});
        try body.appendSlice(a, "}");
    }
    budget = .one();
    try testing.expectError(error.TooLarge, expand(a, try parse(a, body.items, &d), .{}, "", &budget));
    // A stop holding mirrors of itself: written once, not again inside.
    const self = try run(a, "${1:a$1$1}", .{}, "");
    try testing.expectEqualStrings("a", self.text);
    // Finding defaults counts against the shared steps (#568 review).
    var few: Budget = .{ .bytes = max_output, .steps = 3 };
    try testing.expectError(error.TooLarge, expand(a, try parse(a, "${TM_SELECTED_TEXT:$X$X$X$X}", &d), .{ .selected = "s" }, "", &few));
    // A chain of mirrors past `max_depth`: refused, not half filled in.
    try testing.expectError(error.TooLarge, run(a, "$1|${1:$2}${2:$3}${3:$4}${4:$5}${5:$6}${6:$7}${7:$8}${8:$9}${9:x}", .{}, ""));
    // One place past `max_output`, though the budget for two has room.
    var two: Budget = .{ .bytes = 2 * max_output, .steps = max_steps };
    const wide = try a.alloc(u8, max_output + max_output / 2);
    @memset(wide, 's');
    try testing.expectError(error.TooLarge, expand(a, try parse(a, "[$TM_SELECTED_TEXT]", &d), .{ .selected = wide }, "", &two));
    const lines = try a.alloc(u8, 60_000);
    @memset(lines, '\n');
    budget = .one();
    try testing.expectError(error.TooLarge, expand(a, try parse(a, lines, &d), .{}, &@as([32]u8, @splat(' ')), &budget));
    const sel = try run(a, "{\n\t$TM_SELECTED_TEXT\n}", .{ .selected = "a\n  b", .tab = "  " }, "    ");
    try testing.expectEqualStrings("{\n      a\n  b\n    }", sel.text);
    // `$0` in an empty variable's default is used; in one with a value, not.
    const used = try run(a, "${1:a}${TM_SELECTED_TEXT:$0}", .{}, "");
    try testing.expectEqual(2, used.stops.len);
    const unused = try run(a, "${1:a}${TM_SELECTED_TEXT:$0}", .{ .selected = "s" }, "");
    try testing.expectEqual(0, unused.stops[1].number);
    try testing.expectEqual(unused.text.len, unused.stops[1].from);
    for ([_]i64{ std.math.minInt(i64), -1, std.math.maxInt(i64) }) |t| _ = try run(a, "$CURRENT_YEAR $CURRENT_SECOND", .{ .now_s = t, .zone_min = std.math.maxInt(i16) }, "");
}

test "snippet (#558): refused in words, with a column" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{
        .{ "ab ${1:x", 9, "a `${` not closed with `}`" },
        .{ "${1000}", 1, "a tab stop past 999" },
        .{ "${1|a,b}", 1, "a choice not closed with `|}`" },
        .{ "${}", 1, "`${` not followed by a number or a variable's name" },
        .{ "${1:${1:${1:${1:${1:${1:${1:${1:${1:x}}}}}}}}}", 33, "nested deeper than 8" },
    }) |w| {
        var d: Diagnostic = .{};
        try testing.expectError(error.InvalidSnippet, parse(a, w[0], &d));
        try testing.expectEqual(w[1], d.column);
        try testing.expectEqualStrings(w[2], d.why);
    }
    var d: Diagnostic = .{};
    const big = try a.alloc(u8, max_body + 1);
    @memset(big, 'x');
    try testing.expectError(error.InvalidSnippet, parse(a, big, &d));
    var many: std.ArrayList(u8) = .empty;
    for (1..max_stops + 2) |i| try many.print(a, "${d}", .{i});
    try testing.expectError(error.InvalidSnippet, parse(a, many.items, &d));
}

test "snippet (#558): every prefix and byte flip refused or within the text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const corpus = "for (${1:i} = ${2|a,b|}; ${3:n ${4:$TM_FILENAME}}) {\n\t$0 ${X/(.)/${1:/up}/g} \\$ $1\n}";
    var buf: [corpus.len]u8 = undefined;
    for (0..corpus.len + 1) |n| try within(a, corpus[0..n]);
    for (0..corpus.len) |i| for ([_]u8{ 0x01, 0x20, 0x80, 0xff }) |m| {
        @memcpy(&buf, corpus);
        buf[i] ^= m;
        try within(a, &buf);
    };
}

fn within(a: std.mem.Allocator, body: []const u8) !void {
    var d: Diagnostic = .{};
    const p = parse(a, body, &d) catch |e| switch (e) {
        error.InvalidSnippet => return,
        else => return e,
    };
    var budget: Budget = .one();
    const x = expand(a, p, .{ .file_name = "f.zig" }, "  ", &budget) catch |e| switch (e) {
        error.TooLarge => return,
        else => return e,
    };
    for (x.stops) |st| try testing.expect(st.from <= st.to and st.to <= x.text.len);
}

test "snippet (#558): fuzz" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const n = smith.slice(&buf);
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            try within(arena.allocator(), buf[0..n]);
        }
    }.one, .{});
}
