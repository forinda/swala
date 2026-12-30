// SPDX-License-Identifier: MIT

//! Saving and closing (#124, out of view.zig): save in place (refused
//! when the file changed on disk since), save an untitled document where
//! the window's save dialog says, the "Save Changes?" dialog before a
//! close with unsaved files, and what the view says about each. #636:
//! Save As for any file, Save All, Close Folder.

const std = @import("std");
const zui = @import("zui");
const Document = @import("../Document.zig");
const View = @import("../view.zig").View;
const log = std.log.scoped(.swala);

pub fn save(v: *View) void {
    // Formatted first when its language says so; saved once it is (#101).
    if (@import("formatting.zig").saveFormatted(v)) return;
    _ = v.saveNow();
}

/// Saves the document, if any; false (and logged) when that failed.
/// An untitled one isn't saved yet: the frame asks where, in the
/// save dialog (`saveAs`).
pub fn saveNow(v: *View) bool {
    return saveDoc(v, v.document orelse return true);
}

/// Saves `d`, shown or not (a format-on-save done after another file
/// was shown); false (and logged) when that failed.
pub fn saveDoc(v: *View, d: *Document) bool {
    // The empty group's stand-in (#411): nothing to save.
    if (@import("tabs.zig").emptyShown(v) and v.document == d) return true;
    if (d.isUntitled()) {
        v.save_wanted = true; // the window asks where
        return false;
    }
    d.save() catch |err| {
        switch (err) {
            error.ChangedOnDisk => {
                log.warn("{s} changed on disk since it was opened; not saved", .{d.path});
                // Said, with Reload and Compare (#567).
                if (v.files) |fs| for (fs.list.items) |o| if (&o.doc == d) @import("disk_watch.zig").sayChanged(v, o);
            },
            else => log.err("saving {s}: {t}", .{ d.path, err }),
        }
        return false;
    };
    // The repository's status read again (#168).
    v.scm.stale = true;
    // Its linters that run on save (#102).
    if (v.files) |fs| for (fs.list.items) |o| if (&o.doc == d) {
        @import("linting.zig").saved(v, o) catch {};
        break;
    };
    // A save that works closes what an earlier one said.
    if (v.notice.about_save) v.notice.revealed = false;
    return true;
}

/// Asks the desktop's save dialog where to save an untitled document
/// (`save_wanted`), and saves it where an answer (`Frame.chosen`)
/// says. Without a dialog, or when it fails, the window says so: the
/// text stays, never lost without a word.
// ponytail: the dialog's current folder is the desktop's choice, not
// the working folder.
pub fn saveAs(v: *View, f: *zui.Ui.Frame) !void {
    var again_buf: [96]u8 = undefined;
    const again = v.tryAgain(&again_buf);
    if (v.save_as) |asked| for (f.chosen) |c| if (c.id == asked.id) {
        v.save_as = null;
        switch (c.result) {
            .chosen => {
                v.saveTo(asked.doc, c.paths[0]);
                if (!v.close_after_save) try askSaveAllNext(v);
                // Saved for a close (#60): the next untitled file asked
                // about (#182); the window goes once nothing else is
                // left unsaved.
                if (v.close_after_save and !asked.doc.isUntitled()) {
                    if (v.closing_tab == null and try askNextUntitled(v)) continue;
                    if (v.closing_tab != null or (try v.changedDocs(f.arena)).len == 0) try v.finishClose(f);
                }
                v.close_after_save = false;
                callOff(v);
            },
            .cancelled => {
                v.close_after_save = false;
                callOff(v);
                try askSaveAllNext(v);
            },
            // zui says failed for an answer it can't take too: a
            // place that isn't a local folder.
            .failed => {
                v.close_after_save = false;
                callOff(v);
                v.sayAboutSave(.warning, "{s} isn't saved there: the file dialog failed, or chose a place that isn't a local folder. The text is still here; {s}.", .{ docName(asked.doc), again });
                try askSaveAllNext(v);
            },
        }
    };
    if (!v.save_wanted) return;
    v.save_wanted = false;
    const any = v.save_as_any;
    v.save_as_any = false;
    if (v.save_as != null) return; // one dialog at a time: it's up
    const d = v.document orelse return;
    if (!d.isUntitled() and !any) return;
    // A file's dialog starts at its folder and name (#636); an untitled
    // one's at the folder open.
    const folder = if (!d.isUntitled()) std.fs.path.dirname(d.target) orelse "" else v.project.root;
    const id = f.chooseFile(.save, .{
        .title = "Save As",
        .current_name = if (d.isUntitled()) "Untitled.txt" else std.fs.path.basename(d.path),
        .current_folder = if (std.fs.path.isAbsolute(folder)) folder else "",
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoPortal => {
            log.warn("not saved as: no file dialog", .{});
            v.sayAboutSave(.warning, "{s} isn't saved: this desktop has no file dialog to ask where" ++ @import("input.zig").portal_hint ++ ". The text is still here.", .{docName(d)});
            return;
        },
        error.InvalidOptions => {
            log.err("the save dialog refused swala's options", .{});
            v.sayAboutSave(.warning, "{s} isn't saved: the file dialog couldn't open. The text is still here; {s}.", .{ docName(d), again });
            return;
        },
    };
    v.save_as = .{ .id = id, .doc = d };
}

/// "Untitled", else the file's name.
fn docName(d: *const Document) []const u8 {
    return if (d.isUntitled()) "Untitled" else std.fs.path.basename(d.path);
}

/// Save As (#636): the save dialog for the file shown, whatever it is.
pub fn saveAsShown(v: *View) void {
    if (v.document == null or @import("tabs.zig").emptyShown(v)) return;
    v.save_as_any = true;
    v.save_wanted = true;
}

/// What Save All did (#636): the files saved, those refused and why,
/// and the untitled ones left for the person's save dialogs.
pub const SavedAll = struct {
    saved: usize = 0,
    not_saved: []const Refused = &.{},
    untitled: usize = 0,

    pub const Refused = struct { file: []const u8, why: []const u8 };
};

/// Saves every file with unsaved changes (#636): a refusal (changed on
/// disk, no room) said per file and the rest still saved, one notice
/// summing up. Untitled files are asked about one dialog at a time when
/// `ask` (the person's), else left and counted.
pub fn saveAll(v: *View, arena: std.mem.Allocator, ask: bool) error{OutOfMemory}!SavedAll {
    const docs = try v.changedDocs(arena);
    if (docs.len == 0) {
        v.say(.info, "Nothing to save: no file has unsaved changes.", .{});
        return .{};
    }
    var out: SavedAll = .{};
    var refused: std.ArrayList(SavedAll.Refused) = .empty;
    v.save_all_next.clearRetainingCapacity();
    for (docs) |d| {
        if (d.isUntitled()) {
            out.untitled += 1;
            if (ask) if (v.files) |fs| for (fs.list.items) |o| if (&o.doc == d) try v.save_all_next.append(v.editor.gpa, o.serial);
            continue;
        }
        d.save() catch |err| {
            log.info("save all: {f}: {t}", .{ std.unicode.fmtUtf8(d.path), err }); // said in the notice
            try refused.append(arena, .{ .file = std.fs.path.basename(d.path), .why = whyNot(err) });
            continue;
        };
        out.saved += 1;
        if (v.files) |fs| for (fs.list.items) |o| if (&o.doc == d) {
            @import("linting.zig").saved(v, o) catch {};
            break;
        };
    }
    out.not_saved = refused.items;
    if (out.saved > 0) v.scm.stale = true;
    // One notice: what was saved, then each refusal.
    var w: std.Io.Writer.Allocating = .init(arena);
    if (out.saved > 0) w.writer.print("Saved {d} file{s}.", .{ out.saved, if (out.saved == 1) "" else "s" }) catch return error.OutOfMemory;
    for (refused.items) |r| w.writer.print("{s}{f} isn't saved: {s}.", .{ if (w.written().len > 0) " " else "", std.unicode.fmtUtf8(r.file), r.why }) catch return error.OutOfMemory;
    if (out.untitled > 0 and !ask) w.writer.print("{s}{s} saved: {s}.", .{
        if (w.written().len > 0) " " else "",
        if (out.untitled == 1) "Untitled isn't" else "Untitled files aren't",
        if (out.untitled == 1) "it needs a name (Save As)" else "they need names (Save As)",
    }) catch return error.OutOfMemory;
    const text = w.written();
    if (text.len > 0) {
        if (refused.items.len > 0 or (out.untitled > 0 and !ask)) v.sayAboutSave(.warning, "{s}", .{text}) else v.say(.info, "{s}", .{text});
    }
    // The untitled ones (or the shown one with no files list), in turn.
    if (ask and out.untitled > 0) {
        if (v.files == null) v.save_wanted = true else try askSaveAllNext(v);
    }
    return out;
}

/// A save's refusal in words.
fn whyNot(err: anyerror) []const u8 {
    return switch (err) {
        error.ChangedOnDisk => "it changed on disk since it was opened",
        error.AccessDenied, error.PermissionDenied => "swala may not write there",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full",
        error.ReadOnlyFileSystem => "that disk is read-only",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

/// Save All's next untitled file shown and its save dialog asked for;
/// those closed or saved since passed over.
fn askSaveAllNext(v: *View) error{OutOfMemory}!void {
    const fs = v.files orelse return v.save_all_next.clearRetainingCapacity();
    while (v.save_all_next.items.len > 0) {
        const serial = v.save_all_next.orderedRemove(0);
        const o = fs.bySerial(serial) orelse continue;
        if (!o.doc.isUntitled() or !o.doc.modified()) continue;
        try v.showOpen(o);
        v.save_wanted = true;
        return;
    }
}

/// Close Folder (#636): asked of the frame, which closes the folder's
/// tabs through Save Changes? (`switchFolder` to none).
pub fn closeFolder(v: *View) void {
    v.close_folder_wanted = true;
}

/// Shows the next untitled file with changes and asks where to save it
/// (`save_wanted`); false when there's none.
fn askNextUntitled(v: *View) !bool {
    const fs = v.files orelse {
        const d = v.document orelse return false;
        if (!d.isUntitled() or !d.modified()) return false;
        v.save_wanted = true;
        return true;
    };
    for (fs.list.items) |o| if (o.doc.isUntitled() and o.doc.modified()) {
        try v.showOpen(o);
        v.save_wanted = true;
        return true;
    };
    return false;
}

/// Closes the window: this frame is its last.
pub fn close(v: *View, f: *zui.Ui.Frame) void {
    v.closing = true;
    f.closeWindow();
}

/// The documents with unsaved changes: the open files (those project
/// search opened too), and the one shown.
pub fn changedDocs(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]*Document {
    var out: std.ArrayList(*Document) = .empty;
    if (v.files) |fs| for (fs.list.items) |o| if (o.doc.modified()) try out.append(arena, &o.doc);
    if (v.document) |d| if (d.modified() and std.mem.indexOfScalar(*Document, out.items, d) == null) try out.append(arena, d);
    return out.items;
}

/// "a.txt, b.zig and 2 others have unsaved changes. ...".
pub fn changedSentence(arena: std.mem.Allocator, docs: []const *Document) error{OutOfMemory}![]const u8 {
    var names: [2][]const u8 = undefined;
    for (docs[0..@min(2, docs.len)], 0..) |d, i| names[i] = if (d.isUntitled()) "Untitled" else std.fs.path.basename(d.path);
    const who = switch (docs.len) {
        1 => names[0],
        2 => try std.fmt.allocPrint(arena, "{s} and {s}", .{ names[0], names[1] }),
        3 => try std.fmt.allocPrint(arena, "{s}, {s} and 1 other", .{ names[0], names[1] }),
        else => try std.fmt.allocPrint(arena, "{s}, {s} and {d} others", .{ names[0], names[1], docs.len - 2 }),
    };
    const has = if (docs.len == 1) "has" else "have";
    return std.fmt.allocPrint(arena, "{s} {s} unsaved changes. Closing without saving loses them.", .{ who, has });
}

/// What the Save Changes? dialog's close closes: the tab it asks about,
/// else the folder Open Folder leaves (its tabs, then the new one), else
/// the window.
pub fn finishClose(v: *View, f: *zui.Ui.Frame) !void {
    if (v.closing_tab) |o| {
        v.closing_tab = null;
        try v.closeTabNow(o);
    } else if (v.closing_folder) |path| {
        v.closing_folder = null;
        defer v.editor.gpa.free(path);
        try switchFolderNow(v, f, path);
    } else v.close(f);
}

/// What a close waits on (a tab, a folder), called off: the window
/// stays as it is.
pub fn callOff(v: *View) void {
    v.closing_tab = null;
    if (v.closing_folder) |p| v.editor.gpa.free(p);
    v.closing_folder = null;
}

/// Makes the folder `path` the project (Open Folder, #136): the old
/// folder's tabs close first, the Save Changes? dialog asking about
/// unsaved ones (Cancel keeps all as it was).
pub fn switchFolder(v: *View, f: *zui.Ui.Frame, path: []const u8) !void {
    if ((try v.changedDocs(f.arena)).len == 0) return switchFolderNow(v, f, path);
    const owned = try v.editor.gpa.dupe(u8, path);
    callOff(v);
    v.closing_folder = owned;
    v.close_dialog = true;
}

/// Closes every tab, whatever its changes (an untitled file left), and
/// makes `path` the project.
fn switchFolderNow(v: *View, f: *zui.Ui.Frame, path: []const u8) !void {
    // Still a folder (a recent one may be a file now): else nothing
    // changes (#182). None: Close Folder's (#636).
    if (path.len > 0) if (v.files) |fs| {
        var dir = std.Io.Dir.cwd().openDir(fs.io, path, .{}) catch |e| {
            v.say(.warning, "{f} can't be opened as a folder ({t}); this folder stays open.", .{ std.unicode.fmtUtf8(std.fs.path.basename(path)), e });
            return;
        };
        dir.close(fs.io);
    };
    // The departing folder's session as it is now: a file just saved
    // from Untitled on the way out included (#182); changes left were
    // discarded, so their backups go (#330).
    // Not written: the old session still names them, so they'd come
    // back with the folder; it stays open instead.
    const session = @import("../session.zig");
    @import("../hot_exit.zig").discard(v);
    if (!session.syncNow(v) and session.keeps(v)) {
        v.say(.warning, "This folder's session can't be saved, so the changes discarded would come back with it; it stays open. The log says why.", .{});
        return;
    }
    if (v.files) |fs| {
        // One editor group again, holding every file (#188).
        try @import("groups.zig").joinAll(v);
        try @import("tabs.zig").adopt(v);
        const old = try f.arena.dupe(*@import("../files.zig").Files.Open, fs.list.items);
        for (old) |o| try v.closeTabNow(o);
    }
    try v.setProject(f.sources, path);
    if (path.len == 0) {
        // No folder (#636): none brought back at the next start.
        v.recent.close();
        if (v.recent_store) |st| v.recent.save(st.io, st.dir);
        return v.showWelcome();
    }
    if (!try @import("../session.zig").restore(v)) try v.showWelcome();
}

/// The "Save Changes?" dialog (GNOME Text Editor's, Kate's): Cancel
/// (or Escape) keeps the window, Discard closes it, Save saves every
/// changed document (an untitled one through the save dialog) and
/// then closes. A save that fails says why and keeps the window.
/// Asked by a tab's close (`closing_tab`), it is about that file alone
/// and closes its tab, never the window.
pub fn saveChangesDialog(v: *View, f: *zui.Ui.Frame) !void {
    if (!v.close_dialog) {
        // Save chose the save dialog for an untitled tab: its close
        // waits for the answer (`saveAs`), which ends it either way.
        if (!v.close_after_save) callOff(v);
        return;
    }
    const docs = if (v.closing_tab) |o|
        (if (o.doc.modified()) try f.arena.dupe(*Document, &.{&o.doc}) else &.{})
    else
        try v.changedDocs(f.arena);
    if (docs.len == 0) { // saved meanwhile (Ctrl+S under it)
        v.close_dialog = false;
        callOff(v);
        return;
    }
    const s = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const pad = @round(f.theme.spacing.lg * s);
    const w = @min(f.width, 420 * s);
    const text_h = 2 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const dlg = try zui.widgets.beginDialog(f, @src(), &v.close_dialog, w, h, .{ .title = "Save Changes?" }) orelse return;
    const r = dlg.rect;
    // A window cut short (120 px at least) cuts the text, never
    // the buttons.
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, try changedSentence(f.arena, docs), .{ .wrap = true });
    const bw = @min(100 * s, @max(0, (r.w - 2 * gap) / 3));
    const y = r.y + r.h - ctrl;
    var x = r.x + r.w - 3 * bw - 2 * gap;
    var cancel = false;
    var discard = false;
    var save_all = false;
    cancel = try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    x += bw + gap;
    // Destructive: a primary button in the theme's error color, as
    // zui's widgets example draws one (red text on the hover gray
    // would fall under 4.5:1).
    discard = try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = bw, .h = ctrl }, "Discard", .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } });
    x += bw + gap;
    save_all = try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = bw, .h = ctrl }, "Save", .{ .kind = .primary });
    // Closed before the dialog's `end`, which then gives the focus back to
    // where it was (the text, the find field).
    if (cancel or discard or save_all) v.close_dialog = false;
    try dlg.end();
    // Dismissed without Save (Cancel, Escape): a close waiting for an
    // earlier Save's save dialog is called off too.
    if (!v.close_dialog and !save_all and !discard) {
        v.close_after_save = false;
        callOff(v);
    }
    if (discard) try v.finishClose(f);
    if (save_all) {
        var untitled = false;
        for (docs) |d| {
            if (d.isUntitled()) {
                untitled = true;
                continue;
            }
            d.save() catch |err| {
                log.warn("saving {f} before closing: {t}", .{ std.unicode.fmtUtf8(d.path), err });
                const why = switch (err) {
                    error.ChangedOnDisk => "it changed on disk since it was opened",
                    else => @errorName(err),
                };
                v.sayAboutSave(.@"error", "{f} isn't saved: {s}. The window stays open.", .{ std.unicode.fmtUtf8(std.fs.path.basename(d.path)), why });
                return;
            };
        }
        if (untitled) {
            // A tab's close asks about that tab alone (shown by
            // `closeTab`); a folder's or the window's, each in turn.
            if (v.closing_tab != null) v.save_wanted = true else _ = try askNextUntitled(v); // `saveAs`, this frame
            v.close_after_save = true;
        } else try v.finishClose(f);
    }
}

/// "press Ctrl+S to try again", with the key bound to save.
pub fn tryAgain(v: *const View, buf: []u8) []const u8 {
    var key_buf: [64]u8 = undefined;
    const msg = if (v.keymap.shortcut(&key_buf, "save")) |k|
        std.fmt.bufPrint(buf, "press {s} to try again", .{k})
    else
        std.fmt.bufPrint(buf, "run save from the command palette to try again", .{});
    return msg catch "save to try again";
}

/// `say`, for a save: a later save that works closes it.
pub fn sayAboutSave(v: *View, severity: zui.widgets.Severity, comptime fmt: []const u8, args: anytype) void {
    const was = v.notice.serial;
    v.say(severity, fmt, args);
    // Refused (a download's Try Again shows): not this one's (#606 review).
    if (v.notice.serial != was) v.notice.about_save = true;
}

/// Saves `doc` as `path` (the save dialog's answer, absolute). A file
/// open in another document is refused: two documents would edit
/// one file. A failure is said in the window, the text kept.
pub fn saveTo(v: *View, doc: *Document, path: []const u8) void {
    var again_buf: [96]u8 = undefined;
    const again = v.tryAgain(&again_buf);
    const name = std.unicode.fmtUtf8(std.fs.path.basename(path));
    if (v.files) |fs| if (fs.find(path)) |o| if (&o.doc != doc) {
        v.sayAboutSave(.@"error", "Not saved as {f}: that file is open in swala already. The text is still here; save it under another name.", .{name});
        return;
    };
    // Its breakpoints (#324) go with it.
    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old: ?[]const u8 = if (doc.isUntitled() or doc.target.len > old_buf.len) null else old_buf[0..doc.target.len];
    if (old) |o| @memcpy(@constCast(o), doc.target);
    // Its server told it's gone; the file under its new name opened
    // anew (#636, as a rename).
    if (old != null) if (v.servers) |sv| sv.forget(doc);
    doc.saveAs(path) catch |e| {
        log.warn("saving as {f}: {t}", .{ std.unicode.fmtUtf8(path), e });
        const why = switch (e) {
            error.AccessDenied, error.PermissionDenied => "swala may not write there",
            error.NoSpaceLeft, error.DiskQuota => "the disk is full",
            error.ReadOnlyFileSystem => "that disk is read-only",
            error.FileNotFound, error.NotDir => "that folder isn't there",
            error.OutOfMemory => "out of memory",
            else => @errorName(e),
        };
        v.sayAboutSave(.@"error", "Not saved as {f}: {s}. The text is still here; {s}.", .{ name, why, again });
        return;
    };
    if (v.files) |fs| @import("../files.zig").refreshComments(fs, doc);
    if (old) |o| v.breakpoints.rename(o, doc.target) catch v.say(.warning, "Saved as {s}, but its breakpoints stayed with {s}: out of memory", .{ std.fs.path.basename(doc.target), std.fs.path.basename(o) });
    if (old != null) v.noteRecent(.file, doc.path);
    if (v.notice.about_save) v.notice.revealed = false;
    // A stand-in saved (an agent typed in it): a file now, a tab.
    if (v.files) |fs| for (fs.list.items) |o| if (&o.doc == doc) {
        o.stand_in = false;
    };
    // A new file: in the explorer (#147). Out of memory, it shows at the
    // next refresh.
    v.explorer.refresh(v.editor.gpa, if (v.project.background) |bg| bg.io else null, v.project.root) catch {};
}
