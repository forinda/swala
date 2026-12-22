// SPDX-License-Identifier: MIT

//! Find references, rename and code actions (#261): the commands that
//! ask the shown file's language server, and what shows their answers.
//! References go to the bottom panel's References list (the problems
//! panel's second list); a rename asks for the new name in a prompt at
//! the symbol, its name selected; code actions show in a menu at the
//! caret, and the gutter's marker on the caret's line becomes a light
//! bulb that opens them where the server offers any
//! (https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_codeAction).

const std = @import("std");
const zui = @import("zui");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Editor = @import("../Editor.zig");
const Buffer = Editor.Buffer;
const Servers = @import("../lsp/Servers.zig");

const w = zui.widgets;

/// Asks where what's at the caret is used; the References list opens
/// once the server answers.
pub fn findReferences(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    if (!try sv.askReferences(doc, try caretOf(v))) v.sayServers(sv);
}

/// Asks what to rename at the caret; the prompt opens once known.
pub fn renameSymbol(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    if (!try sv.askRename(doc, try caretOf(v))) v.sayServers(sv);
}

/// Asks for the code actions over the first selection (the caret);
/// the menu opens once the server answers.
pub fn codeActions(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const sel = try v.editor.selectionsOf(Buffer.local);
    const r = sel.range(&v.editor.buffer, 0);
    if (!try sv.askCodeActions(doc, r[0], r[1])) v.sayServers(sv);
}

fn caretOf(v: *View) Editor.Error!usize {
    return (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
}

/// References come in: the panel shows them. Before the panel builds.
pub fn takeReferences(v: *View) void {
    const sv = v.servers orelse return;
    if (sv.refs.serial == v.refs_seen) return;
    v.refs_seen = sv.refs.serial;
    if (sv.refs.places.len > 0) v.problems.showReferences();
}

/// Where a reference chosen in the panel goes: its file shown, its
/// range selected; false when the file couldn't be opened.
pub fn openReference(v: *View, k: usize) !bool {
    const sv = v.servers orelse return false;
    if (k >= sv.refs.places.len) return false;
    const place = sv.refs.places[k];
    const here = if (v.files) |fs| (if (fs.find(place.path)) |o| v.document == &o.doc else false) else false;
    if (!here and !sv.regularFile(place.path)) {
        v.say(.warning, "{s} isn't a file; not opened.", .{std.fs.path.basename(place.path)});
        return false;
    }
    if (!here and !try v.openFile(place.path)) return false;
    const doc = v.document orelse return false;
    const at = Servers.offsetsOf(place, doc);
    try v.runLocal(.{ .select = .{ .tail = at[0], .head = at[1] } });
    return true;
}

/// At the caret (`caret`, on screen), each frame the text is drawn:
/// the rename prompt and the code actions' menu, when their answers
/// are in. `text_id`: where the keys go back.
pub fn popups(v: *View, f: *zui.Ui.Frame, caret: zui.DrawList.Rect, text_id: zui.Id) !void {
    const sv = v.servers orelse return;
    const doc = v.document orelse return;
    // A rename's range known: the prompt opens with its name, selected.
    if (sv.rename.serial != v.rename_seen) {
        v.rename_seen = sv.rename.serial;
        if (sv.rename.ready) |r| if (r.doc == doc) {
            v.rename_text.clearRetainingCapacity();
            try v.rename_text.appendSlice(v.editor.gpa, sv.rename.name());
            v.rename_open = true;
            v.rename_focus = true;
        };
    }
    if (v.rename_open) try renamePrompt(v, f, sv, caret, text_id);
    // Code actions in: their menu at the caret.
    if (sv.actions.serial != v.actions_seen) {
        v.actions_seen = sv.actions.serial;
        v.actions_open = sv.actions.doc == doc and sv.actions.list.len > 0;
    }
    if (v.actions_open) {
        const list = sv.actions.list;
        const items = try f.arena.alloc(w.MenuItem, list.len);
        for (list, items) |a, *it| it.* = .{ .label = a.title, .disabled = a.disabled != null };
        if (try w.popupMenu(f, text_id, caret, &v.actions_open, items, .{ .label = "Code Actions" })) |pick| {
            v.actions_open = false;
            try sv.chooseAction(f.arena, pick.item);
        }
    }
}

/// The new name's field in a popup below the symbol: Enter renames,
/// Escape or a press outside closes; the keys go back to the text.
fn renamePrompt(v: *View, f: *zui.Ui.Frame, sv: *Servers, caret: zui.DrawList.Rect, text_id: zui.Id) !void {
    const s = f.scale;
    const ch = w.controlHeight(f);
    const pad = @round(f.theme.spacing.sm * s);
    const width = @round(@min(f.width * 0.8, 320 * s));
    const label = "Rename to";
    const opts: w.FieldOptions = .{ .hint = "Enter renames everywhere it is used, Escape closes." };
    const fc = try w.fieldContent(f, label, try w.fixedContent(f, width - 2 * pad, ch), opts);
    const field_h = @ceil(fc.height(fc.ctx, width - 2 * pad));
    const anchor: zui.DrawList.Rect = .{ .x = caret.x, .y = caret.y + caret.h, .w = width, .h = 0 };
    var go = false;
    var closed_by_press = false;
    if (try w.beginPopup(f, @src(), &v.rename_open, anchor, width, field_h + 2 * pad, .{ .role = .dialog, .label = "Rename Symbol" })) |pop| {
        const r = pop.rect;
        _ = try f.interact(f.id(@src(), 0), .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad }, .{ .block = true, .trap = true });
        const fr = try w.beginField(f, @src(), .{ .x = r.x, .y = r.y, .w = r.w, .h = field_h }, label, opts);
        const field_id = f.id(field_src, 0);
        if (v.rename_focus) {
            f.focus(field_id);
            try w.textInputSelectAll(f, field_id);
            v.rename_focus = false;
        }
        const res = try w.textInput(f, field_src, fr.control, v.editor.gpa, &v.rename_text, .{});
        try fr.end();
        go = res.submitted;
        try pop.end();
    } else for (f.events) |e| {
        if (e == .pointer_button and e.pointer_button.pressed) closed_by_press = true;
    }
    if (go) {
        v.rename_open = false;
        const name = std.mem.trim(u8, v.rename_text.items, " \t");
        if (name.len > 0 and !try sv.renameTo(name)) v.sayServers(sv);
    }
    if (!v.rename_open and !closed_by_press) f.focus(text_id);
}

const field_src = fieldSrc();
fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}
