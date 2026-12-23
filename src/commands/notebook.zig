// SPDX-License-Identifier: MIT
//! Notebooks (#482's area): cells, their kinds, running; `notebook_view.zig` runs them.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");

pub const commands = [_]Spec{
    .{
        .name = "notebook_run_cell",
        .title = "Notebook: Run Cell",
        .description = "Run the selected code cell with the notebook's kernel, when there is one.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_run_cell_and_select_below",
        .title = "Notebook: Run Cell and Select Below",
        .description = "Run the selected code cell, then select the next (past the last, a new code cell).",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_cells",
        .title = null,
        .description = "The shown notebook's cells as JSON: kind, id, source, execution count, run state, outputs (kind, stream name, text, image type), and which is selected and edited.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_select_cell",
        .title = null,
        .description = "Select cell `index` (from 0) of the shown notebook.",
        .args = spec.schema(struct { index: u32 }),
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_next_cell",
        .title = "Notebook: Select Next Cell",
        .description = "Select the notebook's next cell.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_previous_cell",
        .title = "Notebook: Select Previous Cell",
        .description = "Select the notebook's previous cell.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_edit_cell",
        .title = "Notebook: Edit Cell",
        .description = "Give the selected cell's editor the keys (a Markdown cell shows its text).",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_stop_editing",
        .title = "Notebook: Stop Editing Cell",
        .description = "Give the list of cells the keys back (a Markdown cell is drawn again).",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_insert_cell_above",
        .title = "Notebook: Insert Code Cell Above",
        .description = "Add an empty cell of `kind` (code, markdown or raw; code by default) above the selected one, and edit it.",
        .args = spec.schema(struct { kind: enum { code, markdown, raw } = .code }),
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_insert_cell_below",
        .title = "Notebook: Insert Code Cell Below",
        .description = "Add an empty cell of `kind` (code, markdown or raw; code by default) below the selected one, and edit it.",
        .args = spec.schema(struct { kind: enum { code, markdown, raw } = .code }),
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_delete_cell",
        .title = "Notebook: Delete Cell",
        .description = "Delete the selected cell; undo on the list of cells brings it back.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_move_cell_up",
        .title = "Notebook: Move Cell Up",
        .description = "Move the selected cell up one.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_move_cell_down",
        .title = "Notebook: Move Cell Down",
        .description = "Move the selected cell down one.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_cell_to_code",
        .title = "Notebook: Change Cell to Code",
        .description = "Make the selected cell a code cell.",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_cell_to_markdown",
        .title = "Notebook: Change Cell to Markdown",
        .description = "Make the selected cell a Markdown cell (a code cell's outputs go).",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_cell_to_raw",
        .title = "Notebook: Change Cell to Raw",
        .description = "Make the selected cell a raw cell (a code cell's outputs go).",
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_set_source",
        .title = null,
        .description = "Make cell `index`'s source `text`, as the asker's edit (its undo theirs).",
        .args = spec.schema(struct { index: u32, text: []const u8 }),
        .run = notebook,
        .action = false,
    },
    .{
        .name = "notebook_toggle_json",
        .title = "Notebook: Show as JSON or Cells",
        .description = "The notebook shown (an .ipynb file) as its cells, or as its JSON text.",
        .run = notebook,
        .action = false,
    },
};

/// Notebooks (#320): their arguments checked there.
fn notebook(v: *View, c: Call) Error!?[]const u8 {
    return @import("../view/notebook_view.zig").run(v, c.arena, c.author, c.name, c.value()) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadArguments, error.NotANotebook => error.BadArguments,
    };
}
