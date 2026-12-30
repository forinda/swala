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
const code_lens = @import("../view/code_lens.zig");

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
        .name = "show_code_lens_actions",
        .title = "Show Code Lens Actions",
        .description = "List the code lenses on the caret's line (the language server's Run, Debug, references) in a menu at the caret; one chosen runs. None on the line: said.",
        .run = simple(code_lens.showActions),
        // The menu takes the keys: an agent's could take them mid-typing
        // (#570 review); agents list and run lenses with the others.
        .who = .person,
        .edits_text = true,
    },
    .{
        .name = "run_code_lens",
        .title = null,
        .description = "Run the code lens `index` (from 0) on line `line` (from 1) of the file shown, as code_lenses lists them: its command goes to the language server (gopls's and rust-analyzer's run tests), a reference count opens Find References. A trusted folder's only for agents.",
        .args = spec.schema(struct { line: u32, index: u32 }),
        .run = runCodeLens,
        .who = .trusted_folder,
        .action = false,
    },
    .{
        .name = "code_lenses",
        .title = null,
        .description = "The file shown's code lenses as JSON: [{line, index, title, source, resolved}] by line, line from 1, index within its line (run_code_lens's); a title empty while the server hasn't filled it in.",
        .run = codeLenses,
        .action = false,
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

fn runCodeLens(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 2) return error.BadArguments;
    const line = c.args.get("line") orelse return error.BadArguments;
    const index = c.args.get("index") orelse return error.BadArguments;
    if (line != .integer or line.integer < 1 or index != .integer or index.integer < 0) return error.BadArguments;
    const why = try code_lens.runAt(v, @intCast(line.integer), @intCast(index.integer), c.author) orelse return null;
    return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .done = false, .why = why }, .{})});
}

fn codeLenses(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try code_lens.json(v, c.arena);
}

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
