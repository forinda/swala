// SPDX-License-Identifier: MIT

//! A Jupyter notebook (#319, E46): an `.ipynb` file read into cells and
//! written back. nbformat 4: https://nbformat.readthedocs.io/en/latest/format_description.html
//! (the JSON schema: https://github.com/jupyter/nbformat/tree/main/nbformat/v4).
//!
//! The file is untrusted. It is read once, bounded (`max_bytes`,
//! `max_cells`, `max_outputs`), by std.json's scanner over the bytes as
//! they are; what doesn't fit nbformat 4 is a `Damage` said in words,
//! never a crash. nbformat writes strict JSON, so the lenient JSONC pass
//! (`jsonc.zig`) isn't run; its `Place` says where a syntax error is.
//!
//! Writing keeps the file's bytes. The file read is kept (`base`), and
//! each cell remembers where its own object, its `source`, `outputs` and
//! `execution_count` values are in it. `write` copies `base` as it was,
//! putting in only what changed: a cell's source in the style it had (one
//! string, or nbformat's list of lines in its indent), new outputs, a
//! count. Metadata, attachments, outputs nobody touched, keys swala
//! doesn't know, the order and spacing of keys: all kept byte for byte. A
//! cell added, or whose type changed, is written whole in nbformat's own
//! layout (keys sorted, one space of indent per level); cells moved or
//! deleted rebuild the list only, each cell's own bytes kept, and the
//! bytes between two cells kept where they stay neighbours.
//!
//! Each cell's source is a `Buffer`: every edit an op with an author,
//! undo per author, as any text in swala. Running (#321) plugs in through
//! `Cell.run`, `clearOutputs`, `appendOutput`, `appendStream` and
//! `setExecutionCount`: nothing here runs code.
// ponytail: decoded outputs and outputs added live in one arena, freed
// when the notebook is read again or closed; a long-running kernel that
// streams megabytes into a cell grows it until then.
// ponytail: a source written as lines splits at "\n" only (nbformat's
// `splitlines` also splits at "\r", form feeds and U+2028); both read
// back the same.

const std = @import("std");
const Buffer = @import("Buffer.zig");
const jsonc = @import("jsonc.zig");

/// A file larger than this isn't read as a notebook.
pub const max_bytes: usize = 512 << 20;
/// Cells in a notebook, at most.
pub const max_cells = 100_000;
/// Outputs in a cell, at most.
pub const max_outputs = 10_000;
/// Mime types of one output kept by name, at most.
pub const max_mimes = 32;

/// A byte range `start..end` of `Notebook.base`.
pub const Span = struct {
    start: usize,
    end: usize,

    fn len(s: Span) usize {
        return s.end - s.start;
    }
};

/// What a cell holds.
pub const Kind = enum { code, markdown, raw };

/// Where a cell is in running (#321): asked to run, running, or neither.
pub const RunState = enum { idle, queued, running };

/// Why a file isn't read as a notebook, in words; `place` for a JSON
/// syntax error.
pub const Damage = struct {
    why: []const u8 = "",
    place: ?jsonc.Place = null,
    /// `why` is in a buffer of its own: a cell's number said.
    buf: [96]u8 = undefined,

    fn say(d: *Damage, comptime fmt: []const u8, args: anytype) error{Damaged} {
        d.why = std.fmt.bufPrint(&d.buf, fmt, args) catch fmt;
        return error.Damaged;
    }
};

pub const Error = error{ OutOfMemory, Damaged };

/// One of a code cell's outputs, as shown: its text, an image, an error.
pub const Output = struct {
    kind: OutputKind,
    /// A stream's name: `stdout`, `stderr`.
    name: []const u8 = "",
    /// What's shown as text: a stream's text, a result's `text/plain`
    /// (else Markdown or LaTeX source), an error's traceback lines. May
    /// hold ANSI escapes.
    text: []const u8 = "",
    /// An error's name and value.
    ename: []const u8 = "",
    evalue: []const u8 = "",
    /// An image, still base64 (SVG as its text); decoded when shown.
    image: ?Image = null,
    /// It had HTML, shown as its text/plain fallback.
    html: bool = false,
    /// Every mime type it had (results and displays), at most `max_mimes`.
    mimes: []const []const u8 = &.{},
    /// Its JSON as it is in the file (or as written for one added).
    raw: []const u8,

    pub const Image = struct { mime: Mime, data: []const u8 };
    pub const Mime = enum { png, jpeg, svg };
};

/// The next `Cell.serial`.
var next_serial: std.atomic.Value(u64) = .init(1);

fn newSerial() u64 {
    return next_serial.fetchAdd(1, .monotonic);
}

pub const OutputKind = enum { stream, display_data, execute_result, @"error", unknown };

pub const Cell = struct {
    kind: Kind,
    /// Its `cell_type` as written (a type swala doesn't know is shown as
    /// raw and kept).
    type_name: []const u8,
    /// Its id (nbformat 4.5); empty when it has none.
    id: []const u8,
    /// The source, an op log with authors (undo per author).
    buffer: Buffer,
    outputs: std.ArrayList(Output) = .empty,
    execution_count: ?i64 = null,
    /// Running (#321): what the kernel lane sets.
    run: RunState = .idle,
    /// Where it is in `base`, for a cell read from the file.
    span: ?Span = null,
    source: ?Span = null,
    outputs_span: ?Span = null,
    count_span: ?Span = null,
    metadata: ?Span = null,
    attachments: ?Span = null,
    /// Its place among the file's cells, for one read from it.
    origin: ?usize = null,
    /// The source's JSON as `write` puts it now; `source_changed` until
    /// `encode` brings it up to date with `buffer`.
    encoded: []u8 = &.{},
    /// Its source written as a list of lines (nbformat's own), else one
    /// string; the indent of its lines and of the closing bracket.
    lines: bool = true,
    line_indent: []const u8 = "    ",
    key_indent: []const u8 = "   ",
    /// What changed since it was read.
    outputs_changed: bool = false,
    count_changed: bool = false,
    /// Written whole: added, or its type changed.
    whole: bool = false,
    /// Tells this cell apart from every other one made in this process,
    /// in any notebook, gone or not: what a view keys a cell's state by
    /// (a freed cell's address can be a new one's).
    serial: u64 = 0,
    /// `buffer.changes` when `encoded` was made.
    encoded_at: usize = 0,

    /// Its source text, in `gpa`.
    pub fn text(c: *const Cell, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return c.buffer.text.dupe(gpa, 0, c.buffer.len());
    }

    /// Whether its source changed since `encoded` was made.
    pub fn sourceChanged(c: *const Cell) bool {
        return c.buffer.changes != c.encoded_at;
    }

    fn deinit(c: *Cell, gpa: std.mem.Allocator) void {
        c.buffer.deinit();
        c.outputs.deinit(gpa);
        gpa.free(c.encoded);
    }
};

pub const Notebook = struct {
    gpa: std.mem.Allocator,
    /// Decoded strings, outputs, ids made: freed with the notebook.
    arena: std.heap.ArenaAllocator,
    /// The file as read.
    base: []u8,
    nbformat: i64 = 4,
    nbformat_minor: i64 = 0,
    /// Its kernel's language (`metadata.kernelspec.language`, else
    /// `metadata.language_info.name`), "python" when it says none.
    language: []const u8 = "python",
    cells: std.ArrayList(*Cell) = .empty,
    /// The cells list's brackets in `base`: `[` at `list.start`, `]` at
    /// `list.end - 1`.
    list: Span,
    /// Before each cell's `{` on its line, and between two cells, as the
    /// file has them (nbformat's when it has no cells).
    cell_indent: []const u8 = "  ",
    sep: []const u8 = ",\n  ",
    /// Cells added, deleted, moved, or written whole since reading.
    structure_changed: bool = false,
    /// Makes ids for new cells.
    prng: std.Random.DefaultPrng,
    /// Counts the changes made through the notebook (cells added,
    /// moved, retyped; outputs and counts): a view writes it back when
    /// this moves. A source typed in moves its cell's `Buffer.changes`.
    generation: usize = 0,

    /// `text` read as a notebook (copied); `damage` says why not.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8, damage: *Damage) Error!Notebook {
        damage.* = .{};
        if (text.len > max_bytes) return damage.say("It's too large to open as a notebook (over {d} MiB).", .{max_bytes >> 20});
        return fromOwned(gpa, try gpa.dupe(u8, text), damage);
    }

    /// `parse`, taking `base` (in `gpa`): freed with the notebook, or
    /// here when it isn't one.
    pub fn fromOwned(gpa: std.mem.Allocator, base: []u8, damage: *Damage) Error!Notebook {
        damage.* = .{};
        const text = base;
        if (text.len > max_bytes) {
            gpa.free(base);
            return damage.say("It's too large to open as a notebook (over {d} MiB).", .{max_bytes >> 20});
        }
        var nb: Notebook = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .base = base,
            .list = .{ .start = 0, .end = 0 },
            .prng = .init(std.hash.Wyhash.hash(0, text[0..@min(text.len, 4096)])),
        };
        errdefer nb.deinit();
        var r: Reader = .{ .s = .initCompleteInput(gpa, base), .bytes = base, .arena = nb.arena.allocator() };
        defer r.s.deinit();
        r.s.enableDiagnostics(&r.diag);
        nb.read(&r, damage) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return error.Damaged,
            error.Syntax => {
                damage.place = .{ .line = r.diag.getLine(), .column = r.diag.getColumn() };
                return damage.say("It isn't valid JSON (line {d}, column {d}).", .{ damage.place.?.line, damage.place.?.column });
            },
        };
        return nb;
    }

    pub fn deinit(nb: *Notebook) void {
        for (nb.cells.items) |c| {
            c.deinit(nb.gpa);
            nb.gpa.destroy(c);
        }
        nb.cells.deinit(nb.gpa);
        nb.gpa.free(nb.base);
        nb.arena.deinit();
        nb.* = undefined;
    }

    fn read(nb: *Notebook, r: *Reader, damage: *Damage) ReadError!void {
        if (try r.peek() != .object_begin) return damage.say("It isn't a notebook: its JSON isn't an object.", .{});
        _ = try r.next();
        var have_list = false;
        var have_format = false;
        while (try r.peek() != .object_end) {
            const key = try r.string();
            if (std.mem.eql(u8, key, "nbformat")) {
                nb.nbformat = try r.int() orelse return damage.say("Its nbformat version isn't a number.", .{});
                have_format = true;
            } else if (std.mem.eql(u8, key, "nbformat_minor")) {
                nb.nbformat_minor = try r.int() orelse return damage.say("Its nbformat_minor version isn't a number.", .{});
            } else if (std.mem.eql(u8, key, "metadata")) {
                try nb.readMetadata(r);
            } else if (std.mem.eql(u8, key, "cells")) {
                if (have_list) for (nb.cells.items) |c| {
                    c.deinit(nb.gpa);
                    nb.gpa.destroy(c);
                };
                nb.cells.clearRetainingCapacity();
                try nb.readCells(r, damage);
                have_list = true;
            } else try r.skip();
        }
        _ = try r.next();
        if (try r.peek() != .end_of_document) return error.Syntax;
        if (!have_format) return damage.say("It isn't a notebook: it has no nbformat version.", .{});
        if (nb.nbformat != 4) return damage.say("It's nbformat {d}; swala reads nbformat 4 notebooks.", .{nb.nbformat});
        if (!have_list) return damage.say("It isn't a notebook: it has no cells list.", .{});
    }

    fn readMetadata(nb: *Notebook, r: *Reader) ReadError!void {
        if (try r.peek() != .object_begin) return r.skip();
        _ = try r.next();
        var spec: ?[]const u8 = null;
        var info: ?[]const u8 = null;
        while (try r.peek() != .object_end) {
            const key = try r.string();
            const which: ?*?[]const u8 = if (std.mem.eql(u8, key, "kernelspec")) &spec else if (std.mem.eql(u8, key, "language_info")) &info else null;
            const out = which orelse {
                try r.skip();
                continue;
            };
            if (try r.peek() != .object_begin) {
                try r.skip();
                continue;
            }
            _ = try r.next();
            const want = if (which == &spec) "language" else "name";
            while (try r.peek() != .object_end) {
                const k = try r.string();
                if (std.mem.eql(u8, k, want) and try r.peek() == .string) out.* = try r.string() else try r.skip();
            }
            _ = try r.next();
        }
        _ = try r.next();
        if (spec orelse info) |l| if (l.len > 0 and l.len <= 64) {
            nb.language = l;
        };
    }

    fn readCells(nb: *Notebook, r: *Reader, damage: *Damage) ReadError!void {
        if (try r.peek() != .array_begin) return damage.say("It isn't a notebook: its cells aren't a list.", .{});
        nb.list.start = r.at();
        _ = try r.next();
        var first_sep: ?[]const u8 = null;
        var prev_end: ?usize = null;
        while (try r.peek() != .array_end) {
            const n = nb.cells.items.len;
            if (n >= max_cells) return damage.say("It has more than {d} cells.", .{max_cells});
            if (try r.peek() != .object_begin) return damage.say("Cell {d} isn't an object.", .{n + 1});
            const start = r.at();
            if (n == 0) nb.cell_indent = lineIndent(nb.base, start);
            if (prev_end) |p| {
                if (first_sep == null) first_sep = nb.base[p..start];
            }
            try nb.cells.ensureUnusedCapacity(nb.gpa, 1);
            const c = try nb.gpa.create(Cell);
            errdefer nb.gpa.destroy(c);
            c.* = .{ .kind = .raw, .type_name = "", .id = "", .buffer = undefined, .origin = n, .serial = newSerial() };
            try nb.readCell(r, c, damage, n + 1);
            c.span = .{ .start = start, .end = r.at() };
            prev_end = r.at();
            nb.cells.appendAssumeCapacity(c);
        }
        _ = try r.next();
        nb.list.end = r.at();
        nb.sep = first_sep orelse try std.fmt.allocPrint(nb.arena.allocator(), ",\n{s}", .{nb.cell_indent});
        if (nb.cells.items.len == 0) nb.cell_indent = try std.fmt.allocPrint(nb.arena.allocator(), "{s} ", .{lineIndent(nb.base, nb.list.start)});
    }

    /// One cell's members into `c` (its buffer made last: nothing to
    /// free on the way).
    fn readCell(nb: *Notebook, r: *Reader, c: *Cell, damage: *Damage, number: usize) ReadError!void {
        errdefer c.outputs.deinit(nb.gpa);
        _ = try r.next();
        var source: ?[]const u8 = null;
        var have_type = false;
        var first_key = true;
        while (try r.peek() != .object_end) {
            const key_at = r.at();
            const key = try r.string();
            if (first_key) c.key_indent = lineIndent(nb.base, key_at);
            first_key = false;
            const at = try r.valueAt();
            if (std.mem.eql(u8, key, "cell_type")) {
                if (try r.peek() != .string) return damage.say("Cell {d}'s type isn't text.", .{number});
                c.type_name = try r.string();
                c.kind = std.meta.stringToEnum(Kind, c.type_name) orelse .raw;
                have_type = true;
            } else if (std.mem.eql(u8, key, "id")) {
                if (try r.peek() != .string) return damage.say("Cell {d}'s id isn't text.", .{number});
                c.id = try r.string();
            } else if (std.mem.eql(u8, key, "source")) {
                c.key_indent = lineIndent(nb.base, key_at);
                c.lines = try r.peek() == .array_begin;
                // Its lines' indent: the first's, else one more space.
                if (c.lines) c.line_indent = try std.fmt.allocPrint(nb.arena.allocator(), "{s} ", .{c.key_indent});
                source = try r.text(&c.line_indent) orelse return damage.say("Cell {d}'s source isn't text.", .{number});
                c.source = .{ .start = at, .end = r.at() };
            } else if (std.mem.eql(u8, key, "outputs")) {
                if (try r.peek() != .array_begin) return damage.say("Cell {d}'s outputs aren't a list.", .{number});
                _ = try r.next();
                while (try r.peek() != .array_end) {
                    if (c.outputs.items.len >= max_outputs) return damage.say("Cell {d} has more than {d} outputs.", .{ number, max_outputs });
                    const o = try readOutput(r, nb.arena.allocator()) orelse return damage.say("An output of cell {d} isn't an object.", .{number});
                    try c.outputs.append(nb.gpa, o);
                }
                _ = try r.next();
                c.outputs_span = .{ .start = at, .end = r.at() };
            } else if (std.mem.eql(u8, key, "execution_count")) {
                c.execution_count = switch (try r.peek()) {
                    .null => blk: {
                        _ = try r.next();
                        break :blk null;
                    },
                    .number => try r.int() orelse return damage.say("Cell {d}'s execution count isn't a whole number.", .{number}),
                    else => return damage.say("Cell {d}'s execution count isn't a number.", .{number}),
                };
                c.count_span = .{ .start = at, .end = r.at() };
            } else if (std.mem.eql(u8, key, "metadata")) {
                try r.skip();
                c.metadata = .{ .start = at, .end = r.at() };
            } else if (std.mem.eql(u8, key, "attachments")) {
                try r.skip();
                c.attachments = .{ .start = at, .end = r.at() };
            } else try r.skip();
        }
        _ = try r.next();
        if (!have_type) return damage.say("Cell {d} has no type.", .{number});
        const src = source orelse return damage.say("Cell {d} has no source.", .{number});
        c.buffer = try Buffer.init(nb.gpa, 0, src);
        errdefer c.buffer.deinit();
        c.encoded = try nb.gpa.dupe(u8, nb.base[c.source.?.start..c.source.?.end]);
        c.encoded_at = c.buffer.changes;
    }

    // ---- Changes ----

    /// A new empty cell of `kind` at `at` (clamped), written whole;
    /// `error.Damaged` past `max_cells`.
    pub fn insertCell(nb: *Notebook, at: usize, kind: Kind) Error!*Cell {
        if (nb.cells.items.len >= max_cells) return error.Damaged;
        try nb.cells.ensureUnusedCapacity(nb.gpa, 1);
        const c = try nb.gpa.create(Cell);
        errdefer nb.gpa.destroy(c);
        const near = if (nb.cells.items.len > 0) nb.cells.items[@min(at, nb.cells.items.len - 1)] else null;
        const key_indent = if (near) |n| n.key_indent else try std.fmt.allocPrint(nb.arena.allocator(), "{s} ", .{nb.cell_indent});
        c.* = .{
            .serial = newSerial(),
            .kind = kind,
            .type_name = @tagName(kind),
            .id = if (nb.nbformat_minor >= 5) try nb.newId() else "",
            .buffer = try Buffer.init(nb.gpa, 0, ""),
            .whole = true,
            .key_indent = key_indent,
            .line_indent = try std.fmt.allocPrint(nb.arena.allocator(), "{s} ", .{key_indent}),
        };
        errdefer c.buffer.deinit();
        try nb.encode(c);
        nb.cells.insertAssumeCapacity(@min(at, nb.cells.items.len), c);
        nb.structure_changed = true;
        nb.generation += 1;
        return c;
    }

    /// Cell `i` taken out and freed.
    pub fn removeCell(nb: *Notebook, i: usize) void {
        const c = nb.cells.orderedRemove(i);
        c.deinit(nb.gpa);
        nb.gpa.destroy(c);
        nb.structure_changed = true;
        nb.generation += 1;
    }

    /// Cell `from` moved to place `to` (both clamped).
    pub fn moveCell(nb: *Notebook, from: usize, to: usize) void {
        const n = nb.cells.items.len;
        if (n == 0 or from >= n) return;
        const dest = @min(to, n - 1);
        if (dest == from) return;
        const c = nb.cells.orderedRemove(from);
        nb.cells.insertAssumeCapacity(dest, c);
        nb.structure_changed = true;
        nb.generation += 1;
    }

    /// Cell `i` made a `kind` cell: written whole; a code cell's outputs
    /// and count go when it becomes Markdown or raw.
    pub fn setKind(nb: *Notebook, i: usize, kind: Kind) void {
        const c = nb.cells.items[i];
        if (c.kind == kind and std.mem.eql(u8, c.type_name, @tagName(kind))) return;
        c.kind = kind;
        c.type_name = @tagName(kind);
        if (kind != .code) {
            c.outputs.clearRetainingCapacity();
            c.execution_count = null;
        }
        c.whole = true;
        nb.structure_changed = true;
        nb.generation += 1;
    }

    /// `encoded` brought up to date with the cell's buffer.
    pub fn encode(nb: *Notebook, c: *Cell) error{OutOfMemory}!void {
        const src = try c.text(nb.gpa);
        defer nb.gpa.free(src);
        var out: std.Io.Writer.Allocating = .init(nb.gpa);
        defer out.deinit();
        writeSource(&out.writer, src, c.lines, c.line_indent, c.key_indent) catch return error.OutOfMemory;
        const fresh = try out.toOwnedSlice();
        nb.gpa.free(c.encoded);
        c.encoded = fresh;
        c.encoded_at = c.buffer.changes;
    }

    // ---- Running (#321): the kernel lane's ----

    /// Cell `i`'s outputs dropped (a run starting).
    pub fn clearOutputs(nb: *Notebook, i: usize) void {
        const c = nb.cells.items[i];
        c.outputs.clearRetainingCapacity();
        c.outputs_changed = true;
        nb.generation += 1;
    }

    /// `json` (one nbformat output object: a kernel's display_data,
    /// execute_result or error, as nbformat writes them) added to cell
    /// `i`'s outputs. Untrusted: `error.Damaged` when it isn't one.
    pub fn appendOutput(nb: *Notebook, i: usize, json: []const u8) Error!void {
        const c = nb.cells.items[i];
        if (c.outputs.items.len >= max_outputs) return error.Damaged;
        const a = nb.arena.allocator();
        const copy = try a.dupe(u8, json);
        var r: Reader = .{ .s = .initCompleteInput(nb.gpa, copy), .bytes = copy, .arena = a };
        defer r.s.deinit();
        const o = (readOutput(&r, a) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Damaged,
        }) orelse return error.Damaged;
        if ((r.peek() catch return error.Damaged) != .end_of_document) return error.Damaged;
        try c.outputs.append(nb.gpa, o);
        c.outputs_changed = true;
        nb.generation += 1;
    }

    /// `text` on stream `name` (stdout, stderr) added to cell `i`: onto
    /// its last output when that is the same stream, as Jupyter does.
    pub fn appendStream(nb: *Notebook, i: usize, name: []const u8, text: []const u8) Error!void {
        const c = nb.cells.items[i];
        const a = nb.arena.allocator();
        const last: ?*Output = if (c.outputs.items.len > 0) &c.outputs.items[c.outputs.items.len - 1] else null;
        const joined = if (last != null and last.?.kind == .stream and std.mem.eql(u8, last.?.name, name))
            try std.mem.concat(a, u8, &.{ last.?.text, text })
        else
            try a.dupe(u8, text);
        var raw: std.Io.Writer.Allocating = .init(a);
        const w = &raw.writer;
        (blk: {
            w.writeAll("{\"name\": ") catch |e| break :blk e;
            writeString(w, name) catch |e| break :blk e;
            w.writeAll(", \"output_type\": \"stream\", \"text\": ") catch |e| break :blk e;
            writeString(w, joined) catch |e| break :blk e;
            w.writeAll("}") catch |e| break :blk e;
        }) catch return error.OutOfMemory;
        const o: Output = .{ .kind = .stream, .name = try a.dupe(u8, name), .text = joined, .raw = raw.written() };
        if (last != null and last.?.kind == .stream and std.mem.eql(u8, last.?.name, name)) {
            last.?.* = o;
        } else {
            if (c.outputs.items.len >= max_outputs) return error.Damaged;
            try c.outputs.append(nb.gpa, o);
        }
        c.outputs_changed = true;
        nb.generation += 1;
    }

    /// Cell `i`'s execution count (null: not run).
    pub fn setExecutionCount(nb: *Notebook, i: usize, count: ?i64) void {
        const c = nb.cells.items[i];
        c.execution_count = count;
        c.count_changed = true;
        nb.generation += 1;
    }

    // ---- Writing ----

    /// The notebook as JSON: `base` with what changed put in. Cells'
    /// sources are encoded first.
    pub fn write(nb: *Notebook, w: *std.Io.Writer) (std.Io.Writer.Error || error{OutOfMemory})!void {
        for (nb.cells.items) |c| if (c.sourceChanged()) try nb.encode(c);
        try w.writeAll(nb.base[0 .. nb.list.start + 1]);
        try nb.writeCells(w);
        try w.writeAll(nb.base[nb.list.end - 1 ..]);
    }

    /// The notebook as JSON, in `gpa`.
    pub fn toOwned(nb: *Notebook, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        nb.write(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// Where cell `i`'s encoded source is in what `write` gives (as
    /// `encoded` stands): a change to that source alone is a change to
    /// those bytes alone. Null when the cell is written whole (its
    /// source's place moves with its other keys).
    pub fn sourceAt(nb: *Notebook, i: usize) error{OutOfMemory}!?usize {
        const c = nb.cells.items[i];
        if (c.whole) return null;
        var count: std.Io.Writer.Discarding = .init(&.{});
        const w = &count.writer;
        w.writeAll(nb.base[0 .. nb.list.start + 1]) catch unreachable;
        for (nb.cells.items[0..i], 0..) |p, k| {
            nb.writeSep(w, k) catch unreachable;
            nb.writeCell(w, p) catch return error.OutOfMemory;
        }
        nb.writeSep(w, i) catch unreachable;
        var pos = count.fullCount();
        // Inside the cell: its bytes up to the source, with what changed
        // before it.
        const s = c.span.?;
        pos += c.source.?.start - s.start;
        for ([_]?Span{ c.outputs_span, c.count_span }, [_]bool{ c.outputs_changed, c.count_changed }, 0..) |span, changed, which| {
            const sp = span orelse continue;
            if (!changed or sp.start > c.source.?.start) continue;
            var d: std.Io.Writer.Discarding = .init(&.{});
            if (which == 0) nb.writeOutputs(&d.writer, c) catch return error.OutOfMemory else writeCount(&d.writer, c.execution_count) catch unreachable;
            pos = pos + d.fullCount() - sp.len();
        }
        return pos;
    }

    fn writeSep(nb: *const Notebook, w: *std.Io.Writer, k: usize) std.Io.Writer.Error!void {
        const cells = nb.cells.items;
        if (k == 0) {
            const first = cells[0];
            // The file's bytes before its first cell, while it's first.
            if (first.origin == 0 and first.span != null) return w.writeAll(nb.base[nb.list.start + 1 .. first.span.?.start]);
            return w.print("\n{s}", .{nb.cell_indent});
        }
        const a = cells[k - 1];
        const b = cells[k];
        if (a.origin != null and b.origin != null and b.origin.? == a.origin.? + 1) return w.writeAll(nb.base[a.span.?.end..b.span.?.start]);
        return w.writeAll(nb.sep);
    }

    fn writeCells(nb: *Notebook, w: *std.Io.Writer) (std.Io.Writer.Error || error{OutOfMemory})!void {
        const cells = nb.cells.items;
        for (cells, 0..) |c, k| {
            try nb.writeSep(w, k);
            try nb.writeCell(w, c);
        }
        // None: the file's space between the brackets when it had none.
        if (cells.len == 0) {
            const inner = nb.base[nb.list.start + 1 .. nb.list.end - 1];
            if (std.mem.trim(u8, inner, " \t\r\n").len == 0) try w.writeAll(inner);
            return;
        }
        // After the last: the file's, while the last stays last.
        const last = cells[cells.len - 1];
        const orig_last = nb.lastOrigin();
        if (last.origin != null and orig_last != null and last.origin.? == orig_last.?)
            try w.writeAll(nb.base[last.span.?.end .. nb.list.end - 1])
        else
            try w.print("\n{s}", .{nb.cell_indent[0..nb.cell_indent.len -| 1]});
    }

    /// The origin of the file's last cell, if the file had cells: its
    /// trailing bytes are before the `]`.
    fn lastOrigin(nb: *const Notebook) ?usize {
        // The file's last cell still here: the span ending nearest `]`.
        var found: ?usize = null;
        var end: usize = 0;
        for (nb.cells.items) |c| if (c.span) |s| if (s.end > end) {
            end = s.end;
            found = c.origin;
        };
        // Only when nothing came after it in the file (it wasn't deleted
        // past): bytes from its end to `]` are only space.
        if (found) |f| if (std.mem.trim(u8, nb.base[end .. nb.list.end - 1], " \t\r\n").len == 0) return f;
        return null;
    }

    fn writeCell(nb: *const Notebook, w: *std.Io.Writer, c: *const Cell) (std.Io.Writer.Error || error{OutOfMemory})!void {
        if (c.whole) return nb.writeWhole(w, c);
        const s = c.span.?;
        // Its bytes, with each changed value put in, in the file's order.
        const Patch = struct { span: Span, which: u2 };
        var patches: [3]Patch = undefined;
        var n: usize = 0;
        patches[n] = .{ .span = c.source.?, .which = 0 };
        n += 1;
        if (c.outputs_changed) if (c.outputs_span) |sp| {
            patches[n] = .{ .span = sp, .which = 1 };
            n += 1;
        };
        if (c.count_changed) if (c.count_span) |sp| {
            patches[n] = .{ .span = sp, .which = 2 };
            n += 1;
        };
        std.mem.sort(Patch, patches[0..n], {}, struct {
            fn less(_: void, x: Patch, y: Patch) bool {
                return x.span.start < y.span.start;
            }
        }.less);
        var at = s.start;
        for (patches[0..n]) |p| {
            try w.writeAll(nb.base[at..p.span.start]);
            switch (p.which) {
                0 => try w.writeAll(c.encoded),
                1 => try nb.writeOutputs(w, c),
                else => try writeCount(w, c.execution_count),
            }
            at = p.span.end;
        }
        try w.writeAll(nb.base[at..s.end]);
    }

    /// A cell in nbformat's layout: keys sorted, one more space a level.
    // ponytail: members nbformat doesn't define are dropped from a cell
    // written whole (added or retyped); keep their spans and write them
    // back if a notebook tool is found relying on them.
    fn writeWhole(nb: *const Notebook, w: *std.Io.Writer, c: *const Cell) (std.Io.Writer.Error || error{OutOfMemory})!void {
        const ki = c.key_indent;
        try w.writeAll("{\n");
        if (c.kind != .code) if (c.attachments) |a| try w.print("{s}\"attachments\": {s},\n", .{ ki, nb.base[a.start..a.end] });
        try w.print("{s}\"cell_type\": ", .{ki});
        try writeString(w, c.type_name);
        try w.writeAll(",\n");
        if (c.kind == .code) {
            try w.print("{s}\"execution_count\": ", .{ki});
            try writeCount(w, c.execution_count);
            try w.writeAll(",\n");
        }
        if (c.id.len > 0) {
            try w.print("{s}\"id\": ", .{ki});
            try writeString(w, c.id);
            try w.writeAll(",\n");
        }
        try w.print("{s}\"metadata\": {s},\n", .{ ki, if (c.metadata) |m| nb.base[m.start..m.end] else "{}" });
        if (c.kind == .code) {
            try w.print("{s}\"outputs\": ", .{ki});
            try nb.writeOutputs(w, c);
            try w.writeAll(",\n");
        }
        try w.print("{s}\"source\": {s}\n{s}}}", .{ ki, c.encoded, ki[0..ki.len -| 1] });
    }

    fn writeOutputs(nb: *const Notebook, w: *std.Io.Writer, c: *const Cell) std.Io.Writer.Error!void {
        _ = nb;
        if (c.outputs.items.len == 0) return w.writeAll("[]");
        try w.writeAll("[\n");
        for (c.outputs.items, 0..) |o, k| {
            if (k > 0) try w.writeAll(",\n");
            try w.print("{s} {s}", .{ c.key_indent, o.raw });
        }
        try w.print("\n{s}]", .{c.key_indent});
    }

    /// An id nbformat takes (`^[a-zA-Z0-9-_]+$`, 8 hex digits as
    /// Jupyter's), none of the others'.
    fn newId(nb: *Notebook) error{OutOfMemory}![]const u8 {
        while (true) {
            const id = try std.fmt.allocPrint(nb.arena.allocator(), "{x:0>8}", .{nb.prng.random().int(u32)});
            const taken = for (nb.cells.items) |c| {
                if (std.mem.eql(u8, c.id, id)) break true;
            } else false;
            if (!taken) return id;
        }
    }
};

fn writeCount(w: *std.Io.Writer, count: ?i64) std.Io.Writer.Error!void {
    if (count) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
}

/// `src` as nbformat writes a source: a list of lines (each with its
/// "\n" but the last), else one string.
fn writeSource(w: *std.Io.Writer, src: []const u8, lines: bool, line_indent: []const u8, key_indent: []const u8) std.Io.Writer.Error!void {
    if (!lines) return writeString(w, src);
    if (src.len == 0) return w.writeAll("[]");
    try w.writeAll("[\n");
    var start: usize = 0;
    var first = true;
    while (start < src.len) {
        const end = if (std.mem.indexOfScalarPos(u8, src, start, '\n')) |n| n + 1 else src.len;
        if (!first) try w.writeAll(",\n");
        first = false;
        try w.writeAll(line_indent);
        try writeString(w, src[start..end]);
        start = end;
    }
    try w.print("\n{s}]", .{key_indent});
}

/// `s` as a JSON string as Python's json writes it with
/// `ensure_ascii=False` (nbformat's): quotes, backslashes and control
/// characters escaped, the rest as it is; bytes that aren't UTF-8 as
/// U+FFFD.
pub fn writeString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        switch (b) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            0...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{b}),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7f => try w.writeByte(b),
            else => {
                const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
                if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
                    try w.writeAll("\u{fffd}");
                    i += 1;
                    continue;
                }
                try w.writeAll(s[i .. i + n]);
                i += n;
                continue;
            },
        }
        i += 1;
    }
    try w.writeByte('"');
}

/// The spaces and tabs before `at` on its line; empty when anything
/// else is there.
fn lineIndent(text: []const u8, at: usize) []const u8 {
    var i = at;
    while (i > 0 and (text[i - 1] == ' ' or text[i - 1] == '\t')) i -= 1;
    if (i > 0 and text[i - 1] != '\n') return "";
    return text[i..at];
}

const ReadError = error{ OutOfMemory, Damaged, Syntax };

/// std.json's scanner over a notebook's bytes, with where each value is.
const Reader = struct {
    s: std.json.Scanner,
    bytes: []const u8,
    arena: std.mem.Allocator,
    diag: std.json.Diagnostics = .{},

    fn peek(r: *Reader) ReadError!std.json.TokenType {
        return r.s.peekNextTokenType() catch error.Syntax;
    }

    fn next(r: *Reader) ReadError!std.json.Token {
        return r.s.next() catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Syntax,
        };
    }

    /// Where the next value starts (after `peek`) or the last ended.
    fn at(r: *const Reader) usize {
        return r.s.cursor;
    }

    /// Where the next value starts.
    fn valueAt(r: *Reader) ReadError!usize {
        _ = try r.peek();
        return r.s.cursor;
    }

    fn skip(r: *Reader) ReadError!void {
        switch (try r.peek()) {
            .object_end, .array_end, .end_of_document => return error.Syntax,
            else => {},
        }
        r.s.skipValue() catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Syntax,
        };
    }

    /// A string value (or key), decoded; a slice of the text when it has
    /// no escapes. `error.Syntax` for another value (a key always is one).
    fn string(r: *Reader) ReadError![]const u8 {
        const t = r.s.nextAllocMax(r.arena, .alloc_if_needed, max_bytes) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Syntax,
        };
        return switch (t) {
            .string => |s| s,
            .allocated_string => |s| s,
            else => error.Syntax,
        };
    }

    /// A whole number, or null for another number (skipped); after a
    /// `peek` said it's a number.
    fn int(r: *Reader) ReadError!?i64 {
        if (try r.peek() != .number) {
            try r.skip();
            return null;
        }
        const t = r.s.nextAllocMax(r.arena, .alloc_if_needed, 64) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Syntax,
        };
        const s = switch (t) {
            .number => |s| s,
            .allocated_number => |s| s,
            else => return null,
        };
        return std.fmt.parseInt(i64, s, 10) catch null;
    }

    /// A multi-line string as nbformat writes them: one string or a list
    /// of strings, joined; null for anything else (skipped). For a list,
    /// `line_indent` becomes its first line's indent.
    fn text(r: *Reader, line_indent: ?*[]const u8) ReadError!?[]const u8 {
        switch (try r.peek()) {
            .string => return try r.string(),
            .array_begin => {
                _ = try r.next();
                var parts: std.ArrayList(u8) = .empty;
                var first = true;
                var single: ?[]const u8 = null;
                while (try r.peek() != .array_end) {
                    if (try r.peek() != .string) {
                        try r.skip();
                        while (try r.peek() != .array_end) try r.skip();
                        _ = try r.next();
                        return null;
                    }
                    if (first) if (line_indent) |li| {
                        const ind = lineIndent(r.bytes, r.at());
                        if (ind.len > 0) li.* = ind;
                    };
                    const s = try r.string();
                    if (first) single = s else {
                        if (single) |one| {
                            try parts.appendSlice(r.arena, one);
                            single = null;
                        }
                        try parts.appendSlice(r.arena, s);
                    }
                    first = false;
                }
                _ = try r.next();
                return single orelse parts.items;
            },
            else => {
                try r.skip();
                return null;
            },
        }
    }
};

/// One output object; null when the value isn't an object (skipped).
fn readOutput(r: *Reader, a: std.mem.Allocator) ReadError!?Output {
    if (try r.peek() != .object_begin) {
        try r.skip();
        return null;
    }
    const start = r.at();
    _ = try r.next();
    var o: Output = .{ .kind = .unknown, .raw = "" };
    var mimes: std.ArrayList([]const u8) = .empty;
    var plain: ?[]const u8 = null;
    var other_text: ?[]const u8 = null;
    while (try r.peek() != .object_end) {
        const key = try r.string();
        if (std.mem.eql(u8, key, "output_type")) {
            if (try r.peek() != .string) {
                try r.skip();
                continue;
            }
            o.kind = std.meta.stringToEnum(OutputKind, try r.string()) orelse .unknown;
        } else if (std.mem.eql(u8, key, "name")) {
            o.name = if (try r.peek() == .string) try r.string() else blk: {
                try r.skip();
                break :blk "";
            };
        } else if (std.mem.eql(u8, key, "text")) {
            o.text = try r.text(null) orelse "";
        } else if (std.mem.eql(u8, key, "ename") or std.mem.eql(u8, key, "evalue")) {
            const s = try r.text(null) orelse "";
            if (key[1] == 'n') o.ename = s else o.evalue = s;
        } else if (std.mem.eql(u8, key, "traceback")) {
            o.text = try tracebackOf(r, a) orelse "";
        } else if (std.mem.eql(u8, key, "data")) {
            if (try r.peek() != .object_begin) {
                try r.skip();
                continue;
            }
            _ = try r.next();
            while (try r.peek() != .object_end) {
                const mime = try r.string();
                if (mimes.items.len < max_mimes) try mimes.append(a, mime);
                if (std.mem.eql(u8, mime, "text/plain")) {
                    plain = try r.text(null);
                } else if (std.mem.eql(u8, mime, "text/html")) {
                    o.html = true;
                    try r.skip();
                } else if (std.mem.eql(u8, mime, "text/markdown") or std.mem.eql(u8, mime, "text/latex")) {
                    // Read whatever's kept: the value is consumed either way.
                    const t = try r.text(null);
                    if (other_text == null) other_text = t;
                } else if (imageMime(mime)) |m| {
                    const data = try r.text(null);
                    // The better kind wins: PNG, then JPEG, then SVG.
                    if (data) |d| if (o.image == null or @backingInt(m) < @backingInt(o.image.?.mime)) {
                        o.image = .{ .mime = m, .data = d };
                    };
                } else try r.skip();
            }
            _ = try r.next();
        } else try r.skip();
    }
    _ = try r.next();
    if (o.kind == .display_data or o.kind == .execute_result) o.text = plain orelse other_text orelse "";
    o.mimes = mimes.items;
    o.raw = r.bytes[start..r.at()];
    return o;
}

fn imageMime(mime: []const u8) ?Output.Mime {
    if (std.mem.eql(u8, mime, "image/png")) return .png;
    if (std.mem.eql(u8, mime, "image/jpeg")) return .jpeg;
    if (std.mem.eql(u8, mime, "image/svg+xml")) return .svg;
    return null;
}

/// An error's traceback: its lines joined with newlines.
fn tracebackOf(r: *Reader, a: std.mem.Allocator) ReadError!?[]const u8 {
    if (try r.peek() != .array_begin) {
        try r.skip();
        return null;
    }
    _ = try r.next();
    var out: std.ArrayList(u8) = .empty;
    while (try r.peek() != .array_end) {
        if (try r.peek() != .string) {
            try r.skip();
            continue;
        }
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, try r.string());
    }
    _ = try r.next();
    return out.items;
}

const testing = std.testing;

fn readFor(text: []const u8) !Notebook {
    var d: Damage = .{};
    return Notebook.parse(testing.allocator, text, &d);
}

fn expectRoundTrip(text: []const u8) !void {
    var nb = try readFor(text);
    defer nb.deinit();
    const out = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(text, out);
}

test "notebook (#319): nbformat's own sample notebooks read, and written back byte for byte" {
    for ([_][]const u8{ @embedFile("testdata/notebook/test4.ipynb"), @embedFile("testdata/notebook/test4.5.ipynb"), @embedFile("testdata/notebook/outputs.ipynb") }) |text| try expectRoundTrip(text);
    var nb = try readFor(@embedFile("testdata/notebook/test4.5.ipynb"));
    defer nb.deinit();
    try testing.expectEqual(4, nb.nbformat);
    try testing.expectEqual(5, nb.nbformat_minor);
    try testing.expectEqualStrings("python", nb.language);
    const first = nb.cells.items[0];
    try testing.expectEqual(Kind.markdown, first.kind);
    try testing.expectEqualStrings("2fcdfa53", first.id);
    const src = try first.text(testing.allocator);
    defer testing.allocator.free(src);
    try testing.expectEqualStrings("# nbconvert latex test", src);
    // A code cell: lines joined, its output and count.
    const code = nb.cells.items[3];
    try testing.expectEqual(Kind.code, code.kind);
    const csrc = try code.text(testing.allocator);
    defer testing.allocator.free(csrc);
    try testing.expectEqualStrings("from __future__ import annotations\n\nprint(\"hello\")", csrc);
    try testing.expectEqual(1, code.execution_count.?);
    try testing.expectEqual(OutputKind.stream, code.outputs.items[0].kind);
    try testing.expectEqualStrings("stdout", code.outputs.items[0].name);
    try testing.expectEqualStrings("hello\n", code.outputs.items[0].text);
    // HTML shown as its text/plain; an image found.
    var html = false;
    var png = false;
    for (nb.cells.items) |c| for (c.outputs.items) |o| {
        if (o.html) {
            html = true;
            try testing.expect(o.text.len > 0);
        }
        if (o.image) |im| png = png or im.mime == .png;
    };
    try testing.expect(html and png);
}

test "notebook (#319): an edited cell's source is the only bytes that change, in the style it had" {
    const text = @embedFile("testdata/notebook/test4.5.ipynb");
    var nb = try readFor(text);
    defer nb.deinit();
    const c = nb.cells.items[3];
    try c.buffer.edit(Buffer.local, &.{.{ .from = c.buffer.len(), .to = c.buffer.len(), .text = "\nprint(\"\\tbye\")\n" }});
    const out = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(out);
    const was =
        \\    "print(\"hello\")"
        \\   ]
    ;
    const now =
        \\    "print(\"hello\")\n",
        \\    "print(\"\\tbye\")\n"
        \\   ]
    ;
    try testing.expect(std.mem.indexOf(u8, out, now) != null);
    const at = std.mem.indexOf(u8, text, was).?;
    try testing.expectEqualStrings(text[0..at], out[0..at]);
    try testing.expectEqualStrings(text[at + was.len ..], out[at + now.len ..]);
    // Where `sourceAt` says it is.
    const pos = (try nb.sourceAt(3)).?;
    try testing.expectEqualStrings(c.encoded, out[pos..][0..c.encoded.len]);
    // Read back, it's the text typed.
    var again = try readFor(out);
    defer again.deinit();
    const t = try again.cells.items[3].text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("from __future__ import annotations\n\nprint(\"hello\")\nprint(\"\\tbye\")\n", t);
    // Undone, the file's bytes again.
    _ = try c.buffer.undo(Buffer.local);
    const back = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings(text, back);
}

test "notebook (#319): a source written as one string stays one; control characters and bad UTF-8 escaped" {
    const text = "{\"cells\": [{\"cell_type\": \"code\", \"execution_count\": null, \"metadata\": {\"x\": [1, 2]}, \"outputs\": [], \"source\": \"a = 1\"}], \"metadata\": {}, \"nbformat\": 4, \"nbformat_minor\": 2}";
    try expectRoundTrip(text);
    var nb = try readFor(text);
    defer nb.deinit();
    const c = nb.cells.items[0];
    try c.buffer.edit(Buffer.local, &.{.{ .from = 5, .to = 5, .text = "\x01\xff\"é" }});
    const out = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"source\": \"a = 1\\u0001\u{fffd}\\\"é\"}") != null);
    var again = try readFor(out);
    again.deinit();
}

test "notebook (#319): cells added, moved, deleted and retyped; the rest of each cell kept" {
    const text = @embedFile("testdata/notebook/test4.5.ipynb");
    var nb = try readFor(text);
    defer nb.deinit();
    const n = nb.cells.items.len;
    const added = try nb.insertCell(1, .code);
    try added.buffer.edit(Buffer.local, &.{.{ .from = 0, .to = 0, .text = "x = 2\ny" }});
    nb.moveCell(0, 2);
    nb.removeCell(n); // the last
    nb.setKind(4, .markdown); // the code cell printing hello
    const out = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(out);
    var again = try readFor(out);
    defer again.deinit();
    try testing.expectEqual(n, again.cells.items.len);
    const a = again.cells.items[0];
    try testing.expectEqual(Kind.code, a.kind);
    try testing.expectEqual(8, a.id.len);
    const t = try a.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("x = 2\ny", t);
    try testing.expectEqual(null, a.execution_count);
    try testing.expectEqualStrings("2fcdfa53", again.cells.items[2].id);
    const md = again.cells.items[4];
    try testing.expectEqual(Kind.markdown, md.kind);
    try testing.expectEqual(0, md.outputs.items.len);
    try testing.expect(md.outputs_span == null and md.count_span == null);
    // A cell neither moved nor touched: its bytes as they were.
    const kept = nb.cells.items[5];
    const span = kept.span.?;
    try testing.expect(std.mem.indexOf(u8, out, text[span.start..span.end]) != null);
    // Everything deleted: still a notebook.
    while (nb.cells.items.len > 0) nb.removeCell(0);
    const none = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(none);
    var empty = try readFor(none);
    defer empty.deinit();
    try testing.expectEqual(0, empty.cells.items.len);
    _ = try empty.insertCell(0, .markdown);
    const one = try empty.toOwned(testing.allocator);
    defer testing.allocator.free(one);
    var back = try readFor(one);
    defer back.deinit();
    try testing.expectEqual(1, back.cells.items.len);
}

test "notebook (#319): a kernel's outputs and count (#321's seam) written and read back; streams join" {
    var nb = try readFor(@embedFile("testdata/notebook/test4.5.ipynb"));
    defer nb.deinit();
    nb.clearOutputs(3);
    try nb.appendStream(3, "stdout", "one\n");
    try nb.appendStream(3, "stdout", "two\n");
    try nb.appendStream(3, "stderr", "warn\n");
    try nb.appendOutput(3, "{\"output_type\": \"execute_result\", \"execution_count\": 7, \"data\": {\"text/plain\": \"42\"}, \"metadata\": {}}");
    try testing.expectError(error.Damaged, nb.appendOutput(3, "[1]"));
    try testing.expectError(error.Damaged, nb.appendOutput(3, "{\"output_type\": \"stream\"} junk"));
    nb.setExecutionCount(3, 7);
    const out = try nb.toOwned(testing.allocator);
    defer testing.allocator.free(out);
    var again = try readFor(out);
    defer again.deinit();
    const c = again.cells.items[3];
    try testing.expectEqual(3, c.outputs.items.len);
    try testing.expectEqualStrings("one\ntwo\n", c.outputs.items[0].text);
    try testing.expectEqualStrings("stderr", c.outputs.items[1].name);
    try testing.expectEqualStrings("42", c.outputs.items[2].text);
    try testing.expectEqual(7, c.execution_count.?);
}

test "notebook (#479 review): an output with both Markdown and LaTeX reads whole, the first the fallback" {
    var nb = try readFor(@embedFile("testdata/notebook/test4.5.ipynb"));
    defer nb.deinit();
    nb.clearOutputs(3);
    try nb.appendOutput(3, "{\"output_type\": \"display_data\", \"data\": {\"text/markdown\": \"*m*\", \"text/latex\": \"$l$\", \"text/x-other\": \"o\"}, \"metadata\": {}}");
    const c = nb.cells.items[3];
    try testing.expectEqual(1, c.outputs.items.len);
    try testing.expectEqualStrings("*m*", c.outputs.items[0].text);
}

test "notebook (#319): damaged files are said in words, never a crash; every prefix and byte flip" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "", "It isn't valid JSON" },
        .{ "[1]", "It isn't a notebook: its JSON isn't an object." },
        .{ "{\"nbformat\": 4}", "It isn't a notebook: it has no cells list." },
        .{ "{\"nbformat\": 3, \"cells\": []}", "It's nbformat 3; swala reads nbformat 4 notebooks." },
        .{ "{\"cells\": []}", "It isn't a notebook: it has no nbformat version." },
        .{ "{\"nbformat\": 4, \"cells\": [1]}", "Cell 1 isn't an object." },
        .{ "{\"nbformat\": 4, \"cells\": [{\"cell_type\": \"code\"}]}", "Cell 1 has no source." },
        .{ "{\"nbformat\": 4, \"cells\": [{\"source\": \"\"}]}", "Cell 1 has no type." },
        .{ "{\"nbformat\": 4, \"cells\": [{\"cell_type\": \"code\", \"source\": 5}]}", "Cell 1's source isn't text." },
        .{ "{\"nbformat\": 4, \"cells\": [{\"cell_type\": \"code\", \"source\": \"\", \"outputs\": [3]}]}", "An output of cell 1 isn't an object." },
        .{ "{\"nbformat\": 4, \"cells\": []} x", "It isn't valid JSON" },
        .{ "{\"nbformat\": 4, \"cells\": [], }", "It isn't valid JSON" },
    };
    for (cases) |c| {
        var d: Damage = .{};
        try testing.expectError(error.Damaged, Notebook.parse(testing.allocator, c[0], &d));
        try testing.expect(std.mem.startsWith(u8, d.why, c[1]));
    }
    // A cell type swala doesn't know: shown as raw, kept.
    try expectRoundTrip("{\"nbformat\": 4, \"nbformat_minor\": 5, \"cells\": [{\"cell_type\": \"widget\", \"source\": \"x\", \"extra\": {\"deep\": [[[]]]}}]}");
    // Every prefix and every byte flip of a real notebook: read or refused.
    const text = @embedFile("testdata/notebook/test4.5.ipynb")[0..2000];
    const buf = try testing.allocator.dupe(u8, text);
    defer testing.allocator.free(buf);
    for (0..text.len) |n| {
        var d: Damage = .{};
        if (Notebook.parse(testing.allocator, text[0..n], &d)) |nb| {
            var x = nb;
            x.deinit();
        } else |e| try testing.expectEqual(error.Damaged, e);
    }
    for (0..buf.len) |i| {
        const was = buf[i];
        buf[i] ^= 0x20;
        defer buf[i] = was;
        var d: Damage = .{};
        if (Notebook.parse(testing.allocator, buf, &d)) |nb| {
            var x = nb;
            const out = try x.toOwned(testing.allocator);
            testing.allocator.free(out);
            x.deinit();
        } else |e| try testing.expectEqual(error.Damaged, e);
    }
}

test "notebook (#319): out of memory while reading frees what was made" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var d: Damage = .{};
            var nb = Notebook.parse(a, @embedFile("testdata/notebook/outputs.ipynb"), &d) catch |e| switch (e) {
                error.Damaged => return error.OutOfMemory,
                else => return e,
            };
            nb.deinit();
        }
    }.run, .{});
}
