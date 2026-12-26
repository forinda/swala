// SPDX-License-Identifier: MIT
//! Language servers (#482's area): definitions, hover, references, rename, actions, symbols, formatting, the TypeScript version.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const lsp_info = @import("../view/lsp_info.zig");
const formatting = @import("../view/formatting.zig");

pub const commands = [_]Spec{
    .{
        .name = "go_to_definition",
        .title = "Go to Definition",
        .description = "Ask the file's language server where what is at the caret is defined, and open it there once it answers.",
        .run = simple(View.goToDefinition),
        .edits_text = true,
        .keys = &.{"f12"},
    },
    .{
        .name = "peek_definition",
        .title = "Peek Definition",
        .description = "Ask the file's language server for the definition at the first caret and show its lines in a panel below the caret's line, without leaving the file: Enter opens it, Escape closes.",
        .run = asAuthor(@import("../view/peek.zig").peekDefinitionAs),
        .keys = &.{"alt+f12"},
    },
    .{
        .name = "show_hover",
        .title = "Show Hover",
        .description = "Ask the file's language server about what is at the caret, and show its answer in a popup at the caret.",
        .run = simple(View.showHover),
        .edits_text = true,
        .keys = &.{"ctrl+k ctrl+i"},
    },
    .{
        .name = "find_references",
        .title = "Find References",
        .description = "Ask the file's language server where what is at the caret is used, its declaration included, and list the places in the References panel once it answers.",
        .run = simple(View.findReferences),
        .edits_text = true,
        .keys = &.{"shift+f12"},
    },
    .{
        .name = "rename_symbol",
        .title = "Rename Symbol",
        .description = "Ask the file's language server what is at the caret to rename, and ask for its new name in a prompt there; the server's edit is applied across files, one undo step per file.",
        .run = simple(View.renameSymbol),
        .edits_text = true,
        .keys = &.{"f2"},
    },
    .{
        .name = "code_actions",
        .title = "Code Actions",
        .description = "Ask the file's language server for the code actions at the caret (fixes, refactors) and show them in a menu there.",
        .run = simple(View.codeActions),
        .edits_text = true,
        .keys = &.{"ctrl+period"},
    },
    .{
        .name = "trigger_signature_help",
        .title = "Show Signature Help",
        .description = "Ask the file's language server for the signature of the call at the caret, and show it above the caret, its current parameter bold.",
        .run = simple(lsp_info.triggerSignature),
        .edits_text = true,
        .keys = &.{"ctrl+shift+space"},
    },
    .{
        .name = "go_to_symbol",
        .title = "Go to Symbol in File",
        .description = "Open the palette with @ typed: the file's symbols, asked of its language server; one chosen is shown.",
        .run = simple(lsp_info.goToSymbol),
        .in_fields = true,
        .opens_palette = true,
        .keys = &.{"ctrl+shift+o"},
    },
    .{
        .name = "go_to_workspace_symbol",
        .title = "Go to Symbol in Workspace",
        .description = "Open the palette with # typed: the workspace's symbols, asking the file's language server as you type; one chosen opens.",
        .run = simple(lsp_info.goToWorkspaceSymbol),
        .in_fields = true,
        .opens_palette = true,
        .keys = &.{"ctrl+t"},
    },
    .{
        .name = "toggle_outline",
        .title = "Toggle Outline",
        .description = "Show or hide the Outline in the side bar: the shown file's symbols from its language server, nested; one chosen is shown.",
        .run = simple(lsp_info.toggleOutline),
        .in_fields = true,
    },
    .{
        .name = "format_document",
        .title = "Format Document",
        .description = "Ask the file's language server to format the file, and apply its edits in one undo step.",
        .run = formatDocument,
        .edits_text = true,
        .keys = &.{"ctrl+shift+i"},
    },
    .{
        .name = "format_selection",
        .title = "Format Selection",
        .description = "Ask the file's language server to format the first selection (the whole file when nothing is selected), and apply its edits in one undo step.",
        .run = formatSelection,
        .edits_text = true,
        .keys = &.{"ctrl+k ctrl+f"},
    },
    .{
        .name = "select_typescript_version",
        .title = "TypeScript: Select TypeScript Version…",
        .description = "List the TypeScript versions this folder can use in the palette: swala's, the project's (node_modules/typescript) and TypeScript 7, the one in force marked; one chosen is written to the folder's .swala/config.json (a trusted folder's only) and its language servers start again with it. The status bar's TypeScript version opens it too.",
        .run = simple(@import("../view/ts_version.zig").request),
        .who = .person,
        .in_fields = true,
        .opens_palette = true,
    },
};

/// Formatting: its edit in the asker's undo history.
fn formatDocument(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    try formatting.formatAs(v, c.author, false);
    return null;
}

fn formatSelection(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    try formatting.formatAs(v, c.author, true);
    return null;
}
