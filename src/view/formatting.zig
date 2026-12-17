// SPDX-License-Identifier: MIT

//! Formatting a file (#101, #262): `format_document` (Ctrl+Shift+I) and
//! `format_selection` (Ctrl+K Ctrl+F). The language's formatter, a
//! plugin's program (`format.zig`, the one `formatters` in config.json
//! names, else the only one), formats the whole file; without one, the
//! file's language server does (`textDocument/formatting`, or
//! `rangeFormatting` for a selection). Either way the result goes in as
//! one undo step, and only when the text hasn't changed since it was
//! asked. `format_on_save` (per language) formats before Ctrl+S saves;
//! the save happens whether formatting worked or not.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");
const Buffer = Editor.Buffer;
const Files = @import("../files.zig").Files;
const format = @import("../format.zig");
const log = std.log.scoped(.format);

/// A formatter running (or the server asked), for one file.
pub const Running = struct {
    /// A plugin's formatter: its job. Null: the server's, asked.
    job: ?*format.Job = null,
    /// The file's `Files.Open.serial`: found again by it, gone or not.
    serial: u64,
    /// The text's op count when asked: a change since refuses the result.
    ops: usize,
    /// Saved once formatted (`format_on_save`).
    save: bool,
    /// Who asked: the edit goes in that author's undo history.
    author: Buffer.Author = Buffer.local,
};

/// `format_document` (Ctrl+Shift+I).
pub fn formatDocument(v: *View) Editor.Error!void {
    return start(v, false, false, Buffer.local);
}

/// `format_selection` (Ctrl+K Ctrl+F): the first selection, through the
/// server; with nothing selected, or a plugin's formatter, the file.
pub fn formatSelection(v: *View) Editor.Error!void {
    return start(v, true, false, Buffer.local);
}

/// `format_document` or `format_selection` asked by `author` (an agent,
/// a remote client): its selection, and the edit in its undo history.
pub fn formatAs(v: *View, author: Buffer.Author, selection: bool) Editor.Error!void {
    return start(v, selection, false, author);
}

/// Ctrl+S: formatted first when its language says `format_on_save`,
/// then saved; true when that's under way (the save comes after).
pub fn saveFormatted(v: *View) bool {
    const fs = v.files orelse return false;
    const o = openOf(v) orelse return false;
    if (o.doc.isUntitled() or !fs.config.formatOnSave(languageOf(o))) return false;
    if (v.formatting != null) return false;
    start(v, false, true, Buffer.local) catch return false;
    return v.formatting != null;
}

fn languageOf(o: *const Files.Open) ?[]const u8 {
    const l = o.language orelse return null;
    return l.names[0];
}

/// Whether the shown file's language has a plugin's formatter (#101):
/// Format Document runs it, the server's formatting or not.
pub fn hasFormatter(v: *View) bool {
    const o = openOf(v) orelse return false;
    const lang = languageOf(o) orelse return false;
    return v.files.?.config.hasFormatter(lang);
}

fn openOf(v: *View) ?*Files.Open {
    const fs = v.files orelse return null;
    const doc = v.document orelse return null;
    for (fs.list.items) |o| if (&o.doc == doc) return o;
    return null;
}

fn start(v: *View, selection: bool, save: bool, author: Buffer.Author) Editor.Error!void {
    if (v.formatting != null) return v.say(.info, "Formatting is under way.", .{});
    const o = openOf(v) orelse return v.say(.info, "No file to format.", .{});
    const fs = v.files.?;
    const ops = o.doc.editor.buffer.log.items.len;
    if (languageOf(o)) |lang| if (fs.config.formatterFor(lang)) |found| {
        // A plugin's formatter reads the config beside the file, some
        // as code (prettier's .cjs): only in a folder trusted (#152), as
        // linters. A save goes on unformatted.
        if (!@import("linting.zig").trusted(v, o)) {
            v.say(.info, "Not formatted: this folder isn't trusted, and {s} may run its code.", .{found.formatter.name});
            return;
        }
        const b = &o.doc.editor.buffer;
        const text = b.text.dupe(v.editor.gpa, 0, b.len()) catch return error.OutOfMemory;
        defer v.editor.gpa.free(text);
        const cwd: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cmd = found.formatter.command;
        const prog = format.program(&buf, v.editor.gpa, fs.io, fs.env, cwd, fs.config.env, cmd[0]) orelse {
            v.say(.warning, "{s} isn't installed: {s} wasn't found on PATH.", .{ found.formatter.name, cmd[0] });
            return;
        };
        var argv_buf: [64][]const u8 = undefined;
        const n = @min(cmd.len, argv_buf.len);
        @memcpy(argv_buf[0..n], cmd[0..n]);
        argv_buf[0] = prog;
        // Run in the environment it was found in (#150).
        var env = try format.envFor(v.editor.gpa, fs.env, cwd, fs.config.env);
        defer if (env) |*e| e.deinit();
        const job = format.Job.start(v.editor.gpa, fs.io, argv_buf[0..n], cwd, text, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, .{ .env = if (env) |*e| e else null }) catch |e| {
            v.say(.warning, "{s} didn't start: {t}.", .{ found.formatter.name, e });
            return;
        };
        v.formatting = .{ .job = job, .serial = o.serial, .ops = ops, .save = save, .author = author };
        return;
    };
    // The language server's.
    const sv = v.servers orelse return if (!save) v.say(.info, "No formatter or language server is set for this file.", .{});
    const sel = try v.editor.selectionsOf(author);
    const r = sel.range(&v.editor.buffer, 0);
    const range: ?[2]usize = if (selection and r[0] != r[1]) .{ r[0], r[1] } else null;
    const tab: u32 = @intCast(@min(v.options.tab_width, 64));
    if (!try sv.askFormat(&o.doc, range, tab, !indentsWithTabs(&o.doc.editor.buffer), author)) {
        // Saving: the save goes on without it, silently.
        if (save) sv.notice = null else v.sayServers(sv);
        return;
    }
    v.formatting = .{ .serial = o.serial, .ops = ops, .save = save, .author = author };
}

/// Each frame: a formatter's result applied (or why not said), the save
/// it was for done.
pub fn poll(v: *View) !void {
    const run = v.formatting orelse return;
    const fs = v.files orelse return;
    const open = fs.bySerial(run.serial);
    if (run.job) |job| {
        if (!job.done()) return;
        defer job.deinit();
        v.formatting = null;
        const doc = &(open orelse return).doc;
        switch (job.outcome) {
            .failed => |why| v.say(.warning, "Not formatted: {s}.", .{why}),
            .text => |text| if (doc.editor.buffer.log.items.len != run.ops) {
                v.say(.info, "The text changed while it was being formatted; format again.", .{});
            } else try apply(v, doc, text, run.author),
        }
    } else {
        // The server's: done once its question is answered.
        const sv = v.servers orelse {
            v.formatting = null;
            return;
        };
        if (sv.format != null) return;
        v.formatting = null;
        v.sayServers(sv);
    }
    // Saved whether or not it's still the one shown.
    if (run.save) if (open) |o| {
        _ = v.saveDoc(&o.doc);
    };
}

/// `text` in place of the document's, as its smallest edit.
fn apply(v: *View, doc: *@import("../Document.zig"), text: []const u8, author: Buffer.Author) !void {
    const b = &doc.editor.buffer;
    const old = try b.text.dupe(v.editor.gpa, 0, b.len());
    defer v.editor.gpa.free(old);
    const e = format.smallestEdit(old, text) orelse return;
    b.edit(author, &.{.{ .from = e.from, .to = e.to, .text = e.text }}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "Not formatted: {t}.", .{err}),
    };
    _ = try doc.editor.finder.sync(b);
}

/// Whether the first indented line in the text's first 64 KiB starts
/// with a tab: the file's own indentation, told to the server.
fn indentsWithTabs(b: *const Buffer) bool {
    var buf: [64 << 10]u8 = undefined;
    const text = b.text.copy(0, buf[0..@min(buf.len, b.len())]);
    var at_start = true;
    for (text) |ch| {
        if (at_start and (ch == '\t' or ch == ' ')) return ch == '\t';
        at_start = ch == '\n';
    }
    return false;
}
