// SPDX-License-Identifier: MIT

//! Vim mode (#144): modal editing over the editor's own selections, as
//! Zed's vim mode and VS Code's vim extensions, on top of any keymap
//! preset (`vim_mode` in config.json, off by default).
//!
//! Modes: normal, insert, visual (characters) and visual line, and an
//! operator pending in normal mode. Motions: `h j k l`, `w b e` (and
//! `W B E`), `0 ^ $`, `gg G`, `f t F T` with `; ,`, `%`; a count before
//! any (`3w`, `d2w`, `2dd`). Operators: `d c y > <` over a motion, doubled
//! for whole lines, or over a visual selection; `x X D C s S Y`, `p P`,
//! `u` and Ctrl+R, `i a I A o O`, `v V`, `.` (the last change again:
//! its keys, typed text and all), `/ ? n N` (the editor's search), and
//! an ex line: `:w`, `:q`, `:wq`, `:x`, `:<line>`.
//!
//! Every caret does the same, as swala's selections do: a motion moves
//! each, an operator acts at each, and a change at all of them is one
//! edit, one undo step. Registers: the unnamed one (one piece per
//! caret: pasted back one each when the carets are as many, else
//! joined) and `"+`, the system clipboard (`Effect.copy`,
//! `Effect.paste`).
//!
//! Reference: Vim's `:help motion.txt`, `:help change.txt`
//! (https://vimhelp.org/motion.txt.html, https://vimhelp.org/change.txt.html).
// ponytail: no `r`, `J`, `~`, text objects (`iw`, `a(`), marks, macros,
// named registers but `"+`, or visual block; a change that enters insert
// mode (`c`, `o`) is two undo steps (the delete, the typing); `.`
// after a visual change repeats nothing; `j`/`k` keep the byte column,
// not the screen column.

const std = @import("std");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const Rope = @import("rope.zig").Rope;

pub const Mode = enum {
    normal,
    insert,
    visual,
    visual_line,

    /// As Vim shows it ("-- INSERT --"), for the status bar.
    pub fn name(m: Mode) []const u8 {
        return switch (m) {
            .normal => "NORMAL",
            .insert => "INSERT",
            .visual => "VISUAL",
            .visual_line => "VISUAL LINE",
        };
    }
};

/// A key as vim reads it: a character typed, or a named key.
pub const Input = union(enum) {
    char: u21,
    escape,
    enter,
    backspace,
    left,
    right,
    up,
    down,
    home,
    end,
    /// Ctrl+R: redo.
    redo,
};

/// What the view does after a key.
pub const Effect = union(enum) {
    none,
    /// Not vim's: the keymap's (Escape in normal mode collapses carets).
    pass,
    save,
    quit,
    save_quit,
    /// To the system clipboard (`"+y`): the text, the register's.
    copy: []const u8,
    /// From the system clipboard (`"+p`, `"+P`): the view pastes it.
    paste,
    /// A message for the user (an unknown ex command).
    message: []const u8,
};

const Op = enum(u8) { delete = 'd', change = 'c', yank = 'y', indent = '>', outdent = '<', comment = 'g' };

const Wait = enum { none, g, f, t, F, T, register };

const MotionKey = enum { h, j, k, l, w, W, b, B, e, E, zero, caret, dollar, gg, G, f, t, F, T, semicolon, comma, percent };

const Motion = struct { to: usize, linewise: bool = false, inclusive: bool = false };

/// What a key can fail with: the editor's errors.
pub const Error = Editor.Error;

pub const Vim = struct {
    gpa: std.mem.Allocator,
    mode: Mode = .normal,
    count: u32 = 0,
    op: ?Op = null,
    op_count: u32 = 0,
    wait: Wait = .none,
    /// `"+` given: the next yank or paste is the system clipboard's.
    plus: bool = false,
    /// The unnamed register: its pieces (one per caret that filled it).
    text: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(u32) = .empty,
    linewise: bool = false,
    last_find: ?struct { kind: Wait, c: u21 } = null,
    /// The ex line or a search being typed (`:`, `/`, `?`), else 0.
    line_kind: u8 = 0,
    line: std.ArrayList(u8) = .empty,
    search_back: bool = false,
    /// Visual mode: per caret, where it started and where it is.
    anchors: std.ArrayList(usize) = .empty,
    cursors: std.ArrayList(usize) = .empty,
    /// `.`: the keys of the change being made and of the last one.
    recording: std.ArrayList(Input) = .empty,
    last_change: std.ArrayList(Input) = .empty,
    replaying: bool = false,
    /// What `>` puts in front of a line.
    indent: []const u8 = "    ",

    pub fn init(gpa: std.mem.Allocator) Vim {
        return .{ .gpa = gpa };
    }

    pub fn deinit(v: *Vim) void {
        inline for (.{ &v.text, &v.pieces, &v.line, &v.anchors, &v.cursors, &v.recording, &v.last_change }) |l| l.deinit(v.gpa);
        v.* = undefined;
    }

    /// What the status bar shows: the mode, or the line being typed.
    pub fn status(v: *const Vim, buf: []u8) []const u8 {
        if (v.line_kind != 0) return std.fmt.bufPrint(buf, "{c}{s}", .{ v.line_kind, v.line.items }) catch v.line.items;
        return v.mode.name();
    }

    /// Whether vim takes this key in place of the keymap: in normal and
    /// visual mode all but those with Ctrl, Alt or Super (save, the
    /// palette); in insert mode only Escape.
    pub fn takes(v: *const Vim, in: Input) bool {
        return switch (v.mode) {
            .insert => in == .escape,
            else => true,
        };
    }

    /// Text typed in insert mode (the view inserts it): kept for `.`.
    pub fn typed(v: *Vim, text: []const u8) !void {
        if (v.replaying) return;
        var it = (std.unicode.Utf8View.init(text) catch return).iterator();
        while (it.nextCodepoint()) |c| try v.recording.append(v.gpa, .{ .char = c });
    }

    /// A named key in insert mode the view acted on (Enter, Backspace):
    /// kept for `.`.
    pub fn typedKey(v: *Vim, in: Input) !void {
        if (v.replaying or v.mode != .insert) return;
        try v.recording.append(v.gpa, in);
    }

    /// Reads a key: the editor changed as it says, and what's left for
    /// the view.
    pub fn feed(v: *Vim, e: *Editor, author: Buffer.Author, in: Input) Error!Effect {
        if (!v.replaying and v.mode != .insert and v.line_kind == 0) try v.recording.append(v.gpa, in);
        if (v.line_kind != 0) return v.lineKey(e, author, in);
        if (v.mode == .insert) {
            // Only Escape comes here: back to normal, a character left.
            if (in != .escape) return .pass;
            v.mode = .normal;
            if (!v.replaying) try v.recording.append(v.gpa, .escape);
            try v.place(e, author, struct {
                fn f(r: *const Rope, c: usize) usize {
                    return if (c > r.lineStartAt(c)) prevChar(r, c) else c;
                }
            }.f);
            try v.endChange();
            return .none;
        }
        if (v.mode == .visual or v.mode == .visual_line) {
            const s = try e.selectionsOf(author);
            if (s.list.items.len != v.cursors.items.len) v.leaveVisual();
        }
        return v.normalKey(e, author, in);
    }

    fn reset(v: *Vim) void {
        v.count = 0;
        v.op = null;
        v.op_count = 0;
        v.wait = .none;
        v.plus = false;
    }

    /// A command done: what was recorded was a change (kept for `.`)
    /// or not (dropped).
    fn done(v: *Vim, change: bool) !void {
        v.reset();
        if (v.replaying) return;
        if (change and v.mode == .normal) {
            try v.endChange();
        } else if (!change) v.recording.clearRetainingCapacity();
    }

    fn endChange(v: *Vim) !void {
        if (v.replaying) return;
        v.last_change.clearRetainingCapacity();
        try v.last_change.appendSlice(v.gpa, v.recording.items);
        v.recording.clearRetainingCapacity();
    }

    fn leaveVisual(v: *Vim) void {
        v.mode = .normal;
        v.anchors.clearRetainingCapacity();
        v.cursors.clearRetainingCapacity();
    }

    fn n(v: *const Vim) u32 {
        return @max(1, v.count) * @max(1, v.op_count);
    }

    fn normalKey(v: *Vim, e: *Editor, author: Buffer.Author, in: Input) Error!Effect {
        const c: u21 = switch (in) {
            .char => |ch| ch,
            .escape => {
                const pending = v.count != 0 or v.op != null or v.wait != .none;
                if (v.mode != .normal) {
                    // Back to normal: each caret where its cursor was.
                    const to = try v.gpa.dupe(usize, v.cursors.items);
                    defer v.gpa.free(to);
                    v.leaveVisual();
                    try setCarets(e, author, to);
                } else if (!pending) {
                    try v.done(false);
                    return .pass;
                }
                try v.done(false);
                return .none;
            },
            .enter, .down => 'j',
            .backspace, .left => 'h',
            .right => 'l',
            .up => 'k',
            .home => '0',
            .end => '$',
            .redo => {
                for (0..v.n()) |_| try e.run(author, .{ .redo = .{} });
                try toChange(e, author);
                try v.clampAll(e, author);
                try v.done(false);
                return .none;
            },
        };
        switch (v.wait) {
            .register => {
                v.wait = .none;
                v.plus = c == '+' or c == '*';
                return .none;
            },
            .g => {
                v.wait = .none;
                if (c == 'g') return v.motionKey(e, author, .gg, 0);
                // #557: `gc` comments over a motion, `gcc` lines, a
                // visual selection's lines.
                if (c == 'c') {
                    if (v.mode == .visual or v.mode == .visual_line) {
                        v.mode = .visual_line;
                        return v.visualOp(e, author, .comment);
                    }
                    // `gcgc`: as `gcc`.
                    if (v.op == .comment) return v.lines(e, author, .comment);
                    if (v.op != null) {
                        try v.done(false);
                        return .none;
                    }
                    v.op = .comment;
                    return .none;
                }
                try v.done(false);
                return .none;
            },
            .f, .t, .F, .T => |w| {
                v.wait = .none;
                v.last_find = .{ .kind = w, .c = c };
                return v.motionKey(e, author, switch (w) {
                    .f => .f,
                    .t => .t,
                    .F => .F,
                    else => .T,
                }, c);
            },
            .none => {},
        }
        // A count: digits, a 0 only after another.
        if ((c >= '1' and c <= '9') or (c == '0' and (if (v.op != null) v.op_count else v.count) != 0)) {
            const d: u32 = c - '0';
            if (v.op != null) v.op_count = v.op_count *| 10 +| d else v.count = v.count *| 10 +| d;
            return .none;
        }
        const visual = v.mode == .visual or v.mode == .visual_line;
        switch (c) {
            'h' => return v.motionKey(e, author, .h, 0),
            'j' => return v.motionKey(e, author, .j, 0),
            'k' => return v.motionKey(e, author, .k, 0),
            'l', ' ' => return v.motionKey(e, author, .l, 0),
            'w' => return v.motionKey(e, author, .w, 0),
            'W' => return v.motionKey(e, author, .W, 0),
            'b' => return v.motionKey(e, author, .b, 0),
            'B' => return v.motionKey(e, author, .B, 0),
            'e' => return v.motionKey(e, author, .e, 0),
            'E' => return v.motionKey(e, author, .E, 0),
            '0' => return v.motionKey(e, author, .zero, 0),
            '^' => return v.motionKey(e, author, .caret, 0),
            '$' => return v.motionKey(e, author, .dollar, 0),
            'G' => return v.motionKey(e, author, .G, 0),
            '%' => return v.motionKey(e, author, .percent, 0),
            ';' => return v.motionKey(e, author, .semicolon, 0),
            ',' => return v.motionKey(e, author, .comma, 0),
            'g' => v.wait = .g,
            'f' => v.wait = .f,
            't' => v.wait = .t,
            'F' => v.wait = .F,
            'T' => v.wait = .T,
            '"' => v.wait = .register,
            'd', 'c', 'y', '>', '<' => {
                const op: Op = @fromBackingInt(@intCast(@as(u8, @intCast(c))));
                if (visual) return v.visualOp(e, author, op);
                if (v.op) |pending| {
                    if (pending == op) return v.lines(e, author, op);
                    if (pending == .comment and op == .change) return v.lines(e, author, .comment);
                    try v.done(false);
                    return .none;
                }
                v.op = op;
            },
            'x' => return if (visual) v.visualOp(e, author, .delete) else v.shorthand(e, author, .delete, .l),
            'X' => return v.shorthand(e, author, .delete, .h),
            'D' => return if (visual) v.visualLinesOp(e, author, .delete) else v.shorthand(e, author, .delete, .dollar),
            'C' => return if (visual) v.visualLinesOp(e, author, .change) else v.shorthand(e, author, .change, .dollar),
            's' => return if (visual) v.visualOp(e, author, .change) else v.shorthand(e, author, .change, .l),
            'S' => return if (visual) v.visualLinesOp(e, author, .change) else v.lines(e, author, .change),
            'Y' => return if (visual) v.visualLinesOp(e, author, .yank) else v.lines(e, author, .yank),
            'p', 'P' => return v.paste(e, author, c == 'P'),
            'u' => {
                for (0..v.n()) |_| try e.run(author, .{ .undo = .{} });
                try toChange(e, author);
                try v.clampAll(e, author);
                try v.done(false);
            },
            'i', 'a', 'I', 'A', 'o', 'O' => if (!visual) return v.enterInsert(e, author, @intCast(c)),
            'v', 'V' => {
                const want: Mode = if (c == 'v') .visual else .visual_line;
                if (v.mode == want) {
                    _ = try v.normalKey(e, author, .escape);
                } else if (visual) {
                    v.mode = want;
                    try v.showVisual(e, author);
                } else {
                    const s = try e.selectionsOf(author);
                    v.anchors.clearRetainingCapacity();
                    v.cursors.clearRetainingCapacity();
                    for (0..s.list.items.len) |i| {
                        try v.anchors.append(v.gpa, s.caret(&e.buffer, i));
                        try v.cursors.append(v.gpa, s.caret(&e.buffer, i));
                    }
                    v.mode = want;
                    try v.showVisual(e, author);
                }
                v.reset();
                v.recording.clearRetainingCapacity();
            },
            '.' => {
                v.reset();
                v.recording.clearRetainingCapacity();
                if (visual or v.last_change.items.len == 0) return .none;
                const keys = try v.gpa.dupe(Input, v.last_change.items);
                defer v.gpa.free(keys);
                v.replaying = true;
                defer v.replaying = false;
                for (keys) |k| {
                    if (v.mode == .insert) switch (k) {
                        .char => |ch| {
                            var b: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(ch, &b) catch continue;
                            try e.run(author, .{ .insert = .{ .text = b[0..len] } });
                            continue;
                        },
                        .enter => {
                            try e.run(author, .{ .insert = .{ .text = "\n" } });
                            continue;
                        },
                        .backspace => {
                            try e.run(author, .{ .delete = .{} });
                            continue;
                        },
                        else => {},
                    };
                    _ = try v.feed(e, author, k);
                }
            },
            'n', 'N' => {
                const back = v.search_back != (c == 'N');
                try v.searchStep(e, author, back);
                try v.done(false);
            },
            ':', '/', '?' => {
                v.reset();
                v.recording.clearRetainingCapacity();
                v.line_kind = @intCast(c);
                v.line.clearRetainingCapacity();
            },
            else => try v.done(false),
        }
        return .none;
    }

    /// `x`, `X`, `D`, `C`, `s`: an operator over a motion, in one key.
    fn shorthand(v: *Vim, e: *Editor, author: Buffer.Author, op: Op, m: MotionKey) !Effect {
        v.op = op;
        return v.motionKey(e, author, m, 0);
    }

    /// A motion: carets moved (normal), cursors moved (visual), or an
    /// operator applied over it.
    fn motionKey(v: *Vim, e: *Editor, author: Buffer.Author, key: MotionKey, ch: u21) !Effect {
        const b = &e.buffer;
        const r = &b.text;
        const s = try e.selectionsOf(author);
        const count = v.n();
        const explicit = v.count != 0 or v.op_count != 0;
        if (v.op) |op| {
            const ranges = try v.gpa.alloc([2]usize, s.list.items.len);
            defer v.gpa.free(ranges);
            var linewise = false;
            for (ranges, 0..) |*rg, i| {
                const c = s.caret(b, i);
                // `cw` is `ce` on a word (Vim's exception).
                const k = if (op == .change and (key == .w or key == .W) and !isSpace(at(r, c))) (if (key == .w) MotionKey.e else MotionKey.E) else key;
                const m = v.motion(r, c, k, ch, count, explicit, true) orelse {
                    rg.* = .{ c, c };
                    continue;
                };
                linewise = m.linewise;
                rg.* = if (m.linewise) lineSpan(r, @min(c, m.to), @max(c, m.to)) else .{ @min(c, m.to), if (m.inclusive) nextChar(r, @max(c, m.to)) else @max(c, m.to) };
                // `dw` on a line's last word leaves the line break.
                if ((k == .w or k == .W) and !m.linewise) {
                    const end_of = r.lineEndAt(rg[0]);
                    if (rg[1] > end_of and onlySpaceBefore(r, rg[1])) rg[1] = end_of;
                }
            }
            return v.apply(e, author, op, ranges, linewise);
        }
        if (v.mode == .visual or v.mode == .visual_line) {
            for (v.cursors.items) |*c| {
                if (v.motion(r, c.*, key, ch, count, explicit, false)) |m| c.* = clampNormal(r, m.to);
            }
            try v.showVisual(e, author);
            try v.done(false);
            return .none;
        }
        const to = try v.gpa.alloc(usize, s.list.items.len);
        defer v.gpa.free(to);
        for (to, 0..) |*t, i| {
            const c = s.caret(b, i);
            t.* = if (v.motion(r, c, key, ch, count, explicit, false)) |m| clampNormal(r, m.to) else c;
        }
        try setCarets(e, author, to);
        try v.done(false);
        return .none;
    }

    /// Where `key` goes from `c`, `count` times; null where it can't.
    fn motion(v: *Vim, r: *const Rope, c: usize, key: MotionKey, ch: u21, count: u32, explicit: bool, op: bool) ?Motion {
        const len = r.len();
        switch (key) {
            .h => {
                var p = c;
                for (0..count) |_| if (p > r.lineStartAt(c)) {
                    p = prevChar(r, p);
                };
                return if (p == c) null else .{ .to = p };
            },
            .l => {
                var p = c;
                const end = r.lineEndAt(c);
                for (0..count) |_| if (p < end) {
                    p = nextChar(r, p);
                };
                // An operator reaches the line's end; the caret stays on
                // its last character.
                if (!op and p == end and p > r.lineStartAt(c)) p = prevChar(r, p);
                return if (p == c) null else .{ .to = p };
            },
            .j, .k => {
                const col = c - r.lineStartAt(c);
                var start = r.lineStartAt(c);
                for (0..count) |_| {
                    if (key == .j) {
                        const end = r.lineEndAt(start);
                        if (end >= len) break;
                        start = afterBreak(r, end);
                    } else {
                        if (start == 0) break;
                        start = r.lineStartAt(start - 1);
                    }
                }
                if (start == r.lineStartAt(c) and !op) return null;
                if (start == r.lineStartAt(c) and op) {
                    // `dj` on the last line: nothing to join it with.
                    return null;
                }
                return .{ .to = @min(start + col, r.lineEndAt(start)), .linewise = true };
            },
            .w, .W, .b, .B, .e, .E => {
                const big = key == .W or key == .B or key == .E;
                var p = c;
                for (0..count) |_| p = switch (key) {
                    .w, .W => wordForward(r, p, big),
                    .b, .B => wordBack(r, p, big),
                    else => wordEnd(r, p, big),
                };
                if (p == c) return null;
                return .{ .to = @min(p, len), .inclusive = key == .e or key == .E };
            },
            .zero => return .{ .to = r.lineStartAt(c) },
            .caret => return .{ .to = firstNonBlank(r, c) },
            .dollar => {
                var start = r.lineStartAt(c);
                for (1..count) |_| {
                    const end = r.lineEndAt(start);
                    if (end >= len) break;
                    start = afterBreak(r, end);
                }
                const end = r.lineEndAt(start);
                // An operator takes the line to its end, the caret its
                // last character.
                if (op) return .{ .to = end };
                return .{ .to = if (end > start) prevChar(r, end) else end, .inclusive = true };
            },
            .gg, .G => {
                const lines_n = r.lineCount() orelse return null;
                const last = if (len > 0 and at(r, len - 1) == '\n') lines_n -| 2 else lines_n -| 1;
                const target: usize = if (explicit) @min(count - 1, last) else if (key == .gg) 0 else last;
                const start = r.lineStart(target) orelse return null;
                return .{ .to = firstNonBlank(r, start), .linewise = true };
            },
            .f, .t, .F, .T => return findInLine(r, c, key, ch, count),
            .semicolon, .comma => {
                const lf = v.last_find orelse return null;
                var k: MotionKey = switch (lf.kind) {
                    .f => .f,
                    .t => .t,
                    .F => .F,
                    else => .T,
                };
                if (key == .comma) k = switch (k) {
                    .f => .F,
                    .F => .f,
                    .t => .T,
                    else => .t,
                };
                // `;` after `t`: from the next character, or it stays.
                const from = if ((k == .t) and c + 1 < len) nextChar(r, c) else if (k == .T and c > 0) prevChar(r, c) else c;
                return findInLine(r, from, k, lf.c, count);
            },
            .percent => return matchBracket(r, c),
        }
    }

    /// `dd`, `cc`, `yy`, `>>`, `<<`, `S`, `Y`: whole lines, the count of
    /// them.
    fn lines(v: *Vim, e: *Editor, author: Buffer.Author, op: Op) !Effect {
        const b = &e.buffer;
        const r = &b.text;
        const s = try e.selectionsOf(author);
        const ranges = try v.gpa.alloc([2]usize, s.list.items.len);
        defer v.gpa.free(ranges);
        for (ranges, 0..) |*rg, i| {
            const c = s.caret(b, i);
            var last = r.lineStartAt(c);
            for (1..v.n()) |_| {
                const end = r.lineEndAt(last);
                if (end >= r.len()) break;
                last = afterBreak(r, end);
            }
            rg.* = lineSpan(r, c, last);
        }
        return v.apply(e, author, op, ranges, true);
    }

    fn visualOp(v: *Vim, e: *Editor, author: Buffer.Author, op: Op) !Effect {
        const r = &e.buffer.text;
        const line = v.mode == .visual_line;
        const ranges = try v.gpa.alloc([2]usize, v.cursors.items.len);
        defer v.gpa.free(ranges);
        for (ranges, v.anchors.items, v.cursors.items) |*rg, a, c| {
            rg.* = if (line) lineSpan(r, @min(a, c), @max(a, c)) else .{ @min(a, c), nextChar(r, @max(a, c)) };
        }
        v.leaveVisual();
        v.recording.clearRetainingCapacity();
        return v.apply(e, author, op, ranges, line);
    }

    /// `D`, `C`, `S`, `Y` in visual mode: the selection's whole lines.
    fn visualLinesOp(v: *Vim, e: *Editor, author: Buffer.Author, op: Op) !Effect {
        v.mode = .visual_line;
        return v.visualOp(e, author, op);
    }

    /// `op` over `ranges` (one per caret, in order), whole lines when
    /// `linewise`.
    fn apply(v: *Vim, e: *Editor, author: Buffer.Author, op: Op, ranges: [][2]usize, linewise: bool) !Effect {
        const b = &e.buffer;
        const r = &b.text;
        const merged = merge(ranges);
        const plus = v.plus;
        const yanks = op != .indent and op != .outdent and op != .comment;
        if (yanks) try v.yank(r, merged, linewise);
        const effect: Effect = if (plus and yanks) .{ .copy = v.text.items } else .none;
        switch (op) {
            .yank => {
                const to = try v.gpa.alloc(usize, merged.len);
                defer v.gpa.free(to);
                for (merged, to) |rg, *t| t.* = if (linewise) firstNonBlank(r, rg[0]) else rg[0];
                try setCarets(e, author, to);
                try v.done(false);
            },
            .delete, .change => {
                var edits = try v.gpa.alloc(Buffer.Edit, merged.len);
                defer v.gpa.free(edits);
                for (merged, edits) |rg, *ed| {
                    var from = rg[0];
                    var to = rg[1];
                    if (linewise and op == .change) {
                        // `cc`: the lines' text, the indent and one line
                        // break kept.
                        from = firstNonBlank(r, from);
                        if (to > from and to <= r.len() and to > 0 and at(r, to - 1) == '\n') to = r.lineEndAt(to - 1);
                        if (to < from) to = from;
                    } else if (linewise and to >= r.len() and from > 0 and (to == from or at(r, to - 1) != '\n')) {
                        // The last line has no break after it: the one
                        // before it goes.
                        from = r.lineEndAt(from - 1);
                    }
                    ed.* = .{ .from = from, .to = to, .text = "" };
                }
                edits = edits[0..dedupe(edits)];
                try edit(e, author, edits);
                const s = try e.selectionsOf(author);
                if (op == .change) {
                    v.mode = .insert;
                    v.reset();
                } else {
                    // Each caret on what's left: its first non-blank for
                    // lines, else kept on its line.
                    const to = try v.gpa.alloc(usize, s.list.items.len);
                    defer v.gpa.free(to);
                    for (to, 0..) |*t, i| {
                        const c = s.caret(b, i);
                        // Past the last line (its break gone too): the
                        // line before.
                        const c2 = if (linewise and c >= r.len() and c > 0) c - 1 else c;
                        t.* = if (linewise) firstNonBlank(r, r.lineStartAt(@min(c2, r.len()))) else clampNormal(r, c2);
                    }
                    try setCarets(e, author, to);
                    try v.done(true);
                }
            },
            .comment => {
                // Each range's lines, through the editor's toggle.
                const s = try e.selectionsOf(author);
                // The carets as they were: put back on a refusal, and
                // those whose motion went nowhere kept where they are
                // (#568 review), followed through the edit by anchors.
                const before = try v.gpa.alloc(usize, s.list.items.len);
                defer v.gpa.free(before);
                for (before, 0..) |*c, i| c.* = s.caret(b, i);
                var kept: usize = 0;
                var idle: std.ArrayList(Buffer.Anchor) = .empty;
                defer {
                    for (idle.items) |an| b.removeAnchor(an);
                    idle.deinit(v.gpa);
                }
                // Room first: an anchor made is always in the list to go.
                try idle.ensureTotalCapacity(v.gpa, merged.len);
                for (merged) |rg| if (rg[1] > rg[0]) {
                    merged[kept] = rg;
                    kept += 1;
                } else idle.appendAssumeCapacity(try b.addAnchor(rg[0], .right));
                if (kept == 0) {
                    try v.done(false);
                    return effect;
                }
                try s.setAll(b, merged[0..kept]);
                var scratch: std.heap.ArenaAllocator = .init(v.gpa);
                defer scratch.deinit();
                const sum = e.runSummary(scratch.allocator(), author, .{ .toggle_line_comment = .{} }) catch |err| {
                    // Refused: the carets back, nothing pending.
                    try setCarets(e, author, before);
                    try v.done(false);
                    return err;
                };
                const to = try v.gpa.alloc(usize, s.list.items.len + idle.items.len);
                defer v.gpa.free(to);
                // Each caret on its first line's text, past the marker:
                // the line marker, else the block opener (Markdown, XML).
                const m = if (e.comments.line.len > 0) e.comments.line else if (e.comments.block) |bl| bl[0] else "";
                for (to[0..s.list.items.len], 0..) |*t, i| {
                    var p = firstNonBlank(r, r.lineStartAt(s.range(b, i)[0]));
                    const marked = m.len > 0 and p + m.len <= r.len() and for (m, 0..) |ch, k| {
                        if (at(r, p + k) != ch) break false;
                    } else true;
                    if (marked) {
                        p += m.len;
                        if (p < r.len() and at(r, p) == ' ') p += 1;
                    }
                    t.* = p;
                }
                for (to[s.list.items.len..], idle.items) |*t, an| t.* = b.offset(an);
                try setCarets(e, author, to);
                // Nothing changed (blank lines only): `.` keeps the change
                // before (#568 review).
                try v.done(sum.changed > 0);
            },
            .indent, .outdent => {
                var edits: std.ArrayList(Buffer.Edit) = .empty;
                defer edits.deinit(v.gpa);
                var firsts: std.ArrayList(usize) = .empty;
                defer firsts.deinit(v.gpa);
                for (merged) |rg| {
                    try firsts.append(v.gpa, r.lineStartAt(rg[0]));
                    var start = r.lineStartAt(rg[0]);
                    while (true) {
                        const end = r.lineEndAt(start);
                        if (op == .indent) {
                            if (end > start) try edits.append(v.gpa, .{ .from = start, .to = start, .text = v.indent });
                        } else {
                            var p = start;
                            while (p < end and p - start < v.indent.len and at(r, p) == ' ') p += 1;
                            if (p == start and p < end and at(r, p) == '\t') p += 1;
                            if (p > start) try edits.append(v.gpa, .{ .from = start, .to = p, .text = "" });
                        }
                        if (end >= r.len() or afterBreak(r, end) >= rg[1]) break;
                        start = afterBreak(r, end);
                    }
                }
                // Carets on the first lines, carried through the edit.
                try setCarets(e, author, firsts.items);
                try edit(e, author, edits.items);
                const s = try e.selectionsOf(author);
                const to = try v.gpa.alloc(usize, s.list.items.len);
                defer v.gpa.free(to);
                for (to, 0..) |*t, i| t.* = firstNonBlank(r, r.lineStartAt(s.caret(b, i)));
                try setCarets(e, author, to);
                try v.done(true);
            },
        }
        return effect;
    }

    /// The register filled with `ranges`' text.
    fn yank(v: *Vim, r: *const Rope, ranges: []const [2]usize, linewise: bool) !void {
        v.text.clearRetainingCapacity();
        v.pieces.clearRetainingCapacity();
        v.linewise = linewise;
        for (ranges) |rg| {
            const start = v.text.items.len;
            const part = try r.dupe(v.gpa, rg[0], rg[1]);
            defer v.gpa.free(part);
            try v.text.appendSlice(v.gpa, part);
            if (linewise and (part.len == 0 or part[part.len - 1] != '\n')) try v.text.append(v.gpa, '\n');
            try v.pieces.append(v.gpa, @intCast(v.text.items.len - start));
        }
    }

    /// `p` (after) or `P` (before): the register at every caret.
    fn paste(v: *Vim, e: *Editor, author: Buffer.Author, before: bool) !Effect {
        if (v.plus) {
            try v.done(true);
            return .paste;
        }
        if (v.mode != .normal or v.text.items.len == 0) {
            try v.done(false);
            return .none;
        }
        const b = &e.buffer;
        const r = &b.text;
        const s = try e.selectionsOf(author);
        const carets = s.list.items.len;
        const each = v.pieces.items.len == carets and carets > 1;
        var arena_state: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const edits = try arena.alloc(Buffer.Edit, carets);
        const lands = try arena.alloc(usize, carets);
        var off: usize = 0;
        for (0..carets) |i| {
            const c = s.caret(b, i);
            var piece: []const u8 = v.text.items;
            if (each) {
                piece = v.text.items[off..][0..v.pieces.items[i]];
                off += v.pieces.items[i];
            }
            const count = @max(1, v.count);
            var text: std.ArrayList(u8) = .empty;
            for (0..count) |_| try text.appendSlice(arena, piece);
            if (v.linewise) {
                if (before) {
                    edits[i] = .{ .from = r.lineStartAt(c), .to = r.lineStartAt(c), .text = text.items };
                    lands[i] = 0;
                } else {
                    const end = r.lineEndAt(c);
                    if (end >= r.len()) {
                        // After the last line: a break first, none at the end.
                        var t: std.ArrayList(u8) = .empty;
                        try t.append(arena, '\n');
                        try t.appendSlice(arena, text.items[0 .. text.items.len - 1]);
                        edits[i] = .{ .from = r.len(), .to = r.len(), .text = t.items };
                        lands[i] = 1;
                    } else {
                        const next = afterBreak(r, end);
                        edits[i] = .{ .from = next, .to = next, .text = text.items };
                        lands[i] = 0;
                    }
                }
            } else {
                const p = if (before or r.lineEndAt(c) == r.lineStartAt(c)) c else @min(nextChar(r, c), r.lineEndAt(c));
                edits[i] = .{ .from = p, .to = p, .text = text.items };
                // On the pasted text's last character.
                lands[i] = text.items.len -| lastCharLen(text.items);
            }
        }
        // Where each lands, after the edits before it.
        const to = try arena.alloc(usize, carets);
        var shift: usize = 0;
        for (edits, lands, to) |ed, land, *t| {
            t.* = ed.from + shift + land;
            shift += ed.text.len;
        }
        try edit(e, author, edits);
        if (v.linewise) for (to) |*t| {
            t.* = firstNonBlank(r, t.*);
        };
        try setCarets(e, author, to);
        try v.done(true);
        return .none;
    }

    /// `i a I A o O`: insert mode, the carets placed (`o`, `O`: on a new
    /// line).
    fn enterInsert(v: *Vim, e: *Editor, author: Buffer.Author, c: u8) !Effect {
        const b = &e.buffer;
        const r = &b.text;
        const s = try e.selectionsOf(author);
        const carets = s.list.items.len;
        const to = try v.gpa.alloc(usize, carets);
        defer v.gpa.free(to);
        switch (c) {
            'o', 'O' => {
                const edits = try v.gpa.alloc(Buffer.Edit, carets);
                defer v.gpa.free(edits);
                for (edits, 0..) |*ed, i| {
                    const p = if (c == 'o') r.lineEndAt(s.caret(b, i)) else r.lineStartAt(s.caret(b, i));
                    ed.* = .{ .from = p, .to = p, .text = "\n" };
                }
                const kept = dedupe(edits);
                // `o`: after the break; `O`: before it. Each moved by the
                // breaks before it.
                for (edits[0..kept], to[0..kept], 0..) |ed, *t, k| t.* = ed.from + k + @intFromBool(c == 'o');
                try edit(e, author, edits[0..kept]);
                try setCarets(e, author, to[0..kept]);
            },
            else => {
                for (to, 0..) |*t, i| {
                    const p = s.caret(b, i);
                    t.* = switch (c) {
                        'a' => @min(nextChar(r, p), r.lineEndAt(p)),
                        'I' => firstNonBlank(r, p),
                        'A' => r.lineEndAt(p),
                        else => p,
                    };
                }
                try setCarets(e, author, to);
            },
        }
        v.mode = .insert;
        v.reset();
        return .none;
    }

    /// The visual selection drawn as the editor's selections: characters
    /// from anchor to cursor (both in), or whole lines.
    fn showVisual(v: *Vim, e: *Editor, author: Buffer.Author) !void {
        const r = &e.buffer.text;
        const ranges = try v.gpa.alloc([2]usize, v.cursors.items.len);
        defer v.gpa.free(ranges);
        for (ranges, v.anchors.items, v.cursors.items) |*rg, a, c| {
            if (v.mode == .visual_line) {
                const sp = lineSpan(r, @min(a, c), @max(a, c));
                rg.* = if (c >= a) sp else .{ sp[1], sp[0] };
            } else rg.* = if (c >= a) .{ a, nextChar(r, c) } else .{ nextChar(r, a), c };
        }
        const s = try e.selectionsOf(author);
        try s.setAll(&e.buffer, ranges);
        if (s.list.items.len != v.cursors.items.len) {
            // Two carets' selections met and merged: one each, as now.
            v.leaveVisual();
        }
    }

    /// Normal mode: no caret past its line's last character.
    fn clampAll(v: *Vim, e: *Editor, author: Buffer.Author) !void {
        _ = v;
        const s = try e.selectionsOf(author);
        const to = try e.gpa.alloc(usize, s.list.items.len);
        defer e.gpa.free(to);
        for (to, 0..) |*t, i| t.* = clampNormal(&e.buffer.text, s.caret(&e.buffer, i));
        try setCarets(e, author, to);
    }

    /// Each caret moved by `f`.
    fn place(v: *Vim, e: *Editor, author: Buffer.Author, f: fn (*const Rope, usize) usize) !void {
        const s = try e.selectionsOf(author);
        const to = try v.gpa.alloc(usize, s.list.items.len);
        defer v.gpa.free(to);
        for (to, 0..) |*t, i| t.* = f(&e.buffer.text, s.caret(&e.buffer, i));
        try setCarets(e, author, to);
    }

    /// A key on the ex line or a search being typed.
    fn lineKey(v: *Vim, e: *Editor, author: Buffer.Author, in: Input) !Effect {
        switch (in) {
            .char => |c| {
                var b: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &b) catch return .none;
                if (v.line.items.len + len <= 256) try v.line.appendSlice(v.gpa, b[0..len]);
                return .none;
            },
            .backspace => {
                if (v.line.items.len == 0) {
                    v.line_kind = 0;
                } else {
                    var cut = v.line.items.len - 1;
                    while (cut > 0 and v.line.items[cut] & 0xC0 == 0x80) cut -= 1;
                    v.line.shrinkRetainingCapacity(cut);
                }
                return .none;
            },
            .escape => {
                v.line_kind = 0;
                return .none;
            },
            .enter => {
                const kind = v.line_kind;
                v.line_kind = 0;
                const text = std.mem.trim(u8, v.line.items, " ");
                if (kind == '/' or kind == '?') {
                    if (text.len == 0) return .none;
                    v.search_back = kind == '?';
                    // The find selects the first match from the caret: `/`
                    // goes there, `?` one back.
                    try e.run(author, .{ .find = .{ .query = text, .case_sensitive = true } });
                    if (v.search_back) {
                        try v.searchStep(e, author, true);
                    } else {
                        const s = try e.selectionsOf(author);
                        const start, _ = s.range(&e.buffer, 0);
                        try setCarets(e, author, &.{start});
                    }
                    return .none;
                }
                return v.ex(e, author, text);
            },
            else => return .none,
        }
    }

    /// An ex command: `:w`, `:q`, `:wq`, `:x`, `:<line>`.
    fn ex(v: *Vim, e: *Editor, author: Buffer.Author, text: []const u8) !Effect {
        _ = v;
        if (text.len == 0) return .none;
        if (std.fmt.parseInt(usize, text, 10)) |line| {
            const r = &e.buffer.text;
            const lines_n = r.lineCount() orelse return .none;
            const target = @min(line -| 1, lines_n -| 1);
            const start = r.lineStart(target) orelse return .none;
            try setCarets(e, author, &.{firstNonBlank(r, start)});
            return .none;
        } else |_| {}
        const eql = std.mem.eql;
        if (eql(u8, text, "w")) return .save;
        if (eql(u8, text, "q") or eql(u8, text, "q!") or eql(u8, text, "quit")) return .quit;
        if (eql(u8, text, "wq") or eql(u8, text, "x") or eql(u8, text, "wq!")) return .save_quit;
        return .{ .message = "Not an editor command: only :w, :q, :wq, :x and :<line> are." };
    }

    /// `n`, `N`: the next (or previous) match of the last search, the
    /// caret on its start.
    fn searchStep(v: *Vim, e: *Editor, author: Buffer.Author, back: bool) !void {
        _ = v;
        // Forward from past the caret: not the match it's on.
        if (!back) {
            const s = try e.selectionsOf(author);
            try setCarets(e, author, &.{nextChar(&e.buffer.text, s.caret(&e.buffer, 0))});
        }
        try e.run(author, if (back) .{ .find_previous = .{} } else .{ .find_next = .{} });
        const s = try e.selectionsOf(author);
        const start, _ = s.range(&e.buffer, 0);
        try setCarets(e, author, &.{start});
    }
};

// Edits and carets.

/// One edit (one undo step) of `edits`, sorted, not overlapping.
fn edit(e: *Editor, author: Buffer.Author, edits: []const Buffer.Edit) !void {
    if (edits.len == 0) return;
    try e.buffer.edit(author, edits);
    (try e.selectionsOf(author)).normalize(&e.buffer);
}

/// After an undo or redo, one caret: on where the change it made starts
/// (Vim's), not after text it put back.
fn toChange(e: *Editor, author: Buffer.Author) !void {
    const b = &e.buffer;
    if ((try e.selectionsOf(author)).list.items.len != 1 or b.groups.items.len == 0) return;
    const g = b.groups.items[b.groups.items.len - 1];
    if (g.author != author or g.count == 0) return;
    var start: usize = std.math.maxInt(usize);
    for (b.log.items[g.first..][0..g.count]) |op| start = @min(start, op.at);
    try setCarets(e, author, &.{start});
}

/// A caret at each offset (sorted; ones that meet merge).
fn setCarets(e: *Editor, author: Buffer.Author, at_: []const usize) !void {
    if (at_.len == 0) return;
    const ranges = try e.gpa.alloc([2]usize, at_.len);
    defer e.gpa.free(ranges);
    for (ranges, at_) |*r, p| r.* = .{ @min(p, e.buffer.len()), @min(p, e.buffer.len()) };
    std.mem.sort([2]usize, ranges, {}, struct {
        fn lt(_: void, x: [2]usize, y: [2]usize) bool {
            return x[0] < y[0];
        }
    }.lt);
    try (try e.selectionsOf(author)).setAll(&e.buffer, ranges);
}

/// `ranges` sorted with overlapping ones joined (in place); the count.
fn merge(ranges: [][2]usize) [][2]usize {
    if (ranges.len == 0) return ranges;
    std.mem.sort([2]usize, ranges, {}, struct {
        fn lt(_: void, x: [2]usize, y: [2]usize) bool {
            return x[0] < y[0];
        }
    }.lt);
    var k: usize = 0;
    for (ranges[1..]) |rg| {
        if (rg[0] < ranges[k][1] or (rg[0] == ranges[k][0] and rg[1] == ranges[k][1])) {
            ranges[k][1] = @max(ranges[k][1], rg[1]);
        } else {
            k += 1;
            ranges[k] = rg;
        }
    }
    return ranges[0 .. k + 1];
}

/// Edits at the same place (two carets on one line) kept once; the count.
fn dedupe(edits: []Buffer.Edit) usize {
    if (edits.len == 0) return 0;
    var k: usize = 0;
    for (edits[1..]) |ed| {
        if (ed.from < edits[k].to or (ed.from == edits[k].from and ed.to == edits[k].to)) {
            edits[k].to = @max(edits[k].to, ed.to);
        } else {
            k += 1;
            edits[k] = ed;
        }
    }
    return k + 1;
}

// Text.

fn at(r: *const Rope, i: usize) u8 {
    return if (i < r.len()) r.byteAt(i) else '\n';
}

fn nextChar(r: *const Rope, i: usize) usize {
    if (i >= r.len()) return r.len();
    var p = i + 1;
    while (p < r.len() and r.byteAt(p) & 0xC0 == 0x80) p += 1;
    return p;
}

fn prevChar(r: *const Rope, i: usize) usize {
    if (i == 0) return 0;
    var p = i - 1;
    while (p > 0 and r.byteAt(p) & 0xC0 == 0x80) p -= 1;
    return p;
}

fn lastCharLen(text: []const u8) usize {
    if (text.len == 0) return 0;
    var p = text.len - 1;
    while (p > 0 and text[p] & 0xC0 == 0x80) p -= 1;
    return text.len - p;
}

/// The start of the line after the break at `end` (`\r\n` or `\n`).
fn afterBreak(r: *const Rope, end: usize) usize {
    var p = end;
    if (p < r.len() and r.byteAt(p) == '\r') p += 1;
    if (p < r.len() and r.byteAt(p) == '\n') p += 1;
    return p;
}

/// Lines from the one holding `a` to the one holding `b`, with the
/// last's break.
fn lineSpan(r: *const Rope, a: usize, b: usize) [2]usize {
    return .{ r.lineStartAt(a), afterBreak(r, r.lineEndAt(b)) };
}

/// Normal mode keeps the caret on a character: not on a line's break,
/// unless the line is empty.
fn clampNormal(r: *const Rope, p: usize) usize {
    const q = @min(p, r.len());
    const end = r.lineEndAt(q);
    if (q >= end and end > r.lineStartAt(q)) return prevChar(r, end);
    return q;
}

fn firstNonBlank(r: *const Rope, c: usize) usize {
    var p = r.lineStartAt(c);
    const end = r.lineEndAt(c);
    while (p < end and (at(r, p) == ' ' or at(r, p) == '\t')) p += 1;
    return if (p == end and end > r.lineStartAt(c)) prevChar(r, end) else p;
}

fn onlySpaceBefore(r: *const Rope, p: usize) bool {
    var q = r.lineStartAt(p);
    while (q < p) : (q += 1) if (!isSpace(at(r, q))) return false;
    return true;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// 0: space; 1: a word's (letters, digits, `_`, anything past ASCII);
/// 2: punctuation. `big`: anything but space is 1.
fn class(c: u8, big: bool) u2 {
    if (isSpace(c)) return 0;
    if (big) return 1;
    if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) return 1;
    return 2;
}

/// `w`: the start of the next word.
fn wordForward(r: *const Rope, i: usize, big: bool) usize {
    const len = r.len();
    var p = i;
    const k = class(at(r, p), big);
    if (k != 0) while (p < len and class(at(r, p), big) == k) : (p += 1) {};
    while (p < len and class(at(r, p), big) == 0) : (p += 1) {
        // An empty line is a word of its own.
        if (at(r, p) == '\n' and p + 1 < len and at(r, p + 1) == '\n') return p + 1;
    }
    return p;
}

/// `b`: the start of this word, or the one before.
fn wordBack(r: *const Rope, i: usize, big: bool) usize {
    if (i == 0) return 0;
    var p = i - 1;
    while (p > 0 and class(at(r, p), big) == 0) p -= 1;
    const k = class(at(r, p), big);
    while (p > 0 and class(at(r, p - 1), big) == k) p -= 1;
    return p;
}

/// `e`: the end of this word, or the next.
fn wordEnd(r: *const Rope, i: usize, big: bool) usize {
    const len = r.len();
    if (i + 1 >= len) return i;
    var p = i + 1;
    while (p < len and class(at(r, p), big) == 0) p += 1;
    if (p >= len) return i;
    const k = class(at(r, p), big);
    while (p + 1 < len and class(at(r, p + 1), big) == k) p += 1;
    return p;
}

fn findInLine(r: *const Rope, c: usize, key: MotionKey, ch: u21, count: u32) ?Motion {
    var want: [4]u8 = undefined;
    const wl = std.unicode.utf8Encode(ch, &want) catch return null;
    const start = r.lineStartAt(c);
    const end = r.lineEndAt(c);
    var p = c;
    var found: u32 = 0;
    const forward = key == .f or key == .t;
    while (found < count) {
        if (forward) {
            p = nextChar(r, p);
            if (p >= end) return null;
        } else {
            if (p <= start) return null;
            p = prevChar(r, p);
        }
        if (p + wl <= end and matchesAt(r, p, want[0..wl])) found += 1;
    }
    return switch (key) {
        .f => .{ .to = p, .inclusive = true },
        .t => if (p > c + 1) .{ .to = prevChar(r, p), .inclusive = true } else null,
        .F => .{ .to = p },
        else => if (nextChar(r, p) < c) .{ .to = nextChar(r, p) } else null,
    };
}

fn matchesAt(r: *const Rope, p: usize, want: []const u8) bool {
    for (want, 0..) |b, i| if (at(r, p + i) != b) return false;
    return true;
}

/// `%`: the bracket matching the first one at or after `c` on its line.
fn matchBracket(r: *const Rope, c: usize) ?Motion {
    const end = r.lineEndAt(c);
    var p = c;
    const open = "([{";
    const close = ")]}";
    while (p < end) : (p += 1) {
        const b = at(r, p);
        if (std.mem.indexOfScalar(u8, open, b)) |k| {
            var depth: usize = 0;
            var q = p;
            while (q < r.len()) : (q += 1) {
                if (at(r, q) == open[k]) depth += 1;
                if (at(r, q) == close[k]) {
                    depth -= 1;
                    if (depth == 0) return .{ .to = q, .inclusive = true };
                }
            }
            return null;
        }
        if (std.mem.indexOfScalar(u8, close, b)) |k| {
            var depth: usize = 0;
            var q = p + 1;
            while (q > 0) {
                q -= 1;
                if (at(r, q) == close[k]) depth += 1;
                if (at(r, q) == open[k]) {
                    depth -= 1;
                    if (depth == 0) return .{ .to = q, .inclusive = true };
                }
            }
            return null;
        }
    }
    return null;
}

// Tests: keys typed into an editor as the view sends them (typed text
// inserted by the editor in insert mode, as the text field does).

const testing = std.testing;

const Rig = struct {
    e: Editor,
    v: Vim,
    effects: std.ArrayList(Effect) = .empty,

    fn init(r: *Rig, text: []const u8) !void {
        r.* = .{ .e = try Editor.init(testing.allocator, text), .v = .init(testing.allocator) };
        r.e.comments = .{ .line = "//" };
    }

    fn deinit(r: *Rig) void {
        r.effects.deinit(testing.allocator);
        r.v.deinit();
        r.e.deinit();
    }

    /// Keys as written: characters, `<esc>`, `<cr>`, `<bs>`, `<c-r>`.
    fn keys(r: *Rig, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            var in: Input = undefined;
            if (text[i] == '<' and i + 1 < text.len and std.ascii.isAlphabetic(text[i + 1])) {
                const close = std.mem.indexOfScalarPos(u8, text, i, '>').?;
                const name = text[i + 1 .. close];
                in = if (std.mem.eql(u8, name, "esc")) .escape else if (std.mem.eql(u8, name, "cr")) .enter else if (std.mem.eql(u8, name, "bs")) .backspace else if (std.mem.eql(u8, name, "c-r")) .redo else unreachable;
                i = close + 1;
            } else {
                const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
                in = .{ .char = std.unicode.utf8Decode(text[i..][0..n]) catch text[i] };
                i += n;
            }
            if (r.v.mode == .insert and r.v.line_kind == 0 and in != .escape) {
                switch (in) {
                    .char => |c| {
                        var b: [4]u8 = undefined;
                        const len = try std.unicode.utf8Encode(c, &b);
                        try r.e.run(Buffer.local, .{ .insert = .{ .text = b[0..len] } });
                        try r.v.typed(b[0..len]);
                    },
                    .enter => {
                        try r.e.run(Buffer.local, .{ .insert = .{ .text = "\n" } });
                        try r.v.typedKey(.enter);
                    },
                    .backspace => {
                        try r.e.run(Buffer.local, .{ .delete = .{} });
                        try r.v.typedKey(.backspace);
                    },
                    else => {},
                }
                continue;
            }
            try r.effects.append(testing.allocator, try r.v.feed(&r.e, Buffer.local, in));
        }
    }

    fn content(r: *Rig) ![]u8 {
        return r.e.buffer.text.dupe(testing.allocator, 0, r.e.buffer.len());
    }

    fn expect(r: *Rig, want: []const u8) !void {
        const t = try r.content();
        defer testing.allocator.free(t);
        try testing.expectEqualStrings(want, t);
    }

    fn caret(r: *Rig, i: usize) !usize {
        return (try r.e.selectionsOf(Buffer.local)).caret(&r.e.buffer, i);
    }
};

fn check(start: []const u8, at_: usize, keys: []const u8, want: []const u8, want_caret: usize) !void {
    var r: Rig = undefined;
    try r.init(start);
    defer r.deinit();
    try r.e.run(Buffer.local, .{ .select = .{ .tail = at_, .head = at_ } });
    try r.keys(keys);
    const got = try r.content();
    defer testing.allocator.free(got);
    const c = try r.caret(0);
    if (!std.mem.eql(u8, got, want) or c != want_caret) {
        std.debug.print("{s} at {d} keys {s}: got {s} at {d}, want {s} at {d}\n", .{ start, at_, keys, got, c, want, want_caret });
        return error.TestUnexpectedResult;
    }
}

test "vim (#144): motions h j k l w b e 0 ^ $ gg G f t F T ; , % with counts" {
    const t = "one two-three  four\n  five six\nseven";
    try check(t, 0, "l", t, 1);
    try check(t, 0, "3l", t, 3);
    try check(t, 2, "h", t, 1);
    try check(t, 0, "$l", t, 18); // `l` stops on the last character
    try check(t, 0, "w", t, 4);
    try check(t, 0, "2w", t, 7); // `-` is a word of its own
    try check(t, 0, "W", t, 4);
    try check(t, 0, "2W", t, 15);
    try check(t, 15, "b", t, 8);
    try check(t, 15, "B", t, 4);
    try check(t, 0, "e", t, 2);
    try check(t, 4, "e", t, 6);
    try check(t, 4, "E", t, 12);
    try check(t, 6, "0", t, 0);
    try check(t, 22, "^", t, 22);
    try check(t, 20, "^", t, 22);
    try check(t, 0, "$", t, 18);
    try check(t, 0, "j", t, 20);
    try check(t, 3, "j", t, 23);
    try check(t, 23, "k", t, 3);
    try check(t, 0, "G", t, 31);
    try check(t, 31, "gg", t, 0);
    try check(t, 0, "2G", t, 22);
    try check(t, 0, "fe", t, 2);
    try check(t, 0, "2fe", t, 11);
    try check(t, 0, "3fe", t, 12);
    try check(t, 3, "te", t, 10);
    try check(t, 18, "Fo", t, 16);
    try check(t, 18, "To", t, 17);
    try check(t, 0, "fe;", t, 11);
    try check(t, 0, "fe;;,", t, 11);
    try check("f(a, (b))", 0, "%", "f(a, (b))", 8);
    try check("f(a, (b))", 8, "%", "f(a, (b))", 1);
    // Arrows and Backspace move as hjkl.
    try check(t, 0, "<cr>", t, 20);
}

test "vim (#144): operators d c y > < over motions, doubled for lines, with counts" {
    try check("one two three", 0, "dw", "two three", 0);
    try check("one two three", 0, "d2w", "three", 0);
    try check("one two three", 0, "2dw", "three", 0);
    try check("one two three", 4, "de", "one  three", 4);
    try check("one two three", 4, "d$", "one ", 3);
    try check("one two three", 4, "D", "one ", 3);
    try check("one two three", 4, "dfe", "one e", 4);
    try check("one two three", 4, "dte", "one ee", 4);
    try check("one two three", 4, "x", "one wo three", 4);
    try check("one two three", 4, "3x", "one  three", 4);
    try check("one two three", 4, "X", "onetwo three", 3);
    // `dw` on a line's last word keeps the line break.
    try check("one two\nthree", 4, "dw", "one \nthree", 3);
    try check("a\nb\nc\n", 2, "dd", "a\nc\n", 2);
    try check("a\nb\nc\n", 0, "2dd", "c\n", 0);
    try check("a\nb\nc", 4, "dd", "a\nb", 2);
    try check("a\nb\nc\n", 0, "dj", "c\n", 0);
    try check("a\nb\nc\n", 4, "dk", "a\n", 0);
    try check("  a\nb\nc\n", 4, "dgg", "c\n", 0);
    try check("a\nb\nc\n", 2, "dG", "a\n", 0);
    try check("one two", 0, "cwxyz<esc>", "xyz two", 2);
    try check("one two", 0, "cexyz<esc>", "xyz two", 2);
    try check("one two", 4, "C!<esc>", "one !", 4);
    try check("  one\ntwo", 3, "ccx<esc>", "  x\ntwo", 2);
    try check("one", 1, "sX<esc>", "oXe", 1);
    try check("a\nb", 0, ">>", "    a\nb", 4);
    try check("    a\nb", 4, "<<", "a\nb", 0);
    try check("a\nb\nc", 0, ">j", "    a\n    b\nc", 4);
}

test "vim (#144): yank and paste, characters and lines, before and after, with a count" {
    try check("one two", 0, "ywP", "one one two", 3);
    try check("one two", 0, "ywwP", "one one two", 7);
    try check("ab", 0, "ylp", "aab", 1);
    try check("ab", 0, "yl2p", "aaab", 2);
    try check("a\nb\n", 0, "yyp", "a\na\nb\n", 2);
    try check("a\nb\n", 2, "yyP", "a\nb\nb\n", 2);
    try check("a\nb", 2, "yyp", "a\nb\nb", 4);
    try check("a\nb\n", 0, "Yjp", "a\nb\na\n", 4);
    try check("a\nb\n", 0, "ddp", "b\na\n", 2);
    try check("ab", 0, "xp", "ba", 1);
}

test "vim (#144): insert mode by i a I A o O, Escape back a character; undo and redo" {
    try check("abc", 1, "iX<esc>", "aXbc", 1);
    try check("abc", 1, "aX<esc>", "abXc", 2);
    try check("  abc", 4, "IX<esc>", "  Xabc", 2);
    try check("abc", 0, "AX<esc>", "abcX", 3);
    try check("a\nb", 0, "oX<esc>", "a\nX\nb", 2);
    try check("a\nb", 2, "OX<esc>", "a\nX\nb", 2);
    try check("abc", 0, "x", "bc", 0);
    try check("abc", 0, "xu", "abc", 0);
    try check("abc", 0, "xu<c-r>", "bc", 0);
    try check("abc", 0, "xx2u", "abc", 0);
}

test "vim (#144): . repeats the last change, typed text and all; motions in between aren't changes" {
    try check("a b c d", 0, "dw.", "c d", 0);
    try check("a b c d", 0, "dww.", "b d", 2);
    try check("x\ny\n", 0, "AZ<esc>j.", "xZ\nyZ\n", 4);
    try check("one two three", 0, "cwX<esc>w.", "X X three", 2);
    try check("a\nb\nc\n", 0, "dd.", "c\n", 0);
    try check("ab", 0, "iq<bs>Z<esc>l.", "ZZab", 1);
}

test "vim (#557): gc comments over a motion, gcc lines, with counts, in visual mode; again uncomments; one undo step" {
    try check("a\nb\nc\n", 0, "gcc", "// a\nb\nc\n", 3);
    try check("a\nb\nc\n", 0, "gcj", "// a\n// b\nc\n", 3);
    try check("a\nb\nc\n", 0, "2gcc", "// a\n// b\nc\n", 3);
    try check("a\nb\nc\n", 0, "Vjgc", "// a\n// b\nc\n", 3);
    try check("  // a\nb\n", 0, "gcc", "  a\nb\n", 2);
    try check("a\nb\n", 0, "gccu", "a\nb\n", 0);
    // #557 review: a motion that goes nowhere comments nothing; gcgc is gcc.
    try check("a\nb\n", 0, "gch", "a\nb\n", 0);
    try check("a\nb\n", 0, "gcgc", "// a\nb\n", 3);
    // #568 review: a gcc that changed nothing leaves `.` the change before.
    try check("ab\n\nc\n", 0, "xjgccj.", "b\n\n\n", 3);
}

test "vim (#144): visual and visual line: motions extend, operators act on the selection; Escape leaves" {
    var r: Rig = undefined;
    try r.init("one two three\nfour\n");
    defer r.deinit();
    try r.keys("vl");
    try testing.expectEqual(Mode.visual, r.v.mode);
    const s = try r.e.selectionsOf(Buffer.local);
    try testing.expectEqual(.{ 0, 2 }, s.range(&r.e.buffer, 0));
    try r.keys("e");
    try testing.expectEqual(.{ 0, 3 }, s.range(&r.e.buffer, 0));
    try r.keys("d");
    try testing.expectEqual(Mode.normal, r.v.mode);
    try r.expect(" two three\nfour\n");
    try r.keys("Vjy");
    try testing.expectEqual(Mode.normal, r.v.mode);
    try testing.expect(r.v.linewise);
    try testing.expectEqualStrings(" two three\nfour\n", r.v.text.items);
    // A line yank leaves the caret on the first line's first non-blank.
    try r.keys("wvlc!<esc>");
    try r.expect(" two !ree\nfour\n");
    try r.keys("Vj>");
    try r.expect("     two !ree\n    four\n");
    try r.keys("vlll<esc>");
    try testing.expectEqual(Mode.normal, r.v.mode);
    try testing.expectEqual(.{ 8, 8 }, s.range(&r.e.buffer, 0));
}

test "vim (#144): every caret moves and changes alike; a change at all of them is one undo step" {
    var r: Rig = undefined;
    try r.init("one two\nthree four\n");
    defer r.deinit();
    try r.e.run(Buffer.local, .{ .add_cursor_at = .{ .at = 8 } });
    try r.keys("w");
    try testing.expectEqual(4, try r.caret(0));
    try testing.expectEqual(14, try r.caret(1));
    try r.keys("dw");
    try r.expect("one \nthree \n");
    try r.keys("u");
    try r.expect("one two\nthree four\n");
    // Yanked at each, pasted back one each.
    try r.keys("0yw$p");
    try r.expect("one twoone \nthree fourthree \n");
}

test "vim (#144): / and ? search, n and N go on; the ex line: :w, :q, :wq, :x, :<line>, else a message" {
    var r: Rig = undefined;
    try r.init("cat dog cat\ndog cat\n");
    defer r.deinit();
    try r.keys("/dog<cr>");
    try testing.expectEqual(4, try r.caret(0));
    try r.keys("n");
    try testing.expectEqual(12, try r.caret(0));
    try r.keys("N");
    try testing.expectEqual(4, try r.caret(0));
    try r.keys("?cat<cr>");
    try testing.expectEqual(0, try r.caret(0));
    try r.keys(":2<cr>");
    try testing.expectEqual(12, try r.caret(0));
    r.effects.clearRetainingCapacity();
    try r.keys(":w<cr>:q<cr>:wq<cr>:x<cr>:nope<cr>");
    var got: [5]std.meta.Tag(Effect) = undefined;
    var k: usize = 0;
    for (r.effects.items) |e| if (e != .none) {
        got[k] = e;
        k += 1;
    };
    try testing.expectEqualSlices(std.meta.Tag(Effect), &.{ .save, .quit, .save_quit, .save_quit, .message }, got[0..k]);
    // Backspace past the start leaves the line; Escape too.
    try r.keys(":<bs>");
    try testing.expectEqual(0, r.v.line_kind);
    try r.keys(":ab<esc>");
    try testing.expectEqual(0, r.v.line_kind);
}

test "vim (#144): \"+ yanks to and pastes from the system clipboard; Escape in normal mode is the keymap's" {
    var r: Rig = undefined;
    try r.init("one two");
    defer r.deinit();
    try r.keys("\"+yw");
    try testing.expectEqualStrings("one ", r.effects.items[r.effects.items.len - 1].copy);
    try r.keys("\"+p");
    try testing.expectEqual(Effect.paste, r.effects.items[r.effects.items.len - 1]);
    try r.keys("<esc>");
    try testing.expectEqual(Effect.pass, r.effects.items[r.effects.items.len - 1]);
    // With something pending, Escape cancels it.
    try r.keys("d<esc>");
    try testing.expectEqual(Effect.none, r.effects.items[r.effects.items.len - 1]);
    try r.expect("one two");
}

test "vim (#568 review): gc with block markers only puts the caret past the opener; a refusal puts the carets back where they were" {
    var r: Rig = undefined;
    try r.init("ab\na--b\n");
    defer r.deinit();
    r.e.comments = .{ .line = "", .block = .{ "<!--", "-->" } };
    try r.e.run(Buffer.local, .{ .select = .{ .tail = 1, .head = 1 } });
    try r.keys("gcc");
    try r.expect("<!-- ab -->\na--b\n");
    try testing.expectEqual(5, try r.caret(0));
    try r.e.run(Buffer.local, .{ .select = .{ .tail = 14, .head = 14 } });
    try testing.expectError(error.CommentWouldBreak, r.keys("gcc"));
    try r.expect("<!-- ab -->\na--b\n");
    try testing.expectEqual(14, try r.caret(0));
}
