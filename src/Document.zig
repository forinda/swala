// SPDX-License-Identifier: MIT

//! A file being edited: an `Editor` over the file's text, where it came
//! from, and whether it changed since it was last saved.

const Document = @This();
const std = @import("std");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const Rope = Buffer.Rope;
const attributes = @import("project/attributes.zig");

gpa: std.mem.Allocator,
io: std.Io,
/// The directory `path` is relative to.
dir: std.Io.Dir,
path: []const u8,
/// The file saves write: `path` with its links resolved when opened, so
/// a save through a link changes the file it points to and the link
/// stays (a rename over `path` would put a file in its place).
target: []const u8,
editor: Editor,
/// The file on disk as last read or written: a save refuses to overwrite
/// a file that has changed since.
disk: Disk,
/// The local author's history when last saved (or opened).
saved: Buffer.Mark,
/// The line ending new lines get: `eol` in `.gitattributes`, else LF.
// ponytail: a file's own line endings aren't looked at; a CRLF file with
// no attribute gets LF lines.
eol: attributes.Eol = .lf,
/// `.gitattributes` says it isn't text (`binary`, `-text`).
marked_binary: bool = false,
/// A NUL in its first `binary_probe` bytes, as git decides (#396).
looks_binary: bool = false,
/// Shown as text though it's binary: Open Anyway (#396).
shown_anyway: bool = false,
/// Its file was deleted on disk (#567): the text kept, counted as
/// unsaved, a save makes the file again.
deleted: bool = false,
/// The file's permissions as last read or written: a deleted file made
/// again by a save gets them, not the default (#567 review).
permissions: ?std.Io.File.Permissions = null,

/// How much of a file's start is read to tell binary from text (git's
/// `buffer_is_binary` reads as much).
pub const binary_probe = 8000;

/// Binary, by its attributes or a NUL near its start (#396).
pub fn binary(d: *const Document) bool {
    return d.marked_binary or d.looks_binary;
}

/// What tells a file apart from what it was: another program writing it
/// changes size or mtime; one renaming a file over it (`cp -p`, rsync)
/// changes the inode, even with the same size and mtime.
// ponytail: a same-size write within one mtime tick (FAT's 2 s) on the
// same inode goes unseen.
pub const Disk = struct {
    size: u64,
    mtime: std.Io.Timestamp,
    inode: std.Io.File.INode,

    pub fn of(stat: std.Io.File.Stat) Disk {
        return .{ .size = stat.size, .mtime = stat.mtime, .inode = stat.inode };
    }
};

pub const OpenError = Rope.FileError || std.Io.File.OpenError || std.Io.File.StatError || error{
    OutOfMemory,
    /// A FIFO, socket or device: opening it could wait for ever, or read
    /// without end.
    NotAFile,
};

/// Opens `path` in `dir`: mapped, its lines counted in the background.
// ponytail: the file must exist; opening a new file comes with a file
// picker.
pub fn open(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) OpenError!Document {
    return openCounted(gpa, io, dir, path, null);
}

/// `open`, and `counted` is called (from the counting thread) once the
/// lines are counted: the window wakes to show the numbers.
pub fn openCounted(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, counted: ?Rope.Done) OpenError!Document {
    // Only a regular file (a link to one too). Checked before the open,
    // which would wait on a FIFO for a writer, and again on what was
    // opened, in case the path changed in between.
    // ponytail: a FIFO put in its place between the two still blocks the
    // open; opening non-blocking needs std.Io's open flags to allow it.
    if ((try dir.statFile(io, path, .{})).kind != .file) return error.NotAFile;
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotAFile;
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    const target = if (dir.realPathFileAlloc(io, path, gpa)) |r| real: {
        defer gpa.free(r); // with its sentinel
        break :real try gpa.dupe(u8, r);
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try gpa.dupe(u8, path), // opened, so there: kept as written
    };
    errdefer gpa.free(target);
    var editor: Editor = .fromRope(gpa, try Rope.fromFile(gpa, io, file, .{ .background = counted }));
    errdefer editor.deinit();
    const saved = try editor.buffer.mark(Buffer.local);
    const attrs = try attributes.forFile(gpa, io, target);
    var head: [binary_probe]u8 = undefined;
    const start = editor.buffer.text.copy(0, head[0..@min(head.len, editor.buffer.text.len())]);
    return .{
        .eol = attrs.eol orelse .lf,
        .marked_binary = attrs.binary(),
        .looks_binary = std.mem.indexOfScalar(u8, start, 0) != null,
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .path = owned,
        .target = target,
        .editor = editor,
        .disk = .of(stat),
        .permissions = stat.permissions,
        .saved = saved,
    };
}

/// An untitled document: empty, with no file until `saveAs` gives it one.
pub fn untitled(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) error{OutOfMemory}!Document {
    const path = try gpa.dupe(u8, "");
    errdefer gpa.free(path);
    const target = try gpa.dupe(u8, "");
    errdefer gpa.free(target);
    var editor = try Editor.init(gpa, "");
    errdefer editor.deinit();
    const saved = try editor.buffer.mark(Buffer.local);
    return .{ .gpa = gpa, .io = io, .dir = dir, .path = path, .target = target, .editor = editor, .disk = std.mem.zeroes(Disk), .saved = saved };
}

/// Whether the document has no file yet (`untitled`).
pub fn isUntitled(d: *const Document) bool {
    return d.path.len == 0;
}

/// Writes the text to `path` (relative to `dir`, or absolute: a save
/// dialog's) and makes that the document's file. A file already there
/// is replaced (the dialog asked), keeping its permissions; on any error
/// the document is as it was.
// ponytail: the language (colors, tab width) stays what it was opened
// with: an untitled text saved as .zig is colored from the next start.
pub fn saveAs(d: *Document, path: []const u8) SaveError!void {
    const b = &d.editor.buffer;
    b.endTyping(Buffer.local);
    const mark = try b.mark(Buffer.local);
    if (b.text.truncated()) return error.Truncated;
    const owned = try d.gpa.dupe(u8, path);
    errdefer d.gpa.free(owned);
    // Written where `path` leads: a link stays a link (as `save`).
    var target = if (d.dir.realPathFileAlloc(d.io, path, d.gpa)) |r| real: {
        defer d.gpa.free(r); // with its sentinel
        break :real try d.gpa.dupe(u8, r);
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try d.gpa.dupe(u8, path), // not there yet
    };
    errdefer d.gpa.free(target);
    const permissions = if (d.dir.statFile(d.io, target, .{})) |st| st.permissions else |_| null;
    const stat = written: {
        var pending = try b.text.write(d.io, d.dir, target, .{ .permissions = permissions });
        defer pending.deinit(d.io); // before `target` may be freed below
        break :written try pending.replace(d.io);
    };
    // Written: nothing fails after this. A new file's real path, now
    // that it's there.
    if (d.dir.realPathFileAlloc(d.io, target, d.gpa)) |r| {
        defer d.gpa.free(r); // with its sentinel
        if (d.gpa.dupe(u8, r)) |real| {
            d.gpa.free(target);
            target = real;
        } else |_| {}
    } else |_| {}
    d.gpa.free(d.path);
    d.gpa.free(d.target);
    d.path = owned;
    d.target = target;
    d.disk = .of(stat);
    d.permissions = stat.permissions;
    d.saved = mark;
    d.deleted = false; // there again (#606 review)
}

/// The file moved or renamed to `path` by swala (#531): the same file,
/// its path and real path from now on; the text and its saved state as
/// they were. Nothing changes on error.
pub fn movedTo(d: *Document, path: []const u8) error{OutOfMemory}!void {
    const owned = try d.gpa.dupe(u8, path);
    errdefer d.gpa.free(owned);
    const target = if (d.dir.realPathFileAlloc(d.io, path, d.gpa)) |r| real: {
        defer d.gpa.free(r); // with its sentinel
        break :real try d.gpa.dupe(u8, r);
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try d.gpa.dupe(u8, path),
    };
    d.gpa.free(d.path);
    d.gpa.free(d.target);
    d.path = owned;
    d.target = target;
}

pub fn deinit(d: *Document) void {
    d.editor.deinit();
    d.gpa.free(d.path);
    d.gpa.free(d.target);
    d.* = undefined;
}

/// Whether the text differs from what was last saved (undoing back to
/// it makes it the same again).
pub fn modified(d: *Document) bool {
    if (d.deleted) return true;
    const now = d.editor.buffer.mark(Buffer.local) catch return true;
    return !std.meta.eql(now, d.saved);
}

pub const SaveError = Rope.SaveError || error{
    OutOfMemory,
    /// The file changed on disk since it was read or saved: not
    /// overwritten.
    ChangedOnDisk,
    /// The file the text was read from was cut short by another program
    /// (found before the save or while writing it): what was past its
    /// end reads as NULs and would be written so. Not saved.
    // ponytail: such a text can't be saved at all; reloading the file
    // or saving the edits elsewhere comes with reload and save-as.
    Truncated,
    /// An untitled document has no file to write: `saveAs` gives it one.
    Untitled,
};

/// Writes the text to the file (temp file, sync, rename: see
/// `Rope.save`), keeping its permissions. A file changed on disk since
/// is left alone (`error.ChangedOnDisk`); on any error the file is as it
/// was and the text stays modified.
// ponytail: reloading or merging a file changed on disk comes later.
pub fn save(d: *Document) SaveError!void {
    var pending = try d.prepareSave();
    defer pending.deinit(d.io);
    try d.finishSave(&pending);
}

/// A save written beside the file, waiting for `finishSave`.
pub const PendingSave = struct {
    file: Rope.Pending,
    mark: Buffer.Mark,
    /// The file as it was when the save was prepared: finishing checks
    /// against this, not `Document.disk`, which another save may have
    /// moved on.
    disk: Disk,

    pub fn deinit(p: *PendingSave, io: std.Io) void {
        p.file.deinit(io);
    }
};

/// The first half of `save`: checks the file is as last read or saved,
/// then writes and syncs the text into a temp file beside it.
pub fn prepareSave(d: *Document) SaveError!PendingSave {
    if (d.isUntitled()) return error.Untitled;
    // Deleted on disk (#567): made again, unless something is there now.
    const stat: ?std.Io.File.Stat = d.dir.statFile(d.io, d.target, .{}) catch |e| switch (e) {
        error.FileNotFound => if (d.deleted) null else return e,
        else => return e,
    };
    if (stat) |st| if (!std.meta.eql(Disk.of(st), d.disk)) return error.ChangedOnDisk;
    const b = &d.editor.buffer;
    b.endTyping(Buffer.local); // typing after the save is a new step
    const mark = try b.mark(Buffer.local);
    if (b.text.truncated()) return error.Truncated;
    return .{
        .file = try b.text.write(d.io, d.dir, d.target, if (stat) |st| .{ .permissions = st.permissions } else .{ .permissions = d.permissions }),
        .mark = mark,
        .disk = d.disk,
    };
}

/// The second half: checks the file again (writing a big file takes a
/// while, another program may have changed it meanwhile), then renames
/// the temp file over it.
// ponytail: a change between this check and the rename is still
// overwritten: rename can't compare and swap. The window is one stat
// and one rename long.
pub fn finishSave(d: *Document, p: *PendingSave) SaveError!void {
    // Reading the text to write it may have found its file cut short
    // (where reads fault: mapped.faults): the temp file holds NULs there.
    if (d.editor.buffer.text.truncated()) return error.Truncated;
    if (d.dir.statFile(d.io, d.target, .{})) |stat| {
        if (!std.meta.eql(Disk.of(stat), p.disk)) return error.ChangedOnDisk;
    } else |e| if (e != error.FileNotFound or !d.deleted) return e;
    // The new file's stat comes from the save itself, before the rename:
    // nothing can fail after the file is replaced (but on Windows, see
    // `Rope.save`).
    const st = try p.file.replace(d.io);
    d.disk = .of(st);
    d.permissions = st.permissions;
    d.saved = p.mark;
    d.deleted = false;
}

/// The text made the file's as it is on disk now (#421: a branch
/// switched under it), as one undo step, and marked saved; its kind
/// worked out again (`redoKind`). A file not
/// there, or not a regular file, is `error.NotAFile`; one past
/// `max_reload` isn't read.
// ponytail: read whole into memory, not mapped as `open` does; a file
// past `max_reload` keeps its old text.
pub fn reload(d: *Document) !void {
    if (d.isUntitled()) return error.Untitled;
    // Not through a link: one put there since (a checkout can) may point
    // anywhere.
    const stat = d.dir.statFile(d.io, d.target, .{ .follow_symlinks = false }) catch return error.NotAFile;
    if (stat.kind != .file) return error.NotAFile;
    if (stat.size > max_reload) return error.TooLarge;
    const text = try d.dir.readFileAlloc(d.io, d.target, d.gpa, .limited(max_reload));
    defer d.gpa.free(text);
    try d.setText(text);
    d.disk = .of(stat);
    d.permissions = stat.permissions;
    d.deleted = false; // there again (#606 review)
    d.saved = try d.editor.buffer.mark(Buffer.local);
    try d.redoKind();
}

/// The text made `text`, by the local author, as one undo step: only
/// what differs is replaced, so carets and marks elsewhere stay.
pub fn setText(d: *Document, text: []const u8) !void {
    const b = &d.editor.buffer;
    const old = try b.text.dupe(d.gpa, 0, b.len());
    defer d.gpa.free(old);
    const e = @import("format.zig").smallestEdit(old, text) orelse return;
    b.endTyping(Buffer.local);
    try b.edit(Buffer.local, &.{.{ .from = e.from, .to = e.to, .text = e.text }});
    b.endTyping(Buffer.local);
    _ = try d.editor.finder.sync(b);
}

/// Its kind worked out again from the file and its attributes, as
/// `open` does (#470): line ending, marked binary, a NUL near its start.
pub fn redoKind(d: *Document) !void {
    const attrs = try attributes.forFile(d.gpa, d.io, d.target);
    var head: [binary_probe]u8 = undefined;
    const text = &d.editor.buffer.text;
    const start = text.copy(0, head[0..@min(head.len, text.len())]);
    d.eol = attrs.eol orelse .lf;
    d.marked_binary = attrs.binary();
    d.looks_binary = std.mem.indexOfScalar(u8, start, 0) != null;
}

/// `reload` reads at most this much.
pub const max_reload = 64 << 20;

/// The window title: the file's name, after `●` when modified.
pub fn title(d: *Document, buf: []u8) error{NoSpaceLeft}![]const u8 {
    const dot = if (d.modified()) "● " else "";
    // Another program cut the file short: what was past its end shows as
    // NULs (rope.zig, mapped.zig), and saving refuses (changed on disk).
    const shrank = if (d.editor.buffer.text.truncated()) " (shrank on disk)" else "";
    const name = if (d.isUntitled()) "Untitled" else std.fs.path.basename(d.path);
    return std.fmt.bufPrint(buf, "{s}{s}{s} — swala", .{ dot, name, shrank });
}

test "reload (#421): the file's new text as one undo step, saved; a save after it isn't refused as changed on disk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    // Replaced by a rename, as a branch switch writes it (written in
    // place, the mapped text would change under the document).
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.new", .data = "two\nlines\n" });
    try tmp.dir.rename("a.new", tmp.dir, "a.txt", testing.io);
    try d.reload();
    try testing.expect(!d.modified());
    const t = try d.editor.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("two\nlines\n", t);
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try d.save();
    try d.editor.run(Buffer.local, .{ .undo = .{} });
    try d.editor.run(Buffer.local, .{ .undo = .{} });
    const back = try d.editor.text(testing.allocator);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("one\n", back);
    try tmp.dir.deleteFile(testing.io, "a.txt");
    try testing.expectError(error.NotAFile, d.reload());
    // A link put in its place isn't followed.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "secret\n" });
    try tmp.dir.symLink(testing.io, "secret", "a.txt", .{});
    try testing.expectError(error.NotAFile, d.reload());
}

test "saving writes exactly the buffer; modified follows edits and undo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try testing.expect(!d.modified());
    try testing.expectEqualStrings("a.txt — swala", try d.title(&title_buf));

    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "zero\n" } });
    try testing.expect(d.modified());
    try testing.expectEqualStrings("● a.txt — swala", try d.title(&title_buf));
    try d.save();
    try testing.expect(!d.modified());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("zero\none\ntwo\n", try tmp.dir.readFile(testing.io, "a.txt", &buf));

    // Typing right after a save is a change, not part of the saved step.
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "!" } });
    try testing.expect(d.modified());
    try d.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expect(!d.modified());
    try d.save(); // a second save after the first: the disk state was updated
}

test "movedTo (#531): the file renamed under it, its path and target follow; saving writes the new one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.rename("a.txt", tmp.dir, "sub/b.txt", testing.io);
    try d.movedTo("sub/b.txt");
    try testing.expectEqualStrings("sub/b.txt", d.path);
    try testing.expect(std.mem.endsWith(u8, d.target, "sub" ++ std.fs.path.sep_str ++ "b.txt"));
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "zero " } });
    try d.save(); // not refused as changed on disk: the same file
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("zero one", try tmp.dir.readFile(testing.io, "sub/b.txt", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "a.txt", .{}));
}

test "a file changed on disk since it was read is not overwritten" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "mine" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "someone else's, longer" });
    try testing.expectError(error.ChangedOnDisk, d.save());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("someone else's, longer", try tmp.dir.readFile(testing.io, "a.txt", &buf));
    try testing.expect(d.modified());
}

test "a save that fails leaves the file as it was and the buffer modified" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "ro", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ro/a.txt", .data = "old" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "ro/a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "new " } });
    // No room for a temp file beside it.
    try tmp.dir.setFilePermissions(testing.io, "ro", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(testing.io, "ro", .fromMode(0o700), .{}) catch {};
    if (d.save()) |_| return error.SkipZigTest else |_| {} // running as root: writable anyway
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("old", try tmp.dir.readFile(testing.io, "ro/a.txt", &buf));
    try testing.expect(d.modified());
}

test "a file renamed over the original, same size and time, is still a change on disk" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "mine" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    // As `cp -p` or `rsync -t` would: other text, same size and mtime.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "them" });
    {
        const b = try tmp.dir.openFile(testing.io, "b.txt", .{ .mode = .read_write });
        defer b.close(testing.io);
        try b.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = d.disk.mtime } });
    }
    try tmp.dir.rename("b.txt", tmp.dir, "a.txt", testing.io);
    try testing.expectError(error.ChangedOnDisk, d.save());
}

const testing = std.testing;
const mapped = @import("mapped.zig");
var title_buf: [256]u8 = undefined;

test "a file truncated by another program says so in the title" {
    // Only where reading past the new end faults (mapped.faults).
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, @import("rope.zig").map_from); // mapped
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log.txt", .data = big });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "log.txt");
    defer d.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log.txt", .data = "" }); // truncated in place
    var buf: [64]u8 = undefined;
    _ = d.editor.buffer.text.copy(60 << 10, &buf); // drawn: past the new end
    try testing.expectEqualStrings("log.txt (shrank on disk) — swala", try d.title(&title_buf));
}

test "a file replaced while the save was being written is not overwritten" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "mine" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    var pending = try d.prepareSave(); // written and synced beside the file
    defer pending.deinit(d.io);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "someone else's, longer" });
    try testing.expectError(error.ChangedOnDisk, d.finishSave(&pending));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("someone else's, longer", try tmp.dir.readFile(testing.io, "a.txt", &buf));
    try testing.expect(d.modified());
}

test "a save prepared before another one finished doesn't replace it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "base" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "A" } });
    var first = try d.prepareSave();
    defer first.deinit(d.io);
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "B" } });
    try d.save(); // "ABbase" on disk
    try testing.expectError(error.ChangedOnDisk, d.finishSave(&first));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ABbase", try tmp.dir.readFile(testing.io, "a.txt", &buf));
}

test "text read from a file cut short while saving isn't saved over the good one" {
    if (!mapped.faults) return error.SkipZigTest; // only seen where reads fault
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, @import("rope.zig").map_from); // mapped
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = big });
    // Another program keeps the file open...
    const other = try tmp.dir.openFile(testing.io, "a.txt", .{ .mode = .read_write });
    defer other.close(testing.io);
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "1" } });
    try d.save(); // a new file in its place; the text still maps the old one
    // ...and cuts it short: the text past its new end reads as NULs.
    try other.setLength(testing.io, 0);
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "2" } });
    try testing.expectError(error.Truncated, d.save());
    const st = try tmp.dir.statFile(testing.io, "a.txt", .{});
    try testing.expectEqual(big.len + 1, st.size);
    var head: [4]u8 = undefined;
    const f = try tmp.dir.openFile(testing.io, "a.txt", .{});
    defer f.close(testing.io);
    _ = try f.readPositionalAll(testing.io, &head, 0);
    try testing.expectEqualStrings("1xxx", &head);
}

test "text already read as cut short isn't saved over the good file either" {
    if (!mapped.faults) return error.SkipZigTest; // only seen where reads fault
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, @import("rope.zig").map_from); // mapped
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = big });
    const other = try tmp.dir.openFile(testing.io, "a.txt", .{ .mode = .read_write });
    defer other.close(testing.io);
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "1" } });
    try d.save(); // the text still maps the old file
    try other.setLength(testing.io, 0);
    // Drawn before saving: a missing page read, the text marked truncated.
    var page: [64]u8 = undefined;
    _ = d.editor.buffer.text.copy(200 << 10, &page);
    try testing.expect(d.editor.buffer.text.truncated());
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "2" } });
    try testing.expectError(error.Truncated, d.save());
    const st = try tmp.dir.statFile(testing.io, "a.txt", .{});
    try testing.expectEqual(big.len + 1, st.size);
    var head: [4]u8 = undefined;
    const f = try tmp.dir.openFile(testing.io, "a.txt", .{});
    defer f.close(testing.io);
    _ = try f.readPositionalAll(testing.io, &head, 0);
    try testing.expectEqualStrings("1xxx", &head);
}

test "saving through a link writes the file it points to; the link stays a link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // links need privileges there
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "one" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "link.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try d.save();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("target.txt", buf[0..try tmp.dir.readLink(testing.io, "link.txt", &buf)]);
    try testing.expectEqualStrings("xone", try tmp.dir.readFile(testing.io, "target.txt", &buf));
    // Saved again: the file it wrote is the one it checks.
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "y" } });
    try d.save();
    try testing.expectEqualStrings("xyone", try tmp.dir.readFile(testing.io, "target.txt", &buf));
}

test "an untitled document: titled Untitled, saved only once it has a path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Document.untitled(testing.allocator, testing.io, tmp.dir);
    defer d.deinit();
    try testing.expect(d.isUntitled());
    try testing.expect(!d.modified());
    try testing.expectEqualStrings("Untitled — swala", try d.title(&title_buf));
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "notes" } });
    try testing.expectEqualStrings("● Untitled — swala", try d.title(&title_buf));
    // Nowhere to write it: refused, the text kept.
    try testing.expectError(error.Untitled, d.save());
    try testing.expect(d.modified());

    // Saved as a file: it's that file from then on.
    try d.saveAs("notes.txt");
    try testing.expect(!d.isUntitled());
    try testing.expect(!d.modified());
    try testing.expectEqualStrings("notes.txt — swala", try d.title(&title_buf));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("notes", try tmp.dir.readFile(testing.io, "notes.txt", &buf));
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "!" } });
    try d.save();
    try testing.expectEqualStrings("notes!", try tmp.dir.readFile(testing.io, "notes.txt", &buf));
}

test "save as over a file the dialog agreed to replace keeps its permissions" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old.sh", .data = "old" });
    try tmp.dir.setFilePermissions(testing.io, "old.sh", .fromMode(0o750), .{});
    var d = try Document.untitled(testing.allocator, testing.io, tmp.dir);
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "new" } });
    try d.saveAs("old.sh");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("new", try tmp.dir.readFile(testing.io, "old.sh", &buf));
    const stat = try tmp.dir.statFile(testing.io, "old.sh", .{});
    try testing.expectEqual(0o750, stat.permissions.toMode() & 0o777);
}

test "save as onto a link writes the file it points to; the link stays a link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "old" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var d = try Document.untitled(testing.allocator, testing.io, tmp.dir);
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "new" } });
    try d.saveAs("link.txt");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("target.txt", buf[0..try tmp.dir.readLink(testing.io, "link.txt", &buf)]);
    try testing.expectEqualStrings("new", try tmp.dir.readFile(testing.io, "target.txt", &buf));
    try testing.expectEqualStrings("link.txt — swala", try d.title(&title_buf));
}

test "a file's .gitattributes: its line ending for new lines, marked binary; from its folders up to the repository's top" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "repo/.git/info");
    try tmp.dir.createDirPath(io, "repo/win");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitattributes", .data = "*.bin binary\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/win/.gitattributes", .data = "*.bat eol=crlf\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/info/attributes", .data = "last.bat eol=lf\n" });
    // Outside the repository: not read.
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = "* eol=crlf\n" });
    for ([_][]const u8{ "repo/win/a.bat", "repo/win/last.bat", "repo/a.zig", "repo/x.bin" }) |p|
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "x\n" });
    const Want = struct { path: []const u8, eol: @import("project/attributes.zig").Eol, binary: bool };
    for ([_]Want{
        .{ .path = "repo/win/a.bat", .eol = .crlf, .binary = false },
        .{ .path = "repo/win/last.bat", .eol = .lf, .binary = false },
        .{ .path = "repo/a.zig", .eol = .lf, .binary = false }, // the folder above isn't the repository's
        .{ .path = "repo/x.bin", .eol = .lf, .binary = true },
    }) |w| {
        var d = try Document.open(std.testing.allocator, io, tmp.dir, w.path);
        defer d.deinit();
        errdefer std.debug.print("{s}\n", .{w.path});
        try std.testing.expectEqual(w.eol, d.eol);
        try std.testing.expectEqual(w.binary, d.marked_binary);
    }
}

test "open: a FIFO or a device isn't opened (it would wait, or never end), a link to a file is" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try tmp.dir.realPathFile(io, ".", &rb)];
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&pb, "{s}/pipe", .{root}, 0);
    try std.testing.expectEqual(0, std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o600, 0));
    try std.testing.expectError(error.NotAFile, open(std.testing.allocator, io, tmp.dir, "pipe"));
    try std.testing.expectError(error.NotAFile, open(std.testing.allocator, io, std.Io.Dir.cwd(), "/dev/zero"));
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "x\n" });
    try tmp.dir.symLink(io, "real.txt", "link.txt", .{});
    var d = try open(std.testing.allocator, io, tmp.dir, "link.txt");
    d.deinit();
}

test "reload (#470): the file's kind worked out again, as an open does: a NUL makes it binary, .gitattributes' eol and binary read again" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "text\n" });
    var d = try Document.open(std.testing.allocator, io, tmp.dir, "repo/a.txt");
    defer d.deinit();
    try std.testing.expect(!d.binary() and d.eol == .lf);
    // A switch writes another branch's file, and its .gitattributes.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "bin\x00ary\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitattributes", .data = "*.txt eol=crlf\n" });
    try d.reload();
    try std.testing.expect(d.looks_binary);
    try std.testing.expectEqual(.crlf, d.eol);
    // Only the attributes changed: `redoKind` alone reads them again.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitattributes", .data = "*.txt binary\n" });
    try d.redoKind();
    try std.testing.expect(d.marked_binary);
    try std.testing.expectEqual(.lf, d.eol);
}
