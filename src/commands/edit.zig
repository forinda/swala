// SPDX-License-Identifier: MIT
//! Editing (#482's area): the editor's own commands (`Editor.Command`,
//! one entry each, from the union: a field without a description doesn't
//! compile), completion, piping selections, concealing.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Editor = @import("../Editor.zig");

/// What each editor command does, one line, by name (a missing one is a
/// compile error). No quotes or backslashes: they go into JSON as is.
const descriptions = .{
    .move = "Move every caret by `motion`; `extend` selects as it moves.",
    .insert = "Type `text` at every selection, replacing what is selected.",
    .delete = "Delete what is selected, else the character before each caret (after it when `forward`).",
    .add_cursor = "Add a cursor below the last caret, or above the first when `up`.",
    .add_cursor_at = "Add a cursor at byte offset `at` (clamped to the text).",
    .add_next_match = "With one empty selection, select the word at the caret; else add the next occurrence of the last selection's text as a selection (case-sensitive, wrapping).",
    .skip_match = "Move the selection added last on to the next occurrence of its text.",
    .collapse = "Keep only the first selection.",
    .select = "One selection from byte offset `tail` to `head` (clamped).",
    .select_all = "Select the whole text.",
    .undo = "Undo this author's last change.",
    .redo = "Redo this author's last undone change.",
    .find = "Look for `query` (text, or a regular expression when `regex`), and select the next match from the first selection.",
    .find_next = "Select the next match of the find query, wrapping at the end.",
    .find_previous = "Select the previous match of the find query, wrapping at the start.",
    .select_all_matches = "Select every match of the find query: one selection each.",
    .replace = "Replace the selected match with `with` ($1 or ${name}: a group; $$: a dollar sign), then select the next.",
    .replace_all = "Replace every match of the find query with `with`, as one undo step.",
    .decorate = "Replace the decorations from `source` with `items`: byte ranges underlined by tone (error, warning, info: wavy; hint: straight), or highlighted (highlight), with a `message` on hover and a `hint` after the line. They follow edits.",
    .clear_decorations = "Drop the decorations from `source`.",
    .next_problem = "Select the next error, warning or info decoration after the caret, wrapping.",
    .previous_problem = "Select the error, warning or info decoration before the caret, wrapping.",
    .next_conflict = "Put the caret at the next merge conflict's start (its <<<<<<< line) after the caret, wrapping.",
    .previous_conflict = "Put the caret at the merge conflict before the caret, wrapping.",
    .accept_current = "Resolve each merge conflict holding a caret to its current side (ours, HEAD's), markers removed, as one undo step; refused with no conflict at a caret.",
    .accept_incoming = "Resolve each merge conflict holding a caret to its incoming side (theirs), markers removed, as one undo step.",
    .accept_both = "Resolve each merge conflict holding a caret to both sides, current then incoming, markers removed, as one undo step.",
    .expand_snippet = "Put the snippet `body` (VS Code's snippet syntax: $1, ${1:default}, ${1|a,b|}, $0, variables) in at each selection as one undo step, then select its first tab stop; `back` bytes before each selection replaced too. Refused when the body doesn't parse.",
    .next_tab_stop = "Select the snippet's next tab stop (every place it's in); its end ($0) stops filling it in.",
    .previous_tab_stop = "Select the snippet's tab stop before.",
    .end_snippet = "Stop filling in the snippet; its text stays.",
    .select_matches = "Within each selection, select every non-empty match of the regular expression `pattern` (empty: the find query). Returns how many selections there were and are.",
    .split_selections = "Split each selection on the matches of `pattern` (empty: the find query): the pieces between them, empty ones dropped.",
    .split_lines = "One selection per line of each selection, line breaks left out.",
    .keep_matching = "Keep the selections that hold a match of `pattern` (empty: the find query).",
    .drop_matching = "Drop the selections that hold a match of `pattern` (empty: the find query).",
    .replace_in_selections = "Replace each match of `pattern` (empty: the find query) inside the selections with `with` ($1 or ${name}: a group; $$: a dollar sign), as one undo step. With `preview`, change nothing and list the edits it would make.",
    .upper_case = "Each selection in upper case (simple case mapping).",
    .lower_case = "Each selection in lower case (simple case mapping).",
    .title_case = "Each word of each selection with its first letter in upper case, the rest lower.",
    .trim_selections = "Remove spaces, tabs and line breaks at both ends of each selection.",
    .toggle_line_comment = "Comment out each line holding a caret or selection with its language's line marker, at the block's smallest indentation (blank lines left alone); uncomment them when all already are.",
    .toggle_block_comment = "Wrap each selection (an empty one: its line's text) in its language's block comment markers, or unwrap it when it already is.",
    .sort_selections = "Sort several selections' texts among themselves, or one selection's lines: by bytes, or `numeric` by the number each starts with (those without one last); `reverse` the other way.",
    .unique_selections = "Remove repeated lines of one selection, or empty and drop selections whose text an earlier one has.",
    .reverse_selections = "Reverse the order of several selections' texts, or of one selection's lines.",
    .align_selections = "Pad with spaces so that the n-th selection of each line starts in one column.",
    .rotate_selections = "Move each selection's text (or one selection's line) to the next, the last to the first; `backward` the other way.",
    .number_selections = "Replace each selection, and type at each caret, `start`, `start` + `step`, ... with zeros in front up to `width` digits.",
};

/// The editor commands' palette titles; one that needs no arguments
/// and has none here doesn't compile (null leaves it out).
const titles = .{
    .delete = "Delete Left",
    .add_cursor = "Add Cursor Below",
    .add_next_match = "Add Next Occurrence",
    .skip_match = "Skip to Next Occurrence",
    .collapse = "Keep First Selection",
    .select_all = "Select All",
    .undo = "Undo",
    .redo = "Redo",
    .find_next = "Find Next",
    .find_previous = "Find Previous",
    .select_all_matches = "Select All Matches",
    .clear_decorations = null,
    .next_problem = "Next Problem",
    .previous_problem = "Previous Problem",
    .next_conflict = "Merge Conflict: Next Conflict",
    .previous_conflict = "Merge Conflict: Previous Conflict",
    .accept_current = "Merge Conflict: Accept Current",
    .accept_incoming = "Merge Conflict: Accept Incoming",
    .accept_both = "Merge Conflict: Accept Both",
    .next_tab_stop = "Snippet: Next Tab Stop",
    .previous_tab_stop = "Snippet: Previous Tab Stop",
    .end_snippet = "Snippet: Stop Filling In",
    .select_matches = "Select Matches",
    .split_selections = "Split Selections",
    .split_lines = "Split Selections into Lines",
    .keep_matching = "Keep Selections Matching",
    .drop_matching = "Drop Selections Matching",
    .replace_in_selections = "Replace in Selections",
    .upper_case = "Upper Case",
    .lower_case = "Lower Case",
    .title_case = "Title Case",
    .trim_selections = "Trim Selections",
    .toggle_line_comment = "Toggle Line Comment",
    .toggle_block_comment = "Toggle Block Comment",
    .sort_selections = "Sort Selections",
    .unique_selections = "Unique Selections",
    .reverse_selections = "Reverse Selections",
    .align_selections = "Align Selections",
    .rotate_selections = "Rotate Selections",
    .number_selections = "Number Selections",
};

/// One entry per `Editor.Command`, run by `editorRun`.
const editor: []const Spec = blk: {
    @setEvalBranchQuota(100_000);
    // The palette's order (#482 review): the common ones first, a merge's
    // last; the rest in the union's.
    const lead = [_][]const u8{ "undo", "redo", "select_all" };
    const tail = [_][]const u8{ "next_conflict", "previous_conflict", "accept_current", "accept_incoming", "accept_both" };
    const fields = @typeInfo(Editor.Command).@"union".field_names;
    var order: []const []const u8 = &lead;
    for (fields) |n| {
        const placed = for (lead ++ tail) |x| {
            if (std.mem.eql(u8, x, n)) break true;
        } else false;
        if (!placed) order = order ++ [_][]const u8{n};
    }
    order = order ++ tail;
    var out: []const Spec = &.{};
    for (order) |name| {
        const T = @FieldType(Editor.Command, name);
        if (!@hasField(@TypeOf(descriptions), name)) @compileError("no description for the command " ++ name);
        const required = for (@typeInfo(T).@"struct".field_attrs) |a| {
            if (a.default_value_ptr == null) break true;
        } else false;
        const title: ?[]const u8 = if (@hasField(@TypeOf(titles), name)) @field(titles, name) else if (required) null else @compileError("no palette title for the command " ++ name ++ " (null leaves it out)");
        out = out ++ [_]Spec{.{ .name = name, .title = title, .description = @field(descriptions, name), .args = spec.schema(T), .run = editorRun, .action = false }};
    }
    break :blk out;
};

const view_ones = [_]Spec{
    // Beside the merge conflict commands just before it (#482 review).
    .{
        .name = "compare_conflict",
        .title = "Merge Conflict: Compare Current and Incoming",
        .description = "Show the merge conflict at the caret (or the next one) in the diff view: its current side on the left, its incoming side on the right, Split; Enter goes back to it.",
        .run = simple(@import("../view/conflict_blocks.zig").compareAtCaret),
        .action = false,
    },
    .{
        .name = "complete",
        .title = null,
        .description = "The completion popup's rows as shown (label, kind, detail), best first; trigger_completion opens it.",
        .run = complete,
        .action = false,
    },
    .{
        .name = "accept_completion",
        .title = null,
        .description = "Accept the completion popup's row `index` (from complete): its text in place of the word, with its imports.",
        .args = spec.schema(struct { index: u32 }),
        .run = acceptCompletion,
        .action = false,
    },
    .{
        .name = "pipe_selections",
        .title = "Selection: Pipe Through Command…",
        .description = "Run each selection through a program (argv, no shell) and replace it with the program's output; with filter, keep only the selections it exits 0 for. Off unless config.json's pipe allows (user: the window; agents: agents and remote clients too). Without argv, the window asks for the command line.",
        .args = spec.schema(struct { argv: []const []const u8 = &.{}, filter: bool = false }),
        .run = pipeSelections,
        .who = .pipe,
        .opens_palette = true,
        .keys = &.{"ctrl+k p"},
    },
    .{
        .name = "pipe_result",
        .title = null,
        .description = "What the last pipe_selections did: done, replaced, kept, dropped, skipped (edited meanwhile), failed, and why.",
        .run = pipeResult,
        .action = false,
    },
    .{
        .name = "trigger_completion",
        .title = "Trigger Suggest",
        .description = "Open completion at the caret: the file's language server's suggestions, else words from the open files.",
        .run = simple(@import("../view/completion.zig").trigger),
        .in_fields = true,
        .edits_text = true,
        .moves = true,
        .keys = &.{"ctrl+space"},
    },
    .{
        .name = "insert_snippet",
        .title = "Insert Snippet…",
        .description = "Put the snippet called `name` (offered in the shown file's language: the folder's, the user's, plugins' snippets) in at each selection and fill in its tab stops; with none, the palette lists them (the person's window only).",
        .args = spec.schema(struct { name: ?[]const u8 = null }),
        .run = insertSnippet,
        .opens_palette = true,
        .edits_text = true,
    },
    .{
        .name = "snippets",
        .title = null,
        .description = "The snippets offered in the shown file's language: each one's name, prefixes, description, source and body.",
        .run = listSnippets,
        .action = false,
    },
    .{
        .name = "toggle_conceal",
        .title = "Toggle Concealed Values",
        .description = "Show the shown file's concealed values (a .env file's), or hide them again.",
        .run = simple(toggleConceal),
        .in_fields = true,
    },
};

pub const commands = editor[0..editor.len].* ++ view_ones;

/// An editor command as `c.author`. The palette's, with no text showing
/// (a page, the empty group, a binary file): nothing to do (review of
/// #413). An agent's still runs.
fn editorRun(v: *View, c: Call) Error!?[]const u8 {
    if (c.author == Buffer.local and @import("../view/input.zig").textHidden(v) and !std.mem.eql(u8, c.name, "find") and !std.mem.eql(u8, c.name, "next_problem") and !std.mem.eql(u8, c.name, "previous_problem")) return null;
    var named: std.json.ObjectMap = .empty;
    try named.put(c.arena, c.name, c.value());
    const cmd = Editor.commandFrom(c.arena, .{ .object = named }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCommand => error.BadArguments,
    };
    const sum = if (c.author == Buffer.local) try v.runLocalSummary(c.arena, cmd) else try v.editor.runSummary(c.arena, c.author, cmd);
    if (!Editor.summarizes(cmd)) return null;
    return try summaryJson(c.arena, sum, cmd);
}

/// A selection command's summary as JSON: `{"selections_before": 2,
/// "selections": 30, "changed": 0, "text": "2 selections, now 30"}`, and
/// a preview's edits (`preview`: from, to, old, new).
pub fn summaryJson(arena: std.mem.Allocator, sum: Editor.Summary, cmd: Editor.Command) error{OutOfMemory}![]const u8 {
    var buf: [128]u8 = undefined;
    const is_preview = cmd == .replace_in_selections and cmd.replace_in_selections.preview;
    const Out = struct {
        selections_before: usize,
        selections: usize,
        changed: usize,
        text: []const u8,
        preview: ?[]const Editor.PreviewEdit,
    };
    // The file's text may not be UTF-8; JSON must be.
    const sanitize = @import("../lsp/Client.zig").sanitize;
    const edits = try arena.alloc(Editor.PreviewEdit, sum.preview.len);
    for (edits, sum.preview) |*e, p| e.* = .{ .from = p.from, .to = p.to, .old = try sanitize(arena, p.old), .new = try sanitize(arena, p.new) };
    const out: Out = .{ .selections_before = sum.selections_before, .selections = sum.selections, .changed = sum.changed, .text = Editor.describe(sum, cmd, &buf), .preview = if (is_preview) edits else null };
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out, .{ .emit_null_optional_fields = false })});
}

fn insertSnippet(v: *View, c: Call) Error!?[]const u8 {
    const snippeting = @import("../view/snippeting.zig");
    const n = c.args.get("name") orelse std.json.Value.null;
    if (c.args.count() > 1 or (c.args.count() == 1 and c.args.get("name") == null)) return error.BadArguments;
    // The person's, with no text showing (Settings over it): nothing, as
    // `editorRun` (#568 review). An agent's still runs.
    if (c.author == Buffer.local and @import("../view/input.zig").textHidden(v)) return null;
    if (n == .null) {
        if (c.author != Buffer.local) return try std.json.Stringify.valueAlloc(c.arena, .{ .refused = "Name a snippet: the snippets command lists them." }, .{});
        v.openPalette(.snippets) catch return error.OutOfMemory;
        return null;
    }
    if (n != .string) return error.BadArguments;
    if (c.author == Buffer.local) {
        if (try snippeting.insertNamed(v, null, n.string)) return null;
    } else if (v.snippet_set) |set| if (set.byName(snippeting.languageOf(v), n.string)) |sn| {
        try snippeting.run(v, c.author, sn.body, 0, null, &.{});
        return null;
    };
    return try std.json.Stringify.valueAlloc(c.arena, .{ .refused = "No snippet by that name in this file's language." }, .{});
}

fn listSnippets(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return @import("../view/snippeting.zig").json(v, c.arena) catch return error.OutOfMemory;
}

fn complete(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return @import("../view/completion.zig").json(v, c.arena) catch return error.OutOfMemory;
}

fn acceptCompletion(v: *View, c: Call) Error!?[]const u8 {
    const i = c.args.get("index") orelse return error.BadArguments;
    if (c.args.count() != 1 or i != .integer or i.integer < 0 or i.integer >= v.completion.shown.items.len) return error.BadArguments;
    try @import("../view/completion.zig").accept(v, @intCast(i.integer));
    return null;
}

fn toggleConceal(v: *View) error{}!void {
    @import("../view/input.zig").toggleConceal(v);
}

/// Piping selections through a program (#53): `pipe` in config.json
/// says who may.
fn pipeSelections(v: *View, c: Call) Error!?[]const u8 {
    const piping = @import("../view/piping.zig");
    const o = c.args;
    var it = o.iterator();
    while (it.next()) |kv| if (!std.mem.eql(u8, kv.key_ptr.*, "argv") and !std.mem.eql(u8, kv.key_ptr.*, "filter")) return error.BadArguments;
    const filter = if (o.get("filter")) |f| (if (f == .bool) f.bool else return error.BadArguments) else false;
    const list = (o.get("argv") orelse {
        if (c.author != Buffer.local) return error.BadArguments;
        try piping.ask(v);
        return null;
    });
    if (list != .array or list.array.items.len == 0 or list.array.items.len > piping.max_args) return error.BadArguments;
    const argv = try c.arena.alloc([]const u8, list.array.items.len);
    for (list.array.items, argv) |x, *y| y.* = if (x == .string) x.string else return error.BadArguments;
    piping.start(v, c.author, argv, filter) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotAllowed => error.NotAllowed,
        error.BadArguments => error.BadArguments,
        error.NotStarted => error.NotStarted,
        error.TooLarge => error.TooLarge,
        error.Busy => error.Busy,
    };
    return null;
}

fn pipeResult(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try @import("../view/piping.zig").resultJson(v, c.arena);
}
