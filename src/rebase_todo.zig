// SPDX-License-Identifier: MIT

//! An interactive rebase's todo list (#430), `git-rebase-todo`, read as
//! rows: each commit's line (`pick <id> <subject>`, and `reword`, `edit`,
//! `squash`, `fixup`, `drop`, short forms too) a row whose command can be
//! changed, every other line that isn't a comment or blank (`exec`,
//! `break`, `label`, `reset`, `merge`, `update-ref`, anything unknown) a
//! row shown as written. Comments and blank lines aren't rows; they stay
//! where they are in the text. What the rows ask is an `Edit` of the
//! text, so the list is only a view of it: undo, save and the text view
//! see one thing.
//!
//! Spec: https://git-scm.com/docs/git-rebase#_interactive_mode (the
//! commands as `git rebase -i`'s own todo help lists them).
// ponytail: `#` alone is a comment (git's default `core.commentChar`);
// a todo written with another comment character shows its comment
// lines as rows of text, nothing lost.

const std = @import("std");

/// Rows read, at most; past these the rest stay text only (`Todo.more`).
pub const max_rows = 10_000;

/// A commit row's command, in the dropdown's order.
pub const Command = enum {
    pick,
    reword,
    edit,
    squash,
    fixup,
    drop,

    /// Its name as git writes it.
    pub fn name(c: Command) []const u8 {
        return @tagName(c);
    }

    /// The command a key sets (git's short forms: p, r, e, s, f, d).
    pub fn ofKey(ch: u8) ?Command {
        return switch (ch) {
            'p' => .pick,
            'r' => .reword,
            'e' => .edit,
            's' => .squash,
            'f' => .fixup,
            'd' => .drop,
            else => null,
        };
    }
};

/// The commands' names, `Command`'s order (the dropdown's options).
pub const names: [6][]const u8 = .{ "pick", "reword", "edit", "squash", "fixup", "drop" };

/// One row: a line of the text that isn't a comment or blank.
pub const Row = struct {
    /// The line's number (from 0).
    line: u32,
    /// Its bytes in the text, its line break left out.
    start: usize,
    end: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        commit: Commit,
        /// Shown as written (its bytes, valid UTF-8; else `not_utf8`).
        other,
        /// A line that isn't UTF-8: shown as such, edited as text.
        not_utf8,
    };
};

pub const Commit = struct {
    command: Command,
    /// The command word's bytes in the text (with `fixup`'s `-C`/`-c`).
    cmd_start: usize,
    cmd_end: usize,
    /// The commit as written (an abbreviated id, usually).
    id: []const u8,
    /// The rest of the line (past git's `# `, when it wrote one).
    subject: []const u8,
};

pub const Todo = struct {
    rows: []Row,
    /// Lines past `max_rows` rows, not read.
    more: bool,
};

/// One change to the text: `start..end` replaced by `text`.
pub const Edit = struct { start: usize, end: usize, text: []const u8 };

/// The rows of `text`, in `a` (the rows' slices point into `text`).
pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Todo {
    var rows: std.ArrayList(Row) = .empty;
    var at: usize = 0;
    var line: u32 = 0;
    while (at < text.len) : (line += 1) {
        const nl = std.mem.indexOfScalarPos(u8, text, at, '\n');
        var end = nl orelse text.len;
        if (end > at and text[end - 1] == '\r') end -= 1;
        const next = if (nl) |n| n + 1 else text.len;
        defer at = next;
        const body = std.mem.trim(u8, text[at..end], " \t");
        if (body.len == 0 or body[0] == '#') continue;
        if (rows.items.len == max_rows) return .{ .rows = rows.items, .more = true };
        try rows.append(a, .{ .line = line, .start = at, .end = end, .kind = kindOf(text, at, end) });
    }
    return .{ .rows = rows.items, .more = false };
}

/// What line `start..end` of `text` holds.
fn kindOf(text: []const u8, start: usize, end: usize) Row.Kind {
    const l = text[start..end];
    if (!std.unicode.utf8ValidateSlice(l)) return .not_utf8;
    var it = std.mem.tokenizeAny(u8, l, " \t");
    const word = it.next() orelse return .other;
    const cmd_start = start + (it.index - word.len);
    const command: Command = for ([_][2][]const u8{ .{ "pick", "p" }, .{ "reword", "r" }, .{ "edit", "e" }, .{ "squash", "s" }, .{ "fixup", "f" }, .{ "drop", "d" } }, 0..) |forms, k| {
        if (std.mem.eql(u8, word, forms[0]) or std.mem.eql(u8, word, forms[1])) break @fromBackingInt(@intCast(k));
    } else return .other;
    var cmd_end = cmd_start + word.len;
    var id = it.next() orelse return .other;
    // fixup -C / -c <commit>: the flag goes with the command.
    if (command == .fixup and (std.mem.eql(u8, id, "-C") or std.mem.eql(u8, id, "-c"))) {
        cmd_end = start + it.index;
        id = it.next() orelse return .other;
    }
    var rest = std.mem.trim(u8, l[it.index..], " \t");
    // Newer git writes `pick <id> # <subject>`.
    if (std.mem.startsWith(u8, rest, "# ")) rest = rest[2..];
    return .{ .commit = .{ .command = command, .cmd_start = cmd_start, .cmd_end = cmd_end, .id = id, .subject = rest } };
}

/// The edit setting row `r`'s command to `c`; null when it's that already
/// (a short form kept as written).
pub fn setCommand(r: Row, c: Command) ?Edit {
    const commit = switch (r.kind) {
        .commit => |x| x,
        else => return null,
    };
    if (commit.command == c) return null;
    return .{ .start = commit.cmd_start, .end = commit.cmd_end, .text = c.name() };
}

/// The edit moving row `from` to index `to` among `rows` (the rows
/// between shift by one), in `a`; null when nothing moves. Only the
/// moved line changes place: hidden lines and every line break stay.
pub fn move(a: std.mem.Allocator, text: []const u8, rows: []const Row, from: usize, to: usize) error{OutOfMemory}!?Edit {
    if (from == to or from >= rows.len or to >= rows.len) return null;
    const lo = rows[@min(from, to)];
    const hi = rows[@max(from, to)];
    // The lines from lo's to hi's: their contents and the breaks between.
    var contents: std.ArrayList([]const u8) = .empty;
    var breaks: std.ArrayList([]const u8) = .empty;
    var at = lo.start;
    while (true) {
        if (at >= hi.start) {
            try contents.append(a, text[hi.start..hi.end]);
            break;
        }
        const nl = std.mem.indexOfScalarPos(u8, text, at, '\n').?;
        const end = if (nl > at and text[nl - 1] == '\r') nl - 1 else nl;
        try contents.append(a, text[at..end]);
        try breaks.append(a, text[end .. nl + 1]);
        at = nl + 1;
    }
    const moved = contents.orderedRemove(rows[from].line - lo.line);
    try contents.insert(a, rows[to].line - lo.line, moved);
    var out: std.ArrayList(u8) = .empty;
    for (contents.items, 0..) |c, k| {
        try out.appendSlice(a, c);
        if (k < breaks.items.len) try out.appendSlice(a, breaks.items[k]);
    }
    return .{ .start = lo.start, .end = hi.end, .text = out.items };
}

const testing = std.testing;

/// `text` with `e` applied, in `testing.allocator`.
fn applied(text: []const u8, e: Edit) ![]u8 {
    return std.mem.concat(testing.allocator, u8, &.{ text[0..e.start], e.text, text[e.end..] });
}

const sample =
    \\pick 1a2b3c4 First change
    \\p 5d6e7f8 Second change
    \\exec make test
    \\fixup -C 9a8b7c6 Third, its message kept
    \\
    \\# Rebase 0000000..9a8b7c6 onto 0000000 (3 commands)
    \\#
    \\# Commands:
    \\# p, pick <commit> = use commit
    \\
;

test "rebase todo (#430): commits as rows with their command, id and subject; exec as text; comments and blank lines hidden" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), sample);
    try testing.expectEqual(4, t.rows.len);
    try testing.expect(!t.more);
    const c0 = t.rows[0].kind.commit;
    try testing.expectEqual(Command.pick, c0.command);
    try testing.expectEqualStrings("1a2b3c4", c0.id);
    try testing.expectEqualStrings("First change", c0.subject);
    try testing.expectEqualStrings("pick 1a2b3c4 First change", sample[t.rows[0].start..t.rows[0].end]);
    try testing.expectEqual(Command.pick, t.rows[1].kind.commit.command);
    try testing.expectEqualStrings("p", sample[t.rows[1].kind.commit.cmd_start..t.rows[1].kind.commit.cmd_end]);
    try testing.expect(t.rows[2].kind == .other);
    try testing.expectEqualStrings("exec make test", sample[t.rows[2].start..t.rows[2].end]);
    const c3 = t.rows[3].kind.commit;
    try testing.expectEqual(Command.fixup, c3.command);
    try testing.expectEqualStrings("fixup -C", sample[c3.cmd_start..c3.cmd_end]);
    try testing.expectEqualStrings("9a8b7c6", c3.id);
    try testing.expectEqual(3, t.rows[3].line);
}

test "rebase todo (#430): CRLF, leading blanks, tabs, no final line break, unknown words and lone commands" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = "  pick\tabc Sub ject\r\nfrobnicate x y\r\npick\r\nbreak\r\n\t# a comment\r\nlabel onto\r\nd 123 last";
    const t = try parse(arena.allocator(), text);
    try testing.expectEqual(6, t.rows.len);
    const c0 = t.rows[0].kind.commit;
    try testing.expectEqualStrings("abc", c0.id);
    try testing.expectEqualStrings("Sub ject", c0.subject);
    try testing.expectEqualStrings("  pick\tabc Sub ject", text[t.rows[0].start..t.rows[0].end]);
    // An unknown word, and `pick` with no commit: text rows.
    try testing.expect(t.rows[1].kind == .other);
    try testing.expect(t.rows[2].kind == .other);
    try testing.expect(t.rows[3].kind == .other);
    try testing.expectEqualStrings("label onto", text[t.rows[4].start..t.rows[4].end]);
    try testing.expectEqual(Command.drop, t.rows[5].kind.commit.command);
    try testing.expectEqualStrings("last", t.rows[5].kind.commit.subject);
    try testing.expectEqual(6, t.rows[5].line);
}

test "rebase todo (#430): a line that isn't UTF-8 is a row of its own, not shown as its bytes; a huge list stops at max_rows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "pick abc caf\xe9\npick def ok\n");
    try testing.expectEqual(2, t.rows.len);
    try testing.expect(t.rows[0].kind == .not_utf8);
    try testing.expect(t.rows[1].kind == .commit);
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..max_rows + 5) |i| try big.print(testing.allocator, "pick {x:0>7} c{d}\n", .{ i, i });
    const b = try parse(arena.allocator(), big.items);
    try testing.expectEqual(max_rows, b.rows.len);
    try testing.expect(b.more);
}

test "rebase todo (#430): setting a command rewrites only its word; fixup's -C goes with it; the same command is no edit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), sample);
    const e = setCommand(t.rows[1], .squash).?;
    const out = try applied(sample, e);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "pick 1a2b3c4 First change\nsquash 5d6e7f8 Second change\nexec"));
    const f = setCommand(t.rows[3], .pick).?;
    const out2 = try applied(sample, f);
    defer testing.allocator.free(out2);
    try testing.expect(std.mem.indexOf(u8, out2, "\npick 9a8b7c6 Third, its message kept\n") != null);
    try testing.expectEqual(null, setCommand(t.rows[0], .pick));
    // `p` set to pick: written out whole is an edit; keep it as is.
    try testing.expectEqual(null, setCommand(t.rows[1], .pick));
    try testing.expectEqual(null, setCommand(t.rows[3], .fixup));
}

test "rebase todo (#430): moving a row moves its line alone, down and up, past hidden lines; CRLF and the last line's missing break kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "pick a A\r\n# note\r\npick b B\r\npick c C";
    const t = try parse(a, text);
    try testing.expectEqual(3, t.rows.len);
    const down = (try move(a, text, t.rows, 0, 2)).?;
    const d = try applied(text, down);
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("# note\r\npick b B\r\npick c C\r\npick a A", d);
    const up = (try move(a, text, t.rows, 2, 0)).?;
    const u = try applied(text, up);
    defer testing.allocator.free(u);
    try testing.expectEqualStrings("pick c C\r\npick a A\r\n# note\r\npick b B", u);
    const one = (try move(a, text, t.rows, 1, 2)).?;
    const o = try applied(text, one);
    defer testing.allocator.free(o);
    try testing.expectEqualStrings("pick a A\r\n# note\r\npick c C\r\npick b B", o);
    try testing.expectEqual(null, try move(a, text, t.rows, 1, 1));
    try testing.expectEqual(null, try move(a, text, t.rows, 5, 0));
}

/// Runs git in `root` (no user or system config), failing the test on
/// a non-zero exit; its stdout, owned.
fn git(root: []const u8, env: ?*const std.process.Environ.Map, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = root }, .environ_map = env });
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

test "rebase todo (#430): git's own todo, from a real `git rebase -i`, reordered and squashed through the edits, then run by git" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    for ([_][]const u8{ "GIT_EDITOR", "VISUAL", "EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_DIR", "GIT_WORK_TREE" }) |k| _ = env.swapRemove(k);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("HOME", root);
    testing.allocator.free(git(root, &env, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest);
    for ([_][]const u8{ "base", "one", "two", "three" }) |m| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = m, .data = m });
        testing.allocator.free(try git(root, &env, &.{ "add", m }));
        testing.allocator.free(try git(root, &env, &.{ "commit", "-q", "-m", m }));
    }
    // git's todo copied out by a sequence editor that keeps the editing
    // for a second run: the first only reads it, aborted.
    var copy_buf: [std.fs.max_path_bytes]u8 = undefined;
    const copy = try std.fmt.bufPrint(&copy_buf, "{s}/todo.copy", .{root});
    const grab = try std.fmt.allocPrint(testing.allocator, "cp \"$1\" '{s}' && false", .{copy});
    defer testing.allocator.free(grab);
    const seq = try std.fmt.allocPrint(testing.allocator, "sh -c '{s}' -", .{grab});
    defer testing.allocator.free(seq);
    try env.put("GIT_SEQUENCE_EDITOR", seq);
    _ = git(root, &env, &.{ "rebase", "-q", "-i", "HEAD~3" }) catch {};
    const todo = try tmp.dir.readFileAlloc(testing.io, "todo.copy", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(todo);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = try parse(a, todo);
    try testing.expectEqual(3, t.rows.len);
    try testing.expectEqualStrings("one", t.rows[0].kind.commit.subject);
    // "three" moved first, "two" folded into "one" (fixup).
    var text = try applied(todo, (try move(a, todo, t.rows, 2, 0)).?);
    defer testing.allocator.free(text);
    t = try parse(a, text);
    const squashed = try applied(text, setCommand(t.rows[2], .fixup).?);
    testing.allocator.free(text);
    text = squashed;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "todo.new", .data = text });
    const put = try std.fmt.allocPrint(testing.allocator, "sh -c 'cp \"{s}/todo.new\" \"$1\"' -", .{root});
    defer testing.allocator.free(put);
    try env.put("GIT_SEQUENCE_EDITOR", put);
    testing.allocator.free(try git(root, &env, &.{ "rebase", "-q", "-i", "HEAD~3" }));
    const log = try git(root, &env, &.{ "log", "--format=%s" });
    defer testing.allocator.free(log);
    try testing.expectEqualStrings("one\nthree\nbase\n", log);
}
