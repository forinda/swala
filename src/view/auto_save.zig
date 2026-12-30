// SPDX-License-Identifier: MIT

//! Auto save (#637), as VS Code's `files.autoSave` and Zed's `autosave`:
//! `save.auto` in config.json. `after_delay` saves a file once its text
//! has rested `save.auto_delay_ms` (each edit starts the wait over);
//! `on_focus_change` saves the file whose editor stops being the one
//! shown with the keys, and every file when the window loses the focus;
//! `on_window_change` only the latter. Untitled files are never saved
//! (that needs a name), nor a file deleted on disk (#567: only a save of
//! yours makes it again) or a language server's edit to a file outside
//! the folder (left for you to look at, `Files.Open.auto_hold`); a save refused (changed on disk since, no room)
//! is said as Ctrl+S says it and not tried again until the text moves.
// ponytail: the editor shown counts as focused; a panel or the explorer
// taking the keys doesn't save yet (the view has no single "keys left
// the text" event); per-language `save.auto` isn't read yet.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Files = @import("../files.zig").Files;

/// Each frame, before `View.was_focused` moves.
pub fn frame(v: *View, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    const fs = v.files orelse return;
    const now = f.time_ms;
    const mode = v.options.save_auto;
    const window_lost = v.was_focused and !f.focused;
    const shown: ?u64 = if (v.document) |d| for (fs.list.items) |o| {
        if (&o.doc == d) break o.serial;
    } else null else null;
    const left = v.auto_focus;
    v.auto_focus = shown;
    // Each file's rest timer follows its edits, whatever the mode, so a
    // switch to after_delay doesn't save at once.
    var next: ?i64 = null;
    for (fs.list.items) |o| {
        const ops = o.doc.editor.buffer.log.items.len;
        if (ops != o.auto_ops) {
            o.auto_ops = ops;
            o.auto_since_ms = now;
        }
        if (!o.doc.modified()) o.auto_hold = false; // saved by you
        if (mode == .off or !wants(o)) continue;
        const go = switch (mode) {
            .off => false,
            .after_delay => due: {
                const at = o.auto_since_ms + v.options.save_auto_delay_ms;
                if (now >= at) break :due true;
                next = if (next) |n| @min(n, at) else at;
                break :due false;
            },
            .on_focus_change => window_lost or (left != null and left.? == o.serial and shown != o.serial),
            .on_window_change => window_lost,
        };
        if (go) save(v, o);
    }
    if (next) |at| f.redrawIn(@intCast(@max(1, at - now)));
}

/// A file auto save may save now: named, with unsaved edits, not tried
/// at this text already, not the empty group's stand-in; not deleted on
/// disk (only a save of yours makes it again) nor held for your review
/// (`auto_hold`: a language server's edit outside the folder).
fn wants(o: *Files.Open) bool {
    if (o.stand_in or o.doc.isUntitled() or !o.doc.modified() or o.doc.deleted or o.auto_hold) return false;
    return o.auto_tried == null or o.auto_tried.? != o.auto_ops;
}

/// Saved as Ctrl+S saves it: formatted first when its language says so
/// and it's the file shown (#101); a refusal said once by `saveDoc`.
fn save(v: *View, o: *Files.Open) void {
    o.auto_tried = o.auto_ops;
    if (v.document == &o.doc and @import("formatting.zig").saveFormatted(v)) return;
    _ = v.saveDoc(&o.doc);
}
