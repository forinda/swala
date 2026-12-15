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
// ponytail: backups are written at quit only: a crash loses what a
// quit would have kept (periodic backups come later), and the session
// written after the next run's first frame no longer names them (the
// next quit clears the folder).

const std = @import("std");
const builtin = @import("builtin");
const View = @import("view.zig").View;
const session = @import("session.zig");
const Files = @import("files.zig").Files;
const Buffer = @import("Editor.zig").Buffer;
const log = std.log.scoped(.swala);

/// Most bytes of a backup read back.
// ponytail: past this a backup is left on disk, not restored.
pub const max_backup = 256 * 1024 * 1024;

/// The folder `root`'s backups folder in the state folder.
pub fn dirOf(buf: []u8, root: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "backups/{x:0>16}", .{std.hash.Wyhash.hash(0, root)}) catch unreachable;
}

fn nameOf(buf: []u8, root: []const u8, n: u16) []const u8 {
    var dir_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/{d}", .{ dirOf(&dir_buf, root), n }) catch unreachable;
}

/// At a quit: every tab's unsaved text kept and the session written
/// naming it, so the window can close without asking. False when hot
/// exit is off or something couldn't be kept: then the dialog asks.
pub fn keep(v: *View, arena: std.mem.Allocator) !bool {
    if (!v.options.hot_exit) return false;
    const store = v.recent_store orelse return false;
    const fs = v.files orelse return false;
    if (v.project.root.len == 0 or v.session_held) return false;
    // A changed document that isn't a tab (none should be) can't be kept.
    for (try v.changedDocs(arena)) |d| {
        for (fs.list.items) |o| {
            if (&o.doc == d) break;
        } else return false;
    }
    var dir_buf: [32]u8 = undefined;
    const dir = dirOf(&dir_buf, v.project.root);
    // Last quit's backups go: this one's replace them.
    store.dir.deleteTree(store.io, dir) catch |e| {
        log.warn("{s}: {t}; unsaved changes not kept, asking instead", .{ dir, e });
        return false;
    };
    var s: session.Session = .{ .explorer = v.explorer.shown };
    var n: u16 = 0;
    // ponytail: the files kept in one editor group, the active one's
    // file shown; groups are kept by the session alone (#188), so a quit
    // with unsaved changes comes back as one group.
    for (fs.list.items) |o| {
        const d = &o.doc;
        const changed = d.modified();
        const untitled = d.isUntitled();
        if (untitled and !changed) continue;
        if (s.len == session.max_files or (!untitled and !std.fs.path.isAbsolute(d.path))) {
            if (changed) return false;
            continue;
        }
        var t: session.Tab = .{ .path = d.path };
        if (changed) {
            if (n == 0) _ = store.dir.createDirPathStatus(store.io, dir, private_dir) catch |e| {
                log.warn("{s}: {t}; unsaved changes not kept, asking instead", .{ dir, e });
                return false;
            };
            var name_buf: [48]u8 = undefined;
            const name = nameOf(&name_buf, v.project.root, n);
            var pending = d.editor.buffer.text.write(store.io, store.dir, name, .{ .permissions = private }) catch |e| {
                log.warn("{s}: {t}; unsaved changes not kept, asking instead", .{ name, e });
                return false;
            };
            defer pending.deinit(store.io);
            _ = pending.replace(store.io) catch |e| {
                log.warn("{s}: {t}; unsaved changes not kept, asking instead", .{ name, e });
                return false;
            };
            t.backup = .{ .n = n, .disk = if (untitled) null else d.disk };
            n += 1;
        }
        if (v.document == d) s.shown[0] = s.len;
        s.tabs[s.len] = t;
        s.len += 1;
    }
    var text_buf: [session.max_file]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text_buf);
    s.write(&w) catch return false;
    var sname_buf: [64]u8 = undefined;
    const sname = session.nameOf(&sname_buf, v.project.root);
    store.dir.createDirPath(store.io, "sessions") catch return false;
    session.write(store.dir, store.io, sname, w.buffered()) catch |e| {
        log.warn("{s}: {t}; unsaved changes not kept, asking instead", .{ sname, e });
        return false;
    };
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
