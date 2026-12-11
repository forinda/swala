// SPDX-License-Identifier: MIT

//! swala's view of a file: the text with line numbers, scrolled both ways,
//! drawing only the visible lines and columns (`lines.zig`). It draws an
//! `Editor` and edits through it: keys and typed text become commands,
//! clicks place carets and drags select.

const std = @import("std");
const zui = @import("zui");
const lines = @import("lines.zig");
const Rope = @import("rope.zig").Rope;
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const Document = @import("Document.zig");
const keymap = @import("keymap.zig");
const menu_bar = @import("menu_bar.zig");
const Keymap = keymap.Keymap;
const syntax = @import("syntax/tree_sitter.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");
const config = @import("config.zig");
const FindBar = @import("find_bar.zig").FindBar;
const commands = @import("commands.zig");
const ProjectPanel = @import("project_panel.zig").ProjectPanel;
const problems_panel = @import("problems_panel.zig");
const Servers = @import("lsp/Servers.zig");
const Prompt = @import("prompt.zig").Prompt;
const PromptKind = @import("prompt.zig").Kind;

/// The palette's place in the source, for its ID.
const palette_src = paletteSrc();

fn paletteSrc() std.builtin.SourceLocation {
    return @src();
}
const find = @import("find.zig");
const log = std.log.scoped(.swala);

/// Text size in logical pixels.
pub const font_size = 14;

/// How long the carets blink after the last input before they hold
/// still (ms), as GTK's `gtk-cursor-blink-timeout`.
const blink_timeout_ms = 10_000;

pub const View = struct {
    /// Fallback chain, primary first; line metrics come from the primary.
    faces: []const zui.text.Face,
    editor: *Editor,
    /// The file `editor` edits, if any: Ctrl+S saves it, and the window
    /// title names it (with `●` when modified).
    document: ?*Document = null,
    lines: lines.Lines,
    /// What keys do: `Keymap.default` to start with.
    keymap: Keymap,
    /// Settings that change while swala runs (`set_option`, config.json).
    options: config.Options = .{},
    /// Find and replace, above the text (Ctrl+F, Ctrl+H).
    find_bar: FindBar = .{},
    /// The command palette (Ctrl+Shift+P): shown, and what's typed in it.
    palette_open: bool = false,
    /// `open_settings` ran: the app opens the settings window (main.zig).
    settings_asked: bool = false,
    palette_query: std.ArrayList(u8) = .empty,
    /// What had the focus when the palette opened.
    palette_return: zui.Id = .none,
    /// Asks a selection command for its pattern (prompt.zig).
    prompt: Prompt = .{},
    /// What selection commands did, or why they refused, for a moment
    /// over the bottom right corner (announced: `status` nodes).
    toasts: zui.widgets.Toasts = .{},
    /// Project search, below the text (Ctrl+Shift+F).
    project: ProjectPanel = .{},
    /// Syntax colors raised for high contrast (`contrasted`), for this
    /// background and theme.
    contrast_cache: std.AutoHashMapUnmanaged(@import("theme.zig").Style, zui.Color) = .empty,
    contrast_bg: zui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    contrast_theme: ?*const @import("theme.zig").Theme = null,
    /// The files open (main's): searched as buffers, and where a
    /// project replace makes its edits. Null: only `document`.
    files: ?*@import("files.zig").Files = null,
    /// Opens another file (a project search result): true when it's
    /// open, in this view's editor. Unset, only the file shown opens.
    open_file: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque, path: []const u8) bool } = null,
    /// Syntax highlighting, when the text's language is known: the
    /// highlights drawn and the worker parsing the text. Plain otherwise.
    syntax: ?Syntax = null,
    /// Columns of the widest line, for the horizontal scroll range: of
    /// the whole text when it is small enough to measure, otherwise of
    /// the lines shown so far (the range grows as wider lines show).
    // ponytail: columns × the width of "0" is right for monospace text;
    // wide characters from fallback fonts (CJK, emoji) are wider, so the
    // end of such lines can be out of reach, and carets and clicks on
    // them are off. Text layout (E4) will measure lines.
    widest: usize,
    /// Modifiers held, followed through key events: clicks need them
    /// (Alt adds a cursor, Shift extends).
    mods: zui.Mods = .{},
    /// What an input method is composing, shown at the first caret.
    preedit: zui.Event.Preedit = .{},
    /// A paste is waiting for another app's text (read in the background):
    /// it goes in at the caret when the `paste` event says it is there.
    // ponytail: also set when there was nothing to paste at all; a
    // later paste event (only Ctrl+V starts reads) then pastes.
    paste_wanted: bool = false,
    /// Where the selection being dragged started, while the left button
    /// is held on the text.
    // ponytail: an offset, not an anchor: an edit during a drag (another
    // author's) shifts what it points at.
    drag_from: ?usize = null,
    /// A caret, put by a click at the trailing edge of the
    /// cluster before it (`zui.text.hit.Place.trailing`): where the direction
    /// changes, one offset has two places on screen, and the caret shows
    /// on the edge clicked. Dropped by the next command, or an edit.
    trailing: ?struct { at: usize, ops: usize } = null,
    /// The first caret's column, kept until the caret or the text changes
    /// (finding it reads the line up to the caret).
    caret_column: ?struct { at: usize, ops: usize, column: usize } = null,
    /// Where text was last drawn: clicks of the next frame are placed
    /// with it (and tests aim with it).
    geometry: Geometry = .{},
    /// Where each line drawn last frame starts, from line `rows_first`:
    /// before lines are counted, line starts are estimates, so clicks
    /// must find the line drawn under them here, not estimate again.
    // ponytail: up to `max_rows` rows (a 4K screen at 14 px has ~110);
    // rows below fall back to estimates.
    rows: [max_rows]usize = undefined,
    rows_first: usize = 0,
    rows_len: usize = 0,
    /// The buffer's log length when `rows` were found: edits since (made
    /// earlier in the frame a click comes in) move them.
    rows_ops: usize = 0,
    /// Places reached on long lines, so the next frame (or caret column)
    /// walks on from near where the view is, not from the line's start.
    /// Dropped when the text changes.
    marks: [max_marks]Mark = undefined,
    marks_len: usize = 0,
    /// The next slot `remember` overwrites once `marks` is full.
    marks_next: usize = 0,
    marks_ops: usize = 0,
    /// Bytes walked over to reach columns, all told (tests check a step
    /// adds little).
    walked: usize = 0,
    /// A message in the window (`say`), in an info bar above the text.
    notice: Notice = .{},
    /// Frames built: a notice said before the first shows from the
    /// second, so screen readers hear it come (no events for the first).
    frames_built: usize = 0,
    /// When the carets' blink started (`Frame.time_ms`): input, or a
    /// caret moved or added, starts it over (`caretOn`).
    blink_from: ?i64 = null,
    /// The carets as last drawn (a hash), to see them move.
    blink_carets: u64 = 0,
    /// The save dialog asked for an untitled document: its id and the
    /// document, until a frame's `chosen` answers it.
    save_as: ?SaveAs = null,
    /// A save of an untitled document was asked for (Ctrl+S, the
    /// palette, `swala --remote save`): the frame asks where.
    save_wanted: bool = false,
    /// The window was asked to close with changes unsaved: the "Save
    /// Changes?" dialog shows (#60).
    close_dialog: bool = false,
    /// Save in that dialog is waiting for an untitled document's save
    /// dialog: the window closes once it's saved.
    close_after_save: bool = false,
    /// The view closed the window (`Frame.closeWindow`): this frame is
    /// its last.
    closing: bool = false,
    /// The decoration tooltip built last frame (its key), kept while its
    /// span shows so the pointer can move onto it.
    tip_key: u64 = 0,
    /// The language servers (main's), if any: definitions, hovers, and
    /// what they say (#46).
    servers: ?*Servers = null,
    /// The problems panel (Ctrl+Shift+M), below the text.
    problems: problems_panel.ProblemsPanel = .{},
    /// Where the pointer last moved to, since when (frame clock), and
    /// whether it still rests there (a key or text ends the rest until
    /// it moves again): past `hover_rest_ms` a language server is asked
    /// about the character under it.
    rest_point: ?zui.Event.Point = null,
    rest_since: i64 = 0,
    resting: bool = false,
    /// The language server's tooltip shown last, kept while the pointer
    /// is off its row (on the tooltip, WCAG 1.4.13; zui hides it once
    /// the pointer leaves both).
    hover_tip: ?struct { rect: zui.DrawList.Rect, key: u64 } = null,
    /// The `show_hover` popup's text (its id), and whether a second
    /// Ctrl+K Ctrl+I asked for the keys to go into it.
    hover_label: zui.Id = .none,
    hover_focus: bool = false,

    pub const SaveAs = struct { id: u32, doc: *Document };

    /// The pointer rests this long on the text before a language server
    /// is asked about what's under it.
    pub const hover_rest_ms = 500;

    /// What `say` shows.
    pub const Notice = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,
        severity: zui.widgets.Severity = .info,
        revealed: bool = false,
        /// Counts the notices said: each a bar of its own, so a new
        /// message is announced (its node appears) even while one shows.
        serial: u64 = 0,
        /// About a save that failed: a save that works closes it.
        about_save: bool = false,

        pub fn text(n: *const Notice) []const u8 {
            return n.buf[0..n.len];
        }
    };

    /// Highlighting for the view (`syntax`): both outlive it.
    /// The view's highlights; `background` parses for them (null when
    /// the language is colored by its lexer).
    pub const Syntax = struct { highlights: *highlight.Highlights, background: ?*Background };

    const max_rows = 512;
    /// A view mark and a caret (or click) mark for every row shown.
    const max_marks = 2 * max_rows;
    /// Lines shorter than this are walked from their start: no mark.
    const mark_after = 4096;
    /// Lines with right-to-left text up to this long (bytes) are laid
    /// out whole (`Laid`); longer ones go by column.
    // ponytail: past it, right-to-left text is drawn in visual order per
    // tab segment but carets, selections and clicks go by logical
    // column; laying out only the part in view (from a mark) would lift
    // the limit.
    const max_laid = mark_after;

    /// Column `col` of the line starting at `start` begins `at` bytes in,
    /// at a cluster boundary. A line keeps one of each kind: where the
    /// view's left edge is, and where the caret or a click was, so one
    /// doesn't push out the other.
    const Mark = struct { start: usize, col: usize, at: usize, kind: Kind = .view };
    const Kind = enum { view, point };

    pub const Geometry = struct {
        /// x of column 0 and y of line 0's top, scrolled (pixels). y is
        /// f64: line 0 is far above the view in a file of millions of
        /// lines, and f32 is exact only to 16M; a row's y relative to the
        /// view is small again.
        // ponytail: x stays f32: scrolled past 16M pixels (some 2M
        // columns), text is drawn and hit a few pixels off; x relative to
        // the view, as for y, would fix it.
        text_x: f32 = 0,
        line0_y: f64 = 0,
        column_w: f32 = 0,
        line_h: f32 = 0,
        /// The scale these pixels are in.
        scale: f32 = 1,
    };

    /// Texts up to this size are measured whole for `widest`.
    const measured = 64 << 20;

    pub fn init(gpa: std.mem.Allocator, faces: []const zui.text.Face, editor: *Editor) !View {
        const text = &editor.buffer.text;
        const widest = if (text.len() <= measured) try lines.widest(gpa, text) else 0;
        return .{ .faces = faces, .editor = editor, .lines = .init(text), .keymap = try .default(gpa), .widest = widest };
    }

    /// Shows `editor` (`document` its file, `syntax` its colors) in
    /// place of the one shown: what was cached for the old text goes;
    /// the keys, options and panels stay.
    pub fn show(v: *View, editor: *Editor, document: ?*Document, colors: ?Syntax) !void {
        const text = &editor.buffer.text;
        v.widest = if (text.len() <= measured) try lines.widest(editor.gpa, text) else 0;
        v.editor = editor;
        v.document = document;
        v.syntax = colors;
        if (document) |d| if (d.marked_binary)
            v.say(.warning, "{f} is marked binary in .gitattributes: editing it may damage it.", .{std.unicode.fmtUtf8(std.fs.path.basename(d.path))});
        v.lines = .init(text);
        v.preedit = .{};
        v.drag_from = null;
        v.trailing = null;
        v.caret_column = null;
        v.rows_len = 0;
        v.rows_ops = 0;
        v.marks_len = 0;
        v.marks_ops = 0;
        v.walked = 0;
        // A Ctrl+V still being read was for the editor shown before.
        v.paste_wanted = false;
        // An open find bar's query applies to this editor too.
        v.find_bar.refind = true;
    }

    /// Says `fmt` in the window (an info bar above the text, read by
    /// screen readers: a status for `.info`, an alert for warnings and
    /// errors) until it's closed or another replaces it.
    pub fn say(v: *View, severity: zui.widgets.Severity, comptime fmt: []const u8, args: anytype) void {
        const n = &v.notice;
        var w: std.Io.Writer = .fixed(&n.buf);
        w.print(fmt, args) catch {}; // cut short: what fits
        var len = w.buffered().len;
        // Not in the middle of a character.
        while (len > 0 and !std.unicode.utf8ValidateSlice(n.buf[0..len])) len -= 1;
        n.len = len;
        n.severity = severity;
        n.revealed = true;
        n.serial +%= 1;
        n.about_save = false;
    }

    /// Asks the language server where what's at the caret is defined;
    /// the answer opens it (`takeFromServers`). Says so when no server
    /// can.
    pub fn goToDefinition(v: *View) Editor.Error!void {
        const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
        const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
        const caret = (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
        if (!try sv.askDefinition(doc, caret)) v.sayServers(sv);
    }

    /// Asks the language server about what's at the caret; its answer
    /// shows in a popup there.
    pub fn showHover(v: *View) Editor.Error!void {
        const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
        const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
        const caret = (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
        // Open there already: the keys go into it (to select, to copy).
        if (sv.hover.popup and sv.hoverAt(doc, caret) != null) {
            v.hover_focus = true;
            return;
        }
        if (!try sv.askHover(doc, caret, true)) v.sayServers(sv);
    }

    pub fn toggleProblems(v: *View) Editor.Error!void {
        v.problems.toggle();
    }

    /// Asks for the settings window: the app opens it (or keeps the one
    /// open) once the frame is built.
    pub fn openSettings(v: *View) Editor.Error!void {
        v.settings_asked = true;
    }

    fn hoverOpen(v: *const View) bool {
        return if (v.servers) |sv| sv.hover.popup else false;
    }

    /// The pointer resting on the text past `hover_rest_ms` asks the
    /// language server about what's under it; its answer's first line
    /// shows as a tooltip by what it's about while the pointer stays on
    /// it, or on the tooltip.
    // ponytail: one line (zui's tooltip: forinda/z-ui#626); the whole
    // text is `show_hover`'s. The rest is timed here, not by zui's
    // tooltip (its text comes later: forinda/z-ui#634).
    fn hoverTip(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, text_view: zui.DrawList.Rect) !void {
        for (f.events) |e| switch (e) {
            .key, .text => v.resting = false,
            else => {},
        };
        const p = f.pointer orelse {
            v.rest_point = null;
            v.hover_tip = null;
            return;
        };
        if (v.rest_point == null or v.rest_point.?.x != p.x or v.rest_point.?.y != p.y) {
            v.rest_point = p;
            v.rest_since = f.time_ms;
            v.resting = true;
        }
        if (p.x < text_view.x or p.x >= text_view.x + text_view.w or p.y < text_view.y or p.y >= text_view.y + text_view.h) {
            v.hover_tip = null;
            return;
        }
        const g = v.geometry;
        const text = &v.editor.buffer.text;
        const row = @floor((@as(f64, p.y) - g.line0_y) / g.line_h);
        const row_y: f32 = @floatCast(g.line0_y + row * g.line_h);
        // The character under the pointer (not the caret place nearest
        // it): half a column to the left, rounded; none past the line's
        // end or below the last line.
        const at = (try v.offsetAt(f, .{ .x = p.x - g.column_w / 2, .y = p.y })).at;
        const ls = text.lineStartAt(at);
        const le = text.lineEndAt(at);
        const on_row = if (text.lineOf(at)) |l| @as(f64, @floatFromInt(l)) == row else true;
        const x_of = struct {
            fn x(vv: *View, o: usize) f32 {
                return vv.geometry.text_x + @as(f32, @floatFromInt(vv.columnOf(undefined, o) catch 0)) * vv.geometry.column_w;
            }
        }.x;
        const on_glyph = on_row and at < le and p.x < x_of(v, at) + 2 * g.column_w;
        const under = if (on_glyph) sv.hoverAt(doc, at) else null;
        if (under) |h| {
            // By what it's about, on this row.
            const a = @max(h.start, ls);
            const b = @min(@max(h.end, a + 1), le);
            const x0 = x_of(v, a);
            const rect: zui.DrawList.Rect = .{ .x = x0, .y = row_y, .w = @max(g.column_w, x_of(v, b) - x0), .h = g.line_h };
            v.hover_tip = if (clipTo(rect, text_view)) |r| .{ .rect = r, .key = @as(u64, h.start) *% 31 +% h.at } else null;
        } else if (v.hover_tip) |t| {
            // Off the row the last one showed on (on the tooltip): kept
            // while that answer stands.
            const h = sv.hoverAt(doc, sv.hover.at);
            if ((p.y >= t.rect.y and p.y < t.rect.y + t.rect.h) or h == null or @as(u64, h.?.start) *% 31 +% h.?.at != t.key) v.hover_tip = null;
        }
        if (v.hover_tip) |t| {
            const h = sv.hoverAt(doc, sv.hover.at).?;
            const first = firstTextLine(h.text.?);
            const said = if (first.len > 120 or first.len < h.text.?.len) try std.mem.concat(f.arena, u8, &.{ cutText(first, 120), "…" }) else first;
            try zui.widgets.tooltip(f, @src(), t.rect, said, .{ .widget = .none, .key = t.key, .delay_ms = 0 });
            return;
        }
        // Not while `show_hover` waits or shows.
        if (!on_glyph or !v.resting or sv.hover.popup or (sv.hover.keyboard and sv.hover.text == null and sv.hover.id != null)) return;
        const rested = f.time_ms - v.rest_since;
        if (rested < hover_rest_ms) {
            const left: u32 = @intCast(hover_rest_ms - rested);
            f.redraw_in = @min(f.redraw_in orelse left, left);
            return;
        }
        v.resting = false; // asked once per rest
        _ = try sv.askHover(doc, at, false);
    }

    /// What the servers have to say, in the window.
    fn sayServers(v: *View, sv: *Servers) void {
        const n = sv.notice orelse return;
        sv.notice = null;
        v.say(n.severity, "{s}", .{n.text});
    }

    /// What the servers sent since the last frame for the view: what
    /// they have to say, and a definition to open; true when the
    /// selection moved. A definition that comes once the focus left
    /// the text (`text`) is said, not gone to (WCAG 3.2.1).
    fn takeFromServers(v: *View, f: *zui.Ui.Frame, text: zui.Id) !bool {
        const sv = v.servers orelse return false;
        v.sayServers(sv);
        const j = sv.jump orelse return false;
        sv.jump = null;
        if (f.input) |in| if (in.focused != .none and in.focused != text) {
            v.say(.info, "The definition came after the focus moved on; press F12 again to go there.", .{});
            return false;
        };
        const path = j.buf[0..j.path.len];
        const here = if (v.files) |fs|
            (if (fs.find(path)) |o| v.document == &o.doc else false)
        else if (v.document) |d| std.mem.eql(u8, d.target, path) else false;
        return v.openAt(path, here, j.start, j.end);
    }

    pub fn deinit(v: *View) void {
        v.contrast_cache.deinit(v.editor.gpa);
        v.keymap.deinit();
        v.find_bar.deinit(v.editor.gpa);
        v.palette_query.deinit(v.editor.gpa);
        v.project.deinit(v.editor.gpa);
        v.prompt.deinit(v.editor.gpa);
    }

    /// Does what a key bound to `a` asks (key `k`); true when the
    /// selection moved.
    /// `ei`: the key's event.
    fn act(v: *View, f: *zui.Ui.Frame, a: keymap.Action, k: zui.Event.Key, ei: usize) !bool {
        switch (a) {
            .command => |bound| {
                // A line break bound to a key is the document's (#17).
                var cmd = bound;
                if (cmd == .insert and std.mem.eql(u8, cmd.insert.text, "\n")) if (v.document) |d| {
                    cmd.insert.text = d.eol.text();
                };
                // A selection command with no pattern asks for one; what's
                // typed after the shortcut goes to its field.
                if (PromptKind.of(cmd)) |kind| {
                    if (k.repeat) return false;
                    v.palette_open = false;
                    v.prompt.show(kind);
                    // The chord's last key types its letter right after:
                    // not the field's.
                    const own_text = !k.mods.ctrl and !k.mods.alt and !k.mods.super and ei + 1 < f.events.len and f.events[ei + 1] == .text;
                    f.focusAfter(Prompt.fieldId(f), if (own_text) ei + 1 else ei);
                    try zui.widgets.textInputSelectAll(f, Prompt.fieldId(f)); // the last pattern, typed over
                    return false;
                }
                if (Editor.summarizes(cmd)) {
                    if (k.repeat) return false; // held, a sort or split runs once
                    _ = v.runLocalSummary(f.arena, cmd) catch |e| if (Editor.refusal(e) == null) return e;
                    return true;
                }
                try v.run(cmd);
                return true;
            },
            .save => if (!k.repeat) v.save(), // holding Ctrl+S saves once
            .copy => try v.copy(f, false),
            .cut => {
                try v.copy(f, true);
                return true;
            },
            .option => |o| {
                var opts = v.options;
                // Checked when bound (keymap.json).
                opts.set(o.name, o.value) catch {};
                try v.setOptions(opts);
            },
            .paste => if (try f.paste()) |text| {
                try v.run(.{ .insert = .{ .text = text } });
                return true;
            } else {
                v.paste_wanted = true;
            },
            .open_find, .open_replace => {
                v.palette_open = false; // from the palette's field: the bar instead
                try v.find_bar.show(v.editor.gpa, v.editor, a == .open_replace);
                // What's typed after the shortcut goes to the query (its
                // id known from the first frame built, the bar built
                // hidden too).
                if (v.find_bar.field != .none) f.focusAfter(v.find_bar.field, ei);
            },
            .open_project_search => {
                v.palette_open = false;
                try v.project.show(v.editor.gpa, v.editor);
                // What's typed after the shortcut goes to the query.
                f.focusAfter(ProjectPanel.queryId(f), ei);
            },
            .go_to_definition => if (!k.repeat) try v.goToDefinition(),
            .show_hover => if (!k.repeat) try v.showHover(),
            .toggle_problems => if (!k.repeat) try v.toggleProblems(),
            .open_settings => if (!k.repeat) try v.openSettings(),
            .open_palette => {
                if (!v.palette_open) v.palette_return = f.input.?.focused;
                v.palette_open = true;
                f.focusAfter(zui.widgets.paletteFieldId(f, palette_src, 0), ei);
            },
        }
        return false;
    }

    /// The command palette, while open: the commands that need no
    /// arguments, with their shortcuts; true when it ran one.
    fn buildPalette(v: *View, f: *zui.Ui.Frame) !bool {
        if (!v.palette_open) {
            // Built closed too: it gives the focus back when it closes.
            _ = try zui.widgets.palette(f, palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &.{}, .{});
            return false;
        }
        const items = try f.arena.alloc(zui.widgets.PaletteItem, commands.palette.len);
        for (commands.palette, items) |c, *it| {
            const buf = try f.arena.alloc(u8, 128);
            it.* = .{ .label = c.title, .detail = v.keymap.shortcut(buf, c.name) orelse "" };
        }
        const chosen = try zui.widgets.palette(f, palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .placeholder = "Run a command", .return_focus = v.palette_return }) orelse return false;
        const name = commands.palette[chosen].name;
        if (PromptKind.named(name)) |kind| {
            v.prompt.show(kind);
            v.prompt.focus_field = true;
            return false;
        }
        _ = commands.run(v, f.arena, Buffer.local, name, null) catch |e| {
            log.warn("command {s}: {t}", .{ name, e });
            return false;
        };
        return true;
    }

    pub fn build(v: *View, f: *zui.Ui.Frame) !void {
        const s = f.scale;
        const size = font_size * s;
        // One line height from the primary font (not lineMetricsFor): line
        // positions stay arithmetic; a taller fallback glyph (emoji, CJK)
        // may reach into the next line, as in other code editors.
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        const line_h = @ceil(m.height);
        const digit = zui.text.width(v.faces, "0", size);
        const pad = @round(4 * s);

        // Keys and typed text first: they may change the line count, and
        // with it the gutter.
        var moved = false;
        // Modifiers as they were when the left button went down, in event
        // order (Alt can be released in the same frame as the click).
        var press_mods = v.mods;
        // A key the keymap took (an action, or part of a chord) types
        // nothing: its text event, right after it, is dropped. Text with
        // no key right before it (an input method's) always types.
        var took = false;
        // The text's click region. A press on it is taken here, in order
        // with keys and text (a click then typing types at the click), and
        // placed with last frame's geometry: what was drawn under the
        // pointer, even if a wheel in this frame scrolled since.
        const click_id = f.id(@src(), 0);
        // A notice (`say`) across the top, before the events: Escape or a
        // click on its close button is its, not the text's.
        var notice_h: f32 = 0;
        // The window less zui's title bar, which it draws over the top
        // where the desktop draws none (GNOME).
        // The menu bar along the top, then the rest.
        const bar_h = menu_bar.height(f);
        const menu_rect: zui.DrawList.Rect = .{ .x = f.content.x, .y = f.content.y, .w = f.content.w, .h = bar_h };
        const area: zui.DrawList.Rect = .{ .x = f.content.x, .y = f.content.y + bar_h, .w = f.content.w, .h = @max(0, f.content.h - bar_h) };
        defer v.frames_built +|= 1;
        // Not in the first frame: screen readers hear what changes after
        // it (zui's AT-SPI bridge sends no events for the first).
        if (v.notice.len > 0 and v.frames_built == 0) f.redraw_in = 50;
        if (v.notice.len > 0 and v.frames_built > 0) {
            const r = try zui.widgets.infoBar(f, @src(), area, v.notice.text(), &v.notice.revealed, .{
                .severity = v.notice.severity,
                .key = v.notice.serial,
            });
            notice_h = r.height;
            if (r.closed) f.focus(click_id);
        }
        // The scale event coordinates are in: last frame's, until a
        // resize in this frame changes it.
        var pointer_scale = v.geometry.scale;
        // The "Save Changes?" dialog, open since last frame, is modal: its
        // keys are its own (zui's widgets and its Escape), none for the
        // text, the bar or the panels behind it.
        const dialog_keys = v.close_dialog;
        for (f.events, 0..) |e, ei| {
            if (dialog_keys and (e == .key or e == .text or e == .preedit or e == .paste)) {
                if (e == .key) v.trackMods(e.key);
                continue;
            }
            const drop_text = took;
            took = false;
            // Keys and text for the find bar's fields are theirs, but for
            // bindings that aren't about editing text (save, find next,
            // ...): those still run.
            // A paste the text asked for (Ctrl+V before the bar opened) is
            // still the text's.
            const bar_event = e == .key or e == .text or e == .preedit or (e == .paste and !v.paste_wanted);
            if (bar_event) if (FindBar.took(f, ei, click_id)) {
                if (e == .key) {
                    v.trackMods(e.key);
                    // Escape closes the bar here, so what's typed after
                    // it in this frame goes to the text.
                    // With the palette open, Escape is its (it closes);
                    // else it closes the bar or panel that has the keys.
                    if (e.key.pressed and e.key.key == .escape and !v.palette_open and !v.prompt.open and !f.escape_taken) {
                        // The bar's own: zui closes it, after what came
                        // before in the frame (and takes the Escape).
                        if (v.find_bar.find.revealed and v.find_bar.owns(f.targets[ei])) {
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                        if (v.problems.open and f.targets[ei] == v.problems.list_id and !v.hoverOpen()) {
                            v.problems.open = false;
                            f.escape_taken = true;
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                        if (v.project.open) {
                            v.project.close(v.editor.gpa);
                            f.escape_taken = true;
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                        if (v.find_bar.find.revealed) {
                            v.find_bar.find.revealed = false;
                            f.escape_taken = true;
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                    }
                    if (e.key.pressed) switch (v.keymap.press(e.key)) {
                        .action => |a| if (v.find_bar.passes(a, e.key, f.targets[ei])) {
                            if (try v.act(f, a, e.key, ei)) moved = true;
                        },
                        else => {},
                    };
                }
                continue;
            };
            switch (e) {
                .key => |k| {
                    v.trackMods(k);
                    // Escape in the text closes a notice first (VS Code's
                    // hides its notifications so); the next one is the
                    // keymap's.
                    // A hover popup open takes Escape (closing), not the text.
                    if (k.pressed and k.key == .escape and v.hoverOpen() and !f.escape_taken) {
                        took = true;
                        continue;
                    }
                    if (k.pressed and k.key == .escape and v.notice.revealed and !v.palette_open and !f.escape_taken) {
                        v.notice.revealed = false;
                        f.escape_taken = true;
                        took = true;
                        continue;
                    }
                    if (k.pressed) switch (v.keymap.press(k)) {
                        .action => |a| {
                            took = true;
                            // Escape did something here (collapsed the
                            // carets): a toast over it stays.
                            if (k.key == .escape) f.escape_taken = true;
                            if (try v.act(f, a, k, ei)) moved = true;
                        },
                        .pending => took = true,
                        .none => {},
                    };
                },
                .text => |t| {
                    if (drop_text) continue;
                    try v.run(.{ .insert = .{ .text = t.slice() } });
                    moved = true;
                },
                .preedit => |p| if (!std.meta.eql(p, v.preedit)) {
                    v.preedit = p;
                    moved = true; // composing shows the caret
                },
                // Only text coming back answers the Ctrl+V: a paste event
                // for a read the selection changed under starts another.
                .paste => if (v.paste_wanted) if (try f.paste()) |text| {
                    v.paste_wanted = false;
                    try v.run(.{ .insert = .{ .text = text } });
                    moved = true;
                },
                .resize => |r| pointer_scale = r.scale,
                .keyboard_leave => {
                    v.mods = .{};
                    v.preedit = .{};
                    v.keymap.reset(); // a chord doesn't wait across focus changes
                },
                .pointer_button => |p| if (p.pressed and p.button == .left) {
                    press_mods = v.mods;
                    if (ei < f.targets.len and f.targets[ei] == click_id) {
                        // Into last frame's pixels, where the text was drawn.
                        const k = if (pointer_scale > 0) v.geometry.scale / pointer_scale else 1;
                        try v.press(f, .{ .x = p.x * k, .y = p.y * k }, press_mods);
                        moved = true;
                    }
                },
                else => {},
            }
        }

        // A find_next waiting on a search in the background selects its
        // match once it's in.
        const waiting = v.editor.find_pending != null;
        if (try v.editor.syncFind() and waiting and v.editor.find_pending == null) moved = true;

        // The menu bar: an item runs as its shortcut would, before the
        // bars and panels it may open are built.
        if (try menu_bar.build(f, menu_rect, &v.keymap, .{ .problems_open = v.problems.open })) |entry| switch (entry) {
            .action => |a| if (try v.act(f, a, .{ .code = 0, .pressed = true }, f.events.len)) {
                moved = true;
            },
            .quit => if ((try v.changedDocs(f.arena)).len == 0) v.close(f) else {
                v.close_dialog = true;
            },
        };
        // The find bar, before the text is measured: what it runs (replace
        // all) shows in this frame.
        // Built hidden too: it slides out and gives the focus back.
        if (try v.find_bar.build(f, .{ .x = area.x, .y = area.y + notice_h, .w = area.w, .h = area.h - notice_h }, v, click_id)) moved = true;
        // A definition a language server answered opens.
        if (try v.takeFromServers(f, click_id)) {
            f.focus(click_id);
            moved = true;
        }
        // The problems, below the text; one chosen opens.
        if (v.problems.open) {
            const ph = v.problems.height(f);
            const rows = try problems_panel.collect(f.arena, try problems_panel.docsOf(f.arena, v.files, v.document));
            if (try v.problems.build(f, .{ .x = area.x, .y = area.y + area.h - ph - v.project.height(f), .w = area.w, .h = ph }, rows)) |c| {
                const here = if (v.document) |d| std.mem.eql(u8, d.path, c.path) else false;
                if (try v.openAt(c.path, here, c.start, c.end)) {
                    f.focus(click_id);
                    moved = true;
                }
            }
        }
        if (v.problems.give_back) {
            v.problems.give_back = false;
            f.focus(click_id);
        }
        // Project search, below the text; a match chosen opens.
        if (v.project.open) {
            const ph = v.project.height(f);
            if (try v.project.build(f, .{ .x = area.x, .y = area.y + area.h - ph, .w = area.w, .h = ph }, v)) |c| {
                if (try v.openMatch(c)) {
                    f.focus(click_id);
                    moved = true;
                }
            }
        }
        // The command palette, over everything (a popup layer); what it
        // runs shows in this frame.
        if (try v.buildPalette(f)) moved = true;
        // Over the text, below the bars above it (the find bar's field
        // stays reachable).
        const bars_h = notice_h + v.find_bar.shown;
        const below_bars: zui.DrawList.Rect = .{ .x = area.x, .y = area.y + bars_h, .w = area.w, .h = @max(0, area.h - bars_h) };
        // A selection command's pattern, asked for over the text; what it
        // runs shows in this frame.
        if (try v.prompt.build(f, below_bars, v.editor, click_id)) |cmd| {
            _ = v.runLocalSummary(f.arena, cmd) catch |e| if (Editor.refusal(e) == null) return e;
            moved = true;
        }
        // A close asked for (the window's close button, Alt+F4): at
        // once with nothing unsaved, else after the "Save Changes?"
        // dialog (main sets `Ui.confirm_close`).
        if (f.close_requested) {
            if ((try v.changedDocs(f.arena)).len == 0) v.close(f) else v.close_dialog = true;
        }
        try v.saveChangesDialog(f);
        // Where to save an untitled document: asked, then answered.
        try v.saveAs(f);
        // Decorations through this frame's edits (the bar's, the
        // palette's too), before they're drawn.
        _ = v.editor.decorations.sync(&v.editor.buffer);

        if (v.document) |d| f.title = try d.title(try f.arena.alloc(u8, d.path.len + 32));

        // Until a big file's lines are counted, the count and line starts
        // are estimates; the counting thread wakes the loop when done
        // (Document.openCounted), and the next frame shows the numbers.
        const known = v.lines.known();
        const count = v.lines.count();
        // The icon column holds decorations' markers; always there, so the
        // text doesn't move when they come and go.
        const gutter_opts: zui.widgets.GutterOptions = .{ .faces = v.faces, .bars = false };
        const gutter_w = if (v.options.line_numbers) zui.widgets.gutterWidth(f, count, gutter_opts) else 0;

        // A row: the gutter, then the text in the rest. The text scrolls
        // both ways inside its viewport; the gutter follows it vertically
        // only.
        // The find bar, when open, above both.
        var l: zui.layout.Layout = .init(f.arena);
        const window = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow });
        _ = try l.node(window, .{ .width = .grow, .height = .fixed(notice_h) });
        _ = try l.node(window, .{ .width = .grow, .height = .fixed(v.find_bar.shown) });
        const body = try l.node(window, .{ .width = .grow, .height = .grow });
        const gutter = try l.node(body, .{ .width = .fixed(gutter_w), .height = .grow });
        const text = try l.node(body, .{ .width = .grow, .height = .grow });
        _ = try l.node(window, .{ .width = .grow, .height = .fixed(v.problems.height(f)) });
        _ = try l.node(window, .{ .width = .grow, .height = .fixed(v.project.height(f)) });
        l.solve(area);
        const gutter_view = l.rect(gutter);
        const text_view = l.rect(text);
        // Room for the scrollbars after the last column and line.
        const bar = @round(10 * s);
        const content_h = @as(f64, @floatFromInt(count)) * line_h + 2 * pad + bar;
        // The gutter scrolls the text too, as in every editor.
        // The scroll offset is the text view's state, kept by zui.
        const text_id = f.id(@src(), 0);
        const scroll = try f.state(zui.Scroll, text_id);
        var bounds: zui.Scroll.Bounds = .{
            .hit = l.rect(window),
            .view = text_view,
            .content_w = @as(f64, @floatFromInt(v.widest + 2)) * digit + bar,
            .content_h = content_h,
            .step = 3 * line_h,
            .bar = bar,
        };
        try scroll.update(f, text_id, bounds);
        v.geometry = .{
            .text_x = @floatCast(text_view.x + digit - scroll.x),
            .line0_y = text_view.y + pad - scroll.y,
            .column_w = digit,
            .line_h = line_h,
            .scale = s,
        };

        // Clicks on the text, registered before the scrollbars (which stay
        // on top). A press places the caret (Shift: extends, Alt: adds a
        // cursor); holding it and moving selects.
        // Focusable, so a click on the text takes the keys back from the
        // find bar; Tab stays the text's (it indents).
        const click = try f.interact(click_id, text_view, .{ .click = true, .focus = true, .tab = true });
        // A text cursor over the text (and while a drag selects), not the
        // gutter, scrollbars or panels: those regions are theirs.
        if (click.hovered or click.active) f.cursor = .text;
        // A press was taken with the events above; a held one drags.
        if (click.active and !click.pressed) {
            if (v.drag_from) |from| if (f.pointer) |p| {
                const place = try v.offsetAt(f, p);
                try v.run(.{ .select = .{ .tail = from, .head = place.at } });
                v.keepEdge(place);
                moved = true;
            };
        } else if (!click.active) v.drag_from = null;

        if (moved) {
            try v.reveal(f, scroll, &bounds, pad);
            v.geometry.text_x = @floatCast(text_view.x + digit - scroll.x);
            v.geometry.line0_y = text_view.y + pad - scroll.y;
        }

        try f.add(.{ .rect = .{ .rect = l.rect(body), .color = f.theme.colors.background } });

        // Only the visible lines: line i spans pad + i * line_h, scrolled.
        const range = lines.visible(scroll.y, text_view.h, pad, line_h, count);
        const sel = try v.editor.selectionsOf(Buffer.local);
        const b = &v.editor.buffer;
        const carets_on = v.caretsOn(f, sel, b);
        // This frame's edits to the parser; its newest tree, if one is in.
        if (v.syntax) |sy| if (sy.background) |bg| sy.highlights.follow(bg, b);
        const caret = sel.caret(b, 0);

        // What it is, for tests, agents and (later) screen readers.
        try f.beginNode(.{ .role = .window, .label = "swala", .bounds = l.rect(window) });
        if (v.options.line_numbers) try f.describe(.{ .role = .group, .label = "line numbers", .bounds = gutter_view });
        var shown_buf: [96]u8 = undefined;
        const shown = if (range.end <= range.first)
            "no lines"
        else if (known)
            std.fmt.bufPrint(&shown_buf, "lines {d}-{d} of {d}; line {d}, column {d}", .{
                range.first + 1, range.end, count, b.text.lineOf(caret).? + 1, try v.caretColumn(f.arena, caret) + 1,
            }) catch unreachable
        else
            "counting lines";
        // The document holds its scrollbars (`scroll.bars` describes them).
        // Its state (hovered) is the text's click region's, on top of the
        // scroll region.
        try f.beginNode(.{ .id = click_id, .role = .document, .label = "text", .value = shown, .bounds = text_view });
        // The messages of the decorations at the caret: a change is an
        // AT-SPI description change screen readers read. Drawn after its
        // line too.
        const caret_notes = try decorationsAt(f.arena, v.editor, caret);
        // With a hover popup open, its text too: read as it opens.
        const hover_note: []const u8 = if (v.servers) |sv| if (sv.hover.popup) if (v.document) |doc| if (sv.hoverAt(doc, caret)) |h| cutText(try plainHover(f.arena, h.text.?), Editor.decoration.max_message) else "" else "" else "" else "";
        try f.describeBy(click_id, if (hover_note.len == 0) caret_notes else if (caret_notes.len == 0) hover_note else try std.mem.concat(f.arena, u8, &.{ caret_notes, "; ", hover_note }));
        // A definition or `show_hover` asked and not answered yet.
        if (v.servers) |sv| if (sv.definition != null or (sv.hover.keyboard and sv.hover.id != null)) f.setBusy(click_id);
        // Baseline and top of line 0, f64 (far above in a big file); row
        // positions are made from them in f64, then drawn as f32.
        const top = @round(text_view.y + pad + m.ascent - scroll.y);
        const line0 = @round(text_view.y + pad - scroll.y);
        const text_x = v.geometry.text_x;
        // Line numbers: zui's gutter (clipped to itself: a row scrolled
        // half under the find bar), the caret's line in the text color.
        // Numbers only once known: an estimated line number is wrong. A
        // click on a line's number or margin selects the line.
        if (v.options.line_numbers) {
            const numbered = if (known) range.end -| range.first else 0;
            const shown_lines = try f.arena.alloc(zui.widgets.VisibleLine, numbered);
            // The gutter reads each line's index and place, not its bytes.
            for (shown_lines, range.first..) |*ln, i| ln.* = .{ .index = i, .start = 0, .end = 0, .y = @floatCast(line0 + @as(f64, @floatFromInt(i)) * line_h), .rows = 1 };
            const marks = try v.markers(f.arena, f.theme.*, range, known);
            var opts = gutter_opts;
            opts.markers = marks.markers;
            opts.label = "Problems";
            const g = try zui.widgets.gutter(f, @src(), gutter_view, .{
                .lines = shown_lines,
                .count = count,
                .current = if (known) b.text.lineOf(caret) orelse 0 else 0,
                .row_h = line_h,
                .baseline = @floatCast(top - line0),
                .scroll_y = scroll.y,
                .clip = text_view,
            }, opts);
            for (g.clicks) |c| {
                // A marker selects its decoration (where it is now); a
                // number its line as drawn last frame (what was clicked),
                // moved through edits made since, as a click on the text is.
                const from, const to = switch (c.on) {
                    .marker => |k| marks.ranges[k],
                    else => line: {
                        const start = v.shownLineStart(c.line);
                        const now = b.text.lineOf(start) orelse 0;
                        break :line .{ start, if (now + 1 < v.lines.count()) v.lines.start(now + 1) else b.len() };
                    },
                };
                try v.run(.{ .select = .{ .tail = from, .head = to } });
                // The keys go to the text, as after a click on it.
                // ponytail: applied after the frame's typing (a gutter
                // click doesn't say which event made it); typing in the
                // same frame lands at the old caret. Applied in order once
                // it does (forinda/z-ui#636).
                f.focus(click_id);
            }
        }
        try scroll.begin(f, text_view);
        // Each line is read to its end or up to the last visible column
        // (`Lines.text`), so short lines cost their length.
        const right = text_view.x + text_view.w;
        const visible_columns: usize = if (digit > 0) @intFromFloat(std.math.clamp(@ceil((right - text_x) / digit), 0, 1 << 24)) else 0;
        // Lines are read from a column at or before the view's left edge.
        const first_column: usize = if (digit > 0) @intFromFloat(std.math.clamp(@floor((text_view.x - text_x) / digit), 0, 1 << 24)) else 0;
        const caret_w = @max(1, @round(2 * s));
        var at: ?usize = if (range.end > range.first) v.lines.start(range.first) else null;
        // Matches of the find query, while its bar is open: the first
        // that may reach the first line drawn, then onward line by line.
        const matches: []const find.Span = if (v.find_bar.find.revealed) v.editor.finder.matches.items else &.{};
        var mi: usize = if (at) |a0| firstEndingAfter(matches, a0) else matches.len;
        const match_color = matchColor(f.theme.*);
        const decorated = v.editor.decorations.any();
        const under = underlineAt(v.faces[0].font, size);
        // The decoration under the pointer with a message (the worst):
        // its tooltip. Last frame's is kept while its span shows, so the
        // pointer can move onto it (zui keeps it shown there).
        const Tip = struct { rect: zui.DrawList.Rect, item: *const Editor.decoration.Item, key: u64 };
        var tip: ?Tip = null;
        var kept: ?Tip = null;
        // The first caret, where drawn: a hover popup opens by it.
        var caret_rect: ?zui.DrawList.Rect = null;

        v.rows_first = range.first;
        v.rows_len = 0;
        v.rows_ops = b.log.items.len;
        for (range.first..range.end) |i| {
            const start = at orelse break;
            if (v.rows_len < max_rows) {
                v.rows[v.rows_len] = start;
                v.rows_len += 1;
            }
            const next = v.lines.next(start);
            const line_top: f32 = @floatCast(line0 + @as(f64, @floatFromInt(i)) * line_h);
            const baseline: f32 = @floatCast(top + @as(f64, @floatFromInt(i)) * line_h);
            const from_mark = v.walkTo(start, first_column, std.math.maxInt(usize), .view);
            const s0 = start + from_mark.at; // where `line` starts: column from_mark.col
            const line = try v.lines.text(f.arena, s0, visible_columns -| from_mark.col);
            v.widest = @max(v.widest, lines.columnsFrom(from_mark.col, line));
            // The part of each selection on this line; past its end, one
            // more column for the line break.
            // ponytail: every selection is checked for every visible line;
            // thousands of cursors want a search for the first visible one.
            const row_end = v.lines.rowEnd(next);
            const end = row_end.at;
            // Whether `text` read the whole line (up to a "\r\n" too).
            const whole = s0 + line.len == end or (s0 + line.len + 1 == end and b.text.byteAt(end - 1) == '\r');
            const part: Part = .{ .line = line, .whole = whole, .start = s0, .col = from_mark.col, .last = visible_columns };
            // A line with right-to-left text: laid out whole, if short.
            // Decided from the whole line: the part in view may have no
            // right-to-left text and still be reordered with some.
            const laid = if (end - start > max_laid + 1)
                null
            else if (s0 == start and whole and line.len <= max_laid)
                try layOutIfRtl(f, v.faces, line, size, digit) // all of it read already
            else
                try v.laidLine(f, start, size, digit);
            if (laid) |ll| v.widest = @max(v.widest, columnsOf(ll.run.width, digit));
            while (mi < matches.len and matches[mi].end <= start) mi += 1;
            // Only those in view: from the first reaching what was read,
            // up to the first past it (right of the view).
            var mj = if (laid == null) @max(mi, firstEndingAfter(matches, s0)) else mi;
            const llaid: ?*const Laid = if (laid) |*ll| ll else null;
            // Decorations' backgrounds, under everything else.
            if (decorated) {
                var it = v.editor.decorations.in(start, end);
                while (it.next()) |d| if (d.tone == .highlight) {
                    for (try decorationSpans(f, llaid, part, start, end, row_end, d.start, d.end, text_x, digit)) |sp| try f.add(.{ .rect = .{
                        .rect = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                        .color = highlightColor(f.theme.*),
                    } });
                };
            }
            while (mj < matches.len and matches[mj].start <= end) : (mj += 1) {
                const from = matches[mj].start;
                if (laid == null and from > s0 + line.len) break;
                for (try xSpans(f, llaid, part, start, end, row_end, from, matches[mj].end, text_x, digit)) |sp| try f.add(.{ .rect = .{
                    .rect = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                    .color = match_color,
                } });
            }
            const selection_color = if (f.focused) f.theme.colors.selection else f.theme.colors.selection_unfocused;
            for (0..sel.list.items.len) |k| {
                const from, const to = sel.range(b, k);
                if (from == to or to < start or from > end) continue;
                for (try xSpans(f, llaid, part, start, end, row_end, from, to, text_x, digit)) |sp| try f.add(.{ .rect = .{
                    .rect = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                    .color = selection_color,
                } });
            }
            // ponytail: lines laid out whole (right-to-left text) are drawn
            // plain; their glyphs' bytes are the line's, so drawColored
            // with the line's spans would do.
            if (laid) |ll|
                try zui.text.run.drawSpan(&f.list, f.arena, &ll.shown, text_x, baseline, f.theme.colors.text, text_view.x, right)
            else
                try v.drawLine(f, line, from_mark.col, text_x, baseline, size, digit, text_view.x, right, try v.colorsOf(f, s0, line.len));
            // Decorations' underlines over the text, then their hints
            // after the line's end, where it is known: read whole or
            // laid out.
            // ponytail: hints only after the line's end: carets, clicks
            // and `widest` go by column, so text pushed aside would break
            // them; inlay hints between characters wait for text layout
            // (E4). Decorations don't tick the scrollbar as find matches
            // do: a tick when diagnostics want one. On right-to-left lines
            // past `max_laid` they go by logical column, as selections do.
            if (decorated) {
                const line_end_x = if (laid) |ll| text_x + ll.run.width else text_x + @as(f32, @floatFromInt(part.colOf(end))) * digit;
                var hint_x = line_end_x + 2 * digit;
                var hint_cols: usize = 0;
                var it = v.editor.decorations.in(start, end);
                while (it.next()) |d| {
                    const color = toneColor(f.theme.*, d.tone);
                    for (try decorationSpans(f, llaid, part, start, end, row_end, d.start, d.end, text_x, digit)) |sp| {
                        if (d.tone != .highlight) try drawUnderline(f, d.tone, sp[0], sp[1], baseline, line_top + line_h, under, color);
                        if (d.message.len == 0) continue;
                        const here: Tip = .{
                            .rect = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                            .item = d,
                            .key = @as(u64, @intFromPtr(d)) *% 31 +% i,
                        };
                        if (here.key == v.tip_key) kept = here;
                        if (f.pointer) |p| if (p.x >= sp[0] and p.x < sp[1] and p.y >= line_top and p.y < line_top + line_h) {
                            if (tip == null or d.tone.rank() > tip.?.item.tone.rank()) tip = here;
                        };
                    }
                    if (d.hint.len > 0 and d.start >= start and (whole or laid != null)) {
                        const r = try f.textRun(v.faces, d.hint, size, .ltr);
                        try zui.text.run.drawSpan(&f.list, f.arena, r, hint_x, baseline, f.theme.colors.text_muted, text_view.x, right);
                        hint_x += r.width + 2 * digit;
                        hint_cols += lines.columns(d.hint) + 2;
                    }
                }
                // The caret's messages after its line: seen without
                // hovering (keyboard users), as screen readers hear them.
                if (caret_notes.len > 0 and caret >= start and caret <= end and (whole or laid != null)) {
                    const shown_text = cutText(caret_notes, 160);
                    const r = try f.textRun(v.faces, shown_text, size, .ltr);
                    try zui.text.run.drawSpan(&f.list, f.arena, r, hint_x, baseline, f.theme.colors.text_muted, text_view.x, right);
                    hint_cols += lines.columns(shown_text) + 2;
                }
                // The scroll range reaches what's drawn after the line.
                if (laid == null and whole and hint_cols > 0) v.widest = @max(v.widest, part.colOf(end) + 2 + hint_cols);
            }
            if (f.focused) for (0..sel.list.items.len) |k| {
                const head = sel.caret(b, k);
                // A caret where a cut row ends is drawn on the next row.
                if (head < start or head > end or (head == end and !row_end.breaks and next != null)) continue;
                const caret_x = if (laid) |ll|
                    text_x + zui.text.hit.caretAt(&ll.run, ll.text, v.placeOf(head, start, ll.text.len))
                else x: {
                    // Left of what was read: left of the view, not drawn.
                    if (head < part.start and part.col > 0) continue;
                    break :x text_x + @as(f32, @floatFromInt(part.colOf(head))) * digit;
                };
                const at_caret: zui.DrawList.Rect = .{ .x = @round(caret_x), .y = line_top, .w = caret_w, .h = line_h };
                if (k == 0) {
                    caret_rect = at_caret;
                    // Input methods open their candidates by the first caret.
                    // Unless a find field has the keys (and put its caret).
                    if (f.text_area == null) f.text_area = .{ .x = at_caret.x, .y = at_caret.y, .w = at_caret.w, .h = at_caret.h };
                    if (v.preedit.len > 0) {
                        try v.drawPreedit(f, at_caret, baseline, size, caret_w);
                        continue;
                    }
                }
                // Blinked off: not drawn (input methods still use its place).
                if (carets_on) try f.add(.{ .rect = .{ .rect = at_caret, .color = f.theme.colors.caret } });
            };
            at = next;
        }
        // The first caret scrolled out of view still takes text: input
        // methods stay on, their window at the view's top.
        if (f.focused and f.text_area == null) f.text_area = .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h };
        try scroll.end(f);
        // A decoration's message, once the pointer rests on it (only the
        // part in the text's view): its tone in words, cut short (the
        // whole message is the caret's, after its line and for screen
        // readers).
        // ponytail: one tooltip, the worst decoration under the pointer;
        // one line, unwrapped (zui's tooltip: forinda/z-ui#626 wraps it).
        // Escape hides it and still goes on to the text (no widget of its
        // own to take it).
        v.tip_key = 0;
        if (tip orelse kept) |t| if (clipTo(t.rect, text_view)) |r| {
            v.tip_key = t.key;
            const word = toneWord(t.item.tone);
            const said = try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ word, cutText(t.item.message, 120) });
            const cut = if (t.item.message.len > 120) try std.mem.concat(f.arena, u8, &.{ said, "…" }) else said;
            try zui.widgets.tooltip(f, @src(), r, cut, .{ .widget = .none, .key = t.key });
        };
        if (v.servers) |sv| if (v.document) |doc| {
            // Where no decoration speaks, a language server's word on
            // what's under the resting pointer.
            if (v.tip_key == 0) try v.hoverTip(f, sv, doc, text_view) else v.hover_tip = null;
            // `show_hover`'s answer, whole, at the caret.
            try hoverPopup(v, f, sv, doc, caret, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h }, click_id);
        };
        try scroll.bars(f, text_id, bounds, f.theme.scrollbar());
        // Where the matches are in the whole text: ticks on the right edge.
        // ponytail: placed by byte, not by line (lines may still be being
        // counted); right for text with lines of even length.
        // One tick per row of ticks holding a match: a binary search each,
        // however many matches there are.
        if (matches.len > 0 and b.len() > 0) {
            const tick_h = @max(1, @round(2 * s));
            const rows: usize = @intFromFloat(@max(1, @floor(text_view.h / tick_h)));
            const len: f64 = @floatFromInt(b.len());
            for (0..rows) |row| {
                const r: f64 = @floatFromInt(row);
                const from: usize = @intFromFloat(@floor(r / @as(f64, @floatFromInt(rows)) * len));
                const to: usize = @intFromFloat(@floor((r + 1) / @as(f64, @floatFromInt(rows)) * len));
                if (!v.editor.finder.anyStartingIn(from, to)) continue;
                try f.add(.{ .rect = .{ .rect = .{ .x = text_view.x + text_view.w - bar, .y = text_view.y + @as(f32, @floatCast(r)) * tick_h, .w = bar, .h = tick_h }, .color = f.theme.colors.accent } });
            }
        }
        f.endNode(); // document
        f.endNode(); // window
        // What selection commands said, over everything, last.
        _ = try zui.widgets.toasts(f, @src(), &v.toasts);
    }

    /// Draws the text an input method is composing at `caret`, over the
    /// text after it, underlined, with its own caret.
    // ponytail: drawn over the line, not pushing the rest of it aside.
    fn drawPreedit(v: *const View, f: *zui.Ui.Frame, caret: zui.DrawList.Rect, baseline: f32, size: f32, caret_w: f32) !void {
        const text = v.preedit.slice();
        const r = try f.textRun(v.faces, text, size, .ltr);
        const w = @ceil(r.width);
        const thick = @max(1, @round(caret_w / 2));
        try f.add(.{ .rect = .{ .rect = .{ .x = caret.x, .y = caret.y, .w = w, .h = caret.h }, .color = f.theme.colors.background } });
        try zui.text.run.draw(&f.list, f.arena, r, caret.x, baseline, f.theme.colors.text);
        try f.add(.{ .rect = .{ .rect = .{ .x = caret.x, .y = caret.y + caret.h - thick, .w = w, .h = thick }, .color = f.theme.colors.accent } });
        if (v.preedit.cursor) |c| {
            const x = caret.x + zui.text.hit.caretX(r, text, c);
            try f.add(.{ .rect = .{ .rect = .{ .x = @round(x), .y = caret.y, .w = caret_w, .h = caret.h }, .color = f.theme.colors.caret } });
        }
    }

    /// The gutter's markers for the lines in `range`: one a line holding
    /// an error, a warning or an info decoration, the worst (the first of
    /// those on the line), and the range each selects when clicked.
    /// None while lines are being counted (line numbers aren't shown).
    fn markers(v: *View, arena: std.mem.Allocator, theme: zui.Theme, range: lines.Range, known: bool) error{OutOfMemory}!Markers {
        if (!known or !v.editor.decorations.any() or range.end <= range.first) return .{};
        var list: std.ArrayList(zui.widgets.GutterMarker) = .empty;
        var ranges: std.ArrayList([2]usize) = .empty;
        var at: ?usize = v.lines.start(range.first);
        for (range.first..range.end) |i| {
            const start = at orelse break;
            const next = v.lines.next(start);
            var worst: ?*const Editor.decoration.Item = null;
            var it = v.editor.decorations.in(start, v.lines.rowEnd(next).at);
            while (it.next()) |d| {
                // One ending where this line starts is the line above's.
                if (d.start < start and d.end == start) continue;
                if (d.tone.rank() > if (worst) |w| w.tone.rank() else 0) worst = d;
            }
            if (worst) |d| {
                const word = toneWord(d.tone);
                try list.append(arena, .{
                    .line = i,
                    .mark = .{ .icon = switch (d.tone) {
                        .@"error" => zui.icons.lucide.circle_x,
                        .warning => zui.icons.lucide.triangle_alert,
                        else => zui.icons.lucide.info,
                    } },
                    .color = toneColor(theme, d.tone),
                    .label = if (d.message.len == 0)
                        try std.fmt.allocPrint(arena, "{s} on line {d}", .{ word, i + 1 })
                    else
                        try std.fmt.allocPrint(arena, "{s} on line {d}: {s}", .{ word, i + 1, cutText(d.message, 80) }),
                });
                try ranges.append(arena, .{ d.start, d.end });
            }
            at = next;
        }
        return .{ .markers = list.items, .ranges = ranges.items };
    }

    const Markers = struct { markers: []const zui.widgets.GutterMarker = &.{}, ranges: []const [2]usize = &.{} };

    /// Uses `o` from the next frame.
    pub fn setOptions(v: *View, o: config.Options) error{OutOfMemory}!void {
        const tab_changed = o.tab_width != lines.tabWidth();
        v.options = o;
        lines.setTabWidth(o.tab_width);
        // Columns of tabbed lines moved: measure again (as `init`).
        const text = &v.editor.buffer.text;
        if (!tab_changed) return;
        // Columns remembered with the old width.
        v.caret_column = null;
        v.marks_len = 0;
        v.marks_next = 0;
        if (text.len() <= measured) v.widest = try lines.widest(v.editor.gpa, text);
    }

    /// Runs `cmd` as the local user. An undo or redo over text someone
    /// else changed since is dropped (and logged).
    /// `run`, for callers outside the view (the command registry).
    /// Opens a project search match: in this file, or through
    /// `open_file`; selects it. False when it couldn't be opened.
    fn openMatch(v: *View, c: ProjectPanel.Choice) !bool {
        const root = v.project.root;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (std.mem.eql(u8, root, ".")) c.path else std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, c.path }) catch return false;
        const d = v.document;
        const here = if (v.files) |fs|
            (if (fs.find(path)) |o| d == &o.doc else false)
        else if (d) |doc|
            (if (@import("project_panel.zig").relative(root, doc.path)) |rel| std.mem.eql(u8, rel, c.path) else false)
        else
            false;
        return v.openAt(path, here, c.start, c.end);
    }

    /// Selects `start`..`end` in the file at `path`: the one shown
    /// (`here`), else opened through `open_file`. False when it
    /// couldn't be opened.
    /// Opens the file at `path` in the window (the settings window's
    /// "Open config.json"); false when it couldn't be.
    pub fn openPath(v: *View, path: []const u8) !bool {
        return v.openAt(path, false, 0, 0);
    }

    fn openAt(v: *View, path: []const u8, here: bool, start: usize, end: usize) !bool {
        const d = v.document;
        if (!here) {
            // No switching between files yet: an untitled text left
            // would be out of reach, its changes lost.
            if (d) |doc| if (doc.isUntitled() and doc.modified()) {
                var key_buf: [64]u8 = undefined;
                const key = v.keymap.shortcut(&key_buf, "save") orelse "save";
                v.say(.warning, "Save Untitled first ({s}): swala shows one file at a time, and Untitled has changes.", .{key});
                return false;
            };
            const o = v.open_file orelse return false;
            if (!o.call(o.ctx, path)) return false;
        }
        try v.runLocal(.{ .select = .{ .tail = start, .head = end } });
        return true;
    }

    pub fn runLocal(v: *View, cmd: Editor.Command) Editor.Error!void {
        return v.run(cmd);
    }

    /// `runLocal`, saying what it did; a preview's texts in `arena`. A
    /// selection command's summary, or why it refused, shows as a toast
    /// (and the refusal is returned).
    pub fn runLocalSummary(v: *View, arena: std.mem.Allocator, cmd: Editor.Command) Editor.Error!Editor.Summary {
        v.trailing = null;
        const sum = v.editor.runSummary(arena, Buffer.local, cmd) catch |err| switch (err) {
            error.Conflict => {
                log.info("{t}: someone else changed that text since; skipped", .{cmd});
                return .{ .selections_before = 0, .selections = 0 };
            },
            else => |e| {
                if (Editor.summarizes(cmd)) if (Editor.refusal(e)) |why| {
                    _ = v.toasts.show(why, .{});
                };
                return e;
            },
        };
        if (Editor.summarizes(cmd)) {
            var buf: [128]u8 = undefined;
            _ = v.toasts.show(Editor.describe(sum, cmd, &buf), .{});
        }
        return sum;
    }

    fn run(v: *View, cmd: Editor.Command) Editor.Error!void {
        v.trailing = null;
        v.editor.run(Buffer.local, cmd) catch |err| switch (err) {
            error.Conflict => log.info("{t}: someone else changed that text since; skipped", .{cmd}),
            else => |e| return e,
        };
    }

    /// Saves the document, if any. A failure is logged and leaves the
    /// text modified (the title says so).
    // ponytail: errors go to the log until swala has a status bar.
    /// Puts the selected text on the clipboard; with `cut`, deletes it
    /// (carets stay as they are). Nothing selected copies nothing.
    // ponytail: no selection copies nothing; editors often copy the line
    // then. Pasting puts all of the text at every cursor, not one line
    // per cursor.
    fn copy(v: *View, f: *zui.Ui.Frame, cut: bool) !void {
        const text = try v.editor.selectedText(Editor.Buffer.local, f.arena);
        if (text.len == 0) return;
        // A cut keeps the text unless other apps can paste it: copied
        // only within the window (before any input), it would be lost
        // to them.
        if (try f.copy(text) == .published and cut) try v.run(.{ .insert = .{ .text = "" } });
    }

    fn save(v: *View) void {
        _ = v.saveNow();
    }

    /// Saves the document, if any; false (and logged) when that failed.
    /// An untitled one isn't saved yet: the frame asks where, in the
    /// save dialog (`saveAs`).
    pub fn saveNow(v: *View) bool {
        const d = v.document orelse return true;
        if (d.isUntitled()) {
            v.save_wanted = true; // the window asks where
            return false;
        }
        d.save() catch |err| {
            switch (err) {
                error.ChangedOnDisk => log.warn("{s} changed on disk since it was opened; not saved", .{d.path}),
                else => log.err("saving {s}: {t}", .{ d.path, err }),
            }
            return false;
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
    fn saveAs(v: *View, f: *zui.Ui.Frame) !void {
        var again_buf: [96]u8 = undefined;
        const again = v.tryAgain(&again_buf);
        if (v.save_as) |asked| for (f.chosen) |c| if (c.id == asked.id) {
            v.save_as = null;
            switch (c.result) {
                .chosen => {
                    v.saveTo(asked.doc, c.paths[0]);
                    // Saved for a close (#60): the window goes once
                    // nothing else is left unsaved.
                    if (v.close_after_save and !asked.doc.isUntitled() and (try v.changedDocs(f.arena)).len == 0) v.close(f);
                    v.close_after_save = false;
                },
                .cancelled => v.close_after_save = false,
                // zui says failed for an answer it can't take too: a
                // place that isn't a local folder.
                .failed => {
                    v.close_after_save = false;
                    v.sayAboutSave(.warning, "Untitled isn't saved: the file dialog failed, or chose a place that isn't a local folder. The text is still here; {s}.", .{again});
                },
            }
        };
        if (!v.save_wanted) return;
        v.save_wanted = false;
        if (v.save_as != null) return; // one dialog at a time: it's up
        const d = v.document orelse return;
        if (!d.isUntitled()) return;
        const id = f.chooseFile(.save, .{ .title = "Save As", .current_name = "Untitled.txt" }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoPortal => {
                log.warn("untitled not saved: no file dialog (no xdg-desktop-portal)", .{});
                v.sayAboutSave(.warning, "Untitled isn't saved: this desktop has no file dialog to ask where (xdg-desktop-portal). The text is still here.", .{});
                return;
            },
            error.InvalidOptions => {
                log.err("the save dialog refused swala's options", .{});
                v.sayAboutSave(.warning, "Untitled isn't saved: the file dialog couldn't open. The text is still here; {s}.", .{again});
                return;
            },
        };
        v.save_as = .{ .id = id, .doc = d };
    }

    /// Closes the window: this frame is its last.
    fn close(v: *View, f: *zui.Ui.Frame) void {
        v.closing = true;
        f.closeWindow();
    }

    /// The documents with unsaved changes: the open files (those project
    /// search opened too), and the one shown.
    fn changedDocs(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]*Document {
        var out: std.ArrayList(*Document) = .empty;
        if (v.files) |fs| for (fs.list.items) |o| if (o.doc.modified()) try out.append(arena, &o.doc);
        if (v.document) |d| if (d.modified() and std.mem.indexOfScalar(*Document, out.items, d) == null) try out.append(arena, d);
        return out.items;
    }

    /// "a.txt, b.zig and 2 others have unsaved changes. ...".
    fn changedSentence(arena: std.mem.Allocator, docs: []const *Document) error{OutOfMemory}![]const u8 {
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

    /// The "Save Changes?" dialog (GNOME Text Editor's, Kate's): Cancel
    /// (or Escape) keeps the window, Discard closes it, Save saves every
    /// changed document (an untitled one through the save dialog) and
    /// then closes. A save that fails says why and keeps the window.
    fn saveChangesDialog(v: *View, f: *zui.Ui.Frame) !void {
        if (!v.close_dialog) return;
        const docs = try v.changedDocs(f.arena);
        if (docs.len == 0) { // saved meanwhile (Ctrl+S under it)
            v.close_dialog = false;
            return;
        }
        const s = f.scale;
        const ctrl = zui.widgets.controlHeight(f);
        const gap = @round(f.theme.spacing.sm * s);
        const pad = @round(f.theme.spacing.lg * s);
        const w = @min(f.width, 420 * s);
        const text_h = 2 * ctrl;
        const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
        const r = try zui.widgets.beginDialog(f, @src(), &v.close_dialog, w, h, .{ .title = "Save Changes?" }) orelse return;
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
        // Closed before `endDialog`, which then gives the focus back to
        // where it was (the text, the find field).
        if (cancel or discard or save_all) v.close_dialog = false;
        try zui.widgets.endDialog(f);
        // Dismissed without Save (Cancel, Escape): a close waiting for an
        // earlier Save's save dialog is called off too.
        if (!v.close_dialog and !save_all and !discard) v.close_after_save = false;
        if (discard) v.close(f);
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
                v.save_wanted = true; // `saveAs`, this frame
                v.close_after_save = true;
            } else v.close(f);
        }
    }

    /// "press Ctrl+S to try again", with the key bound to save.
    fn tryAgain(v: *const View, buf: []u8) []const u8 {
        var key_buf: [64]u8 = undefined;
        const msg = if (v.keymap.shortcut(&key_buf, "save")) |k|
            std.fmt.bufPrint(buf, "press {s} to try again", .{k})
        else
            std.fmt.bufPrint(buf, "run save from the command palette to try again", .{});
        return msg catch "save to try again";
    }

    /// `say`, for a save: a later save that works closes it.
    fn sayAboutSave(v: *View, severity: zui.widgets.Severity, comptime fmt: []const u8, args: anytype) void {
        v.say(severity, fmt, args);
        v.notice.about_save = true;
    }

    /// Saves `doc` as `path` (the save dialog's answer, absolute). A file
    /// open in another document is refused: two documents would edit
    /// one file. A failure is said in the window, the text kept.
    fn saveTo(v: *View, doc: *Document, path: []const u8) void {
        var again_buf: [96]u8 = undefined;
        const again = v.tryAgain(&again_buf);
        const name = std.unicode.fmtUtf8(std.fs.path.basename(path));
        if (v.files) |fs| if (fs.find(path)) |o| if (&o.doc != doc) {
            v.sayAboutSave(.@"error", "Not saved as {f}: that file is open in swala already. The text is still here; save it under another name.", .{name});
            return;
        };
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
        if (v.notice.about_save) v.notice.revealed = false;
    }

    fn trackMods(v: *View, k: zui.Event.Key) void {
        v.mods = k.mods;
        switch (k.key) {
            .shift_left, .shift_right => v.mods.shift = k.pressed,
            .control_left, .control_right => v.mods.ctrl = k.pressed,
            .alt_left, .alt_right => v.mods.alt = k.pressed,
            else => {},
        }
    }

    /// A press on the text at `p`: places the caret (Shift: extends, Alt:
    /// adds a cursor) and starts a drag.
    fn press(v: *View, f: *zui.Ui.Frame, p: zui.Event.Point, mods: zui.Mods) !void {
        const place = try v.offsetAt(f, p);
        const at = place.at;
        const sel = try v.editor.selectionsOf(Buffer.local);
        if (mods.alt) {
            try v.run(.{ .add_cursor_at = .{ .at = at } });
            v.keepEdge(place);
            v.drag_from = null;
        } else {
            const tail = if (mods.shift) v.editor.buffer.offset(sel.list.items[0].tail) else at;
            try v.run(.{ .select = .{ .tail = tail, .head = at } });
            v.keepEdge(place);
            v.drag_from = tail;
        }
    }

    /// Shows the first caret, just put at `place`, on the edge `place`
    /// says.
    fn keepEdge(v: *View, place: zui.text.hit.Place) void {
        if (place.trailing) v.trailing = .{ .at = place.at, .ops = v.editor.buffer.log.items.len };
    }

    /// Where line `line` as drawn last frame starts now: its row moved
    /// through edits made since (earlier this frame); text typed at a
    /// row's start is on that row, after any line break in it.
    fn shownLineStart(v: *View, line: usize) usize {
        if (line >= v.rows_first and line - v.rows_first < v.rows_len)
            return v.editor.buffer.followLineStart(v.rows[line - v.rows_first], v.rows_ops);
        return v.lines.start(line);
    }

    /// The place nearest pixel `p` (by last frame's geometry): a byte
    /// offset, and on a line with right-to-left text the edge it shows on.
    fn offsetAt(v: *View, f: *zui.Ui.Frame, p: zui.Event.Point) !zui.text.hit.Place {
        const g = v.geometry;
        if (!(g.line_h > 0) or !(g.column_w > 0)) return .{ .at = 0 };
        const count: f64 = @floatFromInt(v.lines.count());
        const line: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, p.y) - g.line0_y) / g.line_h), 0, count - 1));
        const col: usize = @intFromFloat(std.math.clamp(@round((@as(f64, p.x) - g.text_x) / g.column_w), 0, 1 << 24));
        const start = v.shownLineStart(line);
        if (try v.laidLine(f, start, font_size * g.scale, g.column_w)) |laid| {
            const place = zui.text.hit.hit(&laid.run, laid.text, @floatCast(@as(f64, p.x) - g.text_x));
            return .{ .at = start + place.at, .trailing = place.trailing };
        }
        // From the last boundary a column before: the click may be nearer
        // the next cluster's start.
        const m = v.walkTo(start, col -| 1, std.math.maxInt(usize), .point);
        // Cluster by cluster from there (not `Lines.text`, whose byte
        // budget can cut a cluster): before the one whose middle is past
        // `col`.
        const b = &v.editor.buffer;
        var c: lines.Clusters = .init(&b.text, start + m.at, b.len());
        var n = m.col;
        var at = start + m.at;
        while (c.next()) |cluster| {
            if (cluster[0] == '\n' or std.mem.eql(u8, cluster, "\r\n")) break;
            const next = lines.advance(n, cluster);
            if (2 * col <= n + next) break;
            n = next;
            at = c.pos;
        }
        return .{ .at = at };
    }

    /// The mark of the line starting at `start` usable to reach column
    /// `col` or byte `at` (in from the start), or the line's start.
    fn markFor(v: *View, start: usize, col: usize, at: usize) Mark {
        const ops = v.editor.buffer.log.items.len;
        if (ops != v.marks_ops) {
            v.marks_len = 0;
            v.marks_next = 0;
            v.marks_ops = ops;
        }
        var best: Mark = .{ .start = start, .col = 0, .at = 0 };
        for (v.marks[0..v.marks_len]) |m| {
            if (m.start == start and m.col <= col and m.at <= at and m.at > best.at) best = m;
        }
        return best;
    }

    fn remember(v: *View, m: Mark) void {
        if (m.at < mark_after) return;
        for (v.marks[0..v.marks_len]) |*k| if (k.start == m.start and k.kind == m.kind) {
            k.* = m;
            return;
        };
        if (v.marks_len < max_marks) {
            v.marks[v.marks_len] = m;
            v.marks_len += 1;
        } else {
            v.marks[v.marks_next] = m;
            v.marks_next = (v.marks_next + 1) % max_marks;
        }
    }

    /// The last cluster boundary on the line starting at `start` at or
    /// before column `col`, or before byte `start + at`, whichever comes
    /// first; walked from a mark near it, nothing copied.
    // ponytail: the first walk to a place far into a gigabyte line reads
    // up to it (seconds); later frames start from the mark it leaves.
    // Columns in pixels are f32, exact to 16M; past that the view can't
    // reach (#207).
    fn walkTo(v: *View, start: usize, col: usize, at: usize, kind: Kind) Mark {
        const b = &v.editor.buffer;
        var m = v.markFor(start, col, at);
        m.kind = kind;
        var c: lines.Clusters = .init(&b.text, start + m.at, start +| at);
        while (true) {
            const before = c.pos;
            const g = c.next() orelse break;
            if (g[0] == '\n' or std.mem.eql(u8, g, "\r\n")) break;
            const n = lines.advance(m.col, g);
            if (n > col) break;
            v.walked += c.pos - before;
            m.col = n;
            m.at = c.pos - start;
        }
        v.remember(m);
        return m;
    }

    /// `columnOf(at)` for the first caret, cached.
    fn caretColumn(v: *View, arena: std.mem.Allocator, at: usize) !usize {
        const ops = v.editor.buffer.log.items.len;
        if (v.caret_column) |c| if (c.at == at and c.ops == ops) return c.column;
        const column = try v.columnOf(arena, at);
        v.caret_column = .{ .at = at, .ops = ops, .column = column };
        return column;
    }

    /// The column offset `at` is at on its line (walked from a mark).
    fn columnOf(v: *View, arena: std.mem.Allocator, at: usize) !usize {
        _ = arena;
        const start = v.editor.buffer.text.lineStartAt(at);
        return v.walkTo(start, std.math.maxInt(usize), at - start, .point).col;
    }

    /// Whether the carets show now: they blink at the desktop's pace
    /// (`Frame.system`, else GTK's 1200 ms) for `blink_timeout_ms` after
    /// the last input or caret move, the window focused and nothing
    /// selected; otherwise they hold still, shown. Asks a frame for the
    /// next change. As zui's text fields blink theirs (text_input.zig's
    /// `caretOn`, private in zui v0.5.0).
    fn caretsOn(v: *View, f: *zui.Ui.Frame, sel: *const Editor.Selections, b: *const Buffer) bool {
        var hash: std.hash.Wyhash = .init(0);
        var selected = false;
        for (0..sel.list.items.len) |k| {
            const lo, const hi = sel.range(b, k);
            selected = selected or lo != hi;
            hash.update(std.mem.asBytes(&sel.caret(b, k)));
        }
        const carets = hash.final();
        var input = carets != v.blink_carets;
        for (f.events) |e| switch (e) {
            .key, .text, .pointer_button => input = true,
            else => {},
        };
        v.blink_carets = carets;
        if (input or v.blink_from == null) v.blink_from = f.time_ms;
        const period: i64 = f.system.caret_blink_ms orelse 1200;
        const half = @divTrunc(period, 2);
        if (!(f.system.caret_blink orelse true) or !f.focused or selected or half <= 0) return true;
        const elapsed = @max(0, f.time_ms - v.blink_from.?);
        if (elapsed >= blink_timeout_ms) return true;
        const next: u32 = @intCast(@min(half - @mod(elapsed, half), blink_timeout_ms - elapsed));
        f.redraw_in = @min(f.redraw_in orelse next, next);
        return @mod(@divTrunc(elapsed, half), 2) == 0;
    }

    /// Scrolls so the first caret shows, with a column and the scrollbar's
    /// room to spare; widens the content when the caret is past it.
    fn reveal(v: *View, f: *zui.Ui.Frame, scroll: *zui.Scroll, bounds: *zui.Scroll.Bounds, pad: f32) !void {
        const b = &v.editor.buffer;
        const caret = (try v.editor.selectionsOf(Buffer.local)).caret(b, 0);
        const g = v.geometry;
        // The caret's x in columns: on a line with right-to-left text,
        // where it is drawn.
        var col = try v.columnOf(f.arena, caret);
        const start = b.text.lineStartAt(caret);
        if (try v.laidLine(f, start, font_size * g.scale, g.column_w)) |laid| {
            const x = zui.text.hit.caretAt(&laid.run, laid.text, v.placeOf(caret, start, laid.text.len));
            col = @intFromFloat(std.math.clamp(@floor(x / g.column_w), 0, 1 << 24));
            v.widest = @max(v.widest, columnsOf(laid.run.width, g.column_w));
        }
        v.widest = @max(v.widest, col);
        bounds.content_w = @max(bounds.content_w, @as(f64, @floatFromInt(v.widest + 2)) * g.column_w + bounds.bar);
        const view = bounds.view;
        // ponytail: vertically only once lines are counted (the caret's
        // line number is needed).
        if (b.text.lineOf(caret)) |line| {
            const y = pad + @as(f64, @floatFromInt(line)) * g.line_h;
            if (y < scroll.y) scroll.y = y - pad;
            if (y + g.line_h > scroll.y + view.h - bounds.bar) scroll.y = y + g.line_h + pad + bounds.bar - view.h;
        }
        const x = @as(f64, @floatFromInt(col + 1)) * g.column_w;
        if (x < scroll.x + g.column_w) scroll.x = x - g.column_w;
        if (x + g.column_w > scroll.x + view.w - bounds.bar) scroll.x = x + g.column_w + bounds.bar - view.w;
        scroll.x = std.math.clamp(scroll.x, 0, @max(0, bounds.content_w - view.w));
        scroll.y = std.math.clamp(scroll.y, 0, @max(0, bounds.content_h - view.h));
    }

    /// The place of a caret at `at` on the line starting at `start`
    /// (`len` bytes long): on the edge a click put it, if it is still
    /// there.
    fn placeOf(v: *const View, at: usize, start: usize, len: usize) zui.text.hit.Place {
        const t = v.trailing;
        const kept = t != null and t.?.at == at and t.?.ops == v.editor.buffer.log.items.len;
        return .{ .at = @min(at - start, len), .trailing = kept };
    }

    /// The line starting at `start` laid out whole (`Laid`), if it is a
    /// line (not a row the read budget cut), has right-to-left text, and
    /// is at most `max_laid` bytes long; null otherwise.
    fn laidLine(v: *const View, f: *zui.Ui.Frame, start: usize, size: f32, column_w: f32) !?Laid {
        const t = &v.editor.buffer.text;
        if (start > 0 and t.byteAt(start - 1) != '\n') return null;
        // Its end, reading no further than a line can be laid out.
        const limit = start +| (max_laid + 2);
        const end = if (t.nextLineStartBefore(start, limit)) |n| n - 1 else if (limit >= t.len()) t.len() else return null;
        var text = try t.dupe(f.arena, start, end);
        // A '\r' before the '\n' ends the line with it (as `Lines.text`
        // reads it); a lone one ending the file is text.
        if (end < t.len() and text.len > 0 and text[text.len - 1] == '\r') text.len -= 1;
        if (text.len > max_laid) return null;
        return try layOutIfRtl(f, v.faces, text, size, column_w);
    }

    /// Draws `line`, which starts at column `col0` of a line whose
    /// column 0 is at `x`. Lines with right-to-left text are drawn from
    /// their `Laid` instead, short enough ones (`max_laid`).
    /// The highlights of `len` bytes from offset `at`, as colors over
    /// those bytes (0 at `at`); none without syntax.
    fn colorsOf(v: *View, f: *zui.Ui.Frame, at: usize, len: usize) ![]const zui.text.run.Colored {
        const sy = v.syntax orelse return &.{};
        const spans = try sy.highlights.line(f.arena, &v.editor.buffer, at, at + len);
        var out: std.ArrayList(zui.text.run.Colored) = .empty;
        for (spans) |span| {
            const own = (sy.highlights.set.theme.style(span.style) orelse continue).color;
            // High contrast: raised to 7:1, as zui raises its own (#55).
            const c = if (f.theme.level == .aaa) try v.contrasted(f.theme, sy.highlights.set.theme, span.style, own) else own;
            try out.append(f.arena, .{ .start = @intCast(span.start - at), .end = @intCast(span.end - at), .color = c });
        }
        return out.items;
    }

    /// Syntax style `s` (`own` in `theme`) for the frame's high contrast
    /// `ui`: the theme's text color is the frame's text color, any other
    /// raised to 7:1 on its background. Kept per style until the
    /// background changes.
    fn contrasted(v: *View, ui: *const zui.Theme, theme: *const @import("theme.zig").Theme, s: @import("theme.zig").Style, own: zui.Color) !zui.Color {
        const gpa = v.editor.gpa;
        if (!std.meta.eql(v.contrast_bg, ui.colors.background) or v.contrast_theme != theme) {
            v.contrast_cache.clearRetainingCapacity();
            v.contrast_bg = ui.colors.background;
            v.contrast_theme = theme;
        }
        const e = try v.contrast_cache.getOrPut(gpa, s);
        if (!e.found_existing) e.value_ptr.* = if (std.meta.eql(own, theme.ui.colors.text)) ui.colors.text else @import("theme.zig").raised(own, ui.colors.background, 7);
        return e.value_ptr.*;
    }

    /// `colored` (over `line`'s bytes) for the bytes `from..from+len` of
    /// it, moved to start at 0.
    fn colorsIn(arena: std.mem.Allocator, colored: []const zui.text.run.Colored, from: usize, len: usize) ![]const zui.text.run.Colored {
        if (colored.len == 0) return &.{};
        var out: std.ArrayList(zui.text.run.Colored) = .empty;
        for (colored) |c| {
            const s = @max(c.start, from);
            const e = @min(c.end, from + len);
            if (s < e) try out.append(arena, .{ .start = @intCast(s - from), .end = @intCast(e - from), .color = c.color });
        }
        return out.items;
    }

    fn drawLine(v: *const View, f: *zui.Ui.Frame, line: []const u8, col0: usize, x: f32, baseline: f32, size: f32, column_w: f32, left: f32, right: f32, colored: []const zui.text.run.Colored) !void {
        if (!(column_w > 0)) return; // a font without digit widths: nothing to place
        const most: f64 = @floatFromInt(col0 + line.len * lines.tabWidth() + 1);
        const first: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, left) - x) / column_w), 0, most));
        const last: usize = @intFromFloat(std.math.clamp(@ceil((@as(f64, right) - x) / column_w), 0, most));
        // Segments between tabs start at whole columns (tab stops), never
        // at pixels: a fractional `x` (touchpad scrolling) could otherwise
        // make a tab 0 wide. Only ASCII segments are cut to the visible
        // columns, where a column is exactly one glyph. Other segments
        // (combining marks, wide CJK, malformed bytes) are shaped whole,
        // since their glyphs and columns differ, and drawn only where
        // their glyphs reach into the view.
        var column: usize = col0;
        var rest = line;
        var seg_at: usize = 0; // where `rest` starts in `line`
        while (column <= last) {
            const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len;
            const seg = rest[0..tab];
            const width = if (isAscii(seg)) seg.len else lines.columns(seg);
            if (isAscii(seg)) {
                const from = @min(seg.len, first -| column);
                const to = @min(seg.len, (last + 1) -| column);
                if (from < to) {
                    const pen = x + @as(f32, @floatFromInt(column + from)) * column_w;
                    const colors = try colorsIn(f.arena, colored, seg_at + from, to - from);
                    try zui.text.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, seg[from..to], size, .ltr), pen, baseline, f.theme.colors.text, colors, -std.math.inf(f32), std.math.inf(f32));
                }
            } else {
                const pen = x + @as(f32, @floatFromInt(column)) * column_w;
                const colors = try colorsIn(f.arena, colored, seg_at, seg.len);
                try zui.text.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, seg, size, .ltr), pen, baseline, f.theme.colors.text, colors, left, right);
            }
            if (tab == rest.len) break;
            column = ((column + width) / lines.tabWidth() + 1) * lines.tabWidth();
            rest = rest[tab + 1 ..];
            seg_at += tab + 1;
        }
    }
};

/// The part of a line read for drawing: `line`, from offset `start`
/// (column `col`), maybe cut short (`whole` false) past column `last`.
const Part = struct {
    line: []const u8,
    whole: bool,
    start: usize,
    col: usize,
    last: usize,

    /// The column of offset `off` on the line: before what was read is
    /// left of the view (its first column), past it right of the view,
    /// and every column past the right edge is the one just past it.
    fn colOf(p: Part, off: usize) usize {
        if (off <= p.start) return p.col;
        const in = off - p.start;
        const col = if (in <= p.line.len)
            lines.columnsFrom(p.col, p.line[0..in])
        else if (p.whole) lines.columnsFrom(p.col, p.line) else p.last + 1;
        return @min(col, p.last + 1);
    }
};

/// A line with right-to-left text, laid out whole: one run, its bidi
/// levels resolved over the line (UAX #9 resolves a paragraph at a time;
/// a tab doesn't end one), x in pixels from the line's column 0. Its
/// carets, selections and clicks come from hit.zig.
const Laid = struct {
    /// The line, without its ending.
    text: []const u8,
    /// Its glyphs, tabs too: each tab's advance reaches the next tab stop.
    run: zui.text.run.Run,
    /// `run` without the tabs' glyphs: what is drawn.
    shown: zui.text.run.Run,
};

/// Lays `text`, a line with right-to-left text, out as `Laid`, in
/// `f.arena`. Tabs are segment separators: bidi puts them at the
/// paragraph's level (rule L1), so on a left-to-right line each tab
/// segment stays in place, its glyphs together. Each segment is moved
/// to start at its tab stop column, as on other lines.
fn layOut(f: *zui.Ui.Frame, faces: []const zui.text.Face, text: []const u8, size: f32, column_w: f32) error{OutOfMemory}!Laid {
    const r = try f.textRun(faces, text, size, .ltr);
    const glyphs = try f.arena.dupe(zui.text.run.Glyph, r.glyphs);
    const tabs = std.mem.count(u8, text, "\t");
    // Segment k (after k tabs): its column, and its left edge in the run.
    const stop = try f.arena.alloc(f32, tabs + 1);
    const left = try f.arena.alloc(f32, tabs + 1);
    const tab_at = try f.arena.alloc(usize, tabs);
    const tab_x = try f.arena.alloc(f32, tabs); // each tab's glyph, in the run
    var column: usize = 0;
    var seg_start: usize = 0;
    var k: usize = 0;
    for (text, 0..) |c, i| if (c == '\t') {
        stop[k] = @as(f32, @floatFromInt(column)) * column_w;
        tab_at[k] = i;
        column = ((column + lines.columns(text[seg_start..i])) / lines.tabWidth() + 1) * lines.tabWidth();
        seg_start = i + 1;
        k += 1;
    };
    stop[k] = @as(f32, @floatFromInt(column)) * column_w;
    @memset(left, std.math.inf(f32));
    @memset(tab_x, -std.math.inf(f32));
    // Glyphs are in byte order: a glyph's segment is the tabs before it.
    // A tab's glyph is its segment's last, on the right.
    k = 0;
    for (glyphs) |g| {
        while (k < tabs and g.byte > tab_at[k]) k += 1;
        left[k] = @min(left[k], g.x);
        if (text[g.byte] == '\t') tab_x[k] = g.x;
    }
    // Where each segment starts: at its tab stop, or after the tab
    // ending the one before if that reaches further (glyphs from a
    // proportional fallback font wider than their columns).
    const pos = try f.arena.alloc(f32, tabs + 1);
    pos[0] = 0;
    for (1..tabs + 1) |j| {
        const tab_end = tab_x[j - 1] - left[j - 1] + pos[j - 1];
        pos[j] = @max(stop[j], tab_end);
    }
    k = 0;
    var shown: std.ArrayList(zui.text.run.Glyph) = .empty;
    var width: f32 = 0;
    for (glyphs) |*g| {
        while (k < tabs and g.byte > tab_at[k]) k += 1;
        g.x += pos[k] - left[k];
        if (text[g.byte] == '\t') {
            g.advance = @max(0, pos[k + 1] - g.x);
        } else try shown.append(f.arena, g.*);
        width = @max(width, g.x + g.advance);
    }
    return .{
        .text = text,
        .run = .{ .glyphs = glyphs, .width = width, .size = r.size, .len = r.len, .rtl = r.rtl },
        .shown = .{ .glyphs = shown.items, .width = width, .size = r.size, .len = r.len, .rtl = r.rtl },
    };
}

/// `layOut`, if `text` has right-to-left text; null otherwise.
fn layOutIfRtl(f: *zui.Ui.Frame, faces: []const zui.text.Face, text: []const u8, size: f32, column_w: f32) error{OutOfMemory}!?Laid {
    return if (hasRtl(text)) try layOut(f, faces, text, size, column_w) else null;
}

/// Columns `w` pixels take, rounded up.
/// What a find match is drawn in: the accent, a third of the way over
/// the background (opaque, so the text over it keeps its contrast).
/// A highlight's background: the warning color a quarter of the way over
/// the background (opaque, so text over it keeps its contrast; tested in
/// every theme), not a selection's.
fn highlightColor(t: zui.Theme) zui.Color {
    return mixOver(t.colors.background, t.colors.warningColor(), 1, 4);
}

/// `fg` `n` parts in `d` over `bg`, per channel (sRGB, as `matchColor`).
fn mixOver(bg: zui.Color, fg: zui.Color, n: u16, d: u16) zui.Color {
    const of = struct {
        fn of(x: u8, y: u8, a: u16, b: u16) u8 {
            return @intCast((@as(u16, x) * (b - a) + @as(u16, y) * a) / b);
        }
    }.of;
    return .{ .r = of(bg.r, fg.r, n, d), .g = of(bg.g, fg.g, n, d), .b = of(bg.b, fg.b, n, d) };
}

pub fn matchColor(t: zui.Theme) zui.Color {
    const bg = t.colors.background;
    const ac = t.colors.accent;
    const mix = struct {
        fn of(x: u8, y: u8) u8 {
            return @intCast((@as(u16, x) * 2 + @as(u16, y)) / 3);
        }
    }.of;
    return .{ .r = mix(bg.r, ac.r), .g = mix(bg.g, ac.g), .b = mix(bg.b, ac.b) };
}

/// The x spans (absolute) of `from`..`to` on a line drawn from `part`
/// (or laid out, `laid`): pieces where the direction changes; past the
/// line's end, a column for its line break. None for an empty range.
fn xSpans(f: *zui.Ui.Frame, laid: ?*const Laid, part: Part, start: usize, end: usize, row_end: lines.Lines.RowEnd, from: usize, to: usize, text_x: f32, digit: f32) error{OutOfMemory}![]const [2]f32 {
    if (laid) |ll| {
        const a = @min(from -| start, ll.text.len);
        const z = @min(to -| start, ll.text.len);
        const pieces = try zui.text.hit.selection(f.arena, &ll.run, ll.text, a, z);
        const out = try f.arena.alloc([2]f32, pieces.len + 1);
        for (pieces, out[0..pieces.len]) |p, *o| o.* = .{ text_x + p.x0, text_x + p.x1 };
        if (to > end and row_end.breaks) {
            out[pieces.len] = .{ text_x + ll.run.width, text_x + ll.run.width + digit };
            return out;
        }
        return out[0..pieces.len];
    }
    const c0 = if (from <= start) 0 else part.colOf(from);
    const c1 = if (to > end) part.colOf(end) + @intFromBool(row_end.breaks) else part.colOf(to);
    if (c1 <= c0) return &.{}; // both past the right edge
    const out = try f.arena.alloc([2]f32, 1);
    out[0] = .{ text_x + @as(f32, @floatFromInt(c0)) * digit, text_x + @as(f32, @floatFromInt(c1)) * digit };
    return out;
}

/// `xSpans` for a decoration: an empty one takes the column after it.
fn decorationSpans(f: *zui.Ui.Frame, laid: ?*const Laid, part: Part, start: usize, end: usize, row_end: lines.Lines.RowEnd, from: usize, to: usize, text_x: f32, digit: f32) error{OutOfMemory}![]const [2]f32 {
    if (from != to) return xSpans(f, laid, part, start, end, row_end, from, to, text_x, digit);
    const x = if (laid) |ll|
        text_x + zui.text.hit.caretX(&ll.run, ll.text, @min(from -| start, ll.text.len))
    else x: {
        // Left of what was read: left of the view.
        if (from < part.start and part.col > 0) return &.{};
        break :x text_x + @as(f32, @floatFromInt(part.colOf(from))) * digit;
    };
    const out = try f.arena.alloc([2]f32, 1);
    out[0] = .{ x, x + digit };
    return out;
}

/// A decoration's color: the theme's, by tone (audited there: 3:1 for
/// the underlines, text's contrast over the highlight).
fn toneColor(t: zui.Theme, tone: Editor.decoration.Tone) zui.Color {
    return switch (tone) {
        .@"error" => t.colors.invalid,
        .warning => t.colors.warningColor(),
        .info => t.colors.accent,
        .hint => t.colors.text_muted,
        .highlight => highlightColor(t),
    };
}

/// The messages and hints of the decorations at `at`, for screen readers
/// and drawn after the caret's line: "error: expected ';'; hint: = 3",
/// at most `max_message` bytes (the first always, cut if need be).
/// `show_hover`'s answer for the caret, whole, in a popup by it
/// (Escape or a press outside closes it).
// ponytail: plain text, as the server wrote it (Markdown's marks show);
// taller than 60% of the window, it's cut (no scrolling).
fn hoverPopup(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, caret: usize, anchor: zui.DrawList.Rect, text_id: zui.Id) !void {
    if (!sv.hover.popup) return;
    const h = sv.hoverAt(doc, caret) orelse {
        sv.hover.popup = false;
        return;
    };
    const text = try plainHover(f.arena, h.text.?);
    const s = f.scale;
    const pad = @round(f.theme.spacing.sm * s);
    const bar = @round(8 * s);
    const w = @round(@min(f.width * 0.8, 560 * s));
    const c = try zui.widgets.richLabelContent(f, text, &.{}, .{});
    const content_h: f64 = c.height(c.ctx, w - 2 * pad - bar);
    const height: f32 = @floatCast(@round(@min(content_h + 2 * pad, f.height * 0.6)));
    if (try zui.widgets.beginPopup(f, @src(), &sv.hover.popup, anchor, w, height, .{ .role = .tooltip, .label = "Documentation" })) |r| {
        const view: zui.DrawList.Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        const sid = f.id(@src(), 0);
        const sc = try f.state(zui.Scroll, sid);
        const bounds: zui.Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = content_h, .step = 3 * v.geometry.line_h, .bar = bar };
        try sc.update(f, sid, bounds);
        try sc.begin(f, view);
        const res = try zui.widgets.richLabel(f, @src(), .{ .x = view.x, .y = view.y - @as(f32, @floatCast(sc.y)), .w = @max(0, view.w - bar), .h = @floatCast(content_h) }, text, &.{}, .{ .selectable = true });
        try sc.end(f);
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
        v.hover_label = res.id;
        if (v.hover_focus) f.focus(res.id);
        v.hover_focus = false;
        try zui.widgets.endPopup(f);
    }
    // Closed with the keys inside (Escape): back to the text.
    if (!sv.hover.popup) if (f.input) |in| if (in.focused == v.hover_label) f.focus(text_id);
}

/// A hover's text as read and shown: Markdown's code fences left out.
// ponytail: other Markdown marks stay (`**`, `#`); a renderer is #626's.
fn plainHover(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOf(u8, text, "```") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "```")) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    return out.items;
}

/// The first line of `text` with words: not blank, not a Markdown code
/// fence ("```zig").
fn firstTextLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "```")) continue;
        return line;
    }
    return std.mem.trim(u8, text, " \t\r\n");
}

fn decorationsAt(arena: std.mem.Allocator, e: *const Editor, at: usize) error{OutOfMemory}![]const u8 {
    const max = Editor.decoration.max_message;
    var out: std.ArrayList(u8) = .empty;
    var it = e.decorations.in(at, at);
    while (it.next()) |d| {
        for ([_]struct { []const u8, []const u8 }{ .{ @tagName(d.tone), d.message }, .{ "hint", d.hint } }) |part| {
            const word, const text = part;
            if (text.len == 0) continue;
            const sep: []const u8 = if (out.items.len > 0) "; " else "";
            const room = max -| (out.items.len + sep.len + word.len + 2);
            if (room == 0 or (out.items.len > 0 and text.len > room)) return out.items;
            try out.print(arena, "{s}{s}: {s}", .{ sep, word, cutText(text, room) });
        }
    }
    return out.items;
}

/// `text` (valid UTF-8) cut to at most `max` bytes, at a character.
fn cutText(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

/// A tone in words, for people: "Error", "Warning"...
fn toneWord(t: Editor.decoration.Tone) []const u8 {
    return switch (t) {
        .@"error" => "Error",
        .warning => "Warning",
        .info => "Info",
        .hint => "Hint",
        .highlight => "Note",
    };
}

/// Where an underline goes under text of `size` px: its top below the
/// baseline and its thickness, from the font's post table (else made up
/// from the size), as zui's text measures it.
// ponytail: zui's `measure.underline` isn't exported; swala's copy until
// forinda/z-ui#625 is released.
fn underlineAt(font: *const zui.Font, size: f32) struct { top: f32, thickness: f32 } {
    const k = size / @as(f32, @floatFromInt(font.units_per_em));
    const top, const thick = if (font.underline) |u|
        .{ -@as(f32, @floatFromInt(u.position)) * k, @as(f32, @floatFromInt(u.thickness)) * k }
    else
        .{ size / 10, size / 14 };
    // On whole pixels, as zui's text area draws them: crisp.
    return .{ .top = @round(top), .thickness = @max(1, @round(thick)) };
}

/// A decoration's underline from `x0` to `x1`: straight for a hint, else
/// a wave of quadratics kept inside the line (above `bottom`).
// ponytail: zui's text area draws the same wave privately; swala's copy
// until forinda/z-ui#625 exports it.
fn drawUnderline(f: *zui.Ui.Frame, tone: Editor.decoration.Tone, x0: f32, x1: f32, baseline: f32, bottom: f32, u: anytype, color: zui.Color) error{OutOfMemory}!void {
    const t = u.thickness;
    if (tone == .hint) {
        const y = baseline + u.top + t / 2;
        return f.add(.{ .line = .{ .from = .{ .x = x0, .y = y }, .to = .{ .x = x1, .y = y }, .width = t, .color = color } });
    }
    const mid = @min(baseline + u.top + t / 2, bottom - 1.5 * t);
    const half = 3 * t;
    var b = zui.path.Builder.init(f.arena);
    try b.moveTo(.{ .x = x0, .y = mid });
    var x = x0;
    var up = true;
    while (x < x1) : (up = !up) {
        const to = @min(x1, x + half);
        try b.quadTo(.{ .x = (x + to) / 2, .y = if (up) mid - 2 * t else mid + 2 * t }, .{ .x = to, .y = mid });
        x = to;
    }
    // Info dashed: not told from an error or a warning by color alone.
    const dashes: []const f32 = if (tone == .info) try f.arena.dupe(f32, &.{ 3 * t, 2 * t }) else &.{};
    try f.add(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = color }, .stroke = .{ .width = t, .dashes = dashes } } });
}

/// The part of `r` inside `clip`, if any.
fn clipTo(r: zui.DrawList.Rect, clip: zui.DrawList.Rect) ?zui.DrawList.Rect {
    const x0 = @max(r.x, clip.x);
    const y0 = @max(r.y, clip.y);
    const x1 = @min(r.x + r.w, clip.x + clip.w);
    const y1 = @min(r.y + r.h, clip.y + clip.h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// The first of `matches` (sorted) ending after `pos`.
fn firstEndingAfter(matches: []const find.Span, pos: usize) usize {
    var lo: usize = 0;
    var hi = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].end <= pos) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn columnsOf(w: f32, column_w: f32) usize {
    return @intFromFloat(std.math.clamp(@ceil(w / column_w), 0, 1 << 24));
}

/// Whether `text` has anything bidi lays out right to left: what makes
/// `zui.text.run.shape` reorder.
fn hasRtl(text: []const u8) bool {
    if (isAscii(text)) return false;
    var i: usize = 0;
    while (i < text.len) {
        const d = zui.text.utf8.decode(text[i..]);
        i += d.len;
        switch (zui.text.bidi.classOf(d.cp)) {
            .r, .al, .an, .rle, .rlo, .rli, .fsi => return true,
            else => {},
        }
    }
    return false;
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

test "tabs stop at whole columns, whatever the fractional start" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(std.testing.allocator, "");
    defer editor.deinit();
    var view = try View.init(std.testing.allocator, &faces, &editor);
    defer view.deinit();
    const digit = zui.text.width(&faces, "0", 14);
    // Sweep many fractional starts: float tab stops misplace a tab only
    // at a few of them (#48 review: 23 in 20 000).
    var x: f32 = 31.3;
    while (x < 31.3 + 20_000 * 0.0137) : (x += 0.0137) {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "abcd\tz", 0, x, 20, 14, digit, 0, 800, &.{});
        const glyphs = f.list.commands.items;
        try std.testing.expectEqual(5, glyphs.len);
        // z sits at column 8: a full tab after "abcd", never 0 wide.
        try std.testing.expectApproxEqAbs(x + 8 * digit, glyphs[4].glyph.x, 0.001);
    }
}

test "only the visible columns of a long line are drawn" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(std.testing.allocator, "");
    defer editor.deinit();
    var view = try View.init(std.testing.allocator, &faces, &editor);
    defer view.deinit();
    const digit = zui.text.width(&faces, "0", 14);
    var line: [10_000]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = '0' + @as(u8, @intCast(i % 10));
    // Scrolled 5000 columns right; the viewport spans x 100..300.
    const x = 100 - 5000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, &line, 0, x, 20, 14, digit, 100, 300, &.{});
    const glyphs = f.list.commands.items;
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expectApproxEqAbs(x + 5000 * digit, glyphs[0].glyph.x, 0.001);
}

fn testView(ui: *zui.Ui, font: *const zui.Font, faces: *[1]zui.text.Face) !View {
    faces.* = .{.{ .font = font, .id = try ui.glyphs.addFont(font.*) }};
    // Only drawLine is used: no editor, no lines.
    return .{ .faces = faces, .editor = undefined, .lines = undefined, .keymap = undefined, .widest = 0 };
}

/// x of every glyph drawLine emits.
fn glyphXs(f: *const zui.Ui.Frame, out: []f32) []f32 {
    var n: usize = 0;
    for (f.list.commands.items) |c| {
        out[n] = c.glyph.x;
        n += 1;
    }
    return out[0..n];
}

test "non-ASCII segments are drawn whole: combining marks aren't columns" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    const e = "e\u{301}"; // e + combining acute: 2 code points, 1 wide
    const line = e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e; // 10 wide, 20 code points
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 0, 20, 14, digit, 0, 10.5 * digit, &.{});
    try std.testing.expectEqual(20, f.list.commands.items.len);
}

test "a long non-ASCII line draws only what the view shows" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var buf: [10_000]u8 = undefined; // é ×5000: one column, two bytes each
    for (0..5000) |i| buf[2 * i ..][0..2].* = "\u{e9}".*;
    const line: []const u8 = &buf;
    // Scrolled 2000 columns right; the viewport spans x 100..300.
    const x = 100 - 2000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, x, 20, 14, digit, 100, 300, &.{});
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    const glyphs = f.list.commands.items;
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expect(glyphs[0].glyph.x + digit > 100);
    try std.testing.expect(glyphs[glyphs.len - 1].glyph.x < 300);
}

test "the last visible letter keeps its combining mark" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // The right edge cuts the second e, then falls on its end: its accent
    // (zero advance, pen at the e's end) is drawn either way.
    for ([_]f32{ 1.5, 2 }) |cols| {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "e\u{301}e\u{301}e\u{301}", 0, 0, 20, 14, digit, 0, cols * digit, &.{});
        try std.testing.expectEqual(4, f.list.commands.items.len);
    }
}

test "scrolling sideways moves text, never reflows it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // ASCII cut inside a segment before a tab; malformed bytes and a
    // combining mark in another segment.
    const line = "abcdefgh\tz\x80\x80e\u{301}\tend";
    var all: [64]f32 = undefined;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 0, 20, 14, digit, 0, 800, &.{});
    const unscrolled = glyphXs(&f, &all);
    var some: [64]f32 = undefined;
    var g = try ui.begin(800, 100, 1);
    try view.drawLine(&g, line, 0, 0, 20, 14, digit, 6.5 * digit, 800, &.{}); // inside column 6
    const scrolled = glyphXs(&g, &some);
    // Every glyph still drawn sits where it did unscrolled.
    try std.testing.expectEqual(unscrolled.len - 6, scrolled.len); // "abcdef" cut
    for (scrolled, unscrolled[6..]) |a, b| try std.testing.expectApproxEqAbs(b, a, 0.001);
}

test "a font without a digit width draws nothing and doesn't crash" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, "abc", 0, -50, 20, 14, 0, 0, 800, &.{});
    try std.testing.expectEqual(0, f.list.commands.items.len);
}

test "swala runs headless: draws a file, and a scroll moves it" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    // A full first line, then many empty ones to scroll through.
    const newlines: [200]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    const gutter = zui.Bitmap.pack(zui.Theme.dark.colors.surface);
    try std.testing.expectEqual(gutter, w.bitmap().get(1, 60));
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

/// A command as JSON (`{"name": {arguments}}`) through the registry.
fn runJsonForTest(v: *View, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    _ = try @import("commands.zig").run(v, arena.allocator(), Buffer.local, value.object.keys()[0], value.object.values()[0]);
}

test "set_option changes the view: no line numbers hides the gutter, the tab width moves tab stops" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "\tx\n");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    defer lines.setTabWidth(4);
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"line_numbers\", \"value\": false}}");
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 2}}");
    try std.testing.expectEqual(2, lines.tabWidth());
    // The scroll range follows a wider tab.
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 16}}");
    try std.testing.expectEqual(17, view.widest);
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 2}}");
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 99}}"));
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {\"name\": \"nope\", \"value\": 1}}"));
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {}}"));
    // Editor commands go on to the editor.
    try runJsonForTest(&view, "{\"insert\": {\"text\": \"a\"}}");
    try std.testing.expectEqual(2, view.options.tab_width);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    try std.testing.expectEqual(bg, w.bitmap().get(1, 60)); // no gutter
}

test "a key bound to set_option in keymap.json changes the option" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    defer lines.setTabWidth(4);
    try std.testing.expectEqual(0, try view.keymap.apply("{ \"ctrl+l\": { \"set_option\": { \"name\": \"line_numbers\", \"value\": false } } }", "keymap.json"));
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.inject(.{ .key = .{ .key = .l, .code = 38, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!view.options.line_numbers);
    try std.testing.expectEqual(1, editor.buffer.text.len()); // nothing typed
}

test "swala draws in the Ui's theme: light shows light" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.theme = .light;
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "light");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    const c = zui.Theme.light.colors;
    try std.testing.expectEqual(zui.Bitmap.pack(c.surface), w.bitmap().get(1, 60)); // the gutter
    try std.testing.expectEqual(zui.Bitmap.pack(c.background), w.bitmap().get(250, 100));
}

/// Whether anything but the background shows in the text area's top
/// 20 rows (the first line's glyphs), right of the gutter.
fn inkInTopRows(b: zui.Bitmap, bg: u32) bool {
    var y: i32 = 0;
    while (y < 20) : (y += 1) {
        var x: i32 = 100;
        while (x < 250) : (x += 1) if (b.get(x, y) != bg) return true;
    }
    return false;
}

test "swala describes itself: window, line numbers, and which lines the text shows" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [99]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "fn main() {}" ++ newlines);
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const n = ui.semantics;
    try std.testing.expectEqual(4, n.len);
    try std.testing.expectEqual(.window, n[0].role);
    try std.testing.expectEqual(.group, n[1].role);
    try std.testing.expectEqualStrings("line numbers", n[1].label);
    try std.testing.expectEqual(.document, n[2].role);
    try std.testing.expectEqualStrings("lines 1-7 of 100; line 1, column 1", n[2].value);
    try std.testing.expectEqual(0, n[2].parent.?);
    try std.testing.expectEqual(.scrollbar, n[3].role);
    try std.testing.expectEqualStrings("vertical", n[3].label);
    try std.testing.expectEqual(2, n[3].parent.?);

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 340 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    // Lines are 19 px (JetBrains Mono at 14 px), after 4 px of padding.
    try std.testing.expectEqualStrings("lines 18-24 of 100; line 1, column 1", ui.semantics[2].value);
    try std.testing.expect(ui.semantics[2].state.hovered);
}

test "before a big file's lines are counted, swala scrolls by estimate and shows no line numbers" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [200]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer editor.deinit();
    @import("rope.zig").forgetCounts(&editor.buffer.text);
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    try std.testing.expectEqualStrings("counting lines", ui.semantics[2].value);
    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));
    // No numbers in the gutter: an estimated number would be wrong.
    const gutter = zui.Bitmap.pack(zui.Theme.dark.colors.surface);
    var y: i32 = 0;
    while (y < 120) : (y += 1) {
        var x: i32 = 0;
        while (x < 20) : (x += 1) try std.testing.expectEqual(gutter, w.bitmap().get(x, y));
    }

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

/// swala on a headless window over `text`, for the editing tests.
const Harness = struct {
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    editor: Editor,
    view: View,
    w: zui.headless.Window,

    fn init(h: *Harness, text: []const u8) !void {
        const gpa = std.testing.allocator;
        h.font = try zui.Font.parse(zui.fonts.mono);
        h.ui = zui.Ui.init(gpa);
        h.faces = .{.{ .font = &h.font, .id = try h.ui.glyphs.addFont(h.font) }};
        h.ui.faces = &h.faces; // widgets' font (the find bar's), as main sets it
        // The find bar shows at once, not sliding in over frames.
        h.ui.reduced_motion = true;
        h.ui.confirm_close = true; // as main sets it (#60)
        h.editor = try Editor.init(gpa, text);
        h.view = try View.init(gpa, &h.faces, &h.editor);
        h.w = try .open(gpa, 300, 120, 1);
        try h.frame();
    }

    fn deinit(h: *Harness) void {
        h.w.close();
        h.view.deinit();
        h.editor.deinit();
        h.ui.deinit();
    }

    fn frame(h: *Harness) !void {
        try h.ui.run(std.testing.io, &h.w, &h.view, View.build);
    }

    /// A close asked for (Alt+F4), with time left after it: at the end
    /// of a headless window's time a close is final, not asked.
    fn askClose(h: *Harness) void {
        h.w.advance(1000);
        h.w.inject(.close);
    }

    fn key(h: *Harness, k: zui.Key, mods: zui.Mods) void {
        h.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = true } });
        h.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = false } });
    }

    fn contents(h: *Harness) ![]u8 {
        return h.view.editor.text(std.testing.allocator); // the editor shown
    }

    fn range(h: *Harness, i: usize) struct { usize, usize } {
        const s = h.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        return s.range(&h.view.editor.buffer, i);
    }

    /// Pixel position of column `col` on line `line` (middle of the line).
    fn at(h: *Harness, line: usize, col: usize) zui.Event.Point {
        const g = h.view.geometry;
        return .{
            .x = g.text_x + @as(f32, @floatFromInt(col)) * g.column_w,
            .y = @floatCast(g.line0_y + (@as(f64, @floatFromInt(line)) + 0.5) * g.line_h),
        };
    }

    /// Clicks the middle of last frame's node `role` named `label`.
    fn clickNode(h: *Harness, role: zui.semantics.Role, label: []const u8) void {
        const b = nodeOf(&h.ui, role, label).?.bounds;
        h.click(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 });
    }

    fn click(h: *Harness, p: zui.Event.Point) void {
        h.w.inject(.{ .pointer_motion = p });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
    }

    /// A frame built with no events, for looking at what it draws.
    fn built(h: *Harness) !zui.Ui.Frame {
        var f = try h.ui.begin(300, 120, 1);
        try h.view.build(&f);
        try f.end();
        return f;
    }

    /// x of visual column `col` (fractional) of the text.
    fn colX(h: *Harness, col: f32) f32 {
        return h.view.geometry.text_x + col * h.view.geometry.column_w;
    }

    /// A point on line `line` at visual column `col` (fractional).
    fn atX(h: *Harness, line: usize, col: f32) zui.Event.Point {
        var p = h.at(line, 0);
        p.x = h.colX(col);
        return p;
    }

    /// Whether the first caret is drawn: the pixel in the middle of its
    /// place has the caret's color (drawn over the text).
    fn caretShown(h: *Harness) bool {
        const g = h.view.geometry;
        const b = &h.view.editor.buffer;
        const sel = h.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        const head = sel.caret(b, 0);
        const line = b.text.lineOf(head).?;
        const col = head - b.text.lineStartAt(head);
        const x: i32 = @intFromFloat(@round(g.text_x + @as(f32, @floatFromInt(col)) * g.column_w));
        const y: i32 = @intFromFloat(g.line0_y + (@as(f64, @floatFromInt(line)) + 0.5) * g.line_h);
        return h.w.bitmap().get(x, y) == zui.Bitmap.pack(zui.Theme.dark.colors.caret);
    }

    fn shows(h: *Harness, c: zui.Color) bool {
        const want = zui.Bitmap.pack(c);
        const b = h.w.bitmap();
        var y: i32 = 0;
        while (y < b.height) : (y += 1) {
            var x: i32 = 0;
            while (x < b.width) : (x += 1) if (b.get(x, y) == want) return true;
        }
        return false;
    }
};

test "keys and text typed into swala edit the buffer; caret and selection are drawn" {
    var h: Harness = undefined;
    try h.init("hello\nworld");
    defer h.deinit();
    try std.testing.expect(h.shows(zui.Theme.dark.colors.caret));
    h.key(.end, .{});
    h.w.inject(.{ .text = .init("!") });
    h.key(.down, .{});
    h.key(.left, .{ .shift = true });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("hello!\nworld", t);
    try std.testing.expectEqual(.{ 11, 12 }, h.range(0));
    try std.testing.expect(h.shows(zui.Theme.dark.colors.selection));
    try std.testing.expectEqualStrings("lines 1-2 of 2; line 2, column 5", docNode(&h.ui).value);
}

test "Enter, Tab, Backspace, Delete, word moves, undo and redo" {
    var h: Harness = undefined;
    try h.init("foo bar");
    defer h.deinit();
    h.key(.right, .{ .ctrl = true }); // after foo
    h.key(.enter, .{});
    h.key(.tab, .{});
    h.key(.delete, .{}); // the space
    h.key(.backspace, .{}); // the tab
    try h.frame();
    var t = try h.contents();
    try std.testing.expectEqualStrings("foo\nbar", t);
    std.testing.allocator.free(t);
    // Three steps: the typing ("\n\t"), then each delete.
    for (0..3) |_| h.key(.z, .{ .ctrl = true });
    try h.frame();
    t = try h.contents();
    try std.testing.expectEqualStrings("foo bar", t);
    std.testing.allocator.free(t);
    h.key(.z, .{ .ctrl = true, .shift = true });
    try h.frame();
    t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expect(!std.mem.eql(u8, "foo bar", t));
}

test "a click places the caret, a drag selects, Alt+click adds a cursor" {
    var h: Harness = undefined;
    try h.init("hello\nworld");
    defer h.deinit();
    h.click(h.at(1, 3));
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));

    const from = h.at(0, 1);
    const to = h.at(1, 2);
    h.w.inject(.{ .pointer_motion = from });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = to });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = to.x, .y = to.y } });
    try h.frame();
    try std.testing.expectEqual(.{ 1, 8 }, h.range(0));

    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = true } });
    h.click(h.at(1, 4));
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 10, 10 }, h.range(1));
}

test "no caret in a window that isn't focused" {
    var h: Harness = undefined;
    try h.init("hello");
    defer h.deinit();
    h.w.activated = false;
    h.w.advance(16);
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.caret));
}

test "typing past the bottom scrolls the caret into view" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    for (0..30) |_| h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, docNode(&h.ui).value, "lines 2"));
    try std.testing.expect(std.mem.endsWith(u8, docNode(&h.ui).value, "line 31, column 1"));
}

test "a selection on a long line read only in part draws without overflowing" {
    var long: [10_000]u8 = undefined;
    @memset(&long, 'a');
    var h: Harness = undefined;
    try h.init(long ++ "\nb");
    defer h.deinit();
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 200, .head = 10_002 } });
    h.w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try h.frame();
}

test "Shift+click keeps a backward selection's tail" {
    var h: Harness = undefined;
    try h.init("hello world");
    defer h.deinit();
    h.key(.end, .{});
    for (0..5) |_| h.key(.left, .{ .shift = true });
    try h.frame();
    h.w.inject(.{ .key = .{ .key = .shift_left, .code = 0, .pressed = true } });
    h.click(h.at(0, 2));
    h.w.inject(.{ .key = .{ .key = .shift_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 2, 11 }, h.range(0));
}

test "before lines are counted, a click lands on the line drawn under it" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendNTimes(std.testing.allocator, 'M', 100);
    for (0..200) |_| try text.appendSlice(std.testing.allocator, "\nx");
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    @import("rope.zig").forgetCounts(&h.editor.buffer.text);
    h.w.advance(16);
    try h.frame();
    h.click(h.at(3, 0));
    h.w.advance(16);
    try h.frame();
    try std.testing.expectEqual(.{ 105, 105 }, h.range(0)); // line 3: "M"×100, "\nx", "\nx", "\n" → 105
}

test "Ctrl+C copies the selection, Ctrl+X cuts it, Ctrl+V pastes" {
    var h: Harness = undefined;
    try h.init("hello world");
    defer h.deinit();
    const ctrl: zui.Mods = .{ .ctrl = true };
    h.key(.end, .{ .shift = true }); // select all of it, from the start
    // A key's text comes right after it: dropped, as the keymap took it.
    h.w.inject(.{ .key = .{ .key = .c, .code = 0, .mods = ctrl, .pressed = true } });
    h.w.inject(.{ .text = .init("c") });
    h.w.inject(.{ .key = .{ .key = .c, .code = 0, .mods = ctrl, .pressed = false } });
    try h.frame();
    try std.testing.expectEqualStrings("hello world", h.w.clipboard().?);

    try h.editor.run(Editor.Buffer.local, .{ .select = .{ .tail = 0, .head = 5 } });
    h.key(.x, ctrl);
    try h.frame();
    try std.testing.expectEqualStrings("hello", h.w.clipboard().?);
    var got = try h.contents();
    try std.testing.expectEqualStrings(" world", got);
    std.testing.allocator.free(got);

    h.key(.end, .{});
    h.key(.v, ctrl);
    try h.frame();
    got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(" worldhello", got);

    // Cutting with nothing selected leaves the text alone.
    h.key(.x, ctrl);
    try h.frame();
    const same = try h.contents();
    defer std.testing.allocator.free(same);
    try std.testing.expectEqualStrings(" worldhello", same);
    try std.testing.expectEqualStrings("hello", h.w.clipboard().?);
}

test "a click at the text's right edge, under the overlay scrollbar's track, places the caret" {
    var h: Harness = undefined;
    var text: [40 * 6]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * 6 ..][0..6], "abcde\n"); // 40 lines: a vertical bar
    try h.init(&text);
    defer h.deinit();
    const p = h.at(2, 0);
    const top = h.view.geometry.line0_y;
    const edge: f32 = @floatFromInt(h.w.reported_size.width - 3);
    h.w.inject(.{ .pointer_motion = .{ .x = edge, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge, .y = p.y } });
    try h.frame();
    try std.testing.expectEqual(.{ 2 * 6 + 5, 2 * 6 + 5 }, h.range(0)); // the end of line 2
    try std.testing.expectEqual(top, h.view.geometry.line0_y); // not scrolled
}

test "an input method sees the caret and shows what it composes there" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.right, .{});
    try h.frame();
    const area = h.w.text_area.?;
    try std.testing.expectEqual(@round(h.at(0, 1).x), area.x);
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.accent));

    h.w.inject(.{ .preedit = .init("にほ", 6) });
    try h.frame();
    try std.testing.expect(h.shows(zui.Theme.dark.colors.accent));
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ab", text); // composing types nothing

    // A key the keymap takes, then the input method's commit: it types.
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .preedit = .{} });
    h.w.inject(.{ .text = .init("日本") });
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.accent));
    const typed = try h.contents();
    defer std.testing.allocator.free(typed);
    try std.testing.expectEqualStrings("a日本b", typed);
}

test "the input method stays on with the caret scrolled away, and an unchanged preedit doesn't scroll back" {
    var h: Harness = undefined;
    var text: [40 * 6]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * 6 ..][0..6], "abcde\n");
    try h.init(&text);
    defer h.deinit();
    h.w.inject(.{ .pointer_enter = .{ .x = 100, .y = 50 } });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 400 } });
    try h.frame();
    const top = h.view.geometry.line0_y;
    try std.testing.expect(top < 0); // scrolled: the caret on line 0 is off-screen
    try std.testing.expect(h.w.text_area != null);
    h.w.inject(.{ .preedit = .{} });
    try h.frame();
    try std.testing.expectEqual(top, h.view.geometry.line0_y);
}

test "Ctrl+S saves the document; the title shows when it is modified" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hi" });
    var doc = try Document.open(gpa, std.testing.io, tmp.dir, "a.txt");
    defer doc.deinit();
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var view = try View.init(gpa, &faces, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("a.txt - swala", w.title());

    w.inject(.{ .text = .init("!") });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("● a.txt - swala", w.title());

    w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("a.txt - swala", w.title());
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("!hi", try tmp.dir.readFile(std.testing.io, "a.txt", &buf));
}

test "keys go through the keymap: a chord runs, and its keys type nothing" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    try h.view.keymap.bind("ctrl+k x", .{ .command = .{ .move = .{ .motion = .doc_end } } });
    h.w.inject(.{ .key = .{ .key = .k, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .key = .{ .key = .x, .code = 0, .pressed = true } });
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("abc", t);
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
}

test "a caret far into a long line is drawn and clicked from the columns in view, tab stops kept" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // 9 bytes a piece: tabs land on different stops piece by piece.
    for (0..1 << 17) |_| try text.appendSlice(gpa, "abc\tdefgh");
    const line_len = text.items.len;
    try text.appendSlice(gpa, "\nz");
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    try h.frame();
    var want: [64]u8 = undefined;
    const cols = lines.columns(text.items[0..line_len]);
    try std.testing.expect(std.mem.endsWith(u8, docNode(&h.ui).value, try std.fmt.bufPrint(&want, "line 1, column {d}", .{cols + 1})));
    // A frame reads from a column near the view, not the line's start.
    var before = h.view.walked;
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
    // Steps and clicks near the caret, with the view where it is: a
    // keystroke costs what it reads near the view, not the line.
    before = h.view.walked;
    h.key(.left, .{});
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
    // A click on the 'f' of the last piece lands on it.
    const f_at = line_len - 3;
    before = h.view.walked;
    h.click(h.at(0, lines.columns(text.items[0..f_at])));
    try h.frame();
    try std.testing.expectEqual(.{ f_at, f_at }, h.range(0));
    try std.testing.expect(h.view.walked - before < 64 << 10);
}

test "many long lines scrolled far right each keep their mark" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..100) |_| {
        try text.appendNTimes(gpa, 'x', 20_000);
        try text.append(gpa, '\n');
    }
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.w.close();
    h.w = try .open(gpa, 300, 2000, 1); // 100 rows show
    h.key(.end, .{});
    try h.frame();
    const before = h.view.walked;
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
}

test "a caret scrolled out of view to the left isn't drawn at the edge" {
    var long: [5000]u8 = undefined;
    @memset(&long, 'x');
    var h: Harness = undefined;
    try h.init(&long);
    defer h.deinit();
    h.w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    h.w.inject(.{ .scroll = .{ .x = 20 * h.view.geometry.column_w, .y = 0, .source = .finger } });
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.caret));
}

test "a click after an edit in the same frame lands where it was aimed" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.w.inject(.{ .text = .init("X") }); // caret at 0: "Xa\nb\nc"
    h.click(h.at(1, 0)); // the start of "b", as drawn before the edit
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Typed at a row's start, then that row's start clicked: the new text
    // is on the row, the caret before it.
    h.w.inject(.{ .text = .init("Y") }); // "Xa\nYb\nc"
    h.click(h.at(1, 0));
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Enter at a row's start, then a click after its "b" as drawn: the
    // row moved down a line, past the new line break.
    h.w.inject(.{ .text = .init("\n") }); // "Xa\n\nYb\nc"
    h.click(h.at(1, 2));
    try h.frame();
    try std.testing.expectEqual(.{ 6, 6 }, h.range(0));
}

test "a click on a cluster longer than the read budget lands on its edge" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, 'e');
    for (0..3000) |_| try text.appendSlice(gpa, "\u{301}");
    try text.append(gpa, 'x');
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.click(h.at(0, 1));
    try h.frame();
    try std.testing.expectEqual(.{ 6001, 6001 }, h.range(0));
}

test "a click then typing in one frame types at the click" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.click(h.at(1, 0)); // before "b"
    h.w.inject(.{ .text = .init("Z") });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("a\nZb\nc", text);
}

test "a wheel then a click in one frame lands on the line drawn under the pointer" {
    var text: [60]u8 = undefined;
    for (0..30) |i| {
        text[2 * i] = 'a' + @as(u8, @intCast(i % 26));
        text[2 * i + 1] = '\n';
    }
    var h: Harness = undefined;
    try h.init(&text);
    defer h.deinit();
    const p = h.at(1, 0); // line 1, as drawn
    h.w.inject(.{ .pointer_enter = p });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 1, .steps_y = 1, .source = .wheel } });
    h.click(p);
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
}

test "a click after a scale change in the same frame lands on the line drawn under it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd\ne\nf\ng\nh");
    defer h.deinit();
    const p = h.at(1, 0); // line 1, as drawn at scale 1
    try h.w.resize(600, 240, 2);
    h.click(.{ .x = 2 * p.x, .y = 2 * p.y }); // the same spot, in the new scale's pixels
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
}

test "Ctrl+V while another app's text is read pastes it once it is in" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    var got = try h.contents();
    try std.testing.expectEqualStrings("ab", got); // nothing yet
    std.testing.allocator.free(got);
    h.w.releasePaste();
    try h.frame();
    got = try h.contents();
    try std.testing.expectEqualStrings("abXY", got);
    std.testing.allocator.free(got);
    // A paste event no Ctrl+V asked for pastes nothing.
    h.w.inject(.paste);
    try h.frame();
    got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("abXY", got);
}

test "a paste event for an earlier read doesn't use up a Ctrl+V still waiting" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.paste); // a read the selection changed under: its text is gone
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("abXY", got);
}

/// The rects of color `c` in `f`.
fn rectsOf(f: *const zui.Ui.Frame, c: zui.Color, out: []zui.DrawList.Rect) []zui.DrawList.Rect {
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, c) and n < out.len) {
        out[n] = cmd.rect.rect;
        n += 1;
    };
    return out[0..n];
}

/// x of the first glyph `glyph` drawn in `f`.
fn glyphAt(f: *const zui.Ui.Frame, glyph: u16) ?f32 {
    // Below the menu bar: its titles' letters aren't the text's.
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.glyph == glyph and cmd.glyph.y > menu_bar.height(f)) return cmd.glyph.x;
    return null;
}

/// "ab ", Hebrew alef, bet, gimel, " cd": shown as "ab גבא cd", the
/// Hebrew right to left. Bytes: a 0, b 1, space 2, alef 3, bet 5,
/// gimel 7, space 9, c 10, d 11. The mono font has no Hebrew: each
/// letter is its missing glyph, one column wide, so columns stay exact.
const rtl_line = "ab \u{5d0}\u{5d1}\u{5d2} cd";

test "on a line with right-to-left text, carets and selections are where its glyphs are" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // Before bet: between alef (column 5) and bet (column 4).
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 5, .head = 5 } });
    var f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expectEqual(@round(h.colX(5)), carets[0].x);
    // Alef and bet: columns 4 and 5.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 3, .head = 7 } });
    f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(1, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(4), sel[0].x, 0.01);
    try std.testing.expectApproxEqAbs(2 * h.view.geometry.column_w, sel[0].w, 0.01);
}

test "a selection on right-to-left text across a direction change is drawn in pieces" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // "b" and alef: column 1, and column 5.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 1, .head = 5 } });
    const f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(2, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(1), sel[0].x, 0.01);
    try std.testing.expectApproxEqAbs(2 * h.view.geometry.column_w, sel[0].w, 0.01); // "b "
    try std.testing.expectApproxEqAbs(h.colX(5), sel[1].x, 0.01);
    try std.testing.expectApproxEqAbs(h.view.geometry.column_w, sel[1].w, 0.01);
}

test "a click on right-to-left text lands on the cluster under it; the caret stays on the edge clicked" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    // Alef's right half (its leading half, right to left): before it.
    h.click(h.atX(0, 5.8));
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Gimel's left half: after it, the caret on gimel's left edge
    // (column 3), not where the space after it starts (column 6).
    h.click(h.atX(0, 3.2));
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));
    var buf: [8]zui.DrawList.Rect = undefined;
    var f = try h.built();
    var carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(3)), carets[0].x);
    // A key moves the caret on: the edge clicked no longer holds.
    h.key(.right, .{});
    h.key(.left, .{});
    try h.frame();
    f = try h.built();
    carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(6)), carets[0].x);
}

test "levels are resolved over the whole line: an override goes on past a tab" {
    var h: Harness = undefined;
    // Right-to-left override, "ab", tab, "cd": both shown reversed.
    try h.init("\u{202e}ab\tcd");
    defer h.deinit();
    const f = try h.built();
    const c = glyphAt(&f, h.font.glyphIndex('c')).?;
    const d = glyphAt(&f, h.font.glyphIndex('d')).?;
    try std.testing.expect(d < c);
    // Still at the tab stop: column 4 and 5.
    try std.testing.expectApproxEqAbs(h.colX(4), d, 0.01);
}

test "the caret on a right-to-left line is scrolled into view where it is drawn" {
    var h: Harness = undefined;
    // 60 Hebrew letters: wider than the window. The caret at the start
    // shows at the line's right end.
    var text: [120]u8 = undefined;
    for (0..60) |i| text[2 * i ..][0..2].* = "\u{5d0}".*;
    try h.init(&text);
    defer h.deinit();
    h.key(.right, .{});
    h.key(.left, .{});
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expect(carets[0].x > 0 and carets[0].x < 300);
}

test "a selection past the end of a right-to-left line takes a column for its line break" {
    var h: Harness = undefined;
    try h.init(rtl_line ++ "\r\nz");
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // "d", the line break, "z".
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 11, .head = 15 } });
    const f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(3, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(8), sel[0].x, 0.01); // "d"
    try std.testing.expectApproxEqAbs(h.colX(9), sel[1].x, 0.01); // the break
    try std.testing.expectApproxEqAbs(h.view.geometry.column_w, sel[1].w, 0.01);
}

test "a right-to-left line scrolled past its Hebrew is still drawn as laid out, the caret in view" {
    var h: Harness = undefined;
    // In view after End: only digits, but they are laid out with the
    // alef (right to left, around them): digits at columns 11-50, alef
    // at 52.
    try h.init("aaaaaaaaaa \u{5d0} 1234567890123456789012345678901234567890");
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    const f = try h.built();
    try std.testing.expectApproxEqAbs(h.colX(52), glyphAt(&f, 0).?, 0.01); // alef: the missing glyph
    var buf: [8]zui.DrawList.Rect = undefined;
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expect(carets[0].x >= 0 and carets[0].x < 300);
}

test "a right-to-left segment wider than its columns pushes the next tab segment along, never over it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    _ = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var f = try ui.begin(800, 100, 1);
    // Columns half a glyph wide: three letters (3 glyphs wide) pass the
    // tab stop at column 4 (2 glyphs).
    const text = "\u{5d0}\u{5d1}\u{5d2}\tz";
    const laid = try layOut(&f, &faces, text, 14, digit / 2);
    const tab = laid.run.glyphs[3];
    const z = laid.run.glyphs[4];
    try std.testing.expectApproxEqAbs(3 * digit, tab.x, 0.01);
    try std.testing.expect(z.x >= tab.x + tab.advance - 0.01);
    try std.testing.expect(z.x >= 3 * digit);
}

test "a click on right-to-left text after a tab lands on the cluster drawn there" {
    var h: Harness = undefined;
    // "x", tab, alef, bet: bet at column 4 (the tab stop), alef at 5.
    try h.init("x\t\u{5d0}\u{5d1}");
    defer h.deinit();
    h.click(h.atX(0, 4.8)); // bet's right half: before it
    try h.frame();
    try std.testing.expectEqual(.{ 4, 4 }, h.range(0));
}

test "a right-to-left line one byte past the layout limit is drawn and clicked by column alike" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // 4097 bytes in a few clusters: read whole, too long to lay out.
    try text.appendSlice(gpa, rtl_line ++ "a");
    while (text.items.len < View.max_laid + 1) try text.appendSlice(gpa, "\u{301}");
    try std.testing.expectEqual(View.max_laid + 1, text.items.len);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.click(h.atX(0, 3.2));
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(3)), carets[0].x);
}

test "an Alt+click keeps the edge clicked for the cursor it adds" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = true } });
    h.click(h.atX(0, 3.2)); // gimel's left half: after it, on its left edge
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(1));
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(2, carets.len);
    try std.testing.expectEqual(@round(h.colX(3)), carets[1].x);
}

test "a lone carriage return ending the file stays on its right-to-left line" {
    var h: Harness = undefined;
    try h.init(rtl_line ++ "\r");
    defer h.deinit();
    h.click(h.atX(0, 20)); // past the line's end
    try h.frame();
    try std.testing.expectEqual(.{ rtl_line.len + 1, rtl_line.len + 1 }, h.range(0));
}

/// Holds the first parse it sees until let go.
const HoldParse = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),
    fn call(ctx: *anyopaque, _: usize) bool {
        const h: *HoldParse = @ptrCast(@alignCast(ctx));
        if (h.calls.fetchAdd(1, .monotonic) == 0) {
            h.started.set(std.testing.io);
            h.release.waitUncancelable(std.testing.io);
        }
        return false;
    }
};

test "highlighted: typing during a slow parse keeps drawing, and ends in the colors of a fresh parse" {
    const gpa = std.testing.allocator;
    // Big enough that progress is checked mid-parse; the view shows the top.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    try doc.appendSlice(gpa, "[\"s\", 1,\n");
    for (0..5000) |i| try doc.print(gpa, " {d},\n", .{i});
    try doc.appendSlice(gpa, " 0]\n");
    var h: Harness = undefined;
    try h.init(doc.items);
    defer h.deinit();

    var set = highlight.Set.init(gpa, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &@import("syntax/languages.zig").json);
    const highlighter = try set.highlighter(&@import("syntax/languages.zig").json);
    defer highlights.deinit();
    var hold: HoldParse = .{};
    const bg = try Background.startWith(gpa, std.testing.io, .json(), &h.editor.buffer, null, .{ .ctx = &hold, .call = HoldParse.call });
    defer bg.stop();
    defer hold.release.set(std.testing.io); // before stop, also on failure
    h.view.syntax = .{ .highlights = &highlights, .background = bg };

    // The first parse is held: frames go on, plain, while typing.
    hold.started.waitUncancelable(std.testing.io);
    for ("true, ") |c| {
        h.w.inject(.{ .text = .init(&.{c}) });
        try h.frame();
    }
    var f = try h.built();
    const plain = h.ui.theme.colors.text;
    // The text's glyphs (not the line numbers in the gutter).
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.x >= h.colX(0) - 0.5) try std.testing.expectEqual(plain, cmd.glyph.color);

    // Let go: the parse is cancelled by the typing, the next one shows.
    hold.release.set(std.testing.io);
    try bg.waitIdle();
    try h.frame();
    f = try h.built();
    const text = try h.contents();
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "true, [\"s\", 1,"));
    // Glyph by glyph on the first line, colors as a fresh parse has them.
    var fresh_p = try syntax.Parser.init(.json());
    defer fresh_p.deinit();
    var rope = try Rope.init(gpa, text);
    defer rope.deinit();
    var fresh = try fresh_p.parse(&rope, null);
    defer fresh.deinit();
    var spans: std.ArrayList(highlight.Span) = .empty;
    defer spans.deinit(gpa);
    const first_line = std.mem.indexOfScalar(u8, text, '\n').?;
    try highlighter.spans(gpa, &fresh, &rope, 0, first_line, &spans);
    var got: std.ArrayList(zui.Color) = .empty;
    defer got.deinit(gpa);
    const x0 = h.colX(0);
    const x1 = h.colX(@floatFromInt(first_line));
    const y_first = h.view.geometry.line0_y + h.view.geometry.line_h;
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.y >= h.view.geometry.line0_y and cmd.glyph.y < y_first and cmd.glyph.x >= x0 - 0.5 and cmd.glyph.x < x1) {
        const col: usize = @intFromFloat(@round((cmd.glyph.x - x0) / h.view.geometry.column_w));
        const style = for (spans.items) |s| {
            if (s.start <= col and col < s.end) break s.style;
        } else highlight.plain;
        const expect = if (set.theme.style(style)) |ts_style| ts_style.color else plain;
        try std.testing.expectEqual(expect, cmd.glyph.color);
        try got.append(gpa, cmd.glyph.color);
    };
    try std.testing.expect(got.items.len >= 10);
    try std.testing.expectEqual(@as(u32, 1), bg.cancelled.load(.monotonic));
}

fn nodeNamed(ui: *const zui.Ui, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (std.mem.eql(u8, n.label, label)) return n;
    return null;
}

/// The text's node.
fn docNode(ui: *const zui.Ui) zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == .document) return n;
    unreachable;
}

fn nodeOf(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
    return null;
}

/// The problems panel's list (named by its counts).
fn problemsList(ui: *const zui.Ui) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == .list and std.mem.startsWith(u8, n.label, "Problems: ")) return n;
    return null;
}

/// What the find bar's count says (its status node's name).
fn findCount(ui: *const zui.Ui) []const u8 {
    for (ui.semantics) |n| if (n.role == .status) return n.label;
    return "(no count)";
}

test "a click on a line's number in the gutter selects the line" {
    var h: Harness = undefined;
    try h.init("one\ntwo\nthree");
    defer h.deinit();
    h.click(.{ .x = 2, .y = h.at(1, 0).y });
    try h.frame();
    try std.testing.expectEqual(.{ 4, 8 }, h.range(0)); // "two\n"
    h.click(.{ .x = 2, .y = h.at(2, 0).y });
    try h.frame();
    try std.testing.expectEqual(.{ 8, 13 }, h.range(0)); // the last, to the end
    // The keys stay the text's.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "one\ntwo\nx");
}

test "review: a gutter click after an edit earlier in its frame selects the line it was on" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    // A line break typed at the start, then a click on "b"'s number, in
    // one frame: "b" is the third line now.
    h.key(.enter, .{});
    h.click(.{ .x = 2, .y = h.at(1, 0).y });
    try h.frame();
    try expectContents(&h, "\na\nb\nc");
    try std.testing.expectEqual(.{ 3, 5 }, h.range(0)); // "b\n"
}

test "the caret's line number is drawn in the text color, the others muted" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    const f = try h.built();
    const c = zui.Theme.dark.colors;
    var rows: [3]?zui.Color = @splat(null);
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.y >= h.view.geometry.line0_y and cmd.glyph.x < h.view.geometry.text_x - h.view.geometry.column_w) {
        const row: usize = @intFromFloat(@floor((cmd.glyph.y - h.view.geometry.line0_y) / h.view.geometry.line_h));
        if (row < 3) rows[row] = cmd.glyph.color;
    };
    try std.testing.expectEqual(c.text_muted, rows[0].?);
    try std.testing.expectEqual(c.text, rows[1].?);
    try std.testing.expectEqual(c.text_muted, rows[2].?);
}

test "the find bar's options are toggle buttons: Alt+C, Alt+W, Alt+R flip them, pressed while on" {
    var h: Harness = undefined;
    try h.init("Cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 2", findCount(&h.ui));
    try std.testing.expect(!nodeOf(&h.ui, .toggle_button, "Match Case").?.state.pressed);
    h.key(.c, .{ .alt = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Match Case").?.state.pressed);
    try std.testing.expectEqualStrings("1 of 1", findCount(&h.ui));
    h.key(.c, .{ .alt = true });
    h.key(.w, .{ .alt = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Match Whole Word").?.state.pressed);
    try std.testing.expectEqualStrings("2 of 2", findCount(&h.ui)); // still on the second
    // Typed after the toggles in the field: the query.
    try expectContents(&h, "Cat cat");
}

test "Alt+Enter in the find field selects every match and gives the keys back to the text" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x x");
}

test "the find bar: Ctrl+F opens it, typing finds, Enter steps, the count is described, Escape goes back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog\ncat\ncat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Find") != null);
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    try std.testing.expectEqualStrings("1 of 3", findCount(&h.ui));
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(0));
    try std.testing.expectEqualStrings("2 of 3", findCount(&h.ui));
    h.key(.enter, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    // The text didn't take what the bar did.
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("cat dog\ncat\ncat", text);
    // Matches are drawn: a match color on screen.
    try std.testing.expect(h.shows(matchColor(zui.Theme.dark)));
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Find") == null);
    h.w.inject(.{ .text = .init("!") });
    try h.frame();
    const after = try h.contents();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("!", after[0..1]);
}

test "the replace bar: Ctrl+H, replace one, replace all; a bad regex says so" {
    var h: Harness = undefined;
    try h.init("a1 b2 c3");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Replace") != null);
    h.key(.r, .{ .alt = true }); // regex on, from the field
    h.w.inject(.{ .text = .init("(\\w)(\\d)") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 3", findCount(&h.ui));
    h.clickNode(.text_input, "Replace"); // to the replace field
    h.w.inject(.{ .text = .init("$2$1") });
    try h.frame();
    h.key(.enter, .{}); // replace this one
    try h.frame();
    const one = try h.contents();
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualStrings("1a b2 c3", one);
    h.key(.enter, .{ .ctrl = true, .alt = true }); // replace all
    try h.frame();
    const all = try h.contents();
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("1a 2b 3c", all);
    h.key(.f, .{ .ctrl = true }); // back to the query, its text selected
    try h.frame();
    h.w.inject(.{ .text = .init("(") });
    try h.frame();
    try std.testing.expectEqualStrings("Invalid pattern", findCount(&h.ui));
}

test "the pointer is a text cursor over the text only: a hand over line numbers, an arrow over the scrollbar" {
    var h: Harness = undefined;
    try h.init("ab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\n");
    defer h.deinit();
    const over_text = h.at(0, 1);
    h.w.inject(.{ .pointer_motion = over_text });
    try h.frame();
    try std.testing.expectEqual(.text, h.w.cursor);
    // The gutter's line numbers: a hand (a click selects the line).
    h.w.inject(.{ .pointer_motion = .{ .x = 2, .y = over_text.y } });
    try h.frame();
    try std.testing.expectEqual(.pointer, h.w.cursor);
    // The vertical scrollbar, at the window's right edge.
    h.w.inject(.{ .pointer_motion = .{ .x = 298, .y = over_text.y } });
    try h.frame();
    try std.testing.expectEqual(.default, h.w.cursor);
}

test "the caret blinks at the desktop's pace; input shows it at once; a selection or 10 s idle holds it still" {
    var h: Harness = undefined;
    try h.init("ab\ncd");
    defer h.deinit();
    h.ui.system.caret_blink_ms = 1000;
    h.key(.right, .{}); // input: the blink starts over
    try h.frame();
    try std.testing.expect(h.caretShown());
    h.w.advance(600); // past half a blink: off
    try h.frame();
    try std.testing.expect(!h.caretShown());
    h.w.advance(500); // on again
    try h.frame();
    try std.testing.expect(h.caretShown());
    h.w.advance(450); // off (mid-phase: 1550 ms)
    try h.frame();
    try std.testing.expect(!h.caretShown());
    h.key(.right, .{}); // a key shows it at once
    try h.frame();
    try std.testing.expect(h.caretShown());
    // Idle 10 s: it holds still, shown, and asks no more frames.
    h.w.advance(10_100);
    try h.frame();
    try std.testing.expect(h.caretShown());
    h.w.advance(500);
    try h.frame();
    try std.testing.expect(h.caretShown());
    // A selection: shown, still.
    h.key(.right, .{ .shift = true });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    try std.testing.expect(h.caretShown());
    // Blinking off in the desktop's settings: always shown.
    h.ui.system.caret_blink = false;
    h.key(.left, .{});
    try h.frame();
    h.w.advance(600);
    try h.frame();
    try std.testing.expect(h.caretShown());
}

test "where the desktop doesn't draw title bars (GNOME), the text starts below zui's" {
    var h: Harness = undefined;
    try h.init("first\nsecond");
    defer h.deinit();
    h.w.close();
    h.w = try .open(std.testing.allocator, 300, 120, 1);
    h.w.offers_decorations = false;
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(.client, h.w.decorations);
    const line0_y = h.view.geometry.line0_y;
    const bar_h = zui.widgets.titleBarHeight(&(try h.built()));
    try std.testing.expect(bar_h > 0);
    // Line 1's top is under the title bar, not behind it.
    try std.testing.expect(line0_y >= bar_h);
}

test "with the find bar open, the text starts below it: glyphs and highlights on the same rows" {
    var h: Harness = undefined;
    try h.init("ab\ncd");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    const f = try h.built();
    const bar_h = h.view.find_bar.shown;
    try std.testing.expect(bar_h > 0);
    // The first row's top is under the bar, and the text's four glyphs
    // and two line numbers are drawn below it (the bar's own text,
    // "Find", above).
    try std.testing.expect(h.view.geometry.line0_y >= bar_h);
    var below: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.y >= h.view.geometry.line0_y) {
        below += 1;
    };
    try std.testing.expectEqual(6, below);
}

test "Ctrl+F with a selection searches for it at once" {
    var h: Harness = undefined;
    try h.init("cat dog cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 4, .head = 7 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 2", findCount(&h.ui));
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 12, 15 }, h.range(0));
}

test "bindings still work from the find bar's fields" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.h, .{ .ctrl = true }); // the replacement row, from the query field
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Replace") != null);
    h.key(.l, .{ .ctrl = true, .shift = true }); // every match selected
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
    // The field's own keys stay the field's: Ctrl+A selects its text, not
    // the document's.
    h.key(.a, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
}

test "replace all from the bar: the frame drawn shows the text after it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    h.key(.r, .{ .alt = true }); // regex on, from the field
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("abcd", text);
    // No line number drawn below the first (the gutter is plain there).
    const g = h.view.geometry;
    const b = h.w.bitmap();
    const top: i32 = @intFromFloat(g.line0_y + g.line_h);
    const plain = b.get(1, top);
    var y = top;
    while (y < @min(b.height, @as(i32, @intFromFloat(g.line0_y + 4 * g.line_h)))) : (y += 1) {
        var x: i32 = 0;
        while (x < @as(i32, @intFromFloat(g.text_x - g.column_w))) : (x += 1) try std.testing.expectEqual(plain, b.get(x, y));
    }
}

test "a long line of matches: those in view are drawn" {
    var h: Harness = undefined;
    const line = try std.testing.allocator.alloc(u8, 3 * 5000);
    defer std.testing.allocator.free(line);
    for (0..5000) |i| @memcpy(line[3 * i ..][0..3], "ab ");
    try h.init(line);
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("ab") });
    try h.frame();
    const f = try h.built();
    const mc = matchColor(zui.Theme.dark);
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, mc)) {
        n += 1;
    };
    try std.testing.expect(n > 0 and n < 200);
}

fn expectContents(h: *Harness, want: []const u8) !void {
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "Alt+Enter with no matches keeps the bar open, its field focused" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 0, .head = 3 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("zz") });
    try h.frame();
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try expectContents(&h, "cat dog"); // "cat" not typed over
    try std.testing.expectEqualStrings("zzq", h.view.find_bar.find.query.items);
}

test "review: in the replacement field, Shift+Enter goes to the previous match and Alt+Enter selects them all" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.clickNode(.text_input, "Replace");
    try h.frame();
    h.key(.enter, .{ .shift = true }); // back, wrapping
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(0));
    try expectContents(&h, "cat cat cat"); // nothing replaced
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x x x");
}

test "review: Alt+Enter finding nothing keeps the bar, even before the background search says it's done" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 0, .head = 3 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("zz") });
    try h.frame();
    h.view.editor.finder.done = false; // a search still running
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try expectContents(&h, "cat dog");
}

test "the find bar's controls stay inside it when the window is narrow" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    for (h.ui.semantics) |n| if (n.role == .button or n.role == .text_input) {
        try std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= 300);
    };
}

test "Ctrl+Alt+Enter replaces all only with the replacement field shown" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectContents(&h, "cat cat");
}

test "F3 in a find field steps one match" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.key(.f3, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0));
}

test "a Ctrl+V still being read when the find bar opens pastes into the text" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    try expectContents(&h, "abXY");
}

test "keys after Ctrl+F or Escape in the same frame go where the focus went" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("c") });
    try h.frame();
    try expectContents(&h, "ab");
    try std.testing.expectEqualStrings("c", h.view.find_bar.find.query.items);
    h.key(.escape, .{});
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expectEqualStrings("c", h.view.find_bar.find.query.items);
    try expectContents(&h, "xab");
}

test "with a find field focused, the input method's caret is the field's" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const area = h.w.text_area.?;
    try std.testing.expect(area.y < h.view.geometry.line0_y);
}

test "a matched line break is highlighted, one column wide" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.r, .{ .alt = true }); // regex on, from the field
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    // The first is selected (drawn as a selection); the second shows as a match.
    try std.testing.expect(h.shows(matchColor(zui.Theme.dark)));
}

test "a new tab width moves the caret's column at once" {
    var h: Harness = undefined;
    try h.init("\tx");
    defer h.deinit();
    defer lines.setTabWidth(4);
    h.key(.right, .{});
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(4, try h.view.caretColumn(arena.allocator(), 1));
    var o = h.view.options;
    o.tab_width = 2;
    try h.view.setOptions(o);
    try std.testing.expectEqual(2, try h.view.caretColumn(arena.allocator(), 1));
}

// ponytail: below some 240 px zui's find bar places its buttons outside
// the window (forinda/z-ui#627); swala's own bar fitted down to 2 px.
test "the find bar's controls stay inside it in a narrow window" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    for ([_]f32{ 240, 300 }) |width| {
        var f = try h.ui.begin(width, 120, 1);
        try h.view.build(&f);
        try f.end();
        for (f.semantics.nodes.items) |n| if (n.role == .button or n.role == .text_input or n.role == .label) {
            std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= width) catch |e| {
                std.debug.print("width {d}: {s} at {d}..{d}\n", .{ width, n.label, n.bounds.x, n.bounds.x + n.bounds.w });
                return e;
            };
        };
    }
}

test "the menu bar runs an item as its shortcut would, and gives the keys back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1); // room for a whole menu
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    h.clickNode(.menuitem, "Select All");
    try h.frame();
    try std.testing.expectEqual(.{ 0, 7 }, h.range(0));
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "the menu bar by keyboard: Alt+E opens Edit, Escape gives the keys back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1);
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Undo") == null);
    h.key(.e, .{ .alt = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Undo") != null);
    try expectContents(&h, "cat dog");
    h.key(.escape, .{});
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Undo") == null);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xcat dog");
}

test "the menu bar's row is filled, not see-through behind its titles" {
    var h: Harness = undefined;
    try h.init("text");
    defer h.deinit();
    const f = try h.built();
    const want: zui.DrawList.Rect = .{ .x = f.content.x, .y = f.content.y, .w = f.content.w, .h = menu_bar.height(&f) };
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.surface) and std.meta.eql(c.rect.rect, want)) return;
    return error.TestExpectedBarFill;
}

test "File › Quit with unsaved changes asks first" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try h.w.resize(600, 480, 1);
    try h.frame();
    try std.testing.expect(!h.view.close_dialog);
    h.clickNode(.menuitem, "File");
    try h.frame();
    h.clickNode(.menuitem, "Quit");
    try h.frame();
    try std.testing.expect(h.view.close_dialog);
}

test "Edit › Find opens the find bar with what's typed next in its field" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1); // room for a whole menu
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    h.clickNode(.menuitem, "Find");
    try h.frame();
    h.w.inject(.{ .text = .init("dog") });
    try h.frame();
    try expectContents(&h, "cat dog");
    try std.testing.expectEqualStrings("dog", h.view.find_bar.find.query.items);
}

test "menu items show the keymap's shortcuts, rebinding followed; Problems checked while shown" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1); // room for a whole menu
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    try std.testing.expectEqualStrings("Ctrl+Z", nodeOf(&h.ui, .menuitem, "Undo").?.shortcut);
    try std.testing.expectEqualStrings("Ctrl+F", nodeOf(&h.ui, .menuitem, "Find").?.shortcut);
    h.key(.escape, .{});
    try h.view.keymap.unbind("ctrl+z");
    try h.view.keymap.bind("ctrl+u", .{ .command = .{ .undo = .{} } });
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    try std.testing.expectEqualStrings("Ctrl+U", nodeOf(&h.ui, .menuitem, "Undo").?.shortcut);
    h.key(.escape, .{});
    try h.frame();
    h.clickNode(.menuitem, "View");
    try h.frame();
    try std.testing.expectEqualStrings("Ctrl+Shift+P", nodeOf(&h.ui, .menuitem, "Command Palette").?.shortcut);
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Problems").?.state.checked);
    h.clickNode(.menuitem, "Problems");
    try h.frame();
    try std.testing.expect(h.view.problems.open);
    h.clickNode(.menuitem, "View");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Problems").?.state.checked);
}

test "Ctrl+Shift+P opens the command palette; typing filters, Enter runs the command" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("selall") }); // right after the shortcut: the palette's
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expectEqualStrings("selall", h.view.palette_query.items);
    try expectContents(&h, "cat dog");
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expectEqual(.{ 0, 7 }, h.range(0)); // select_all ran
    // The keys are the text's again.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "the palette names commands in words, title case, and leaves out what only agents read" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    var labels: usize = 0;
    for (h.ui.semantics) |n| if (n.role == .label and n.parent != null and h.ui.semantics[n.parent.?].role == .list_item) {
        labels += 1;
        // A shortcut ("Ctrl+A") or a title: no command ids.
        try std.testing.expect(std.mem.indexOfScalar(u8, n.label, '_') == null);
        try std.testing.expect(std.ascii.isUpper(n.label[0]));
    };
    try std.testing.expect(labels > 0);
    for ([_][]const u8{ "problems", "project_results", "Problems", "Project Results" }) |hidden|
        for (@import("commands.zig").palette) |c| try std.testing.expect(!std.mem.eql(u8, c.title, hidden));
    // Typing a word of the title finds it.
    h.w.inject(.{ .text = .init("all matches") });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "Select All Matches") != null);
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
}

test "F3 still steps from the palette's field: only the find bar's own keys skip their bindings" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f3, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0));
}

test "Escape that closes the find bar is taken: palette, Ctrl+F from it, Escape, typing goes to the text" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    try std.testing.expect(!h.view.palette_open);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xab");
}

test "with motion on, what's typed after Ctrl+F goes to the query, in that frame and the next" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.ui.reduced_motion = false;
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("c") });
    try h.frame();
    h.w.advance(1);
    h.w.inject(.{ .text = .init("a") });
    try h.frame();
    try expectContents(&h, "ab");
    try std.testing.expectEqualStrings("ca", h.view.find_bar.find.query.items);
}

test "Escape after Enter in one frame: the step happens, then the bar closes and the keys are the text's" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    h.key(.enter, .{});
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0)); // stepped to the second
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "cat x");
}

test "Escape closes the palette and leaves the find bar open" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expect(h.view.find_bar.find.revealed);
}

test "the palette over the find bar gives the keys back to the bar's query; Ctrl+F in it closes it" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "cat");
    try std.testing.expectEqualStrings("x", h.view.find_bar.find.query.items);
    // Ctrl+F from the palette: the find bar's query, the palette gone.
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    h.w.inject(.{ .text = .init("z") });
    try h.frame();
    try expectContents(&h, "cat");
    try std.testing.expect(std.mem.endsWith(u8, h.view.find_bar.find.query.items, "z"));
}

/// Project search in a temporary tree: the harness's panel searches it,
/// on threads, waking nothing (frames poll).
const ProjectFixture = struct {
    tmp: std.testing.TmpDir,
    h: *Harness,
    root_buf: [128]u8 = undefined,
    opened: std.ArrayList(u8) = .empty,
    config: @import("config.zig").Config = undefined,
    set: highlight.Set = undefined,
    files: ?@import("files.zig").Files = null,

    fn init(p: *ProjectFixture, h: *Harness) !void {
        p.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .h = h };
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo cat\n" });
        try p.tmp.dir.createDirPath(std.testing.io, "src");
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b.zig", .data = "const cat = 1;\n" });
        h.view.project.root = try std.fmt.bufPrint(&p.root_buf, ".zig-cache/tmp/{s}", .{p.tmp.sub_path});
        h.view.project.background = .{ .io = std.testing.io, .wake = .{ .ctx = p, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call } };
        h.view.open_file = .{
            .ctx = p,
            .call = struct {
                fn call(ctx: *anyopaque, path: []const u8) bool {
                    const q: *ProjectFixture = @ptrCast(@alignCast(ctx));
                    q.opened.appendSlice(std.testing.allocator, path) catch {};
                    return true; // as if opened: the view selects the match in its editor
                }
            }.call,
        };
    }

    fn deinit(p: *ProjectFixture) void {
        // The search ends before its tree goes: on Windows a folder being
        // deleted can't be opened (DELETE_PENDING), and std prints a trace
        // for that in debug builds (#62's quiet check caught it).
        p.h.view.project.stop(p.h.view.editor.gpa);
        p.opened.deinit(std.testing.allocator);
        if (p.files) |*fs| {
            fs.deinit();
            p.set.deinit();
            p.config.deinit();
        }
        p.tmp.cleanup();
    }

    /// Replacing needs the files open as documents: the view gets them.
    fn withFiles(p: *ProjectFixture, h: *Harness) !void {
        p.config = try .parse(std.testing.allocator, "{}", "config.json");
        p.set = .init(std.testing.allocator, &@import("theme.zig").Theme.dark);
        p.files = .{ .gpa = std.testing.allocator, .io = std.testing.io, .dir = std.Io.Dir.cwd(), .wake = h.view.project.background.?.wake, .config = &p.config, .set = &p.set };
        h.view.files = &p.files.?;
    }

    fn read(p: *ProjectFixture, path: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
    }

    /// Frames until the search is done.
    fn settle(h: *Harness) !void {
        var n: usize = 0;
        while (h.view.project.search != null and !h.view.project.progress.done) : (n += 1) {
            if (n > 2000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try h.frame();
        }
        try h.frame();
    }
};

test "Ctrl+Shift+F searches the project; Enter opens the selected match" {
    var h: Harness = undefined;
    try h.init("0123456789");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expect(h.view.project.open);
    try ProjectFixture.settle(&h);
    try std.testing.expectEqual(2, h.view.project.results.items.len);
    try std.testing.expectEqualStrings("a.txt", h.view.project.results.items[0].path); // sorted by path
    try expectContents(&h, "0123456789"); // nothing typed into the text
    h.key(.down, .{}); // a.txt's match to src/b.zig's
    h.key(.enter, .{});
    try h.frame();
    // Under the searched folder, as the working folder sees it.
    var want: [160]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/src/b.zig", .{h.view.project.root}), p.opened.items);
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0)); // "cat" in "const cat"
    // Escape: the panel closes, the keys are the text's.
    h.key(.f, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.project.open);
    try std.testing.expectEqual(null, h.view.project.search); // stopped
    try std.testing.expectEqualStrings("678", h.view.project.query.items); // reopened on the selected match: it's the query
}

test "project search: its options are toggle buttons named in words, pressed when on; one match in one file says so" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("const cat") }); // in src/b.zig only
    try h.frame();
    try ProjectFixture.settle(&h);
    _ = nodeOf(&h.ui, .group, "Project Search") orelse return error.TestUnnamedPanel;
    _ = nodeOf(&h.ui, .label, "1 match in 1 file") orelse return error.TestPlural;
    for ([_][]const u8{ "Match Case", "Match Whole Word", "Use Regular Expression" }) |name| {
        const n = nodeOf(&h.ui, .toggle_button, name) orelse return error.TestNoToggle;
        try std.testing.expect(!n.state.pressed);
    }
    const n = nodeOf(&h.ui, .toggle_button, "Match Case").?;
    h.click(.{ .x = n.bounds.x + n.bounds.w / 2, .y = n.bounds.y + n.bounds.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.project.case_sensitive);
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Match Case").?.state.pressed);
}

test "a folder in the files field (src/) searches the files under it" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\", \"files\": \"src/\"}", .{});
    _ = try @import("commands.zig").run(&h.view, a, Buffer.local, "search_project", args);
    try ProjectFixture.settle(&h);
    const json = (try @import("commands.zig").run(&h.view, a, Buffer.local, "project_results", null)).?;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const ms = r.object.get("matches").?.array.items;
    try std.testing.expectEqual(1, ms.len);
    try std.testing.expectEqualStrings("src/b.zig", ms[0].object.get("path").?.string);
}

test "search_project and project_results: the same search for agents, as JSON" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"c.t\", \"regex\": true, \"files\": \"*.zig\"}", .{});
    _ = try @import("commands.zig").run(&h.view, a, Buffer.local, "search_project", args);
    try ProjectFixture.settle(&h);
    const json = (try @import("commands.zig").run(&h.view, a, Buffer.local, "project_results", null)).?;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try std.testing.expect(r.object.get("done").?.bool);
    const ms = r.object.get("matches").?.array.items;
    try std.testing.expectEqual(1, ms.len);
    try std.testing.expectEqualStrings("src/b.zig", ms[0].object.get("path").?.string);
    try std.testing.expectEqual(1, ms[0].object.get("line").?.integer); // from 1
    try std.testing.expectEqual(7, ms[0].object.get("column").?.integer);
    try std.testing.expectEqualStrings("const cat = 1;", ms[0].object.get("text").?.string);
}

test "show puts another editor in the view: its text, its selections" {
    var h: Harness = undefined;
    try h.init("first file\nline two");
    defer h.deinit();
    h.key(.end, .{ .ctrl = true });
    try h.frame();
    var other = try Editor.init(std.testing.allocator, "second");
    defer other.deinit();
    try h.view.show(&other, null, null);
    try h.frame();
    try expectContents(&h, "second");
    try std.testing.expectEqual(1, h.view.lines.count());
    try std.testing.expectEqual(.{ 0, 0 }, h.range(0)); // its own caret, not the first file's
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xsecond");
}

test "an open find bar searches the editor show puts in the view" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 1", findCount(&h.ui));
    var other = try Editor.init(std.testing.allocator, "cat cat cat");
    defer other.deinit();
    try h.view.show(&other, null, null);
    try h.frame();
    try std.testing.expectEqualStrings("1 of 3", findCount(&h.ui));
}

test "a paste still being read when another editor is shown goes nowhere" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    var other = try Editor.init(std.testing.allocator, "other");
    defer other.deinit();
    try h.view.show(&other, null, null);
    h.w.releasePaste();
    try h.frame();
    try expectContents(&h, "other");
}

test "Ctrl+Alt+Enter in the panel replaces every match it lists; each row previews its change first" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try ProjectFixture.settle(&h);
    try h.view.project.with.appendSlice(std.testing.allocator, "lion");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const row = (try h.view.project.rowText(arena.allocator(), 1)).?; // a.txt's match
    try std.testing.expectEqualStrings("2: two catlion", row.text);
    try std.testing.expectEqualStrings("cat", row.text[row.old.start..row.old.end]);
    try std.testing.expectEqualStrings("lion", row.text[row.new.start..row.new.end]);
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    const a = try p.read("a.txt");
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("one\ntwo lion\n", a);
    const b = try p.read("src/b.zig");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("const lion = 1;\n", b);
    try std.testing.expectEqualStrings("Replaced 2 matches in 2 files", h.view.project.note);
}

test "replace_project: the same for agents, after the search is done" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    const parse = struct {
        fn f(al: std.mem.Allocator, json: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, json, .{});
        }
    }.f;
    // Nothing searched yet.
    try std.testing.expectError(error.BadArguments, run(&h.view, a, Buffer.local, "replace_project", try parse(a, "{\"with\": \"x\"}")));
    try p.withFiles(&h);
    _ = try run(&h.view, a, Buffer.local, "search_project", try parse(a, "{\"query\": \"cat\"}"));
    try ProjectFixture.settle(&h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed cat\n" }); // since the search
    const json = (try run(&h.view, a, Buffer.local, "replace_project", try parse(a, "{\"with\": \"dog\"}"))).?;
    try std.testing.expectEqualStrings("{\"files\":1,\"replaced\":1,\"refused\":[\"a.txt\"],\"unsaved\":[],\"unlisted\":0}", json);
    const b = try p.read("src/b.zig");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("const dog = 1;\n", b);
}

test "frames keep coming while a search over a big tree runs; results stream in" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.tmp.dir.createDirPath(std.testing.io, "big");
    for (0..2000) |i| {
        var name: [32]u8 = undefined;
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "big/f{d}.txt", .{i}), .data = "a cat here\n" });
    }
    var hold: std.atomic.Value(bool) = .init(true);
    h.view.project.hold = &hold;
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    // The workers wait: every frame still returns, the search not done.
    for (0..5) |_| try h.frame();
    try std.testing.expect(!h.view.project.progress.done);
    hold.store(false, .monotonic);
    try ProjectFixture.settle(&h);
    var n: usize = 0;
    for (h.view.project.results.items) |fm| n += fm.matches.len;
    try std.testing.expectEqual(2002, n); // big/ and the fixture's two
}

test "replace_project edits as the agent that ran it: its undo, not yours" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    const agent: Buffer.Author = 7;
    _ = try run(&h.view, a, agent, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\"}", .{}));
    try ProjectFixture.settle(&h);
    _ = try run(&h.view, a, agent, "replace_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"with\": \"dog\"}", .{}));
    var path: [160]u8 = undefined;
    const b = p.files.?.find(try std.fmt.bufPrint(&path, "{s}/src/b.zig", .{h.view.project.root})).?;
    const e = &b.doc.editor;
    try e.run(Buffer.local, .{ .undo = .{} }); // yours: nothing of yours to undo
    try std.testing.expectEqualStrings("const dog = 1;\n", try e.text(a));
    try e.run(agent, .{ .undo = .{} });
    try std.testing.expectEqualStrings("const cat = 1;\n", try e.text(a));
}

test "replace_project says how many matches past the cap weren't replaced" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.view.project.max_matches = 1;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    _ = try run(&h.view, a, Buffer.local, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\"}", .{}));
    try ProjectFixture.settle(&h);
    const json = (try run(&h.view, a, Buffer.local, "replace_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"with\": \"dog\"}", .{}))).?;
    try std.testing.expectEqualStrings("{\"files\":1,\"replaced\":1,\"refused\":[],\"unsaved\":[],\"unlisted\":1}", json);
    try std.testing.expectEqualStrings("Replaced 1 match in 1 file; 1 past the limit not replaced", h.view.project.note);
}

test "search_project with arguments it doesn't take changes nothing" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    try std.testing.expectError(error.BadArguments, run(&h.view, a, Buffer.local, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"q\", \"regex\": true, \"colour\": 1}", .{})));
    try std.testing.expect(!h.view.project.regex);
    try std.testing.expectEqual(0, h.view.project.query.items.len);
}

test "Ctrl+Shift+F again: a one-line selection is the query, else the old query is selected" {
    var h: Harness = undefined;
    try h.init("0123456789");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("dog") });
    try h.frame();
    try std.testing.expectEqualStrings("dog", h.view.project.query.items); // typed over, not after
    h.key(.escape, .{});
    try h.frame();
    h.key(.right, .{ .shift = true });
    h.key(.right, .{ .shift = true });
    h.key(.f, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("01", h.view.project.query.items);
}

/// The first node with `role` whose name has `part` in it.
fn nodeWith(ui: *const zui.Ui, role: zui.semantics.Role, part: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and std.mem.indexOf(u8, n.label, part) != null) return n;
    return null;
}

test "#57: a notice shows above the text as a status, until it's closed" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.view.say(.info, "Opened {s} only: {s} not opened.", .{ "a.txt", "b.txt" });
    try h.frame();
    const n = nodeOf(&h.ui, .status, "Opened a.txt only: b.txt not opened.") orelse return error.TestExpectedNotice;
    // The text starts below it.
    try std.testing.expect(h.view.geometry.line0_y >= n.bounds.y + n.bounds.h);
    // Typing still goes to the text.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("xabc", t);
    h.clickNode(.button, "Close");
    try h.frame();
    try std.testing.expectEqual(null, nodeWith(&h.ui, .status, "Opened"));
    // The keys stay the text's.
    h.w.inject(.{ .text = .init("y") });
    try h.frame();
    const t2 = try h.contents();
    defer std.testing.allocator.free(t2);
    try std.testing.expectEqualStrings("xyabc", t2);
}

test "#57: Escape in the text closes a notice (no Tab reaches it: Tab indents); the next is the text's" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    try h.view.runLocal(.{ .add_cursor_at = .{ .at = 3 } });
    h.view.say(.warning, "Untitled isn't saved.", .{});
    try h.frame();
    _ = nodeOf(&h.ui, .alert, "Untitled isn't saved.") orelse return error.TestExpectedNotice;
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .alert, "Untitled isn't saved."));
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(1, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
}

/// A fake session bus with the FileChooser portal on it, for `ui`:
/// the portal's answers given by the test, as zui's own tests do.
const FakePortal = struct {
    bus: zui.dbus.Connection,
    /// zui's AddMatch for Requests' answers came (before the first).
    matched: bool = false,
    const gpa = std.testing.allocator;

    fn init(ui: *zui.Ui) !FakePortal {
        const linux = std.os.linux;
        var sp: [2]linux.fd_t = undefined;
        if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp) != 0) return error.Unexpected;
        ui.desktop = try zui.portal.Desktop.start(gpa, .{ .gpa = gpa, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
        var p: FakePortal = .{ .bus = .{ .gpa = gpa, .fd = sp[1], .unix_fds = false, .guid = @splat('0') } };
        errdefer p.bus.deinit();
        // The Settings portal's AddMatch and ReadAll: no settings here.
        for (0..2) |_| {
            var m = try p.wait();
            defer m.deinit(gpa);
            try p.bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
        }
        return p;
    }

    fn deinit(p: *FakePortal) void {
        p.bus.deinit();
    }

    fn wait(p: *FakePortal) !zui.dbus.Connection.Received {
        while (true) {
            if (try p.bus.next()) |m| return m;
            try p.bus.receive();
        }
    }

    /// Answers the save dialog swala asked for: `response` 0 with `uri`
    /// chosen, 1 cancelled, 2 failed.
    fn answerSave(p: *FakePortal, response: u32, uri: []const u8) !void {
        const wire = zui.dbus.wire;
        if (!p.matched) {
            var add = try p.wait(); // AddMatch for Requests' Response
            add.deinit(gpa);
            p.matched = true;
        }
        var call = try p.wait();
        defer call.deinit(gpa);
        try std.testing.expectEqualStrings("SaveFile", call.message.header.fields.member.?);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        var w: wire.Writer = .init(gpa, &body);
        try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/t");
        try p.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
        body.clearRetainingCapacity();
        w = .init(gpa, &body);
        try w.uint32(response);
        const dict = try w.beginArray('{');
        if (response == 0) {
            try w.structure();
            try w.string("uris");
            try w.variant("as");
            const uris = try w.beginArray('s');
            try w.string(uri);
            try w.endArray(uris);
        }
        try w.endArray(dict);
        try p.bus.signal("/org/freedesktop/portal/desktop/request/1_1/t", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
    }
};

/// The view, and the portal answering the first save dialog it asks for.
const SaveApp = struct {
    view: *View,
    portal: *FakePortal,
    response: u32,
    uri: []const u8,
    answered: bool = false,

    fn build(app: *SaveApp, f: *zui.Ui.Frame) !void {
        try app.view.build(f);
        if (app.answered or app.view.save_as == null) return;
        app.answered = true;
        try app.portal.answerSave(app.response, app.uri);
    }
};

test "#57: Ctrl+S on an untitled document asks where (the save dialog) and saves there" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    try h.frame();
    try std.testing.expectEqualStrings("● Untitled - swala", h.w.title());

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/notes.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    h.key(.s, .{ .ctrl = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame(); // the window as it is now
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("notes", try tmp.dir.readFile(std.testing.io, "notes.txt", &buf));
    try std.testing.expectEqualStrings("notes.txt - swala", h.w.title());
    try std.testing.expectEqual(null, h.view.save_as);
}

test "#57: a save dialog cancelled leaves the text untitled; one that failed says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    try h.frame();

    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 1, .uri = "" };
    h.key(.s, .{ .ctrl = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame(); // the window as it is now
    try std.testing.expectEqualStrings("● Untitled - swala", h.w.title());
    try std.testing.expectEqual(null, nodeWith(&h.ui, .alert, "Untitled"));
    try std.testing.expectEqual(null, h.view.save_as);

    // Asked again; the dialog fails: said in the window.
    app = .{ .view = &h.view, .portal = &portal, .response = 2, .uri = "" };
    h.key(.s, .{ .ctrl = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame(); // the window as it is now
    try std.testing.expectEqualStrings("● Untitled - swala", h.w.title());
    _ = nodeWith(&h.ui, .alert, "Untitled isn't saved") orelse return error.TestExpectedNotice;
}

test "#57: Ctrl+S on an untitled document with no file dialog says so in the window; the text stays" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    h.w.inject(.{ .text = .init("notes") });
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("● Untitled - swala", h.w.title());
    const n = nodeWith(&h.ui, .alert, "Untitled isn't saved") orelse return error.TestExpectedNotice;
    try std.testing.expect(std.mem.indexOf(u8, n.label, "file dialog") != null);
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("notes", t);
}

test "#57 review: an untitled document with changes isn't left for another file" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, p.tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "notes" } });
    try std.testing.expect(!try h.view.openMatch(.{ .path = "a.txt", .start = 0, .end = 1 }));
    try std.testing.expectEqual(0, p.opened.items.len);
    try std.testing.expectEqual(.warning, h.view.notice.severity);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "Untitled") != null);
    // Unchanged, nothing is lost: it opens.
    try h.view.runLocal(.{ .undo = .{} });
    try std.testing.expect(try h.view.openMatch(.{ .path = "a.txt", .start = 0, .end = 1 }));
}

test "#57 review: Save As onto a file already open is refused; a save that works closes a save notice" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const open_path = try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root});
    _ = try p.files.?.open(open_path);
    const u = try p.files.?.untitled();
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&u.doc.editor, &u.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "notes" } });
    h.view.saveTo(&u.doc, open_path);
    try std.testing.expect(u.doc.isUntitled());
    try std.testing.expectEqual(.@"error", h.view.notice.severity);
    try std.testing.expect(h.view.notice.revealed);
    const kept = try p.read("a.txt");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("one\ntwo cat\n", kept);

    var new_buf: [192]u8 = undefined;
    h.view.saveTo(&u.doc, try std.fmt.bufPrint(&new_buf, "{s}/new.txt", .{h.view.project.root}));
    try std.testing.expect(!u.doc.isUntitled());
    try std.testing.expect(!h.view.notice.revealed);
}

test "#57 review: a path that isn't UTF-8 doesn't cut the message short" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    try doc.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    h.view.saveTo(&doc, "missing-folder/caf\xe9.txt");
    try std.testing.expect(doc.isUntitled());
    const t = h.view.notice.text();
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
    try std.testing.expect(std.mem.indexOf(u8, t, "caf\u{FFFD}.txt") != null);
    try std.testing.expect(std.mem.endsWith(u8, t, "to try again."));
}

test "#57 review: a notice said before the first frame comes in a later one, so it's announced" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.view.frames_built = 0; // as a view not built yet
    h.view.say(.info, "Opened a.txt only.", .{});
    var f = try h.built();
    _ = &f;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .status, "Opened a.txt only."));
    try std.testing.expect(f.redraw_in != null);
    try h.frame();
    _ = nodeOf(&h.ui, .status, "Opened a.txt only.") orelse return error.TestExpectedNotice;
}

// Decorations (#2).

/// The box of the points (ends and controls) of each path drawn in `c`
/// right of `min_x` (the text, not the gutter's icons).
fn pathsIn(f: *const zui.Ui.Frame, c: zui.Color, min_x: f32, out: []zui.DrawList.Rect) []zui.DrawList.Rect {
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, c) and n < out.len) {
        var lo: zui.path.Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
        var hi: zui.path.Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
        for (cmd.path.segments) |seg| {
            const pts: [2]?zui.path.Point = switch (seg) {
                .move, .line => |p| .{ p, null },
                .quad => |q| .{ q.c, q.to },
                .cubic => |q| .{ q.c1, q.to },
                .close => .{ null, null },
            };
            for (pts) |maybe| if (maybe) |p| {
                lo = .{ .x = @min(lo.x, p.x), .y = @min(lo.y, p.y) };
                hi = .{ .x = @max(hi.x, p.x), .y = @max(hi.y, p.y) };
            };
        }
        if (hi.x < min_x) continue;
        out[n] = .{ .x = lo.x, .y = lo.y, .w = hi.x - lo.x, .h = hi.y - lo.y };
        n += 1;
    };
    return out[0..n];
}

/// Expects `r` (a path's points' box) to span x0..x1.
fn expectSpan(r: zui.DrawList.Rect, x0: f32, x1: f32) !void {
    try std.testing.expectApproxEqAbs(x0, r.x, 0.01);
    try std.testing.expectApproxEqAbs(x1, r.x + r.w, 0.01);
}

/// Builds a frame with `events`, as if they came in it, and keeps it for
/// looking at what it draws.
fn builtWith(h: *Harness, events: []const zui.Event) !zui.Ui.Frame {
    var f = try h.ui.begin(300, 120, 1);
    f.events = events;
    const targets = try f.arena.alloc(zui.Id, events.len);
    @memset(targets, .none); // none a widget's: the text's
    f.targets = targets;
    try h.view.build(&f);
    try f.end();
    return f;
}

fn decorate(h: *Harness, items: []const Editor.decoration.Input) !void {
    try h.editor.run(7, .{ .decorate = .{ .source = "test", .items = items } });
}

test "decorations: an error is a wavy underline under its columns, below the baseline, in the error color" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 9, .tone = .@"error" }}); // line 1, columns 2-5
    const f = try h.built();
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(2), h.colX(5));
    const g = h.view.geometry;
    const top: f32 = @floatCast(g.line0_y + g.line_h);
    // Below the line's middle, inside the line.
    try std.testing.expect(waves[0].y > top + g.line_h / 2 and waves[0].y + waves[0].h <= top + g.line_h + 1.5);
    // Warning and info in their colors; a hint a straight line.
    try decorate(&h, &.{
        .{ .from = 0, .to = 1, .tone = .warning },
        .{ .from = 1, .to = 2, .tone = .info },
        .{ .from = 2, .to = 3, .tone = .hint },
    });
    const f2 = try h.built();
    try std.testing.expectEqual(1, pathsIn(&f2, zui.Theme.dark.colors.warningColor(), h.colX(0) - 4, &buf).len);
    try std.testing.expectEqual(1, pathsIn(&f2, zui.Theme.dark.colors.accent, h.colX(0) - 4, &buf).len);
    var lines_drawn: usize = 0;
    for (f2.list.commands.items) |cmd| if (cmd == .line and std.meta.eql(cmd.line.color, zui.Theme.dark.colors.text_muted)) {
        try std.testing.expectApproxEqAbs(h.colX(2), cmd.line.from.x, 0.01);
        try std.testing.expectApproxEqAbs(h.colX(3), cmd.line.to.x, 0.01);
        lines_drawn += 1;
    };
    try std.testing.expectEqual(1, lines_drawn);
}

test "decorations: a highlight is a background, drawn before the selection" {
    var h: Harness = undefined;
    try h.init("abcdefgh");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 1, .to = 4, .tone = .highlight }});
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 3 } });
    const f = try h.built();
    const c = zui.Theme.dark.colors;
    var hl: ?usize = null;
    var sel: ?usize = null;
    for (f.list.commands.items, 0..) |cmd, i| if (cmd == .rect) {
        if (std.meta.eql(cmd.rect.color, highlightColor(zui.Theme.dark)) and hl == null) {
            hl = i;
            try std.testing.expectApproxEqAbs(h.colX(1), cmd.rect.rect.x, 0.01);
            try std.testing.expectApproxEqAbs(3 * h.view.geometry.column_w, cmd.rect.rect.w, 0.01);
        }
        if (std.meta.eql(cmd.rect.color, c.selection)) sel = i;
    };
    try std.testing.expect(hl.? < sel.?);
}

test "decorations: a hint is drawn after its line's end, muted; not on a line read only in part" {
    var h: Harness = undefined;
    var long: [5000]u8 = undefined;
    @memset(&long, 'x');
    try h.init("abc\n" ++ long ++ "\n");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 1, .to = 2, .hint = "= 3" },
        .{ .from = 5, .to = 6, .hint = "far" },
    });
    const f = try h.built();
    const g = h.view.geometry;
    var at_line: [2]usize = .{ 0, 0 };
    for (f.list.commands.items) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, zui.Theme.dark.colors.text_muted) and cmd.glyph.x >= g.text_x) {
        const row: usize = @intFromFloat(@floor((cmd.glyph.y - g.line0_y) / g.line_h));
        if (row < 2) at_line[row] += 1;
        if (row == 0) try std.testing.expect(cmd.glyph.x >= h.colX(5) - 0.01); // "abc", two columns, then the hint
    };
    try std.testing.expect(at_line[0] >= 2); // "=", "3" (and the space, as a glyph with no outline)
    try std.testing.expectEqual(0, at_line[1]);
}

test "decorations: typing before an item in the same frame draws it where it moved" {
    var h: Harness = undefined;
    try h.init("abcdefgh");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 2, .to = 5, .tone = .@"error" }});
    const f = try builtWith(&h, &.{ .{ .text = .init("XY") }, .{ .text = .init("Z") } });
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(5), h.colX(8));
}

test "decorations: on a long line scrolled far right, from a mark, an underline sits at its columns" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendNTimes(gpa, 'x', 20_000);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    try h.frame();
    try decorate(&h, &.{.{ .from = 19_990, .to = 19_995, .tone = .warning }});
    const f = try h.built();
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.warningColor(), 100, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(19_990), h.colX(19_995));
}

test "decorations: on a right-to-left line the underline follows the glyphs" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    // Alef and bet: columns 4 and 5 (they read right to left).
    try decorate(&h, &.{.{ .from = 3, .to = 7, .tone = .@"error" }});
    const f = try h.built();
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(4), h.colX(6));
}

test "decorations: the pointer resting on one shows its message as a tooltip; moving off hides it" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" }});
    try h.frame();
    h.w.inject(.{ .pointer_motion = h.atX(1, 3.5) });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    _ = nodeOf(&h.ui, .tooltip, "Error: expected ';'") orelse return error.TestExpectedTooltip;
    h.w.inject(.{ .pointer_motion = h.atX(2, 1) });
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tooltip, "Error: expected ';'"));
}

test "decorations: with the caret in one, the text's node is described by its message" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" },
        .{ .from = 7, .to = 8, .tone = .hint, .message = "unused" },
        .{ .from = 0, .to = 2, .tone = .warning, .message = "far" },
    });
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 7, .head = 7 } });
    try h.frame();
    const doc = nodeOf(&h.ui, .document, "text").?;
    try std.testing.expectEqualStrings("error: expected ';'; hint: unused", doc.description);
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 13, .head = 13 } });
    try h.frame();
    try std.testing.expectEqualStrings("", nodeOf(&h.ui, .document, "text").?.description);
}

test "decorations: a line with an error has a labelled marker in the gutter; a click on it selects the error" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" },
        .{ .from = 5, .to = 6, .tone = .warning },
        .{ .from = 10, .to = 11, .tone = .hint },
        .{ .from = 0, .to = 1, .tone = .info },
    });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Error on line 2: expected ';'") orelse return error.TestExpectedMarker;
    _ = nodeOf(&h.ui, .button, "Info on line 1") orelse return error.TestExpectedMarker;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Warning on line 2")); // the worst wins
    h.clickNode(.button, "Error on line 2: expected ';'");
    try h.frame();
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0));
}

test "decorations: 10,000 on a big file: typing moves them all, a frame draws only those in view" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const line_len = 22;
    for (0..48_000) |i| try text.print(gpa, "line {d:0>8} of text\n", .{i}); // ~1 MB
    try std.testing.expectEqual(48_000 * line_len, text.items.len);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    const items = try gpa.alloc(Editor.decoration.Input, 10_000);
    defer gpa.free(items);
    for (items, 0..) |*it, i| it.* = .{ .from = i * 4 * line_len + 5, .to = i * 4 * line_len + 13, .tone = .@"error", .message = "m" };
    try decorate(&h, items);
    const before = h.view.walked;
    const f = try builtWith(&h, &.{.{ .text = .init("!") }});
    var buf: [64]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expect(waves.len > 0 and waves.len <= 3); // 120 px: some 6 lines, one in four decorated
    try std.testing.expect(h.view.walked - before < 64); // the caret's column, not the decorations
    var it = h.editor.decorations.in(0, h.editor.buffer.len());
    var n: usize = 0;
    while (it.next()) |d| : (n += 1) try std.testing.expectEqual(n * 4 * line_len + 6, d.start);
    try std.testing.expectEqual(10_000, n);
}

test "#2 review: the pointer moving from a decoration onto its tooltip keeps it shown" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" }});
    try h.frame();
    h.w.inject(.{ .pointer_motion = h.atX(1, 3.5) });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    const box = (nodeOf(&h.ui, .tooltip, "Error: expected ';'") orelse return error.TestExpectedTooltip).bounds;
    h.w.inject(.{ .pointer_motion = .{ .x = box.x + box.w / 2, .y = box.y + box.h / 2 } });
    try h.frame();
    _ = nodeOf(&h.ui, .tooltip, "Error: expected ';'") orelse return error.TestExpectedTooltipKept;
}

test "#2 review: a replace all from the find bar moves decorations before the frame draws them" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 7, .tone = .@"error" }});
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    h.key(.r, .{ .alt = true });
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectContents(&h, "abcd");
    // Drawn in that frame from offsets already moved: nothing left to move.
    try std.testing.expect(!h.editor.decorations.sync(&h.editor.buffer));
    var it = h.editor.decorations.in(0, 9);
    try std.testing.expectEqual(3, it.next().?.start);
}

test "#2 review: the tooltip names the tone and shows the worst decoration under the pointer, cut short" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    var msg: [300]u8 = undefined;
    @memset(&msg, 'm');
    try h.editor.run(7, .{ .decorate = .{ .source = "agent", .items = &.{.{ .from = 4, .to = 12, .tone = .highlight, .message = "look here" }} } });
    try h.editor.run(7, .{ .decorate = .{ .source = "lsp", .items = &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = &msg }} } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = h.atX(1, 3.5) });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    var found = false;
    for (h.ui.semantics) |n| if (n.role == .tooltip) {
        try std.testing.expect(std.mem.startsWith(u8, n.label, "Error: mmm"));
        try std.testing.expect(std.mem.endsWith(u8, n.label, "…"));
        try std.testing.expect(n.label.len < 140);
        found = true;
    };
    try std.testing.expect(found);
}

test "#2 review: F8 and Shift+F8 go to the next and previous problem, wrapping; hints and highlights aren't problems" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 1, .to = 2, .tone = .hint },
        .{ .from = 6, .to = 9, .tone = .warning },
        .{ .from = 10, .to = 11, .tone = .highlight },
        .{ .from = 13, .to = 15, .tone = .@"error" },
    });
    h.key(.f8, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0));
    h.key(.f8, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 13, 15 }, h.range(0));
    h.key(.f8, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0)); // wrapped
    h.key(.f8, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(.{ 13, 15 }, h.range(0)); // back, wrapping
}

test "#2 review: the caret's messages are drawn after its line, so they're seen without a pointer" {
    var h: Harness = undefined;
    try h.init("abc\ndef");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 1, .to = 2, .tone = .@"error", .message = "bad" }});
    const muted = zui.Theme.dark.colors.text_muted;
    const count = struct {
        fn of(f: *const zui.Ui.Frame, g: View.Geometry, c: zui.Color) usize {
            var n: usize = 0;
            for (f.list.commands.items) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, c) and cmd.glyph.x >= g.text_x + 4 * g.column_w and cmd.glyph.y < g.line0_y + g.line_h) {
                n += 1;
            };
            return n;
        }
    }.of;
    var f = try h.built();
    try std.testing.expectEqual(0, count(&f, h.view.geometry, muted)); // caret at 0: not in it
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 2 } });
    f = try h.built();
    try std.testing.expect(count(&f, h.view.geometry, muted) >= 3); // "Error: bad"
}

test "#2 review: the description reads hints too, and a message at the limit is read" {
    var h: Harness = undefined;
    try h.init("abcdef");
    defer h.deinit();
    try decorate(&h, &.{ .{ .from = 1, .to = 3, .tone = .@"error", .message = "bad" }, .{ .from = 2, .to = 2, .hint = "= 3" } });
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 2 } });
    try h.frame();
    try std.testing.expectEqualStrings("error: bad; hint: = 3", nodeOf(&h.ui, .document, "text").?.description);
    // A message near the limit is still read (cut to fit), the rest left out.
    var msg: [Editor.decoration.max_message - 8]u8 = undefined;
    @memset(&msg, 'm');
    try decorate(&h, &.{ .{ .from = 1, .to = 3, .tone = .@"error", .message = &msg }, .{ .from = 2, .to = 2, .hint = "= 3" } });
    try h.frame();
    const d = nodeOf(&h.ui, .document, "text").?.description;
    try std.testing.expect(std.mem.startsWith(u8, d, "error: mmm"));
    try std.testing.expect(d.len <= Editor.decoration.max_message);
}

test "#2 review: a marker names its message; a range ending at a line's start doesn't mark that line" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 0, .to = 4, .tone = .@"error", .message = "expected ';'" }});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Error on line 1: expected ';'") orelse return error.TestExpectedMarker;
    for (h.ui.semantics) |n| if (n.role == .button) try std.testing.expect(std.mem.indexOf(u8, n.label, "line 2") == null);
}

test "#2 review: info is a dashed wave, so it isn't told from an error by color alone; a highlight isn't an unfocused selection" {
    var h: Harness = undefined;
    try h.init("abcdefgh");
    defer h.deinit();
    try decorate(&h, &.{ .{ .from = 0, .to = 3, .tone = .info }, .{ .from = 4, .to = 6, .tone = .highlight } });
    const f = try h.built();
    const c = zui.Theme.dark.colors;
    for (f.list.commands.items) |cmd| {
        // The wave, not the gutter's info icon.
        if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, c.accent) and cmd.path.segments[0].move.x >= h.colX(0) - 0.5)
            try std.testing.expect(cmd.path.stroke.?.dashes.len > 0);
        if (cmd == .rect) try std.testing.expect(!std.meta.eql(cmd.rect.color, c.selection_unfocused));
    }
    // Text over a highlight keeps its contrast, in every theme.
    for ([_]zui.Theme{ .dark, .light, zui.Theme.dark.highContrast(), zui.Theme.light.highContrast() }) |t|
        try std.testing.expect(zui.Theme.contrast(t.colors.text, highlightColor(t)) >= 4.5);
}

/// The view over a file in a temporary folder with its language server
/// (a fake), built as main builds it: servers polled, the view, servers
/// flushed (#46).
const LspRig = struct {
    tmp: std.testing.TmpDir,
    config: config.Config,
    set: highlight.Set,
    files: @import("files.zig").Files,
    fake: @import("lsp/test_server.zig").Fake,
    servers: Servers,
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    view: View,
    w: zui.headless.Window,
    arena: std.heap.ArenaAllocator,

    const caps = "{\"capabilities\":{\"textDocumentSync\":2,\"definitionProvider\":true,\"hoverProvider\":true}}";

    fn init(r: *LspRig, text: []const u8) !void {
        const gpa = std.testing.allocator;
        r.tmp = std.testing.tmpDir(.{});
        r.config = try config.Config.parse(gpa, "{}", "config.json");
        r.set = .init(gpa, &@import("theme.zig").Theme.dark);
        r.files = .{ .gpa = gpa, .io = std.testing.io, .dir = r.tmp.dir, .wake = .{ .ctx = r, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call }, .config = &r.config, .set = &r.set };
        r.fake = .init(gpa);
        r.arena = .init(gpa);
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &root_buf)];
        r.servers = try .init(gpa, &r.config, &r.files, r.fake.launch(), root);
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = text });
        const o = try r.files.open("a.zig");
        r.font = try zui.Font.parse(zui.fonts.mono);
        r.ui = zui.Ui.init(gpa);
        r.faces = .{.{ .font = &r.font, .id = try r.ui.glyphs.addFont(r.font) }};
        r.ui.faces = &r.faces;
        r.ui.reduced_motion = true;
        r.view = try View.init(gpa, &r.faces, &o.doc.editor);
        try r.view.show(&o.doc.editor, &o.doc, null);
        r.view.files = &r.files;
        r.view.servers = &r.servers;
        r.w = try .open(gpa, 400, 300, 1);
        try r.frame();
        const init_ = try r.last("initialize");
        try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ init_.object.get("id").?.integer, caps }));
        try r.frame();
        try r.frame();
        _ = try r.last("textDocument/didOpen");
    }

    fn deinit(r: *LspRig) void {
        r.w.close();
        r.view.deinit();
        r.ui.deinit();
        r.servers.deinit();
        r.fake.deinit();
        r.files.deinit();
        r.set.deinit();
        r.config.deinit();
        r.arena.deinit();
        r.tmp.cleanup();
    }

    fn build(r: *LspRig, f: *zui.Ui.Frame) !void {
        try r.servers.poll(f);
        try r.view.build(f);
        try r.servers.flush(f);
    }

    /// Runs the loop until it waits (the fake's bytes moved before),
    /// then a frame's time on, so what was built last is shown.
    fn frame(r: *LspRig) !void {
        r.fake.flush();
        try r.ui.run(std.testing.io, &r.w, r, build);
        r.w.advance(20);
        try r.ui.run(std.testing.io, &r.w, r, build);
        _ = try r.fake.received();
    }

    fn last(r: *LspRig, method: []const u8) !std.json.Value {
        var i = r.fake.seen.items.len;
        while (i > 0) {
            i -= 1;
            const m = r.fake.seen.items[i];
            if (m.object.get("method")) |n| if (std.mem.eql(u8, n.string, method)) return m;
        }
        return error.NotSent;
    }

    fn count(r: *LspRig, method: []const u8) usize {
        var n: usize = 0;
        for (r.fake.seen.items) |m| if (m.object.get("method")) |x| {
            if (std.mem.eql(u8, x.string, method)) n += 1;
        };
        return n;
    }

    /// Answers the last request `method` with `result` (JSON).
    fn answer(r: *LspRig, method: []const u8, result: []const u8) !void {
        const id = (try r.last(method)).object.get("id").?.integer;
        try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result }));
        try r.frame();
        try r.frame();
    }

    fn at(r: *LspRig, line: usize, col: f32) zui.Event.Point {
        const g = r.view.geometry;
        return .{ .x = g.text_x + col * g.column_w, .y = @floatCast(g.line0_y + (@as(f64, @floatFromInt(line)) + 0.5) * g.line_h) };
    }

    fn key(r: *LspRig, k: zui.Key, mods: zui.Mods) void {
        r.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = true } });
        r.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = false } });
    }

    fn range(r: *LspRig) [2]usize {
        const s = r.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        const a, const b = s.range(&r.view.editor.buffer, 0);
        return .{ a, b };
    }
};

test "lsp: the pointer resting on a name asks the server; the answer's first line is a tooltip until the pointer moves on" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    r.w.inject(.{ .pointer_motion = r.at(0, 7.5) });
    try r.frame();
    try std.testing.expectEqual(0, r.count("textDocument/hover")); // not yet
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    try std.testing.expectEqual(7, (try r.last("textDocument/hover")).object.get("params").?.object.get("position").?.object.get("character").?.integer);
    try r.answer("textDocument/hover", "{\"contents\":{\"kind\":\"markdown\",\"value\":\"```zig\\nconst abc: comptime_int\\n```\\nA number.\"},\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":9}}}");
    _ = nodeOf(&r.ui, .tooltip, "const abc: comptime_int…") orelse return error.TestExpectedTooltip;
    // Along the name: the same answer, nothing asked again.
    r.w.inject(.{ .pointer_motion = r.at(0, 8.5) });
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "const abc: comptime_int…") orelse return error.TestExpectedTooltip;
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    // By the name, not the row's start.
    const tip = nodeOf(&r.ui, .tooltip, "const abc: comptime_int…").?;
    try std.testing.expect(@abs(tip.bounds.x - r.at(0, 6).x) < r.view.geometry.column_w);
    // Onto the tooltip, below the name (WCAG 1.4.13): it stays.
    r.w.inject(.{ .pointer_motion = .{ .x = tip.bounds.x + tip.bounds.w / 2, .y = tip.bounds.y + tip.bounds.h / 2 } });
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "const abc: comptime_int…") orelse return error.TestExpectedTooltip;
    r.w.inject(.{ .pointer_motion = r.at(1, 1) });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "const abc: comptime_int…"));
    // Past a line's end, nothing is asked.
    r.w.inject(.{ .pointer_motion = r.at(0, 30) });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
}

test "lsp: typing with the pointer still asks nothing and shows no tooltip; show_hover isn't undone by a resting pointer" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    r.w.inject(.{ .pointer_motion = r.at(0, 7.5) });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try r.answer("textDocument/hover", "{\"contents\":\"abc: comptime_int\",\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":9}}}");
    _ = nodeOf(&r.ui, .tooltip, "abc: comptime_int") orelse return error.TestExpectedTooltip;
    try r.view.runLocal(.{ .select = .{ .tail = 29, .head = 29 } });
    for (0..3) |_| {
        r.w.inject(.{ .text = .init("x") });
        try r.frame();
        r.w.advance(View.hover_rest_ms + 10);
        try r.frame();
    }
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "abc: comptime_int"));
    // Ctrl+K Ctrl+I with the pointer resting elsewhere: the caret's.
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try std.testing.expectEqual(0, r.count("$/cancelRequest"));
    try r.answer("textDocument/hover", "{\"contents\":\"abc: comptime_int\"}");
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
}

test "lsp: show_hover opens the whole answer in a popup at the caret, read by screen readers; Escape closes it and keeps the selection" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\n");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 6, .head = 8 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try std.testing.expectEqual(8, (try r.last("textDocument/hover")).object.get("params").?.object.get("position").?.object.get("character").?.integer);
    try r.answer("textDocument/hover", "{\"contents\":\"abc: comptime_int\\n\\nA number.\"}");
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    try std.testing.expect(std.mem.indexOf(u8, nodeOf(&r.ui, .document, "text").?.description, "A number.") != null);
    // Escape closes the popup, not a notice under it.
    r.view.say(.info, "Something.", .{});
    try r.frame();
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    try std.testing.expect(r.view.notice.revealed);
    try std.testing.expectEqual([2]usize{ 6, 8 }, r.range()); // not collapsed
    try std.testing.expectEqualStrings("", nodeOf(&r.ui, .document, "text").?.description);
    // Asked again there: the answer kept opens at once.
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    // An empty answer: said, no popup.
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.answer("textDocument/hover", "null");
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    try std.testing.expectEqualStrings("Nothing to show here.", r.view.notice.text());
}

test "lsp: the show_hover popup: Markdown fences dropped, long text scrolls, a second Ctrl+K Ctrl+I focuses it, Escape gives the keys back; over the problems list Escape closes it first" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\n");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(r.arena.allocator(), "```zig\\nconst abc: comptime_int\\n```");
    for (0..200) |i| try long.print(r.arena.allocator(), "\\nLine {d}.", .{i});
    try r.answer("textDocument/hover", try std.fmt.allocPrint(r.arena.allocator(), "{{\"contents\":{{\"kind\":\"markdown\",\"value\":\"{s}\"}}}}", .{long.items}));
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    const said = nodeOf(&r.ui, .document, "text").?.description;
    try std.testing.expect(std.mem.indexOf(u8, said, "```") == null);
    try std.testing.expect(std.mem.indexOf(u8, said, "const abc: comptime_int") != null);
    try std.testing.expect(said.len <= Editor.decoration.max_message + 8);
    _ = nodeOf(&r.ui, .scrollbar, "vertical") orelse return error.TestExpectedScrollbar;
    // Again: the keys go into it; Escape closes it and gives them back.
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.frame();
    try std.testing.expect(!nodeOf(&r.ui, .document, "text").?.state.focused);
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    r.w.inject(.{ .text = .init("x") });
    try r.frame();
    try std.testing.expectEqual(8, r.range()[0]); // typed in the text
    // Open over the problems list: Escape there closes the popup only.
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.answer("textDocument/hover", "{\"contents\":\"abc\"}");
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    _ = problemsList(&r.ui) orelse return error.TestExpectedPanel;
}

test "lsp: the problems panel with none says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\n");
    defer r.deinit();
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expectEqualStrings("Problems: 0 errors, 0 warnings, 0 info", problemsList(&r.ui).?.label);
    _ = nodeOf(&r.ui, .label, "No problems in the open files.") orelse return error.TestExpectedEmptyState;
    // The panel itself is named, for screen readers moving by region.
    _ = nodeOf(&r.ui, .group, "Problems") orelse return error.TestUnnamedPanel;
}

test "lsp: F12 selects the definition the server names; with no server for the file, it says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 26, .head = 26 } });
    r.key(.f12, .{});
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .document, "text").?.state.busy); // waiting
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "a.zig", &root_buf)];
    try r.answer("textDocument/definition", try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a}));
    try std.testing.expectEqual([2]usize{ 6, 9 }, r.range());
    try std.testing.expect(!nodeOf(&r.ui, .document, "text").?.state.busy);
    // Nothing found: said.
    r.key(.f12, .{});
    try r.frame();
    try r.answer("textDocument/definition", "[]");
    try std.testing.expectEqualStrings("No definition found.", r.view.notice.text());
    // An answer that comes once the focus went elsewhere doesn't take it.
    try r.view.runLocal(.{ .select = .{ .tail = 26, .head = 26 } });
    r.key(.f12, .{});
    try r.frame();
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try r.answer("textDocument/definition", try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a}));
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    try std.testing.expectEqual([2]usize{ 26, 26 }, r.range());
    try std.testing.expectEqualStrings("The definition came after the focus moved on; press F12 again to go there.", r.view.notice.text());

    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    h.key(.f12, .{});
    try h.frame();
    try std.testing.expectEqualStrings("No language server is set for this file.", h.view.notice.text());
}

test "lsp: the problems panel lists every source's problems; Enter goes to one; Escape closes it, the keys back on the text" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1\nconst d = abc;\n");
    defer r.deinit();
    const uri = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":13}},\"end\":{{\"line\":0,\"character\":14}}}},\"severity\":1,\"message\":\"expected ';'\"}}]}}}}", .{uri}));
    try r.frame();
    try r.view.editor.decorations.set(&r.view.editor.buffer, "agent", &.{.{ .from = 20, .to = 21, .tone = .warning, .message = "unused" }});
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expectEqualStrings("Problems: 1 error, 1 warning, 0 info", problemsList(&r.ui).?.label);
    for (r.ui.semantics) |n| if (n.role == .group) try std.testing.expect(!std.mem.eql(u8, n.label, "problems"));
    _ = nodeOf(&r.ui, .label, "a.zig:1:14  Error  expected ';' (lsp:zig)") orelse return error.TestExpectedRow;
    _ = nodeOf(&r.ui, .label, "a.zig:2:7  Warning  unused (agent)") orelse return error.TestExpectedRow;
    r.key(.down, .{});
    r.key(.enter, .{});
    try r.frame();
    try std.testing.expectEqual([2]usize{ 20, 21 }, r.range());
    _ = problemsList(&r.ui) orelse return error.TestExpectedPanel; // stays open
    // Closed and opened again: the keys on the list, Escape closes it.
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try std.testing.expectEqual(null, problemsList(&r.ui));
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    r.key(.escape, .{});
    try r.frame();
    try std.testing.expectEqual(null, problemsList(&r.ui));
    r.w.inject(.{ .text = .init("x") });
    try r.frame();
    try std.testing.expectEqual(21, r.range()[0]); // typed in the text
    // From the palette: the keys go to the list.
    r.key(.p, .{ .ctrl = true, .shift = true });
    r.w.inject(.{ .text = .init("toggle problems") });
    try r.frame();
    r.key(.enter, .{});
    try r.frame();
    try r.frame();
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    r.key(.escape, .{});
    try r.frame();
    // An agent's: shown, the keys left where they are.
    _ = try commands.run(&r.view, r.arena.allocator(), 7, "toggle_problems", null);
    try r.frame();
    try r.frame();
    try std.testing.expect(!problemsList(&r.ui).?.state.focused);
    r.w.inject(.{ .text = .init("y") });
    try r.frame();
    try std.testing.expectEqual(22, r.range()[0]);
}

test "#3: Ctrl+K S asks for a pattern; Enter selects the matches and says so; the keys go back to the text" {
    var h: Harness = undefined;
    try h.init("a=1, b=2");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true }); // select all
    h.key(.k, .{ .ctrl = true });
    // The chord's own key types its letter, which goes nowhere.
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{}, .pressed = true } });
    h.w.inject(.{ .text = .init("s") });
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{}, .pressed = false } });
    h.w.inject(.{ .text = .init("\\d") }); // right after the shortcut: the prompt's
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try std.testing.expectEqualStrings("\\d", h.view.prompt.pattern.items);
    try std.testing.expect(nodeOf(&h.ui, .dialog, "Select Matches") != null);
    try expectContents(&h, "a=1, b=2");
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
    try std.testing.expectEqual(.{ 2, 3 }, h.range(0));
    try std.testing.expectEqualStrings("1 selection, now 2", h.view.toasts.entries[0].text());
    h.w.inject(.{ .text = .init("9") });
    try h.frame();
    try expectContents(&h, "a=9, b=9");
}

test "#3: in the prompt, a pattern that doesn't compile says why on Enter, not while typing; Escape changes nothing" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.k, .{}); // keep_matching
    h.w.inject(.{ .text = .init("(") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.prompt.problem_len); // no alert per key
    // The field says what Enter does: the command, on screen too.
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Keep selections matching") != null);
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try std.testing.expect(h.view.prompt.problem_len > 0);
    try std.testing.expect(nodeOf(&h.ui, .alert, h.view.prompt.problem_buf[0..h.view.prompt.problem_len]) != null);
    // Tab stays in the dialog: typing doesn't reach the text behind it.
    h.key(.tab, .{});
    h.key(.tab, .{ .shift = true });
    try h.frame();
    h.w.inject(.{ .text = .init("z") });
    try h.frame();
    try expectContents(&h, "abc");
    try std.testing.expectEqual(0, h.view.prompt.problem_len); // changed: said again on Enter
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "#3: an empty pattern with no find query keeps the prompt open and says so; the last pattern comes back, selected" {
    var h: Harness = undefined;
    try h.init("a1 b2");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.s, .{});
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try std.testing.expectEqualStrings("Type a pattern: there's no find query to use", h.view.prompt.problem_buf[0..h.view.prompt.problem_len]);
    h.w.inject(.{ .text = .init("\\d") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
    // Again: the last pattern, typed over.
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.k, .{ .shift = true }); // drop_matching
    h.w.inject(.{ .text = .init("b") });
    try h.frame();
    try std.testing.expectEqualStrings("b", h.view.prompt.pattern.items);
    // Its button runs it too.
    h.clickNode(.button, "Drop");
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
}

test "#3: a press outside closes the prompt and keeps the focus where it went; Escape on carets leaves the toast" {
    var h: Harness = undefined;
    try h.init("a\nb\n");
    defer h.deinit();
    // Room for the prompt below the menu and find bars, as a window has.
    try h.w.resize(300, 260, 1);
    h.key(.a, .{ .ctrl = true });
    h.key(.i, .{ .shift = true, .alt = true }); // split_lines
    try h.frame();
    try std.testing.expectEqual(1, h.view.toasts.len);
    h.key(.escape, .{}); // collapses the carets, not the toast too
    try h.frame();
    try std.testing.expectEqual(1, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
    try std.testing.expectEqual(1, h.view.toasts.len);
    h.key(.f, .{ .ctrl = true }); // the find bar
    try h.frame();
    h.click(h.at(0, 0)); // the keys back to the text, the bar still open
    try h.frame();
    h.key(.k, .{ .ctrl = true });
    h.key(.s, .{});
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    // A press in the find bar's field: the prompt closes, the field keeps the keys.
    const field = nodeOf(&h.ui, .text_input, "Find").?.bounds;
    h.click(.{ .x = field.x + 4, .y = field.y + field.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try std.testing.expect(std.mem.indexOfScalar(u8, h.view.find_bar.find.query.items, 'q') != null);
    try expectContents(&h, "a\nb\n");
}

test "#3: Ctrl+K R asks for a pattern, then the replacement; its preview counts; Enter replaces once" {
    var h: Harness = undefined;
    try h.init("a1 b2 c3");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.r, .{});
    h.w.inject(.{ .text = .init("[ab]") });
    try h.frame();
    h.key(.enter, .{}); // on to the replacement
    try h.frame();
    h.w.inject(.{ .text = .init("_") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("Would replace 2: a to _", h.view.prompt.would_buf[0..h.view.prompt.would_len]);
    try expectContents(&h, "a1 b2 c3");
    h.key(.enter, .{});
    try h.frame();
    try expectContents(&h, "_1 _2 c3");
    try std.testing.expectEqualStrings("Replaced 2", h.view.toasts.entries[0].text());
    _ = try h.view.editor.run(Editor.Buffer.local, .{ .undo = .{} });
    try expectContents(&h, "a1 b2 c3");
}

test "#3: the palette's selection commands: a pattern one asks, the rest run; a refusal says why" {
    var h: Harness = undefined;
    try h.init("b\na\n");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("sort selections") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try expectContents(&h, "a\nb\n");
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("drop selections matching") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try h.frame(); // the field has the keys
    h.w.inject(.{ .text = .init("a") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqualStrings("No selection would be left; nothing changed", h.view.toasts.entries[h.view.toasts.len - 1].text());
    try std.testing.expectEqual(.{ 0, 4 }, h.range(0));
}

test "#3: a chord ending in Ctrl+S types nothing: what's typed right after is the prompt's (review)" {
    var h: Harness = undefined;
    try h.init("x1 y2");
    defer h.deinit();
    try h.view.keymap.bind("ctrl+k ctrl+s", .{ .command = .{ .select_matches = .{} } });
    h.key(.k, .{ .ctrl = true });
    // Typed fast: in the same frame, before Ctrl+S is let go.
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .text = .init("\\d") });
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    try h.frame();
    try std.testing.expectEqualStrings("\\d", h.view.prompt.pattern.items);
}

test "#3: a binding that gives the pattern runs without asking" {
    var h: Harness = undefined;
    try h.init("x1 y2");
    defer h.deinit();
    try h.view.keymap.bind("alt+d", .{ .command = .{ .select_matches = .{ .pattern = "\\d" } } });
    h.key(.a, .{ .ctrl = true });
    h.key(.d, .{ .alt = true });
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
}

// Closing with unsaved changes (#60).

test "#60: closing with nothing changed closes at once" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.askClose();
    try h.frame();
    try std.testing.expect(h.view.closing);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
}

test "#60: Save Changes?: Discard filled in the theme's error color, the message clear of the buttons" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    h.w.close();
    h.w = try .open(std.testing.allocator, 800, 500, 1);
    h.askClose();
    try h.frame();
    const msg = nodeOf(&h.ui, .label, "a.txt has unsaved changes. Closing without saving loses them.") orelse return error.TestExpectedDialog;
    const discard = nodeOf(&h.ui, .button, "Discard").?;
    try std.testing.expect(msg.bounds.y + msg.bounds.h + 8 <= discard.bounds.y);
    // Filled with the error color: some pixel of it is that red.
    const red = zui.Bitmap.pack(h.ui.theme.colors.invalid);
    const bm = h.w.bitmap();
    var found = false;
    const x0: usize = @intFromFloat(discard.bounds.x);
    const y0: usize = @intFromFloat(discard.bounds.y);
    for (y0..y0 + @as(usize, @intFromFloat(discard.bounds.h))) |y| for (x0..x0 + @as(usize, @intFromFloat(discard.bounds.w))) |x| {
        if (bm.pixels[y * bm.stride + x] == red) found = true;
    };
    try std.testing.expect(found);
}

test "#60: closing with changes asks first; Cancel keeps the window and the text" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    h.askClose();
    try h.frame();
    try std.testing.expect(!h.view.closing);
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
    try std.testing.expect(a.doc.modified());
    // Asked again, the dialog comes again; Escape is Cancel.
    h.askClose();
    try h.frame();
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
}

test "#60: the dialog names the changed files, shown or not; Discard closes without saving" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    const b = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/src/b.zig", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try b.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "y" } }); // a replace from the project panel
    h.askClose();
    try h.frame();
    const d = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    _ = d;
    _ = nodeOf(&h.ui, .label, "a.txt and b.zig have unsaved changes. Closing without saving loses them.") orelse return error.TestExpectedNames;
    h.clickNode(.button, "Discard");
    try h.frame();
    try std.testing.expect(h.view.closing);
    const kept = try p.read("a.txt");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("one\ntwo cat\n", kept);
}

test "#60: Save saves every changed document, then closes" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    const b = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/src/b.zig", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try b.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "y" } });
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try std.testing.expect(h.view.closing);
    const sa = try p.read("a.txt");
    defer std.testing.allocator.free(sa);
    try std.testing.expectEqualStrings("xone\ntwo cat\n", sa);
    const sb = try p.read("src/b.zig");
    defer std.testing.allocator.free(sb);
    try std.testing.expectEqualStrings("yconst cat = 1;\n", sb);
}

test "#60: Save with an untitled document asks where, saves, then closes; a cancelled dialog keeps the window" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    h.askClose();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Untitled has unsaved changes. Closing without saving loses them.") orelse return error.TestExpectedNames;

    // The dialog cancelled: the window stays, the text untitled.
    var cancel: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 1, .uri = "" };
    h.clickNode(.button, "Save");
    try h.ui.run(std.testing.io, &h.w, &cancel, SaveApp.build);
    try std.testing.expect(cancel.answered);
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expect(doc.isUntitled());

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/notes.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("notes", try tmp.dir.readFile(std.testing.io, "notes.txt", &buf));
    try std.testing.expect(h.view.closing);
}

test "#60: a save that fails keeps the window, saying why" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    // Another program wrote the file since it was opened.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "theirs, and longer\n" });
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(.@"error", h.view.notice.severity);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "a.txt isn't saved") != null);
    try std.testing.expect(a.doc.modified());
}

test "#60: in the smallest window the dialog's buttons stay inside it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try h.w.resize(240, 120, 1);
    h.askClose();
    try h.frame();
    var buttons: usize = 0;
    for (h.ui.semantics) |n| if (n.role == .button) {
        buttons += 1;
        try std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= 240);
        try std.testing.expect(n.bounds.y >= 0 and n.bounds.y + n.bounds.h <= 120);
    };
    try std.testing.expectEqual(3, buttons);
}

test "#60 review: Escape closes the dialog only, not the find bar behind it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.askClose();
    try h.frame();
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
    try std.testing.expect(h.view.find_bar.find.revealed);
    // Cancel gives the keys back to the find field.
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Cancel");
    try h.frame();
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try std.testing.expectEqualStrings("q", h.view.find_bar.find.query.items);
}

test "#60 review: a close cancelled while Save waits for the save dialog doesn't close once it's saved" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save"); // the save dialog asked, not answered yet
    try h.frame();
    try std.testing.expect(h.view.save_as != null);
    h.askClose(); // asked again, and this time kept
    try h.frame();
    h.clickNode(.button, "Cancel");
    try h.frame();

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/notes.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame();
    try std.testing.expect(!doc.isUntitled()); // saved
    try std.testing.expect(!h.view.closing); // but the window stays
}

test "#60 review: a save error says the file's whole name and goes once a save works" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    // Windows and macOS (APFS) refuse a name that isn't UTF-8.
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "ro", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ro/caf\xe9.txt", .data = "one\n" });
    var doc = try Document.open(std.testing.allocator, std.testing.io, tmp.dir, "ro/caf\xe9.txt");
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    // No room for a temp file beside it: the save fails, until it's writable again.
    try tmp.dir.setFilePermissions(std.testing.io, "ro", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(std.testing.io, "ro", .fromMode(0o700), .{}) catch {};
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    if (!doc.modified()) return error.SkipZigTest; // running as root: writable anyway
    try std.testing.expect(!h.view.closing);
    try std.testing.expect(h.view.notice.revealed);
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.text(), "caf\u{FFFD}.txt isn't saved: "));
    try std.testing.expect(std.mem.endsWith(u8, h.view.notice.text(), "The window stays open."));
    try tmp.dir.setFilePermissions(std.testing.io, "ro", .fromMode(0o700), .{});
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!doc.modified());
    try std.testing.expect(!h.view.notice.revealed);
}

test "#55: in high contrast every syntax color reads at 7:1, a theme file's own too; back again, the theme's" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("{\"key\": [true, 12, \"s\", null]}\n");
    defer h.deinit();
    const Theme = @import("theme.zig").Theme;
    // Dim on purpose: a theme file's rule and a role it overrides.
    const rules = [_]@import("theme.zig").Rule{.{ .name = "string.special.key", .style = .{ .color = .hex(0x404040) } }};
    var mine: Theme = .{ .ui = .dark, .rules = &rules };
    mine.ui.syntax.set(.number, .{ .color = .hex(0x303030) });
    var set = highlight.Set.init(gpa, &mine);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &@import("syntax/languages.zig").json);
    defer highlights.deinit();
    const bg = try Background.start(gpa, std.testing.io, .json(), &h.editor.buffer, null);
    defer bg.stop();
    h.view.syntax = .{ .highlights = &highlights, .background = bg };
    try bg.waitIdle();

    h.ui.high_contrast = true;
    try h.frame();
    var f = try h.built();
    const back = f.theme.colors.background;
    var glyphs: usize = 0;
    var colors: std.ArrayList(zui.Color) = .empty;
    defer colors.deinit(gpa);
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.x >= h.colX(0) - 0.5) {
        glyphs += 1;
        errdefer std.debug.print("{any} on {any}\n", .{ cmd.glyph.color, back });
        try std.testing.expect(zui.Theme.contrast(cmd.glyph.color, back) >= 7);
        try colors.append(gpa, cmd.glyph.color);
    };
    try std.testing.expect(glyphs > 20);

    // Back: the theme's own colors, the dim ones too.
    h.ui.high_contrast = false;
    try h.frame();
    f = try h.built();
    var dim = false;
    for (f.list.commands.items) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, zui.Color.hex(0x404040))) {
        dim = true;
    };
    try std.testing.expect(dim);
}

test "#17: Enter gives a line the document's line ending; a file marked binary says so when shown" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = "*.bat eol=crlf\n*.bin binary\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bat", .data = "ab" });
    try tmp.dir.writeFile(io, .{ .sub_path = "x.bin", .data = "x" });
    var bat = try Document.open(std.testing.allocator, io, tmp.dir, "a.bat");
    defer bat.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the documents go
    try h.view.show(&bat.editor, &bat, null);
    try h.frame();
    try std.testing.expect(!h.view.notice.revealed);
    h.key(.end, .{ .ctrl = true });
    h.key(.enter, .{});
    h.key(.enter, .{ .shift = true });
    try h.frame();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("ab\r\n\r\n", bat.editor.buffer.text.copy(0, buf[0..bat.editor.buffer.text.len()]));

    var bin = try Document.open(std.testing.allocator, io, tmp.dir, "x.bin");
    defer bin.deinit();
    try h.view.show(&bin.editor, &bin, null);
    try h.frame();
    try std.testing.expect(h.view.notice.revealed);
    try std.testing.expectEqualStrings("x.bin is marked binary in .gitattributes: editing it may damage it.", h.view.notice.text());
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqualStrings("\nx", bin.editor.buffer.text.copy(0, buf[0..bin.editor.buffer.text.len()]));
}

test "Ctrl+, and the palette's open_settings ask for the settings window" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.comma, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.settings_asked);
    h.view.settings_asked = false;
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("open settings") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(h.view.settings_asked);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Comma", h.view.keymap.shortcut(&buf, "open_settings").?);
}
