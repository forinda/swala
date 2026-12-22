// SPDX-License-Identifier: MIT

//! The pattern prompt (#3): a small popup over the text that asks a
//! selection command for its regular expression (and a replace for its
//! template), as Kakoune's and Helix's prompts do. It opens when a key
//! or the palette runs `select_matches`, `split_selections`,
//! `keep_matching`, `drop_matching` or `replace_in_selections` with no
//! pattern; a binding that gives one runs at once. Empty, the field
//! means the find query (the command's own rule).
//!
//! zui's widgets: a popup (`beginPopup`), each field a `beginField`
//! (labelled, its error announced as an alert) around a `textInput`.
//! Enter runs, Escape or a press outside closes; the focus goes back to
//! the text either way. A pattern that doesn't compile shows why under
//! its field, and Enter does nothing. A replace's preview counts what it
//! would replace, again as the texts change.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const Regex = @import("regex/Regex.zig");
const find = @import("find.zig");

const w = zui.widgets;

/// The commands that ask.
pub const Kind = enum {
    select_matches,
    split_selections,
    keep_matching,
    drop_matching,
    replace_in_selections,

    /// The pattern field's label: what Enter does with it.
    fn label(k: Kind) []const u8 {
        return switch (k) {
            .select_matches => "Select matches of",
            .split_selections => "Split selections at",
            .keep_matching => "Keep selections matching",
            .drop_matching => "Drop selections matching",
            .replace_in_selections => "Replace in selections",
        };
    }

    /// Its button.
    fn verb(k: Kind) []const u8 {
        return switch (k) {
            .select_matches => "Select",
            .split_selections => "Split",
            .keep_matching => "Keep",
            .drop_matching => "Drop",
            .replace_in_selections => "Replace",
        };
    }

    fn title(k: Kind) []const u8 {
        return switch (k) {
            .select_matches => "Select Matches",
            .split_selections => "Split Selections",
            .keep_matching => "Keep Selections Matching",
            .drop_matching => "Drop Selections Matching",
            .replace_in_selections => "Replace in Selections",
        };
    }

    /// The kind asking for `name`'s pattern, if it asks.
    pub fn named(name: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, name);
    }

    /// The kind `cmd` opens the prompt as: a command that asks, given no
    /// pattern.
    pub fn of(cmd: Editor.Command) ?Kind {
        return switch (cmd) {
            inline .select_matches, .split_selections, .keep_matching, .drop_matching, .replace_in_selections => |c, tag| if (c.pattern.len == 0) @field(Kind, @tagName(tag)) else null,
            else => null,
        };
    }
};

pub const Prompt = struct {
    /// Shown, and for which command.
    open: bool = false,
    kind: Kind = .select_matches,
    /// Kept between opens, selected all: Enter runs the last again,
    /// typing replaces it.
    pattern: std.ArrayList(u8) = .empty,
    with: std.ArrayList(u8) = .empty,
    /// Why Enter didn't run (a pattern that doesn't compile, or none and
    /// no find query), or empty. Shown under the field from Enter until
    /// the pattern changes: never while typing (an alert per key).
    problem_buf: [160]u8 = undefined,
    problem_len: usize = 0,
    /// A replace's preview, for the texts hashed in `previewed`
    /// (computed again when they change): its words, or empty.
    would_buf: [160]u8 = undefined,
    would_len: usize = 0,
    previewed: u64 = 0,
    /// Give the pattern field the keys, its text selected, in the next
    /// frame built (opened from the palette, which builds before it).
    focus_field: bool = false,

    /// Past this much selected text a replace's preview isn't computed
    /// while typing (it scans the selections on the frame thread).
    // ponytail: a worker would preview any size; this keeps typing at
    // frame speed meanwhile.
    pub const max_preview_bytes = 4 << 20;

    pub fn deinit(p: *Prompt, gpa: std.mem.Allocator) void {
        p.pattern.deinit(gpa);
        p.with.deinit(gpa);
    }

    /// Opens the prompt for `kind`, with the last pattern and replacement.
    pub fn show(p: *Prompt, kind: Kind) void {
        p.open = true;
        p.kind = kind;
        p.problem_len = 0;
        p.would_len = 0;
        p.previewed = 0;
    }

    /// The pattern field's id, known before it is built (to give it what's
    /// typed after the shortcut).
    pub fn fieldId(f: *const zui.Ui.Frame) zui.Id {
        return f.id(field_src, 0);
    }

    /// Builds the prompt while open; returns the command to run once
    /// Enter or its button runs it (its strings are the prompt's, valid
    /// until the next `show`). `editor`: for the find query and a
    /// replace's preview. `text_id`: where the keys go back when it
    /// closes, unless a press outside put them on another control.
    pub fn build(p: *Prompt, f: *zui.Ui.Frame, area: zui.DrawList.Rect, editor: *Editor, text_id: zui.Id) !?Editor.Command {
        if (!p.open) return null;
        const gpa = editor.gpa;
        const s = f.scale;
        const ch = w.controlHeight(f);
        const replace = p.kind == .replace_in_selections;
        const width = @round(@min(f.width * 0.8, 520 * s));
        const pad = @round(f.theme.spacing.sm * f.scale);
        const gap = @round(f.theme.spacing.sm * f.scale);
        const has_query = editor.finder.query != null;
        const problem: ?[]const u8 = if (p.problem_len > 0) p.problem_buf[0..p.problem_len] else null;
        const would = p.would_buf[0..p.would_len];
        const pattern_hint: []const u8 = if (replace)
            (if (has_query) "Empty uses the find query. Enter goes to Replace with." else "Enter goes to Replace with, Escape closes.")
        else if (has_query) "Empty uses the find query. Enter runs it, Escape closes." else "Enter runs it, Escape closes.";
        const pattern_opts: w.FieldOptions = .{ .@"error" = problem, .hint = pattern_hint };
        const with_opts: w.FieldOptions = .{ .hint = if (would.len > 0) would else "Enter replaces, Escape closes." };
        const field_w = width - 2 * pad;
        const fc = try w.fieldContent(f, p.kind.label(), try w.fixedContent(f, field_w, ch), pattern_opts);
        const pattern_h = @ceil(fc.height(fc.ctx, field_w));
        const wc = try w.fieldContent(f, "Replace with", try w.fixedContent(f, field_w, ch), with_opts);
        const with_h = if (replace) @ceil(wc.height(wc.ctx, field_w)) else 0;
        const height = 2 * pad + pattern_h + (if (replace) gap + with_h else 0) + gap + ch;
        const anchor: zui.DrawList.Rect = .{ .x = @round((f.width - width) / 2), .y = @round(area.y + area.h * 0.15), .w = width, .h = 0 };
        var run: ?Editor.Command = null;
        var closed_by_press = false;
        if (try w.beginPopup(f, @src(), &p.open, anchor, width, height, .{ .role = .dialog, .label = p.kind.title() })) |pop| {
            const r = pop.rect;
            // A dialog: Tab stays inside, wrapping (zui's popups don't trap).
            _ = try f.interact(f.id(@src(), 0), .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad }, .{ .block = true, .trap = true });
            const pattern_id = fieldId(f);
            if (p.focus_field) {
                f.focus(pattern_id);
                try w.textInputSelectAll(f, pattern_id);
                p.focus_field = false;
            }
            const pf = try w.beginField(f, @src(), .{ .x = r.x, .y = r.y, .w = r.w, .h = pattern_h }, p.kind.label(), pattern_opts);
            const pr = try w.textInput(f, field_src, pf.control, gpa, &p.pattern, .{ .placeholder = if (has_query) "The find query" else "A regular expression" });
            try pf.end();
            if (pr.changed) p.problem_len = 0;
            var y = r.y + pattern_h + gap;
            var go = pr.submitted;
            if (replace) {
                const wf = try w.beginField(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = with_h }, "Replace with", with_opts);
                const wr = try w.textInput(f, @src(), wf.control, gpa, &p.with, .{});
                try wf.end();
                y += with_h + gap;
                // Enter in the pattern goes on to the replacement.
                if (go and try p.check(gpa, has_query)) f.focus(wr.id);
                go = wr.submitted;
                try p.preview(f, editor);
            }
            const bw = @round(@max(96 * s, ch * 3));
            if (try w.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ch }, p.kind.verb(), .{ .kind = .primary })) go = true;
            if (go and try p.check(gpa, has_query)) {
                run = switch (p.kind) {
                    inline .select_matches, .split_selections, .keep_matching, .drop_matching => |tag| @unionInit(Editor.Command, @tagName(tag), .{ .pattern = p.pattern.items }),
                    .replace_in_selections => .{ .replace_in_selections = .{ .pattern = p.pattern.items, .with = p.with.items } },
                };
                p.open = false;
            } else if (go) f.focus(pattern_id); // says why under it
            try pop.end();
        } else for (f.events) |e| {
            if (e == .pointer_button and e.pointer_button.pressed) closed_by_press = true;
        }
        // Closed: the keys go back to the text, unless a press outside
        // put them on another control.
        if (!p.open and !closed_by_press) f.focus(text_id);
        return run;
    }

    /// Whether the pattern can run; if not, says why (shown under it).
    fn check(p: *Prompt, gpa: std.mem.Allocator, has_query: bool) !bool {
        p.problem_len = 0;
        if (p.pattern.items.len == 0) {
            if (has_query) return true;
            const said = "Type a pattern: there's no find query to use";
            @memcpy(p.problem_buf[0..said.len], said);
            p.problem_len = said.len;
            return false;
        }
        var diag: Regex.Diagnostic = .{};
        var re = find.compile(gpa, .{ .pattern = p.pattern.items, .regex = true, .case_sensitive = true }, &diag) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPattern => {
                const said = std.fmt.bufPrint(&p.problem_buf, "Not a pattern: {s}", .{diag.message}) catch p.problem_buf[0..];
                p.problem_len = said.len;
                return false;
            },
        };
        re.deinit(gpa);
        return true;
    }

    /// A replace's preview in words ("Would replace 2: a=1 to 1=a"),
    /// computed again when the texts or the buffer change.
    fn preview(p: *Prompt, f: *zui.Ui.Frame, editor: *Editor) !void {
        // What it depends on: the texts, the find query (an empty
        // pattern's), the buffer and the selections.
        var h = std.hash.Wyhash.init(editor.buffer.changes);
        h.update(p.pattern.items);
        h.update(&.{0});
        h.update(p.with.items);
        h.update(&.{0});
        if (editor.finder.query) |q| h.update(q.pattern);
        const sel = try editor.selectionsOf(Buffer.local);
        var total: usize = 0;
        for (0..sel.list.items.len) |i| {
            const r = sel.range(&editor.buffer, i);
            h.update(std.mem.asBytes(&r));
            total += r[1] - r[0];
        }
        const key = h.final();
        if (key == p.previewed) return;
        p.previewed = key;
        p.would_len = 0;
        // Scanning it all at each key would hold up the frame.
        if (total > max_preview_bytes) {
            const said = "Too much text to count before replacing";
            @memcpy(p.would_buf[0..said.len], said);
            p.would_len = said.len;
            return;
        }
        const sum = editor.runSummary(f.arena, Buffer.local, .{ .replace_in_selections = .{ .pattern = p.pattern.items, .with = p.with.items, .preview = true } }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return, // not a pattern yet, too much text: no preview
        };
        var out: std.Io.Writer = .fixed(&p.would_buf);
        out.print("Would replace {d}", .{sum.changed}) catch {};
        if (sum.preview.len > 0) {
            const e = sum.preview[0];
            const cut = 40;
            out.print(": {s} to {s}", .{ clip(e.old, cut), clip(e.new, cut) }) catch {};
        }
        p.would_len = out.end;
    }
};

/// `t`'s first `n` bytes or fewer, cut between code points.
fn clip(t: []const u8, n: usize) []const u8 {
    if (t.len <= n) return t;
    var end = n;
    while (end > 0 and t[end] & 0xC0 == 0x80) end -= 1;
    return t[0..end];
}

const field_src = fieldSrc();
fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}
