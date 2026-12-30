// SPDX-License-Identifier: MIT

//! Hot exit (#141), as VS Code's `files.hotExit`, Zed's
//! `restore_unsaved_buffers` and Sublime's `hot_exit`: quitting asks
//! nothing. Each tab's unsaved text is kept in swala's state folder,
//! `backups/<hash of the folder's path>/<n>` (0600: unsaved text may
//! hold secrets), and the folder's session (`session.zig`) names them;
//! the next run opens the tabs with that text back in them, modified, an
//! untitled file as one again. A file changed on disk since is flagged,
//! and keeps the disk state it had when kept, so saving it is refused
//! (`Document.save`'s ChangedOnDisk) rather than overwriting the newer
//! file. Off (`"hot_exit": false`), or when anything can't be kept,
//! the Save Changes? dialog asks as before.
//!
//! Backups are written as the text changes too (#330), not only at a
//! quit, so a crash keeps them: `delay_ms` after the last edit, the
//! changed tabs' text (rope snapshots) written on a thread of its own,
//! each to a temporary file renamed over its backup; once they're
//! written the session names them, and only then are backups it no
//! longer names deleted (`sweep`): saved, closed, or left from an older
//! run. A crash at any point leaves the session naming whole files. An
//! open file keeps its number (`Kept.n`) while it has unsaved changes; a
//! new one takes a number past every one the restored session named. Nothing is written
//! while nothing changes. A restored tab keeps the backup it came from
//! until it's edited.

const std = @import("std");
const builtin = @import("builtin");
const View = @import("view.zig").View;
const session = @import("session.zig");
const Files = @import("files.zig").Files;
const Buffer = @import("Editor.zig").Buffer;
const Rope = @import("rope.zig").Rope;
const Disk = session.Disk;
const zui = @import("zui");
const log = std.log.scoped(.swala);

/// How long after the last edit unsaved text is backed up.
pub const delay_ms = 2000;

/// An open file's backup, as last written.
pub const Kept = struct {
    /// `Files.Open.serial`.
    serial: u64,
    /// Its name in the backups folder.
    n: u32,
    /// The op count written (`Buffer.log`'s length).
    ops: usize,
    /// The file on disk then; null for an untitled file.
    disk: ?Disk,
    /// The document's last save then: a save since makes it stale.
    saved: Buffer.Mark,
};

/// The backups of this run (`View.backups`).
pub const Backups = struct {
    kept: std.ArrayList(Kept) = .empty,
    /// The next backup's number.
    next_n: u32 = 0,
    /// Backups being written.
    job: ?*Job = null,
    /// The unbacked-up changes last seen, and when they last changed.
    seen: u64 = 0,
    changed_at: i64 = 0,
    /// Rounds of backups written (tests).
    rounds: usize = 0,
    /// A sweep put off while a job ran (it may have renamed a backup
    /// not yet named), done at the next sync.
    sweep_due: bool = false,

    pub fn deinit(b: *Backups, gpa: std.mem.Allocator) void {
        if (b.job) |j| j.finish();
        b.kept.deinit(gpa);
    }

    pub fn of(b: *const Backups, serial: u64) ?*Kept {
        for (b.kept.items) |*k| if (k.serial == serial) return k;
        return null;
    }
};

/// Backups written on a thread of their own.
pub const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    items: []Item,
    /// Null when written on the frame's thread.
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    pub const Item = struct {
        kept: Kept,
        text: Rope,
        name_buf: [48]u8 = undefined,
        name_len: usize = 0,
        ok: bool = false,

        fn name(i: *const Item) []const u8 {
            return i.name_buf[0..i.name_len];
        }
    };

    fn run(j: *Job) void {
        for (j.items) |*i| i.ok = writeOne(j.io, j.dir, i.name(), &i.text);
        j.done.store(true, .release);
    }

    /// Waits for it, frees it.
    fn finish(j: *Job) void {
        if (j.thread) |t| t.join();
        for (j.items) |*i| i.text.deinit();
        j.gpa.free(j.items);
        j.gpa.destroy(j);
    }
};

fn writeOne(io: std.Io, dir: std.Io.Dir, name: []const u8, text: *const Rope) bool {
    if (std.fs.path.dirname(name)) |d| _ = dir.createDirPathStatus(io, d, private_dir) catch |e| {
        log.warn("{s}: {t}; unsaved changes not backed up", .{ d, e });
        return false;
    };
    var pending = text.write(io, dir, name, .{ .permissions = private }) catch |e| {
        log.warn("{s}: {t}; unsaved changes not backed up", .{ name, e });
        return false;
    };
    defer pending.deinit(io);
    _ = pending.replace(io) catch |e| {
        log.warn("{s}: {t}; unsaved changes not backed up", .{ name, e });
        return false;
    };
    return true;
}

/// Most bytes of a backup read back.
// ponytail: past this a backup is left on disk, not restored.
pub const max_backup = 256 * 1024 * 1024;

/// The folder `root`'s backups folder in the state folder.
pub fn dirOf(buf: []u8, root: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "backups/{x:0>16}", .{std.hash.Wyhash.hash(0, root)}) catch unreachable;
}

fn nameOf(buf: []u8, root: []const u8, n: u32) []const u8 {
    var dir_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/{d}", .{ dirOf(&dir_buf, root), n }) catch unreachable;
}

/// Whether `o`'s unsaved text can be backed up: the session can name
/// it (an untitled file, or one at an absolute path).
fn backable(o: *const Files.Open) bool {
    return o.doc.isUntitled() or std.fs.path.isAbsolute(o.doc.path);
}

/// Whether `v`'s backups can be kept now.
fn able(v: *const View) bool {
    return v.options.hot_exit and v.recent_store != null and v.files != null and v.project.root.len > 0 and !v.session_held;
}

/// Each frame, before the session's `sync`: backups written that are
/// done taken in, those of files saved or closed dropped, and the
/// changed files' text backed up once it's been still for `delay_ms`.
pub fn tick(v: *View, f: *zui.Ui.Frame) !void {
    const b = &v.backups;
    if (b.job) |j| {
        if (!j.done.load(.acquire)) {
            f.redrawIn(50);
            return;
        }
        take(v);
    }
    if (!able(v)) {
        // Off: the session stops naming them, and they go.
        b.kept.clearRetainingCapacity();
        return;
    }
    drop(v);
    var sig: u64 = 0;
    var stale: usize = 0;
    for (v.files.?.list.items) |o| if (wanted(b, o)) |ops| {
        sig = std.hash.Wyhash.hash(sig, std.mem.asBytes(&.{ o.serial, ops }));
        stale += 1;
    };
    if (stale == 0) {
        b.seen = 0;
        return;
    }
    if (sig != b.seen) {
        b.seen = sig;
        b.changed_at = f.time_ms;
    }
    const due = b.changed_at + delay_ms;
    if (f.time_ms < due) {
        const wait: u32 = @intCast(@min(due - f.time_ms, delay_ms));
        f.redrawIn(wait);
        return;
    }
    b.job = try start(v, stale);
    b.job.?.thread = std.Thread.spawn(.{}, Job.run, .{b.job.?}) catch {
        b.job.?.run(); // no thread: written here
        take(v);
        return;
    };
    f.redrawIn(50);
}

/// `o`'s op count when its unsaved text isn't backed up as it is.
fn wanted(b: *const Backups, o: *Files.Open) ?usize {
    if (!backable(o) or !o.doc.modified()) return null;
    const ops = o.doc.editor.buffer.log.items.len;
    if (b.of(o.serial)) |k| if (k.ops == ops) return null;
    return ops;
}

/// Backups of files saved since, or closed, dropped: the next session
/// written doesn't name them, and `sweep` deletes them.
fn drop(v: *View) void {
    const b = &v.backups;
    const fs = v.files orelse return;
    var i: usize = 0;
    while (i < b.kept.items.len) {
        const o = fs.bySerial(b.kept.items[i].serial);
        // Saved since it was made (and edited again): older than the file.
        if (o == null or !o.?.doc.modified() or !std.meta.eql(o.?.doc.saved, b.kept.items[i].saved)) {
            _ = b.kept.swapRemove(i);
        } else i += 1;
    }
}

/// A job for the `stale` files `wanted` names, their text snapshots.
fn start(v: *View, stale: usize) !*Job {
    const b = &v.backups;
    const gpa = v.editor.gpa;
    const store = v.recent_store.?;
    const items = try gpa.alloc(Job.Item, stale);
    errdefer gpa.free(items);
    const j = try gpa.create(Job);
    j.* = .{ .gpa = gpa, .io = store.io, .dir = store.dir, .items = items };
    var at: usize = 0;
    for (v.files.?.list.items) |o| if (wanted(b, o)) |ops| {
        const n = if (b.of(o.serial)) |k| k.n else n: {
            b.next_n += 1;
            break :n b.next_n - 1;
        };
        const d = &o.doc;
        items[at] = .{
            .kept = .{ .serial = o.serial, .n = n, .ops = ops, .disk = if (d.isUntitled()) null else d.disk, .saved = d.saved },
            .text = d.editor.buffer.text.clone(),
        };
        items[at].name_len = nameOf(&items[at].name_buf, v.project.root, n).len;
        at += 1;
    };
    std.debug.assert(at == stale);
    return j;
}

/// The job's backups taken in, waiting for it: those written kept, the
/// job freed.
fn take(v: *View) void {
    const b = &v.backups;
    const j = b.job orelse return;
    b.job = null;
    if (j.thread) |t| t.join();
    j.thread = null;
    // One saved since its snapshot is taken out by the `drop` after.
    for (j.items) |*i| if (i.ok) {
        if (b.of(i.kept.serial)) |k| k.* = i.kept else b.kept.append(v.editor.gpa, i.kept) catch {};
    };
    b.rounds += 1;
    j.finish();
}

/// A tab restored from backup `n`: its backup kept as it is until it's
/// edited, so the session goes on naming it.
pub fn adopt(v: *View, o: *const Files.Open, n: u32) void {
    const b = &v.backups;
    if (b.of(o.serial) != null) return;
    b.kept.append(v.editor.gpa, .{
        .serial = o.serial,
        .n = n,
        .ops = o.doc.editor.buffer.log.items.len,
        .disk = if (o.doc.isUntitled()) null else o.doc.disk,
        .saved = o.doc.saved,
    }) catch {};
}

/// After the session's written: the backups it doesn't name deleted.
pub fn sweep(v: *View) void {
    // A job may have written a backup that isn't kept yet: later.
    if (v.backups.job != null) {
        v.backups.sweep_due = true;
        return;
    }
    v.backups.sweep_due = false;
    const store = v.recent_store orelse return;
    var dir_buf: [32]u8 = undefined;
    const name = dirOf(&dir_buf, v.project.root);
    if (v.backups.kept.items.len == 0) {
        store.dir.deleteTree(store.io, name) catch |e| log.warn("{s}: {t}; old backups left", .{ name, e });
        return;
    }
    var d = store.dir.openDir(store.io, name, .{ .iterate = true }) catch return;
    defer d.close(store.io);
    var it = d.iterate();
    while (it.next(store.io) catch return) |e| {
        const n = std.fmt.parseInt(u32, e.name, 10) catch null;
        const named = if (n) |x| for (v.backups.kept.items) |k| {
            if (k.n == x) break true;
        } else false else false;
        // A temporary file being written is the job's, not ours.
        if (!named and n != null) d.deleteFile(store.io, e.name) catch |er| log.warn("{s}/{s}: {t}; old backup left", .{ name, e.name, er });
    }
}

/// The folder's being left with its changes discarded: its backups no
/// longer kept, so the session about to be written names none and the
/// sweep after it deletes them.
pub fn discard(v: *View) void {
    take(v);
    v.backups.kept.clearRetainingCapacity();
    v.backups.sweep_due = true;
}

/// At a quit: every tab's unsaved text backed up as it is now and the
/// session written naming it, so the window can close without asking.
/// False when hot exit is off or something couldn't be kept: then the
/// dialog asks.
pub fn keep(v: *View, arena: std.mem.Allocator) !bool {
    if (!able(v)) return false;
    const fs = v.files.?;
    // A changed document that isn't a tab (none should be) can't be kept.
    for (try v.changedDocs(arena)) |d| {
        for (fs.list.items) |o| {
            if (&o.doc == d) break;
        } else return false;
    }
    const b = &v.backups;
    take(v);
    drop(v);
    var stale: usize = 0;
    for (fs.list.items) |o| {
        if (o.doc.modified() and !backable(o)) return false;
        if (wanted(b, o) != null) stale += 1;
    }
    if (stale > 0) {
        b.job = try start(v, stale);
        b.job.?.run();
        take(v);
    }
    // Every changed tab backed up as it is, else ask.
    for (fs.list.items) |o| if (wanted(b, o) != null) return false;
    // Written though this run wrote it last: another swala on the
    // folder may have written its own since.
    v.session_hash = null;
    if (!session.syncNow(v)) return false;
    // Every backup named: past `session.max_files` some aren't. A tab
    // in two groups names its backup twice.
    var s: session.Session = undefined;
    _ = session.current(v, &s);
    for (b.kept.items) |k| {
        for (s.items()) |t| {
            if (t.backup) |x| if (x.n == k.n) break;
        } else return false;
    }
    // This run's last `sync` leaves it as kept.
    v.session_held = true;
    return true;
}

const private: ?std.Io.File.Permissions = if (builtin.os.tag == .windows) null else .fromMode(0o600);
const private_dir: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

/// A tab kept with its unsaved text: the file opened (an untitled file
/// made, or for a file gone since) with that text in it. Null when the
/// backup can't be read: the file opens as it is on disk.
pub fn restore(v: *View, path: []const u8, b: session.Backup) !?*Files.Open {
    const store = v.recent_store orelse return null;
    const fs = v.files orelse return null;
    var name_buf: [48]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root, b.n);
    const gpa = v.editor.gpa;
    const text = store.dir.readFileAlloc(store.io, name, gpa, .limited(max_backup)) catch |e| {
        log.warn("{s}: {t}; its unsaved changes aren't restored", .{ name, e });
        return if (path.len == 0) null else fs.open(path) catch null;
    };
    defer gpa.free(text);
    const opened: ?*Files.Open = if (path.len == 0) null else fs.open(path) catch null;
    const o = opened orelse fs.untitled() catch return error.OutOfMemory;
    const d = &o.doc;
    try d.editor.run(Buffer.local, .{ .select_all = .{} });
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = text } });
    try d.editor.run(Buffer.local, .{ .select = .{ .tail = 0, .head = 0 } });
    if (path.len == 0) return o;
    // Fails closed (#637 review): unsaved text outside the folder may be a
    // language server's edit left for review; auto save waits for yours.
    if (!@import("recent.zig").inside(@import("view/file_menu.zig").realRootOf(v) orelse "", d.target)) o.auto_hold = true;
    const base = std.fs.path.basename(path);
    if (opened == null) {
        v.say(.warning, "{f} is gone since swala quit; its unsaved text is back in an untitled file.", .{std.unicode.fmtUtf8(base)});
    } else if (b.disk) |then| if (!std.meta.eql(then, d.disk)) {
        // Saving checks against the file as it was: refused, not overwritten.
        d.disk = then;
        v.say(.warning, "{f} changed on disk since swala quit; your unsaved changes are back over the old text, and saving won't overwrite the newer file.", .{std.unicode.fmtUtf8(base)});
    };
    return o;
}
